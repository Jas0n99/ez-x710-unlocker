#!/usr/bin/env python3
"""
ez-x710-check.py - read-only check of the SFP+ module-qualification lock on
Intel X710 / XL710 NICs (i40e driver). Nothing is ever written.

Version: 1.0.0
Date: 2026-12-04
Authors: Jason Rabel, Claude (Sonnet 5.5)

Live card (root):   sudo ./ez-x710-check.py [-i IFACE]
NVM dump / backup:  ./ez-x710-check.py --file nvm.bin        (raw 16-bit LE words)
                    ./ez-x710-check.py --file backup.txt     (x710-unlock.sh backup, "offset value" lines)

Exit status: 0 unlocked, 1 locked, 2 partly unlocked, 3 unknown layout / error.

How it finds the four PHY structures (same pointer walk as bibigon812's tool):
    emp  = word[0x48]
    phy  = emp + 0x19 + word[emp + 0x19]
    size = word[phy]                       # stride between structures = size + 1
    MISC0 of structure i = word[phy + 8 + (size + 1) * i]   (i = 0..3)
Bit 11 (0x0800) set in MISC0 = module qualification enforced ("locked").
"""
import argparse
import ctypes
import errno
import fcntl
import os
import re
import socket
import struct
import sys

QUAL = 0x0800
NVM_WORDS = 0x8000
TESTED_DEVID = 0x1572
SYS_NET = os.environ.get("SYS_NET", "/sys/class/net")

SIOCETHTOOL = 0x8946
ETHTOOL_GEEPROM = 0x0000000B
I40E_NVM_SA = 0x3          # SNT | LCB
I40E_NVM_TRANS_SHIFT = 8


# ---------- reading words ----------
def live_reader(iface, devid):
    """Return word(off) reading the card's NVM through the i40e ethtool NVM interface."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)

    def word(off):
        buf = ctypes.create_string_buffer(16 + 2)
        # struct ethtool_eeprom { u32 cmd, magic, offset, len; u8 data[]; }
        struct.pack_into("=IIII", buf, 0, ETHTOOL_GEEPROM,
                         (devid << 16) | (I40E_NVM_SA << I40E_NVM_TRANS_SHIFT), off * 2, 2)
        ifr = struct.pack("16sP", iface.encode(), ctypes.addressof(buf)).ljust(40, b"\0")
        fcntl.ioctl(sock.fileno(), SIOCETHTOOL, ifr)
        return struct.unpack_from("=H", buf, 16)[0]

    return word


def file_reader(path):
    raw = open(path, "rb").read()
    head = raw[:64].decode("ascii", "ignore")
    if re.match(r"^[0-9a-fA-F]{4} [0-9a-fA-F]{4}\s", head):      # backup written by ez-x710-unlock.sh
        vals = {}
        for line in raw.decode("ascii", "ignore").splitlines():
            parts = line.split()
            if len(parts) == 2:
                vals[int(parts[0], 16)] = int(parts[1], 16)
        return lambda off: vals[off]
    if len(raw) % 2:
        raw = raw[:-1]
    return lambda off: struct.unpack_from("<H", raw, off * 2)[0]


# ---------- analysis ----------
def analyse(word):
    r = {"problems": [], "regs": [], "vals": []}
    emp = word(0x48)
    rel = word(emp + 0x19) if emp < 0x10000 - 0x19 else 0
    phy = emp + 0x19 + rel
    size = word(phy) if phy < 0x10000 else 0
    stride = size + 1
    r.update(emp=emp, phy=phy, size=size, stride=stride)

    if not (0x100 <= emp < NVM_WORDS):
        r["problems"].append(f"EMP offset 0x{emp:x} outside plausible range")
    if not (emp < phy < NVM_WORDS):
        r["problems"].append(f"PHY offset 0x{phy:x} outside plausible range")
    if not (0x8 <= size <= 0x20):
        r["problems"].append(f"structure size 0x{size:x} outside plausible range")
    if r["problems"]:
        return r

    r["regs"] = [phy + 8 + stride * i for i in range(4)]
    if r["regs"][-1] >= NVM_WORDS:
        r["problems"].append("structure offsets run past the NVM region")
        return r
    r["vals"] = [word(o) for o in r["regs"]]
    base = r["vals"][0] & ~QUAL
    for i, v in enumerate(r["vals"][1:], 1):
        if (v & ~QUAL) != base:
            r["problems"].append(
                f"struct {i} (0x{v:04x}) differs from struct 0 (0x{r['vals'][0]:04x}) in bits other than bit 11")
    return r


def report(title, r):
    print(title)
    print(f"  EMP SR offset       0x{r['emp']:04x}")
    print(f"  PHY offset          0x{r['phy']:04x}")
    print(f"  Structure size      0x{r['size']:04x}  (stride 0x{r['stride']:x})")
    for i, (o, v) in enumerate(zip(r["regs"], r["vals"])):
        print(f"  struct {i} @ 0x{o:04x}   0x{v:04x}   {'locked' if v & QUAL else 'unlocked'}")
    if r["problems"]:
        print("  Result: UNKNOWN LAYOUT - do not patch this card with offsets found this way:")
        for p in r["problems"]:
            print(f"    - {p}")
        return 3
    locked = sum(1 for v in r["vals"] if v & QUAL)
    if locked == 4:
        print("  Result: LOCKED (bit 11 set in 4/4 structures) - unqualified SFP+ modules will be rejected")
        return 1
    if locked == 0:
        print("  Result: UNLOCKED (bit 11 clear in 4/4 structures)")
        return 0
    print(f"  Result: PARTLY UNLOCKED ({4 - locked}/4 structures unlocked) - run ez-x710-unlock.sh to finish")
    return 2


# ---------- sysfs ----------
def pci_of(iface):
    return os.path.basename(os.path.realpath(f"{SYS_NET}/{iface}/device"))


def driver_of(iface):
    try:
        return os.path.basename(os.path.realpath(f"{SYS_NET}/{iface}/device/driver"))
    except OSError:
        return ""


def read_id(iface, name):
    with open(f"{SYS_NET}/{iface}/device/{name}") as f:
        return int(f.read().strip(), 16)


def find_cards():
    """First port of every i40e card."""
    firsts, order = {}, []
    for n in sorted(os.listdir(SYS_NET)):
        if driver_of(n) != "i40e":
            continue
        pci = pci_of(n)
        slot, func = pci.rsplit(".", 1)
        if slot not in firsts:
            order.append(slot)
            firsts[slot] = n
        if func == "0":
            firsts[slot] = n
    return [firsts[s] for s in order]


# ---------- main ----------
def main(argv=None):
    ap = argparse.ArgumentParser(description="Read-only check of the X710 / XL710 SFP+ module-qualification lock.")
    ap.add_argument("-i", "--iface", help="interface to check (default: first port of every i40e card)")
    ap.add_argument("--file", help="analyse an NVM dump (binary) or an ez-x710-unlock.sh backup (text) instead of a live card")
    args = ap.parse_args(argv)

    if args.file:
        try:
            r = analyse(file_reader(args.file))
        except (OSError, KeyError, struct.error) as e:
            print(f"cannot analyse {args.file}: {e}", file=sys.stderr)
            return 3
        return report(f"File {args.file}", r)

    if os.geteuid() != 0:
        print("Run as root (the NVM is read through the driver).", file=sys.stderr)
        return 3
    ifaces = [args.iface] if args.iface else find_cards()
    if not ifaces:
        print("No i40e interface found.", file=sys.stderr)
        return 3

    worst = 0
    for iface in ifaces:
        try:
            if driver_of(iface) != "i40e":
                raise RuntimeError(f"{iface} is not driven by i40e")
            devid = read_id(iface, "device")
            title = f"Card {pci_of(iface)} ({iface})  {read_id(iface, 'vendor'):04x}:{devid:04x}"
            if devid != TESTED_DEVID:
                title += f"   [note: only 0x{TESTED_DEVID:04x} has been tested]"
            code = report(title, analyse(live_reader(iface, devid)))
        except OSError as e:
            print(f"{iface}: read failed: {e}", file=sys.stderr)
            if e.errno == errno.ESRCH:
                print("  The driver's NVM interface is busy/locked from an earlier access. Reload it "
                      "(modprobe -r i40e && modprobe i40e) and retry.", file=sys.stderr)
            elif e.errno in (errno.EPERM, errno.EACCES):
                print("  Permission denied - run as root.", file=sys.stderr)
            code = 3
        except (RuntimeError, ValueError) as e:
            print(f"{iface}: {e}", file=sys.stderr)
            code = 3
        # exit-status precedence: error/unknown (3) > partly (2) > locked (1) > unlocked (0)
        worst = max(worst, code)
    return worst


if __name__ == "__main__":
    sys.exit(main())
