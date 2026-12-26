#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="${OUT_DIR:-$REPO_DIR/out}"

echo "=== [1/3] Building Mainline Linux .deb + firmware ==="
OUT_DIR="$OUT_DIR" "$REPO_DIR/kernel/build-kernel.sh" --mainline

echo "=== [2/3] Building Minimal FIT kexec-loader (0:HLOS <= 7168 KiB) ==="
OUT_DIR="$OUT_DIR" "$REPO_DIR/loader/build-loader.sh"

echo "=== [3/3] Building Debian 13 (Trixie) ARM64 rootfs ==="
OUT_DIR="$OUT_DIR" "$REPO_DIR/rootfs/build-rootfs.sh"

echo "=== Build Summary ($OUT_DIR) ==="
ls -lh "$OUT_DIR"
cat "$OUT_DIR/loader.sha256" "$OUT_DIR/kernel.sha256" "$OUT_DIR/rootfs.sha256" 2>/dev/null || true
