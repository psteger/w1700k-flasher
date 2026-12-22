#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Run a command on the W1700K (192.168.1.1) through the w1700k network
# namespace that send_w1700k_chainloader.sh --tftp sets up, so the Orbi
# (also 192.168.1.1 on Wi-Fi) is never reached by mistake.
# Host keys are not remembered: the key changes with every boot of the
# recovery system and after sysupgrade, and the link is a direct cable in a
# private namespace.
# Usage: ./w1700k_ssh.sh [command...]   (stdin/stdout pass through)
set -euo pipefail
grep -q '^w1700k\b' <<< "$(ip netns list)" || {
    echo "No w1700k namespace: run send_w1700k_chainloader.sh --tftp-only first." >&2
    exit 1
}
exec sudo ip netns exec w1700k sudo -u "$(id -un)" \
    ssh -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no \
        -o LogLevel=ERROR -o ConnectTimeout=5 root@192.168.1.1 "$@"
