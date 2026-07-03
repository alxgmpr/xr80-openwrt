# Mainline Linux + OpenWrt on the Sierra Wireless AirLink XR80

<!-- After creating the GitHub repo, replace OWNER with your GitHub username/org. -->
[![CI](https://github.com/OWNER/xr80-openwrt/actions/workflows/ci.yml/badge.svg)](https://github.com/OWNER/xr80-openwrt/actions/workflows/ci.yml)

Run a modern **mainline Linux 6.6 kernel with OpenWrt 24.10** on the **Sierra Wireless AirLink
XR80** cellular router — persistently, from eMMC, with all three Ethernet ports, the RTC, and the
front-panel LEDs working, and the vendor's supervisor-MCU watchdog kept happy so the board stays
powered.

This is an independent reverse-engineering project on personally-owned hardware. **It ships only
original work** — build scripts, a device tree, small C helpers, and documentation. It contains
**no Sierra Wireless firmware or binaries**; you supply your own device. Please read
[`NOTICE.md`](NOTICE.md) (legal, safety, regulatory) before starting.

> ⚠️ **You need a serial console and you proceed at your own risk.** Nothing here is a hard brick —
> stock firmware stays untouched on eMMC `p1` and the boot path is reversible from U-Boot — but you
> are modifying a device with **cellular radios**; see [`NOTICE.md`](NOTICE.md).

## Status — what works

| Area | State |
|---|---|
| Boot: mainline 6.6.52 from eMMC, SMP, console, eMMC | ✅ persistent (root on eMMC `p2`, stock `p1` untouched) |
| Supervisor-MCU ~290 s reset | ✅ solved (`mcu_ka2` keepalive) — see [docs/mcu-keepalive.md](docs/mcu-keepalive.md) |
| 2× 1G Ethernet (AR8035, RGMII) | ✅ works (RX-delay fix) |
| 5G/10G port (Aquantia AQR114C) | ✅ works, 1Gbps/full, 0% loss; RJ45 link/act LEDs lit |
| OpenWrt: br-lan (all 3 ports) + DHCP + LuCI | ✅ plug any port, get a lease |
| Persistent RTC (PCF85263) | ✅ |
| Front-panel status LEDs (18, PCAL6524) | ✅ all controllable, correct colors + true-off — see [docs/front-panel-leds.md](docs/front-panel-leds.md) |
| Auto-boot OpenWrt on power-on | ✅ via a persistent U-Boot env var |
| Cellular modem / LPWA radios | ❌ not brought up (intentionally — see NOTICE) |
| USB host / USB storage | ❌ the USB-C port is a device/gadget port (no host) |

## Hardware at a glance

NXP **LS1043A** (4× Cortex-A53, arm64), board name **"lexus-medium"**, U-Boot 2018.09. Serial
console on **ttyLP0 (LPUART) @ 115200**. Full detail in [docs/hardware.md](docs/hardware.md).

## Repository layout

```
build/
  build_usb.sh        # self-contained builder: fetches the kernel, generates the DTS,
                      #   C helpers, kernel config, and aquantia driver patch inline,
                      #   and assembles the OpenWrt rootfs. Runs inside an arm64 container.
  tools/              # standalone diagnostic C helpers (reference)
    i2cpoke.c         #   poke a raw i2c device (used to map the LED/GPIO pins)
    mcu_ka2.c         #   the supervisor-MCU keepalive (canonical copy is inside build_usb.sh)
    mcu_ka2.initd     #   its procd service
dts/
  lexus-medium.dts    # the generated device tree, checked in for reading without building
scripts/
  fetch-openwrt-rootfs.sh   # download OpenWrt 24.10 rootfs (carve squashfs from the sdcard img)
  build.sh                  # docker wrapper around build/build_usb.sh
docs/                 # reverse-engineering reference (hardware, boot chain, MCU, net, LEDs)
```

## Prerequisites

- **Docker** with `linux/arm64` support (native on Apple Silicon; emulated on x86 — slower).
- A **3.3 V USB-UART adapter** wired to the XR80's LPUART console (ttyLP0, 115200 8N1).
- An **Ethernet** connection between the board and your machine (for TFTP bootstrap and, after
  flashing, SSH/LuCI).
- Basic tools: `curl`, `dd`, `gunzip`, `ssh`.

## 1. Build the images

```sh
scripts/fetch-openwrt-rootfs.sh     # -> build/openwrt-rootfs.sqsh (one-time upstream fetch)
scripts/build.sh                    # full kernel build in an arm64 container (takes a while)
```

Outputs in `build/out/`:

| file | what |
|---|---|
| `Image-v20` | mainline kernel Image (no initramfs; roots off eMMC `p2`) |
| `lexus-medium.dtb` | device tree |
| `xr80-rootfs.ext4` | persistent OpenWrt rootfs (ext4, label `XR80ROOT`) |

## 2. Get a root shell on the XR80 with eMMC access (bootstrap)

To *write* the eMMC the first time you need a running system on the board that has `/dev/mmcblk0`
access. The clean, exploit-free route is a **serial + U-Boot network boot**: interrupt autoboot at
the `=>` prompt and `tftpboot` a kernel + initramfs + dtb from a TFTP server on your laptop, landing
in a RAM OpenWrt root shell. The U-Boot environment, the autoboot quirk, and the exact `=>` command
sequences are documented in **[docs/boot-chain.md](docs/boot-chain.md)**.

(If you already have any root shell on the device with eMMC access — e.g. a prior OpenWrt install —
you can skip straight to step 3.)

## 3. Write the images to eMMC

The XR80 eMMC layout (see [docs/hardware.md](docs/hardware.md)): stock rootfs on `p1` (leave it
alone — this is your safety net), the redundant A/B slot `p2` (we repurpose it), and `p4` =
`/mnt/user` used for boot-file staging. From the root shell:

```sh
# kernel + dtb -> p4 (/mnt/user/xr80boot/)
mkdir -p /mnt/p4 && mount /dev/mmcblk0p4 /mnt/p4
mkdir -p /mnt/p4/xr80boot
cp Image-v20        /mnt/p4/xr80boot/Image
cp lexus-medium.dtb /mnt/p4/xr80boot/lexus-medium.dtb
sync

# rootfs -> p2  (streamed, e.g. over ssh: `cat xr80-rootfs.ext4 | ssh root@BOARD 'dd of=/dev/mmcblk0p2 bs=1M'`)
dd if=xr80-rootfs.ext4 of=/dev/mmcblk0p2 bs=1M
sync
```

> **Always back up any file on `p4` before overwriting it**, and never write to `p1`.

## 4. Make it auto-boot from eMMC

At the U-Boot `=>` prompt, define a custom boot command and point the stock boot path at it. This
U-Boot **resets `bootcmd` to its default every boot**, but *custom* variables persist in SPI-NOR, so
we override `launch_emmc_bootloader` instead. The exact commands (and the value that reverts to stock
auto-boot) are in **[docs/boot-chain.md](docs/boot-chain.md)**:

```
=> setenv xr80_boot 'run emmc_set_boot_part; mmc dev 0 0; ext4load mmc 0:4 ${load_addr} /xr80boot/Image; ext4load mmc 0:4 ${fdt_addr} /xr80boot/lexus-medium.dtb; setenv bootargs root=/dev/mmcblk0p2 rootwait rootfstype=ext4 earlycon=lpuart32,mmio32be,0x2950000 console=ttyLP0,115200 ignore_loglevel; booti ${load_addr} - ${fdt_addr}'
=> setenv launch_emmc_bootloader run xr80_boot
=> saveenv
=> reset
```

## 5. Verify

- The board boots OpenWrt, and the **front-panel power LED is solid green**.
- Plug your laptop into **any** Ethernet port → you get a DHCP lease on `192.168.1.0/24`.
- `ssh root@192.168.1.1` (or LuCI at `http://192.168.1.1`).
- `cat /proc/uptime` keeps climbing **past ~300 s** (the supervisor MCU is satisfied — the
  `mcu_ka2` service is running). If the board resets at ~290 s, `mcu_ka2` isn't running; see
  [docs/mcu-keepalive.md](docs/mcu-keepalive.md).
- The status LEDs: `green:net` solid on link, `green:activity` blinking on traffic; every LED is in
  `/sys/class/leds` and editable in LuCI → *System → LED Configuration*.

## Revert to stock

Nothing here touches stock firmware on `p1`. To go back to booting stock, restore the original
`launch_emmc_bootloader` value at the U-Boot prompt (the exact revert string is in
[docs/boot-chain.md](docs/boot-chain.md)) and `saveenv`. The "Hit any key to stop autoboot" trap
always recovers the board.

## Documentation / reverse-engineering notes

- [docs/hardware.md](docs/hardware.md) — SoC, board, eMMC/QSPI layout, the 4 PCAL6524 expanders, MCU, SerDes
- [docs/boot-chain.md](docs/boot-chain.md) — U-Boot env, the autoboot quirk, exact command sequences, revert
- [docs/mcu-keepalive.md](docs/mcu-keepalive.md) — the ~290 s supervisor reset and the keepalive fix
- [docs/networking.md](docs/networking.md) — the three Ethernet ports, PHY fixes, br-lan/DHCP
- [docs/front-panel-leds.md](docs/front-panel-leds.md) — the 18-LED PCAL6524 map and how they're driven

## Continuous integration

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) proves the build reproduces from a clean
checkout:

- **validate** (every push/PR) — script syntax and the C helpers compile.
- **build** (native `arm64` runner; also weekly and on-demand) — runs the exact
  `scripts/fetch-openwrt-rootfs.sh` → `scripts/build.sh` pipeline a stranger would run, confirms all
  three artifacts are produced, checks the checked-in `dts/lexus-medium.dts` still matches what the
  build generates, publishes the artifact **sha256sums** to the run summary, and uploads the images.

A green badge means the whole pipeline built from scratch against current upstream. Note the kernel
`Image` and ext4 rootfs are **not** bit-for-bit reproducible across runs (kernel build timestamp,
filesystem mtimes/UUID); the published checksums are per-run provenance, and the **device tree** is
the deterministic artifact that's gated for drift.

## License

GPL-2.0-or-later. See [`LICENSE`](LICENSE) and [`NOTICE.md`](NOTICE.md).
