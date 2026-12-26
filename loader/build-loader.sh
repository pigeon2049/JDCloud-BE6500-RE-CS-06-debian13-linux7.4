#!/bin/bash
set -euo pipefail

# Build the tiny, permanent kexec FIT loader (out/kexec-loader.itb <= 7168 KiB)
# Requires: aarch64-linux-gnu-gcc, busybox-static (arm64) or pre-staged arm64 busybox & kexec,
#           lzma, mkimage (u-boot-tools), dtc.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="${OUT_DIR:-$REPO_DIR/out}"
LINUX_SRC="${LINUX_SRC:-$REPO_DIR/build/linux-mainline}"
STAGING_LOADER="${STAGING_LOADER:-$REPO_DIR/staging/loader}"
JOBS="${JOBS:-$(nproc)}"
MAX_ITB_BYTES=7340032 # 7168 KiB (0:HLOS partition limit)

if (( JOBS > 16 )); then
    JOBS=16
fi

if [[ ! -d "$LINUX_SRC" ]]; then
    echo "ERROR: Mainline Linux source not found at $LINUX_SRC." >&2
    echo "Run kernel/build-kernel.sh first or set LINUX_SRC=/path/to/linux." >&2
    exit 1
fi

mkdir -p "$OUT_DIR"
WORK_TMP="$(mktemp -d)"
trap 'rm -rf "$WORK_TMP"' EXIT

echo "[1/4] Preparing minimal initramfs (busybox + static kexec)..."
INITRD_DIR="$WORK_TMP/initrd"
mkdir -p "$INITRD_DIR"/{bin,sbin,etc,proc,sys,dev,mnt,usr/bin,usr/sbin}

BUSYBOX_BIN="${BUSYBOX_BIN:-$STAGING_LOADER/busybox}"
KEXEC_BIN="${KEXEC_BIN:-$STAGING_LOADER/kexec}"

if [[ ! -x "$BUSYBOX_BIN" || ! -x "$KEXEC_BIN" ]]; then
    echo "ERROR: Static arm64 binaries required at:" >&2
    echo "  $BUSYBOX_BIN" >&2
    echo "  $KEXEC_BIN" >&2
    echo "Run ./scripts/prepare-staging.sh first (or pass BUSYBOX_BIN= / KEXEC_BIN=)." >&2
    exit 1
fi

for bin in "$BUSYBOX_BIN" "$KEXEC_BIN"; do
    if readelf -l "$bin" 2>/dev/null | grep -q 'INTERP'; then
        echo "ERROR: $bin is dynamically linked (has INTERP). Initramfs has no ld-linux! Rebuild statically." >&2
        exit 1
    fi
done

install -m 0755 "$BUSYBOX_BIN" "$INITRD_DIR/bin/busybox"
for app in sh ash mount umount mv sync awk sed grep sleep usleep mkdir cat ls dirname basename; do
    ln -sf /bin/busybox "$INITRD_DIR/bin/$app"
done
install -m 0755 "$KEXEC_BIN" "$INITRD_DIR/sbin/kexec"
install -m 0755 "$SCRIPT_DIR/init" "$INITRD_DIR/init"

(cd "$INITRD_DIR" && find . | cpio -o -H newc --quiet | xz -9 --check=crc32 > "$WORK_TMP/initrd.cpio.xz")

echo "[2/4] Configuring minimal loader kernel (zero NET/PCI/Wi-Fi)..."
LOADER_BUILD="$WORK_TMP/kbuild"
mkdir -p "$LOADER_BUILD"
make -C "$LINUX_SRC" O="$LOADER_BUILD" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- allnoconfig
"$LINUX_SRC/scripts/kconfig/merge_config.sh" -m -O "$LOADER_BUILD" "$LOADER_BUILD/.config" "$SCRIPT_DIR/loader.config"
echo "CONFIG_INITRAMFS_SOURCE=\"$WORK_TMP/initrd.cpio.xz\"" >> "$LOADER_BUILD/.config"
make -C "$LINUX_SRC" O="$LOADER_BUILD" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig

echo "[3/4] Compiling loader kernel & DTB (jobs=$JOBS)..."
make -C "$LINUX_SRC" O="$LOADER_BUILD" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j"$JOBS" Image qcom/ipq5322-re-cs-06.dtb

echo "[4/4] Packing kexec-loader.itb (config@mi01.6, OpenWrt U-Boot LZMA)..."
IMWRT_DIR="${IMWRT_DIR:-$(cd "$REPO_DIR/.." && pwd)/JDCloud-BE6500-RE-CS-06-immortalwrt}"
OPENWRT_LZMA="${OPENWRT_LZMA:-$IMWRT_DIR/staging_dir/host/bin/lzma}"
if [[ -x "$OPENWRT_LZMA" ]]; then
    "$OPENWRT_LZMA" e "$LOADER_BUILD/arch/arm64/boot/Image" -lc1 -lp2 -pb2 "$WORK_TMP/Image.lzma"
else
    python3 - "$LOADER_BUILD/arch/arm64/boot/Image" "$WORK_TMP/Image.lzma" << 'PY'
import lzma, struct, sys
raw = open(sys.argv[1], "rb").read()
comp = lzma.compress(
    raw,
    format=lzma.FORMAT_ALONE,
    filters=[{"id": lzma.FILTER_LZMA1, "dict_size": 8 * 1024 * 1024, "lc": 1, "lp": 2, "pb": 2}],
)
open(sys.argv[2], "wb").write(comp[:5] + struct.pack("<Q", len(raw)) + comp[13:])
PY
fi

# Assert LZMA header has exact uncompressed size (bytes 5..12 != ff..ff)
LZMA_HDR="$(hexdump -n 13 -v -e '13/1 "%02x"' "$WORK_TMP/Image.lzma")"
if [[ "$LZMA_HDR" == *ffffffffffffffff ]]; then
    echo "ERROR: LZMA header has unknown size (ff..ff), U-Boot will reject it: $LZMA_HDR" >&2
    exit 1
fi
echo "Verified U-Boot LZMA header: $LZMA_HDR"
DTB_FILE="$LOADER_BUILD/arch/arm64/boot/dts/qcom/ipq5322-re-cs-06.dtb"

sed -e "s|@IMAGE_LZMA@|$WORK_TMP/Image.lzma|g" \
    -e "s|@DTB_FILE@|$DTB_FILE|g" \
    "$SCRIPT_DIR/loader.its.in" > "$WORK_TMP/loader.its"

mkimage -f "$WORK_TMP/loader.its" "$OUT_DIR/kexec-loader.itb"

ITB_SIZE="$(stat -c%s "$OUT_DIR/kexec-loader.itb")"
echo "Built kexec-loader.itb: $ITB_SIZE bytes (limit: $MAX_ITB_BYTES bytes / 7168 KiB)"
if (( ITB_SIZE > MAX_ITB_BYTES )); then
    echo "ERROR: kexec-loader.itb ($ITB_SIZE bytes) exceeds 0:HLOS 7168 KiB limit!" >&2
    exit 1
fi

sha256sum "$OUT_DIR/kexec-loader.itb" > "$OUT_DIR/loader.sha256"
echo "Done: $OUT_DIR/kexec-loader.itb"
