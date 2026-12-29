# w1700k-flasher

Install OpenWrt on a stock **Gemtek / Quantum Fiber W1700K** (Airoha AN7581, Wi-Fi 7)
over Ethernet, from Linux, macOS or Windows.

The flasher broadcasts a chainloader to the router, serves it a recovery image by TFTP,
then (optionally) drives the whole install from the recovery system: NAND check, vendor
backup, recovery-volume write, `sysupgrade`, and a final verify of the MACs, Wi-Fi bands
and factory data.

## Which version to use

| | Linux | macOS | Windows |
|---|---|---|---|
| Script | `send_w1700k_chainloader.sh` | `send_w1700k_chainloader_macos.sh` | `send_w1700k_chainloader_windows.ps1` |
| Status | Used on real hardware, see below | **Completely untested** | **Completely untested** |
| Your Wi-Fi | Stays on | You turn it off when asked | You turn it off when asked |
| Broadcast | MultiUpgrade sender, raw Ethernet | MultiUpgrade sender, raw Ethernet | Built in, ordinary UDP |
| Needs MultiUpgrade and Python | Yes | Yes | No |

> [!WARNING]
> **The macOS and Windows versions are completely untested. Use them at your own risk.**
> Nobody has run them on a real Mac or Windows PC, or flashed a router with them. If you
> can, use the Linux version. If you try one of the others, start with the check-only
> command and stay with it during the first run.
>
> **Pull requests are welcome.** If you test either version and find a problem, please send
> a fix. Say which OS version, Ethernet adapter and NAND chip you used, and include the
> script's output, with your router's serial number and MAC addresses removed.

> **Linux status.** The broadcast → TFTP → recovery-volume-write → sysupgrade path is proven
> on real hardware (a W25N04LV unit, 2026-12-21). The automated post-flash SSH stages
> (`--install` / `--verify` talking to the router) are exercised against a simulated
> router; the first real-hardware run of those stages should be watched, not left alone.

## What an install does

All three versions follow the same steps with `--install` (`-Install` on Windows):

1. Check the images against their SHA-256s, downloading them first if needed.
2. Broadcast the chainloader. You unplug the router, press Enter, and plug it back in.
3. Serve the recovery image by TFTP. You power-cycle the router once more; it formats its
   storage, fetches the recovery image and starts it.
   **If the router already runs OpenWrt**, hold reset when the LED turns red and release it
   when it turns blue. Otherwise it starts the old OpenWrt instead of the recovery system.
   On a stock router, don't press anything.
4. Check the router: NAND chip, partitions and memory. Save its vendor partition (Wi-Fi
   calibration, MACs, serial number) to `backups/`. **Keep that backup.**
5. Ask you to type `yes`, then write the recovery image and OpenWrt, and wait for a reboot.
6. Check the result: OpenWrt revision, factory data, MAC addresses and Wi-Fi bands.

A failed check stops the install before the next write.

The router comes up at `192.168.1.1`, which may also be your home network's address.
**Linux** moves the Ethernet interface into its own network namespace (`w1700k`), so your
Wi-Fi keeps working. **macOS and Windows** cannot do that. They ask you to turn Wi-Fi and
any VPN off, give the Ethernet adapter the address `192.168.1.254` for the run, and put its
earlier settings back at the end. You are offline from that point until the script finishes.

## ⚠️ Know your NAND first

Two NAND chips ship in these units and they need different firmware:

- **W25N04KV** — supported by official OpenWrt. Either image set is built to support it.
- **W25N04LV** — **not** in official images yet. You must use the `lv` set, or the router
  will not find its flash.

The recovery system's chip is checked before OpenWrt is installed, and an unknown one stops
the install. If you flash the wrong set you can still recover over UART.

## Image sets

| Set | NAND | Where images come from |
|---|---|---|
| `release` | W25N04KV | Downloaded from [smazurov/w1700k-boot releases](https://github.com/smazurov/w1700k-boot/releases), SHA-256 pinned in the script. `--install` needs you to supply a `sysupgrade` image. |
| `lv` | W25N04LV and W25N04KV (installed only on a W25N04LV unit so far) | `images/lv/`. Downloaded, or build your own with `make_lv_images.sh`. Checked against the `SHA256SUMS` beside the images. |

> **By default, the scripts use the images in `images/lv/`.** For now that folder is
> committed to this repo (the 2026-12-21 build, OpenWrt `r0-961cce7`), so a fresh clone has
> every image it needs. While the folder exists, the scripts do not look for newer images.

`lv` is the default. To use your own build, replace the files in `images/lv/`
(`make_lv_images.sh` does that). To use the newest published set instead, rename or remove
the folder: the scripts then look up the newest `lv-<date>` release of
[this project](https://github.com/psteger/w1700k-flasher/releases) on each run and keep it
in `images/lv-<date>/`. Files are downloaded only when they are missing or differ from that
release's `SHA256SUMS`. Offline, the newest set downloaded before is used.

If there is no `images/lv/` and no published lv release, the scripts use `release` and say
so. If GitHub cannot be reached and nothing was downloaded before, they stop. Choose a set
yourself with `IMAGES=lv` or `IMAGES=release` in front of the command (`-ImageSet` on
Windows). The `release` set stays pinned by version and SHA-256 in the scripts, because its
two files come from different projects and must match.

To publish a new lv set, create a release tagged `lv-YYYY.MM.DD` with all files from
`images/lv/`. The scripts need no change.

Apart from `images/lv/`, firmware images are **not** committed to this repo (see
`.gitignore`); they are downloaded or built into `images/`.

## Linux

You need:

- `sudo`, `ip netns`, `dnsmasq`, and an Ethernet interface (NetworkManager is handled)
- `python3`, `ssh`, `curl`, `cmp`
- an Ethernet cable from your computer to a yellow LAN port of the router
- the **MultiUpgrade sender**, a separate project,
  [shortcake-fighter/multiupgrade](https://github.com/shortcake-fighter/multiupgrade). It
  is not bundled, because it has no license that allows redistributing it:
  ```sh
  git clone https://github.com/shortcake-fighter/multiupgrade
  export MULTIUPGRADE_DIR=$PWD/multiupgrade
  ```

The interface is `eth0` unless you set another, as in `IFACE=enp3s0 ./send_w1700k_chainloader.sh ...`.

```sh
# Check the images only: no packets, no network changes (cable connected, router on)
./send_w1700k_chainloader.sh --check --install

# Whole install, start to finish
./send_w1700k_chainloader.sh --install

# The same, without typing yes, and moving the router to 192.168.2.1 at the end
./send_w1700k_chainloader.sh --install --yes --finish

# Chainloader already sent: resume from the recovery system
./send_w1700k_chainloader.sh --tftp-only --install

# Only broadcast and serve TFTP; you drive the recovery system yourself
./send_w1700k_chainloader.sh --tftp

# Check an installed router again, while another run still holds the namespace
./send_w1700k_chainloader.sh --verify

# Log in to the router, or run a command on it, through the namespace
./w1700k_ssh.sh
./w1700k_ssh.sh 'cat /proc/mtd'
```

`--help` lists every option and environment variable.

## macOS

> **Completely untested, at your own risk.** [Pull requests welcome.](#which-version-to-use)

You need `python3` 3.8 or later (`xcode-select --install`), the MultiUpgrade sender (see
[Linux](#linux)), and an Ethernet port or adapter. The bash that macOS ships is fine.

```sh
export MULTIUPGRADE_DIR=/path/to/multiupgrade

# Check the images only: no packets, no network changes, no cable needed
./send_w1700k_chainloader_macos.sh --check --install

# Whole install, start to finish
./send_w1700k_chainloader_macos.sh --install

# Chainloader already sent: resume from the recovery system
./send_w1700k_chainloader_macos.sh --tftp-only --install

# Check an installed router that is still at 192.168.1.1
./send_w1700k_chainloader_macos.sh --verify
```

- The options are the same as on Linux. `--help` lists them.
- Start it as your normal user, not with `sudo`. It asks for your password itself.
- Stay online until it asks you to turn Wi-Fi off.
- With more than one Ethernet connection, choose one: `IFACE=en7`.
- If macOS asks to let Python accept incoming connections, or your terminal app find
  devices on the local network, choose Allow.

## Windows

> **Completely untested, at your own risk.** [Pull requests welcome.](#which-version-to-use)

You need Windows 10 or 11 with its OpenSSH client, and an Ethernet port or adapter. Python
and the MultiUpgrade sender are not needed. Open PowerShell with **Run as administrator**,
go to this folder, and run:

```powershell
# Check the images only: no packets, no network changes, no cable needed
powershell -ExecutionPolicy Bypass -File .\send_w1700k_chainloader_windows.ps1 -Check -Install

# Whole install, start to finish
powershell -ExecutionPolicy Bypass -File .\send_w1700k_chainloader_windows.ps1 -Install

# Chainloader already sent: resume from the recovery system
powershell -ExecutionPolicy Bypass -File .\send_w1700k_chainloader_windows.ps1 -TftpOnly -Install

# Check an installed router that is still at 192.168.1.1
powershell -ExecutionPolicy Bypass -File .\send_w1700k_chainloader_windows.ps1 -Verify
```

Options replace the environment variables of the other versions:

| Linux and macOS | Windows |
|---|---|
| `--check`, `--tftp`, `--tftp-only`, `--install` | `-Check`, `-Tftp`, `-TftpOnly`, `-Install` |
| `--yes`, `--finish`, `--verify` | `-Yes`, `-Finish`, `-Verify` |
| `IFACE=en7` | `-Interface "Ethernet 2"` |
| `IMAGES=release` | `-ImageSet release` |
| `SYSUPGRADE=`, `SYSUPGRADE_SHA256=` | `-SysupgradeImage`, `-SysupgradeSha256` |
| `TIME=3m` | `-Time 3m` |

`Get-Help .\send_w1700k_chainloader_windows.ps1 -Detailed` describes them.

- Stay online until it asks you to turn Wi-Fi off.
- If Windows asks whether PowerShell may use the network, choose Allow.
- It leaves its working files, including your router's serial number and MAC addresses, in
  a temporary folder, and prints where.
- **Least certain part:** Windows cannot send raw Ethernet frames without a driver, so the
  broadcast is ordinary UDP from `192.168.1.254` instead of `0.0.0.0`. The router's stock
  bootloader may not accept that. If it never picks up the chainloader, first try a simple
  Ethernet switch between it and the PC, so the PC's link stays up while the router restarts.

## Install options

- **`--yes`** (`-Yes`) — skip typing `yes` before flash is written. You still press Enter at
  the power-cycle prompts. On Linux and macOS, it is required when there is no terminal,
  and those prompts are then skipped.
- **`--finish`** (`-Finish`) — after a successful install, move the router to `192.168.2.1`
  and give the Ethernet interface back. Without it, the script waits so that you can do the
  steps below, then ends with Ctrl-C (Enter on Windows).

The `release` set has no `sysupgrade` image, so `--install` needs one from you:

```sh
IMAGES=release SYSUPGRADE=path/to/sysupgrade.itb SYSUPGRADE_SHA256=<sha256> \
  ./send_w1700k_chainloader.sh --install
```

To use `lv` images you built yourself on another computer, copy the whole `images/lv/`
folder there, including `SHA256SUMS`.

## After the install

The script prints the exact commands for your system. In short:

1. Set a root password: log in to the router (on Linux, `./w1700k_ssh.sh`) and run `passwd`.
2. Move the router off `192.168.1.x`, so that it stops clashing with your Wi-Fi. In the same
   login:
   ```sh
   uci set network.lan.ipaddr=192.168.2.1/24 && uci -q delete network.lan.netmask; uci commit network && (sleep 2; /etc/init.d/network restart) >/dev/null 2>&1 &
   ```
3. End the script. On macOS and Windows, turn Wi-Fi back on.
4. Plug the router's WAN port into your network for internet (and to set its clock).

With `--finish`, the script does step 2 and ends itself. Then set the password with
`ssh root@192.168.2.1` and `passwd`.

## Files

| File | Role |
|---|---|
| `send_w1700k_chainloader.sh` | Linux flasher: broadcast, TFTP, namespace, install/verify orchestration |
| `send_w1700k_chainloader_macos.sh` | macOS flasher (untested) |
| `send_w1700k_chainloader_windows.ps1` | Windows flasher (untested); needs none of the other files |
| `w1700k_tftpd.py` | One-file TFTP server for the macOS version |
| `w1700k_postflash.sh` | Used by the Linux and macOS versions: the post-flash stages (checks, backup, write, sysupgrade, verify) |
| `w1700k_checks.py` | Validates the vendor partition and the rebuilt factory volume |
| `w1700k_ssh.sh` | Linux: SSH to the router through the namespace |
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

It wraps the chainloader for MultiUpgrade in a throwaway Docker or Podman container and writes the
`lv` set into `images/lv/`, with the `SHA256SUMS` that the flasher checks it against. The
script itself has only been used on Linux.

> The W25N04LV support is being offered upstream to smazurov/w1700k-boot. Until it lands
> there, use the `lv` images from this project's releases once published, or build
> them with the step above.

## License

GPL-2.0-only. See `LICENSE`. This tooling drives and distributes OpenWrt-derived firmware;
the chainloader, recovery and sysupgrade images are built from OpenWrt and
smazurov/w1700k-boot and carry their own licenses.
