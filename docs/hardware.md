# Hardware Identification — Sierra Wireless AirLink XR80

This page documents the XR80's host hardware as reverse-engineered for the
mainline-Linux + OpenWrt port: the SoC, the board, the eMMC/flash layout, the
I2C GPIO expanders, and the RCW / SerDes / PHY topology. Everything here is
distilled from the stock boot flash, the stock kernel device tree, and live
probing of a running unit.

Note: the cellular modem (a Qualcomm-based M.2 module) and the low-power
management radio are separate subsystems on their own buses. This document
covers only the **host** application processor and its board.

## SoC and board

| Item | Value |
|---|---|
| SoC | NXP Layerscape **LS1043A** |
| CPU | 4× ARM Cortex-A53, ARMv8-A (arm64) |
| Chassis | 2.1, sysclk 100 MHz |
| Platform/CCB clock | ~400 MHz (bus ~200 MHz) |
| DDR | ~1600 MT/s, 1 GB at physical `0x8000_0000` |
| Board name | **"lexus-medium"** ("Lexus Medium Board") |
| Bootloader | **U-Boot 2018.09** (NXP Yocto fork, aarch64) |
| Vendor MAC OUI | `00:14:3E` (Sierra Wireless) |

The LS1043A is close to the NXP LS1043A-RDB reference design, which is why a
mainline device tree derived from the RDB adapts cleanly.

## Boot chain

Boot flows RCW → PBL → U-Boot → kernel. The RCW selects **QSPI NOR** as the
boot source. U-Boot's environment lives in the SPI-NOR flash, and the kernel
plus root filesystem live on the eMMC.

Secure boot (NXP CSF/ESBC) is present but **conditional**: every
`esbc_validate` call is gated on a `secureboot` environment variable, so on a
unit whose ITS fuse is unblown, signature validation is effectively skipped.

## Storage: eMMC (mmcblk0)

The real firmware — bootloader payloads, kernels, root filesystems, config —
lives on the on-board eMMC. Stock firmware runs an A/B "codeset" scheme and
boots from **p1** (`root=/dev/mmcblk0p1`).

| Partition | Size | Role (stock) | Notes |
|---|---|---|---|
| `mmcblk0p1` | ~384 MB | Active stock rootfs | Stock boots here; left untouched by our port |
| `mmcblk0p2` | ~384 MB | Redundant A/B rootfs slot | **Repurposed** for our OpenWrt rootfs (reversible) |
| `mmcblk0p3` | ~2 GB | `/mnt/overlay` | Stock overlay storage |
| `mmcblk0p4` | ~902 MB | `/mnt/user` | User data; used as boot-file staging (`/xr80boot/`) |
| `mmcblk0p5` | ~1 MB | tiny | — |
| `mmcblk0p6` | ~1 MB | tiny | — |

Our OpenWrt image is written to **p2** so the stock system on p1 stays intact
and recoverable.

## Storage: SPI-NOR (QSPI)

A Winbond W25Q32JW (4 MB) SPI-NOR on the QuadSPI controller
(`spi@1550000`) holds the RCW/PBL, U-Boot, and the **U-Boot environment**
(redundant copies, CRC32-protected). This is the flash the SoC boots from.
Persistent U-Boot variables for our port are saved here.

## I2C GPIO expanders (4× PCAL6524 on i2c0)

Board-level power, resets, and indicators are driven by four **NXP PCAL6524**
24-bit I2C GPIO expanders on the first I2C controller, `i2c@2180000` (i2c0),
at addresses **0x20–0x23**. Each expander's `gpio-line-names` in the stock DTB
documents its wiring:

| Addr | Role | Representative lines |
|---|---|---|
| **0x20** | Wi-Fi / BT / LPWA / GNSS-antenna power & resets | `WIFI_*`, `BT_SHUTD_N`, `LPWA_*`, `DRAM_S3/S5_SUSPEND`, `ADC_RANGE_SEL_*` |
| **0x21** | **Front-panel LEDs** (+ a few misc GPIOs) | `*_BLU/GRN/RED_LED` for GNSS/BT/WIFI/NET/SIG/ACT/PWR |
| **0x22** | M.2 modem / USB hub / SIM mux / TPM / eMMC reset | `M2_*`, `USB_HUB_RESET_N`, `SIM_MUX_EN_N`, `TPM_RST_N`, `EMMC_RESET_N` |
| **0x23** | **Ethernet + CPU power control** | `ETH_1G_EN`, `ETH_5G_EN/DISABLE/RESET_N`, `ETH_PHY1/2_RST`, `CPU_MAIN_PWR_OFF`, `MCU_RST`, `GNSS_*` |

Two lines are load-bearing for the network port:

- **0x23** carries the Ethernet power/reset lines. The **5G PHY** control sits
  at line offsets **7/8/9** (`ETH_5G_EN`, `ETH_5G_DISABLE`, `ETH_5G_RESET_N`);
  the two 1G PHY resets are offsets 10/11 (`ETH_PHY1_RST`, `ETH_PHY2_RST`);
  and `ETH_1G_EN` (offset 6) gates the `v_eth_3v3` rail the 1G PHYs need.
- **0x21** carries the front-panel LEDs at line offsets **0–17**. The full
  per-pin color/polarity map is in **[docs/front-panel-leds.md](front-panel-leds.md)**.

A fifth PCAL6524 (also at address 0x22) lives on the **second** I2C controller
`i2c@2190000` (i2c1) and is input-only — hardware-ID straps, SIM-present and
push-button sense lines.

## Supervisor MCU (STM32G070)

A companion **STMicro STM32G070** supervisor MCU sits on i2c0 at address
**0x42**. It is *not* a device-tree node — it is spoken to as a raw SMBus
device. It must be kept alive with a periodic ADC-poll handshake or it resets
the host after roughly 290 seconds. See
**[docs/mcu-keepalive.md](mcu-keepalive.md)**.

## RTC

A **NXP PCF85263** real-time clock is on i2c1 (`i2c@2190000`) at address
**0x51**. (This is distinct from the RDB-inherited RTC on i2c0.)

## RCW / SerDes / PHY topology

The RCW sets **`SRDS_PRTCL_S1 = 0x1555`**. This value is not in the LS1043A-RDB
SerDes table, so stock U-Boot prints `Invalid SerDes protocol 0x1555` and
`PHY reset timed out` — harmless noise that does **not** block boot.

Decoded against the actual board wiring, the network topology is:

| Port | FMan MAC | Mode | PHY | Bus / addr |
|---|---|---|---|---|
| 1G copper #1 | DTSEC3 (`ethernet@e4000`, PRIME) | **RGMII** | Qualcomm **AR8035** | `mdio@fc000`, addr 0x05 |
| 1G copper #2 | DTSEC4 (`ethernet@e6000`) | **RGMII** | Qualcomm **AR8035** | `mdio@fc000`, addr 0x06 |
| 5G/10G | TGEC1 (`ethernet@f0000`) | XGMII (XFI) | Aquantia **AQR114C** (C45) | `mdio@fd000`, addr 0x00 |

Key consequence: **the two 1G ports are plain RGMII and use no SerDes lane** —
they need only FMan + DPAA + firmware and the PCAL6524 reset GPIOs. The single
SerDes lane that `0x1555` selects is used exclusively by the multi-gig
(5G/10G) port. Full details of the networking bring-up are in
**[docs/networking.md](networking.md)**.

## See also

- [docs/front-panel-leds.md](front-panel-leds.md) — front-panel LED pin map (PCAL6524 0x21, offsets 0–17)
- [docs/mcu-keepalive.md](mcu-keepalive.md) — STM32G070 supervisor keepalive handshake
- [docs/networking.md](networking.md) — FMan/DPAA, RGMII 1G, and AQR114C 5G bring-up
