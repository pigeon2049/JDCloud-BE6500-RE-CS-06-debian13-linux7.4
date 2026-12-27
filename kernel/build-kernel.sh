#!/bin/bash
set -euo pipefail

# Build JDCloud RE-CS-06 Linux kernel:
#   --mainline (default): Track upstream Linux git tree + kernel/patches + kernel/dts
#                         and package as a standard Debian .deb (/boot/ + /lib/modules/).
#   --legacy-fit        : Single-stage 7168 KiB FIT image via ImmortalWRT tree.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IMWRT_DIR="${IMWRT_DIR:-$(cd "$REPO_DIR/.." && pwd)/JDCloud-BE6500-RE-CS-06-immortalwrt}"
OUT_DIR="${OUT_DIR:-$REPO_DIR/out}"
LINUX_REPO="${LINUX_REPO:-https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git}"
LINUX_REF="${LINUX_REF:-v7.4}"
LINUX_SRC="${LINUX_SRC:-$REPO_DIR/build/linux-mainline}"
JOBS="${JOBS:-$(nproc)}"
MODE="mainline"

for arg in "$@"; do
    case "$arg" in
        --mainline) MODE="mainline" ;;
        --legacy-fit) MODE="legacy-fit" ;;
        *) echo "Usage: $0 [--mainline | --legacy-fit]" >&2; exit 2 ;;
    esac
done

if (( JOBS > 16 )); then
    JOBS=16
fi

mkdir -p "$OUT_DIR"

if [[ "$MODE" == "legacy-fit" ]]; then
    MAX_ITB_BYTES=7340032
    [[ -d "$IMWRT_DIR" ]] || { echo "ERROR: ImmortalWRT source not found: $IMWRT_DIR" >&2; exit 1; }
    pushd "$IMWRT_DIR" >/dev/null
    [[ -f .config ]] || cp configs/jdcloud-re-cs-06-btf.config .config
    while IFS= read -r line; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        sym="${line%%=*}"
        kopt="CONFIG_KERNEL_${sym#CONFIG_}"
        grep -qE "^(${kopt}|${sym})=" .config || echo "${kopt}=y" >> .config
    done < "$SCRIPT_DIR/fragment-debian.config"
    make defconfig
    make -j"$JOBS" target/linux/compile
    LINUX_BUILD_DIR="$(find build_dir/target-aarch64* -maxdepth 2 -type d -name 'linux-6.18*' | head -n1)"
    K_DIR="$(find "$LINUX_BUILD_DIR" -maxdepth 1 -type d -name 'linux-6.18.*' | head -n1)"
    "$K_DIR/scripts/kconfig/merge_config.sh" -m -O "$K_DIR" "$K_DIR/.config" "$SCRIPT_DIR/fragment-debian.config"
    make -j"$JOBS" target/linux/compile
    IMAGE_BIN="$(find "$LINUX_BUILD_DIR" -maxdepth 2 -name 'Image' -type f | head -n1)"
    DTB_FILE="$(find "$LINUX_BUILD_DIR" -maxdepth 4 -name 'ipq5322-re-cs-06.dtb' -type f | head -n1)"
    WORK_TMP="$(mktemp -d)"
    trap 'rm -rf "$WORK_TMP"' EXIT
    lzma -c -9 "$IMAGE_BIN" > "$WORK_TMP/Image.lzma"
    sed -e "s|@IMAGE_LZMA@|$WORK_TMP/Image.lzma|g" -e "s|@DTB_FILE@|$DTB_FILE|g" \
        "$SCRIPT_DIR/kernel.its.in" > "$WORK_TMP/kernel.its"
    PATH="$IMWRT_DIR/staging_dir/host/bin:$PATH" mkimage -f "$WORK_TMP/kernel.its" "$OUT_DIR/kernel.itb"
    ITB_SIZE="$(stat -c%s "$OUT_DIR/kernel.itb")"
    (( ITB_SIZE <= MAX_ITB_BYTES )) || { echo "ERROR: kernel.itb ($ITB_SIZE) > 7168 KiB" >&2; exit 1; }
    popd >/dev/null
    exit 0
fi

# === Mainline Linux + .deb Mode ===
if [[ ! -d "$SCRIPT_DIR/patches" || ! -f "$SCRIPT_DIR/patches/series" ]]; then
    echo "[0/6] Syncing out-of-tree patches & DTS from ImmortalWRT..."
    IMWRT_DIR="$IMWRT_DIR" "$SCRIPT_DIR/sync-mainline-patches.sh"
fi

echo "[1/6] Preparing mainline Linux source ($LINUX_REF)..."
mkdir -p "$(dirname "$LINUX_SRC")"
if [[ ! -f "$LINUX_SRC/Makefile" ]]; then
    git clone --depth=1 --branch "$LINUX_REF" "$LINUX_REPO" "$LINUX_SRC"
fi

pushd "$LINUX_SRC" >/dev/null
if [[ "${SKIP_PATCHES:-0}" != "1" ]]; then
    if [[ "$LINUX_REF" == v7.4* || "$LINUX_REF" == 7.4* ]] && [[ -d "$SCRIPT_DIR/patches-7.4" ]]; then
        echo "[2/6] Applying Linux 7.4 IPQ53xx/PPE/QCA8386 port patch..."
        for p in "$SCRIPT_DIR/patches-7.4/"*.patch; do
            [[ -f "$p" ]] || continue
            if git apply --reverse --check "$p" 2>/dev/null; then
                echo "INFO: Patch already applied, skipping: $(basename "$p")"
            else
                git apply "$p"
            fi
        done
    else
        echo "[2/6] Applying IPQ53xx/PPE/QCA8386 patch queue & DTS..."
        while IFS= read -r p; do
            [[ -z "$p" || "$p" == \#* ]] && continue
            if git apply --reverse --check "$SCRIPT_DIR/patches/$p" 2>/dev/null; then
                echo "INFO: Patch already applied, skipping: $p"
            else
                git apply "$SCRIPT_DIR/patches/$p"
            fi
        done < "$SCRIPT_DIR/patches/series"
        cp -f "$SCRIPT_DIR/dts/"*.dts* arch/arm64/boot/dts/qcom/
        if ! grep -qF 'ipq5322-re-cs-06.dtb' arch/arm64/boot/dts/qcom/Makefile; then
            echo 'dtb-$(CONFIG_ARCH_QCOM) += ipq5322-re-cs-06.dtb' >> arch/arm64/boot/dts/qcom/Makefile
        fi
    fi
elif [[ ! -f arch/arm64/boot/dts/qcom/ipq5322-re-cs-06.dts && -d "$SCRIPT_DIR/dts" ]]; then
    cp -f "$SCRIPT_DIR/dts/"*.dts* arch/arm64/boot/dts/qcom/
    if ! grep -qF 'ipq5322-re-cs-06.dtb' arch/arm64/boot/dts/qcom/Makefile; then
        echo 'dtb-$(CONFIG_ARCH_QCOM) += ipq5322-re-cs-06.dtb' >> arch/arm64/boot/dts/qcom/Makefile
    fi
fi

echo "[3/6] Configuring kernel..."
KBUILD_DIR="${KBUILD_DIR:-$REPO_DIR/build/kbuild-mainline}"
mkdir -p "$KBUILD_DIR"
make O="$KBUILD_DIR" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- defconfig
FRAGMENTS=("$SCRIPT_DIR/config-mainline-router.fragment")
[[ "${ENABLE_CONTAINERS:-1}" == "1" ]] && FRAGMENTS+=("$SCRIPT_DIR/config-containers.fragment")
[[ "${ENABLE_USB_STORAGE:-1}" == "1" ]] && FRAGMENTS+=("$SCRIPT_DIR/config-storage-usb.fragment")
FRAGMENTS+=("$SCRIPT_DIR/config-observability-performance.fragment" "$SCRIPT_DIR/config-router-complete.fragment")
./scripts/kconfig/merge_config.sh -m -O "$KBUILD_DIR" "$KBUILD_DIR/.config" "${FRAGMENTS[@]}"
make O="$KBUILD_DIR" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig

echo "[4/6] Compiling Image, modules, and ipq5322-re-cs-06.dtb (jobs=$JOBS)..."
make O="$KBUILD_DIR" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j"$JOBS" Image modules qcom/ipq5322-re-cs-06.dtb

KVER="$(cat "$KBUILD_DIR/include/config/kernel.release")"
echo "[5/6] Packaging linux-image-jdcloud-re-cs-06_${KVER}_arm64.deb..."
PKG_DIR="$(mktemp -d)"
trap 'rm -rf "$PKG_DIR"' EXIT

mkdir -p "$PKG_DIR/DEBIAN" "$PKG_DIR/boot/dtb-$KVER/qcom"
install -m 0644 "$KBUILD_DIR/arch/arm64/boot/Image" "$PKG_DIR/boot/vmlinuz-$KVER"
install -m 0644 "$KBUILD_DIR/arch/arm64/boot/dts/qcom/ipq5322-re-cs-06.dtb" "$PKG_DIR/boot/dtb-$KVER/qcom/ipq5322-re-cs-06.dtb"
make O="$KBUILD_DIR" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- INSTALL_MOD_PATH="$PKG_DIR" modules_install
rm -f "$PKG_DIR/lib/modules/$KVER/build" "$PKG_DIR/lib/modules/$KVER/source"

cat << EOF > "$PKG_DIR/DEBIAN/control"
Package: linux-image-jdcloud-re-cs-06
Version: ${KVER}-1
Architecture: arm64
Maintainer: Homelab <root@localhost>
Section: kernel
Priority: optional
Description: Mainline Linux kernel ($KVER) for JDCloud BE6500 RE-CS-06
EOF

cat << EOF > "$PKG_DIR/DEBIAN/postinst"
#!/bin/sh
set -e
depmod -a "$KVER"
if [ -x /usr/local/sbin/jdcloud-update-extlinux ]; then
    /usr/local/sbin/jdcloud-update-extlinux "$KVER"
fi
EOF
chmod 0755 "$PKG_DIR/DEBIAN/postinst"

DEB_OUT="$OUT_DIR/linux-image-jdcloud-re-cs-06_${KVER}_arm64.deb"
dpkg-deb --build --root-owner-group "$PKG_DIR" "$DEB_OUT"

echo "[6/6] Exporting firmware.tar.gz (ath12k + regulatory.db)..."
FW_TMP="$(mktemp -d)"
mkdir -p "$FW_TMP/usr/lib/firmware"
if [[ -d "$IMWRT_DIR/build_dir/target-aarch64_cortex-a53_musl/root-qualcommbe/lib/firmware" ]]; then
    cp -a "$IMWRT_DIR/build_dir/target-aarch64_cortex-a53_musl/root-qualcommbe/lib/firmware/"* "$FW_TMP/usr/lib/firmware/"
fi
IPQ_WIFI_BIN="$(find "$IMWRT_DIR/package/firmware/ipq-wifi/src" -name '*re-cs-06*' -type f | head -n1 || true)"
if [[ -n "$IPQ_WIFI_BIN" ]]; then
    mkdir -p "$FW_TMP/usr/lib/firmware/ath12k/IPQ5332/hw1.0"
    cp -f "$IPQ_WIFI_BIN" "$FW_TMP/usr/lib/firmware/ath12k/IPQ5332/hw1.0/" || true
fi
tar -czf "$OUT_DIR/firmware.tar.gz" -C "$FW_TMP" .
rm -rf "$FW_TMP"

sha256sum "$DEB_OUT" "$OUT_DIR/firmware.tar.gz" > "$OUT_DIR/kernel.sha256"
popd >/dev/null
echo "Done: $DEB_OUT"
