"""Ecritures lentes : le moteur sert-il les autres pendant qu'une est en vol ? (lecture seule)

usage: python write_concurrency.py <collection> < journal d'acces
Ecritures = PUT /collections/<c>/points (avec ou sans ?wait=...). Sondes de lane exclues.
Pour chaque ecriture > 5 s, on compte les ecritures < 1 s terminees pendant son vol
[fin - duree, fin]. On compare au nombre ATTENDU si les ecritures rapides etaient
reparties uniformement sur la fenetre (taux global x duree de la lente).
ratio ~= 1  : le moteur sert les autres ecritures au rythme normal -> pas d'arret global
ratio << 1 : les ecritures lentes tombent dans des periodes ou les rapides ne passent plus
Le ratio est une mesure de SERVICE, pas de localisation du retard.

Les reponses non-200 sont comptees PAR CODE, pas seulement les 5xx : un PUT termine 400 apres
120-190 s est une ecriture NON ACQUITTEE (chemin Timeout -> 400), et 408 = horloges epuisees.
Mesure du 22/12 : 6 x 400 sur 2 671 PUT, invisibles a la version qui ne comptait que les 5xx.
L'affichage imprime 200 / 400 / 408 / autres-4xx / 5xx, pour chaque mode d'attente.
"""
import sys, re
from datetime import datetime, timezone

LINE = re.compile(r'^(\S+?)Z\s+\S+\s+\S+:\s+\S+\s+"(\w+) (\S+) HTTP/[\d.]+"\s+(\d{3})\s+(\d+)\s+"([^"]*)"\s+"([^"]*)"\s+([\d.]+)')
coll = sys.argv[1]
C = '/collections/%s/' % coll
puts = []
for l in sys.stdin:
    m = LINE.match(l.strip())
    if not m:
        continue
    if 'lane-sweep-probe' in m.group(6):
        continue
    meth, path, st, dur = m.group(2), m.group(3), int(m.group(4)), float(m.group(8))
    if meth != 'PUT' or not path.startswith(C) or not path.split('?')[0].endswith('/points'):
        continue
    end = datetime.fromisoformat(m.group(1)[:19]).replace(tzinfo=timezone.utc).timestamp()
    puts.append((end, dur, st, 'wait=true' if 'wait=true' in path else 'wait=false'))
if not puts:
    print('AUCUNE ECRITURE -- colonne non mesuree')
    sys.exit(2)
puts.sort()
codes = {}
for _, _, s, k in puts:
    b = codes.setdefault(k, {})
    b[s] = b.get(s, 0) + 1


def cls(s):
    return '5xx' if s >= 500 else ('400' if s == 400 else ('408' if s == 408 else '4xx' if s >= 400 else '200'))


by_class = {}
for mode, cc in codes.items():
    for s, n in cc.items():
        by_class.setdefault(mode, {})[cls(s)] = by_class.setdefault(mode, {}).get(cls(s), 0) + n
print('codes par statut HTTP (par mode) : %s' % codes)
for mode in ('wait=true', 'wait=false'):
    cc = by_class.get(mode, {})
    print('PUT %-10s 200=%d 400=%d 408=%d autres-4xx=%d 5xx=%d' % (
        mode, cc.get('200', 0), cc.get('400', 0), cc.get('408', 0), cc.get('4xx', 0), cc.get('5xx', 0)))
t0, t1 = puts[0][0], puts[-1][0]
span = t1 - t0
fast = [p for p in puts if p[1] < 1.0]
slow = [p for p in puts if p[1] > 5]
unacked = [p for p in puts if p[2] != 200]
if unacked:
    print('ECRITURES NON ACQUITTEES : %d  (400=%d, 408=%d, autres-4xx=%d, 5xx=%d)' % (
        len(unacked), sum(1 for p in unacked if p[2] == 400), sum(1 for p in unacked if p[2] == 408),
        sum(1 for p in unacked if 400 <= p[2] < 500 and p[2] not in (400, 408)),
        sum(1 for p in unacked if p[2] >= 500)))
    from datetime import datetime as _dt
    for e, d, s, k in sorted(unacked)[:20]:
        print('  NON200 fin=%s %s %d apres %.2fs' % (_dt.fromtimestamp(e, timezone.utc).strftime('%H:%M:%SZ'), k, s, d))
rate = len(fast) / span if span else 0.0
print('fenetre=%.1f min  PUT=%d  lents(>5s)=%d (%.1f %%)  rapides(<1s)=%d  taux=%.4f/s'
      % (span / 60, len(puts), len(slow), 100.0 * len(slow) / len(puts), len(fast), rate))
for mode in ('wait=true', 'wait=false'):
    q = sorted(d for _, d, _, k in puts if k == mode)
    if not q:
        continue
    b = sum(1 for _, d, _, k in puts if k == mode and d > 5)
    e = sum(1 for _, _, s, k in puts if k == mode and s != 200)
    print('PUT %-10s n=%5d  non-200=%d  >5s=%d (%.1f %%)  p50=%.2fs p90=%.2fs max=%.2fs' % (
        mode, len(q), e, b, 100.0 * b / len(q), q[len(q) // 2], q[int(len(q) * 0.9)], q[-1]))
if not slow:
    print('aucune ecriture lente : ratio non mesure')
    sys.exit(0)
obs = exp = 0.0
with_any = 0
for e, d, s, k in slow:
    lo = e - d
    n = sum(1 for f in fast if lo <= f[0] <= e)
    obs += n
    exp += rate * d
    if n:
        with_any += 1
print('lentes=%d  dont au moins une rapide servie pendant le vol=%d (%.1f %%)' % (len(slow), with_any, 100.0 * with_any / len(slow)))
print('rapides pendant le vol des lentes : observe=%.0f  attendu=%.0f  ratio=%.2f' % (
    obs, exp, (obs / exp) if exp else float('nan')))
durs = sorted(p[1] for p in slow)
print('durees des lentes : p50=%.2fs p90=%.2fs max=%.2fs' % (durs[len(durs) // 2], durs[int(len(durs) * 0.9)], durs[-1]))
