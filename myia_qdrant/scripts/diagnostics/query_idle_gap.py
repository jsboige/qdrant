"""Duree d'une requete vecteur selon l'inactivite qui la precede (lecture seule).

usage: python query_idle_gap.py <collection> < journal d'acces
Pour chaque requete vecteur sur la collection :
  - "en vol" : au moins une autre requete vecteur etait en cours a son DEMARRAGE ;
  - sinon, ecart = debut de la requete - fin de la derniere requete terminee avant.
Sondes de lane (Referer lane-sweep-probe) exclues. Une ligne est datee a sa FIN.
Mesure la "forme froide" : le cout d'une requete depend-il du temps sans requete ?
"""
import sys, re
from datetime import datetime

LINE = re.compile(r'^(\S+?)Z\s+\S+\s+\S+:\s+\S+\s+"(\w+) (\S+) HTTP/[\d.]+"\s+(\d{3})\s+(\d+)\s+"([^"]*)"\s+"([^"]*)"\s+([\d.]+)')
coll = sys.argv[1]
P = '/collections/%s/points/query' % coll
rows = []
for l in sys.stdin:
    m = LINE.match(l.strip())
    if not m:
        continue
    if 'lane-sweep-probe' in m.group(6):
        continue
    if m.group(2) != 'POST' or m.group(3).split('?')[0] != P:
        continue
    end = datetime.fromisoformat(m.group(1)[:19]).timestamp()
    d = float(m.group(8))
    rows.append((end, end - d, int(m.group(4)), d))
if not rows:
    print('AUCUNE REQUETE VECTEUR -- colonne non mesuree')
    sys.exit(2)
rows.sort()
fmt = lambda t: datetime.fromtimestamp(t).strftime('%m/%d %H:%M:%S')
print('requetes vecteur : %d   periode %s -> %s (UTC)' % (len(rows), fmt(rows[0][0]), fmt(rows[-1][0])))

BOUNDS = [(0, 2, '< 2 s'), (2, 60, '2 s - 1 min'), (60, 600, '1 - 10 min'), (600, 3600, '10 - 60 min'), (3600, 10 ** 9, '> 1 h')]
grp = {'en vol': []}
for _, _, label in BOUNDS:
    grp[label] = []
for i, (end, start, st, d) in enumerate(rows):
    if any(rows[j][1] < start < rows[j][0] for j in range(i) if rows[j][0] > start - 120):
        grp['en vol'].append((st, d))
        continue
    prev = [rows[j][0] for j in range(i) if rows[j][0] <= start + 1e-6]
    if not prev:
        continue
    gap = start - max(prev)
    for lo, hi, label in BOUNDS:
        if lo <= gap < hi:
            grp[label].append((st, d))
            break
    else:
        grp.setdefault('hors bornes', []).append((st, d))

order = ['en vol'] + [label for _, _, label in BOUNDS] + ['hors bornes']
print('%-12s %4s %4s %6s %8s %8s %8s %8s' % ('ecart', 'n', '5xx', '>5s', 'part>5s', 'p50', 'p90', 'max'))
tot = 0
for label in order:
    v = grp.get(label, [])
    if not v:
        continue
    tot += len(v)
    q = sorted(d for _, d in v)
    e5 = sum(1 for s, _ in v if s >= 500)
    s5 = sum(1 for _, d in v if d > 5)
    print('%-12s %4d %4d %6d %7.1f %% %7.2fs %7.2fs %7.2fs' % (
        label, len(q), e5, s5, 100.0 * s5 / len(q), q[len(q) // 2], q[min(len(q) - 1, int(len(q) * 0.9))], q[-1]))
print('classees : %d / %d' % (tot, len(rows)))


def agg(labels, name):
    v = [x for lab in labels for x in grp.get(lab, [])]
    if not v:
        return
    q = sorted(d for _, d in v)
    e5 = sum(1 for s, _ in v if s >= 500)
    s5 = sum(1 for _, d in v if d > 5)
    print('%-12s %4d %4d %6d %7.1f %% %7.2fs %7.2fs %7.2fs' % (
        name, len(q), e5, s5, 100.0 * s5 / len(q), q[len(q) // 2], q[min(len(q) - 1, int(len(q) * 0.9))], q[-1]))


agg(['en vol', '< 2 s', '2 s - 1 min', '1 - 10 min'], '< 10 min')
agg(['10 - 60 min', '> 1 h'], '>= 10 min')
