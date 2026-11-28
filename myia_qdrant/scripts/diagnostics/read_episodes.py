"""Episodes de lecture d'UNE collection, fenetre propre la plus longue, requetes vecteur (lecture seule).

usage: python read_episodes.py <collection> < journal d'acces
Defaut de lecture = 5xx ou duree > 5 s. Sondes de lane (Referer lane-sweep-probe) exclues.
Une ligne est datee a sa FIN (ce qu'ecrit le moteur) ; le debut = fin - duree.
"""
import sys, re
from datetime import datetime, timedelta

LINE = re.compile(r'^(\S+?)Z\s+\S+\s+\S+:\s+\S+\s+"(\w+) (\S+) HTTP/[\d.]+"\s+(\d{3})\s+(\d+)\s+"([^"]*)"\s+"([^"]*)"\s+([\d.]+)')
coll = sys.argv[1]
C = '/collections/%s/' % coll
READ_TAILS = ('/points/scroll', '/points/count', '/points')


def is_read(meth, path):
    return meth == 'POST' and path.startswith(C) and (path.endswith(READ_TAILS) or '/points/query' in path)


rows = []
for l in sys.stdin:
    m = LINE.match(l.strip())
    if not m:
        continue
    if 'lane-sweep-probe' in m.group(6):
        continue
    ts = datetime.fromisoformat(m.group(1)[:19])
    meth, path, st, dur = m.group(2), m.group(3), int(m.group(4)), float(m.group(8))
    if not is_read(meth, path):
        continue
    kind = 'query' if '/points/query' in path else ('scroll' if path.endswith('/scroll') else ('count' if path.endswith('/count') else 'retrieve'))
    rows.append((ts, st, dur, kind))
if not rows:
    print('AUCUNE LIGNE DE LECTURE -- colonne non mesuree'); sys.exit(2)
rows.sort()
bad = [(t, s, d) for t, s, d, _ in rows if s >= 500 or d > 5]
print('reads n=%d defects=%d (5xx=%d, >5s=%d) max=%.2fs' % (len(rows), len(bad), sum(1 for _, s, _ in bad if s >= 500), sum(1 for _, _, d in bad if d > 5), max(d for _, _, d, _ in rows)))
prev = rows[0][0]; best = timedelta(0); bi = None
for t, s, d in bad:
    g = t - prev
    if g > best:
        best = g; bi = (prev, t)
    prev = t
g = rows[-1][0] - prev
if g > best:
    best = g; bi = (prev, rows[-1][0])
print('longest clean read window: %s -> %s = %.1f min' % (bi[0].strftime('%H:%M:%S'), bi[1].strftime('%H:%M:%S'), best.total_seconds() / 60))
eps = []
for t, s, d in bad:
    if eps and (t - eps[-1][1]).total_seconds() < 300:
        eps[-1][1] = t; eps[-1][2] += 1
    else:
        eps.append([t, t, 1])
print('read episodes (defects grouped when < 5 min apart): %d' % len(eps))
for a, b, n in eps:
    print('  %s -> %s  defects=%d' % (a.strftime('%H:%M:%S'), b.strftime('%H:%M:%S'), n))
for kind in ('query', 'scroll', 'retrieve', 'count'):
    q = sorted(d for _, _, d, k in rows if k == kind)
    if not q:
        continue
    print('%-9s n=%5d >5s=%3d p50=%.3fs p90=%.3fs max=%.2fs' % (kind, len(q), sum(1 for d in q if d > 5), q[len(q) // 2], q[int(len(q) * 0.9)], q[-1]))
