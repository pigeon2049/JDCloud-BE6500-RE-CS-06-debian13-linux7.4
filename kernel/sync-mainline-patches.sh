#!/bin/bash
set -euo pipefail

# Sync IPQ5322/IPQ5332 out-of-tree patches and board DTS/DTSI files from
# JDCloud-BE6500-RE-CS-06-immortalwrt into kernel/patches/ and kernel/dts/
# so they can be tracked, audited, and dropped as upstream Linux merges them.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IMWRT_DIR="${IMWRT_DIR:-$(cd "$REPO_DIR/.." && pwd)/JDCloud-BE6500-RE-CS-06-immortalwrt}"
PATCH_SRC="${PATCH_SRC:-$IMWRT_DIR/target/linux/qualcommbe/patches-6.18}"
DTS_SRC="${DTS_SRC:-$IMWRT_DIR/target/linux/qualcommbe/dts}"

if [[ ! -d "$PATCH_SRC" || ! -d "$DTS_SRC" ]]; then
    echo "ERROR: ImmortalWRT patch/DTS directories not found under $IMWRT_DIR" >&2
    exit 1
fi

PATCH_DST="$SCRIPT_DIR/patches"
DTS_DST="$SCRIPT_DIR/dts"

mkdir -p "$PATCH_DST" "$DTS_DST"
rm -f "$PATCH_DST/"*.patch "$PATCH_DST/series" "$DTS_DST/"*.dts "$DTS_DST/"*.dtsi

echo "[1/2] Syncing qualcommbe patch queue..."
count=0
for p in "$PATCH_SRC/"*.patch; do
    [[ -f "$p" ]] || continue
    base="$(basename "$p")"
    cp -f "$p" "$PATCH_DST/$base"
    echo "$base" >> "$PATCH_DST/series"
    count=$((count + 1))
done

echo "[2/2] Syncing JDCloud RE-CS-06 DTS/DTSI..."
for f in ipq5322-re-cs-06.dts ipq5332-common.dtsi ipq5332-common-qca8386.dtsi ipq5332-common-wifi.dtsi; do
    if [[ ! -f "$DTS_SRC/$f" ]]; then
        echo "ERROR: Missing DTS file: $DTS_SRC/$f" >&2
        exit 1
    fi
    cp -f "$DTS_SRC/$f" "$DTS_DST/$f"
done

echo "Synced $count patches and 4 DTS/DTSI files into $SCRIPT_DIR/{patches,dts}."
