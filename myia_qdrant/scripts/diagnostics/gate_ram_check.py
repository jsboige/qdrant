"""Nightly RAM gate (Maintenance rule of 22/12 20:15Z, applied by the lane).

  python gate_ram_check.py [day=AAAAMMJJ] [floor_gb=25] [start=00:30] [end=02:00] [--fallback]

Reads D:\\maint-blackbox\\snapshot-<day>.csv (LOCAL time, one reading every 2 min, written by
Maintenance) and prints the minimum of ``ram_free_gb`` inside the window, the time of that
minimum, the last reading and a GO / HOLD verdict.

With ``--fallback`` (agreed with Maintenance on 22/12, for the night 23 -> 24/12): when the
blackbox gives NO MEASUREMENT (file absent, no reading in the window) or a STALE series, a second
independent series is read instead: C:\\ProgramData\\maint-scripts\\logs\\commit-pressure\\
commit-<day>.csv (one reading every 5 min, ``ts_utc`` in UTC, column ``avail_gb``; the file is
named after the LOCAL day and its rows straddle two UTC dates - the reader converts each row to
local time and keeps the local date of <day>). The 5-minute sampling misses brief troughs: on the
9 nights where both series exist (14 -> 22/12) the commit minimum over 00:30 -> 01:07 is
+0.15 to +1.84 Go ABOVE the blackbox one (mean +0.2), same quantity otherwise.
Without ``--fallback`` the secondary series is never read (the rule of the night 22 -> 23/12 is
the blackbox alone).

Exit codes
  0  GO   : blackbox minimum >= floor
  1  HOLD : blackbox minimum < floor
  2  no measurement : file absent, no reading in the window, bad argument (no reading on the
             fallback either when --fallback was given)
  3  stale : the last reading of TODAY's file is older than 10 min (the series stopped, or
             the probe is blind) - nothing is concluded, same decision as HOLD (on --fallback:
             both series stale)
  4  GO   : --fallback only, decided on the commit-pressure series (blackbox unusable)
  5  HOLD : --fallback only, decided on the commit-pressure series (blackbox unusable)

It decides nothing: disabling the task and posting the dry-run belong to the lane.
The staleness check applies to the current day only (a past night is replayed, not judged live).
``GATE_RAM_NOW=YYYY-MM-DDTHH:MM:SS`` fixes "now" (local time) for a replay / a test;
``MAINT_BLACKBOX_DIR`` / ``MAINT_COMMIT_PRESSURE_DIR`` override the two source directories.

Proven by execution 22/12 20:32Z (primary paths): window 20:30 -> 21:13 local, 22 readings,
minimum 9.07 GB at 2026-12-22T21:09:29, HOLD, exit 1; stale -> 3; 18/12 -> GO 25.82, 0;
21/12 -> HOLD 22.93, 1. Fallback paths proven 22/12 21:14-21:18Z: primary hidden -> 20261222 HOLD
20.10 Go (rc 5), 20261215 GO 25.40 Go (rc 4), 20261208 / 20261213 no reading on either (rc 2),
stale fallback (rc 3), stale primary with --fallback -> decided on commit-pressure (rc 5),
primary OK -> fallback never read (rc 0).
"""
import csv
import datetime
import io
import os
import sys

BB = os.environ.get("MAINT_BLACKBOX_DIR", r"D:\maint-blackbox")
CP = os.environ.get("MAINT_COMMIT_PRESSURE_DIR", r"C:\ProgramData\maint-scripts\logs\commit-pressure")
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


def lag_minutes(last_ts):
    """Minutes between the last reading (local 'YYYY-MM-DDTHH:MM:SS') and now (or GATE_RAM_NOW)."""
    now_s = os.environ.get("GATE_RAM_NOW") or datetime.datetime.now().strftime("%Y-%m-%dT%H:%M:%S")
    return (datetime.datetime.strptime(now_s, "%Y-%m-%dT%H:%M:%S")
            - datetime.datetime.strptime(last_ts[:19], "%Y-%m-%dT%H:%M:%S")).total_seconds() / 60.0


def read_blackbox(day, start, end):
    p = os.path.join(BB, "snapshot-%s.csv" % day)
    if not os.path.exists(p):
        return None, None, "FICHIER ABSENT : %s - aucune conclusion, la porte reste HOLD" % p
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
        return None, last_ts, "AUCUN releve entre %s et %s locales dans %s - porte HOLD (mesure muette)" % (start, end, p)
    return rows, last_ts, None


def utc_to_local(ts_utc):
    d = datetime.datetime.strptime(ts_utc[:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=datetime.timezone.utc)
    return d.astimezone().strftime("%Y-%m-%dT%H:%M:%S")


def read_commit(day, start, end):
    """Fallback series: commit-<local day>.csv, rows UTC, converted to local; keeps local date == day."""
    d0 = datetime.datetime.strptime(day, "%Y%m%d")
    seen, rows, last_ts = set(), [], None
    for delta in (0, -1, 1):
        p = os.path.join(CP, "commit-%s.csv" % (d0 + datetime.timedelta(days=delta)).strftime("%Y%m%d"))
        if not os.path.exists(p):
            continue
        with io.open(p, encoding="utf-8-sig", newline="") as f:
            for r in csv.DictReader(f):
                ts = r.get("ts_utc", "")
                if ts in seen:
                    continue
                seen.add(ts)
                try:
                    loc = utc_to_local(ts)
                    val = float(r["avail_gb"])
                except (KeyError, TypeError, ValueError):
                    continue
                if loc[:10] != "%s-%s-%s" % (day[:4], day[4:6], day[6:]):
                    continue
                if last_ts is None or loc > last_ts:
                    last_ts = loc
                if start <= loc[11:16] <= end:
                    rows.append((loc, val))
    if not rows:
        return None, last_ts, "AUCUNE mesure de secours (commit-pressure) entre %s et %s locales pour le %s" % (start, end, day)
    return rows, last_ts, None


def verdict(rows, floor, day, label, go_code, hold_code):
    lo = min(rows, key=lambda r: r[1])
    print("serie      : %s" % label)
    print("fenetre    : %s -> %s locales, %d releves (dernier %s)" % (start, end, len(rows), rows[-1][0]))
    print("minimum    : %.2f Go a %s" % (lo[1], lo[0]))
    print("derniere   : %.2f Go" % rows[-1][1])
    print("seuil      : %.1f Go" % floor)
    print("VERDICT    : %s" % ("GO (>= seuil)" if lo[1] >= floor else "HOLD (< seuil)"))
    return go_code if lo[1] >= floor else hold_code


def main(argv):
    global start, end
    today = datetime.datetime.now().strftime("%Y%m%d")
    day, floor, start, end = today, 25.0, "00:30", "02:00"
    fallback = "--fallback" in argv[1:]
    pos = [a for a in argv[1:] if a != "--fallback"]
    try:
        if len(pos) > 0:
            day = day_args(pos[0])[0]
        if len(pos) > 1:
            floor = float(pos[1])
        if len(pos) > 2:
            start = pos[2]
        if len(pos) > 3:
            end = pos[3]
        for hhmm in (start, end):
            datetime.datetime.strptime(hhmm, "%H:%M")
    except ValueError:
        print("ARGUMENT INVALIDE : %s" % " ".join(argv[1:]))
        print(__doc__.strip().splitlines()[2].strip())
        return 2

    code = None
    rows, last_ts, err = read_blackbox(day, start, end)
    if rows is not None and last_ts:
        print("boite noire: dernier releve %s (%.0f min avant l'heure de controle)" % (last_ts, lag_minutes(last_ts)))
        if day == today and lag_minutes(last_ts) > STALE_MIN:
            print("SERIE EN RETARD (> %d min) : mesure partielle ou sonde aveugle - aucune conclusion" % STALE_MIN)
            code = 3
        else:
            print("fichier    : %s" % os.path.join(BB, "snapshot-%s.csv" % day))
            return verdict(rows, floor, day, "boite noire (2 min, heure locale)", 0, 1)
    else:
        print(err)
        code = 2
    if not fallback:
        return code

    print("--- deuxieme serie (--fallback) : commit-pressure (5 min, UTC -> local)")
    rows, last_ts, err2 = read_commit(day, start, end)
    if rows is None:
        print(err2)
        return code
    if last_ts:
        print("commit-pressure: dernier releve %s (%.0f min avant l'heure de controle)" % (last_ts, lag_minutes(last_ts)))
        if day == today and lag_minutes(last_ts) > STALE_MIN:
            print("DEUXIEME SERIE EN RETARD (> %d min) : aucune conclusion" % STALE_MIN)
            return 3
    return verdict(rows, floor, day, "commit-pressure (secours, 5 min, taux echantillonnage plus lache)", 4, 5)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
