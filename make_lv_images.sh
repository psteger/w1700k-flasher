#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Stage the W25N04LV build for send_w1700k_chainloader.sh (IMAGES=lv).
#
# Maintainer tool for building your own LV images; not needed to flash from a
# published release. Takes the chainloader and recovery image from a built
# smazurov/w1700k-boot tree (its ./build.sh, with the W25N04LV patches), wraps
# the chainloader for MultiUpgrade with multiupgrade/build_minimal.py in a
# throwaway Docker or Podman container (clang, lld, llvm), and writes to images/lv/:
#
# Point it at the two source trees, which live outside this repo:
#   W1700K_BOOT_DIR     a built smazurov/w1700k-boot checkout (default: $SCRIPT_DIR/build/w1700k-boot-lv)
#   MULTIUPGRADE_DIR    the multiupgrade tooling          (default: $SCRIPT_DIR/vendor/multiupgrade)
#
#
#   w1700k-lv-chainloader.multiupgrade.bin   sent by the MultiUpgrade broadcast
#   openwrt-...-chainload-uboot.itb           the chainloader inside it
#   openwrt-...-initramfs-recovery.itb        served by TFTP
#   openwrt-...-squashfs-sysupgrade.itb       the firmware to install from recovery
#                                             (needed on W25N04LV units: official
#                                             images lack the LV driver)
#   w1700k-boot.info, SHA256SUMS
#
# It prints the SHA-256 values to pin in send_w1700k_chainloader.sh.
# Sends nothing and touches no network settings.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="${W1700K_BOOT_DIR:-$SCRIPT_DIR/build/w1700k-boot-lv}"
OUT="$BUILD/openwrt/bin/targets/airoha/an7581"
MU="${MULTIUPGRADE_DIR:-$SCRIPT_DIR/vendor/multiupgrade}"
DEST="$SCRIPT_DIR/images/lv"
CHAIN_NAME="openwrt-airoha-an7581-gemtek_w1700k-ubi-chainload-uboot.itb"
REC_NAME="openwrt-airoha-an7581-gemtek_w1700k-ubi-initramfs-recovery.itb"
SYSUP_NAME="openwrt-airoha-an7581-gemtek_w1700k-ubi-squashfs-sysupgrade.itb"
MU_NAME="w1700k-lv-chainloader.multiupgrade.bin"
WRAP_IMAGE="docker.io/library/fedora:latest"

# Docker or Podman for the wrap step: ENGINE/DOCKER picks one, else docker if
# installed, else podman. Podman needs :Z to relabel bind mounts for SELinux;
# Docker does not. (Matches build.sh's engine handling.)
ENGINE="${ENGINE:-${DOCKER:-$(command -v docker >/dev/null && echo docker || echo podman)}}"
if [ "$(basename "$ENGINE")" = podman ]; then MOUNT_Z=":Z"; else MOUNT_Z=""; fi

die() { echo "Error: $*" >&2; exit 1; }

CHAIN="$OUT/$CHAIN_NAME"
REC="$OUT/$REC_NAME"
SYSUP="$OUT/$SYSUP_NAME"
INFO="$OUT/w1700k-boot.info"
for f in "$CHAIN" "$REC" "$SYSUP"; do
    [ -s "$f" ] || die "missing build output: $f
       Build first: cd $BUILD && ./build.sh"
done
# build.sh writes the info file only after all its artifact checks pass,
# including the W25N04LV entry in U-Boot and the kernel.
[ -f "$INFO" ] && [ ! "$INFO" -ot "$CHAIN" ] && [ ! "$INFO" -ot "$REC" ] && [ ! "$INFO" -ot "$SYSUP" ] || \
    die "$INFO is missing or older than the images: the last build did not pass its checks"
command -v "$ENGINE" >/dev/null || die "$ENGINE is needed to wrap the chainloader (set ENGINE=docker or ENGINE=podman)"

echo "== Build =="
cat "$INFO"
grep -q '^dirty=no$' "$INFO" || echo "Note: built from a tree with uncommitted changes."

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cp "$CHAIN" "$WORK/$CHAIN_NAME"

echo
echo "== Wrapping the chainloader for MultiUpgrade ($ENGINE, $WRAP_IMAGE) =="
"$ENGINE" run --rm -q \
    -v "$MU:/mu:ro$MOUNT_Z" -v "$WORK:/work$MOUNT_Z" -w /mu "$WRAP_IMAGE" \
    bash -c "dnf -q -y install python3 clang lld llvm >/dev/null &&
             python3 -B build_minimal.py /work/$CHAIN_NAME -o /work/$MU_NAME"

echo
echo "== Offline check of the MultiUpgrade image (no packets sent) =="
python3 "$MU/multiupgrade-sender.py" "$WORK/$MU_NAME" --dry-run

mkdir -p "$DEST"
install -m 644 "$WORK/$MU_NAME" "$DEST/$MU_NAME"
install -m 644 "$CHAIN" "$DEST/$CHAIN_NAME"
install -m 644 "$REC" "$DEST/$REC_NAME"
install -m 644 "$SYSUP" "$DEST/$SYSUP_NAME"
install -m 644 "$INFO" "$DEST/w1700k-boot.info"
(cd "$DEST" && sha256sum "$MU_NAME" "$CHAIN_NAME" "$REC_NAME" "$SYSUP_NAME" > SHA256SUMS)

echo
echo "== Staged in $DEST =="
ls -l "$DEST"
echo
echo "send_w1700k_chainloader.sh (IMAGES=lv) reads these from $DEST/SHA256SUMS"
echo "automatically; no editing needed. The values, for reference / a release:"
echo "  chainloader: $(sha256sum "$DEST/$MU_NAME" | cut -d' ' -f1)"
echo "  recovery:    $(sha256sum "$DEST/$REC_NAME" | cut -d' ' -f1)"
echo "  sysupgrade:  $(sha256sum "$DEST/$SYSUP_NAME" | cut -d' ' -f1)"
