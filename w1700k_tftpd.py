#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Read-only TFTP server for one file, used by send_w1700k_chainloader_macos.sh.

It listens on all addresses rather than on 192.168.1.254, because macOS removes
that address whenever the router power-cycles and the cable loses its link. On
macOS, --interface confines every socket to one interface (IP_BOUND_IF).

Python 3.8 or later, standard library only.
"""
import argparse
import hashlib
import os
import socket
import struct
import sys
import threading
import time

RRQ, WRQ, DATA, ACK, ERROR, OACK = 1, 2, 3, 4, 5, 6
DARWIN_IP_BOUND_IF = 25   # <netinet/in.h>; not exported by every Python
MAX_BLKSIZE = 1468        # one Ethernet frame, so never fragmented
RETRIES = 10


def log(message):
    print(f"tftp: {message}", flush=True)


def open_socket(port, interface):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        if interface and sys.platform == "darwin":
            sock.setsockopt(socket.IPPROTO_IP, DARWIN_IP_BOUND_IF,
                            socket.if_nametoindex(interface))
        sock.bind(("", port))
    except OSError:
        sock.close()
        raise
    return sock


def error_packet(code, message):
    return struct.pack("!HH", ERROR, code) + message.encode() + b"\0"


def parse_request(packet):
    """Return (filename, options) of a read request, or raise ValueError."""
    fields = packet[2:].split(b"\0")
    if len(fields) < 3 or fields[-1] != b"":
        raise ValueError("malformed request")
    text = [field.decode("ascii", "replace") for field in fields[:-1]]
    return text[0], {k.lower(): v for k, v in zip(text[2::2], text[3::2])}


def negotiate(options, size):
    """Return (blksize, timeout, accepted options). Unknown ones are ignored."""
    blksize, timeout, accepted = 512, 1, {}
    for name, value in options.items():
        if not (value.isascii() and value.isdigit() and len(value) < 12):
            continue
        number = int(value)
        if name == "blksize" and number >= 8:
            blksize = min(number, MAX_BLKSIZE)
            accepted[name] = blksize
        elif name == "timeout" and 1 <= number <= 255:
            timeout = number
            accepted[name] = number
        elif name == "tsize":
            accepted[name] = size
    return blksize, timeout, accepted


def exchange(sock, client, packet, block, timeout):
    """Send packet until client acknowledges block. Old ACKs are ignored."""
    for _ in range(RETRIES):
        try:
            sock.sendto(packet, client)
        except OSError:
            pass    # link down for a moment: wait and retry
        deadline = time.monotonic() + timeout
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                break
            sock.settimeout(left)
            try:
                reply, sender = sock.recvfrom(2048)
            except socket.timeout:
                break
            except OSError:
                time.sleep(min(left, 0.2))
                continue
            if sender != client or len(reply) < 4:
                continue
            opcode, number = struct.unpack("!HH", reply[:4])
            if opcode == ERROR:
                raise ConnectionError("client stopped the transfer")
            if opcode == ACK and number == block:
                return
    raise ConnectionError("client stopped answering")


def transfer(data, name, client, options, interface):
    blksize, timeout, accepted = negotiate(options, len(data))
    with open_socket(0, interface) as sock:
        if accepted:
            oack = struct.pack("!H", OACK) + b"".join(
                f"{key}\0{value}\0".encode() for key, value in accepted.items())
            exchange(sock, client, oack, 0, timeout)
        # The last block is always short, so a file that is an exact multiple
        # of blksize ends with an empty one.
        for index in range(len(data) // blksize + 1):
            block = (index + 1) & 0xffff
            chunk = data[index * blksize:(index + 1) * blksize]
            exchange(sock, client, struct.pack("!HH", DATA, block) + chunk,
                     block, timeout)
    log(f"sent {name} to {client[0]}")


def serve(sock, data, name, interface, parent):
    active = set()
    lock = threading.Lock()

    def work(client, options):
        try:
            transfer(data, name, client, options, interface)
        except OSError as exc:
            log(f"transfer to {client[0]} failed: {exc}")
        finally:
            with lock:
                active.discard(client)

    sock.settimeout(1)
    while True:
        if parent:
            try:
                os.kill(parent, 0)
            except ProcessLookupError:
                return
            except PermissionError:
                pass
        try:
            packet, client = sock.recvfrom(2048)
        except socket.timeout:
            continue
        except OSError:
            time.sleep(0.5)
            continue
        if len(packet) < 2:
            continue
        opcode = struct.unpack("!H", packet[:2])[0]
        reply = None
        if opcode == RRQ:
            try:
                wanted, options = parse_request(packet)
            except ValueError as exc:
                reply = error_packet(4, str(exc))
            else:
                if wanted.lstrip("/") != name:
                    log(f"{client[0]} asked for {wanted!r}, which is not served")
                    reply = error_packet(1, "file not found")
                else:
                    with lock:
                        if client in active:
                            continue    # a repeated request
                        active.add(client)
                    log(f"{client[0]} is fetching {name}")
                    threading.Thread(target=work, args=(client, options),
                                     daemon=True).start()
        elif opcode == WRQ:
            reply = error_packet(2, "read-only server")
        if reply:
            try:
                sock.sendto(reply, client)
            except OSError:
                pass


def drop_privileges():
    if os.geteuid() != 0 or "SUDO_UID" not in os.environ:
        return
    gid = int(os.environ["SUDO_GID"])
    os.setgroups([gid])
    os.setgid(gid)
    os.setuid(int(os.environ["SUDO_UID"]))


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("file")
    parser.add_argument("--name", required=True, help="the only name served")
    parser.add_argument("--sha256", help="expected SHA-256 of the file")
    parser.add_argument("--interface", help="macOS: use only this interface")
    parser.add_argument("--port", type=int, default=69)
    parser.add_argument("--pid-file", help="written once the server is ready")
    parser.add_argument("--parent", type=int, help="exit when this process does")
    args = parser.parse_args()
    try:
        sock = open_socket(args.port, args.interface)
    except OSError as exc:
        sys.exit(f"tftp: cannot listen on UDP port {args.port}: {exc}")
    drop_privileges()
    try:
        with open(args.file, "rb") as stream:
            data = stream.read()
    except OSError as exc:
        sys.exit(f"tftp: {exc}")
    if args.sha256 and hashlib.sha256(data).hexdigest() != args.sha256.lower():
        sys.exit("tftp: the image changed since it was checked; not serving it")
    if args.pid_file:
        with open(args.pid_file, "w") as stream:
            stream.write(f"{os.getpid()}\n")
    try:
        serve(sock, data, args.name, args.interface, args.parent)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
