# The supervisor MCU keepalive (~290 s reset fix)

If you boot a stock-firmware-free image on the XR80 and do nothing about the
supervisor MCU, the board runs fine for a few minutes and then **hard-resets at
around 290 seconds of uptime, every time.** It is not a kernel panic, not a
watchdog you can see from Linux, and not a thermal trip — the CPU simply loses
power and reboots on a fixed ~300 s wall-clock cadence from MCU power-on.

This page explains why, and the small daemon (`mcu_ka2`) that keeps the board
alive.

## Why the board resets

There is a companion **STM32G070 supervisor MCU** on the board acting as a
vehicle-telematics power manager (ignition timing, voltage thresholds, ADC
monitoring). The host CPU talks to it over I2C:

- Bus: `/dev/i2c-0`
- 7-bit address: **`0x42`**
- Transport: raw SMBus byte/word reads and writes (this device is **not** a
  devicetree node — nothing in mainline claims it; you drive it directly)

After the supervisor powers on the main CPU it starts a **power-cut timer of
roughly 300 seconds.** The stock firmware's `mcumgr` daemon holds that timer off
by continuously talking to the supervisor. On our mainline/OpenWrt images nothing
does, so the timer expires and the supervisor yanks power (~290 s of Linux
uptime).

> The AirLink is designed to survive in a vehicle where ignition state matters.
> The supervisor wanting to see the host "actively alive" is a feature, not a bug —
> we just have to keep feeding it.

## What actually satisfies it (the corrected story)

This one took several wrong turns, so the important conclusion up front:

**The keepalive is an *ongoing* poll, not a one-time handshake.**

Early attempts replayed only stock `mcumgr`'s ~40 startup configuration writes
once at boot. That *appeared* to work, but the "success" was **false credit**:
those test runs had booted the stock firmware earlier in the same power cycle,
and the supervisor stays satisfied across *soft* reboots into OpenWrt. Boot
straight to our image after a cold power-on (or once the board is already in the
~290 s reset loop) and a one-shot handshake does **nothing** — the board still
resets on the same ~303 s clock.

The real requirement, confirmed by tracing stock `mcumgr`'s steady-state
behaviour, is:

1. **Startup config, once.** Replay the ~40 register writes stock issues in its
   first ~0.1 s: peripheral index/config selects, per-channel ADC thresholds
   (`0x27`), the power/ignition timer enables (`0x0d = 0x8003`, `0x1e = 0x801e`),
   the voltage-threshold and timer values (`0x0f`, `0x11`, `0x13`, `0x1c`), LED
   enable (`0x26`), etc. This *configures* the supervisor.
2. **Then an ADC poll, forever.** Every ~8 seconds, walk 7 ADC channels in the
   order `0, 4, 5, 2, 3, 1, 6`, and for each one do:
   - SMBus **write byte** register `0x07` = channel number (ADC channel select)
   - SMBus **read word** register `0x08` (ADC result)

That repeating read of `0x08` on an ~8 s cadence *is* the liveness signal. Stop
polling and the ~300 s power timer fires. (An earlier note in this project
claimed the 8 s ADC loop was "just telemetry that feeds nothing" — that was
exactly backwards.)

## How it was reverse-engineered

The stock kernel (5.4.x) ships with no ftrace / kprobe / debugfs, so we traced
`mcumgr` from userspace with an **`LD_PRELOAD` shim** that logs its I2C ioctls
(`I2C_SLAVE`, the `I2C_SMBUS` transactions, plus raw `read`/`write` and GPIO
ioctls to rule out a GPIO handshake). Boot stock, preload the shim, restart
`mcumgr` so it comes up under the shim, and capture both the startup burst and
the steady state across the ~290 s mark.

The trace showed `mcumgr` is the **only** user of `/dev/i2c-0`, speaks **pure
SMBus** (no GPIO handshake — that hypothesis was wrong), and in steady state does
**nothing but** the `write 0x07` / `read 0x08` poll across the 7 channels every
8 s. That is what `mcu_ka2` replicates.

*(This repo ships only our own clean-room `mcu_ka2.c`. No vendor binary is
included or required.)*

## The fix: `mcu_ka2`

`mcu_ka2` is a tiny static aarch64 binary installed at `/sbin/mcu_ka2` and run
as a **procd respawn service** (`/etc/init.d/mcu_ka2`, `START=11`). It opens the
bus, does the startup config once, then loops the poll forever:

```c
/* the 7-channel ADC poll stock runs every ~8s:
   for each chan, write 0x07=chan then read word 0x08 */
static const uint8_t CH[7] = {0x00,0x04,0x05,0x02,0x03,0x01,0x06};

int main(void) {
    int fd = open("/dev/i2c-0", O_RDWR);
    ioctl(fd, I2C_SLAVE, 0x42);
    startup(fd);                 /* ~40 config writes, once */
    for (;;) {
        for (int i = 0; i < 7; i++) {
            w (fd, 0x07, /*byte*/ CH[i]);   /* select ADC channel */
            rd(fd, 0x08, /*word*/);         /* read ADC result    */
        }
        sleep(8);
    }
}
```

The procd unit keeps it respawning so a transient bus error can't silently take
the keepalive down:

```sh
USE_PROCD=1
START=11
start_service() {
    procd_open_instance
    procd_set_param command /sbin/mcu_ka2
    procd_set_param respawn 3600 5 0
    procd_close_instance
}
```

### Verification

With `mcu_ka2` running the board holds up **past 450 s live**, and after a real
reboot procd auto-starts it and the board holds **past 400 s** — where every
prior boot died at ~290 s.

## Register map (STM32G070 @ `0x42`)

Only the registers this keepalive touches; there are more, but these are the
load-bearing ones:

| Reg    | Width | Meaning                                             |
|--------|-------|-----------------------------------------------------|
| `0x05` / `0x06` / `0x21` | word | peripheral index / config selects |
| `0x07` | byte  | **ADC channel select** (write the channel number)  |
| `0x08` | word  | **ADC read** (the poll's liveness read)             |
| `0x0a` | word  | sleep / cooldown (`0x13`)                            |
| `0x0d` | 32b   | power-timer enable (`0x8003`, `0x8000` bit = enable)|
| `0x1e` | 32b   | ignition-timer enable (`0x801e`)                    |
| `0x0f` / `0x11` / `0x13` | 32b | voltage threshold + timer values         |
| `0x1c` | 32b   | timer                                               |
| `0x26` | word  | LED enable                                          |
| `0x27` | 24b   | per-channel ADC threshold (`0x12c` = 300)           |

## Warnings

- **Do not disable `mcu_ka2`**, and do not stop polling `/dev/i2c-0` @ `0x42` for
  more than a few seconds. If the poll stalls, the supervisor cuts power and the
  board reboots ~290 s later. This is the single most important service on the
  box.
- **Don't confuse chips on the same bus.** The **LED/GPIO expander (PCAL6524) at
  `0x21`** is a *different* device on the same I2C bus — poking it has nothing to
  do with the keepalive and won't keep the board alive.
- If you're debugging a mysterious ~5-minute reboot loop on a modified image, the
  supervisor MCU is almost always the culprit — check that `mcu_ka2` is running
  (`ps | grep mcu_ka2`) before looking anywhere else.
