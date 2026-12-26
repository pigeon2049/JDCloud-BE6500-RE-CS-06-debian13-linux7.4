#!/bin/bash
set -euo pipefail

# Prepare staging/loader/{busybox,kexec} (pure static arm64 ELF binaries)
# and optionally sync geoip.dat / geosite.dat into staging/honk-data/.
# Usage: ./scripts/prepare-staging.sh [--force]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IMWRT_DIR="${IMWRT_DIR:-$(cd "$REPO_DIR/.." && pwd)/JDCloud-BE6500-RE-CS-06-immortalwrt}"
STAGING_LOADER="${STAGING_LOADER:-$REPO_DIR/staging/loader}"
STAGING_HONK_DATA="${STAGING_HONK_DATA:-$REPO_DIR/staging/honk-data}"
KEXEC_VER="${KEXEC_VER:-2.0.31}"
KEXEC_URL="${KEXEC_URL:-https://kernel.org/pub/linux/utils/kernel/kexec/kexec-tools-${KEXEC_VER}.tar.xz}"
DEBIAN_MIRROR="${DEBIAN_MIRROR:-http://deb.debian.org/debian}"
JOBS="${JOBS:-$(nproc)}"
FORCE=0

for arg in "$@"; do
    case "$arg" in
        --force) FORCE=1 ;;
        *) echo "Usage: $0 [--force]" >&2; exit 2 ;;
    esac
done

mkdir -p "$STAGING_LOADER" "$STAGING_HONK_DATA"
WORK_TMP="$(mktemp -d)"
trap 'rm -rf "$WORK_TMP"' EXIT

echo "[1/3] Preparing static arm64 busybox..."
if [[ ! -x "$STAGING_LOADER/busybox" || "$FORCE" -eq 1 ]]; then
    if apt-cache show busybox-static:arm64 >/dev/null 2>&1; then
        (cd "$WORK_TMP" && apt-get download busybox-static:arm64)
        DEB_BB="$(find "$WORK_TMP" -name 'busybox-static*.deb' | head -n1)"
    else
        PKG_INDEX="$WORK_TMP/Packages.xz"
        curl -fsSL "$DEBIAN_MIRROR/dists/trixie/main/binary-arm64/Packages.xz" -o "$PKG_INDEX"
        xz -dc "$PKG_INDEX" > "$WORK_TMP/Packages"
        BB_PATH="$(awk '
            /^Package: busybox-static$/ { found=1; next }
            found && /^Filename:/ { print $2; exit }
            /^$/ { found=0 }
        ' "$WORK_TMP/Packages")"
        [[ -n "$BB_PATH" ]] || { echo "ERROR: Could not locate busybox-static arm64 in Debian trixie" >&2; exit 1; }
        DEB_BB="$WORK_TMP/busybox-static.deb"
        curl -fsSL "$DEBIAN_MIRROR/$BB_PATH" -o "$DEB_BB"
    fi
    dpkg-deb -x "$DEB_BB" "$WORK_TMP/bb"
    BB_SRC="$WORK_TMP/bb/usr/bin/busybox"
    [[ -x "$BB_SRC" ]] || BB_SRC="$WORK_TMP/bb/bin/busybox"
    install -m 0755 "$BB_SRC" "$STAGING_LOADER/busybox"
    echo "  + staged $STAGING_LOADER/busybox"
else
    echo "  = keeping existing $STAGING_LOADER/busybox"
fi

echo "[2/3] Building static arm64 kexec ($KEXEC_VER)..."
if [[ ! -x "$STAGING_LOADER/kexec" || "$FORCE" -eq 1 ]]; then
    command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 || {
        echo "ERROR: aarch64-linux-gnu-gcc not found (install gcc-aarch64-linux-gnu)" >&2
        exit 1
    }
    curl -fsSL "$KEXEC_URL" -o "$WORK_TMP/kexec-tools.tar.xz"
    tar -xf "$WORK_TMP/kexec-tools.tar.xz" -C "$WORK_TMP"
    pushd "$WORK_TMP/kexec-tools-${KEXEC_VER}" >/dev/null
    CC=aarch64-linux-gnu-gcc LDFLAGS="-static" ./configure \
        --host=aarch64-linux-gnu \
        --without-lzma \
        --without-zlib \
        --without-zstd \
        --without-xen
    make -j"$JOBS"
    aarch64-linux-gnu-strip build/sbin/kexec
    install -m 0755 build/sbin/kexec "$STAGING_LOADER/kexec"
    popd >/dev/null
    echo "  + staged $STAGING_LOADER/kexec"
else
    echo "  = keeping existing $STAGING_LOADER/kexec"
fi

echo "[3/3] Checking optional geoip.dat / geosite.dat in ImmortalWRT staging..."
if [[ -d "$IMWRT_DIR" ]]; then
    for dat in geoip.dat geosite.dat; do
        found="$(find "$IMWRT_DIR/staging_dir" "$IMWRT_DIR/build_dir" -name "$dat" -type f 2>/dev/null | head -n1 || true)"
        if [[ -n "$found" ]]; then
            cp -f "$found" "$STAGING_HONK_DATA/$dat"
            echo "  + synced $dat -> $STAGING_HONK_DATA/$dat"
        fi
    done
fi

echo "Done. Staging contents:"
ls -lh "$STAGING_LOADER" "$STAGING_HONK_DATA"
