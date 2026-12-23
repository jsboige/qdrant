"""Windows free RAM and WSL VM (vmmemWSL) per hour, during the build window (01h-09h LOCAL).
Source: D:\\maint-blackbox\\snapshot-AAAAMMJJ.csv (LOCAL time, one reading / 2 min). Read-only.

  python ram_vm_hourly.py AAAAMMJJ [AAAAMMJJ ...]      (or a range AAAAMMJJ-AAAAMMJJ)

Per night and per local hour: free RAM min/mean, vmmemWSL min/max, Memory Compression max, n.
Shows what the machine looked like WHILE the nightly built - the table of
docs/operations/gate_nightly_ram_20261222.md uses it for 17 -> 22/12.
"""
import csv
import datetime
import io
import os
import re
import sys

BB = os.environ.get("MAINT_BLACKBOX_DIR", r"D:\maint-blackbox")


def day_args(argv):
    out = []
    for part in argv:
        a, _, b = part.partition("-")
        d0 = datetime.datetime.strptime(a, "%Y%m%d")
        d1 = datetime.datetime.strptime(b, "%Y%m%d") if b else d0
        i = 0
        while d0 + datetime.timedelta(days=i) <= d1:
            out.append((d0 + datetime.timedelta(days=i)).strftime("%Y%m%d"))
            i += 1
    return list(dict.fromkeys(out))


def main(argv):
    if len(argv) < 2:
        print(__doc__.strip().splitlines()[3].strip())
        return 2
    for day in day_args(argv[1:]):
        p = os.path.join(BB, "snapshot-%s.csv" % day)
        if not os.path.exists(p):
            continue
        by = {}
        with io.open(p, encoding="utf-8-sig", newline="") as f:
            for r in csv.DictReader(f):
                ts = r.get("ts", "")
                hh = ts[11:13]
                if not ("01" <= hh <= "09"):
                    continue
                try:
                    free = float(r["ram_free_gb"])
                except (TypeError, ValueError):
                    continue
                m = re.search(r"vmmemWSL:([\d.]+)", r.get("top5_procs_gb", ""))
                vm = float(m.group(1)) if m else None
                mc = re.search(r"Memory Compression:([\d.]+)", r.get("top5_procs_gb", ""))
                by.setdefault(hh, []).append((free, vm, float(mc.group(1)) if mc else None, ts))
        print("nuit du %s (heures locales) : heure  RAMlibre min/moy  vmmemWSL min/max  MemCompression max" % day)
        for hh in sorted(by):
            v = by[hh]
            frees = [x[0] for x in v]
            vms = [x[1] for x in v if x[1] is not None]
            mcs = [x[2] for x in v if x[2] is not None]
            print("  %sh  libre min %6.2f  moy %6.2f | VM min %6.1f max %6.1f | MC max %5.1f | n=%d"
                  % (hh, min(frees), sum(frees) / len(frees),
                     min(vms) if vms else float("nan"), max(vms) if vms else float("nan"),
                     max(mcs) if mcs else float("nan"), len(v)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
