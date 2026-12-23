"""Client load per backup night (build window) from the archived access-log dumps. Read-only.

  python build_load_by_night.py AAAAMMJJ [AAAAMMJJ ...]      (or a range AAAAMMJJ-AAAAMMJJ)

Reads D:\\qdrant-backups\\access-logs\\*.log.gz, deduplicates lines by their exact text, and
prints, per night on roo_tasks_semantic_index (the lane's own probes excluded): target requests,
PUT per minute (wait=false / wait=true), slow PUT, reads, scrolls, vector queries, counts, 5xx,
PUT 400/408. Window = "Backup start" -> first upload attempt, else FATAL, else start, of the
nightly log, converted from LOCAL time (+01:00 in winter) to UTC.
Output = TSV on stdout, progress on stderr. Writes nothing.

Produced the "client load does not grow with the build duration" lines of
docs/operations/gate_nightly_ram_20261222.md (17 -> 22/12).
"""
import csv
import datetime
import gzip
import io
import os
import re
import sys

ARC = os.environ.get("QDRANT_ACCESS_LOG_ARCHIVE", r"D:\qdrant-backups\access-logs")
LOGS = os.environ.get("SNAPSHOT_LOG_DIR", r"D:\qdrant\myia_qdrant\backups\snapshot-logs")
COLL = "roo_tasks_semantic_index"
PAT = re.compile(
    r'(\d{4}-\d{2}-\d{2}T[\d:.]+Z)\s+INFO actix_web::middleware::logger: '
    r'\S+ "(\S+) (\S+) [^"]*" (\d+) (\d+) "([^"]*)" "([^"]*)" (-?[\d.]+)')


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


def local_to_utc(ts):
    d = datetime.datetime.fromisoformat(ts)
    if d.tzinfo is not None:
        d = (d - d.utcoffset()).replace(tzinfo=None)
    return d


def bounds(day):
    p = os.path.join(LOGS, "snapshot-backup-%s.log" % day)
    if not os.path.exists(p):
        return None
    txt = io.open(p, encoding="utf-8", errors="replace").read()
    st = re.findall(r"\[(.*?)\].*?Backup start:", txt)
    cr = re.findall(r"\[(.*?)\].*?Snapshot created:", txt)
    up = re.findall(r"\[(.*?)\].*?offsite direct upload attempt 1/2", txt)
    if not st:
        return None
    t0 = local_to_utc(st[0])
    fat = re.findall(r"\[(.*?)\] \[ERROR\] FATAL:", txt)
    # build bound: first upload start, else first FATAL, else start
    end = up[0] if up else (fat[0] if fat else st[0])
    t1 = local_to_utc(end)
    return t0, t1, (local_to_utc(cr[-1]) if cr else None)


def main(argv):
    if len(argv) < 2:
        print(__doc__.strip().splitlines()[4].strip(), file=sys.stderr)
        return 2
    WIN = {}
    for d in day_args(argv[1:]):
        b = bounds(d)
        if b:
            WIN[d] = b
            print("nuit %s : build %sZ -> %sZ (cree %s)" % (d, b[0].isoformat(timespec="seconds"),
                  b[1].isoformat(timespec="seconds"),
                  b[2].isoformat(timespec="seconds") if b[2] else "-"), file=sys.stderr, flush=True)

    ACC = {d: dict(n=0, put=0, putf=0, putt=0, slow=0, slowf=0, slowt=0, read=0, scroll=0,
                   query=0, count=0, err5=0, p400=0, p408=0, maxput=0.0, idx=0) for d in WIN}
    seen = set()
    files = sorted(f for f in os.listdir(ARC) if f.endswith(".log.gz"))
    for fn in files:
        with gzip.open(os.path.join(ARC, fn), "rt", encoding="utf-8", errors="replace") as f:
            for line in f:
                m = PAT.search(line)
                if not m:
                    continue
                ts, method, path, code, size, ref, ua, dur = m.groups()
                if "/collections/%s/" % COLL not in path or "lane-" in ref:
                    continue
                if line in seen:
                    continue
                seen.add(line)
                t = datetime.datetime.fromisoformat(ts.replace("Z", "+00:00")).replace(tzinfo=None)
                for d, (t0, t1, _) in WIN.items():
                    if not (t0 <= t <= t1):
                        continue
                    a = ACC[d]
                    a["n"] += 1
                    dd = float(dur)
                    if code.startswith("5"):
                        a["err5"] += 1
                    if method == "PUT" and "/points" in path and "/index" not in path:
                        a["put"] += 1
                        if "wait=true" in path:
                            a["putt"] += 1
                            if dd > 5:
                                a["slowt"] += 1
                        else:
                            a["putf"] += 1
                            if dd > 5:
                                a["slowf"] += 1
                        if dd > 5:
                            a["slow"] += 1
                        a["maxput"] = max(a["maxput"], dd)
                        if code == "400":
                            a["p400"] += 1
                        if code == "408":
                            a["p408"] += 1
                    elif method == "PUT" and "/index" in path:
                        a["idx"] += 1
                    else:
                        a["read"] += 1
                        if "/scroll" in path:
                            a["scroll"] += 1
                        elif "/query" in path or "/search" in path:
                            a["query"] += 1
                        elif "/count" in path:
                            a["count"] += 1
        print("  lu %s | lignes dedupliquees cible %d" % (fn, len(seen)), file=sys.stderr, flush=True)

    w = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    w.writerow(["nuit", "build_min", "req", "PUT", "PUT_par_min", "wait_false", "wait_true",
                "PUT_lents", "pct", "lect", "scroll", "query", "count", "5xx", "400", "408", "PUT_index"])
    for d, (t0, t1, _) in WIN.items():
        a = ACC[d]
        mins = (t1 - t0).total_seconds() / 60 or 1
        w.writerow([d, round(mins, 1), a["n"], a["put"], round(a["put"] / mins, 2), a["putf"], a["putt"],
                    a["slow"], round(100 * a["slow"] / a["put"], 2) if a["put"] else 0,
                    a["read"], a["scroll"], a["query"], a["count"], a["err5"], a["p400"], a["p408"], a["idx"]])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
