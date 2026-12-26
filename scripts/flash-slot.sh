#!/bin/sh
set -eu

# Safe two-phase flashing and atomic Slot A cutover script for JDCloud RE-CS-06.
# POSIX /bin/sh compatible for ImmortalWRT ash.
# Usage:
#   flash-slot.sh --flash-rescue-slot-b <immortalwrt-kernel.itb> <immortalwrt-rootfs.squashfs>
#   flash-slot.sh --flash-debian-slot-a <kexec-loader.itb|kernel.itb> <debian-trixie-arm64-rootfs.tar.zst>
#   flash-slot.sh --rollback

MAX_ITB_BYTES=7340032 # 7168 KiB
BACKUP_OPT_DIR="/tmp/jdcloud-migration-backup/opt"

for cmd in dd hexdump sgdisk grep wc; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: Missing required tool '$cmd'" >&2; exit 1; }
done

verify_itb() {
    itb="$1"
    [ -f "$itb" ] || { echo "ERROR: Missing FIT image: $itb" >&2; exit 1; }
    sz="$(wc -c < "$itb" | tr -d ' ')"
    if [ "$sz" -gt "$MAX_ITB_BYTES" ]; then
        echo "ERROR: FIT image ($sz bytes) exceeds 7168 KiB ($MAX_ITB_BYTES bytes) limit!" >&2
        exit 1
    fi
    magic="$(dd if="$itb" bs=4 count=1 2>/dev/null | hexdump -v -e '4/1 "%02x"')"
    if [ "$magic" != "d00dfeed" ]; then
        echo "ERROR: Invalid FIT magic '$magic' in $itb" >&2
        exit 1
    fi
    if ! grep -aqF "config@mi01.6" "$itb"; then
        echo "ERROR: FIT image $itb does not contain config@mi01.6" >&2
        exit 1
    fi
    echo "Verified FIT: $itb ($sz bytes, magic=$magic, config@mi01.6 OK)"
}

extract_rootfs() {
    tarball="$1"
    dest="$2"
    for cmd in zstd tar; do
        command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: Missing required tool '$cmd'" >&2; exit 1; }
    done
    if tar --help 2>&1 | grep -q -- '--xattrs'; then
        zstd -dc "$tarball" | tar --numeric-owner --xattrs --acls -xf - -C "$dest"
    else
        echo "WARN: GNU tar with --xattrs/--acls not found; falling back to BusyBox tar"
        zstd -dc "$tarball" | tar --numeric-owner -xf - -C "$dest"
    fi
}

case "${1:-}" in
    --flash-rescue-slot-b)
        [ $# -eq 3 ] || { echo "Usage: $0 --flash-rescue-slot-b <kernel.itb> <rootfs.squashfs>" >&2; exit 2; }
        ITB="$2"
        SQFS="$3"
        verify_itb "$ITB"
        [ -f "$SQFS" ] || { echo "ERROR: Missing squashfs: $SQFS" >&2; exit 1; }
        echo "Flashing Slot B rescue (p22 0:HLOS_1 + p24 rootfs_1)..."
        dd if="$ITB" of=/dev/mmcblk0p22 bs=64k conv=fsync
        dd if="$SQFS" of=/dev/mmcblk0p24 bs=64k conv=fsync
        echo "Slot B rescue updated."
        ;;

    --flash-debian-slot-a)
        [ $# -eq 3 ] || { echo "Usage: $0 --flash-debian-slot-a <kexec-loader.itb> <rootfs.tar.zst>" >&2; exit 2; }
        ITB="$2"
        ROOTFS_TAR="$3"
        verify_itb "$ITB"
        [ -f "$ROOTFS_TAR" ] || { echo "ERROR: Missing rootfs tarball: $ROOTFS_TAR" >&2; exit 1; }

        p26_name="$(sed -n 's/^PARTNAME=//p' /sys/class/block/mmcblk0p26/uevent 2>/dev/null || true)"
        if [ "$p26_name" != "debian_rootfs" ] && [ "$p26_name" != "rootfs" ]; then
            echo "ERROR: p26 PARTNAME is '$p26_name' (expected 'debian_rootfs' or 'rootfs'). Run repartition-117g.sh first." >&2
            exit 1
        fi

        MNT="$(mktemp -d)"
        trap 'umount "$MNT" 2>/dev/null || true; rmdir "$MNT" 2>/dev/null || true' EXIT

        echo "[1/4] Mounting /dev/mmcblk0p26 and extracting Debian 13 rootfs..."
        mount /dev/mmcblk0p26 "$MNT"
        extract_rootfs "$ROOTFS_TAR" "$MNT"

        if [ -d "$BACKUP_OPT_DIR" ]; then
            echo "[2/4] Restoring /opt data into Debian rootfs..."
            mkdir -p "$MNT/opt"
            cp -a "$BACKUP_OPT_DIR/." "$MNT/opt/"
        fi

        sync
        umount "$MNT"

        echo "[3/4] Writing FIT loader/kernel ($ITB) to p21 (0:HLOS)..."
        dd if="$ITB" of=/dev/mmcblk0p21 bs=64k conv=fsync

        echo "[4/4] Atomically switching GPT rootfs pointer (p23 -> openwrt_bak, p26 -> rootfs)..."
        sgdisk -c "23:openwrt_bak" -c "26:rootfs" /dev/mmcblk0
        sync
        echo "Debian 13 Slot A flash complete (two-stage kexec-loader -> /boot/extlinux/extlinux.conf). Reboot to start Debian."
        ;;

    --rollback)
        echo "Rolling back GPT rootfs pointer (p23 -> rootfs, p26 -> debian_rootfs)..."
        sgdisk -c "23:rootfs" -c "26:debian_rootfs" /dev/mmcblk0
        sync
        echo "Rollback complete. Note: restore ImmortalWRT kernel to p21 (0:HLOS) if needed, or boot Slot B."
        ;;

    *)
        echo "Usage:"
        echo "  $0 --flash-rescue-slot-b <kernel.itb> <rootfs.squashfs>"
        echo "  $0 --flash-debian-slot-a <kexec-loader.itb> <rootfs.tar.zst>"
        echo "  $0 --rollback"
        exit 2
        ;;
esac
