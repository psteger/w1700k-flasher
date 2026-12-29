#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# macOS version of send_w1700k_chainloader.sh: send the W1700K chainloader
# image with MultiUpgrade, serve its TFTP recovery image, and optionally
# install OpenWrt over SSH.
#
# TURN WI-FI AND ANY VPN OFF WHEN THE SCRIPT ASKS. The router comes up at
# 192.168.1.1, an address many home networks also use, and macOS cannot isolate
# one interface the way the Linux version does. Downloads and image checks run
# first, while you are still online. The script never switches Wi-Fi itself.
#
# For TFTP and SSH, the Ethernet service gets the fixed address 192.168.1.254
# until the script exits. Then its earlier settings are put back.
#
# Usage:
#   ./send_w1700k_chainloader_macos.sh [--check] [--tftp [FILE.itb] | --tftp-only [FILE.itb]]
#                                      [--install [--yes] [--finish]] [IMAGE]
#   ./send_w1700k_chainloader_macos.sh --verify
#
#   Whole unit, start to finish:   ./send_w1700k_chainloader_macos.sh --install
#
#   --check          Validate the images only (downloading any that are
#                    missing). No packets, no network changes, no cable needed.
#   --tftp [FILE]    After the broadcast, serve the recovery image by TFTP.
#   --tftp-only [FILE] Serve the recovery image without sending the chainloader.
#   --install        After TFTP (implies --tftp): wait for the recovery system,
#                    check the unit, back up its vendor partition to backups/,
#                    and, after you type yes, install OpenWrt and check it.
#                    To resume (chainloader already sent): --tftp-only --install
#   --yes            Install without asking you to type yes.
#   --finish         After a successful --install, move the router to
#                    192.168.2.1 and restore the Ethernet settings. Only the
#                    root password is left for you to set.
#   --verify         Only check an installed unit at 192.168.1.1. Read-only.
#   IMAGE            Chainloader image (default: the selected IMAGES set's)
#
# Environment:
#   MULTIUPGRADE_DIR  Clone of shortcake-fighter/multiupgrade (or SENDER=<script>)
#   IFACE            Wired interface, such as en7 (default: the only connected one)
#   IMAGES           lv (your own build in images/lv/, or else the newest
#                    published set, downloaded to images/lv-<date>/ unless
#                    already there) or release (smazurov's, W25N04KV only).
#                    Default: lv, or release if there is no lv set at all
#   TIME             Broadcast duration (default: 3m)
#   SHA256, RECOVERY_SHA256
#                    Expected hashes (default: the set's; empty skips the check)
#   SYSUPGRADE, SYSUPGRADE_SHA256
#                    OpenWrt sysupgrade .itb for --install, and its hash
#   EXPECTED_REVISION  Revision the recovery and install must report
#   WAIT_RECOVERY, WAIT_REBOOT
#                    How long to wait for each (default: 20m, 15m)
#
# Works with the bash 3.2 that macOS ships. Needs python3 3.8 or later.
set -euo pipefail

# One { ... } block, so bash reads it all before running any of it: editing
# this file while a run is waiting cannot change that run.
{

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SENDER="${SENDER:-${MULTIUPGRADE_DIR:-$SCRIPT_DIR/vendor/multiupgrade}/multiupgrade-sender.py}"
HOST_IP="192.168.1.254"
ROUTER_IP="192.168.1.1"
TFTP_NAME="openwrt-airoha-an7581-gemtek_w1700k-ubi-initramfs-recovery.itb"

usage() { awk 'NR < 3 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; }
die() { echo "Error: $*" >&2; exit 1; }
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# w1700k_postflash.sh uses these two GNU commands. (Those inside its remote
# command strings run on the router and are not affected.)
sha256sum() { shasum -a 256 "$@"; }
stat() {  # only: stat -c %s FILE
    [ "$1 $2" = "-c %s" ] || { echo "stat: unsupported use: $*" >&2; return 1; }
    wc -c < "$3" | tr -d ' '
}
sha256_of() { sha256sum < "$1" | cut -d' ' -f1; }

[ "$(uname -s)" = Darwin ] || die "this version is for macOS. On Linux use ./send_w1700k_chainloader.sh"

# ------------------------------------------------------------- image sets ---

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
        manifest_sha() {
            [ ! -f "$LV_DIR/SHA256SUMS" ] ||
                awk -v f="$1" '$2 == f || $2 == "*" f { print $1; exit }' "$LV_DIR/SHA256SUMS"
        }
        DEFAULT_IMAGE="$LV_DIR/w1700k-lv-chainloader.multiupgrade.bin"
        URL="${LV_URL:+$LV_URL/$(basename "$DEFAULT_IMAGE")}"
        DEFAULT_RECOVERY="$LV_DIR/$TFTP_NAME"
        RECOVERY_URL="${LV_URL:+$LV_URL/$TFTP_NAME}"
        DEFAULT_SYSUPGRADE="$LV_DIR/openwrt-airoha-an7581-gemtek_w1700k-ubi-squashfs-sysupgrade.itb"
        SYSUPGRADE_URL="${LV_URL:+$LV_URL/$(basename "$DEFAULT_SYSUPGRADE")}"
        SET_SHA256="$(manifest_sha "$(basename "$DEFAULT_IMAGE")")"
        SET_RECOVERY_SHA256="$(manifest_sha "$TFTP_NAME")"
        SET_SYSUPGRADE_SHA256="$(manifest_sha "$(basename "$DEFAULT_SYSUPGRADE")")"
        SET_REVISION="$(sed -n 's/^revision=//p' "$LV_DIR/w1700k-boot.info" 2>/dev/null || true)"
        ;;
    release)
        # Same files and digests as send_w1700k_chainloader.sh.
        DEFAULT_IMAGE="/tmp/smazurov-chainloader.multiupgrade.bin"
        URL="https://github.com/shortcake-fighter/multiupgrade/releases/download/smazurov-w1700k-boot-2026.11.12-069ef6f-multiupgrade-image/smazurov-chainloader.multiupgrade.bin"
        SET_SHA256="85a4c3ca2322d32be75ec9f0d997d6460f497a7bdd490cc1ea2cb22aaa905faf"
        DEFAULT_RECOVERY="$SCRIPT_DIR/$TFTP_NAME"
        RECOVERY_URL="https://github.com/smazurov/w1700k-boot/releases/download/2026.11.12-069ef6f/$TFTP_NAME"
        SET_RECOVERY_SHA256="881949b01f00d2ddfeb2e2633bbb19aba7be86d344edb831d3ec06b6e07df41a"
        DEFAULT_SYSUPGRADE=""
        SYSUPGRADE_URL=""
        SET_SYSUPGRADE_SHA256=""
        SET_REVISION=""
        ;;
    *) die "IMAGES must be lv or release" ;;
esac

IFACE_WANTED="${IFACE:-}"
TAB=$'\t'
NEWLINE=$'\n'
IFACE=""
SERVICE=""
TIME="${TIME:-3m}"
SYSUPGRADE_FILE="${SYSUPGRADE:-$DEFAULT_SYSUPGRADE}"
EXPECTED_REVISION="${EXPECTED_REVISION-$SET_REVISION}"
WAIT_RECOVERY="${WAIT_RECOVERY:-20m}"
WAIT_REBOOT="${WAIT_REBOOT:-15m}"

# -------------------------------------------------------------- arguments ---

CHECK_ONLY=0 SEND=1 TFTP=0 INSTALL=0 ASSUME_YES=0 FINISH=0 VERIFY=0
TFTP_FILE="" IMAGE=""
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
        *) [ -z "$IMAGE" ] || die "only one image path is allowed"; IMAGE="$1" ;;
    esac
    shift
done
if [ "$SEND" -eq 0 ] && [ -n "$IMAGE" ]; then
    die "--tftp-only sends no image; drop $IMAGE"
fi
if [ "$VERIFY" -eq 1 ]; then
    [ "$TFTP$INSTALL$CHECK_ONLY" = 000 ] && [ -z "$IMAGE" ] || die "--verify takes no other options"
    SEND=0
fi
[ "$INSTALL" -eq 0 ] || TFTP=1
[ "$ASSUME_YES" -eq 0 ] || [ "$INSTALL" -eq 1 ] || die "--yes only goes with --install"
[ "$FINISH" -eq 0 ] || [ "$INSTALL" -eq 1 ] || die "--finish only goes with --install"
for var in WAIT_RECOVERY WAIT_REBOOT TIME; do
    [[ "${!var}" =~ ^[0-9]+[smh]?$ ]] || die "$var must be a duration like 90s, 20m or 1h"
done
[ "$(id -u)" -ne 0 ] || die "run this as your normal user. It asks for your password when it needs sudo."

cat <<NOTICE
== Before you start ==
This Mac must be off every other network while it talks to the router. The
router uses $ROUTER_IP, which may also be your home network's address.

  1. First, the images are checked. Stay online for that.
  2. Then the script stops and asks you to turn off Wi-Fi and any VPN, and to
     connect this Mac by Ethernet to a yellow LAN port of the W1700K.

You have no internet until it finishes, so open any instructions you need now.
On a laptop, connect the charger and keep the lid open.

NOTICE

# ---------------------------------------------- offline checks, downloads ---

for tool in shasum curl ssh cmp networksetup ifconfig route; do
    command -v "$tool" >/dev/null || die "$tool is missing"
done
# /usr/bin/python3 may be only a stub that offers to install the developer
# tools, so run it rather than look for it.
PYTHON="$(python3 -c 'import sys; print(sys.executable if sys.version_info >= (3, 8) else "")' 2>/dev/null || true)"
[ -n "$PYTHON" ] || die "python3 3.8 or later is needed. Install it with: xcode-select --install"
for f in w1700k_postflash.sh w1700k_checks.py w1700k_tftpd.py; do
    [ -f "$SCRIPT_DIR/$f" ] || die "$SCRIPT_DIR/$f is missing"
done

# Download URL to DEST; DEST appears only once complete and matching EXPECTED.
fetch_default() {
    local url="$1" dest="$2" expected="$3" partial
    echo "Downloading $url"
    mkdir -p "$(dirname "$dest")"
    partial="$(mktemp "$dest.XXXXXX")"
    if ! curl -fL --proto '=https' --retry 3 --output "$partial" "$url"; then
        rm -f "$partial"
        die "download failed: $url"
    fi
    if [ -n "$expected" ] && [ "$(sha256_of "$partial")" != "$(lower "$expected")" ]; then
        rm -f "$partial"
        die "the download does not match SHA-256 $expected; nothing was kept"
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
    fetch_default "$@"
}

# Check FILE against the hash in the variable named VAR. An unset variable
# means the set's hash, which must exist; an empty one skips the check.
check_file() {  # label, file, variable, the set's hash
    local label="$1" file="$2" var="$3" expected actual
    if [ -n "${!var+set}" ]; then expected="${!var}"; else
        expected="$4"
        [ -n "$expected" ] || die "no known SHA-256 for the $label.
       For the lv set, the SHA256SUMS beside it must list it. Otherwise set $var."
    fi
    if [ -n "$expected" ] && ! [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]]; then
        die "$var must be 64 hex digits (or empty to skip the check)"
    fi
    [ -s "$file" ] && [ -r "$file" ] || die "$label is missing, empty or unreadable: $file"
    actual="$(sha256_of "$file")"
    echo "== $label =="
    echo "$file"
    if [ -z "$expected" ]; then
        echo "Warning: $var is empty, so this file's identity is not checked."
    elif [ "$actual" != "$(lower "$expected")" ]; then
        die "$label SHA-256 mismatch
       expected $expected
       found    $actual"
    else
        echo "SHA-256 matches ($actual)"
    fi
    CHECKED_SHA256="$actual"
}

if [ "$SEND" -eq 1 ]; then
    [ -f "$SENDER" ] || die "MultiUpgrade sender not found: $SENDER
       Get it and point this script at it:
         git clone https://github.com/shortcake-fighter/multiupgrade
         MULTIUPGRADE_DIR=\"\$PWD/multiupgrade\" $0 ..."
    if [ -z "$IMAGE" ]; then
        IMAGE="$DEFAULT_IMAGE"
        ensure_file "$URL" "$IMAGE" "${SHA256-$SET_SHA256}"
    fi
    check_file "Chainloader image" "$IMAGE" SHA256 "$SET_SHA256"
    IMAGE_SHA256="$CHECKED_SHA256"
    "$PYTHON" -B "$SENDER" "$IMAGE" --sha256 "$IMAGE_SHA256" --dry-run ||
        die "the sender rejected the chainloader image"
fi
if [ "$TFTP" -eq 1 ] || [ "$VERIFY" -eq 1 ]; then
    if [ -z "$TFTP_FILE" ]; then
        TFTP_FILE="$DEFAULT_RECOVERY"
        ensure_file "$RECOVERY_URL" "$TFTP_FILE" "${RECOVERY_SHA256-$SET_RECOVERY_SHA256}"
    fi
    check_file "Recovery image" "$TFTP_FILE" RECOVERY_SHA256 "$SET_RECOVERY_SHA256"
    TFTP_SHA256="$CHECKED_SHA256"
fi
if [ "$INSTALL" -eq 1 ]; then
    [ -n "$SYSUPGRADE_FILE" ] || die "the $IMAGES set has no sysupgrade image.
       Give one: SYSUPGRADE=<file.itb> SYSUPGRADE_SHA256=<its hash> $0 --install"
    if [ -n "${SYSUPGRADE:-}" ]; then
        SET_SYSUPGRADE_SHA256=""
    else
        ensure_file "$SYSUPGRADE_URL" "$SYSUPGRADE_FILE" "${SYSUPGRADE_SHA256-$SET_SYSUPGRADE_SHA256}"
    fi
    check_file "Sysupgrade image" "$SYSUPGRADE_FILE" SYSUPGRADE_SHA256 "$SET_SYSUPGRADE_SHA256"
    echo "Expected OpenWrt revision: ${EXPECTED_REVISION:-none pinned}"
fi
if [ "$CHECK_ONLY" -eq 1 ]; then
    echo
    echo "Check passed. No packets were sent and no network settings were changed."
    exit 0
fi

# ---------------------------------------------------------- network state ---

# Wired interfaces that have an enabled network service, one per line:
# device <tab> service name. Service names may contain spaces.
wired_services() {
    networksetup -listnetworkserviceorder | awk '
        /^\([0-9*]+\) / { off = /^\(\*/; name = $0; sub(/^\([0-9*]+\) /, "", name); next }
        /^\(Hardware Port: / {
            port = $0; sub(/^\(Hardware Port: /, "", port); sub(/, Device: .*/, "", port)
            dev = $0;  sub(/.*, Device: /, "", dev);        sub(/\)$/, "", dev)
            if (off || dev !~ /^en[0-9]+$/) next
            if (port ~ /^(Wi-Fi|AirPort|Bluetooth|iPhone|iPad|Thunderbolt [0-9B])/) next
            print dev "\t" name
        }'
}
has_link() { grep -q 'status: active' <<< "$(ifconfig "$1" 2>/dev/null)"; }
has_address() { grep -q "inet $HOST_IP " <<< "$(ifconfig "$IFACE" 2>/dev/null)"; }
route_interface() { route -n get "$ROUTER_IP" 2>/dev/null | awk '$1 == "interface:" { print $2 }'; }

# Set IFACE and SERVICE, or print why not and return 1.
pick_interface() {
    local all line linked="" count=0
    all="$(wired_services)"
    if [ -n "$IFACE_WANTED" ]; then
        line="$(awk -F'\t' -v d="$IFACE_WANTED" '$1 == d { print; exit }' <<< "$all")"
        [ -n "$line" ] || {
            echo "  - $IFACE_WANTED is not a wired interface with an enabled network service."
            return 1
        }
    else
        while IFS= read -r line; do
            [ -n "$line" ] && has_link "${line%%$TAB*}" || continue
            linked="$linked$line$NEWLINE"
            count=$((count + 1))
        done <<< "$all"
        if [ "$count" -eq 0 ] && [ "$SEND" -eq 0 ] && [ -n "$all" ] && [ "$(wc -l <<< "$all")" -eq 1 ]; then
            linked="$all"    # router still off, but only one adapter it can be
        elif [ "$count" -eq 0 ]; then
            echo "  - No Ethernet link. Connect the cable to a yellow LAN port and power the W1700K on."
            return 1
        elif [ "$count" -gt 1 ]; then
            echo "  - More than one Ethernet connection. Unplug the others, or rerun with IFACE=<device>:"
            printf '%s' "$linked" | sed 's/^/      /'
            return 1
        fi
        line="${linked%%$NEWLINE*}"
    fi
    IFACE="${line%%$TAB*}"
    SERVICE="${line#*$TAB}"
    if [ "$SEND" -eq 1 ] && ! has_link "$IFACE"; then
        echo "  - $IFACE has no link. Connect it to a yellow LAN port and power the W1700K on."
        return 1
    fi
}

# Print what still has to change before the router can be reached safely.
network_problems() {
    local wifi rc=0 other
    wifi="$(networksetup -listallhardwareports |
        awk '/^Hardware Port: (Wi-Fi|AirPort)$/ { getline; print $2; exit }')"
    if [ -n "$wifi" ] && grep -q ': On$' <<< "$(networksetup -getairportpower "$wifi" 2>/dev/null)"; then
        echo "  - Wi-Fi is on. Turn it off in the menu bar or Control Center."
        rc=1
    fi
    pick_interface || rc=1
    for other in $(ifconfig | awk '/^[a-z]/ { dev = $1; sub(/:$/, "", dev) }
                                   $1 == "inet" && $2 ~ /^192\.168\.1\./ { print dev }' | sort -u); do
        [ "$other" = "$IFACE" ] || [ -z "$IFACE" ] || {
            echo "  - $other is also on a 192.168.1.x network. Disconnect it."
            rc=1
        }
    done
    return "$rc"
}

wait_for_isolation() {
    echo
    echo "== Disconnect now =="
    echo "  1. Turn Wi-Fi OFF (not just disconnected: macOS would rejoin)."
    echo "  2. Disconnect any VPN."
    echo "  3. Connect Ethernet from this Mac to a yellow LAN port of the W1700K."
    [ "$SEND" -eq 0 ] || echo "  4. Power the W1700K on, so the connection can be checked."
    while :; do
        [ ! -t 0 ] || read -r -p "Press Enter when that is done (Ctrl-C to cancel)... "
        # Not in a subshell: network_problems sets IFACE and SERVICE.
        if network_problems > "$STATE_DIR/problems"; then break; fi
        echo "Not ready yet:"
        cat "$STATE_DIR/problems"
        [ -t 0 ] || die "the network is not ready"
    done
    echo "Using $IFACE ($SERVICE). Wi-Fi is off."
}

# ---------------------------------------------------------------- cleanup ---

STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/w1700k.XXXXXX")"
export TMPDIR="$STATE_DIR"     # the install stages put their scratch files here
exec 3>&2                      # the terminal, even where stderr is captured
RESTORE=()
TFTPD_PID=""
SENDER_PID=""
REMINDER_PID=""
KEEPALIVE_PID=""

# sudo does not pass on a signal sent from its own process group, so signal
# the process it runs.
stop_sender() {
    [ -n "$SENDER_PID" ] || return 0
    sudo -n pkill -TERM -P "$SENDER_PID" 2>/dev/null || true
}

network_down() {
    if [ -s "$STATE_DIR/tftpd.pid" ]; then
        kill "$(cat "$STATE_DIR/tftpd.pid")" 2>/dev/null || true
    fi
    if [ -n "$TFTPD_PID" ]; then
        sudo -n pkill -TERM -P "$TFTPD_PID" 2>/dev/null || true
        wait "$TFTPD_PID" 2>/dev/null || true
        TFTPD_PID=""
    fi
    [ "${#RESTORE[@]}" -gt 0 ] || return 0
    if sudo -n "${RESTORE[@]}" 2>/dev/null || { [ -t 0 ] && sudo "${RESTORE[@]}"; }; then
        echo "The settings of $IFACE ($SERVICE) are restored."
    else
        echo "Error: could not restore the settings of $IFACE. Run:" >&2
        printf '      ' >&2
        printf ' %q' sudo "${RESTORE[@]}" >&2
        echo >&2
    fi
    RESTORE=()
    echo "You can turn Wi-Fi back on now."
}

cleanup() {
    # A second Ctrl-C, or closing the terminal, must not cut this short.
    trap '' INT TERM HUP
    stop_sender
    [ -z "$REMINDER_PID" ] || kill "$REMINDER_PID" 2>/dev/null || true
    network_down
    [ -z "$KEEPALIVE_PID" ] || kill "$KEEPALIVE_PID" 2>/dev/null || true
    rm -rf "${STATE_DIR:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
trap 'exit 129' HUP

# ------------------------------------------------- fixed address and TFTP ---

info_field() { awk -F': ' -v k="$1" '$1 == k { print $2; exit }' <<< "$2"; }

network_up() {
    local info ip mask router client
    info="$(networksetup -getinfo "$SERVICE")"
    ip="$(info_field "IP address" "$info")"
    mask="$(info_field "Subnet mask" "$info")"
    router="$(info_field "Router" "$info")"
    client="$(info_field "Client ID" "$info")"
    local restore
    case "$info" in
        "DHCP Configuration"*)
            restore=(networksetup -setdhcp "$SERVICE")
            [ -z "$client" ] || restore+=("$client")
            ;;
        "Manual Configuration"*)
            if [ "$ip" = "$HOST_IP" ]; then
                echo "Note: $IFACE still has $HOST_IP from an earlier run. It goes to DHCP at the end."
                restore=(networksetup -setdhcp "$SERVICE")
            else
                [[ "$ip/$mask/$router" =~ ^[0-9.]+/[0-9.]+/[0-9.]+$ ]] ||
                    die "cannot save the manual settings of \"$SERVICE\" (address, mask or router missing).
       Set it to DHCP in System Settings > Network, then run this again."
                restore=(networksetup -setmanual "$SERVICE" "$ip" "$mask" "$router")
            fi
            ;;
        *) die "\"$SERVICE\" is set to neither DHCP nor manual.
       Set it to DHCP in System Settings > Network, then run this again." ;;
    esac
    RESTORE=("${restore[@]}")
    # A service setting, not ifconfig: macOS reapplies it each time the link
    # returns after the router reboots. The router address is a formality.
    sudo -n networksetup -setmanual "$SERVICE" "$HOST_IP" 255.255.255.0 "$ROUTER_IP" ||
        die "could not set the address of $IFACE"
    local i
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        has_address && [ "$(route_interface)" = "$IFACE" ] && break
        sleep 1
    done
    if has_address; then
        [ "$(route_interface)" = "$IFACE" ] ||
            die "traffic to $ROUTER_IP goes through $(route_interface), not $IFACE. Is a VPN still on?"
        echo "$IFACE has the address $HOST_IP."
    elif has_link "$IFACE"; then
        die "$IFACE did not take the address $HOST_IP"
    else
        echo "$IFACE gets the address $HOST_IP once the W1700K is on."
    fi
}

tftp_up() {
    local i
    network_up
    if grep -qiE 'enabled|blocking' <<< "$(/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null)"; then
        echo "Note: the macOS firewall is on. If it asks about Python, choose Allow. If the"
        echo "      recovery image is never fetched, turn it off in System Settings > Network."
    fi
    sudo -n "$PYTHON" -I "$SCRIPT_DIR/w1700k_tftpd.py" "$TFTP_FILE" --name "$TFTP_NAME" \
        --sha256 "$TFTP_SHA256" --interface "$IFACE" \
        --pid-file "$STATE_DIR/tftpd.pid" --parent $$ &
    TFTPD_PID=$!
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        [ ! -s "$STATE_DIR/tftpd.pid" ] || break
        sleep 0.5
    done
    [ -s "$STATE_DIR/tftpd.pid" ] || die "the TFTP server did not start (see its message above).
       If the port is in use: sudo launchctl unload /System/Library/LaunchDaemons/tftp.plist"
    echo "TFTP server ready on $IFACE, serving $TFTP_FILE"
}

serve_until_ctrl_c() {
    echo
    echo "Each transfer is logged below (\"sent ... to $ROUTER_IP\")."
    echo "Press Ctrl-C to stop serving and restore the settings of $IFACE."
    STOP=0
    trap 'STOP=1' INT TERM
    while [ "$STOP" -eq 0 ]; do
        wait "$TFTPD_PID" 2>/dev/null || true
        [ "$STOP" -eq 1 ] || { echo "The TFTP server stopped unexpectedly." >&2; break; }
    done
    trap 'exit 130' INT TERM
}

# ---------------------------------------------------------- install stages ---

# shellcheck source=w1700k_postflash.sh
. "$SCRIPT_DIR/w1700k_postflash.sh"

# Replaces the namespace version. Refuses to talk to a different network's
# 192.168.1.1, in case Wi-Fi or a VPN comes back during the run.
rsh() {
    if [ -n "${W1700K_TEST_RSH:-}" ]; then
        "$W1700K_TEST_RSH" "$@"
        return
    fi
    local via
    via="$(route_interface)"
    if [ -n "$via" ] && [ "$via" != "$IFACE" ]; then
        echo "  WARN  $ROUTER_IP is now reached through $via, not $IFACE. Turn off Wi-Fi and VPN." >&3
        return 255
    fi
    ssh "${SSH_OPTS[@]}" "root@$ROUTER_IP" "$@"
}

MOVE='uci set network.lan.ipaddr=192.168.2.1/24 && uci -q delete network.lan.netmask; uci commit network && (sleep 2; /etc/init.d/network restart) >/dev/null 2>&1 &'
SSH_HINT="ssh -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no root@$ROUTER_IP"

after_tftp() {
    local rc=0
    if [ "$INSTALL" -eq 0 ]; then
        serve_until_ctrl_c
        return
    fi
    ( post_flash_install ) || rc=$?
    echo
    if [ "$rc" -ne 0 ]; then
        echo "== Stopped: see FAIL above =="
        echo "Nothing after the failed step was written. You can look around from another"
        echo "terminal window, with Wi-Fi still off:"
        echo "  $SSH_HINT"
        echo "To resume without sending the chainloader again: press Ctrl-C, then run"
        echo "  $0 --tftp-only --install"
        serve_until_ctrl_c
        return 1
    fi
    echo "== Done: OpenWrt is installed and checked =="
    if [ "$FINISH" -eq 1 ]; then
        if rsh -n "$MOVE"; then
            echo "The router is moving to 192.168.2.1. Still to do: set a root password."
            echo "Once $IFACE has a 192.168.2.x address, run:  ssh root@192.168.2.1   then: passwd"
            echo "Then open http://192.168.2.1"
            return 0
        fi
        echo "Could not move the router off 192.168.1.x. Do it by hand:" >&2
    fi
    echo "Before you turn Wi-Fi back on, in another terminal window:"
    echo "  1. Log in and set a root password with passwd:"
    echo "       $SSH_HINT"
    echo "  2. In that login, move the router off 192.168.1.x:"
    echo "       $MOVE"
    echo "Then press Ctrl-C here and open http://192.168.2.1"
    serve_until_ctrl_c
}

# --------------------------------------------------------------- broadcast ---

BROADCAST_INTERRUPTED=0

# Run the sender for TIME. On macOS it may stop with an error while the router
# is unplugged and the link is down, so start it again until the link is back.
broadcast() {
    local status start=$SECONDS limit failures=0 signalled
    limit=$(( $(to_seconds "$TIME") + 300 ))
    trap 'BROADCAST_INTERRUPTED=1; signalled=1; stop_sender' INT TERM
    (
        while sleep 30; do
            printf '\n[broadcast] If the W1700K is still off, plug it in now. Otherwise keep power and Ethernet connected.\n'
        done
    ) &
    REMINDER_PID=$!
    while :; do
        sudo -n "$PYTHON" -B "$SENDER" "$IMAGE" --sha256 "$IMAGE_SHA256" --interface "$IFACE" --time "$TIME" &
        SENDER_PID=$!
        # A trapped signal interrupts wait; wait again for the real status.
        while :; do
            signalled=0
            status=0
            wait "$SENDER_PID" || status=$?
            [ "$signalled" -eq 1 ] || break
        done
        SENDER_PID=""
        [ "$status" -ne 0 ] && [ "$BROADCAST_INTERRUPTED" -eq 0 ] || break
        [ $((SECONDS - start)) -lt "$limit" ] || break
        if has_link "$IFACE"; then
            failures=$((failures + 1))
            [ "$failures" -lt 5 ] || break
        fi
        echo "The sender stopped, probably because the link is down. Starting it again..."
        sleep 1
    done
    kill "$REMINDER_PID" 2>/dev/null || true
    wait "$REMINDER_PID" 2>/dev/null || true
    REMINDER_PID=""
    trap 'exit 130' INT TERM
    echo
    if [ "$BROADCAST_INTERRUPTED" -eq 1 ]; then
        echo "Sender stopped early. The W1700K may still be writing flash:"
        echo "do not remove its power until its LED shows it has finished."
        exit 130
    fi
    if [ "$status" -ne 0 ]; then
        echo "The sender failed (exit status $status). See its message above."
        echo "Do not power-cycle yet if the W1700K might have received part of the image."
        exit "$status"
    fi
}

# -------------------------------------------------------------------- run ---

echo
echo "sudo is needed for raw Ethernet, the Ethernet address and the TFTP port."
sudo -v
# Later steps use sudo -n, so keep its password cache fresh.
( while sleep 30; do sudo -n -v 2>/dev/null || true; done ) &
KEEPALIVE_PID=$!
# Keep the Mac awake through the long waits. It ends with this script.
if command -v caffeinate >/dev/null; then caffeinate -i -w $$ & fi

wait_for_isolation

if [ "$VERIFY" -eq 1 ]; then
    network_up
    rc=0
    ( post_flash_verify ) || rc=$?
    echo
    if [ "$rc" -eq 0 ]; then echo "== All checks passed =="; else echo "== Some checks failed: see FAIL above =="; fi
    exit "$rc"
fi

if [ "$SEND" -eq 0 ]; then
    tftp_up
    echo
    echo "Power on the W1700K if it is off. If it is already running the recovery"
    echo "system (LED blinking blue), leave it alone."
    after_tftp
    exit
fi

echo
echo "== Live broadcast on $IFACE for $TIME ($IMAGES images) =="
echo "Any compatible router on this cable may be erased. Connect only the W1700K."
if [ -t 0 ]; then
    read -r -p "Unplug the W1700K's power, then press Enter to start the broadcast (Ctrl-C to cancel)... "
fi
printf '\nPlug the W1700K back in now, so it boots into the broadcast.\n'
broadcast

[ "$TFTP" -eq 0 ] || tftp_up
echo
echo "Sender finished. Power-cycle the W1700K now: unplug power, wait 2 seconds, plug it back in."
echo "If this router already ran OpenWrt before this install: once the LED turns"
echo "red, hold reset until it turns blue. Otherwise it starts the old OpenWrt."
echo "On a stock router, do not press anything."
if [ "$TFTP" -eq 0 ]; then
    echo "The chainloader is ready when the LED is blue (about 10 minutes). It then"
    echo "asks $HOST_IP for the recovery image. To serve it, run:"
    echo "  $0 --tftp-only"
    echo "You can turn Wi-Fi back on until then."
    exit 0
fi
if [ "$INSTALL" -eq 1 ] && [ -t 0 ]; then
    read -r -p "Press Enter once the W1700K is powered back on (the $WAIT_RECOVERY wait starts then)... "
fi
after_tftp
exit
}
