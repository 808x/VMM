#!/usr/bin/env python3
"""Record raw evdev events from the host touchpad in replay-touchpad format.

The output is the simple text form consumed by tools/replay-touchpad.c:

    <seconds-since-start> <type> <code> <value>

Comment lines start with '#'.  The recorder can read the device while QEMU is
running because the usb-trackpad 'grab' property defaults to false.
"""

import argparse
import os
import select
import struct
import sys
import time

EVENT = struct.Struct("llHHi")  # struct input_event on 64-bit Linux

NAMES = {
    0: "SYN",
    1: "KEY",
    2: "REL",
    3: "ABS",
    4: "MSC",
}

CODES = {
    (0, 0): "SYN_REPORT",
    (1, 272): "BTN_LEFT",
    (1, 325): "BTN_TOOL_FINGER",
    (1, 330): "BTN_TOUCH",
    (1, 333): "BTN_TOOL_DOUBLETAP",
    (1, 334): "BTN_TOOL_TRIPLETAP",
    (1, 335): "BTN_TOOL_QUADTAP",
    (3, 47): "ABS_MT_SLOT",
    (3, 48): "ABS_MT_TOUCH_MAJOR",
    (3, 49): "ABS_MT_TOUCH_MINOR",
    (3, 52): "ABS_MT_ORIENTATION",
    (3, 53): "ABS_MT_POSITION_X",
    (3, 54): "ABS_MT_POSITION_Y",
    (3, 57): "ABS_MT_TRACKING_ID",
    (3, 58): "ABS_MT_PRESSURE",
    (3, 59): "ABS_MT_DISTANCE",
    (4, 4): "MSC_SCAN",
}


def event_name(t, c):
    return CODES.get((t, c), f"{NAMES.get(t, t)}_{c}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-d", "--duration", type=float, default=30.0,
                    help="seconds to record (default: 30)")
    ap.add_argument("-l", "--label", default="gesture",
                    help="label written in the header")
    ap.add_argument("-o", "--output", default=None,
                    help="output file (default: stdout)")
    ap.add_argument("-D", "--device", default="/dev/input/event4",
                    help="evdev node (default: /dev/input/event4)")
    ap.add_argument("--raw", action="store_true",
                    help="also write comment lines with event names")
    args = ap.parse_args()

    try:
        fd = os.open(args.device, os.O_RDONLY | os.O_NONBLOCK)
    except OSError as e:
        sys.exit(f"open {args.device}: {e}")

    out = sys.stdout
    if args.output:
        out = open(args.output, "w", buffering=1)

    # Drain anything already queued so the trace starts with a clean edge.
    while True:
        try:
            if not os.read(fd, EVENT.size):
                break
        except BlockingIOError:
            break

    start = time.monotonic()
    deadline = start + args.duration
    first = None
    count = 0

    out.write(f"# {args.label}: {args.device}, duration {args.duration}s\n")
    out.write("# columns: seconds type code value\n")
    if args.raw:
        out.write("# events:\n")

    try:
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                break
            r, _, _ = select.select([fd], [], [], min(left, 0.25))
            if not r:
                continue
            try:
                data = os.read(fd, EVENT.size * 64)
            except BlockingIOError:
                continue
            for off in range(0, len(data) - EVENT.size + 1, EVENT.size):
                sec, usec, typ, code, value = EVENT.unpack_from(data, off)
                ts = sec + usec / 1_000_000.0
                if first is None:
                    first = ts
                rel = ts - first
                out.write(f"{rel:.6f} {typ} {code} {value}\n")
                if args.raw:
                    out.write(f"#   {event_name(typ, code)} = {value}\n")
                count += 1
                if typ == 0 and code == 0:
                    # One SYN_REPORT marks one completed raw frame.
                    pass
    except KeyboardInterrupt:
        out.write("# interrupted\n")
    finally:
        os.close(fd)
        if out is not sys.stdout:
            out.close()
        print(f"recorded {count} events -> {args.output or 'stdout'}",
              file=sys.stderr)


if __name__ == "__main__":
    main()
