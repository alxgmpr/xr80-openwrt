# Boot chain and U-Boot environment

This document describes how the Sierra Wireless AirLink XR80 boots, how we make it
auto-boot our mainline-Linux + OpenWrt image from eMMC, and how to revert to a fully
stock boot. Nothing here modifies the stock rootfs, so every change is reversible.

## Hardware and console

- **SoC:** NXP Layerscape **LS1043A** (quad Cortex-A53, ARMv8, 64-bit). Board internal
  name "lexus-medium".
- **Bootloader:** **U-Boot 2018.09** (NXP fork). The environment is stored in
  **QSPI / SPI-NOR** (`1550000.spi`, mtd0).
- **Serial console:** the LPUART, **`ttyLP0` (`serial@2950000`) at 115200 8N1**. MMIO on
  this SoC is **big-endian**, which matters for `earlycon`. We used a plain FTDI USB-UART
  adapter on these pads.
- `earlycon` string for the mainline kernel: `earlycon=lpuart32,mmio32be,0x2950000`
  (note `mmio32be` — using little-endian `mmio32` gives total silence even though the
  kernel is booting fine).

### Secure boot

The platform supports NXP CSF/ESBC secure boot, but it is **conditional**: every
`esbc_validate` call is gated on a `secureboot` environment variable that is not set, and
the firmware reports "Boot Mode is Non-Secure". In practice the ITS fuse is effectively
unblown, so U-Boot does a plain `booti Image - dtb` with no signature check. That is what
makes the eMMC boot path below possible with zero flash-signing work.

## Stock boot flow

Power-on runs, roughly:

```
RCW -> PBL -> U-Boot 2018.09 -> bootcmd
```

The stock `bootcmd` is:

```
if get_tftp_boot; then run tftp_mfg_ram_boot;
elif env exists mfgboot; then run tftp_mfg_ram_boot;
else run launch_emmc_bootloader; fi
```

The normal path runs **`launch_emmc_bootloader`**, which loads and boots the stock ALEOS
kernel from eMMC. The stock rootfs lives on **eMMC partition p1** (`root=/dev/mmcblk0p1`).

## The U-Boot quirk that shapes everything

**This U-Boot rewrites `bootcmd` to its compiled-in stock default on every single boot.**
Running `setenv bootcmd ...; saveenv` does **not** stick — the value is clobbered next
boot. This is verified behavior, not a guess.

However, **other custom environment variables DO persist** across reboots (they are stored
in QSPI and survive `saveenv`). So the trick is:

1. Put our boot logic in a **new custom variable** (`xr80_boot`), which persists.
2. Redirect the one indirection point the stock `bootcmd` still calls —
   **`launch_emmc_bootloader`** — to `run xr80_boot`. That variable persists too.

The stock `bootcmd` is regenerated each boot, but it still ends up calling our redefined
`launch_emmc_bootloader`, which runs our persistent `xr80_boot`.

## Our eMMC layout

We stage kernel + DTB on the user data partition and put our root filesystem on the
redundant A/B rootfs slot, leaving the stock system untouched:

- **p1** — stock ALEOS rootfs (**untouched, still bootable**).
- **p2** — our OpenWrt ext4 rootfs (`root=/dev/mmcblk0p2`). This is the stock redundant
  rootfs slot, safe to repurpose.
- **p4** — `/mnt/user`; we stage `Image` and `lexus-medium.dtb` under `/xr80boot/`.

## Enable auto-boot into OpenWrt

Interrupt autoboot (see below) to reach the `=>` prompt, then define our boot variable and
point `launch_emmc_bootloader` at it:

```
=> setenv xr80_boot 'run emmc_set_boot_part; mmc dev 0 0; ext4load mmc 0:4 ${load_addr} /xr80boot/Image; ext4load mmc 0:4 ${fdt_addr} /xr80boot/lexus-medium.dtb; setenv bootargs root=/dev/mmcblk0p2 rootwait rootfstype=ext4 earlycon=lpuart32,mmio32be,0x2950000 console=ttyLP0,115200 ignore_loglevel; booti ${load_addr} - ${fdt_addr}'
=> setenv launch_emmc_bootloader run xr80_boot
=> saveenv
```

Notes:
- `emmc_set_boot_part` + `mmc dev 0 0` are Sierra's eMMC init sequence. A bare
  `mmc dev 0 0` fails with "voltage select"; you need `emmc_set_boot_part` first.
- `${load_addr}` = `0xa0000000`, `${fdt_addr}` = `0x90000000`.
- Kernel bootargs are:
  `root=/dev/mmcblk0p2 rootwait rootfstype=ext4 earlycon=lpuart32,mmio32be,0x2950000 console=ttyLP0,115200 ignore_loglevel`

After `saveenv`, a plain power-on (no keypress) boots straight into OpenWrt on eMMC p2.

## Revert to stock auto-boot

Restore `launch_emmc_bootloader` to its original stock value and save:

```
=> setenv launch_emmc_bootloader 'run emmc_set_boot_part; mmc read ${load_addr} ${emmc_boot_sector} ${emmc_boot_blocks}; setexpr filesize ${emmc_boot_blocks} * ${emmc_block_size}; mw.w ${load_addr_mmc_boot_part} ${emmc_boot_part} 1; run emmc_boot_go'
=> saveenv
```

The box now power-on-boots the stock ALEOS image again. You can leave `xr80_boot` defined;
it is simply no longer referenced.

## Interrupting autoboot / recovering

At power-on the console prints:

```
Hit any key to stop autoboot:  3
```

Press **space** during that countdown to drop to the `=>` prompt. From there you can boot
either image manually, or apply/revert the env changes above.

**Nothing here is a hard brick.** The stock rootfs stays on eMMC p1 untouched, and the
autoboot trap always recovers the box — worst case, interrupt autoboot and either `run`
the stock sequence or restore the env with the revert block above.

To boot our image manually for one boot (without changing the env), just type the body of
`xr80_boot` at the `=>` prompt.

## Rebooting a running system

- **On stock ALEOS:** `reboot -f` produces no serial output (it is a silent no-op on the
  stock init), so use the SysRq path over SSH:
  ```
  echo 1 > /proc/sys/kernel/sysrq
  echo b > /proc/sysrq-trigger
  ```
- **On our OpenWrt:** plain `reboot` works normally.

A reboot re-enters U-Boot, which (with the env changes applied) auto-boots our image again.
If you want to catch U-Boot, have the serial console open and press space at the autoboot
prompt.

## See also

- [../README.md](../README.md) — flashing / staging steps that point here for detail.
- [mcu-keepalive.md](mcu-keepalive.md) — the companion supervisor MCU that must be kept
  alive, or the board hard-resets ~290 s after boot.
