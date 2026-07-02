# NOTICE — legal, safety, and scope

## What this repo is
An independent, clean-room-ish port of **mainline Linux + OpenWrt** to the **Sierra Wireless
AirLink XR80** cellular router, produced by reverse-engineering a personally-owned unit for
interoperability and to keep e-waste hardware useful. It contains **only original work**
(build scripts, device tree, small C helpers, documentation of findings).

## What this repo deliberately does NOT contain
No Sierra Wireless firmware or binaries are redistributed here. In particular the following are
**excluded** (and blocked by `.gitignore`):

- Stock firmware images, eMMC dumps, SPI-flash dumps (`*.img`, `*.bin`, `*.tar`).
- Extracted vendor binaries and libraries (`mcumgr`, `libswicore.so`, the stock Lua LED
  service, the stock device tree, `app.js`/`vendors.js`, etc.).
- Any SSH private keys, host keys, or TLS keys.

The **facts** derived from reverse engineering (GPIO/LED pin maps, the MCU-supervisor register
sequence, the U-Boot environment, partition layout) are documented in `docs/` in our own words —
those are not copyrightable expression. You do **not** need any Sierra file to *build* the
images in this repo; you only need your **own** XR80 to *flash* them.

## You must own the device
This is for people modifying **hardware they own**. Reverse engineering for interoperability of a
device you own is broadly permitted in many jurisdictions, but you are responsible for compliance
in yours.

## Safety / warranty / regulatory
- ⚠️ **This will not brick the unit if you follow the guide** (stock stays on eMMC p1 and the
  boot path is reversible from U-Boot), but you proceed **at your own risk**. There is no warranty.
- ⚠️ The XR80 contains **cellular/LPWA radios**. Running non-vendor firmware on a device with
  radios may affect regulatory (FCC/CE/etc.) compliance. The mainline port in this repo does **not**
  bring up or transmit on the cellular modem; keep it that way unless you know the rules that apply.
- ⚠️ Do not defeat the supervisor MCU keepalive (`mcu_ka2`); it exists to keep the board powered.

## Trademarks
"Sierra Wireless", "AirLink", and "XR80" are trademarks of their respective owners. This project is
**not affiliated with, endorsed by, or supported by Sierra Wireless / Semtech.**

## License
Original code and documentation in this repo are licensed under **GPL-2.0-or-later** (the device
tree and kernel-facing pieces are derivatives of the GPL-2.0 Linux kernel). See `LICENSE`.
