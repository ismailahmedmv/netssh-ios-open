#!/usr/bin/env python3
"""A tiny SFTP server for test.py whose folder holds names that point to other folders. Started by sshd as its sftp subsystem."""
import struct, sys

NAMES = [b".", b"..", b"plain.txt", b"../../escape.txt", b"/etc/escape.txt", b"a/b", "\u00e9 \u65e5.txt".encode()]
i, o = sys.stdin.buffer, sys.stdout.buffer
def s(b): return struct.pack(">I", len(b)) + b
def put(kind, body): o.write(struct.pack(">IB", len(body) + 1, kind) + body); o.flush()
def status(n, code): put(101, struct.pack(">II", n, code) + s(b"") + s(b""))
listed = False
while head := i.read(4):
    p = i.read(struct.unpack(">I", head)[0]); kind = p[0]
    if kind == 1: put(2, struct.pack(">I", 3)); continue
    n = struct.unpack(">I", p[1:5])[0]
    if kind == 16: put(104, struct.pack(">II", n, 1) + s(b"/home") + s(b"/home") + struct.pack(">I", 0))
    elif kind == 11: listed = False; put(102, struct.pack(">I", n) + s(b"h"))
    elif kind == 12 and not listed:
        listed = True
        put(104, struct.pack(">II", n, len(NAMES)) + b"".join(s(x) + s(b"-rw-r--r-- " + x) + struct.pack(">II", 4, 0o100644) for x in NAMES))
    elif kind == 12: status(n, 1)
    elif kind == 4: status(n, 0)
    else: status(n, 8)
