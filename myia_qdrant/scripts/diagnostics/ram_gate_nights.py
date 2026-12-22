"""Read-only: Windows free RAM (Maintenance blackbox) over the nightly windows, crossed with each
night's outcome read from the lane's backup logs.  Both sides are LOCAL time (CSV local, backup
logs local with an explicit offset).

  python ram_gate_nights.py AAAAMMJJ [AAAAMMJJ ...]      (or a range AAAAMMJJ-AAAAMMJJ)

For each night: minimum and maximum of ram_free_gb in the preset windows (what is available
before the 02:17 start, and during the build), then the key lines of the backup log
(Backup start / Snapshot created / FATAL / REUSE / UPLOAD_DONE / Backup done ...).
Writes nothing.  Produced the table of docs/operations/gate_nightly_ram_20261222.md.
"""
import csv
import datetime
import io
import os
import re
import sys

BB = os.environ.get("MAINT_BLACKBOX_DIR", r"D:\maint-blackbox")
LOGS = os.environ.get("SNAPSHOT_LOG_DIR", r"D:\qdrant\myia_qdrant\backups\snapshot-logs")
WIN = [(0, 30, 2, 0, "00:30-02:00"), (0, 30, 2, 15, "00:30-02:15"),
       (0, 30, 1, 7, "00:30-01:07"), (2, 15, 9, 0, "02:15-09:00 (build+debut envoi)")]
KEY = re.compile(r"Backup start|Snapshot created|snapshot created|UPLOAD_DONE|Backup done|FATAL|REUSE|SKIPPED|"
                 r"SIZE|size|octets|bytes|GUARD|TEMP-GUARD|OFFSITE|orphan", re.I)


def day_args(argv):
    """AAAAMMJJ args and AAAAMMJJ-AAAAMMJJ ranges -> ordered unique list of days."""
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


def hm(ts):
    return int(ts[11:13]), int(ts[14:16])


def inwin(ts, w):
    h, m = hm(ts)
    t = h * 60 + m
    return w[0] * 60 + w[1] <= t <= w[2] * 60 + w[3]


def load(day):
    p = os.path.join(BB, "snapshot-%s.csv" % day)
    if not os.path.exists(p):
        return None
    rows = []
    with io.open(p, encoding="utf-8-sig", errors="replace", newline="") as f:
        for r in csv.DictReader(f):
            try:
                rows.append((r["ts"], float(r["ram_free_gb"]), r.get("top5_procs_gb", "")))
            except (TypeError, ValueError, KeyError):
                continue
    return rows


def night_logs(day):
    p = os.path.join(LOGS, "snapshot-backup-%s.log" % day)
    if not os.path.exists(p):
        return None
    out = []
    with io.open(p, encoding="utf-8", errors="replace") as f:
        for line in f:
            if KEY.search(line):
                out.append(line.rstrip()[:170])
    return out


def main(argv):
    if len(argv) < 2:
        print(__doc__.strip().splitlines()[4].strip())
        return 2
    days = day_args(argv[1:])
    for day in days:
        rows = load(day)
        print("=== %s : %d releves" % (day, len(rows or [])))
        if not rows:
            print("   (pas de fichier)")
            continue
        print("   premier %s  dernier %s" % (rows[0][0], rows[-1][0]))
        for w in WIN:
            sel = [r for r in rows if inwin(r[0], w)]
            if not sel:
                print("   %-32s aucun releve" % w[4])
                continue
            lo = min(sel, key=lambda r: r[1])
            hi = max(sel, key=lambda r: r[1])
            print("   %-32s n=%4d  min=%6.2f a %s  max=%6.2f" % (w[4], len(sel), lo[1], lo[0][11:19], hi[1]))
        lg = night_logs(day)
        if lg is None:
            print("   journal de sauvegarde : ABSENT")
        else:
            print("   journal de sauvegarde : %d lignes cles" % len(lg))
            for line in lg[:14]:
                print("      " + line)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
