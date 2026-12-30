#!/bin/bash
# Build an SD card image for the pi zero w with firmware.
# Needs parted, mtools, dosfstools, e2fsprogs, tar, and xz
#
# usage: mksdcardimg.sh -f FIRMWARE_DIR [-p PRODUCT_OUT] [-o OUTPUT.img] [-z]
#                       [--data-mb N] [--cache-mb N] [--boot-mb N]
#
# Point -b to the compiled boot tarball, and -s to the compiled system image.
#
# FIRMWARE_DIR (fw/ by default) must hold bootcode.bin, start.elf, fixup.dat
# and LICENCE.broadcom and other firmware excluding overlays, devicetrees and kernels.
# The firmware currently in fw/ is from b1a7f4a of raspberrypi/firmware

set -euo pipefail

PRODUCT_OUT="${ANDROID_PRODUCT_OUT:-out/target/product/zerow}"
FW_DIR="fw"
OUT=""
BOOT_TAR=""
SYSTEM_IMG=""
COMPRESS=0
BOOT_MB=128
SPARE_MB=32
DATA_MB=1024
CACHE_MB=256
SYSTEM_MIN_MB=576
GAP_MB=4

die() { echo "error: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        -f) FW_DIR="$2"; shift 2;;
        -b) BOOT_TAR="$2"; shift 2;;
        -s) SYSTEM_IMG="$2"; shift 2;;
        -p) PRODUCT_OUT="$2"; shift 2;;
        -o) OUT="$2"; shift 2;;
        -z) COMPRESS=1; shift;;
        --data-mb) DATA_MB="$2"; shift 2;;
        --cache-mb) CACHE_MB="$2"; shift 2;;
        --boot-mb) BOOT_MB="$2"; shift 2;;
        -h|--help) sed -n 2,12p "$0" | sed 's/^# \?//'; exit 0;;
        *) die "unknown option $1";;
    esac
done

[ -n "$FW_DIR" ] || die "give the Pi firmware directory with -f (bootcode.bin, start.elf, fixup.dat)"
for f in bootcode.bin start.elf fixup.dat; do
    [ -f "$FW_DIR/$f" ] || die "$FW_DIR/$f not found"
done
for t in parted mcopy mkfs.vfat mkfs.ext4 tar dd truncate; do
    command -v "$t" >/dev/null || die "missing tool: $t"
done

[ -n "$SYSTEM_IMG" ] || SYSTEM_IMG="$PRODUCT_OUT/system.img"
if [ -z "$BOOT_TAR" ]; then
    BOOT_TAR=$(ls "$PRODUCT_OUT"/boot.tar.* 2>/dev/null | head -1 || true)
    [ -n "$BOOT_TAR" ] || die "no boot.tar.* in $PRODUCT_OUT, give one with -b (mka boottarball)"
fi
[ -f "$BOOT_TAR" ] || die "$BOOT_TAR not found"
[ -f "$SYSTEM_IMG" ] || die "$SYSTEM_IMG not found, give one with -s (mka systemimage)"
if [ -z "$OUT" ]; then
    if [ -d "$PRODUCT_OUT" ]; then OUT="$PRODUCT_OUT/zerow-sdcard.img"; else OUT="zerow-sdcard.img"; fi
fi

if command -v file >/dev/null && file "$SYSTEM_IMG" | grep -qi sparse; then
    die "$SYSTEM_IMG is a sparse image, set TARGET_USERIMAGES_SPARSE_EXT_DISABLED := true"
fi

SYS_BYTES=$(stat -c %s "$SYSTEM_IMG")
SYS_MB=$(( (SYS_BYTES + 1048575) / 1048576 + 16 ))
[ "$SYS_MB" -lt "$SYSTEM_MIN_MB" ] && SYS_MB=$SYSTEM_MIN_MB

# layout in MiB, matching init.rc: p1 boot, p2 spare, p3 system, p5 data, p6 cache
P1=4;                   P1E=$((P1 + BOOT_MB))
P2=$P1E;                P2E=$((P2 + SPARE_MB))
P3=$P2E;                P3E=$((P3 + SYS_MB))
P4=$P3E
P5=$((P4 + GAP_MB));    P5E=$((P5 + DATA_MB))
P6=$((P5E + GAP_MB));   P6E=$((P6 + CACHE_MB))
P4E=$P6E
TOTAL=$((P6E + 1))

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

echo "boot tarball : $BOOT_TAR"
echo "system image : $SYSTEM_IMG ($((SYS_BYTES / 1048576)) MiB)"
echo "layout (MiB) : boot $BOOT_MB, spare $SPARE_MB, system $SYS_MB, data $DATA_MB, cache $CACHE_MB, total $TOTAL"

# boot files
mkdir "$WORK/boot"
STRIP=0
if [ -n "$(tar -tf "$BOOT_TAR" | sed -n '1{s|^\./||; /^boot\//p}; q')" ]; then
    STRIP=1
fi
tar -xf "$BOOT_TAR" -C "$WORK/boot" --strip-components=$STRIP
cp "$FW_DIR/bootcode.bin" "$FW_DIR/start.elf" "$FW_DIR/fixup.dat" "$WORK/boot/"
[ -f "$FW_DIR/LICENCE.broadcom" ] && cp "$FW_DIR/LICENCE.broadcom" "$WORK/boot/"
for f in "$FW_DIR"/start*.elf "$FW_DIR"/fixup*.dat; do
    [ -f "$f" ] && cp "$f" "$WORK/boot/"
done
if grep -q '^[[:space:]]*start_x=1' "$WORK/boot/config.txt"; then
    for f in start_x.elf fixup_x.dat; do
        [ -f "$WORK/boot/$f" ] || die "config.txt sets start_x=1 but $f is not in $FW_DIR"
    done
fi
for f in kernel ramdisk.img config.txt cmdline.txt; do
    [ -e "$WORK/boot/$f" ] || die "$f missing from the boot tarball"
done
ls "$WORK"/boot/*.dtb >/dev/null 2>&1 || die "no .dtb in the boot tarball (BOARD_KERNEL_DTBS)"
tr '\n' ' ' < "$WORK/boot/cmdline.txt" | sed 's/ *$//' > "$WORK/cmdline.one"
cp "$WORK/cmdline.one" "$WORK/boot/cmdline.txt"; echo >> "$WORK/boot/cmdline.txt"
rm -f "$WORK/boot/cmdline"

# partition images
truncate -s "${BOOT_MB}M" "$WORK/boot.part"
mkfs.vfat -F 32 -n BOOT "$WORK/boot.part" >/dev/null
mcopy -s -m -i "$WORK/boot.part" "$WORK"/boot/* ::

truncate -s "${DATA_MB}M"  "$WORK/data.part"
truncate -s "${CACHE_MB}M" "$WORK/cache.part"
mkfs.ext4 -q -F -L data  "$WORK/data.part"
mkfs.ext4 -q -F -L cache "$WORK/cache.part"

# disk image
rm -f "$OUT"
truncate -s "${TOTAL}M" "$OUT"
parted -s "$OUT" mklabel msdos \
    mkpart primary fat32 "${P1}MiB" "${P1E}MiB" \
    mkpart primary ext4  "${P2}MiB" "${P2E}MiB" \
    mkpart primary ext4  "${P3}MiB" "${P3E}MiB" \
    mkpart extended      "${P4}MiB" "${P4E}MiB" \
    mkpart logical ext4  "${P5}MiB" "${P5E}MiB" \
    mkpart logical ext4  "${P6}MiB" "${P6E}MiB" \
    set 1 boot on

put() { dd if="$1" of="$OUT" bs=1M seek="$2" conv=notrunc; }
put "$WORK/boot.part"  "$P1"
put "$SYSTEM_IMG"      "$P3"
put "$WORK/data.part"  "$P5"
put "$WORK/cache.part" "$P6"

parted -s "$OUT" unit MiB print

if [ "$COMPRESS" = 1 ]; then
    command -v xz >/dev/null || die "xz not installed"
    xz -T0 -f -k "$OUT"
    echo "created $OUT.xz"
else
    echo "created $OUT"
fi
