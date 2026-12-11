#!/usr/bin/env python3
"""Forward host evdev multi-touch contacts into a QEMU VM over QMP.

Reads ABS_MT_SLOT / ABS_MT_TRACKING_ID / ABS_MT_POSITION_X/Y from a raw
event device (no X11 or libinput dependency) and sends input-send-event
with MTOUCH begin/update/end/data events on each SYN_REPORT.

The event device is auto-detected (INPUT_PROP_POINTER + ABS_MT) unless
--event or VMM_TOUCH_EVENT is given.  When --window-name (or
VMM_TOUCH_WINDOW) is set, contacts are only forwarded while that window
substring is the active X11 window, and any in-flight contacts are ended
on focus loss.
"""
import argparse
import fcntl
import json
import os
import select
import socket
import struct
import subprocess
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
EVIOCGRAB = 0x40044590

EVENT_FMT = "llHHi"
EVENT_SIZE = struct.calcsize(EVENT_FMT)


def ior(t, nr, size):
    return (2 << 30) | (ord(t) << 8) | nr | (size << 16)


def abs_info(fd, code):
    buf = fcntl.ioctl(fd, ior("E", 0x40 + code, 24), b"\0" * 24)
    _value, minimum, maximum, _fuzz, _flat, _res = struct.unpack("iiiiii", buf)
    return minimum, maximum


def find_touchpad():
    """Return the first MT touchpad event node, preferring touchpad names."""
    try:
        blocks = open("/proc/bus/input/devices").read().split("\n\n")
    except OSError:
        return None

    best = None
    best_score = -1
    for b in blocks:
        lines = b.splitlines()
        get = lambda key: next(
            (l.split("=", 1)[1].strip() for l in lines
             if l.startswith(key)), "")
        abs_line = get("B: ABS=")
        if not abs_line:
            continue
        words = abs_line.split()
        try:
            low = int(words[-1], 16)
        except ValueError:
            continue
        if not ((low >> ABS_MT_SLOT) & 1 and
                (low >> ABS_MT_POSITION_X) & 1 and
                (low >> ABS_MT_POSITION_Y) & 1):
            continue
        handlers = get("H: Handlers=").split()
        ev = next((h for h in handlers if h.startswith("event")), None)
        if not ev:
            continue
        name = get("N: Name=").strip('"')
        try:
            props = int(get("B: PROP=").split()[-1], 16)
        except (ValueError, IndexError):
            props = 0
        score = (6 if "trackpad" in name.lower() else 0)
        score += (4 if "touchpad" in name.lower() else 0)
        score += (2 if props & 1 else 0)
        if score > best_score:
            best, best_score = "/dev/input/" + ev, score
    return best


class QMP:
    def __init__(self, path, retries=100):
        last = None
        for _ in range(retries):
            try:
                self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                self.sock.connect(path)
                break
            except OSError as e:
                last = e
                time.sleep(0.1)
        else:
            raise last or OSError("cannot connect to QMP")
        self.buf = b""
        self._read_line()  # greeting
        self.send({"execute": "qmp_capabilities"})
        self._read_line()

    def send(self, obj):
        try:
            self.sock.sendall((json.dumps(obj, separators=(",", ":")) + "\n").encode())
        except OSError as e:
            raise EOFError("QMP socket closed") from e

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


def window_focused(substr):
    if not substr:
        return True
    try:
        out = subprocess.check_output(
            ["xdotool", "getactivewindow", "getwindowname"],
            stderr=subprocess.DEVNULL, timeout=0.5)
        return substr.lower() in out.decode(errors="replace").lower()
    except Exception:
        return True  # fail open


def end_all(qmp, slots, verbose=False):
    events = []
    for slot, s in sorted(slots.items()):
        if s.get("tracking") is not None:
            events.append(mtt("end", slot, s["tracking"]))
            s["tracking"] = None
            s["pending"] = None
    if events:
        if verbose:
            print(f"qmp end-all events={len(events)}", file=sys.stderr, flush=True)
        qmp.send({"execute": "input-send-event",
                  "arguments": {"events": events}})
        qmp.drain(verbose)


def set_grab(fd, on, verbose=False):
    try:
        fcntl.ioctl(fd, EVIOCGRAB, 1 if on else 0)
        if verbose:
            print("vmm-touch: %s" % ("grab" if on else "release"),
                  file=sys.stderr, flush=True)
        return True
    except OSError as e:
        if verbose:
            print(f"vmm-touch: grab {on} failed: {e}", file=sys.stderr,
                  flush=True)
        return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--event", default=os.environ.get("VMM_TOUCH_EVENT", "auto"))
    ap.add_argument("--qmp", required=True)
    ap.add_argument("--window-name",
                    default=os.environ.get("VMM_TOUCH_WINDOW", ""))
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    event = args.event
    if not event or event == "auto":
        event = find_touchpad()
    if not event:
        print("vmm-touch: no multitouch touchpad found", file=sys.stderr)
        return 1

    try:
        fd = os.open(event, os.O_RDONLY)
    except OSError as e:
        print(f"vmm-touch: {event}: {e}", file=sys.stderr)
        return 1
    min_x, max_x = abs_info(fd, ABS_MT_POSITION_X)
    min_y, max_y = abs_info(fd, ABS_MT_POSITION_Y)
    if args.verbose:
        print(f"event={event} x={min_x}..{max_x} y={min_y}..{max_y} "
              f"window={args.window_name or '-'}",
              file=sys.stderr, flush=True)

    try:
        qmp = QMP(args.qmp)
    except OSError as e:
        print(f"vmm-touch: qmp {args.qmp}: {e}", file=sys.stderr)
        return 1
    if args.verbose:
        print(f"qmp connected {args.qmp}", file=sys.stderr, flush=True)

    slots = {}
    forwarded = set()
    current = 0
    button_left = False
    # always (default): the VM owns the touchpad while its window is focused,
    # so one contact stream drives both the guest cursor and gestures.
    # gesture keeps the old mode that grabs/forwards only for 2+ fingers;
    # 0 never grabs.
    grab_mode = os.environ.get("VMM_TOUCH_GRAB", "always")
    grabbed = False
    focused = window_focused(args.window_name)
    last_focus = time.monotonic()

    while True:
        try:
            r, _, _ = select.select([fd, qmp.sock], [], [], 0.15)
        except InterruptedError:
            continue
        if qmp.sock in r:
            try:
                qmp.drain(args.verbose)
            except EOFError:
                return 0
            r = [x for x in r if x != qmp.sock]
        if not r:
            if args.window_name and time.monotonic() - last_focus >= 0.15:
                now_focused = window_focused(args.window_name)
                last_focus = time.monotonic()
                if now_focused != focused:
                    focused = now_focused
                    if not focused and grabbed:
                        set_grab(fd, False, args.verbose)
                        grabbed = False
                    if not focused:
                        try:
                            end_all(qmp, slots, args.verbose)
                        except EOFError:
                            return 0
                        forwarded.clear()
            continue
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
                if bool(value) != button_left:
                    button_left = bool(value)
                    if focused:
                        ev = {"type": "btn",
                              "data": {"down": button_left,
                                       "button": "left"}}
                        try:
                            qmp.send({"execute": "input-send-event",
                                      "arguments": {"events": [ev]}})
                            qmp.drain(args.verbose)
                        except EOFError:
                            return 0
            elif etype == EV_SYN and code == SYN_REPORT:
                if not focused:
                    for s in slots.values():
                        s["pending"] = None
                    continue
                # The PTP is the only pointer: forward every contact while the
                # window owns the touchpad so one finger moves the guest cursor
                # and more fingers are gestures, with no second host cursor.
                active = [slot for slot, s in slots.items()
                          if s.get("tracking") is not None]
                want_grab = focused and (grab_mode in ("1", "always") or
                                         (grab_mode == "gesture" and
                                          len(active) >= 2))
                if grab_mode != "0" and want_grab != grabbed and                         (focused or not want_grab):
                    if set_grab(fd, want_grab, args.verbose):
                        grabbed = want_grab
                if grab_mode == "gesture" and len(active) < 2:
                    events = []
                    for slot in sorted(forwarded):
                        s = slots.get(slot, {})
                        if s.get("tracking") is not None:
                            events.append(mtt("end", slot, s["tracking"]))
                            s["tracking"] = None
                            s["pending"] = None
                    forwarded.clear()
                    if events:
                        try:
                            qmp.send({"execute": "input-send-event",
                                      "arguments": {"events": events}})
                            qmp.drain(args.verbose)
                        except EOFError:
                            return 0
                    continue
                events = []
                for slot, s in sorted(slots.items()):
                    if slot > 4 or s.get("tracking") is None:
                        continue
                    kind = s.get("pending") or "update"
                    if kind == "end":
                        if slot in forwarded:
                            events.append(mtt("end", slot, s["tracking"]))
                            forwarded.discard(slot)
                        s["tracking"] = None
                        s["pending"] = None
                        continue
                    if slot not in forwarded:
                        # First frame this contact is forwarded: it may have
                        # been held back while the finger count was < 2.
                        kind = "begin"
                    events.append(mtt(kind, slot, s["tracking"]))
                    forwarded.add(slot)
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
                    try:
                        qmp.send(frame)
                        qmp.drain(args.verbose)
                    except EOFError:
                        return 0


if __name__ == "__main__":
    sys.exit(main())
