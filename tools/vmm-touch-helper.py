#!/usr/bin/env python3
"""Forward host evdev multi-touch contacts into a QEMU VM over QMP.

Reads ABS_MT_SLOT / ABS_MT_TRACKING_ID / ABS_MT_POSITION_X/Y from a raw
event device (no X11 or libinput dependency) and sends input-send-event
with MTOUCH begin/update/end/data events on each SYN_REPORT.
"""
import argparse
import fcntl
import json
import os
import select
import socket
import struct
import sys
import time

EV_SYN, EV_KEY, EV_ABS = 0, 1, 3
SYN_REPORT = 0
ABS_MT_SLOT = 0x2F
ABS_MT_POSITION_X = 0x35
ABS_MT_POSITION_Y = 0x36
ABS_MT_TRACKING_ID = 0x39
BTN_TOUCH = 0x14A
BTN_LEFT = 0x110

EVENT_FMT = "llHHi"
EVENT_SIZE = struct.calcsize(EVENT_FMT)


def ior(t, nr, size):
    return (2 << 30) | (ord(t) << 8) | nr | (size << 16)


def abs_info(fd, code):
    buf = fcntl.ioctl(fd, ior("E", 0x40 + code, 24), b"\0" * 24)
    _value, minimum, maximum, _fuzz, _flat, _res = struct.unpack("iiiiii", buf)
    return minimum, maximum


class QMP:
    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(path)
        self.buf = b""
        self._read_line()  # greeting
        self.send({"execute": "qmp_capabilities"})
        self._read_line()

    def send(self, obj):
        self.sock.sendall((json.dumps(obj, separators=(",", ":")) + "\n").encode())

    def _read_line(self):
        while b"\n" not in self.buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise EOFError("QMP socket closed")
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return json.loads(line)

    def drain(self, verbose=False):
        while select.select([self.sock], [], [], 0)[0]:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise EOFError("QMP socket closed")
            self.buf += chunk
            while b"\n" in self.buf:
                line, self.buf = self.buf.split(b"\n", 1)
                if verbose:
                    text = line.decode(errors="replace").strip()
                    if text.startswith('{"return"'):
                        continue
                    print("qmp response:", text, file=sys.stderr, flush=True)
                    if getattr(self, "last_frame", None):
                        print("qmp last frame:", self.last_frame,
                              file=sys.stderr, flush=True)


def mtt(kind, slot, tracking, axis="x", value=0):
    # QAPI InputMultiTouchEvent requires axis/value even for begin/end.
    return {"type": "mtt", "data": {"type": kind, "slot": slot,
                                   "tracking-id": tracking,
                                   "axis": axis, "value": int(value)}}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--event", default="/dev/input/event4")
    ap.add_argument("--qmp", required=True)
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    fd = os.open(args.event, os.O_RDONLY)
    min_x, max_x = abs_info(fd, ABS_MT_POSITION_X)
    min_y, max_y = abs_info(fd, ABS_MT_POSITION_Y)
    if args.verbose:
        print(f"event={args.event} x={min_x}..{max_x} y={min_y}..{max_y}",
              file=sys.stderr, flush=True)

    qmp = QMP(args.qmp)
    slots = {}
    current = 0
    button_left = False

    while True:
        try:
            data = os.read(fd, EVENT_SIZE * 32)
        except OSError:
            time.sleep(0.05)
            continue
        for off in range(0, len(data) - EVENT_SIZE + 1, EVENT_SIZE):
            _tv_sec, _tv_usec, etype, code, value = struct.unpack_from(
                EVENT_FMT, data, off)
            if etype == EV_ABS and code == ABS_MT_SLOT:
                current = value
            elif etype == EV_ABS and code == ABS_MT_POSITION_X:
                slots.setdefault(current, {})["x"] = value
            elif etype == EV_ABS and code == ABS_MT_POSITION_Y:
                slots.setdefault(current, {})["y"] = value
            elif etype == EV_ABS and code == ABS_MT_TRACKING_ID:
                s = slots.setdefault(current, {})
                if value == -1 and s.get("tracking") is not None:
                    s["pending"] = "end"
                elif value >= 0:
                    s["tracking"] = value
                    s["pending"] = "begin"
                    s["x"] = s.get("x", min_x)
                    s["y"] = s.get("y", min_y)
            elif etype == EV_KEY and code == BTN_LEFT:
                button_left = bool(value)
            elif etype == EV_SYN and code == SYN_REPORT:
                events = []
                for slot, s in sorted(slots.items()):
                    if slot > 4 or s.get("tracking") is None:
                        continue
                    kind = s.get("pending") or "update"
                    if kind == "end":
                        events.append(mtt("end", slot, s["tracking"]))
                        s["tracking"] = None
                        s["pending"] = None
                        continue
                    events.append(mtt(kind, slot, s["tracking"]))
                    x = int((s.get("x", min_x) - min_x) * 32767 /
                            max(1, max_x - min_x))
                    y = int((s.get("y", min_y) - min_y) * 32767 /
                            max(1, max_y - min_y))
                    events.append(mtt("data", slot, s["tracking"], "x", x))
                    events.append(mtt("data", slot, s["tracking"], "y", y))
                    s["pending"] = None
                if events:
                    if args.verbose:
                        print(f"qmp mtt events={len(events)}", file=sys.stderr,
                              flush=True)
                    frame = {"execute": "input-send-event",
                             "arguments": {"events": events}}
                    qmp.last_frame = json.dumps(frame, separators=(",", ":"))
                    qmp.send(frame)
                    qmp.drain(args.verbose)


if __name__ == "__main__":
    main()
