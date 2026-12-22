"""Reads and vector queries on roo_tasks_semantic_index per UTC hour, one day (archived dumps).

  python vector_reads_hourly.py AAAA-MM-JJ [hour_start=00] [hour_end=11]

Reads D:\\qdrant-backups\\access-logs\\*.log.gz (override: QDRANT_ACCESS_LOG_ARCHIVE), keeps the
target collection only, drops the lane's own probes (Referer containing "lane-"), deduplicates by
exact line. Per UTC hour: reads (scroll + vector + count + get), reads > 5 s, read 5xx, vector
queries (query/search), vector > 5 s, vector 5xx, then scroll / count / get counts. Read-only.

Used for the "no storm of slow reads during the 20/12 build" line of
docs/operations/gate_nightly_ram_20261222.md: 01Z -> 06Z vectors 4 / 0 / 1 / 1 / 1 / 6, slow
2 / 0 / 1 / 1 / 0 / 1 ; reads > 5 s 4 / 0 / 1 / 1 / 0 / 1.
"""
import collections
import gzip
import os
import re
import sys

ARC = os.environ.get("QDRANT_ACCESS_LOG_ARCHIVE", r"D:\qdrant-backups\access-logs")
PAT = re.compile(r'(\d{4}-\d{2}-\d{2}T[\d:.]+Z)\s+INFO actix_web::middleware::logger: \S+ "(\S+) (\S+) [^"]*" (\d+) (\d+) "([^"]*)" "([^"]*)" (-?[\d.]+)')


def main(argv):
    if len(argv) < 2:
        print(__doc__.strip().splitlines()[2].strip())
        return 2
    day = argv[1]
    h0 = argv[2] if len(argv) > 2 else "00"
    h1 = argv[3] if len(argv) > 3 else "11"
    A = collections.defaultdict(collections.Counter)
    seen = set()
    for fn in sorted(os.listdir(ARC)):
        if not fn.endswith(".log.gz"):
            continue
        with gzip.open(os.path.join(ARC, fn), "rt", encoding="utf-8", errors="replace") as f:
            for line in f:
                if day not in line or "/collections/roo_tasks_semantic_index/" not in line:
                    continue
                m = PAT.search(line)
                if not m or line in seen:
                    continue
                seen.add(line)
                ts, method, path, code, size, ref, ua, dur = m.groups()
                if "lane-" in ref or method not in ("GET", "POST"):
                    continue
                hh = ts[11:13]
                if not (h0 <= hh <= h1):
                    continue
                if not ("/scroll" in path or "/query" in path or "/search" in path
                        or "/count" in path or "/points" in path):
                    continue
                a = A[hh]
                kind = ("scroll" if "/scroll" in path else "vector" if ("/query" in path or "/search" in path)
                        else "count" if "/count" in path else "get")
                a[kind] += 1
                if float(dur) > 5:
                    a[kind + "_slow"] += 1
                if code.startswith("5"):
                    a[kind + "_5xx"] += 1
    print("%s  heureUTC  lectures  >5s  5xx | vecteurs  >5s  5xx | scroll  count  get" % day)
    for hh in sorted(A):
        a = A[hh]
        r = a["scroll"] + a["vector"] + a["count"] + a["get"]
        print("  %sZ  %6d %5d %4d | %6d %5d %4d | %6d %6d %5d" % (
            hh, r, a["scroll_slow"] + a["vector_slow"] + a["count_slow"] + a["get_slow"],
            a["scroll_5xx"] + a["vector_5xx"] + a["count_5xx"] + a["get_5xx"],
            a["vector"], a["vector_slow"], a["vector_5xx"], a["scroll"], a["count"], a["get"]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
