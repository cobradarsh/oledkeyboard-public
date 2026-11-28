"""Pick an iOS simulator runtime + iPhone device type.

usage: pick_sim.py <preferred iOS version, e.g. 17.0>
prints: <runtime id>|<device type id>|<human label>
"""
import json
import subprocess
import sys

want = sys.argv[1] if len(sys.argv) > 1 else ""
data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "runtimes", "-j"]))
rts = [r for r in data.get("runtimes", [])
       if r.get("isAvailable", True) and "SimRuntime.iOS" in r.get("identifier", "")]
if not rts:
    sys.exit("no iOS simulator runtimes installed")


def ver(r):
    return tuple(int(x) for x in r.get("version", "0").split(".") if x.isdigit())


exact = [r for r in rts if want and r.get("version", "").startswith(want)]
newer = sorted([r for r in rts if ver(r) >= (16,)], key=ver)
rt = (exact or newer or sorted(rts, key=ver))[0]

types = rt.get("supportedDeviceTypes") or json.loads(
    subprocess.check_output(["xcrun", "simctl", "list", "devicetypes", "-j"]))["devicetypes"]
phones = [t for t in types if t.get("productFamily") == "iPhone" or "iPhone" in t.get("name", "")]


def rank(t):
    n = t.get("name", "")
    for i, p in enumerate(["iPhone 14 Pro Max", "iPhone 15 Pro Max", "iPhone 16 Pro Max", "Pro Max", "Pro", "iPhone"]):
        if p in n:
            return i
    return 99


dt = sorted(phones, key=rank)[0]
print("%s|%s|iOS %s on %s" % (rt["identifier"], dt["identifier"], rt.get("version"), dt.get("name")))
