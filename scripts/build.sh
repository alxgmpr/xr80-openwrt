#!/usr/bin/env bash
# Build the XR80 mainline kernel (Image), device tree (lexus-medium.dtb), and persistent
# OpenWrt ext4 rootfs (xr80-rootfs.ext4) by running build/build_usb.sh inside an arm64
# Debian container. On Apple Silicon this is a native build; on x86 it runs under emulation
# (slower but works).
#
# Prereqs: Docker (with linux/arm64 support), and build/openwrt-rootfs.sqsh
#          (run scripts/fetch-openwrt-rootfs.sh first).
#
# Outputs (in build/out/):
#   Image-v20            — kernel Image (no initramfs; roots off eMMC p2)
#   lexus-medium.dtb     — device tree
#   xr80-rootfs.ext4     — persistent OpenWrt rootfs (label XR80ROOT)
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
if [ ! -f "$here/build/openwrt-rootfs.sqsh" ]; then
  echo "!! missing build/openwrt-rootfs.sqsh — run scripts/fetch-openwrt-rootfs.sh first" >&2
  exit 1
fi

echo ">> building in arm64 debian:bookworm container (this takes a while — full kernel build)"
docker run --rm --platform linux/arm64 \
  -v "$here/build:/work" \
  debian:bookworm \
  bash /work/build_usb.sh

echo ">> artifacts:"
ls -la "$here/build/out/" || true
