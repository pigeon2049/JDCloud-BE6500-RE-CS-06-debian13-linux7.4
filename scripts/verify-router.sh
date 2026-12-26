#!/bin/bash
set -euo pipefail

echo "=== 1. OS & Kernel ==="
grep -E '^(PRETTY_NAME|VERSION_ID)=' /etc/os-release
uname -a
uptime

echo "=== 2. Systemd Health ==="
systemctl --failed --no-pager || true

echo "=== 3. Storage & Swap (117G rootfs + ZRAM) ==="
df -h /
swapon --show
free -m

echo "=== 4. CPU Governor & RPS ==="
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null || true
for f in /sys/class/net/br-lan/queues/rx-0/rps_cpus /sys/class/net/pppoe-wan/queues/rx-0/rps_cpus /sys/class/net/lan1/queues/rx-0/rps_cpus; do
    [[ -r "$f" ]] && echo "$f = $(cat "$f")"
done

echo "=== 5. Network Interfaces & IPv6 ==="
ip -br addr show dev br-lan
ip -br addr show dev pppoe-wan 2>/dev/null || echo "pppoe-wan not up yet"

echo "=== 6. nftables & Flow Offloading ==="
nft list flowtables inet jdcloud 2>/dev/null || echo "WARN: flowtable not loaded"

echo "=== 7. DNS & Honk ==="
systemctl is-active dnsmasq honk 2>/dev/null || true
for d in router.jdcloud.lan baidu.com google.com doubleclick.net; do
    echo "--- $d ---"
    dig +short +time=2 +tries=1 "$d" @127.0.0.1 || true
done

echo "=== 8. Wi-Fi Driver & Firmware Readiness ==="
ls -la /lib/firmware/ath12k/ 2>/dev/null || echo "WARN: ath12k firmware missing"
modinfo ath12k 2>/dev/null | head -n 5 || true

echo "=== 9. Bootloader State & SSH Hardening ==="
cat /boot/extlinux/extlinux.conf 2>/dev/null || echo "WARN: missing /boot/extlinux/extlinux.conf"
if [[ -e /boot/.boot-pending || -e /boot/.boot-failed ]]; then
    echo "WARN: boot marker present: $(ls -1 /boot/.boot-* 2>/dev/null)"
else
    echo "Boot state: confirmed (no .boot-pending / .boot-failed)"
fi
sshd -T 2>/dev/null | grep -E '^(passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication|permitrootlogin) ' || true
