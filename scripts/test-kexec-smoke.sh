#!/bin/bash
set -euo pipefail

# On-device kexec smoke test for JDCloud RE-CS-06.
# Run this once on the target hardware (with kexec-tools installed) BEFORE
# flashing kexec-loader.itb permanently into 0:HLOS, to verify IPQ5322 PSCI + kexec.

VMLINUZ="${1:-/boot/vmlinuz-current}"
DTB="${2:-/boot/dtb-current/qcom/ipq5322-re-cs-06.dtb}"
CMDLINE="${3:-console=ttyMSM0,115200n8 cnss2.bdf_pci1=0x2 root=PARTLABEL=rootfs rootfstype=ext4 rootwait}"

[[ -r "$VMLINUZ" ]] || { echo "ERROR: Kernel not found: $VMLINUZ" >&2; exit 1; }
[[ -r "$DTB" ]] || { echo "ERROR: DTB not found: $DTB" >&2; exit 1; }
command -v kexec >/dev/null 2>&1 || { echo "ERROR: kexec-tools not installed" >&2; exit 1; }

echo "Testing kexec -l with:"
echo "  Kernel : $VMLINUZ"
echo "  DTB    : $DTB"
echo "  Cmdline: $CMDLINE"

kexec -l "$VMLINUZ" --dtb="$DTB" --command-line="$CMDLINE"
echo "kexec -l succeeded! Unloading..."
kexec -u
echo "Smoke test stage 1 (load/unload) PASSED. To test full jump, run: kexec -l ... && kexec -e"
