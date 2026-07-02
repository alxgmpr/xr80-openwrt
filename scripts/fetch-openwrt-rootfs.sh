#!/usr/bin/env bash
# Fetch the OpenWrt 24.10.0 layerscape/armv8_64b rootfs used as the XR80 initramfs/rootfs.
#
# We don't (and legally shouldn't) vendor any binaries in this repo. The build needs one
# upstream input: OpenWrt's published squashfs rootfs. OpenWrt does NOT publish a standalone
# rootfs tarball for this target, so we carve the squashfs out of the official ls1043a-rdb
# *sdcard* image (the squashfs partition starts at exactly 64 MiB and is self-terminating).
#
# Output: build/openwrt-rootfs.sqsh  (consumed by build/build_usb.sh)
set -euo pipefail

REL=24.10.0
IMG=openwrt-${REL}-layerscape-armv8_64b-fsl_ls1043a-rdb-sdboot-squashfs-sdcard.img
URL=https://downloads.openwrt.org/releases/${REL}/targets/layerscape/armv8_64b/${IMG}.gz
SQUASHFS_OFFSET=$((64 * 1024 * 1024))   # 64 MiB — verified: squashfs 'hsqs' magic at this byte

here=$(cd "$(dirname "$0")/.." && pwd)
out="$here/build/openwrt-rootfs.sqsh"
cache="$here/build/cache"
mkdir -p "$cache"

if [ -f "$out" ]; then
  echo "already present: $out ($(wc -c <"$out") bytes) — delete it to re-fetch"; exit 0
fi

echo ">> downloading $URL"
curl -fL --retry 3 -o "$cache/$IMG.gz" "$URL"

echo ">> gunzip"
gunzip -kf "$cache/$IMG.gz"     # -> $cache/$IMG

echo ">> carving squashfs from offset $SQUASHFS_OFFSET"
# Copy from the offset to EOF; unsquashfs ignores any trailing sdcard padding.
dd if="$cache/$IMG" of="$out" bs=1M skip=64 status=none

magic=$(dd if="$out" bs=4 count=1 status=none)
if [ "$magic" != "hsqs" ]; then
  echo "!! carved file does not start with squashfs magic 'hsqs' (got '$magic')" >&2
  echo "   The upstream image layout may have changed; re-check SQUASHFS_OFFSET." >&2
  rm -f "$out"; exit 1
fi
echo ">> OK: $out ($(wc -c <"$out") bytes), squashfs magic verified"
