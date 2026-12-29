#!/usr/bin/env python3
"""PMT telemetry from S0ixStandby's -s0ixpmtdump: show, save, compare.

  pmt-diff.py                  counters that moved during the last Deep Idle sleep
  pmt-diff.py --save NAME      save the last sleep as NAME (e.g. pc10, pc8)
  pmt-diff.py A B              compare two saved sleeps (names or .json paths)
  pmt-diff.py --list           saved sleeps

Saved sleeps live in ~/Library/Application Support/S0ixStandby/pmt/, the same
folder and format as the app's PMT view, so either side can compare them.

The counters are 64-bit. A counter "moved" if its value at wake differs from
its value at the sleep action. A comparison lists counters that moved in one
sleep and not the other first, then counters whose rate (per TSC tick of the
sleep) differs by more than 4x. Offsets are byte offsets in the region; Intel
describes them per GUID in github.com/intel/Intel-PMT.
"""
import base64
import json
import os
import plistlib
import subprocess
import sys
import time

DIR = os.path.expanduser("~/Library/Application Support/S0ixStandby/pmt")
MASK = (1 << 64) - 1


def kext():
    try:
        out = subprocess.run(["/usr/sbin/ioreg", "-a", "-rc", "S0ixStandby", "-d1"],
                             capture_output=True, timeout=30).stdout
        lst = plistlib.loads(out) if out else []
    except Exception:
        return {}
    return lst[0] if lst else {}


def current():
    p = kext()
    regions = []
    for r in p.get("PMT last sleep data", []) or []:
        regions.append({"guid": int(r.get("GUID", 0)), "size": int(r.get("Size", 0)),
                        "sleep": base64.b64encode(bytes(r.get("At sleep", b""))).decode(),
                        "wake": base64.b64encode(bytes(r.get("At wake", b""))).decode()})
    cs = p.get("Last C-state percent", {}) or {}
    return {"name": "last sleep", "saved": time.strftime("%Y-%m-%d %H:%M:%S"),
            "pc10": int(cs.get("PC10", -1)), "pc8": int(cs.get("PC8", -1)),
            "slp_s0_us": int(p.get("Last residency us", 0) or 0),
            "tsc_ticks": int(p.get("Last TSC ticks", 0) or 0),
            "status": p.get("PMT telemetry", ""), "summary": p.get("PMT last sleep", ""),
            "regions": regions}


def qwords(b64):
    b = base64.b64decode(b64)
    return [int.from_bytes(b[i:i + 8], "little") for i in range(0, len(b) - 7, 8)]


def deltas(region):
    s, w = qwords(region["sleep"]), qwords(region["wake"])
    return [(w[i] - s[i]) & MASK for i in range(min(len(s), len(w)))], s, w


def label(snap):
    return (f'{snap.get("name")}: PC10 {snap.get("pc10")} %, PC8 {snap.get("pc8")} %, '
            f'SLP_S0 {snap.get("slp_s0_us", 0) / 1e6:.1f} s, saved {snap.get("saved")}')


def show(snap, top=25):
    if not snap["regions"]:
        print("No PMT data yet: -s0ixpmtdump not set, no telemetry found, or no Deep Idle sleep since boot.")
        if snap.get("status"):
            print("  " + snap["status"])
        return
    print(label(snap))
    for r in snap["regions"]:
        d, s, w = deltas(r)
        moved = [(i, d[i]) for i in range(len(d)) if d[i]]
        print(f'  GUID 0x{r["guid"]:08x} ({r["size"]} bytes): {len(moved)} of {len(d)} counters moved')
        for i, v in sorted(moved, key=lambda x: -x[1])[:top]:
            print(f"    +0x{i * 8:04x}  {s[i]:#018x} -> {w[i]:#018x}  delta {v}")


def load(arg):
    path = arg if arg.endswith(".json") else os.path.join(DIR, arg + ".json")
    with open(path) as f:
        return json.load(f)


def compare(a, b, top=40):
    print("A = " + label(a))
    print("B = " + label(b))
    ta, tb = max(a.get("tsc_ticks", 0), 1), max(b.get("tsc_ticks", 0), 1)
    rb = {r["guid"]: r for r in b["regions"]}
    for ra in a["regions"]:
        g = ra["guid"]
        if g not in rb:
            print(f"  GUID 0x{g:08x}: only in A")
            continue
        da, _, _ = deltas(ra)
        db, _, _ = deltas(rb[g])
        rows = []
        for i in range(min(len(da), len(db))):
            x, y = da[i], db[i]
            if x == y:
                continue
            if (x == 0) != (y == 0):
                rows.append((0, -(x + y), i, x, y, "moved in one only"))
                continue
            fx, fy = x / ta, y / tb
            ratio = max(fx, fy) / max(min(fx, fy), 1e-30)
            if ratio > 4:
                rows.append((1, -ratio, i, x, y, f"rate x{ratio:.1f}"))
        rows.sort()
        print(f'  GUID 0x{g:08x}: {len(rows)} counters differ')
        for _, _, i, x, y, why in rows[:top]:
            print(f"    +0x{i * 8:04x}  A delta {x:<20} B delta {y:<20} {why}")
        if len(rows) > top:
            print(f"    … {len(rows) - top} more")


def main(argv):
    if len(argv) >= 2 and argv[0] == "--save":
        snap = current()
        if not snap["regions"]:
            show(snap)
            return 1
        snap["name"] = argv[1]
        os.makedirs(DIR, exist_ok=True)
        path = os.path.join(DIR, argv[1] + ".json")
        with open(path, "w") as f:
            json.dump(snap, f)
        print(f"saved {label(snap)}\n  {path}")
        return 0
    if argv[:1] == ["--list"]:
        if os.path.isdir(DIR):
            for n in sorted(os.listdir(DIR)):
                if n.endswith(".json"):
                    try:
                        print(label(load(os.path.join(DIR, n))))
                    except Exception as e:
                        print(f"{n}: unreadable ({e})")
        return 0
    if len(argv) == 2 and argv[0] == "--top":
        show(current(), int(argv[1]))
        return 0
    if len(argv) == 2:
        compare(load(argv[0]), load(argv[1]))
        return 0
    show(current())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
