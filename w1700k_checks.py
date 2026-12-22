#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Offline checks for W1700K flash dumps, used by send_w1700k_chainloader.sh.

  vendor  VENDOR.bin ERASESIZE
      Check a dump of the vendor partition (mtd0) holds what OpenWrt's
      gemtek_prepare_factory needs: the device-data block at 0x400000
      (serial_number=W1700K..., wan_mac, lan_mac, fan_id) and the MT7996
      EEPROM (magic 90 79) in the first good block from 0x405000.
      Prints key=value lines: serial, wan_mac, lan_mac, fan_id, eeprom_offset.

  factory FACTORY.bin VENDOR.bin ERASESIZE
      Check a dump of the factory UBI volume equals what
      gemtek_prepare_factory builds from that vendor dump: 64 KiB of zeros
      holding the EEPROM (15 x 512 bytes) at 0, the WAN MAC at 0x5000, the
      LAN MAC at 0x6000, fan_id at 0x7000 and the serial at 0x8000.

Exit status 0 when the dump passes, 1 with a message on stderr when not.
"""
import re
import sys

DSD_OFFSET = 0x400000
EEPROM_BASE = 0x405000
EEPROM_LEN = 15 * 512
FACTORY_LEN = 0x10000
MAC_RE = re.compile(r"^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$")


def fail(msg):
    print(msg, file=sys.stderr)
    sys.exit(1)


def parse_vendor(path, erasesize):
    data = open(path, "rb").read()
    if len(data) < DSD_OFFSET + 0x1000:
        fail(f"{path}: {len(data)} bytes, too short for a vendor partition")
    if data.count(0xFF) == len(data) or data.count(0) == len(data):
        fail(f"{path}: blank (all 0xff or all 0x00)")

    # Same parsing as platform.sh: non-printables become line breaks.
    block = data[DSD_OFFSET:DSD_OFFSET + 0x1000]
    text = re.sub(rb"[^ -~]", b"\n", block).decode("ascii")
    fields = {}
    for line in text.split("\n"):
        key, sep, value = line.partition("=")
        if sep and key not in fields:
            fields[key] = value

    serial = fields.get("serial_number", "")
    if not serial.startswith("W1700K"):
        fail(f"serial_number '{serial}' does not start with W1700K")
    for key in ("wan_mac", "lan_mac"):
        mac = fields.get(key, "")
        if not MAC_RE.match(mac):
            fail(f"{key} '{mac}' is not a valid MAC address")
        first = int(mac[:2], 16)
        if first & 1 or mac.replace(":", "") in ("000000000000", "ffffffffffff"):
            fail(f"{key} '{mac}' is not a usable unicast MAC address")

    eeprom = None
    for n in range(4):
        off = EEPROM_BASE + n * erasesize
        if data[off:off + 2] == b"\x90\x79":
            eeprom = off
            break
    if eeprom is None:
        fail("no MT7996 EEPROM (90 79) in the first four blocks from 0x405000")

    return {
        "serial": serial,
        "wan_mac": fields["wan_mac"].lower(),
        "lan_mac": fields["lan_mac"].lower(),
        "fan_id": fields.get("fan_id", ""),
        "eeprom_offset": hex(eeprom),
    }, data


def mac_bytes(mac):
    return bytes(int(x, 16) for x in mac.split(":"))


def cmd_vendor(path, erasesize):
    info, _ = parse_vendor(path, erasesize)
    for key, value in info.items():
        print(f"{key}={value}")


def cmd_factory(factory_path, vendor_path, erasesize):
    info, vendor = parse_vendor(vendor_path, erasesize)
    eeprom = int(info["eeprom_offset"], 16)
    expected = bytearray(FACTORY_LEN)
    expected[0:EEPROM_LEN] = vendor[eeprom:eeprom + EEPROM_LEN]
    regions = [
        ("EEPROM (Wi-Fi calibration)", 0, EEPROM_LEN, True),
        ("WAN MAC", 0x5000, 6, True),
        ("LAN MAC", 0x6000, 6, True),
        ("fan_id", 0x7000, len(info["fan_id"]), False),
        ("serial", 0x8000, len(info["serial"]), False),
    ]
    expected[0x5000:0x5006] = mac_bytes(info["wan_mac"])
    expected[0x6000:0x6006] = mac_bytes(info["lan_mac"])
    expected[0x7000:0x7000 + len(info["fan_id"])] = info["fan_id"].encode()
    expected[0x8000:0x8000 + len(info["serial"])] = info["serial"].encode()

    got = open(factory_path, "rb").read()
    if len(got) < FACTORY_LEN:
        got = got + bytes(FACTORY_LEN - len(got))
    got = got[:FACTORY_LEN]

    bad = []
    for name, off, length, required in regions:
        if got[off:off + length] != expected[off:off + length]:
            bad.append((name, required))
    if any(required for _, required in bad):
        fail("factory volume differs from the vendor partition in: "
             + ", ".join(name for name, _ in bad))
    for name, _ in bad:
        print(f"warning: factory {name} differs from the vendor partition")
    print(f"wan_mac={info['wan_mac']}")
    print(f"lan_mac={info['lan_mac']}")


def main(argv):
    if len(argv) == 4 and argv[1] == "vendor":
        cmd_vendor(argv[2], int(argv[3], 0))
    elif len(argv) == 5 and argv[1] == "factory":
        cmd_factory(argv[2], argv[3], int(argv[4], 0))
    else:
        fail(__doc__)


if __name__ == "__main__":
    main(sys.argv)
