#!/bin/bash
# XR80 mainline smoke-test kernel + embedded BusyBox initramfs + lexus-medium.dtb
# Runs inside an arm64 Debian container (native build on Apple Silicon). Mount this
# dir as /work.  Outputs /work/out/{Image,lexus-medium.dtb}.
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
KVER=6.6.52

# Parallel kernel builds blow past a low fd limit ("Too many open files").
ulimit -n 65536 || true
echo "nofile limit: $(ulimit -n)"

apt-get update
apt-get install -y --no-install-recommends \
  build-essential bc bison flex libssl-dev libelf-dev kmod cpio xz-utils \
  wget ca-certificates busybox-static gzip python3

cd /work
mkdir -p cache out
# Kernel source. kernel.org's CDN drops superseded stable point releases (linux-$KVER.tar.xz
# 404s once a newer 6.6.x ships), so fall back to the permanent git.kernel.org tag snapshot
# (.tar.gz, same tree — verified byte-identical). Either cached file is accepted.
if [ ! -f "cache/linux-$KVER.tar.xz" ] && [ ! -f "cache/linux-$KVER.tar.gz" ]; then
  if wget -O "cache/linux-$KVER.tar.xz" \
        "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$KVER.tar.xz"; then
    echo "fetched linux-$KVER.tar.xz from cdn.kernel.org"
  else
    rm -f "cache/linux-$KVER.tar.xz"
    echo "cdn.kernel.org 404 for linux-$KVER.tar.xz — falling back to git.kernel.org snapshot"
    wget -O "cache/linux-$KVER.tar.gz" \
      "https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git/snapshot/linux-$KVER.tar.gz"
  fi
fi
rm -rf "linux-$KVER"
tar -C /work -xf "cache/linux-$KVER.tar.xz" 2>/dev/null || tar -C /work -xf "cache/linux-$KVER.tar.gz"
SRC="/work/linux-$KVER"

# -------- OpenWrt armv8_64b rootfs as the (RAM) initramfs --------
# Unpack the OpenWrt 24.10 squashfs rootfs (carved from the ls1043a-rdb sdcard image,
# staged to /work/openwrt-rootfs.sqsh) into a container-local dir (mknod/perms need a
# real fs, not the macOS bind mount). The kernel cpio's it in as the initramfs, so the
# whole OpenWrt userland runs from RAM (writable ramfs) — no disk, fully reversible.
apt-get install -y --no-install-recommends squashfs-tools
ROOTFS=/root_fs
rm -rf "$ROOTFS"
unsquashfs -d "$ROOTFS" /work/openwrt-rootfs.sqsh
# v23: bridge ALL ports into br-lan + DHCP server. OpenWrt's /etc/config/network is GENERATED on
# first boot (config_generate/board.d, not in the squashfs). A uci-defaults script (runs once on
# first boot AFTER the base config is generated) rebuilds br-lan to bridge eth0+eth1+eth2, so ANY
# port works, and puts the LAN static 192.168.1.1 in the 'lan' firewall zone. DHCP is served by the
# default dnsmasq/odhcpd (kept enabled below). Needs CONFIG_BRIDGE=y in the kernel (added to CFG).
mkdir -p "$ROOTFS/etc/uci-defaults"
cat > "$ROOTFS/etc/uci-defaults/99-xr80-brlan" <<'UCI'
#!/bin/sh
# br-lan bridges all three ports (eth0/eth1/eth2); LAN static 192.168.1.1; DHCP via dnsmasq/odhcpd.
uci -q delete network.@device[0]
uci -q delete network.brlan
uci set network.brlan='device'
uci set network.brlan.name='br-lan'
uci set network.brlan.type='bridge'
uci add_list network.brlan.ports='eth0'
uci add_list network.brlan.ports='eth1'
uci add_list network.brlan.ports='eth2'
uci set network.lan='interface'
uci set network.lan.device='br-lan'
uci set network.lan.proto='static'
uci set network.lan.ipaddr='192.168.1.1'
uci set network.lan.netmask='255.255.255.0'
uci commit network
exit 0
UCI
chmod +x "$ROOTFS/etc/uci-defaults/99-xr80-brlan"
echo "=== installed uci-defaults/99-xr80-brlan ==="; cat "$ROOTFS/etc/uci-defaults/99-xr80-brlan"

# /etc/board.json declares the physical ports LuCI renders. It is generated ONCE at first
# boot by board_detect, which runs /etc/board.d/*. Stock 02_network has no case for our
# board_name so it falls through to 99-default_network -> only lan=eth0, wan=eth1 (the 5G
# port eth2 is never declared, so LuCI never shows it). Overwrite 02_network to declare all
# three ports as LAN (matches our br-lan bridge), so eth0/eth1/eth2 all render in LuCI.
# (99-default_network then early-exits: `json_is_a network object && exit 0`.)
cat > "$ROOTFS/etc/board.d/02_network" <<'BRD'
#!/bin/sh

. /lib/functions/uci-defaults.sh

board_config_update

# XR80: all three ports (eth0 1G, eth1 1G, eth2 5G) are LAN, bridged into br-lan.
ucidef_set_interface_lan "eth0 eth1 eth2"

board_config_flush

exit 0
BRD
chmod +x "$ROOTFS/etc/board.d/02_network"
echo "=== installed board.d/02_network (eth0/eth1/eth2 as LAN) ==="; cat "$ROOTFS/etc/board.d/02_network"

# Default 5G-port LED config (System -> LED Configuration in LuCI). The AQR114C PHY LEDs are exposed
# as /sys/class/leds devices by the kernel (DT "leds" node + backported driver ops, see below); this
# gives them sensible defaults AND makes them editable in LuCI: green:lan = solid on link, amber:
# activity = blink on tx/rx, both HW-offloaded via the netdev trigger. The sysfs names are the PHY's
# fixed MDIO device id (1afd000:00), stable across boots. uci-defaults runs once on first boot.
cat > "$ROOTFS/etc/uci-defaults/99-xr80-leds" <<'LED'
#!/bin/sh
uci -q get system.led_5g_link >/dev/null || {
	uci set system.led_5g_link=led
	uci set system.led_5g_link.name='5G Link'
	uci set system.led_5g_link.sysfs='0x0000000001afd000:00:green:lan'
	uci set system.led_5g_link.trigger='netdev'
	uci set system.led_5g_link.dev='eth2'
	uci set system.led_5g_link.mode='link'
	uci set system.led_5g_act=led
	uci set system.led_5g_act.name='5G Activity'
	uci set system.led_5g_act.sysfs='0x0000000001afd000:00:amber:activity'
	uci set system.led_5g_act.trigger='netdev'
	uci set system.led_5g_act.dev='eth2'
	uci set system.led_5g_act.mode='tx rx'
	uci commit system
}
exit 0
LED
chmod +x "$ROOTFS/etc/uci-defaults/99-xr80-leds"
echo "=== installed uci-defaults/99-xr80-leds ==="; cat "$ROOTFS/etc/uci-defaults/99-xr80-leds"

# Front-panel GPIO LEDs (PCAL6524 gpio@21) — surface ALL of them in LuCI System->LED
# Configuration. The DTS front-panel-leds node registers them as /sys/class/leds
# "color:function" devices; these uci `config led` sections make them appear as editable
# entries with sensible defaults out of the box: green:power stays lit (default-on),
# green:net + green:activity follow the LAN bridge (netdev), the rest are registered as
# 'none' (off but present/editable — stock's modem/signal semantics are not replicated).
cat > "$ROOTFS/etc/uci-defaults/99-xr80-fp-leds" <<'FPLED'
#!/bin/sh
add_led() { # <section> <name> <sysfs> <trigger>
	uci -q get "system.$1" >/dev/null && return 0
	uci set "system.$1=led"
	uci set "system.$1.name=$2"
	uci set "system.$1.sysfs=$3"
	uci set "system.$1.trigger=$4"
}
# All 18 front-panel LEDs are gpio-leds (DTS front-panel-leds node). Register each as a
# LuCI-editable `config led` section. Defaults: green:power stays lit (default-on);
# green:net follows br-lan link, green:activity blinks on br-lan tx/rx (netdev); everything
# else is 'none' (present + editable, off). Stock's modem/signal semantics (signal bars,
# GNSS fix, thermal) are NOT replicated — that would be a userspace policy daemon on top.
# power
add_led fp_pwr_green  "Power (green)"        "green:power"     "default-on"
add_led fp_pwr_blue   "Power (blue)"         "blue:power"      "none"
add_led fp_cpu_red    "CPU power (red)"      "red:power"       "none"
# net link + activity follow the LAN bridge
add_led fp_net_green  "Net link (green)"     "green:net"       "netdev"
uci set system.fp_net_green.dev="br-lan"; uci set system.fp_net_green.mode="link"
add_led fp_act_green  "Activity (green)"     "green:activity"  "netdev"
uci set system.fp_act_green.dev="br-lan"; uci set system.fp_act_green.mode="tx rx"
# remaining status sub-LEDs — present + editable, default off
add_led fp_net_blue   "Net (blue)"           "blue:net"        "none"
add_led fp_net_red    "Net (red)"            "red:net"         "none"
add_led fp_gnss_blue  "GNSS (blue)"          "blue:gnss"       "none"
add_led fp_gnss_green "GNSS (green)"         "green:gnss"      "none"
add_led fp_gnss_red   "GNSS (red)"           "red:gnss"        "none"
add_led fp_bt_blue    "Bluetooth (blue)"     "blue:bluetooth"  "none"
add_led fp_wlan_green "WLAN (green)"         "green:wlan"      "none"
add_led fp_wlan_red   "WLAN (red)"           "red:wlan"        "none"
add_led fp_sig_blue   "Signal (blue)"        "blue:signal"     "none"
add_led fp_sig_green  "Signal (green)"       "green:signal"    "none"
add_led fp_sig_red    "Signal (red)"         "red:signal"      "none"
add_led fp_act_blue   "Activity (blue)"      "blue:activity"   "none"
add_led fp_act_red    "Activity (red)"       "red:activity"    "none"
uci commit system
exit 0
FPLED
chmod +x "$ROOTFS/etc/uci-defaults/99-xr80-fp-leds"
echo "=== installed uci-defaults/99-xr80-fp-leds ==="; cat "$ROOTFS/etc/uci-defaults/99-xr80-fp-leds"

# -------- v28: MCU keepalive — the REAL ~290s reset fix (CORRECTED 2026-07-01; supersedes v24 one-time handshake) --------
# The STM32G070 supervisor (/dev/i2c-0 @0x42) hard-resets the board ~290s after MCU power-on UNLESS the host
# keeps POLLING it. Verified by LD_PRELOAD-tracing stock mcumgr (build/i2cshim2.c): after a ~40-write startup
# config, stock does ONE thing forever — a 7-channel ADC poll {write 0x07=chan; read 0x08} every ~8s. The
# v24 one-time handshake configured the supervisor but then went SILENT, so the box STILL reset at ~290s (its
# "verified" was false credit from booting stock first). The ONGOING poll is the liveness signal. mcu_ka2 does
# the startup config once, then the exact 8s poll forever; proven to hold the box past 450s AND across reboots.
# Built STATIC (container is glibc/Debian, rootfs is musl with no glibc loader): -static self-contains it.
cat > /work/mcu_ka2.c <<'CKA2'
/* XR80 MCU keepalive v2 — faithful replication of what stock mcumgr does to the STM32 supervisor.
 *
 * Derived from a live LD_PRELOAD trace of stock mcumgr (build/stock_trace_v2.log): it does the ~40
 * startup config writes ONCE, then polls the ADC forever — for 7 channels, every ~8s, it does
 * {write byte 0x07=<chan>; read word 0x08}. My earlier replays did the startup writes but then went
 * SILENT (or polled the wrong registers / never read 0x08), and the box reset at ~290s. Hypothesis:
 * the ongoing 8s ADC poll (specifically the read of 0x08) is the liveness signal the supervisor wants.
 *
 * This program: run startup handshake once, then loop the exact 7-channel poll every 8s. Run as a
 * daemon at boot (procd respawn). If this holds the box past ~400s, the ADC poll IS the keepalive.
 */
#include <stdint.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#define I2C_SLAVE 0x0703
#define I2C_SMBUS 0x0720
#define SMBUS_READ 1
#define SMBUS_WRITE 0
#define SMBUS_BYTE_DATA 2
#define SMBUS_WORD_DATA 3
union smdata { uint8_t byte; uint16_t word; uint8_t block[34]; };
struct smioc { uint8_t read_write; uint8_t command; uint32_t size; union smdata *data; };
static int sm(int fd, uint8_t rw, uint8_t reg, uint32_t size, uint16_t val){
	union smdata d; d.word = val;
	struct smioc a = { rw, reg, size, &d };
	int r = ioctl(fd, I2C_SMBUS, &a);
	return r;
}
static void w(int fd, uint8_t reg, uint32_t size, uint16_t val){ sm(fd, SMBUS_WRITE, reg, size, val); usleep(2000); }
static void rd(int fd, uint8_t reg, uint32_t size){ sm(fd, SMBUS_READ, reg, size, 0); usleep(2000); }

/* startup config writes — exact order stock mcumgr issues (writes only; the interspersed
 * read-modify of 0x0a is reproduced as read-then-write here for fidelity). */
static void startup(int fd){
	w(fd,0x05,2,0x02); w(fd,0x06,2,0x01); w(fd,0x05,2,0x01); w(fd,0x06,2,0x00); w(fd,0x05,2,0x03); w(fd,0x06,2,0x00);
	w(fd,0x07,2,0x05); w(fd,0x27,3,0x0032); w(fd,0x07,2,0x02); w(fd,0x27,3,0x012c); w(fd,0x07,2,0x03); w(fd,0x27,3,0x012c);
	w(fd,0x07,2,0x01); w(fd,0x27,3,0x012c); w(fd,0x07,2,0x06); w(fd,0x27,3,0x012c);
	w(fd,0x05,2,0x00); w(fd,0x21,2,0x01); w(fd,0x05,2,0x0c); w(fd,0x21,2,0x01); w(fd,0x05,2,0x01); w(fd,0x21,2,0x01); w(fd,0x05,2,0x03); w(fd,0x21,2,0x01);
	w(fd,0x0d,3,0x8003); rd(fd,0x0a,2); w(fd,0x0a,2,0x0013);
	w(fd,0x1e,3,0x801e); rd(fd,0x0a,2); w(fd,0x0a,2,0x0013); rd(fd,0x0a,2); w(fd,0x0a,2,0x0013);
	w(fd,0x11,3,0x001e); w(fd,0x0f,3,0x2328); w(fd,0x13,3,0x2904); rd(fd,0x0a,2); w(fd,0x0a,2,0x0013);
	w(fd,0x19,2,0x0000); w(fd,0x1a,3,0x0000); w(fd,0x1c,3,0x0005); w(fd,0x26,2,0x0001); rd(fd,0x0a,2); w(fd,0x0a,2,0x0013);
	w(fd,0x2b,2,0x0000);
}
/* the 7-channel ADC poll stock runs every ~8s: for each chan, write 0x07=chan then read word 0x08 */
static const uint8_t CH[7] = {0x00,0x04,0x05,0x02,0x03,0x01,0x06};
int main(void){
	int fd = -1;
	for(;;){ fd = open("/dev/i2c-0", O_RDWR);
		if(fd>=0 && ioctl(fd, I2C_SLAVE, 0x42)>=0) break;
		if(fd>=0){ close(fd); fd=-1; } sleep(1); }
	startup(fd);
	for(;;){
		for(int i=0;i<7;i++){ w(fd,0x07,2,CH[i]); rd(fd,0x08,3); }
		sleep(8);
	}
	return 0;
}
CKA2
gcc -static -O2 -Wall -o "$ROOTFS/sbin/mcu_ka2" /work/mcu_ka2.c
chmod +x "$ROOTFS/sbin/mcu_ka2"
ls -la "$ROOTFS/sbin/mcu_ka2"
readelf -hl "$ROOTFS/sbin/mcu_ka2" | grep -E 'Type:|INTERP|Machine:' || true
if readelf -l "$ROOTFS/sbin/mcu_ka2" | grep -q INTERP; then
	echo "FATAL: mcu_ka2 is dynamically linked (won't run on musl rootfs)"; exit 1
fi
echo "=== built static MCU keepalive -> /sbin/mcu_ka2 ==="
# -------- procd respawn service: run the ADC poll from early boot, forever (well under the ~290s deadline) --------
mkdir -p "$ROOTFS/etc/init.d" "$ROOTFS/etc/rc.d"
cat > "$ROOTFS/etc/init.d/mcu_ka2" <<'SVC'
#!/bin/sh /etc/rc.common
# MCU keepalive v2 — runs /sbin/mcu_ka2 as a respawning daemon from early boot.
# mcu_ka2 does stock mcumgr's startup config ONCE then polls the ADC (write 0x07=chan; read 0x08)
# for 7 channels every 8s, forever — this ongoing poll is what satisfies the STM32 supervisor's
# ~290s power timer. Replaces the ineffective one-time /etc/init.d/mcu_init handshake (which
# configured the supervisor but then went silent, so the box reset at ~290s).
# procd service model: respawns if it dies, and (unlike the old logger-based mcu_init) does not
# depend on logd ordering.
USE_PROCD=1
START=11
start_service() {
	procd_open_instance
	procd_set_param command /sbin/mcu_ka2
	procd_set_param respawn 3600 5 0
	procd_close_instance
}
SVC
chmod +x "$ROOTFS/etc/init.d/mcu_ka2"
# Pre-enable on the persistent rootfs (procd respawn service; unlike v24 it does NOT depend on logd ordering).
ln -sf ../init.d/mcu_ka2 "$ROOTFS/etc/rc.d/S11mcu_ka2"
# Purge the dead v24 one-time handshake if a previous build left it behind.
rm -f "$ROOTFS/sbin/mcu_init" "$ROOTFS/etc/init.d/mcu_init" "$ROOTFS"/etc/rc.d/S*mcu_init
echo "=== installed /etc/init.d/mcu_ka2 (S11, procd respawn) ==="

# v23: keep dnsmasq + odhcpd ENABLED (they serve DHCP/DNS on br-lan — the whole point now; their
# v19 "crash-loop" was really br-lan failing to exist without kernel bridge support, now fixed with
# CONFIG_BRIDGE=y). Only disable sysntpd (no WAN/time source → nothing to sync, just noise).
for svc in sysntpd; do
	rm -f "$ROOTFS"/etc/rc.d/S*"$svc" "$ROOTFS"/etc/rc.d/K*"$svc"
done
echo "=== services (dnsmasq/odhcpd kept, sysntpd disabled) ==="
ls "$ROOTFS"/etc/rc.d/ | grep -E 'mcu_keepalive|dnsmasq|sysntpd|odhcpd' || true

# -------- pack the populated rootfs into a writable ext4 image for the USB stick --------
# mke2fs -d copies the dir tree into a fresh ext4 fs WITHOUT mounting (no privileged loop mount).
# 256 MiB writable headroom (actual rootfs ~20 MiB). Bare filesystem, no partition table → dd onto
# the whole /dev/sda and boot root=/dev/sda. Device nodes in $ROOTFS/dev are copied by mke2fs -d.
apt-get install -y --no-install-recommends e2fsprogs
ROOTFS_IMG=/work/out/xr80-rootfs.ext4
rm -f "$ROOTFS_IMG"
mke2fs -t ext4 -L XR80ROOT -d "$ROOTFS" -F "$ROOTFS_IMG" 256M
echo "=== built USB rootfs image ==="
ls -la "$ROOTFS_IMG"

# -------- board DTS: RDB + ttyLP0 console --------
DTSDIR="$SRC/arch/arm64/boot/dts/freescale"
cp "$DTSDIR/fsl-ls1043a-rdb.dts" "$DTSDIR/lexus-medium.dts"
cat >> "$DTSDIR/lexus-medium.dts" <<'DTS'

/ {
	model = "Sierra AirLink XR80";
	chosen { stdout-path = &lpuart0; };

	/* device has 1 GB (System RAM ends 0xb7ffffff); RDB placeholder said 2 GB */
	memory@80000000 {
		device_type = "memory";
		reg = <0x0 0x80000000 0x0 0x40000000>;
	};

	/* mainline RDB aliases serial0-3 to the DUARTs and nothing to the LPUART,
	 * so fsl_lpuart aborts (-ENODEV) and ttyLP0 never registers -> init panic.
	 * Give the LPUART serial0 (=> ttyLP0); move displaced DUART0 to serial4. */
	aliases {
		serial0 = &lpuart0;
		serial4 = &duart0;
	};
};

&lpuart0 {
	status = "okay";
};

/* ---- XR80 RTC: NXP PCF85263 on i2c1 @0x51 (NOT i2c0) ----
 * The RDB base DTS (copied above) declares rtc@51 + rtc@68 on &i2c0, but on the
 * XR80 nothing lives at i2c0 @0x51/@0x68, so the driver never binds and there is
 * no persistent clock. Per the stock DTB the PCF85263 hangs off i2c1 (i2c@2190000).
 * Enable i2c1, put the RTC there, and delete the bogus i2c0 RTC nodes. Needs
 * CONFIG_RTC_DRV_PCF85363=y (the rtc-pcf85363 driver matches nxp,pcf85263). This
 * becomes rtc0 (the only RTC) -> CONFIG_RTC_HCTOSYS sets system time from it at boot. */
&i2c1 {
	status = "okay";
	rtc@51 {
		compatible = "nxp,pcf85263";
		reg = <0x51>;
	};
};
&i2c0 {
	/delete-node/ rtc@51;
	/delete-node/ rtc@68;
};

/* ---- XR80 networking: two RGMII 1G ports (DTSEC3 [PRIME] + DTSEC4) ----
 * RDB puts the RGMII PHYs at MDIO 0x1/0x2; XR80 uses 0x5/0x6 (per stock DTB).
 * No QSGMII switch on this board -> disable those PHYs+MACs. 5G/10G Aquantia
 * (ethernet@f0000) deferred to the next step. PHYs assumed powered/out-of-reset
 * by U-Boot (it enumerates DTSEC3 [PRIME]); add PCAL6524 reset later if needed. */
&rgmii_phy1 { reg = <0x5>; };
&rgmii_phy2 { reg = <0x6>; };
&qsgmii_phy1 { status = "disabled"; };
&qsgmii_phy2 { status = "disabled"; };
&qsgmii_phy3 { status = "disabled"; };
&qsgmii_phy4 { status = "disabled"; };
&fman0 {
	ethernet@e0000 { status = "disabled"; };
	ethernet@e2000 { status = "disabled"; };
	ethernet@e8000 { status = "disabled"; };
	ethernet@ea000 { status = "disabled"; };
	/* ethernet@f0000 (5G/TGEC1) stays ENABLED for the Aquantia bring-up */

	/* v13: pin the stock per-unit MAC addresses (Sierra OUI 00:14:3e), taken from
	 * this device's stock DTB, so eth0/eth1/eth2 stop getting RANDOM MACs each boot.
	 * mainline of_get_mac_address() reads local-mac-address. */
	ethernet@e4000 { local-mac-address = [00 14 3e 20 03 00]; };  /* eth0 DTSEC3 1G */
	ethernet@e6000 { local-mac-address = [00 14 3e 30 03 00]; };  /* eth1 DTSEC4 1G */
	ethernet@f0000 { local-mac-address = [00 14 3e 21 03 00]; };  /* eth2 TGEC1 5G */
};

/* ---- XR80 5GbE main LAN port: TGEC1 (10G MAC) + Aquantia AQR PHY over XFI ----
 * SerDes protocol 0x1555 (non-RDB); the RCW already muxes the lane to XFI.
 * Stock: AQR is C45 at mdio@fd000 addr 0x0, powered by ETH_5G_EN (PCAL6524 line7),
 * reset by ETH_5G_RESET_N (line9, active-low), ETH_5G_DISABLE (line8) held low. */
&i2c0 {
	status = "okay";
	eth_expander: gpio@23 {
		compatible = "nxp,pcal6524";
		reg = <0x23>;
		gpio-controller;
		#gpio-cells = <0x02>;
		eth5g_en_hog {
			gpio-hog;
			gpios = <0x07 0x00>;   /* ETH_5G_EN, drive high = power on */
			output-high;
			line-name = "ETH_5G_EN";
		};
		eth5g_dis_hog {
			gpio-hog;
			gpios = <0x08 0x00>;   /* ETH_5G_DISABLE, drive low = not disabled */
			output-low;
			line-name = "ETH_5G_DISABLE";
		};
		/* ETH_5G_RESET_N: despite the active-low "_N" name, STOCK drives this
		 * line LOW to take the AQC114 OUT of reset (board-inverted/wired).
		 * Driving it HIGH (as the name implied) held the chip in reset -> it
		 * returned 0xffff on MDIO. Match stock: output-low. */
		eth5g_reset_hog {
			gpio-hog;
			gpios = <0x09 0x00>;   /* ETH_5G_RESET_N LOW = out of reset (per stock) */
			output-low;
			line-name = "ETH_5G_RESET_N";
		};
	};

	/* ---- XR80 front-panel status LEDs: PCAL6524 gpio@21 (i2c0, expander-id 3) ----
	 * 18 software-driven LEDs (GNSS/BT/WIFI/NET/SIG/ACT/PWR tri-colors). Exposed as plain
	 * gpio-leds (front-panel-leds node below) so they show in /sys/class/leds and are
	 * configurable in LuCI. Line map per stock DTS gpio-line-names. Offset 18
	 * (LPWA_DEBUG_UART_EN) is NOT an LED and is deliberately left unclaimed. */
	fp_expander: gpio@21 {
		compatible = "nxp,pcal6524";
		reg = <0x21>;
		gpio-controller;
		#gpio-cells = <0x02>;
	};
};

/* Front-panel LEDs wired to fp_expander (gpio@21) lines. color: 1=RED 2=GREEN 3=BLUE
 * (dt-bindings/leds/common.h); sysfs name = "<color>:<function>" (gpio-leds, no
 * devicename prefix). Offsets follow the stock gpio@21 gpio-line-names.
 *
 * GPIO flags (3rd cell) mirror the stock 5.4 DTB `leds` node:
 *   blue/green sub-LEDs = 1 (GPIO_ACTIVE_LOW): off = driven HIGH, on = driven LOW.
 *   red sub-LEDs        = 7 (GPIO_ACTIVE_LOW | GPIO_OPEN_DRAIN) — kept for stock parity.
 *   power sub-LEDs      = 0 (GPIO_ACTIVE_HIGH): on = driven HIGH, off = driven LOW.
 *
 * ★ VERIFIED LIVE ON HARDWARE 2026-07-02 (corrected story — supersedes the old "coupled
 * matrix / needs a userspace scan daemon" conclusion, which was WRONG): stock is NOT
 * time-multiplexing a matrix — it drives these as plain gpio-leds via /sys/class/leds
 * (stock's led.lua treemgr store just writes brightness/trigger). Every status LED shows a
 * clean single color (R/G/B) AND goes fully dark with NO cross-glow (eyeballed: all-reds,
 * all-greens, all-blues, all-off). NOTE: mainline 6.6.52 gpiolib does NOT apply the
 * open-drain bits (reds drive push-pull, "off"=out-hi per /sys/kernel/debug/gpio) — it
 * doesn't matter, the reds are DARK when driven high (the earlier "reds glow when driven
 * high" note was a raw-i2c-poking artifact of floating neighbour pins; with all pins driven
 * by gpio-leds there is no backfeed). flag 7 vs 1 is a no-op here; 7 kept to match stock.
 * green:power defaults ON so the box shows a power light on boot. */
/ {
	front-panel-leds {
		compatible = "gpio-leds";

		/* GNSS position (offsets 0-2) */
		led-gnss-blue  { gpios = <&fp_expander 0 1>;  color = <3>; function = "gnss"; };
		led-gnss-green { gpios = <&fp_expander 1 1>;  color = <2>; function = "gnss"; };
		led-gnss-red   { gpios = <&fp_expander 2 7>;  color = <1>; function = "gnss"; };

		/* WIFI/BT position (offsets 3-5: BT_BLU, WIFI_GRN, WIFI_RED) */
		led-bt-blue    { gpios = <&fp_expander 3 1>;  color = <3>; function = "bluetooth"; };
		led-wlan-green { gpios = <&fp_expander 4 1>;  color = <2>; function = "wlan"; };
		led-wlan-red   { gpios = <&fp_expander 5 7>;  color = <1>; function = "wlan"; };

		/* NET position (offsets 6-8) */
		led-net-blue   { gpios = <&fp_expander 6 1>;  color = <3>; function = "net"; };
		led-net-green  { gpios = <&fp_expander 7 1>;  color = <2>; function = "net"; };
		led-net-red    { gpios = <&fp_expander 8 7>;  color = <1>; function = "net"; };

		/* SIGNAL position (offsets 9-11) */
		led-sig-blue   { gpios = <&fp_expander 9 1>;  color = <3>; function = "signal"; };
		led-sig-green  { gpios = <&fp_expander 10 1>; color = <2>; function = "signal"; };
		led-sig-red    { gpios = <&fp_expander 11 7>; color = <1>; function = "signal"; };

		/* ACTIVITY position (offsets 12-14) */
		led-act-blue   { gpios = <&fp_expander 12 1>; color = <3>; function = "activity"; };
		led-act-green  { gpios = <&fp_expander 13 1>; color = <2>; function = "activity"; };
		led-act-red    { gpios = <&fp_expander 14 7>; color = <1>; function = "activity"; };

		/* POWER position (offsets 15-17: PWR_BLU, PWR_GRN, CPU_PWR_RED) — active-HIGH */
		led-pwr-blue   { gpios = <&fp_expander 15 0>; color = <3>; function = "power"; };
		led-pwr-green  { gpios = <&fp_expander 16 0>; color = <2>; function = "power";
				 default-state = "on"; };
		led-cpu-red    { gpios = <&fp_expander 17 0>; color = <1>; function = "power"; };
	};
};

&aqr105_phy {
	/delete-property/ interrupts;          /* XR80 AQR has no host IRQ; poll */
	reg = <0x00>;                          /* AQR at MDIO addr 0 (stock), not RDB's 1 */

	/* XR80: expose the two 5G-port RJ45 LEDs as Linux LED-class devices (phylib of_phy_led),
	 * so they appear in /sys/class/leds and are configurable in LuCI (System -> LED Config).
	 * reg = the PHY LED pin index (0..2). color/function only affect the LED's display name.
	 * No default-trigger here — defaults are set via OpenWrt's /etc/config/system 'led' sections
	 * (uci), which is what LuCI edits. led@1 is the board's activity LED (NVM default RX_ACT). */
	leds {
		#address-cells = <1>;
		#size-cells = <0>;
		led@0 {
			reg = <0>;
			color = <2>;           /* GREEN */
			function = "lan";
		};
		led@1 {
			reg = <1>;
			color = <4>;           /* AMBER */
			function = "activity";
		};
	};
};

/* ★ LS1043A erratum A-011043: MDIO C45 reads falsely set the read-error bit, so
 * the memac-mdio driver reports the C45 AQC114 as "missing at address 0" (while
 * C22 reads on mdio@fc000/AR8035 are unaffected). The driver only ignores the
 * false error when fsl,erratum-a011043 is present. Upstream's shared
 * qoriq-fman3-0.dtsi omits it for LS1043A -> add it to both memac MDIO buses. */
&mdio0  { fsl,erratum-a011043; };   /* fc000 EMI1 (1G AR8035) */
&xmdio0 { fsl,erratum-a011043; };   /* fd000 EMI2 (5G AQC114) */
DTS
echo 'dtb-$(CONFIG_ARCH_LAYERSCAPE) += lexus-medium.dtb' >> "$DTSDIR/Makefile"

# ---- PATCH: force both RGMII internal delays on the AR8035 (XR80 1G PHYs) ----
# Root cause: DTB phy-mode is rgmii-id (both delays, as stock 5.4 used), but
# phylink normalizes it to rgmii-txid before handing it to the PHY, so at803x
# DISABLES the RX delay -> every received frame fails with FM_FD_ERR_PHYSICAL
# (rx_errors climb, ping 100% loss, TX fine). at803x 6.6 has no DT delay override,
# so re-enable both delays unconditionally for any RGMII interface in config_init.
AT="$SRC/drivers/net/phy/at803x.c"
python3 - "$AT" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
needle="\tret = at803x_smarteee_config(phydev);"
inject=("\t/* XR80: phylink downgrades rgmii-id->txid, killing the AR8035 RX delay;\n"
        "\t * force both internal delays back on for any RGMII mode. */\n"
        "\tif (phy_interface_is_rgmii(phydev)) {\n"
        "\t\tat803x_enable_rx_delay(phydev);\n"
        "\t\tat803x_enable_tx_delay(phydev);\n"
        "\t}\n")
assert needle in s, "smarteee anchor not found"
assert s.count(needle)==1, "anchor not unique"
s=s.replace(needle, inject+needle, 1)
open(p,"w").write(s)
print("at803x.c patched: forced RGMII RX+TX delay")
PY

# (v13: removed the xgmac_mdio.c C45 raw-read debug printk — diagnostics done,
#  it flooded the console once per PHY poll. Re-add from git/v12 if needed.)

# ---- PATCH: backport AQR114C (PHY id 0x31c31c22) to the aquantia driver ----
# 6.6.52's aquantia driver tops out at AQR113C (0x31c31c12). The XR80's "AQC114"
# reports 0x31c31c22 = AQR114C, added to mainline only after 6.6.52, so eth2 fell
# back to the Generic Clause 45 PHY. AQR114C is the same generation as AQR113C and
# reuses the aqr107_* ops (the board's PHY self-loads firmware from its own NVM, so
# no host firmware file is needed). Clone the AQR113C entry as AQR114C.
AQ="$SRC/drivers/net/phy/aquantia_main.c"
python3 - "$AQ" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()

# 1) #define for the new PHY id, right after AQR113C's.
d_old="#define PHY_ID_AQR113C\t0x31c31c12"
assert s.count(d_old)==1, "AQR113C define anchor not unique"
s=s.replace(d_old, d_old+"\n#define PHY_ID_AQR114C\t0x31c31c22", 1)

# 1b) XR80: expose the AQR114C LEDs as Linux LED-class devices with netdev HW-offload triggers, so
# they show up in /sys/class/leds and are configurable from LuCI (System -> LED Configuration).
# Mainline 6.6.52's aquantia driver has NO LED code (5G RJ45 LEDs dark; stock's vendor driver drove
# them), but 6.6.52 phylib DOES have the DT LED framework (of_phy_led) + netdev HW offload. Backport
# the 4 LED driver ops from mainline v6.12 aquantia_leds.c, ADAPTED to 6.6.52's netdev trigger enum
# (which lacks LINK_2500/5000/10000 — fold those AQR speeds into the generic TRIGGER_NETDEV_LINK).
# LED PROV = MMD VEND1 (0x1e) reg 0xc430+i; the DT "leds" node under the PHY registers led@0/led@1.
anchor="static struct phy_driver aqr_driver[] = {"
func=("/* XR80: AQR114C LED provisioning register (MMD VEND1 0x1e), for LED-class HW offload. */\n"
"#define AQR_MAX_LEDS\t\t3\n"
"#define AQR_LED_PROV(x)\t\t(0xc430 + (x))\n"
"#define AQR_LED_PROV_LINK5000\tBIT(15)\n"
"#define AQR_LED_PROV_LINK2500\tBIT(14)\n"
"#define AQR_LED_PROV_FORCE_ON\tBIT(8)\n"
"#define AQR_LED_PROV_LINK10000\tBIT(7)\n"
"#define AQR_LED_PROV_LINK1000\tBIT(6)\n"
"#define AQR_LED_PROV_LINK100\tBIT(5)\n"
"#define AQR_LED_PROV_RX_ACT\tBIT(3)\n"
"#define AQR_LED_PROV_TX_ACT\tBIT(2)\n"
"#define AQR_LED_PROV_ACT_STRETCH\t0x0003\n"
"#define AQR_LED_PROV_LINK_MASK\t(AQR_LED_PROV_LINK100 | AQR_LED_PROV_LINK1000 | AQR_LED_PROV_LINK10000 | AQR_LED_PROV_LINK5000 | AQR_LED_PROV_LINK2500)\n"
"#define AQR_LED_PROV_MASK\t(AQR_LED_PROV_LINK_MASK | AQR_LED_PROV_FORCE_ON | AQR_LED_PROV_RX_ACT | AQR_LED_PROV_TX_ACT | AQR_LED_PROV_ACT_STRETCH)\n"
"\n"
"static int aqr_phy_led_brightness_set(struct phy_device *phydev, u8 index, enum led_brightness value)\n"
"{\n"
"\tif (index >= AQR_MAX_LEDS)\n"
"\t\treturn -EINVAL;\n"
"\treturn phy_modify_mmd(phydev, MDIO_MMD_VEND1, AQR_LED_PROV(index), AQR_LED_PROV_MASK,\n"
"\t\t\t      value ? AQR_LED_PROV_FORCE_ON : 0);\n"
"}\n"
"\n"
"static const unsigned long aqr_supported_triggers = (BIT(TRIGGER_NETDEV_LINK) |\n"
"\tBIT(TRIGGER_NETDEV_LINK_100) | BIT(TRIGGER_NETDEV_LINK_1000) |\n"
"\tBIT(TRIGGER_NETDEV_RX) | BIT(TRIGGER_NETDEV_TX));\n"
"\n"
"static int aqr_phy_led_hw_is_supported(struct phy_device *phydev, u8 index, unsigned long rules)\n"
"{\n"
"\tif (index >= AQR_MAX_LEDS)\n"
"\t\treturn -EINVAL;\n"
"\tif (rules & ~aqr_supported_triggers)\n"
"\t\treturn -EOPNOTSUPP;\n"
"\treturn 0;\n"
"}\n"
"\n"
"static int aqr_phy_led_hw_control_get(struct phy_device *phydev, u8 index, unsigned long *rules)\n"
"{\n"
"\tint val;\n"
"\n"
"\tif (index >= AQR_MAX_LEDS)\n"
"\t\treturn -EINVAL;\n"
"\tval = phy_read_mmd(phydev, MDIO_MMD_VEND1, AQR_LED_PROV(index));\n"
"\tif (val < 0)\n"
"\t\treturn val;\n"
"\t*rules = 0;\n"
"\tif (val & AQR_LED_PROV_LINK100)\n"
"\t\t*rules |= BIT(TRIGGER_NETDEV_LINK_100);\n"
"\tif (val & AQR_LED_PROV_LINK1000)\n"
"\t\t*rules |= BIT(TRIGGER_NETDEV_LINK_1000);\n"
"\tif ((val & AQR_LED_PROV_LINK_MASK) == AQR_LED_PROV_LINK_MASK)\n"
"\t\t*rules |= BIT(TRIGGER_NETDEV_LINK);\n"
"\tif (val & AQR_LED_PROV_RX_ACT)\n"
"\t\t*rules |= BIT(TRIGGER_NETDEV_RX);\n"
"\tif (val & AQR_LED_PROV_TX_ACT)\n"
"\t\t*rules |= BIT(TRIGGER_NETDEV_TX);\n"
"\treturn 0;\n"
"}\n"
"\n"
"static int aqr_phy_led_hw_control_set(struct phy_device *phydev, u8 index, unsigned long rules)\n"
"{\n"
"\tu16 val = 0;\n"
"\n"
"\tif (index >= AQR_MAX_LEDS)\n"
"\t\treturn -EINVAL;\n"
"\tif (rules & (BIT(TRIGGER_NETDEV_LINK_100) | BIT(TRIGGER_NETDEV_LINK)))\n"
"\t\tval |= AQR_LED_PROV_LINK100;\n"
"\tif (rules & (BIT(TRIGGER_NETDEV_LINK_1000) | BIT(TRIGGER_NETDEV_LINK)))\n"
"\t\tval |= AQR_LED_PROV_LINK1000;\n"
"\tif (rules & BIT(TRIGGER_NETDEV_LINK))\n"
"\t\tval |= AQR_LED_PROV_LINK2500 | AQR_LED_PROV_LINK5000 | AQR_LED_PROV_LINK10000;\n"
"\tif (rules & BIT(TRIGGER_NETDEV_RX))\n"
"\t\tval |= AQR_LED_PROV_RX_ACT;\n"
"\tif (rules & BIT(TRIGGER_NETDEV_TX))\n"
"\t\tval |= AQR_LED_PROV_TX_ACT;\n"
"\tif (val & (AQR_LED_PROV_RX_ACT | AQR_LED_PROV_TX_ACT))\n"
"\t\tval |= AQR_LED_PROV_ACT_STRETCH;\n"
"\treturn phy_modify_mmd(phydev, MDIO_MMD_VEND1, AQR_LED_PROV(index), AQR_LED_PROV_MASK, val);\n"
"}\n\n")
assert s.count(anchor)==1, "aqr_driver[] decl anchor not unique"
s=s.replace(anchor, func+anchor, 1)

# 2) phy_driver entry: clone AQR113C's, before the array close.
entry=(
"{\n"
"\tPHY_ID_MATCH_MODEL(PHY_ID_AQR114C),\n"
'\t.name           = "Aquantia AQR114C",\n'
"\t.probe          = aqr107_probe,\n"
"\t.get_rate_matching = aqr107_get_rate_matching,\n"
"\t.config_init    = aqr107_config_init,\n"
"\t.config_aneg    = aqr_config_aneg,\n"
"\t.config_intr    = aqr_config_intr,\n"
"\t.handle_interrupt       = aqr_handle_interrupt,\n"
"\t.read_status    = aqr107_read_status,\n"
"\t.get_tunable    = aqr107_get_tunable,\n"
"\t.set_tunable    = aqr107_set_tunable,\n"
"\t.suspend        = aqr107_suspend,\n"
"\t.resume         = aqr107_resume,\n"
"\t.get_sset_count = aqr107_get_sset_count,\n"
"\t.get_strings    = aqr107_get_strings,\n"
"\t.get_stats      = aqr107_get_stats,\n"
"\t.link_change_notify = aqr107_link_change_notify,\n"
"\t.led_brightness_set = aqr_phy_led_brightness_set,\n"
"\t.led_hw_is_supported = aqr_phy_led_hw_is_supported,\n"
"\t.led_hw_control_set = aqr_phy_led_hw_control_set,\n"
"\t.led_hw_control_get = aqr_phy_led_hw_control_get,\n"
"},\n")
close="};\n\nmodule_phy_driver(aqr_driver);"
assert s.count(close)==1, "aqr_driver[] close anchor not unique"
s=s.replace(close, entry+close, 1)

# 3) module device table entry.
t_old="{ PHY_ID_MATCH_MODEL(PHY_ID_AQR113C) },\n\t{ }"
assert s.count(t_old)==1, "aqr_tbl anchor not unique"
s=s.replace(t_old,
    "{ PHY_ID_MATCH_MODEL(PHY_ID_AQR113C) },\n"
    "\t{ PHY_ID_MATCH_MODEL(PHY_ID_AQR114C) },\n\t{ }", 1)

open(p,"w").write(s)
print("aquantia_main.c patched: AQR114C (0x31c31c22) added")
PY

# -------- kernel config --------
cd "$SRC"
make ARCH=arm64 defconfig
cat >> .config <<'CFG'
CONFIG_SERIAL_FSL_LPUART=y
CONFIG_SERIAL_FSL_LPUART_CONSOLE=y
CONFIG_MMC=y
CONFIG_MMC_BLOCK=y
CONFIG_MMC_SDHCI=y
CONFIG_MMC_SDHCI_PLTFM=y
CONFIG_MMC_SDHCI_OF_ESDHC=y
CONFIG_USB=y
CONFIG_USB_XHCI_HCD=y
CONFIG_USB_XHCI_PLATFORM=y
CONFIG_USB_DWC3=y
CONFIG_USB_DWC3_HOST=y
CONFIG_USB_STORAGE=y
CONFIG_SPI=y
CONFIG_SPI_FSL_QUADSPI=y
CONFIG_MTD=y
CONFIG_MTD_SPI_NOR=y
# v20: NO embedded initramfs — root from the USB stick instead (root=/dev/sda rootwait).
CONFIG_BLK_DEV_INITRD=y
CONFIG_INITRAMFS_SOURCE=""
# USB block stack so a plugged stick enumerates as /dev/sda (USB_STORAGE already =y above).
CONFIG_SCSI=y
CONFIG_BLK_DEV_SD=y
CONFIG_USB_UAS=y
CONFIG_DEVTMPFS=y
CONFIG_DEVTMPFS_MOUNT=y
CONFIG_EXT4_FS=y
# WATCHDOG: imx2-wdt built-in + kernel auto-pat of the U-Boot-armed (60s, nowayout) WDT
CONFIG_WATCHDOG=y
CONFIG_WATCHDOG_CORE=y
CONFIG_WATCHDOG_HANDLE_BOOT_ENABLED=y
CONFIG_WATCHDOG_SYSFS=y
CONFIG_IMX2_WDT=y
# NETWORKING (v3): FMan/DPAA1 + memac MDIO + PHYs. Most already =y in defconfig; make explicit.
CONFIG_FSL_DPAA=y
CONFIG_FSL_FMAN=y
CONFIG_FSL_DPAA_ETH=y
CONFIG_FSL_XGMAC_MDIO=y
CONFIG_PHYLIB=y
CONFIG_FIXED_PHY=y
CONFIG_REALTEK_PHY=y
CONFIG_AQUANTIA_PHY=y
CONFIG_I2C=y
CONFIG_I2C_IMX=y
CONFIG_GPIO_PCA953X=y
CONFIG_REGULATOR=y
CONFIG_REGULATOR_FIXED_VOLTAGE=y
# 5G port: Lynx PCS for the XFI link + Aquantia PHY (both pulled in, make explicit)
CONFIG_PCS_LYNX=y
CONFIG_AQUANTIA_PHY=y
# v23: BRIDGE built-in (was =m → br-lan couldn't be created, "RTNETLINK: Not supported"). BRIDGE
# `depends on IPV6 || IPV6=n`; defconfig has IPV6=m which CAPPED BRIDGE at =m (a tristate can't be =y
# when a dependency is =m). So build IPv6 in too, which lets BRIDGE go =y.
CONFIG_IPV6=y
CONFIG_BRIDGE=y
CONFIG_BRIDGE_VLAN_FILTERING=y
CONFIG_VLAN_8021Q=y
CONFIG_LLC=y
CONFIG_STP=y
# RTC: NXP PCF85263 on i2c1 (see DTS). defconfig ships rtc-pcf85363 (which matches
# nxp,pcf85263) as =m, but this kernel loads NO modules on the target -> force =y so
# the driver is in the Image, binds at boot, and RTC_HCTOSYS seeds the clock from it.
CONFIG_RTC_CLASS=y
CONFIG_RTC_DRV_PCF85363=y
# LEDs: expose the AQR114C 5G-port PHY LEDs as /sys/class/leds devices controllable from LuCI. The
# LED class + triggers are already =y in defconfig; the netdev trigger (HW-offloaded to the PHY) is
# not — add it =y (no modules load on target). of_phy_led (phylib) registers the DT "leds" children.
CONFIG_NEW_LEDS=y
CONFIG_LEDS_CLASS=y
CONFIG_LEDS_TRIGGERS=y
CONFIG_LEDS_TRIGGER_NETDEV=y
CFG
make ARCH=arm64 olddefconfig
echo "=== resulting key config symbols ==="
grep -E "LPUART_CONSOLE|SDHCI_OF_ESDHC|USB_STORAGE|BLK_DEV_SD=|INITRAMFS_SOURCE|DEVTMPFS_MOUNT|IMX2_WDT|FSL_FMAN|CONFIG_BRIDGE=|VLAN_8021Q=|RTC_DRV_PCF85363" .config || true
echo "=== BRIDGE must be =y (not =m) for br-lan ==="; grep -E "^CONFIG_BRIDGE=" .config

# -------- build Image + our dtb (no modules needed) --------
# -j4 (not nproc): Docker Desktop/macOS doesn't reliably honor --ulimit nofile, so a high -j
# crosses the default 1024 fd ceiling → "Too many open files". -j4 keeps concurrent fds well under.
make ARCH=arm64 -j4 Image freescale/lexus-medium.dtb

cp arch/arm64/boot/Image /work/out/Image-v20
cp arch/arm64/boot/dts/freescale/lexus-medium.dtb /work/out/lexus-medium.dtb
echo "=== outputs ==="
ls -la /work/out/Image-v20 /work/out/lexus-medium.dtb /work/out/xr80-rootfs.ext4
echo "BUILD_DONE_OK"
