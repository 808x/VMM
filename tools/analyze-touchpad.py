#!/usr/bin/env python3
"""Segment and summarize a record-touchpad.py log.

The log format is:
    <seconds> <type> <code> <value>

Outputs one line per touch segment and optionally writes each segment back out
in the same replay format, so tools/replay-touchpad can feed it to the guest.
"""

import argparse
import math
import os
import sys

ABS_MT_SLOT = 47
ABS_MT_TOUCH_MAJOR = 48
ABS_MT_TOUCH_MINOR = 49
ABS_MT_ORIENTATION = 52
ABS_MT_POSITION_X = 53
ABS_MT_POSITION_Y = 54
ABS_MT_TRACKING_ID = 57
ABS_MT_PRESSURE = 58
SYN_REPORT = 0


def read_events(path):
    evs = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            p = line.split()
            if len(p) != 4:
                continue
            try:
                t = float(p[0]); typ = int(p[1]); code = int(p[2]); val = int(p[3])
            except ValueError:
                continue
            evs.append((t, typ, code, val))
    return evs


def frames(evs):
    """Yield (time, {slot: dict}, raw_events_since_last_syn).

    evdev only emits ABS_MT_TRACKING_ID when a contact starts or ends; the
    position updates for the other contacts arrive without a new tracking ID.
    Keep per-slot state across SYN_REPORT boundaries.
    """
    slots = {}
    slot = 0
    raw = []
    for t, typ, code, val in evs:
        raw.append((t, typ, code, val))
        if typ == 3:
            if code == ABS_MT_SLOT:
                slot = val
            else:
                s = slots.setdefault(slot, {"slot": slot, "id": None,
                                            "x": None, "y": None,
                                            "pressure": 0, "major": 0,
                                            "minor": 0, "orientation": 0})
                if code == ABS_MT_TRACKING_ID:
                    if val < 0:
                        s["id"] = None
                    else:
                        s["id"] = val
                elif code == ABS_MT_POSITION_X:
                    s["x"] = val
                elif code == ABS_MT_POSITION_Y:
                    s["y"] = val
                elif code == ABS_MT_PRESSURE:
                    s["pressure"] = val
                elif code == ABS_MT_TOUCH_MAJOR:
                    s["major"] = val
                elif code == ABS_MT_TOUCH_MINOR:
                    s["minor"] = val
                elif code == ABS_MT_ORIENTATION:
                    s["orientation"] = val
        elif typ == 1:
            # BTN_TOUCH / BTN_TOOL_FINGER are useful only as flags; the
            # contact list is authoritative.
            pass
        elif typ == 0 and code == SYN_REPORT:
            active = {k: dict(v) for k, v in slots.items()
                      if v["id"] is not None and v["id"] >= 0 and
                      v["x"] is not None and v["y"] is not None}
            yield t, active, raw
            raw = []


def segment(frames_list, gap=0.35):
    segs = []
    cur = []
    last_active = None
    for t, active, raw in frames_list:
        if active:
            if last_active is not None and t - last_active > gap:
                if cur:
                    segs.append(cur)
                cur = []
            cur.append((t, active))
            last_active = t
        else:
            if cur and last_active is not None and t - last_active > gap:
                segs.append(cur)
                cur = []
    if cur:
        segs.append(cur)
    return segs


def contact_summary(seg):
    """Return list of contact dicts with start/end position and travelled mm."""
    tracks = {}
    for t, active in seg:
        for slot, s in active.items():
            cid = s["id"]
            tr = tracks.setdefault(cid, {
                "id": cid, "slot": slot, "start": t, "end": t,
                "x0": s["x"], "y0": s["y"], "x1": s["x"], "y1": s["y"],
                "n": 0, "dist": 0.0, "last": (s["x"], s["y"]),
            })
            tr["end"] = t
            tr["n"] += 1
            tr["x1"], tr["y1"] = s["x"], s["y"]
            lx, ly = tr["last"]
            if lx is not None and s["x"] is not None:
                tr["dist"] += math.hypot(s["x"] - lx, s["y"] - ly)
            tr["last"] = (s["x"], s["y"])
    return tracks


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("log")
    ap.add_argument("-o", "--outdir", default=None,
                    help="write per-segment replay logs here")
    ap.add_argument("--gap", type=float, default=0.35,
                    help="seconds of no contact that ends a segment")
    ap.add_argument("--min-frames", type=int, default=3)
    args = ap.parse_args()

    evs = read_events(args.log)
    fl = list(frames(evs))
    segs = segment(fl, args.gap)
    print(f"{len(evs)} events, {len(fl)} frames, {len(segs)} segments")
    for i, seg in enumerate(segs):
        if len(seg) < args.min_frames:
            continue
        t0 = seg[0][0]
        t1 = seg[-1][0]
        maxc = max(len(a) for _, a in seg)
        tracks = contact_summary(seg)
        print(f"\nsegment {i}: {t0:.2f}..{t1:.2f}s "
              f"({t1 - t0:.2f}s), max contacts={maxc}")
        for cid, tr in sorted(tracks.items()):
            dur = tr["end"] - tr["start"]
            dx = (tr["x1"] or 0) - (tr["x0"] or 0)
            dy = (tr["y1"] or 0) - (tr["y0"] or 0)
            moved = math.hypot(dx, dy)
            print(f"  id {cid:>6} slot {tr['slot']}: {dur:.2f}s, "
                  f"{tr['n']:>4} frames, start=({tr['x0']},{tr['y0']}) "
                  f"end=({tr['x1']},{tr['y1']}) d=({dx},{dy}) "
                  f"path={tr['dist']:.0f}px net={moved:.0f}px")
        if args.outdir:
            os.makedirs(args.outdir, exist_ok=True)
            lo = max(0.0, t0 - 0.10)
            hi = t1 + 0.10
            fn = os.path.join(args.outdir, f"seg-{i:02d}.log")
            with open(fn, "w") as f:
                f.write(f"# segment {i}: {t0:.3f}..{t1:.3f}\n")
                # replay-touchpad expects times relative to segment start
                for t, typ, code, val in evs:
                    if lo <= t <= hi:
                        f.write(f"{t - lo:.6f} {typ} {code} {val}\n")
            print(f"  wrote {fn}")


if __name__ == "__main__":
    main()
