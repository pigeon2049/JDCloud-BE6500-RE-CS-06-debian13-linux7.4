# JDCloud BE6500 (RE-CS-06) — Debian 13 (Trixie) ARM64 + Mainline Linux 7.4

Full **Debian 13 (`trixie`) `arm64`** router build for **JDCloud BE6500 (`RE-CS-06` / IPQ5332 + QCA8386)** running **Mainline Linux `7.4`**, using the entire eMMC root partition (`mmcblk0p26`, ~112 GiB) as a unified `/` with Docker/container, BBR, nftables flow offload, ZRAM, PPPoE, chrony, and Tailscale support.

---

## Hardware & Partition Layout

- **SoC**: Qualcomm IPQ5332 (4× Cortex-A53 @ 1.5 GHz, 950 MiB RAM, 128 GB eMMC)
- **Switch / PHY**: QCA8386 2.5GbE DSA switch (`switch`, `lan1`–`lan3`, `wan`) + QCA8084 PHYs via `qcom-ppe` + EDMA
- **Boot / Storage Layout (Factory GPT Preserved)**:
  - `p1..p20`, `p25` (`factory`): **Untouched** (SBL, QSEE, CDT, U-Boot/Breed, Wi-Fi FW, calibration MACs)
  - `p21` (`0:HLOS`, 7 MiB) / `p22` (`0:HLOS_1`, 7 MiB): Single-stage `lzma` FIT kernel (`debian-direct.itb`, `<= 7168 KiB`, `config@mi01.6`)
  - `p23` (`openwrt_bak`, 2 GiB): Optional secondary eMMC swap (`pri=10`)
  - `p26` (`rootfs`, ~112 GiB): Unified Debian 13 `ext4` rootfs (`PARTUUID=55d0f7bc-9a67-4f8e-84c0-eb599f3684d3`)

> **Important Boot Note**: U-Boot/Breed on this board loads a single-stage `<= 7168 KiB` FIT image from `0:HLOS` (`p21`). `kexec` from a minimal loader kernel has **not** been reliable on IPQ5332 hardware without UART debugging, so single-stage `debian-direct.itb` is the recommended production boot path.

---

## Key Features & Linux 7.4 Port Highlights

- **Mainline Linux `7.4` Port** ([`kernel/patches-7.4/0001-ipq5332-7.4-port.patch`](kernel/patches-7.4/0001-ipq5332-7.4-port.patch)):
  - Full IPQ5332 `qcom-ppe` / EDMA / MPPE / flowtable offload + QCA8386 DSA (`qca_4b` / `qca_8021q`) + QCA8084 PHY + `ipq-cmn-pll`
  - Built-in (`=y`) `CONFIG_QCOM_PPE`, `CONFIG_PCS_QCOM_IPQ9574`, `CONFIG_NET_DSA_QCA8K`, `CONFIG_QCA808X_PHY`, `CONFIG_LEDS_GPIO`, `CONFIG_PPP` to avoid boot race conditions
  - Sets `fw_devlink_flags = FW_DEVLINK_FLAGS_PERMISSIVE` in `drivers/base/core.c` to resolve the IPQ5332 `nsscc (39b00000.clock-controller)` ↔ `pcs (7a00000.ethernet-pcs)` cyclic clock deadlock
  - Updated `qcom_pas_*` remoteproc APIs for Linux `7.4`
- **Networking & Firewall**:
  - `systemd-networkd` (`br-lan` = `192.168.173.1/24`, `ConfigureWithoutCarrier=yes`, `RequiredForOnline=no`)
  - `systemd-networkd-wait-online` bounded to `--interface=br-lan --operational-state=degraded --timeout=5` so booting without cables never blocks `dnsmasq`
  - `nftables` (`10-flow-offload.nft`, `20-nat-forward.nft`, `30-tailscale.nft`) with hardware/software flow offload, explicit `192.168.173.0/24` SSH allow, and Tailscale UDP `41641` / `40000` (Peer Relay) + IPv4/IPv6 masquerade
  - `dnsmasq` (DHCP + local DNS, forwarding upstream to `127.0.0.1:2002`)
  - `pppoe-wan.service` (`rp-pppoe.so`, IPv4 + IPv6 RA/DHCPv6)
- **Memory, Time & Hardening**:
  - 512 MiB `zstd` ZRAM (`pri=100`) + optional 2 GiB eMMC swap on `p23` (`pri=10`)
  - `chrony` with numeric NTP servers (`203.107.6.88`, `120.25.115.20`, `114.118.7.161/163`) + `ntp.aliyun.com` / `ntp.tencent.com` / `ntp.ntsc.ac.cn` / `time.cloudflare.com` + `chrony-sync.timer` (handles RTC-less cold boots before DNS is ready)
  - Key-only SSH (`PermitRootLogin prohibit-password`, `PasswordAuthentication no`)
  - `99-no-debian-kernel` APT pin preventing accidental installation of incompatible generic Debian arm64 kernels
  - Isolated `/usr/local/lib/musl` + `/etc/ld-musl-aarch64.path` for optional OpenWrt musl binaries

---

## Pre-Build Configuration (Required)

Before building `rootfs`, edit these template files with your own credentials/keys:

1. **SSH Public Key** (required — password login is disabled):
   - `overlay/root/.ssh/authorized_keys`
2. **PPPoE Credentials** (if using PPPoE WAN):
   - `overlay/etc/ppp/peers/isp-pppoe` (`user` / `password`), then enable `pppoe-wan.service` on the route
3. **Optional Proxy (`honk-core`)**:
   - Place `honk-core` in `staging/bin/` (and musl libs in `staging/musl-lib/` if musl-linked)
   - Configure your subscription in `overlay/etc/honk/config.dae`

---

## Build Instructions (x86_64 Debian/Ubuntu Host or WSL2)

Install build dependencies:
```bash
sudo apt-get update
sudo apt-get install -y \
  gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu \
  bc bison flex libssl-dev libelf-dev dwarves \
  u-boot-tools device-tree-compiler cpio xz-utils zstd \
  mmdebstrap qemu-user-static binfmt-support python3 curl git
```

Build kernel & rootfs:
```bash
# 1. Build mainline Linux 7.4 + .deb + modules
./kernel/build-kernel.sh --mainline

# 2. Build Debian 13 (trixie) arm64 rootfs tarball
sudo ./rootfs/build-rootfs.sh
```

> To build a single-stage `<= 7168 KiB` `debian-direct.itb` FIT image from the compiled `Image` and `ipq5322-re-cs-06.dtb`, compress `Image` with LZMA1 (`dict_size=8MiB, lc=1, lp=2, pb=2`, exact 8-byte uncompressed size header) and pack with `kernel/kernel.its.in` via `mkimage`.

---

## Deployment Summary

1. Ensure `p26` (`PARTNAME=rootfs`, `PARTUUID=55d0f7bc-9a67-4f8e-84c0-eb599f3684d3`) is formatted `ext4` with label `rootfs` and unpack `debian-trixie-arm64-rootfs.tar.zst` + kernel modules + `ath12k` firmware onto `p26`.
2. Flash `debian-direct.itb` (`<= 7,340,032` bytes, FDT magic `0xd00dfeed`) to `mmcblk0p21` (`0:HLOS`) and `mmcblk0p22` (`0:HLOS_1`).
3. Keep `p1..p20` and `p25` (`factory`) untouched. Recovery is always available via Breed Web Failsafe.

---

## License

Kernel patches and device tree adaptations follow GPL-2.0-only (matching the Linux kernel). Repository scripts and systemd/nftables/networkd configuration templates are MIT-licensed.
