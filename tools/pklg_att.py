#!/usr/bin/env python3
"""Dump BLE connections and ATT (GATT) traffic from an Apple PacketLogger .pklg file.

Usage: .venv/bin/python tools/pklg_att.py packets/file.pklg [--all]
"""
import struct
import sys
from datetime import datetime

ATT_OPS = {
    0x01: "ERR", 0x02: "MTU_REQ", 0x03: "MTU_RSP", 0x04: "FIND_INFO_REQ", 0x05: "FIND_INFO_RSP",
    0x06: "FIND_BY_TYPE_REQ", 0x07: "FIND_BY_TYPE_RSP", 0x08: "READ_BY_TYPE_REQ", 0x09: "READ_BY_TYPE_RSP",
    0x0A: "READ_REQ", 0x0B: "READ_RSP", 0x0C: "READ_BLOB_REQ", 0x0D: "READ_BLOB_RSP",
    0x10: "READ_BY_GROUP_REQ", 0x11: "READ_BY_GROUP_RSP", 0x12: "WRITE_REQ", 0x13: "WRITE_RSP",
    0x52: "WRITE_CMD", 0x1B: "NOTIFY", 0x1D: "INDICATE", 0x1E: "CONFIRM",
}


def uuid_str(b):
    if len(b) == 2:
        return "%04X" % struct.unpack("<H", b)[0]
    h = b[::-1].hex().upper()
    return f"{h[:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:]}"


def records(data):
    i = 0
    while i + 13 <= len(data):
        length = struct.unpack_from("<I", data, i)[0]
        secs, usecs = struct.unpack_from("<II", data, i + 4)
        typ = data[i + 12]
        payload = data[i + 13:i + 4 + length]
        yield secs + usecs / 1e6, typ, payload
        i += 4 + length


def main():
    path = sys.argv[1]
    show_all = "--all" in sys.argv
    data = open(path, "rb").read()
    conns = {}        # handle -> address
    names = {}        # address -> name
    gatt = {}         # (handle, attr_handle) -> description
    pending_reads = {}
    frag = {}         # (direction, handle) -> L2CAP bytes collected so far
    for ts, typ, p in records(data):
        t = datetime.fromtimestamp(ts).strftime("%H:%M:%S.%f")[:-3]
        if typ in (0xFC, 0xFB, 0xFD) and show_all:
            print(t, "NOTE", p.split(b"\0")[0].decode(errors="replace"))
        if typ == 0x01 and len(p) >= 3 and p[0] == 0x3E:      # LE meta event
            sub = p[2]
            if sub in (0x01, 0x0A) and p[3] == 0:              # (enhanced) connection complete
                h = struct.unpack_from("<H", p, 4)[0] & 0x0FFF
                addr = ":".join("%02X" % x for x in p[8:14][::-1])
                conns[h] = addr
                print(t, f"CONNECT handle=0x{h:03X} addr={addr} name={names.get(addr, '?')}")
            elif sub in (0x02, 0x0D):                          # advertising report
                try:
                    off = 4 if sub == 0x02 else 4
                    addr = ":".join("%02X" % x for x in (p[off + 2:off + 8] if sub == 0x02 else p[off + 3:off + 9])[::-1])
                    ad_start = off + 9 if sub == 0x02 else off + 24
                    ad = p[ad_start:]
                    j = 0
                    while j < len(ad) and ad[j]:
                        L = ad[j]
                        if ad[j + 1] in (0x08, 0x09):
                            n = ad[j + 2:j + 1 + L].decode(errors="replace")
                            if names.get(addr) != n:
                                names[addr] = n
                                if show_all or "CYC" in n.upper() or "F1" in n.upper() or "HR" in n.upper():
                                    print(t, f"ADV {addr} name={n!r}")
                        j += L + 1
                except Exception:
                    pass
        if typ == 0x01 and len(p) >= 3 and p[0] == 0x05:       # disconnection complete
            h = struct.unpack_from("<H", p, 3)[0] & 0x0FFF
            print(t, f"DISCONNECT handle=0x{h:03X} ({conns.get(h, '?')})")
        if typ in (0x02, 0x03) and len(p) >= 4:
            hf = struct.unpack_from("<H", p, 0)[0]
            h, pb = hf & 0x0FFF, (hf >> 12) & 0x3
            key = (typ, h)
            if pb == 0x1:                                      # continuation fragment
                if key not in frag:
                    continue
                frag[key] += p[4:]
            else:
                frag[key] = bytearray(p[4:])
            buf = frag[key]
            if len(buf) < 4 or len(buf) < 4 + struct.unpack_from("<H", buf, 0)[0]:
                continue                                       # wait for more fragments
            p = bytes(p[:4]) + bytes(frag.pop(key))
            l2len, cid = struct.unpack_from("<HH", p, 4)
            if cid != 0x0004:
                continue
            att = p[8:8 + l2len]
            if not att:
                continue
            op = att[0]
            d = "Mac->dev" if typ == 0x02 else "dev->Mac"
            name = ATT_OPS.get(op, "OP_%02X" % op)
            extra = ""
            if op in (0x12, 0x52, 0x1B, 0x1D, 0x0A):
                ah = struct.unpack_from("<H", att, 1)[0]
                extra = f"attr=0x{ah:04X} [{gatt.get((h, ah), '')}] value={att[3:].hex(' ')}"
                if op == 0x0A:
                    pending_reads[h] = ah
            elif op == 0x0B:
                extra = f"attr=0x{pending_reads.get(h, 0):04X} value={att[1:].hex(' ')} ascii={att[1:].decode('ascii', 'replace')!r}"
            elif op == 0x09:                                   # read by type rsp (characteristic decl)
                L = att[1]
                for k in range(2, len(att), L):
                    e = att[k:k + L]
                    if len(e) == L and L in (7, 21):
                        props, vh = e[2], struct.unpack_from("<H", e, 3)[0]
                        u = uuid_str(e[5:])
                        gatt[(h, vh)] = f"char {u} props=0x{props:02X}"
                        gatt[(h, vh + 1)] = f"CCCD of {u}"
                extra = att[1:].hex(" ")
            elif op == 0x11:                                   # read by group rsp (services)
                L = att[1]
                for k in range(2, len(att), L):
                    e = att[k:k + L]
                    if len(e) == L:
                        s, en = struct.unpack_from("<HH", e, 0)
                        print(t, f"   SERVICE 0x{s:04X}-0x{en:04X} {uuid_str(e[4:])}")
                extra = ""
            else:
                extra = att[1:].hex(" ")
            print(t, f"h=0x{h:03X} {d} {name} {extra}")
    print("\nCharacteristics:")
    for (h, ah), desc in sorted(gatt.items()):
        if desc.startswith("char"):
            print(f"  conn 0x{h:03X} attr 0x{ah:04X} {desc}")


if __name__ == "__main__":
    main()
