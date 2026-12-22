# w1700k-flasher

Install OpenWrt on a stock **Gemtek / Quantum Fiber W1700K** (Airoha AN7581, Wi-Fi 7)
over Ethernet, **without taking your workstation off Wi-Fi**.

The flasher broadcasts a chainloader to the router over `eth0`, serves it a recovery
image by TFTP, then (optionally) drives the whole install from the recovery system:
NAND check, vendor backup, recovery-volume write, `sysupgrade`, and a final verify of
the MACs, Wi-Fi bands and factory data.

> **Status.** The broadcast → TFTP → recovery-volume-write → sysupgrade path is proven
> on real hardware (a W25N04LV unit, 2026-12-21). The automated post-flash SSH stages
> (`--install` / `--verify` talking to the router) are exercised against a simulated
> router; the first real-hardware run of those stages should be watched, not left alone.

## How it stays off your Wi-Fi

`eth0` is moved into a network namespace (`w1700k`) with address `192.168.1.254/24` and a
TFTP-only dnsmasq. The router comes up at `192.168.1.1`. Your Wi-Fi and its internet are
untouched, even though the router shares the `192.168.1.x` range. All SSH to the router
goes through the namespace (`./w1700k_ssh.sh`). On exit the namespace is torn down and
`eth0` is handed back to NetworkManager.

**macOS and Windows have no such namespaces.** Their versions of the script instead ask
you to turn Wi-Fi and any VPN off, once the images are downloaded and checked. They then
give the Ethernet adapter the address `192.168.1.254` for the run and put its earlier
settings back at the end. See [macOS](#macos) and [Windows](#windows).

## Requirements

For Linux:

- Linux with `sudo`, `ip netns`, and NetworkManager managing `eth0`
- `python3`, `ssh`, `curl`, `cmp` (coreutils)
- An Ethernet cable from your machine's `eth0` to the router's LAN
- The **MultiUpgrade sender** — a separate project,
  [shortcake-fighter/multiupgrade](https://github.com/shortcake-fighter/multiupgrade).
  Clone it and point the flasher at it:
  ```sh
  git clone https://github.com/shortcake-fighter/multiupgrade
  export MULTIUPGRADE_DIR=$PWD/multiupgrade
  ```
  (It is not bundled here: it carries no license of its own to redistribute under.)
- For building your own LV images only: `podman`

## ⚠️ Know your NAND first

Two NAND chips ship in these units and they need different firmware:

- **W25N04KV** — supported by official OpenWrt snapshots. Use the `release` image set.
- **W25N04LV** — **not** in official images yet. You must use the `lv` set, or the router
  will not find its flash. The flasher checks the chip in the recovery system before it
  writes anything and stops on a mismatch.

If you flash the wrong set you can still recover over UART.

## Image sets

| Set | NAND | Where images come from |
|---|---|---|
| `release` | W25N04KV | Downloaded from [smazurov/w1700k-boot releases](https://github.com/smazurov/w1700k-boot/releases), SHA-256 pinned in the script. `--install` needs you to supply a `sysupgrade` image. |
| `lv` | W25N04LV | `images/lv/`. Build them with `make_lv_images.sh`, or drop a published LV release there. All hashes pinned in the script. |

If the folder `images/lv/` exists, `lv` is the default. Otherwise it is `release`, and the
script says so. Choose one yourself with `IMAGES=lv` or `IMAGES=release` in front of the
command. The release is pinned by version and SHA-256, so when smazurov publishes one with
W25N04LV support ([PR 1](https://github.com/smazurov/w1700k-boot/pull/1)), the version and
hashes in the three scripts need updating.

Firmware images are **not** committed to this repo (see `.gitignore`); they are downloaded
or built into `images/`.

## Usage

```sh
# Dry run: validate the chosen image set, no packets sent
./send_w1700k_chainloader.sh --check --tftp

# Whole unit, start to finish (broadcast, TFTP, install, verify)
./send_w1700k_chainloader.sh --install

# Hands-off: also move the router to 192.168.2.1 and tear down automatically
./send_w1700k_chainloader.sh --install --yes --finish

# Just broadcast + serve TFTP (you drive the recovery system by hand)
./send_w1700k_chainloader.sh --tftp

# Chainloader already sent, resume the install from the recovery system
./send_w1700k_chainloader.sh --tftp-only --install

# Re-run only the post-install verification (needs the namespace up)
./send_w1700k_chainloader.sh --verify

# Open a shell / run a command on the router through the namespace
./w1700k_ssh.sh
./w1700k_ssh.sh 'cat /proc/mtd'
```

Flags for `--install`:

- **`--yes`** — skip the typed `yes` confirmation before flash writes (needed
  when stdin is not a terminal; the script still pauses for you to power-cycle
  when a terminal is present).
- **`--finish`** — after a successful install, apply the move off `192.168.1.x`
  (to `192.168.2.1`) over SSH and tear the namespace down automatically, instead
  of parking on "press Ctrl-C". Only the root password is left for you to set
  (once `eth0` picks up a `192.168.2.x` lease: `ssh root@192.168.2.1`, then
  `passwd`). Pair with `--yes` for a fully unattended run.

Without `--finish`, a successful install holds the namespace open so you can run
`./w1700k_ssh.sh` for the two manual steps below, then you press Ctrl-C to clean up.

### Prompts during `--install`

With a terminal, the run pauses twice for you (both are skipped under `--yes`
with no tty, so automation still works):

1. **Unplug the router, then press Enter** — pressing Enter starts the broadcast;
   plug the router back in right after so it boots into the broadcast.
2. After the broadcast, **power-cycle again and press Enter** — this starts the
   wait for the recovery system, so its timer doesn't run while you're plugging in.

For the `release` set, `--install` needs a firmware image you provide:

```sh
SYSUPGRADE=path/to-sysupgrade.itb SYSUPGRADE_SHA256=<sha256> \
  ./send_w1700k_chainloader.sh --install
```

## macOS

> Not yet run on a real Mac. Watch the first run; start with `--check`.

```sh
export MULTIUPGRADE_DIR=/path/to/multiupgrade
./send_w1700k_chainloader_macos.sh --check --install
./send_w1700k_chainloader_macos.sh --install
```

It takes the same options as the Linux script, and works with the bash that macOS ships.
It needs `python3` (`xcode-select --install`) and the MultiUpgrade sender. Do not start it
with `sudo`; it asks for your password itself. With more than one Ethernet connection,
choose one: `IFACE=en7`. If macOS asks to let Python accept incoming connections, or your
terminal app find devices on the local network, choose Allow.

## Windows

> Not yet run on a real Windows PC or router. Watch the first run; start with `-Check`.

In PowerShell opened with **Run as administrator** (Windows 10 or 11):

```powershell
powershell -ExecutionPolicy Bypass -File .\send_w1700k_chainloader_windows.ps1 -Check -Install
powershell -ExecutionPolicy Bypass -File .\send_w1700k_chainloader_windows.ps1 -Install
```

Options: `-Check -Tftp -TftpOnly -Install -Yes -Finish -Verify`, and `-ImageSet release`,
`-Interface "Ethernet 2"` and others in place of the environment variables
(`Get-Help .\send_w1700k_chainloader_windows.ps1 -Detailed`). It needs neither Python nor
the MultiUpgrade sender, only the OpenSSH client that Windows includes.

Windows cannot send raw Ethernet frames without a driver, so the broadcast goes out as
ordinary UDP from `192.168.1.254` instead of `0.0.0.0`. Whether the stock bootloader
accepts that is untested. If the router never picks up the chainloader, put a simple
Ethernet switch between it and the PC, so the PC's link stays up while the router restarts.

The files in `images/lv/` are not in the repository. To use them, copy that folder,
including `SHA256SUMS`, to the computer you flash from.

## After the install

On macOS and Windows, use the commands the script prints instead of `./w1700k_ssh.sh`.

The script prints the exact commands. In short:

1. Set a root password: `./w1700k_ssh.sh` then `passwd`.
2. Move the router off `192.168.1.x` so it stops clashing with your Wi-Fi:
   `./w1700k_ssh.sh 'uci set network.lan.ipaddr=192.168.2.1/24 && uci -q delete network.lan.netmask; uci commit network && (sleep 2; /etc/init.d/network restart) >/dev/null 2>&1 &'`
3. Plug the router's WAN into your network for internet (and to set its clock).

`--finish` does step 2 (and the teardown) for you, leaving only step 1.

## Files

| File | Role |
|---|---|
| `send_w1700k_chainloader.sh` | Main flasher: broadcast, TFTP, namespace, install/verify orchestration |
| `send_w1700k_chainloader_macos.sh` | The same for macOS, with Wi-Fi off |
| `send_w1700k_chainloader_windows.ps1` | The same for Windows, with Wi-Fi off; self-contained |
| `w1700k_tftpd.py` | One-file TFTP server for the macOS version |
| `w1700k_postflash.sh` | Sourced library: the post-flash stages (checks, backup, write, sysupgrade, verify) |
| `w1700k_checks.py` | Validates the vendor partition and the rebuilt factory volume |
| `w1700k_ssh.sh` | SSH to the router through the namespace |
| `make_lv_images.sh` | Maintainer tool: build + stage the W25N04LV image set (needs the build tree, see below) |

## Building your own LV images

The LV firmware is built from [smazurov/w1700k-boot](https://github.com/smazurov/w1700k-boot)
(its `./build.sh`) with the W25N04LV patches applied. Once built, point the staging tool at
the two source trees:

```sh
W1700K_BOOT_DIR=/path/to/w1700k-boot \
MULTIUPGRADE_DIR=/path/to/multiupgrade \
  ./make_lv_images.sh
```

It wraps the chainloader for MultiUpgrade in a throwaway Podman container and writes the
`lv` set into `images/lv/`, printing the SHA-256 values to pin in the flasher.

> The W25N04LV support is being offered upstream to smazurov/w1700k-boot. Until it lands
> there (and a release carries the LV images), build them yourself with the step above.

## License

GPL-2.0-only. See `LICENSE`. This tooling drives and distributes OpenWrt-derived firmware;
the chainloader, recovery and sysupgrade images are built from OpenWrt and
smazurov/w1700k-boot and carry their own licenses.
