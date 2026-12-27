#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="${OUT_DIR:-$REPO_DIR/out}"
STAGING_DIR="${STAGING_DIR:-$REPO_DIR/staging}"
SUITE="${SUITE:-trixie}"
ARCH="${ARCH:-arm64}"
MIRROR="${MIRROR:-http://deb.debian.org/debian}"
HOSTNAME_STR="${HOSTNAME_STR:-jdcloud-debian}"

if [[ $EUID -ne 0 ]]; then
    echo "ERROR: build-rootfs.sh must run as root (or under fakeroot/unshare)" >&2
    exit 1
fi

mkdir -p "$OUT_DIR"

PKGS="$(grep -vE '^\s*(#|$)' "$SCRIPT_DIR/packages.list" | tr '\n' ',' | sed 's/,$//')"
ROOTFS_DIR="$(mktemp -d)"
trap 'umount -R "$ROOTFS_DIR/proc" "$ROOTFS_DIR/sys" "$ROOTFS_DIR/dev" 2>/dev/null || true; rm -rf "$ROOTFS_DIR"' EXIT

echo "[1/6] Bootstrapping Debian $SUITE ($ARCH)..."
if command -v mmdebstrap >/dev/null 2>&1; then
    mmdebstrap --variant=minbase --arch="$ARCH" --include="$PKGS" "$SUITE" "$ROOTFS_DIR" "$MIRROR"
elif command -v debootstrap >/dev/null 2>&1; then
    debootstrap --arch="$ARCH" --variant=minbase --include="$PKGS" "$SUITE" "$ROOTFS_DIR" "$MIRROR"
else
    echo "ERROR: Neither mmdebstrap nor debootstrap is installed." >&2
    exit 1
fi

echo "[2/6] Installing mainline kernel .deb (or modules) and ath12k firmware..."
DEB_KERNEL="$(find "$OUT_DIR" -maxdepth 1 -name 'linux-image-jdcloud-re-cs-06_*_arm64.deb' | sort -V | tail -n1 || true)"
if [[ -n "$DEB_KERNEL" ]]; then
    cp -f "$DEB_KERNEL" "$ROOTFS_DIR/tmp/kernel.deb"
elif [[ -f "$OUT_DIR/modules.tar.gz" ]]; then
    tar -xzf "$OUT_DIR/modules.tar.gz" -C "$ROOTFS_DIR"
    KVER="$(find "$ROOTFS_DIR/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | head -n1 || true)"
    if [[ -n "$KVER" ]]; then
        depmod -b "$ROOTFS_DIR" "$KVER" || true
    fi
else
    echo "WARN: Neither kernel .deb nor modules.tar.gz found in $OUT_DIR."
fi

if [[ -f "$OUT_DIR/firmware.tar.gz" ]]; then
    tar --keep-directory-symlink -xzf "$OUT_DIR/firmware.tar.gz" -C "$ROOTFS_DIR"
else
    echo "WARN: $OUT_DIR/firmware.tar.gz not found; skipping firmware."
fi

echo "[3/6] Installing staged router binaries (honk-core / tailscale)..."
for bin in honk-core tailscale tailscaled; do
    if [[ -x "$STAGING_DIR/bin/$bin" ]]; then
        install -m 0755 "$STAGING_DIR/bin/$bin" "$ROOTFS_DIR/usr/bin/$bin"
        echo "  + installed $bin from staging/bin"
    fi
done

if [[ -d "$STAGING_DIR/honk-data" ]]; then
    mkdir -p "$ROOTFS_DIR/etc/honk/data" "$ROOTFS_DIR/usr/share/honk"
    cp -a "$STAGING_DIR/honk-data/"* "$ROOTFS_DIR/etc/honk/data/"
    cp -a "$STAGING_DIR/honk-data/"* "$ROOTFS_DIR/usr/share/honk/"
fi

echo "[4/6] Applying decoupled overlay/..."
rm -f "$ROOTFS_DIR/etc/resolv.conf"
if [[ -f "$REPO_DIR/overlay/etc/apt/sources.list.d/debian.sources" ]]; then
    rm -f "$ROOTFS_DIR/etc/apt/sources.list"
fi
cp -a "$REPO_DIR/overlay/." "$ROOTFS_DIR/"
find "$ROOTFS_DIR/etc/systemd" "$ROOTFS_DIR/etc/nftables.d" "$ROOTFS_DIR/etc/dnsmasq.d" \
     "$ROOTFS_DIR/etc/sysctl.d" "$ROOTFS_DIR/etc/udev/rules.d" "$ROOTFS_DIR/etc/apt" \
     "$ROOTFS_DIR/etc/honk" "$ROOTFS_DIR/etc/nginx" "$ROOTFS_DIR/etc/ssh/sshd_config.d" \
     -type d -exec chmod 0755 {} + 2>/dev/null || true
find "$ROOTFS_DIR/etc/systemd" "$ROOTFS_DIR/etc/nftables.d" "$ROOTFS_DIR/etc/dnsmasq.d" \
     "$ROOTFS_DIR/etc/sysctl.d" "$ROOTFS_DIR/etc/udev/rules.d" "$ROOTFS_DIR/etc/apt" \
     "$ROOTFS_DIR/etc/honk" "$ROOTFS_DIR/etc/nginx" "$ROOTFS_DIR/etc/ssh/sshd_config.d" \
     -type f -exec chmod 0644 {} + 2>/dev/null || true
chmod 0755 "$ROOTFS_DIR" "$ROOTFS_DIR/etc" "$ROOTFS_DIR/etc/ssh" "$ROOTFS_DIR/etc/ppp" "$ROOTFS_DIR/etc/ppp/peers" "$ROOTFS_DIR/etc/modules-load.d" "$ROOTFS_DIR/usr" "$ROOTFS_DIR/usr/local" "$ROOTFS_DIR/usr/local/sbin" "$ROOTFS_DIR/usr/local/bin" 2>/dev/null || true
chmod 0755 "$ROOTFS_DIR/usr/local/bin/jdcloud-rps.sh" "$ROOTFS_DIR/usr/local/bin/jdcloud-led-pppoe.sh" "$ROOTFS_DIR/usr/local/bin/jdcloud-ipv6-pd-deprecate.pl" "$ROOTFS_DIR/usr/local/bin/jdcloud-ipv6-pd-watch-loop.sh" "$ROOTFS_DIR/usr/local/bin/jdcloud-ntp-sync.sh" "$ROOTFS_DIR/etc/ppp/ip-up.d/99-led" "$ROOTFS_DIR/etc/ppp/ip-up.d/90-ntp-sync" "$ROOTFS_DIR/etc/ppp/ip-down.d/99-led" 2>/dev/null || true
chmod 0644 "$ROOTFS_DIR/etc/nftables.conf" "$ROOTFS_DIR/etc/fstab" "$ROOTFS_DIR/etc/hosts" "$ROOTFS_DIR/etc/resolv.conf" "$ROOTFS_DIR/etc/ld-musl-aarch64.path" 2>/dev/null || true
chmod 0600 "$ROOTFS_DIR/etc/ppp/peers/isp-pppoe" 2>/dev/null || true
chmod 0700 "$ROOTFS_DIR/root" 2>/dev/null || true
if [[ -d "$ROOTFS_DIR/root/.ssh" ]]; then
    chown -R 0:0 "$ROOTFS_DIR/root/.ssh"
    chmod 0700 "$ROOTFS_DIR/root/.ssh"
    chmod 0600 "$ROOTFS_DIR/root/.ssh/authorized_keys" 2>/dev/null || true
fi
chmod 0644 "$ROOTFS_DIR/etc/ssh/sshd_config.d/99-jdcloud-hardening.conf" 2>/dev/null || true
chmod 0755 "$ROOTFS_DIR/usr/local/sbin/jdcloud-update-extlinux" "$ROOTFS_DIR/etc/kernel/postinst.d/zz-jdcloud-extlinux" 2>/dev/null || true
if [[ -d "$REPO_DIR/staging/musl-lib" ]]; then
    mkdir -p "$ROOTFS_DIR/usr/local/lib/musl"
    cp -a "$REPO_DIR/staging/musl-lib/." "$ROOTFS_DIR/usr/local/lib/musl/"
    chown -R 0:0 "$ROOTFS_DIR/usr/local/lib/musl"
    chmod 0755 "$ROOTFS_DIR/usr/local/lib/musl"
fi

echo "[5/6] Configuring hostname, timezone, kernel .deb, and systemd services..."
echo "$HOSTNAME_STR" > "$ROOTFS_DIR/etc/hostname"
ln -sf /usr/share/zoneinfo/Asia/Shanghai "$ROOTFS_DIR/etc/localtime"

# Configure services via chroot (requires qemu-user-static on x86_64 host)
if ! chroot "$ROOTFS_DIR" /usr/bin/true; then
    echo "ERROR: Cannot chroot into $ARCH rootfs (check qemu-aarch64 binfmt / usr-merge /lib symlink)." >&2
    exit 1
fi
# Refresh APT metadata and upgrade all packages so a freshly flashed system
# needs no immediate apt-get update/upgrade.
echo "[5/6] Refreshing APT and upgrading packages inside rootfs..."
chroot "$ROOTFS_DIR" apt-get update
chroot "$ROOTFS_DIR" env DEBIAN_FRONTEND=noninteractive apt-get -y upgrade
chroot "$ROOTFS_DIR" env DEBIAN_FRONTEND=noninteractive apt-get -y dist-upgrade
# cron recommends a default MTA (exim4) + mailx; remove them to keep the router minimal
chroot "$ROOTFS_DIR" env DEBIAN_FRONTEND=noninteractive apt-get purge -y exim4-base exim4-config exim4-daemon-light bsd-mailx || true
chroot "$ROOTFS_DIR" apt-get -y autoremove || true
chroot "$ROOTFS_DIR" apt-get clean
if [[ -f "$ROOTFS_DIR/tmp/kernel.deb" ]]; then
    chroot "$ROOTFS_DIR" dpkg -i /tmp/kernel.deb
    KVER_DEB="$(find "$ROOTFS_DIR/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V | tail -n1 || true)"
    if [[ -n "$KVER_DEB" && -x "$ROOTFS_DIR/usr/local/sbin/jdcloud-update-extlinux" ]]; then
        chroot "$ROOTFS_DIR" /usr/local/sbin/jdcloud-update-extlinux "$KVER_DEB" || true
    fi
    rm -f "$ROOTFS_DIR/tmp/kernel.deb" "$ROOTFS_DIR/boot/.boot-try" "$ROOTFS_DIR/boot/.boot-pending" "$ROOTFS_DIR/boot/.boot-failed"
fi
chroot "$ROOTFS_DIR" systemctl enable \
    systemd-networkd.service \
    ssh.service \
    nftables.service \
    cron.service \
    dnsmasq.service \
    chrony.service \
    chrony-sync.timer \
    cpufreq-performance.service \
    jdcloud-boot-confirm.service \
    jdcloud-led-pppoe.service \
    jdcloud-ipv6-pd-event.service \
    jdcloud-ipv6-pd-watch.timer \
    ssh-keygen-firstboot.service || true

# Enable optional router services only if their binaries are staged
[[ -x "$ROOTFS_DIR/usr/bin/honk-core" ]] && chroot "$ROOTFS_DIR" systemctl enable honk.service || true
[[ -x "$ROOTFS_DIR/usr/bin/tailscaled" ]] && chroot "$ROOTFS_DIR" systemctl enable tailscaled.service || true

# Keep hostapd disabled by default (Wi-Fi handled by external APs)
chroot "$ROOTFS_DIR" systemctl disable hostapd.service 2>/dev/null || true
# Disable background apt timers to prevent unexpected RAM/CPU spikes on 950MB RAM
chroot "$ROOTFS_DIR" systemctl disable apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
chroot "$ROOTFS_DIR" systemctl mask systemd-resolved.service 2>/dev/null || true

# Clean apt caches and reset per-host identity before archiving
rm -rf "$ROOTFS_DIR/var/cache/apt/archives/"*.deb "$ROOTFS_DIR/var/lib/apt/lists/"*
rm -f "$ROOTFS_DIR/etc/ssh/ssh_host_"*
: > "$ROOTFS_DIR/etc/machine-id"

echo "[6/6] Packing rootfs archive..."
OUT_TAR="$OUT_DIR/debian-$SUITE-$ARCH-rootfs.tar.zst"
tar --numeric-owner --xattrs --acls -I 'zstd -19 -T0' -cf "$OUT_TAR" -C "$ROOTFS_DIR" .
sha256sum "$OUT_TAR" > "$OUT_DIR/rootfs.sha256"

echo "Done: $OUT_TAR ($(du -h "$OUT_TAR" | awk '{print $1}'))"
