# shellcheck shell=bash
# SPDX-License-Identifier: GPL-2.0-only
# After-flash stages for send_w1700k_chainloader.sh (sourced, not run).
#
#   1. Wait for the recovery system (or an installed OpenWrt) over SSH.
#   2. Read-only checks: NAND, partitions, UBI volumes, vendor backup,
#      image copies on the router.
#   3. Writes, behind a prompt or --yes: the recovery volume, sysupgrade.
#   4. After the reboot: revision, volumes, factory data, MACs, Wi-Fi bands.
#
# Every stage talks to 192.168.1.1 only through the $NETNS namespace.
# The caller provides: AS_ROOT, NETNS, ROUTER_IP, SCRIPT_DIR, TFTP_FILE,
# SYSUPGRADE_FILE, EXPECTED_REVISION, ASSUME_YES, WAIT_RECOVERY, WAIT_REBOOT.
# Functions return non-zero (or die in a subshell) on failure.

RESCUE_HOSTNAME="w1700k-rescue"
VENDOR_SIZE=6291456        # 0x600000
CHAINLOADER_SIZE=1048576   # 0x100000
UBI_SIZE=460324864         # 0x1b700000
CHECKS="$SCRIPT_DIR/w1700k_checks.py"
SSH_USER="$(id -un)"
SSH_OPTS=(-F /dev/null -o BatchMode=yes -o ConnectTimeout=5
          -o ServerAliveInterval=5 -o ServerAliveCountMax=3
          -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no
          -o LogLevel=ERROR)

FACTS=""        # file holding the router's facts (see FACTS_SH)
WORK=""         # local scratch directory for dumps
BACKUP_DIR=""
WAN_MAC=""
LAN_MAC=""
NAND=""
ERASESIZE=""

step()  { printf '\n== %s ==\n' "$*"; }
ok()    { printf '  ok    %s\n' "$*"; }
warn()  { printf '  WARN  %s\n' "$*"; }
bad()   { printf '  FAIL  %s\n' "$*" >&2; return 1; }

# Run a command on the router. Callers pass -n, or give stdin, every time:
# ssh would otherwise read the script's stdin.
rsh() {
    if [ -n "${W1700K_TEST_RSH:-}" ]; then
        "$W1700K_TEST_RSH" "$@"
        return
    fi
    "${AS_ROOT[@]}" ip netns exec "$NETNS" sudo -u "$SSH_USER" \
        ssh "${SSH_OPTS[@]}" "root@$ROUTER_IP" "$@"
}

# Seconds from "90", "90s", "20m" or "1h".
to_seconds() {
    case "$1" in
        *h) echo $(( ${1%h} * 3600 )) ;;
        *m) echo $(( ${1%m} * 60 )) ;;
        *s) echo "${1%s}" ;;
        *)  echo "$1" ;;
    esac
}

# Facts the stages need, one per line, from BusyBox-only commands.
# shellcheck disable=SC2016
FACTS_SH='
echo "hostname $(cat /proc/sys/kernel/hostname)"
DISTRIB_REVISION=; [ -f /etc/openwrt_release ] && . /etc/openwrt_release
echo "revision $DISTRIB_REVISION"
echo "boot_id $(cat /proc/sys/kernel/random/boot_id)"
echo "memavail $(sed -n "s/^MemAvailable: *\([0-9]*\).*/\1/p" /proc/meminfo)"
for m in /sys/class/mtd/mtd*; do
    case "${m##*/}" in *ro) continue ;; esac
    [ -f "$m/name" ] || continue
    echo "mtd ${m##*/} $(cat "$m/name") $(cat "$m/size") $(cat "$m/erasesize") $(cat "$m/writesize")"
done
for v in /sys/class/ubi/ubi*_*; do
    [ -f "$v/name" ] || continue
    echo "ubivol ${v##*/} $(cat "$v/name") $(( $(cat "$v/reserved_ebs") * $(cat "$v/usable_eb_size") )) $(cat "$v/type")"
done
for n in /sys/class/net/*; do echo "net ${n##*/} $(cat "$n/address")"; done
for p in /sys/class/ieee80211/*; do
    [ -e "$p" ] || continue
    echo "phy ${p##*/}"
    command -v iw >/dev/null &&
        iw phy "${p##*/}" info | sed -n "s/^[[:space:]]*Band \([0-9]*\):.*/band ${p##*/} \1/p"
done
true
'

# Fetch the facts into $FACTS. Returns 1 when the router cannot be reached,
# 2 when retrying cannot help (sudo or SSH login refused).
get_facts() {
    rsh -n "$FACTS_SH" > "$FACTS.new" 2> "$FACTS.err" && { mv -f "$FACTS.new" "$FACTS"; return 0; }
    if grep -q "a password is required\|a terminal is required" "$FACTS.err"; then
        bad "sudo's password cache expired, so the namespace cannot be entered."
        return 2
    fi
    if grep -q "Permission denied" "$FACTS.err"; then
        bad "$ROUTER_IP asks for a password. This script logs in only to a
        router with no root password (the recovery system, or a fresh install)."
        return 2
    fi
    return 1
}

fact()      { awk -v k="$1" '$1 == k { sub(/^[^ ]* ?/, ""); print; exit }' "$FACTS"; }
mtd_of()    { awk -v n="$1" '$1 == "mtd" && $3 == n { print $2, $4, $5, $6; exit }' "$FACTS"; }
ubivol_of() { awk -v n="$1" '$1 == "ubivol" && $3 == n { print $2, $4; exit }' "$FACTS"; }
mac_of()    { awk -v n="$1" '$1 == "net" && $2 == n { print tolower($3); exit }' "$FACTS"; }

# Remote SHA-256 of the first SIZE bytes of PATH.
remote_sha() {
    rsh -n "head -c $2 $1 | sha256sum" | cut -d' ' -f1
}

# --------------------------------------------------------------- stage 1 ---

# Wait until the router answers over SSH. Sets STATE to rescue or installed.
wait_for_router() {
    local limit start now last=-60
    limit="$(to_seconds "$WAIT_RECOVERY")"
    start=$SECONDS
    step "Stage 1: waiting for the recovery system at $ROUTER_IP (up to $WAIT_RECOVERY)"
    echo "  The chainloader formats UBI, fetches the recovery image by TFTP and boots it."
    echo "  On the first boot this takes several minutes."
    local rc
    while :; do
        rc=0; get_facts || rc=$?
        [ "$rc" -eq 0 ] && break
        [ "$rc" -eq 1 ] || return 1
        now=$((SECONDS - start))
        if [ "$now" -ge "$limit" ]; then
            bad "no SSH answer from $ROUTER_IP after $WAIT_RECOVERY.
        If the TFTP server above never logged \"sent ... to $ROUTER_IP\", the chainloader did
        not ask for the recovery image: check the cable (yellow LAN port) and that
        the LED went through red to blue. If it did, the recovery system did not boot."
            return 1
        fi
        if [ $((now - last)) -ge 60 ]; then
            printf '  %02d:%02d elapsed, no answer yet. Keep the W1700K powered on.\n' \
                $((now / 60)) $((now % 60))
            last=$now
        fi
        sleep 10
    done

    local host rev
    host="$(fact hostname)"
    rev="$(fact revision)"
    if [ "$host" = "$RESCUE_HOSTNAME" ]; then
        STATE=rescue
        ok "recovery system up (hostname $host, revision ${rev:-unknown})"
    elif [ -n "$EXPECTED_REVISION" ] && [ "$rev" = "$EXPECTED_REVISION" ]; then
        STATE=installed
        ok "OpenWrt $rev is already installed (hostname $host); checking it only"
        return 0
    else
        bad "$ROUTER_IP is '$host', revision '${rev:-unknown}': not the recovery system
        and not the expected install (${EXPECTED_REVISION:-no revision pinned}). Nothing was written."
        return 1
    fi
    if [ -n "$EXPECTED_REVISION" ]; then
        [ "$rev" = "$EXPECTED_REVISION" ] ||
            { bad "recovery revision '$rev' is not this image set's '$EXPECTED_REVISION'"; return 1; }
        ok "recovery revision matches the image set ($rev)"
    fi
}

# --------------------------------------------------------------- stage 2 ---

check_flash() {
    local name want line dev size ws
    for name in vendor chainloader ubi; do
        case "$name" in
            vendor) want=$VENDOR_SIZE ;;
            chainloader) want=$CHAINLOADER_SIZE ;;
            ubi) want=$UBI_SIZE ;;
        esac
        line="$(mtd_of "$name")"
        [ -n "$line" ] || { bad "no '$name' partition in /proc/mtd"; return 1; }
        read -r dev size _ _ <<< "$line"
        [ "$size" = "$want" ] ||
            { bad "'$name' ($dev) is $size bytes, expected $want"; return 1; }
    done
    ok "partitions vendor, chainloader and ubi have the expected sizes"

    read -r _ _ ERASESIZE ws <<< "$(mtd_of vendor)"
    case "$ERASESIZE/$ws" in
        262144/4096) NAND="W25N04LV (256 KiB blocks, 4 KiB pages)" ;;
        131072/2048) NAND="W25N04KV (128 KiB blocks, 2 KiB pages)" ;;
        *) bad "unknown NAND geometry: erase size $ERASESIZE, page size $ws"; return 1 ;;
    esac
    ok "NAND is $NAND"
}

check_volumes() {
    local need="$*" name line
    for name in $need; do
        line="$(ubivol_of "$name")"
        [ -n "$line" ] || { bad "UBI volume '$name' is missing"; return 1; }
    done
    ok "UBI volumes present: $need"
}

# Read the vendor partition twice, check both reads agree and hold the data
# OpenWrt needs, and keep one copy per unit (named by the WAN MAC).
backup_vendor() {
    local dev a b info key value dest
    read -r dev _ <<< "$(mtd_of vendor)"
    rsh -n "cat /dev/$dev" > "$WORK/vendor.1" || { bad "could not read /dev/$dev"; return 1; }
    rsh -n "cat /dev/$dev" > "$WORK/vendor.2" || { bad "could not read /dev/$dev"; return 1; }
    [ "$(stat -c %s "$WORK/vendor.1")" = "$VENDOR_SIZE" ] ||
        { bad "vendor read is $(stat -c %s "$WORK/vendor.1") bytes, expected $VENDOR_SIZE"; return 1; }
    a="$(sha256sum < "$WORK/vendor.1" | cut -d' ' -f1)"
    b="$(sha256sum < "$WORK/vendor.2" | cut -d' ' -f1)"
    [ "$a" = "$b" ] || { bad "two reads of the vendor partition differ"; return 1; }
    ok "vendor partition read twice, identical (SHA-256 ${a:0:16}...)"

    info="$(python3 -I "$CHECKS" vendor "$WORK/vendor.1" "$ERASESIZE" 2>&1)" ||
        { bad "vendor partition: $info"; return 1; }
    while IFS='=' read -r key value; do
        case "$key" in
            serial) ok "serial $value" ;;
            wan_mac) WAN_MAC="$value" ;;
            lan_mac) LAN_MAC="$value" ;;
            eeprom_offset) ok "Wi-Fi calibration (EEPROM) at $value" ;;
        esac
    done <<< "$info"
    ok "MACs: WAN $WAN_MAC, LAN $LAN_MAC"

    BACKUP_DIR="$SCRIPT_DIR/backups/w1700k-${WAN_MAC//:/}"
    mkdir -p "$BACKUP_DIR" || { bad "could not create $BACKUP_DIR"; return 1; }
    dest="$BACKUP_DIR/vendor-mtd0.bin"
    if [ -f "$dest" ]; then
        if cmp -s "$dest" "$WORK/vendor.1"; then
            ok "matches the earlier backup $dest"
            return 0
        fi
        dest="$BACKUP_DIR/vendor-mtd0.$(date +%Y%m%d-%H%M%S).bin"
        warn "differs from the earlier backup; keeping both"
    fi
    if ! { install -m 444 "$WORK/vendor.1" "$dest" && cmp -s "$WORK/vendor.1" "$dest"; }; then
        bad "could not save the vendor backup to $dest"
        return 1
    fi
    ok "backed up to $dest"
}

# Copy a local file to the router's /tmp and check the copy's SHA-256.
upload() {
    local src="$1" dest="$2" want got
    want="$(sha256sum < "$src" | cut -d' ' -f1)"
    rsh "cat > $dest" < "$src" || { bad "copying $src to the router failed"; return 1; }
    got="$(rsh -n "sha256sum $dest" | cut -d' ' -f1)"
    [ "$got" = "$want" ] || { bad "$dest on the router does not match $src"; return 1; }
    ok "copied $(basename "$src") to $dest, SHA-256 matches"
}

check_rescue() {
    step "Stage 2: read-only checks (nothing is written)"
    check_flash || return 1
    check_volumes ubootenv ubootenv2 factory recovery || return 1

    local need size avail
    read -r _ size <<< "$(ubivol_of recovery)"
    need="$(stat -c %s "$TFTP_FILE")"
    [ "$size" -ge "$need" ] ||
        { bad "recovery volume is $size bytes, the image needs $need"; return 1; }
    ok "recovery volume ($size bytes) fits the recovery image ($need bytes)"

    avail="$(fact memavail)"
    need=$(( ( $(stat -c %s "$TFTP_FILE") + $(stat -c %s "$SYSUPGRADE_FILE") ) / 1024 + 65536 ))
    [ "${avail:-0}" -ge "$need" ] ||
        { bad "router has ${avail:-?} KiB free RAM, needs $need KiB for the images"; return 1; }
    ok "router has ${avail} KiB free RAM"

    backup_vendor || return 1
    upload "$TFTP_FILE" /tmp/recovery.itb || return 1
    upload "$SYSUPGRADE_FILE" /tmp/sysupgrade.itb || return 1
    rsh -n "sysupgrade -T /tmp/sysupgrade.itb" > "$WORK/sysupgrade-T.log" 2>&1 || {
        cat "$WORK/sysupgrade-T.log" >&2
        bad "sysupgrade -T rejected the image"
        return 1
    }
    ok "sysupgrade -T accepts the image for this board"
}

# --------------------------------------------------------------- stage 3 ---

confirm_writes() {
    local answer
    if [ "$ASSUME_YES" -eq 1 ]; then
        return 0
    fi
    if ! [ -t 0 ]; then
        bad "stdin is not a terminal, so nothing is written. Rerun with --yes to install."
        return 1
    fi
    echo
    echo "All checks passed. Next, this writes flash on the W1700K:"
    echo "  - the recovery image into the 'recovery' UBI volume"
    echo "  - OpenWrt with sysupgrade -n (clean configuration), then a reboot"
    read -r -p "Type yes to install: " answer
    [ "$answer" = "yes" ] || { bad "not confirmed; nothing was written"; return 1; }
}

write_recovery() {
    local vol size want
    read -r vol _ <<< "$(ubivol_of recovery)"
    size="$(stat -c %s "$TFTP_FILE")"
    want="$(sha256sum < "$TFTP_FILE" | cut -d' ' -f1)"
    if [ "$(remote_sha "/dev/$vol" "$size")" = "$want" ]; then
        ok "recovery volume ($vol) already holds this image"
        return 0
    fi
    rsh -n "ubiupdatevol /dev/$vol /tmp/recovery.itb" || { bad "ubiupdatevol failed"; return 1; }
    [ "$(remote_sha "/dev/$vol" "$size")" = "$want" ] ||
        { bad "recovery volume read-back does not match the image"; return 1; }
    ok "recovery image written to $vol and read back"
}

run_sysupgrade() {
    local old_boot
    old_boot="$(fact boot_id)"
    echo "  Running sysupgrade -n. The SSH session drops and the W1700K reboots:"
    echo "  a 'Connection failed' or 'closed by remote host' message here is expected."
    echo "  Do not remove power."
    # The handover to stage 2 closes every session, so the status is not news.
    rsh -n "sysupgrade -n /tmp/sysupgrade.itb" || true
    wait_for_reboot "$old_boot"
}

wait_for_reboot() {
    local old_boot="$1" limit start now last=0 host
    limit="$(to_seconds "$WAIT_REBOOT")"
    start=$SECONDS
    step "Waiting for the W1700K to reboot into OpenWrt (up to $WAIT_REBOOT)"
    sleep "${REBOOT_SETTLE:-30}"
    local rc
    while :; do
        rc=0; get_facts || rc=$?
        [ "$rc" -le 1 ] || return 1
        if [ "$rc" -eq 0 ] && [ "$(fact boot_id)" != "$old_boot" ]; then
            host="$(fact hostname)"
            if [ "$host" = "$RESCUE_HOSTNAME" ]; then
                bad "the W1700K rebooted into the recovery system again: sysupgrade did not install"
                return 1
            fi
            ok "rebooted (hostname $host)"
            return 0
        fi
        now=$((SECONDS - start))
        if [ "$now" -ge "$limit" ]; then
            bad "no answer from a rebooted W1700K after $WAIT_REBOOT"
            return 1
        fi
        if [ $((now - last)) -ge 60 ]; then
            printf '  %02d:%02d elapsed. Keep the W1700K powered on.\n' $((now / 60)) $((now % 60))
            last=$now
        fi
        sleep 10
    done
}

# --------------------------------------------------------------- stage 4 ---

verify_install() {
    local rev vol dev size want info key value phy bands b failed=0
    step "Stage 4: checking the installed system"
    rev="$(fact revision)"
    if [ -z "$EXPECTED_REVISION" ]; then
        warn "no revision pinned for this image set; installed: ${rev:-unknown}"
    elif [ "$rev" = "$EXPECTED_REVISION" ]; then
        ok "OpenWrt revision $rev, as built"
    else
        bad "revision is '$rev', expected '$EXPECTED_REVISION'" || failed=1
    fi

    check_flash || failed=1
    check_volumes fit rootfs_data factory recovery ubootenv ubootenv2 || failed=1

    # The vendor partition again: unchanged, and the source of truth below.
    read -r dev _ <<< "$(mtd_of vendor)"
    rsh -n "cat /dev/$dev" > "$WORK/vendor.now" || { bad "could not read /dev/$dev"; return 1; }
    info="$(python3 -I "$CHECKS" vendor "$WORK/vendor.now" "$ERASESIZE" 2>&1)" ||
        { bad "vendor partition: $info"; return 1; }
    if [ -f "$WORK/vendor.1" ]; then
        cmp -s "$WORK/vendor.1" "$WORK/vendor.now" && ok "vendor partition unchanged by the install" ||
            bad "vendor partition changed during the install" || failed=1
    fi
    while IFS='=' read -r key value; do
        case "$key" in
            wan_mac) WAN_MAC="$value" ;;
            lan_mac) LAN_MAC="$value" ;;
        esac
    done <<< "$info"

    read -r vol _ <<< "$(ubivol_of factory)"
    if [ -n "$vol" ]; then
        rsh -n "cat /dev/$vol" > "$WORK/factory.bin" || { bad "could not read /dev/$vol"; return 1; }
        info="$(python3 -I "$CHECKS" factory "$WORK/factory.bin" "$WORK/vendor.now" "$ERASESIZE" 2>&1)" &&
            ok "factory volume holds the Wi-Fi calibration and MACs from the vendor partition" ||
            bad "$info" || failed=1
        grep '^warning:' <<< "$info" | sed 's/^warning: /  WARN  /' || true
    fi

    read -r vol _ <<< "$(ubivol_of recovery)"
    if [ -n "$vol" ]; then
        size="$(stat -c %s "$TFTP_FILE")"
        want="$(sha256sum < "$TFTP_FILE" | cut -d' ' -f1)"
        [ "$(remote_sha "/dev/$vol" "$size")" = "$want" ] &&
            ok "recovery volume holds the recovery image (reset-button recovery works without a PC)" ||
            bad "recovery volume does not hold this set's recovery image" || failed=1
    fi

    [ "$(mac_of wan)" = "$WAN_MAC" ] && ok "wan MAC $WAN_MAC" ||
        bad "wan MAC is '$(mac_of wan)', expected $WAN_MAC" || failed=1
    [ "$(mac_of br-lan)" = "$LAN_MAC" ] && ok "br-lan MAC $LAN_MAC" ||
        bad "br-lan MAC is '$(mac_of br-lan)', expected $LAN_MAC" || failed=1

    phy="$(awk '$1 == "phy" { print $2; exit }' "$FACTS")"
    if [ -z "$phy" ]; then
        bad "no Wi-Fi radio (/sys/class/ieee80211 is empty)" || failed=1
    else
        bands="$(awk '$1 == "band" { printf "%s ", $3 }' "$FACTS")"
        local missing=""
        for b in 1 2 4; do
            case " $bands" in *" $b "*) ;; *) missing="$missing $b" ;; esac
        done
        if [ -z "$missing" ]; then
            ok "Wi-Fi $phy: 2.4 GHz, 5 GHz and 6 GHz (bands ${bands% })"
        else
            bad "Wi-Fi band(s)$missing missing (found: ${bands:-none})" || failed=1
        fi
    fi
    return "$failed"
}

# ------------------------------------------------------------------ main ---

# --install: stages 1 to 4. Run in a subshell with set -e.
post_flash_install() {
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/w1700k-check.XXXXXX")" || return 1
    FACTS="$WORK/facts"
    trap 'rm -rf "$WORK"' EXIT
    wait_for_router || return 1
    if [ "$STATE" = rescue ]; then
        check_rescue || return 1
        step "Stage 3: installing"
        confirm_writes || return 1
        write_recovery || return 1
        run_sysupgrade || return 1
    else
        check_flash || return 1
    fi
    verify_install || return 1
}

# --verify: stage 4 against an installed system, nothing written.
post_flash_verify() {
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/w1700k-check.XXXXXX")" || return 1
    FACTS="$WORK/facts"
    trap 'rm -rf "$WORK"' EXIT
    local rc=0
    get_facts || rc=$?
    [ "$rc" -eq 0 ] || { [ "$rc" -eq 2 ] || bad "no SSH answer from $ROUTER_IP: $(cat "$FACTS.err" 2>/dev/null)"; return 1; }
    [ "$(fact hostname)" != "$RESCUE_HOSTNAME" ] ||
        { bad "$ROUTER_IP is the recovery system; nothing is installed to verify"; return 1; }
    check_flash || return 1
    verify_install
}
