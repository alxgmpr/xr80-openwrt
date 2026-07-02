# Ethernet & Networking

The XR80 exposes three wired Ethernet ports. On mainline Linux they enumerate as
`eth0`, `eth1`, and `eth2`. This page covers the PHYs behind each port, the
mainline fixes needed to make them work, and the OpenWrt bridge/DHCP setup that
turns all three into one LAN.

The SoC is an NXP LS1043A; its Ethernet comes from the FMan/DPAA block, which is
already enabled in the arm64 `defconfig` (U-Boot uploads the FMan microcode, so
no firmware blob is needed on our side).

## The three ports

| iface | MAC (FMan)            | Link      | PHY                          | Notes                       |
|-------|----------------------|-----------|------------------------------|-----------------------------|
| eth0  | DTSEC3 (`ethernet@e4000`) | 1G RGMII | Qualcomm Atheros AR8035 (MDIO 0x5) | one of the two 1G RJ45 jacks |
| eth1  | DTSEC4 (`ethernet@e6000`) | 1G RGMII | Qualcomm Atheros AR8035 (MDIO 0x6) | the other 1G RJ45 jack      |
| eth2  | TGEC1  (`ethernet@f0000`) | 5G/10G (XFI SerDes) | Aquantia AQR114C (C45, `mdio@fd000` addr 0x0) | the front 5GbE "main LAN" jack |

The two 1G jacks are physically separate from the front 5G port. `eth2` runs over
the XFI SerDes lane (`SRDS_PRTCL_S1=0x1555`); the 1G ports are RGMII and use no
SerDes lane.

MAC addresses are pinned in the device tree via `local-mac-address` on each of
the three nodes. Without this, mainline's DPAA driver hands out a fresh random
MAC on every boot (`eth2` is the usual victim).

## 1G ports (AR8035) — the RGMII RX-delay fix

Out of the box the 1G ports would link but pass no received traffic: every RX
frame failed with `FM_FD_ERR_PHYSICAL` (rising `rx_errors`, TX fine, 100% ping
loss). The AR8035 needs its internal RGMII **RX** delay enabled. The device tree
requests `rgmii-id` (both TX and RX delay, as the stock 5.4 kernel used), but
mainline `phylink` normalizes `rgmii-id` down to `rgmii-txid` before handing the
mode to the PHY driver, so `at803x` disables the RX delay — and the 6.6 `at803x`
driver has no DT override to force it back.

The fix is a small patch to `at803x_config_init`: for any RGMII interface, call
`at803x_enable_rx_delay()` and `at803x_enable_tx_delay()` unconditionally. After
this, `rx_errors` stays at zero and traffic flows both ways (0% loss).

## 5G port (AQR114C) — power/reset GPIOs, driver ID, and LEDs

Bringing up the front 5GbE jack took three separate pieces.

**1. Power and reset via the PCAL6524 GPIO expander.** The AQR114C is powered and
reset through an NXP PCAL6524 I2C expander (on `i2c0`, address 0x23). Three lines
are driven as device-tree GPIO hogs:

| Offset | Name            | Drive     | Meaning              |
|--------|-----------------|-----------|----------------------|
| 7      | ETH_5G_EN       | high      | PHY power on         |
| 8      | ETH_5G_DISABLE  | low       | not disabled         |
| 9      | ETH_5G_RESET_N  | **low**   | **out of reset**     |

The RESET_N line was the whole ballgame. Despite the active-low `_N` name, the
board is wired so that driving line 9 **low** takes the PHY *out* of reset.
Earlier attempts trusted the name and drove it high, which held the AQR114C in
reset — every C45 MDIO read came back `0xffff` ("device missing"). Flipping the
hog to `output-low` (matching the stock DTB) made the PHY enumerate.

**2. A dedicated AQR114C driver entry.** The board's PHY reports ID `0x31c31c22`
(= AQR114C). Mainline 6.6.52's aquantia driver only knows up to AQR113C
(`0x31c31c12`), and its match macro masks only the revision nibble, so `..2x`
does not match `..1x`. Without a match, `eth2` fell back to the Generic Clause 45
PHY driver. We backport AQR114C by cloning the AQR113C `phy_driver` entry (same
`aqr107_*` ops); the PHY self-loads its firmware from its own NVM, so no host
`.cld` file is needed. With the proper driver bound, `eth2` links at 1Gbps/Full
against a 1G partner with 0% loss (a 5G link partner is needed to confirm >1G).

**3. RJ45 link/activity LEDs.** The AQR114C drives the LEDs in/beside its RJ45
jack from the PHY's own LED output pins, provisioned via MMD VEND1 registers
(`0xc430+`). Mainline's aquantia driver has no LED code at all, so after our
reset hog re-initializes the PHY those pins sit at their dark post-reset default.
A small addition to the AQR114C `config_init` provisions LED0–2 for
link + rx/tx activity, lighting them again. These are the *port* LEDs and are
distinct from the front-panel status LEDs, which are GPIO-driven — see
[front-panel-leds.md](front-panel-leds.md).

## OpenWrt: one bridged LAN with DHCP

On the OpenWrt side all three ports are bridged into a single `br-lan`, so a
laptop plugged into **any** port lands on the same LAN and gets an address:

- `br-lan` bridges `eth0` + `eth1` + `eth2`.
- LAN is static **192.168.1.1/24**.
- DHCP/DNS is served by the stock `dnsmasq` + `odhcpd` (kept enabled).

This required `CONFIG_BRIDGE=y` in the kernel — which in turn pulls in
`CONFIG_IPV6=y`, because `BRIDGE` depends on `IPV6` (leaving IPv6 modular caps
`BRIDGE` at `=m` and `br-lan` never gets created).

OpenWrt regenerates `/etc/config/network` from `/etc/board.d/*` on first boot.
The stock `02_network` has no case for this board, so it would fall through to
the default (only `eth0` as LAN, `eth1` as WAN, `eth2` invisible). We ship a
board.d/`02_network` override that declares all three ports as LAN
(`ucidef_set_interface_lan "eth0 eth1 eth2"`), so every port renders in LuCI and
matches the `br-lan` bridge.

## Note: no USB networking / USB storage

The USB-C connector is a **device/gadget** port, not a USB host — it does not
enumerate downstream devices, so there is no USB Ethernet and no USB mass
storage. This is why the OpenWrt rootfs lives on the eMMC rather than a USB
stick.

## See also

- [hardware.md](hardware.md) — SoC, board, and peripheral overview
- [front-panel-leds.md](front-panel-leds.md) — the GPIO-driven status LEDs
