"""Nightly RAM gate (Maintenance rule of 22/12 20:15Z, applied by the lane).

  python gate_ram_check.py [day=AAAAMMJJ] [floor_gb=25] [start=00:30] [end=02:00]

Reads D:\\maint-blackbox\\snapshot-<day>.csv (LOCAL time, one reading every 2 min, written by
Maintenance) and prints the minimum of ``ram_free_gb`` inside the window, the time of that
minimum, the last reading and a GO / HOLD verdict.

Exit codes
  0  GO   : minimum >= floor
  1  HOLD : minimum < floor
  2  no measurement : file absent, no reading in the window, bad argument
  3  stale : the last reading of TODAY's file is older than 10 min (the series stopped, or
             the probe is blind) - nothing is concluded, same decision as HOLD

It decides nothing: disabling the task and posting the dry-run belong to the lane.
The staleness check applies to the current day only (a past night is replayed, not judged live).
``GATE_RAM_NOW=YYYY-MM-DDTHH:MM:SS`` fixes "now" (local time) for a replay / a test.

Proven by execution 22/12 20:24:43Z: window 20:30 -> 21:13 local, 22 readings,
minimum 9.07 GB at 2026-12-22T21:09:29, HOLD, exit 1.
"""
import csv
import datetime
import io
import os
import sys

BB = os.environ.get("MAINT_BLACKBOX_DIR", r"D:\maint-blackbox")
STALE_MIN = 10


def day_args(arg):
    """AAAAMMJJ or AAAAMMJJ-AAAAMMJJ (inclusive) -> list of days."""
    out = []
    for part in arg.split("-"):
        datetime.datetime.strptime(part, "%Y%m%d")
        out.append(part)
    if len(out) == 1:
        return out
    a, b = (datetime.datetime.strptime(p, "%Y%m%d") for p in out)
    return [(a + datetime.timedelta(days=i)).strftime("%Y%m%d") for i in range((b - a).days + 1)]


def main(argv):
    today = datetime.datetime.now().strftime("%Y%m%d")
    day, floor, start, end = today, 25.0, "00:30", "02:00"
    try:
        if len(argv) > 1:
            day = day_args(argv[1])[0]
        if len(argv) > 2:
            floor = float(argv[2])
        if len(argv) > 3:
            start = argv[3]
        if len(argv) > 4:
            end = argv[4]
        for hhmm in (start, end):
            datetime.datetime.strptime(hhmm, "%H:%M")
    except ValueError:
        print("ARGUMENT INVALIDE : %s" % " ".join(argv[1:]))
        print(__doc__.strip().splitlines()[2].strip())
        return 2

    p = os.path.join(BB, "snapshot-%s.csv" % day)
    if not os.path.exists(p):
        print("FICHIER ABSENT : %s - aucune conclusion, la porte reste HOLD" % p)
        return 2
    rows, last_ts = [], None
    with io.open(p, encoding="utf-8-sig", newline="") as f:
        for r in csv.DictReader(f):
            ts = r.get("ts", "")
            try:
                val = float(r["ram_free_gb"])
            except (KeyError, TypeError, ValueError):
                continue
            last_ts = ts
            if start <= ts[11:16] <= end:
                rows.append((ts, val))
    if not rows:
        print("AUCUN releve entre %s et %s locales dans %s - porte HOLD (mesure muette)" % (start, end, p))
        return 2
    if last_ts:
        try:
            now_s = os.environ.get("GATE_RAM_NOW") or datetime.datetime.now().strftime("%Y-%m-%dT%H:%M:%S")
            lag = (datetime.datetime.strptime(now_s, "%Y-%m-%dT%H:%M:%S")
                   - datetime.datetime.strptime(last_ts[:19], "%Y-%m-%dT%H:%M:%S")).total_seconds() / 60.0
            print("boite noire: dernier releve %s (%.0f min avant l'heure de controle)" % (last_ts, lag))
            if day == today and lag > STALE_MIN:
                print("SERIE EN RETARD (> %d min) : mesure partielle ou sonde aveugle - aucune conclusion" % STALE_MIN)
                return 3
        except ValueError:
            pass
    lo = min(rows, key=lambda r: r[1])
    print("fichier    : %s" % p)
    print("fenetre    : %s -> %s locales, %d releves (dernier %s)" % (start, end, len(rows), rows[-1][0]))
    print("minimum    : %.2f Go a %s" % (lo[1], lo[0]))
    print("derniere   : %.2f Go" % rows[-1][1])
    print("seuil      : %.1f Go" % floor)
    print("VERDICT    : %s" % ("GO (>= seuil)" if lo[1] >= floor else "HOLD (< seuil)"))
    return 0 if lo[1] >= floor else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
