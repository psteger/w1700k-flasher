#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Send the W1700K chainloader image to the wired router with MultiUpgrade,
# and optionally serve its TFTP recovery image, while Wi-Fi stays connected.
#
# The broadcast is raw Ethernet frames on IFACE: no IP address, no routes.
# For TFTP, IFACE moves into its own network namespace (192.168.1.254/24)
# until the script exits, so the router's 192.168.1.1 never clashes with a
# 192.168.1.x Wi-Fi network. Your normal routing table is never changed.
#
# Usage:
#   ./send_w1700k_chainloader.sh [--check] [--tftp [FILE.itb] | --tftp-only [FILE.itb]]
#                                [--install [--yes] [--finish]] [IMAGE]
#   ./send_w1700k_chainloader.sh --verify
#
#   Whole unit, start to finish:   ./send_w1700k_chainloader.sh --install
#
#   --check          Validate the images and the interface only (downloading
#                    any that are missing). Send no packets and change no
#                    network settings.
#   --tftp [FILE]    After the broadcast, serve the recovery image by TFTP.
#                    The chainloader (192.168.1.1) asks 192.168.1.254 for:
#                    openwrt-airoha-an7581-gemtek_w1700k-ubi-initramfs-recovery.itb
#                    Without FILE, the recovery image of the selected IMAGES
#                    set is used. FILE (ending in .itb) is served under that
#                    name instead.
#   --tftp-only [FILE] Serve the recovery image without sending the chainloader.
#   --install        After TFTP (implies --tftp), finish the job over SSH:
#                    1. wait for the recovery system at 192.168.1.1;
#                    2. read-only checks: NAND model, partitions, UBI volumes,
#                       a vendor-partition backup (in backups/, per unit),
#                       the images copied to the router, sysupgrade -T;
#                    3. after you type yes: write the recovery volume, run
#                       sysupgrade -n, wait for the reboot;
#                    4. check the install: revision, volumes, Wi-Fi
#                       calibration and MACs in the factory volume, interface
#                       MACs, Wi-Fi bands.
#                    On a unit that already runs the expected OpenWrt, only 4.
#                    Any failure stops before the next write and keeps the
#                    namespace up for ./w1700k_ssh.sh. lv set only, unless
#                    SYSUPGRADE is given.
#                    To resume (chainloader already sent): --tftp-only --install
#   --yes            Install without asking (needed when stdin is not a terminal).
#   --finish         After a successful --install, move the router off 192.168.1.x
#                    (to 192.168.2.1) automatically and tear down, leaving only the
#                    root password for you to set. Pair with --yes for an
#                    unattended run.
#   --verify         Stage 4 only, read-only, against a unit reachable through
#                    a namespace that a running --tftp/--install still holds.
#   IMAGE            Chainloader image (default: the selected IMAGES set's)
#
# Image sets (IMAGES=...):
#   lv       Default. A build of smazurov/w1700k-boot 2026.11.12-069ef6f
#            plus W25N04LV support (openwrt/openwrt#25532), so one chainloader
#            and recovery image serve both W25N04KV and W25N04LV units. Files
#            in images/lv/ next to this script if you made your own with
#            ./make_lv_images.sh. Otherwise the newest published set is
#            downloaded to images/lv-<date>/ unless already there. Self-built; installed and checked on a
#            W25N04LV unit on 2026-12-21.
#   release  Default when there is no lv set, neither local nor published.
#            The published smazurov release (W25N04KV only), downloaded when
#            absent: chainloader to /tmp/smazurov-chainloader.multiupgrade.bin,
#            recovery image next to this script.
#
# Both images must match their set's pinned SHA-256 before anything is sent.
#
# Environment:
#   IMAGES           Image set: lv or release (default: see above)
#   IFACE            Wired interface (default: eth0)
#   TIME             Broadcast duration (default: 3m)
#   SHA256           Expected chainloader SHA-256 (default: the set's).
#   RECOVERY_SHA256  Expected recovery .itb SHA-256 (default: the set's).
#                    Set either to your own file's hash, or empty to skip.
#   SYSUPGRADE       OpenWrt sysupgrade .itb for --install (default: the set's)
#   SYSUPGRADE_SHA256  Its expected SHA-256 (default: the set's)
#   EXPECTED_REVISION  OpenWrt revision the recovery and install must report
#                    (default for lv: revision= in images/lv/w1700k-boot.info)
#   WAIT_RECOVERY    How long --install waits for the recovery system (20m)
#   WAIT_REBOOT      How long it waits for the reboot after sysupgrade (15m)
set -euo pipefail

# The whole script is one { ... } block, so bash reads it all before running
# any of it: editing this file while a run is waiting cannot change that run.
{

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The MultiUpgrade sender (shortcake-fighter/multiupgrade) is a separate project.
# Clone it and point MULTIUPGRADE_DIR at it, or set SENDER to the script directly.
SENDER="${SENDER:-${MULTIUPGRADE_DIR:-$SCRIPT_DIR/vendor/multiupgrade}/multiupgrade-sender.py}"

# TFTP recovery, as the chainloader release notes give it.
NETNS="w1700k"
HOST_ADDR="192.168.1.254/24"
ROUTER_IP="192.168.1.1"
TFTP_NAME="openwrt-airoha-an7581-gemtek_w1700k-ubi-initramfs-recovery.itb"

# SHA-256 for a file (by basename) from a sha256sum manifest; empty if the
# manifest or the entry is absent. Always succeeds (keeps set -e happy).
sha_from_manifest() {  # manifest, basename
    [ -f "$1" ] || return 0
    awk -v f="$2" '$2 == f || $2 == "*" f { print $1; exit }' "$1" || true
}

LV_REPO="psteger/w1700k-flasher"    # where the lv set is published
LV_DIR="$SCRIPT_DIR/images/lv"      # a set you built yourself; never downloaded to
LV_URL=""                           # set when the published set is used

# Select the newest published lv set: release tags look like lv-2026.12.21, and
# each has its own folder, images/<tag>/. Its SHA256SUMS is fetched every time,
# so images are downloaded only when they are missing or have changed. Without an
# answer from GitHub, the newest set downloaded before is used. Returns 1 when
# nothing is published, 2 when GitHub cannot be asked, and nothing is on disk.
find_lv_release() {
    local reply status tag dir cached="" f
    for dir in "$SCRIPT_DIR"/images/lv-*; do
        [ ! -s "$dir/SHA256SUMS" ] || cached="$dir"
    done
    reply="$(curl -sL --proto '=https' --max-time 30 -w '\n%{http_code}\n' \
        "https://api.github.com/repos/$LV_REPO/releases?per_page=100" 2>/dev/null || true)"
    status="$(printf '%s\n' "$reply" | tail -n 1)"
    tag="$(printf '%s\n' "$reply" | grep -oE '"tag_name": *"lv-[0-9][0-9.]*"' |
        grep -oE 'lv-[0-9.]+' | LC_ALL=C sort | tail -n 1 || true)"
    if [ "$status" = 200 ] && [ -n "$tag" ]; then
        LV_DIR="$SCRIPT_DIR/images/$tag"
        LV_URL="https://github.com/$LV_REPO/releases/download/$tag"
        mkdir -p "$LV_DIR"
        for f in w1700k-boot.info SHA256SUMS; do
            curl -fsSL --proto '=https' --max-time 60 -o "$LV_DIR/$f.new" "$LV_URL/$f" || { status=0; break; }
        done
        if [ "$status" = 200 ]; then
            mv -f "$LV_DIR/w1700k-boot.info.new" "$LV_DIR/w1700k-boot.info"
            mv -f "$LV_DIR/SHA256SUMS.new" "$LV_DIR/SHA256SUMS"
            echo "Newest published lv images: $tag"
            return 0
        fi
    fi
    if [ -n "$cached" ]; then
        LV_DIR="$cached"
        LV_URL="https://github.com/$LV_REPO/releases/download/$(basename "$cached")"
        echo "Note: could not check for newer lv images; using $(basename "$cached"), downloaded before."
        return 0
    fi
    case "$status" in 200|404) return 1 ;; *) return 2 ;; esac
}

IMAGES="${IMAGES:-}"
case " $* " in *" -h "*|*" --help "*) IMAGES=release ;; esac    # no need to go online
if [ -d "$LV_DIR" ]; then
    IMAGES="${IMAGES:-lv}"
elif [ -z "$IMAGES" ] || [ "$IMAGES" = lv ]; then
    found=0
    find_lv_release || found=$?
    if [ "$found" -eq 0 ]; then
        IMAGES=lv
    elif [ "$found" -eq 1 ] && [ -z "$IMAGES" ]; then
        # Only a clear "not there" selects the other firmware, never a network error.
        IMAGES=release
        echo "Note: no images/lv folder, and the lv images are not published yet, so using"
        echo "      smazurov's release. It supports only W25N04KV units."
    elif [ "$found" -eq 1 ]; then
        echo "Error: no images/lv folder, and no lv images are published. Build them with" >&2
        echo "       ./make_lv_images.sh, or use IMAGES=release (W25N04KV units only)." >&2
        exit 1
    else
        echo "Error: no images/lv folder, and GitHub could not be asked for the lv images." >&2
        echo "       Check the internet connection and that curl is installed, or choose" >&2
        echo "       smazurov's W25N04KV-only set with IMAGES=release." >&2
        exit 1
    fi
fi
case "$IMAGES" in
    lv)
        SET_LABEL="the W25N04LV build"
        LV_MANIFEST="$LV_DIR/SHA256SUMS"
        DEFAULT_IMAGE="$LV_DIR/w1700k-lv-chainloader.multiupgrade.bin"
        URL="${LV_URL:+$LV_URL/$(basename "$DEFAULT_IMAGE")}"
        DEFAULT_RECOVERY="$LV_DIR/$TFTP_NAME"
        RECOVERY_URL="${LV_URL:+$LV_URL/$TFTP_NAME}"
        DEFAULT_SYSUPGRADE="$LV_DIR/openwrt-airoha-an7581-gemtek_w1700k-ubi-squashfs-sysupgrade.itb"
        SYSUPGRADE_URL="${LV_URL:+$LV_URL/$(basename "$DEFAULT_SYSUPGRADE")}"
        # SHA-256s are read from the SHA256SUMS beside the images, both for a
        # published set and for one from make_lv_images.sh. The fallbacks are
        # the 2026-12-21 build (r0-961cce7, U-Boot 2026.07, Linux 6.18.60).
        SET_SHA256="$(sha_from_manifest "$LV_MANIFEST" "$(basename "$DEFAULT_IMAGE")")"
        SET_SHA256="${SET_SHA256:-36c3c0a444b98de5479deb2db10c4a7ade1b031bdf8e9d5e8ca8223659eef1b3}"
        SET_RECOVERY_SHA256="$(sha_from_manifest "$LV_MANIFEST" "$TFTP_NAME")"
        SET_RECOVERY_SHA256="${SET_RECOVERY_SHA256:-8bd51deb1015d60d13b95def0cff20743d42104b39287685c246346afbcdd3a1}"
        SET_SYSUPGRADE_SHA256="$(sha_from_manifest "$LV_MANIFEST" "$(basename "$DEFAULT_SYSUPGRADE")")"
        SET_SYSUPGRADE_SHA256="${SET_SYSUPGRADE_SHA256:-82b38583814890c0edcfe5f07f8de835c25d90a1fdc22f410b9987642abd3e68}"
        SET_REVISION="$(sed -n 's/^revision=//p' "$LV_DIR/w1700k-boot.info" 2>/dev/null || true)"
        ;;
    release)
        SET_LABEL="the smazurov release"
        DEFAULT_IMAGE="/tmp/smazurov-chainloader.multiupgrade.bin"
        URL="https://github.com/shortcake-fighter/multiupgrade/releases/download/smazurov-w1700k-boot-2026.11.12-069ef6f-multiupgrade-image/smazurov-chainloader.multiupgrade.bin"
        # Digests GitHub publishes for the release assets (288,664 and 11,927,552 bytes).
        SET_SHA256="85a4c3ca2322d32be75ec9f0d997d6460f497a7bdd490cc1ea2cb22aaa905faf"
        DEFAULT_RECOVERY="$SCRIPT_DIR/$TFTP_NAME"
        RECOVERY_URL="https://github.com/smazurov/w1700k-boot/releases/download/2026.11.12-069ef6f/$TFTP_NAME"
        SET_RECOVERY_SHA256="881949b01f00d2ddfeb2e2633bbb19aba7be86d344edb831d3ec06b6e07df41a"
        # The release ships no sysupgrade image: give SYSUPGRADE for --install.
        DEFAULT_SYSUPGRADE=""
        SYSUPGRADE_URL=""
        SET_SYSUPGRADE_SHA256=""
        SET_REVISION=""
        ;;
    *) echo "Error: IMAGES must be lv or release" >&2; exit 2 ;;
esac

IFACE="${IFACE:-eth0}"
TIME="${TIME:-3m}"
SHA256="${SHA256-$SET_SHA256}"
RECOVERY_SHA256="${RECOVERY_SHA256-$SET_RECOVERY_SHA256}"
SYSUPGRADE_FILE="${SYSUPGRADE:-$DEFAULT_SYSUPGRADE}"
if [ -n "${SYSUPGRADE:-}" ]; then
    SYSUPGRADE_SHA256="${SYSUPGRADE_SHA256-}"
else
    SYSUPGRADE_SHA256="${SYSUPGRADE_SHA256-$SET_SYSUPGRADE_SHA256}"
fi
EXPECTED_REVISION="${EXPECTED_REVISION-$SET_REVISION}"
WAIT_RECOVERY="${WAIT_RECOVERY:-20m}"
WAIT_REBOOT="${WAIT_REBOOT:-15m}"

usage() { sed -n '2,/^set -euo/{/^#/s/^# \{0,1\}//p}' "$0"; }
die() { echo "Error: $*" >&2; exit 1; }

# Print a file's SHA-256.
sha256_of() { sha256sum -- "$1" | cut -d' ' -f1; }

# Download URL to DEST through a temporary file: DEST appears only once it is
# complete and, when EXPECTED is set, matches that SHA-256.
fetch_verified() {
    local url="$1" dest="$2" expected="$3" partial
    command -v curl >/dev/null || die "no file at $dest and curl is not installed"
    command -v sha256sum >/dev/null || die "sha256sum is needed to check downloads"
    echo "Downloading:"
    echo "  $url"
    echo "  -> $dest"
    mkdir -p "$(dirname "$dest")"
    partial="$(mktemp "$dest.XXXXXX")"
    if ! curl -fL --proto '=https' --retry 3 --output "$partial" "$url"; then
        rm -f "$partial"
        die "download failed: $url"
    fi
    if [ -n "$expected" ] && [ "$(sha256_of "$partial")" != "${expected,,}" ]; then
        rm -f "$partial"
        die "downloaded file does not match SHA-256 $expected; nothing was kept"
    fi
    mv -f "$partial" "$dest"
}

# Get a default file unless it is already there with the expected SHA-256. An
# outdated one is replaced only after the new one has been downloaded and checked.
# A set you built yourself (no URL) is never touched.
ensure_file() {  # url, file, expected SHA-256
    if [ -f "$2" ]; then
        [ -n "$1" ] && [ -n "$3" ] || return 0
        [ "$(sha256_of "$2")" != "$(printf '%s' "$3" | tr '[:upper:]' '[:lower:]')" ] || return 0
        echo "$(basename "$2") is not the current version; getting the new one."
    fi
    [ -n "$1" ] || die "missing $2
       Your own images/lv folder is incomplete. Run ./make_lv_images.sh again, or
       rename the folder to use the published images."
    fetch_verified "$@"
}

CHECK_ONLY=0
SEND=1
TFTP=0
INSTALL=0
ASSUME_YES=0
FINISH=0
VERIFY=0
TFTP_FILE=""
IMAGE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --check) CHECK_ONLY=1 ;;
        --tftp|--tftp-only|--tftp=*|--tftp-only=*)
            [ "$TFTP" -eq 0 ] || die "give --tftp or --tftp-only once"
            TFTP=1
            case "$1" in --tftp-only*) SEND=0 ;; esac
            case "$1" in
                *=*) TFTP_FILE="${1#*=}"; [ -n "$TFTP_FILE" ] || die "${1%%=*}= needs a file" ;;
                *)
                    # An optional file follows; the chainloader IMAGE is never a .itb.
                    if [ $# -ge 2 ] && [[ "$2" == *.itb ]]; then
                        TFTP_FILE="$2"
                        shift
                    fi
                    ;;
            esac
            ;;
        --install) INSTALL=1 ;;
        --yes) ASSUME_YES=1 ;;
        --finish) FINISH=1 ;;
        --verify) VERIFY=1 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
        *)
            [ -z "$IMAGE" ] || die "only one image path is allowed"
            IMAGE="$1"
            ;;
    esac
    shift
done

if [ "$SEND" -eq 0 ] && [ -n "$IMAGE" ]; then
    die "--tftp-only sends no image; drop $IMAGE"
fi
if [ "$VERIFY" -eq 1 ]; then
    [ "$TFTP" -eq 0 ] && [ "$INSTALL" -eq 0 ] && [ -z "$IMAGE" ] && [ "$CHECK_ONLY" -eq 0 ] ||
        die "--verify takes no other options"
    SEND=0
fi
[ "$INSTALL" -eq 1 ] && TFTP=1
[ "$ASSUME_YES" -eq 0 ] || [ "$INSTALL" -eq 1 ] || die "--yes only goes with --install"
[ "$FINISH" -eq 0 ] || [ "$INSTALL" -eq 1 ] || die "--finish only goes with --install"
for var in WAIT_RECOVERY WAIT_REBOOT; do
    [[ "${!var}" =~ ^[0-9]+[smh]?$ ]] || die "$var must be a duration like 90s, 20m or 1h"
done
for var in SHA256 RECOVERY_SHA256 SYSUPGRADE_SHA256; do
    if [ -n "${!var}" ] && ! [[ "${!var}" =~ ^[0-9a-fA-F]{64}$ ]]; then
        die "$var must be 64 hex digits (or empty to skip the check)"
    fi
done

# ---------------------------------------------------------------- checks ---

if [ "$VERIFY" -eq 1 ]; then
    grep -qw "^$NETNS" <<< "$(ip netns list 2>/dev/null)" ||
        die "no $NETNS namespace. --verify reuses the one a running --tftp or --install holds."
else
[ -d "/sys/class/net/$IFACE" ] || die "interface $IFACE not found. Set IFACE=<name>.
       If an earlier run was interrupted while serving TFTP, run:
       sudo ip netns del $NETNS"
[ ! -e "/sys/class/net/$IFACE/wireless" ] || die "$IFACE is wireless. Use the wired interface."
if [ "$(cat "/sys/class/net/$IFACE/carrier" 2>/dev/null || echo 0)" != "1" ]; then
    if [ "$SEND" -eq 1 ]; then
        die "$IFACE has no link. Connect $IFACE to a yellow LAN port of the W1700K and power it on."
    fi
    echo "Note: $IFACE has no link yet. That is fine if the W1700K is off."
fi
fi
if [ "$TFTP" -eq 1 ] || [ "$VERIFY" -eq 1 ]; then
    command -v sha256sum >/dev/null || die "sha256sum is needed to check the recovery image"
    # Download only the default recovery image, never to a path the user named.
    if [ -z "$TFTP_FILE" ]; then
        TFTP_FILE="$DEFAULT_RECOVERY"
        ensure_file "$RECOVERY_URL" "$TFTP_FILE" "$RECOVERY_SHA256"
    fi
    [ -f "$TFTP_FILE" ] || die "recovery image not found: $TFTP_FILE"
    [ -s "$TFTP_FILE" ] || die "recovery image is empty: $TFTP_FILE"
    [ -r "$TFTP_FILE" ] || die "recovery image is not readable: $TFTP_FILE"
    echo "== Recovery image =="
    RECOVERY_ACTUAL="$(sha256_of "$TFTP_FILE")"
    echo "$TFTP_FILE  $(stat -c %s "$TFTP_FILE") bytes"
    echo "SHA-256 $RECOVERY_ACTUAL"
    if [ -z "$RECOVERY_SHA256" ]; then
        echo "Warning: RECOVERY_SHA256 is empty, so the recovery image's identity is not checked."
    elif [ "$RECOVERY_ACTUAL" != "${RECOVERY_SHA256,,}" ]; then
        die "recovery image SHA-256 mismatch (expected $RECOVERY_SHA256).
       If you meant to serve a different image, set RECOVERY_SHA256=<its hash>.
       If this is the default file, delete it and get it again ($IMAGES set)."
    else
        echo "SHA-256 matches $SET_LABEL."
    fi
fi
if [ "$TFTP" -eq 1 ]; then
    for tool in ip dnsmasq; do
        command -v "$tool" >/dev/null || die "$tool is needed to serve TFTP"
    done
    if grep -qw "^$NETNS" <<< "$(ip netns list 2>/dev/null)"; then
        die "network namespace $NETNS already exists (an earlier run?). Remove it: sudo ip netns del $NETNS"
    fi
fi
if [ "$INSTALL" -eq 1 ] || [ "$VERIFY" -eq 1 ]; then
    for tool in ssh python3 cmp; do
        command -v "$tool" >/dev/null || die "$tool is needed for --install and --verify"
    done
    for f in w1700k_postflash.sh w1700k_checks.py; do
        [ -f "$SCRIPT_DIR/$f" ] || die "$SCRIPT_DIR/$f is missing"
    done
fi
if [ "$INSTALL" -eq 1 ]; then
    [ -n "$SYSUPGRADE_FILE" ] || die "the $IMAGES set has no sysupgrade image.
       Give one: SYSUPGRADE=<file.itb> SYSUPGRADE_SHA256=<its hash> $0 --install"
    if [ -z "${SYSUPGRADE:-}" ]; then
        ensure_file "$SYSUPGRADE_URL" "$SYSUPGRADE_FILE" "$SYSUPGRADE_SHA256"
    fi
    [ -f "$SYSUPGRADE_FILE" ] || die "sysupgrade image not found: $SYSUPGRADE_FILE"
    echo "== Sysupgrade image =="
    SYSUPGRADE_ACTUAL="$(sha256_of "$SYSUPGRADE_FILE")"
    echo "$SYSUPGRADE_FILE  $(stat -c %s "$SYSUPGRADE_FILE") bytes"
    echo "SHA-256 $SYSUPGRADE_ACTUAL"
    if [ -z "$SYSUPGRADE_SHA256" ]; then
        echo "Warning: SYSUPGRADE_SHA256 is empty, so the sysupgrade image's identity is not checked."
    elif [ "$SYSUPGRADE_ACTUAL" != "${SYSUPGRADE_SHA256,,}" ]; then
        die "sysupgrade image SHA-256 mismatch (expected $SYSUPGRADE_SHA256)"
    else
        echo "SHA-256 matches $SET_LABEL."
    fi
    echo "Expected OpenWrt revision: ${EXPECTED_REVISION:-none pinned}"
fi

if [ "$SEND" -eq 1 ]; then
    [ -f "$SENDER" ] || die "MultiUpgrade sender not found: $SENDER
       Clone it and point this script at it, e.g.:
         git clone https://github.com/shortcake-fighter/multiupgrade
         MULTIUPGRADE_DIR=\$PWD/multiupgrade $0 ..."
    command -v python3 >/dev/null || die "python3 is not installed"

    # Download only the default image, never to a path the user named.
    if [ -z "$IMAGE" ]; then
        IMAGE="$DEFAULT_IMAGE"
        ensure_file "$URL" "$IMAGE" "$SHA256"
    fi
    [ -f "$IMAGE" ] || die "image not found: $IMAGE"
    [ -s "$IMAGE" ] || die "image is empty: $IMAGE"

    SENDER_ARGS=("$IMAGE")
    if [ -n "$SHA256" ]; then
        SENDER_ARGS+=(--sha256 "$SHA256")
    else
        echo "Warning: SHA256 is empty, so the image's identity is not checked."
    fi

    # Offline validation: structure, CRCs, hash, packet rebuild. No socket.
    echo "== Offline check (no packets sent) =="
    python3 "$SENDER" "${SENDER_ARGS[@]}" --dry-run || \
        die "offline check failed. If you meant to send a different image, set SHA256=<its hash>."
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    [ "$TFTP" -eq 0 ] || echo "Recovery image OK: $TFTP_FILE"
    [ "$INSTALL" -eq 0 ] || echo "Sysupgrade image OK: $SYSUPGRADE_FILE"
    echo "Check passed. No packets were sent and no network settings were changed."
    exit 0
fi

# ------------------------------------------------------------- privileges ---

if [ "$(id -u)" -eq 0 ]; then
    AS_ROOT=()
else
    command -v sudo >/dev/null || die "raw Ethernet and namespaces need root. Run this script as root."
    AS_ROOT=(sudo -n)
fi

# Signal a process we started, which may be running under sudo as root.
signal() {
    kill "-$1" "$2" 2>/dev/null || "${AS_ROOT[@]}" kill "-$1" "$2" 2>/dev/null || true
}

# ------------------------------------------------------------------- TFTP ---

TFTP_DIR=""
NM_RELEASED=0
NETNS_MADE=0
DNSMASQ_PID=""

# Stop every process in the namespace (dnsmasq, any ssh). Signalling the
# sudo that started dnsmasq is not enough: sudo does not relay a signal sent
# from its own process group, and background jobs ignore Ctrl-C.
netns_kill() {
    local pids sig
    for sig in TERM TERM TERM TERM KILL; do
        pids="$("${AS_ROOT[@]}" ip netns pids "$NETNS" 2>/dev/null || true)"
        [ -n "$pids" ] || return 0
        # shellcheck disable=SC2086 # one PID per word
        "${AS_ROOT[@]}" kill "-$sig" $pids 2>/dev/null || true
        sleep 0.5
    done
}

# Run a cleanup step as root. sudo -n first; if its password cache has
# expired and there is a terminal, ask again rather than leave eth0 stranded.
as_root_cleanup() {
    "${AS_ROOT[@]}" "$@" 2>/dev/null && return 0
    [ "${#AS_ROOT[@]}" -gt 0 ] && [ -t 0 ] || return 1
    echo "sudo needs your password again to finish cleaning up:" >&2
    sudo "$@"
}

tftp_down() {
    [ "$NETNS_MADE" -eq 0 ] || netns_kill
    if [ -n "$DNSMASQ_PID" ]; then
        signal TERM "$DNSMASQ_PID"
        wait "$DNSMASQ_PID" 2>/dev/null || true
        DNSMASQ_PID=""
    fi
    if [ "$NETNS_MADE" -eq 1 ]; then
        if ! as_root_cleanup ip netns del "$NETNS"; then
            echo "Error: could not remove the $NETNS namespace, so $IFACE is still inside it." >&2
            echo "       Run: sudo ip netns del $NETNS; sudo nmcli device set $IFACE managed yes" >&2
        fi
        NETNS_MADE=0
        # A physical interface returns to the main namespace once its
        # namespace is gone. Give the kernel a moment.
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            [ -d "/sys/class/net/$IFACE" ] && break
            sleep 0.5
        done
        if [ -d "/sys/class/net/$IFACE" ]; then
            echo "$IFACE is back in the main network namespace."
        else
            echo "Warning: $IFACE has not come back yet. Check with: ip link" >&2
        fi
    fi
    if [ "$NM_RELEASED" -eq 1 ]; then
        as_root_cleanup nmcli device set "$IFACE" managed yes ||
            echo "Error: could not hand $IFACE back to NetworkManager. Run: sudo nmcli device set $IFACE managed yes" >&2
        NM_RELEASED=0
    fi
    if [ -n "$TFTP_DIR" ]; then
        rm -rf "$TFTP_DIR"
        TFTP_DIR=""
    fi
}

tftp_up() {
    # dnsmasq drops to an unprivileged user, so serve a world-readable copy
    # in a directory that holds nothing else.
    TFTP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/w1700k-tftp.XXXXXX")"
    chmod 755 "$TFTP_DIR"
    install -m 644 "$TFTP_FILE" "$TFTP_DIR/$TFTP_NAME"
    # Check the copy that is actually served, in case the file changed since
    # the check at the start.
    if [ -n "$RECOVERY_SHA256" ] &&
       [ "$(sha256_of "$TFTP_DIR/$TFTP_NAME")" != "${RECOVERY_SHA256,,}" ]; then
        die "the recovery image changed since it was checked; not serving it"
    fi

    # Keep NetworkManager from fighting over the interface while it is away.
    if command -v nmcli >/dev/null &&
       [ "$(nmcli -g GENERAL.STATE device show "$IFACE" 2>/dev/null)" != "10 (unmanaged)" ]; then
        "${AS_ROOT[@]}" nmcli device set "$IFACE" managed no
        NM_RELEASED=1
    fi

    "${AS_ROOT[@]}" ip netns add "$NETNS"
    NETNS_MADE=1
    "${AS_ROOT[@]}" ip link set "$IFACE" netns "$NETNS"
    "${AS_ROOT[@]}" ip -n "$NETNS" link set lo up
    "${AS_ROOT[@]}" ip -n "$NETNS" addr add "$HOST_ADDR" dev "$IFACE"
    "${AS_ROOT[@]}" ip -n "$NETNS" link set "$IFACE" up

    # TFTP only: --port=0 turns DNS off, and no dhcp-range means no DHCP.
    "${AS_ROOT[@]}" ip netns exec "$NETNS" dnsmasq \
        --keep-in-foreground --conf-file=/dev/null --pid-file= \
        --no-hosts --no-resolv --port=0 \
        --bind-interfaces --listen-address="${HOST_ADDR%/*}" \
        --enable-tftp --tftp-root="$TFTP_DIR" --log-facility=- &
    DNSMASQ_PID=$!
    sleep 1
    kill -0 "$DNSMASQ_PID" 2>/dev/null || "${AS_ROOT[@]}" kill -0 "$DNSMASQ_PID" 2>/dev/null || \
        die "dnsmasq did not start (see its message above)"
    echo "TFTP server ready on ${HOST_ADDR%/*} ($IFACE, namespace $NETNS)."
    echo "Serving $TFTP_FILE as $TFTP_NAME."
}

serve_until_ctrl_c() {
    echo
    echo "Wi-Fi and your normal routes are unchanged. dnsmasq logs each transfer"
    echo "below (\"sent ... to $ROUTER_IP\"). Press Ctrl-C to stop serving and"
    echo "give $IFACE back to the system."
    STOP=0
    trap 'STOP=1' INT TERM
    while [ "$STOP" -eq 0 ]; do
        wait "$DNSMASQ_PID" 2>/dev/null && break
        [ "$STOP" -eq 1 ] || { echo "dnsmasq stopped unexpectedly." >&2; break; }
    done
    trap - INT TERM
}

# --install and --verify: the stages in w1700k_postflash.sh, each run in a
# subshell so a failure there leaves this script (and the namespace) up.
# shellcheck source=w1700k_postflash.sh
. "$SCRIPT_DIR/w1700k_postflash.sh"

after_tftp() {
    local rc=0
    if [ "$INSTALL" -eq 0 ]; then
        serve_until_ctrl_c
        return
    fi
    ( post_flash_install ) || rc=$?
    echo
    if [ "$rc" -eq 0 ]; then
        echo "== Done: OpenWrt is installed and checked =="
        local move='uci set network.lan.ipaddr=192.168.2.1/24 && uci -q delete network.lan.netmask; uci commit network && (sleep 2; /etc/init.d/network restart) >/dev/null 2>&1 &'
        if [ "$FINISH" -eq 1 ]; then
            echo "Applying the move off 192.168.1.x (to 192.168.2.1) over SSH..."
            if rsh "$move"; then
                echo "  ok    the router is switching to 192.168.2.1"
            else
                echo "  !!    could not apply it over SSH; once $IFACE has a 192.168.2.x" >&2
                echo "        lease, do it by hand: ssh root@192.168.2.1 '$move'" >&2
            fi
            echo
            echo "Install finished. Tearing down the namespace and giving $IFACE back."
            echo "Still to do (only this): set a root password. Once $IFACE gets a"
            echo "192.168.2.x lease, run:  ssh root@192.168.2.1   then: passwd"
            echo "Then open http://192.168.2.1"
            return 0
        fi
        echo "The install is finished. The router is still at 192.168.1.1, reachable only"
        echo "through the $NETNS namespace, until you press Ctrl-C to clean up. Before that:"
        echo "  1. Set a root password:     ./w1700k_ssh.sh   then: passwd"
        echo "  2. Move it off 192.168.1.x: ./w1700k_ssh.sh '$move'"
        echo "  3. Press Ctrl-C here (stops serving, returns $IFACE), then use http://192.168.2.1"
        echo "     Or re-run with --finish to do step 2 and the teardown for you."
    else
        echo "== Stopped: see FAIL above =="
        echo "Nothing after the failed step was written. The namespace stays up, so you"
        echo "can look around with ./w1700k_ssh.sh."
        echo "To resume without sending the chainloader again: press Ctrl-C, then run"
        echo "  $0 --tftp-only --install"
        echo "It picks up from the recovery system, or only checks a finished install."
    fi
    serve_until_ctrl_c
}

SUDO_KEEPALIVE_PID=""
cleanup() {
    # A second Ctrl-C, or closing the terminal, must not cut the teardown short.
    trap '' INT TERM HUP
    [ "$TFTP" -eq 0 ] || tftp_down
    if [ -n "$SUDO_KEEPALIVE_PID" ]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
        wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'exit 129' HUP

if [ "${#AS_ROOT[@]}" -gt 0 ]; then
    sudo -v
    # Later steps use sudo -n (no prompt): stopping the sender, then the
    # TFTP setup after a broadcast that may outlast sudo's password cache.
    # Refresh the cache every 30 seconds until the script exits.
    ( while sleep 30; do sudo -n -v 2>/dev/null || true; done ) &
    SUDO_KEEPALIVE_PID=$!
fi

if [ "$VERIFY" -eq 1 ]; then
    rc=0
    ( post_flash_verify ) || rc=$?
    echo
    [ "$rc" -eq 0 ] && echo "== All checks passed ==" || echo "== Some checks failed: see FAIL above =="
    exit "$rc"
fi

if [ "$SEND" -eq 0 ]; then
    tftp_up
    echo
    if [ "$INSTALL" -eq 1 ]; then
        echo "Power on the W1700K if it is off. If it is already running (LED blinking"
        echo "blue, or installing), leave it alone: the script picks it up from there."
    else
        echo "Power on (or power-cycle) the W1700K now."
    fi
    after_tftp
    exit 0
fi

# -------------------------------------------------------------- broadcast ---

echo
echo "== Live broadcast =="
echo "Images: $SET_LABEL (IMAGES=$IMAGES)"
echo "Interface: $IFACE   Duration: $TIME   Wi-Fi: unchanged"
echo "Steps you will follow while this script runs:"
echo "  [step 1] Unplug the W1700K now. When you press Enter below the broadcast"
echo "           starts; plug it back in right after, so it boots into the"
echo "           broadcast and receives the chainloader."
echo "  [step 2] Keep power and Ethernet connected. Wait for the sender to stop."
if [ "$TFTP" -eq 1 ]; then
    echo "  [step 3] The script starts the TFTP server. Then power-cycle the W1700K again."
else
    echo "  [step 3] When the sender stops, power-cycle the W1700K again."
fi
if [ "$INSTALL" -eq 1 ]; then
    echo "  [step 4] The script waits for the recovery system, checks it, asks you"
    echo "           to type yes, installs OpenWrt and checks the result."
else
    echo "  [step 4] Wait about 10 minutes. The chainloader is ready when the LED is blue."
fi
echo
if [ -t 0 ]; then
    read -r -p "Unplug the W1700K, then press Enter to start the broadcast (Ctrl-C to cancel)... "
fi

"${AS_ROOT[@]}" python3 "$SENDER" "${SENDER_ARGS[@]}" --interface "$IFACE" --time "$TIME" &
SENDER_PID=$!

INTERRUPTED=0
SIGNALLED=0
trap 'INTERRUPTED=1; SIGNALLED=1; signal TERM "$SENDER_PID"' INT TERM

# Reminders run beside the sender, so the wait below never depends on being
# allowed to probe a root-owned process.
(
    start=$SECONDS
    while sleep 15; do
        now=$((SECONDS - start))
        if [ "$now" -lt 45 ]; then
            printf '\n[step 1] %02d:%02d elapsed. If the W1700K is still off, plug it back in now.\n' $((now / 60)) $((now % 60))
        else
            printf '\n[step 2] %02d:%02d elapsed. Keep power and Ethernet connected. Wait for the sender to stop.\n' $((now / 60)) $((now % 60))
        fi
    done
) &
REMINDER_PID=$!

printf '\n[step 1] Broadcast running. Plug the W1700K back in now (power it on) so it boots into the broadcast and receives the chainloader.\n'

# A trapped signal interrupts wait; wait again for the sender's real status.
while :; do
    SIGNALLED=0
    STATUS=0
    wait "$SENDER_PID" || STATUS=$?
    [ "$SIGNALLED" -eq 1 ] || break
done
kill "$REMINDER_PID" 2>/dev/null || true
wait "$REMINDER_PID" 2>/dev/null || true
trap - INT TERM

echo
if [ "$INTERRUPTED" -eq 1 ]; then
    echo "Sender stopped early. The W1700K may still be writing flash:"
    echo "do not remove its power until its LED shows it has finished."
    exit 130
fi
if [ "$STATUS" -ne 0 ]; then
    echo "Sender failed (exit status $STATUS). See its message above."
    echo "Do not power-cycle yet if the W1700K might have received part of the image."
    exit "$STATUS"
fi

if [ "$TFTP" -eq 1 ]; then
    tftp_up
fi
echo "[step 3] Sender stopped. Power-cycle the W1700K now: unplug power, wait 2 seconds, plug it back in."
echo "         If this router already ran OpenWrt before this install: once the LED turns"
echo "         red, hold reset until it turns blue. Otherwise it starts the old OpenWrt."
echo "         On a stock router, do not press anything."
if [ "$INSTALL" -eq 1 ]; then
    echo "[step 4] The script takes it from here: it waits for the recovery system"
    echo "         (LED blinking blue), checks it, and asks before installing."
    if [ -t 0 ]; then
        read -r -p "Press Enter once the W1700K is powered back on (the $WAIT_RECOVERY wait for recovery starts then)... "
    fi
else
    echo "[step 4] Wait about 10 minutes. The chainloader is ready when the LED is blue."
fi
if [ "$TFTP" -eq 1 ]; then
    after_tftp
else
    echo "[next]   The chainloader asks ${HOST_ADDR%/*} for $TFTP_NAME by TFTP."
    echo "         To serve it without turning Wi-Fi off, run:"
    echo "         $0 --tftp-only"
    echo "         (it checks, and for IMAGES=release downloads, the matching recovery image)"
fi
exit
}
