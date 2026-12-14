#!/usr/bin/env python3
"""Replay a recorded evdev log into the running macOS VM.

Creates the VMM Replay Touchpad uinput device, hotplugs a usb-trackpad that
reads from it, waits for the replay, then restores the physical evdev device.

Run as root (for /dev/uinput); virsh is invoked as the invoking user
(SUDO_USER when run through sudo) so it talks to qemu:///session.
"""

import argparse
import os
import pwd
import subprocess
import sys
import tempfile
import time

USER = (os.environ.get("VMM_VIRSH_USER") or os.environ.get("SUDO_USER")
        or os.environ.get("USER") or "root")
UID = pwd.getpwnam(USER).pw_uid
PHYS = os.environ.get("VMM_TOUCH_DEVICE", "/dev/input/event4")
TOOL = os.environ.get(
    "VMM_REPLAY_TOOL",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "replay-touchpad"),
)


def virsh_qmp(domain, obj):
    import json
    cmd = ["runuser", "-u", USER, "--",
           "env", f"XDG_RUNTIME_DIR=/run/user/{UID}",
           "virsh", "-c", "qemu:///session",
           "qemu-monitor-command", domain, json.dumps(obj)]
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        raise RuntimeError(f"virsh qemu-monitor-command failed: {p.stderr.strip()}")
    return p.stdout


def qmp(domain, obj):
    return virsh_qmp(domain, obj)


def device_del(domain, ident="trackpad"):
    return qmp(domain, {"execute": "device_del", "arguments": {"id": ident}})


def device_add(domain, bus, evdev, ident="trackpad"):
    return qmp(domain, {"execute": "device_add", "arguments": {
        "driver": "usb-trackpad", "id": ident, "bus": bus,
        "model": "apple", "evdev": evdev,
    }})


def delay_log(src, delay, dst):
    with open(src) as f, open(dst, "w") as o:
        for line in f:
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                o.write(line + "\n")
                continue
            p = line.split()
            if len(p) != 4:
                continue
            try:
                t = float(p[0]) + delay
            except ValueError:
                continue
            o.write(f"{t:.6f} {p[1]} {p[2]} {p[3]}\n")


def main():
    global USER, UID
    ap = argparse.ArgumentParser()
    ap.add_argument("log")
    ap.add_argument("--domain", default="macOS")
    ap.add_argument("--user", default=USER,
                    help="user owning the session libvirt instance")
    ap.add_argument("--delay", type=float, default=12.0,
                    help="seconds before the first replayed event")
    ap.add_argument("--restore", default=PHYS)
    ap.add_argument("--bus", default="xhci.0")
    ap.add_argument("--speed", default="1.0")
    args = ap.parse_args()

    USER = args.user
    UID = pwd.getpwnam(USER).pw_uid

    if os.geteuid() != 0:
        sys.exit("run as root for /dev/uinput")

    tmp = tempfile.NamedTemporaryFile(prefix="vmm-delayed-", suffix=".log",
                                      delete=False)
    tmp.close()
    delay_log(args.log, args.delay, tmp.name)

    proc = subprocess.Popen([TOOL, tmp.name, args.speed],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True)
    node = proc.stdout.readline().strip()
    if not node.startswith("/dev/input/event"):
        proc.kill()
        sys.exit(f"replay did not report an event node: {node!r}")

    print(f"replay pad: {node}; hotplugging {args.domain}", flush=True)
    try:
        device_del(args.domain)
        time.sleep(1.5)
        device_add(args.domain, args.bus, node)
        proc.wait()
    finally:
        print("restoring physical trackpad", flush=True)
        try:
            device_del(args.domain)
            time.sleep(1.5)
            device_add(args.domain, args.bus, args.restore)
        except Exception as e:
            print(f"restore failed: {e}", file=sys.stderr)
        os.unlink(tmp.name)


if __name__ == "__main__":
    main()
