"""Scrolls on a collection per UTC hour and per User-Agent (archived access-log dumps, deduplicated).

  python scroll_ua_hourly.py <collection> AAA-MM-JJ [AAA-MM-JJ ...] [--hours 00-09]

Reads D:\\qdrant-backups\\access-logs\\*.log.gz (override with QDRANT_ACCESS_LOG_ARCHIVE), skips the
lane's own probes (Referer containing "lane-"), deduplicates by exact line, and prints for each
day and each UTC hour the scroll count per UA, plus PUT /points per UA for the whole day.
Default hours 00-09 UTC (= the build window in local time, winter). Read-only.

Measured 22/12/2026 20:2xZ: roo_tasks_semantic_index, 2026-12-17 and 2026-12-22 -> 100 %
qdrant-js/1.20.0 (4 800 / 4 800 and 17 635 / 17 635): the server cannot attribute these
scrolls to a seat from the User-Agent (see docs/operations/gate_nightly_ram_20261222.md).
"""
import collections
import gzip
import os
import re
import sys

ARC = os.environ.get("QDRANT_ACCESS_LOG_ARCHIVE", r"D:\qdrant-backups\access-logs")
PAT = re.compile(r'(\d{4}-\d{2}-\d{2}T[\d:.]+Z)\s+INFO actix_web::middleware::logger: \S+ "(\S+) (\S+) [^"]*" (\d+) (\d+) "([^"]*)" "([^"]*)" (-?[\d.]+)')


def main(argv):
    rest = argv[1:]
    h0, h1 = "00", "09"
    if "--hours" in rest:
        i = rest.index("--hours")
        h0, h1 = rest[i + 1].split("-")
        rest = rest[:i] + rest[i + 2:]
    if len(rest) < 2:
        print(__doc__.strip().splitlines()[2].strip())
        return 2
    coll, days = rest[0], rest[1:]
    base = "/collections/%s/" % coll
    scroll_path = base + "points/scroll"
    points_path = base + "points"
    C = collections.defaultdict(collections.Counter)
    P = collections.defaultdict(collections.Counter)
    seen = set()
    for fn in sorted(os.listdir(ARC)):
        if not fn.endswith(".log.gz"):
            continue
        with gzip.open(os.path.join(ARC, fn), "rt", encoding="utf-8", errors="replace") as f:
            for line in f:
                if scroll_path not in line and points_path + "?" not in line:
                    continue
                if not any(d in line for d in days):
                    continue
                m = PAT.search(line)
                if not m or line in seen:
                    continue
                seen.add(line)
                ts, method, path, code, size, ref, ua, dur = m.groups()
                if "lane-" in ref:
                    continue
                hh = ts[11:13]
                if not (h0 <= hh <= h1):
                    continue
                if method == "POST" and scroll_path in path:
                    C[(ts[:10], hh)][ua] += 1
                elif method == "PUT" and path.split("?")[0].endswith(points_path):
                    P[(ts[:10], hh)][ua] += 1
    for d in days:
        print("== %s : scroll par heure UTC" % d)
        for hh in sorted(k[1] for k in C if k[0] == d):
            c = C[(d, hh)]
            print("  %sZ total %5d : %s" % (hh, sum(c.values()), " | ".join("%s=%d" % (u, n) for u, n in c.most_common(6))))
        tot = collections.Counter()
        for hh in ("%02d" % h for h in range(int(h0), int(h1) + 1)):
            tot += P[(d, hh)]
        print("   PUT /points par UA :", dict(tot.most_common(6)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
