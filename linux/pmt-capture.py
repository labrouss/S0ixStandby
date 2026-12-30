#!/usr/bin/env python3
"""PMT telemetry across one Linux s2idle sleep, saved in the format of
S0ixStandby's macOS pmt-diff.py, so a Linux sleep can be compared with
macOS ones (counters that Linux keeps quiet where macOS doesn't).

  sudo nohup python3 pmt-capture.py NAME [SECONDS] &     (SSH drops during the sleep)

Writes NAME.json next to the script (or in $PMT_OUT): copy it to
~/Library/Application Support/S0ixStandby/pmt/ on the Mac, then
  python3 macos/pmt-diff.py pc10 NAME

Needs the intel_pmt_telemetry driver (/sys/class/intel_pmt/telem*) and
debugfs for the SLP_S0 residency and package C-states.
"""
import base64
import glob
import json
import os
import re
import subprocess
import sys
import time

name = sys.argv[1] if len(sys.argv) > 1 else "linux"
secs = int(sys.argv[2]) if len(sys.argv) > 2 else 240
out_dir = os.environ.get("PMT_OUT", os.path.dirname(os.path.abspath(__file__)))
DBG = "/sys/kernel/debug/pmc_core"


def telems():
    res = []
    for d in sorted(glob.glob("/sys/class/intel_pmt/telem*")):
        try:
            guid = int(open(d + "/guid").read().strip(), 16)
            size = int(open(d + "/size").read().strip())
            res.append((d, guid, size))
        except OSError:
            pass
    return res


def read(d, size):
    with open(d + "/telem", "rb") as f:
        return f.read(size)


def slp_s0():
    try:
        return int(open(DBG + "/slp_s0_residency_usec").read().strip())
    except (OSError, ValueError):
        return 0


def pkg_cstates():
    vals = {}
    try:
        for line in open(DBG + "/package_cstate_show"):
            m = re.match(r"\s*Package C(\d+)\s*:\s*(\d+)", line)
            if m:
                vals[int(m.group(1))] = int(m.group(2))
    except OSError:
        pass
    return vals


def tsc_hz():
    # Package residency MSRs count at the TSC rate: the nominal frequency
    # in the CPU name ("@ 3.00GHz"), overridable with TSC_HZ.
    if os.environ.get("TSC_HZ"):
        return float(os.environ["TSC_HZ"])
    m = re.search(r"@\s*([0-9.]+)\s*GHz", open("/proc/cpuinfo").read())
    return float(m.group(1)) * 1e9 if m else 3e9


t = telems()
if not t:
    sys.exit("no /sys/class/intel_pmt/telem*: load intel_pmt_telemetry (modprobe pmt_telemetry)")
before = [read(d, s) for d, _, s in t]
s0a, ca, t0 = slp_s0(), pkg_cstates(), time.time()
subprocess.run(["rtcwake", "-m", "freeze", "-s", str(secs)], check=False)
time.sleep(3)
after = [read(d, s) for d, _, s in t]
s0b, cb, t1 = slp_s0(), pkg_cstates(), time.time()

ticks = (t1 - t0) * tsc_hz()
pct = lambda c: int(round(100 * (cb.get(c, 0) - ca.get(c, 0)) / ticks)) if ticks else -1
snap = {"name": name, "saved": time.strftime("%Y-%m-%d %H:%M:%S") + " (Linux)",
        "pc10": pct(10), "pc8": pct(8), "slp_s0_us": s0b - s0a, "tsc_ticks": int(ticks),
        "status": "Linux " + ", ".join(f"{os.path.basename(d)} GUID 0x{g:08x} {s} bytes" for d, g, s in t),
        "summary": "", "regions": []}
for (d, g, s), a, b in zip(t, before, after):
    snap["regions"].append({"guid": g, "size": s, "sleep": base64.b64encode(a).decode(),
                            "wake": base64.b64encode(b).decode()})
path = os.path.join(out_dir, name + ".json")
with open(path, "w") as f:
    json.dump(snap, f)
print(f"{path}: PC10 {snap['pc10']} %, PC8 {snap['pc8']} %, SLP_S0 {snap['slp_s0_us'] / 1e6:.1f} s; "
      f"{len(t)} region(s): {snap['status']}")
