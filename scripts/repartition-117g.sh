#!/bin/sh
set -eu

# Safely merge mmcblk0p26..p29 into a single 117 GiB 4 MiB-aligned ext4 partition (debian_rootfs)
# WITHOUT touching p1..p22, p24 (rootfs_1), or p25 (factory MAC partition).
# POSIX /bin/sh compatible for ImmortalWRT ash. Default mode is --dry-run.

APPLY=0
BACKUP_DIR="/tmp/jdcloud-migration-backup"

for arg in "$@"; do
    case "$arg" in
        --apply) APPLY=1 ;;
        --dry-run) APPLY=0 ;;
        *) echo "Usage: $0 [--dry-run | --apply]" >&2; exit 2 ;;
    esac
done

board="$(cat /tmp/sysinfo/board_name 2>/dev/null || true)"
if [ "$board" != "jdcloud,re-cs-06" ]; then
    echo "ERROR: Unexpected board '$board' (expected 'jdcloud,re-cs-06'). Aborting." >&2
    exit 1
fi

for cmd in sgdisk mkfs.ext4 dd hexdump awk; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: Missing required tool '$cmd'" >&2; exit 1; }
done

get_part_attr() {
    cat "/sys/class/block/mmcblk0p${1}/${2}" 2>/dev/null || true
}

get_part_name() {
    sed -n 's/^PARTNAME=//p' "/sys/class/block/mmcblk0p${1}/uevent" 2>/dev/null || true
}

# Verify critical immutable partitions
[ "$(get_part_name 21)" = "0:HLOS" ]   || { echo "ERROR: p21 is not 0:HLOS" >&2; exit 1; }
[ "$(get_part_name 22)" = "0:HLOS_1" ] || { echo "ERROR: p22 is not 0:HLOS_1" >&2; exit 1; }
[ "$(get_part_name 23)" = "rootfs" ]   || { echo "ERROR: p23 is not rootfs" >&2; exit 1; }
[ "$(get_part_name 24)" = "rootfs_1" ] || { echo "ERROR: p24 is not rootfs_1" >&2; exit 1; }
[ "$(get_part_name 25)" = "factory" ]  || { echo "ERROR: p25 is not factory" >&2; exit 1; }

p25_start="$(get_part_attr 25 start)"
p25_size="$(get_part_attr 25 size)"
if [ "$p25_start" != "4545570" ] || [ "$p25_size" != "512" ]; then
    echo "ERROR: p25 (factory) sector layout mismatch ($p25_start / $p25_size). Aborting." >&2
    exit 1
fi

# Verify Slot B rescue readiness (0:HLOS_1 FIT magic)
p22_magic="$(dd if=/dev/mmcblk0p22 bs=4 count=1 2>/dev/null | hexdump -v -e '4/1 "%02x"')"
if [ "$p22_magic" != "d00dfeed" ]; then
    echo "ERROR: Slot B (p22 0:HLOS_1) does not contain a valid FIT image (magic=$p22_magic). Flash rescue Slot B first!" >&2
    exit 1
fi

NEW_START=4546560   # 4 MiB aligned after p25 (ends at 4546081)
NEW_END=244250623   # End of usable eMMC sectors

echo "=== Repartition Plan (p1..p25 untouched) ==="
echo "  Backup GPT & /opt data -> $BACKUP_DIR"
echo "  Delete: p26 (plugin), p27 (log), p28 (swap), p29"
echo "  Create: p26 start=$NEW_START end=$NEW_END (~117 GiB) name=debian_rootfs ext4 (-L debian-rootfs)"

if [ "$APPLY" -eq 0 ]; then
    echo "[DRY-RUN] No changes written. Re-run with --apply to execute."
    exit 0
fi

mkdir -p "$BACKUP_DIR"
echo "[1/4] Backing up GPT partition table..."
sgdisk --backup="$BACKUP_DIR/gpt-backup.bin" /dev/mmcblk0

if mountpoint -q /opt 2>/dev/null || awk '$2 == "/opt" {found=1} END {exit !found}' /proc/mounts; then
    echo "[2/4] Backing up /opt data (excluding swapfile)..."
    mkdir -p "$BACKUP_DIR/opt"
    for item in www ydyun-client; do
        [ -e "/opt/$item" ] && cp -a "/opt/$item" "$BACKUP_DIR/opt/"
    done
    for item in /opt/zram-kernel-backup-*; do
        [ -e "$item" ] && cp -a "$item" "$BACKUP_DIR/opt/"
    done
    swapoff /opt/swapfile 2>/dev/null || true
    umount /opt
fi

echo "[3/4] Updating GPT partitions p26..p29 -> single p26 (debian_rootfs)..."
sgdisk -d 29 -d 28 -d 27 -d 26 \
    -n "26:${NEW_START}:${NEW_END}" \
    -c "26:debian_rootfs" \
    -t "26:8300" \
    /dev/mmcblk0

partprobe /dev/mmcblk0 2>/dev/null || blockdev --rereadpt /dev/mmcblk0 2>/dev/null || true
sleep 2

echo "[4/4] Formatting /dev/mmcblk0p26 as ext4..."
mkfs.ext4 -F -L debian-rootfs -E lazy_itable_init=0,lazy_journal_init=0 /dev/mmcblk0p26

echo "Done. GPT backup saved at $BACKUP_DIR/gpt-backup.bin"
sgdisk -p /dev/mmcblk0 | tail -n 12
