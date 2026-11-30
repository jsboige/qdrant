"""Test de signe : la requete vecteur fait-elle remonter le swap du processus ? (lecture seule)

usage: python swap_sign_test.py <collection> <journal d'acces> <fichier de swap_watch.sh>
Le journal d'acces donne l'instant et la duree des requetes vecteur ; l'echantillonneur donne
VmSwap une fois par minute. Chaque intervalle d'une minute est classe par ce qu'il chevauche :
  cible  = au moins une requete vecteur sur <collection>
  autre  = requete vecteur sur une autre collection seulement (le journal melange ~70 collections)
  aucun  = aucune requete vecteur
Sondes de lane (Referer lane-sweep-probe) exclues. VmSwap en kB, swap du cgroup en octets.
Le taux de base du test est le taux de baisse TOUTES minutes confondues (le plus defavorable).
Une association mesuree n'est pas un mecanisme etabli.
"""
import re, sys
from datetime import datetime, timedelta

LINE = re.compile(r'^(\S+?)Z\s+\S+\s+\S+:\s+\S+\s+"(\w+) (\S+) HTTP/[\d.]+"\s+(\d{3})\s+(\d+)\s+"([^"]*)"\s+"([^"]*)"\s+([\d.]+)')
SW = re.compile(r'^(?:(\d{4}-\d\d-\d\d)T)?(\d\d):(\d\d):(\d\d)Z\s+VmRSS=(\d+)\s+VmSwap=(\d+)\s+majflt=(\d+)')
K = 1024.0 * 1024.0
FLAT = 0.005  # Gio : en dessous, la minute est "plate"

if len(sys.argv) < 4:
    sys.exit(__doc__)
coll, log_path, sw_path = sys.argv[1], sys.argv[2], sys.argv[3]
# 4e argument (facultatif) : jour de depart AAAA-MM-JJ, requis pour un fichier de l'ancien format HH:MM:SSZ
START_DAY = sys.argv[4] if len(sys.argv) > 4 else None

sw = []
prev_h, day, base = None, None, None
for l in open(sw_path, encoding='utf-8', errors='replace'):
    m = SW.match(l.strip())
    if not m:
        continue
    h = int(m.group(2))
    if m.group(1):
        d = datetime.fromisoformat(m.group(1))
    else:
        # ancien format HH:MM:SSZ : le jour est deduit par roulement (l'heure qui baisse = minuit passe)
        if base is None:
            if not START_DAY:
                sys.exit('ancien format sans date : donner le jour de depart en 4e argument (AAAA-MM-JJ)')
            y, mo, dd = START_DAY.split('-')
            d = day = datetime(int(y), int(mo), int(dd))
        elif day is not None and h < prev_h:
            day += timedelta(days=1)
            d = day
    base = d if base is None else base
    day = d
    prev_h = h
    sw.append((datetime(d.year, d.month, d.day, h, int(m.group(3)), int(m.group(4))), int(m.group(5)), int(m.group(6)), int(m.group(7))))
sw.sort()
if len(sw) < 2:
    print('echantillons insuffisants (%d)' % len(sw)); sys.exit(2)

q = []
for l in open(log_path, encoding='utf-8', errors='replace'):
    m = LINE.match(l.strip())
    if not m or 'lane-sweep-probe' in m.group(6):
        continue
    if m.group(2) != 'POST' or '/points/query' not in m.group(3):
        continue
    end = datetime.fromisoformat(m.group(1)[:19])
    d = float(m.group(8))
    c = m.group(3).split('/collections/')[-1].split('/')[0]
    q.append((end - timedelta(seconds=d), end, d, c))
q.sort()

rows = []
for i in range(1, len(sw)):
    t0, t1 = sw[i - 1][0], sw[i][0]
    dt = (t1 - t0).total_seconds()
    if dt <= 0:
        continue
    dswap = (sw[i][2] - sw[i - 1][2]) / K
    dmaj = sw[i][3] - sw[i - 1][3]
    tg = [x for x in q if x[0] < t1 and x[1] > t0 and x[3] == coll]
    ot = [x for x in q if x[0] < t1 and x[1] > t0 and x[3] != coll]
    cls = 'cible' if tg else ('autre' if ot else 'aucun')
    rows.append((t0, dswap, dmaj, cls, tg))

n_all = len(rows)
tot_maj = sum(r[2] for r in rows)
down_all = sum(1 for r in rows if r[1] < -FLAT)
print('couverture : %s -> %s (UTC), %d intervalles d une minute' % (
    rows[0][0].strftime('%d/%m %H:%M'), rows[-1][0].strftime('%d/%m %H:%M'), n_all))
print('%-8s %5s %9s %6s %9s %12s %8s %10s' % ('minutes', 'n', 'baisse', 'plat', 'hausse', 'majflt', 'taux/s', 'swap'))
for cls in ('cible', 'autre', 'aucun'):
    v = [r for r in rows if r[3] == cls]
    if not v:
        continue
    dn = sum(1 for r in v if r[1] < -FLAT)
    up = sum(1 for r in v if r[1] > FLAT)
    mj = sum(r[2] for r in v)
    print('%-8s %5d %4d (%3.0f%%) %6d %9d %7.1f %% %8.0f %+9.2f' % (
        cls, len(v), dn, 100.0 * dn / len(v), len(v) - dn - up, up, 100.0 * mj / tot_maj if tot_maj else 0,
        mj / sum(1 for _ in v), sum(r[1] for r in v)))

A = [r for r in rows if r[3] == 'cible']
if A:
    a_down = sum(1 for r in A if r[1] < -FLAT)
    p = down_all / n_all if n_all else float('nan')
    print()
    print('test de signe : %d baisses sur %d minutes avec requete vecteur sur %s' % (a_down, len(A), coll))
    print('  taux de base (toutes minutes) = %d/%d = %.3f  ->  P(%d/%d | sans effet) = %.1e' % (
        down_all, n_all, p, a_down, len(A), p ** len(A) if p else float('nan')))
    print('  baisses : %s' % ', '.join('%s %+.2f' % (r[0].strftime('%H:%M'), r[1]) for r in A if r[1] < -FLAT))

entrees = -sum(r[1] for r in rows if r[1] < 0)
sorties = sum(r[1] for r in rows if r[1] > 0)
print()
print('va-et-vient du swap du processus sur la couverture : entrees %.2f Gio, sorties %.2f Gio, net %+.2f Gio' % (
    entrees, sorties, sum(r[1] for r in rows)))
print('VmSwap : %.2f -> %.2f Gio' % (sw[0][2] / K, sw[-1][2] / K))

print()
print('requetes vecteur > 5 s sur %s, avec un echantillon avant ET apres :' % coll)
for i in range(1, len(sw)):
    t0, t1 = sw[i - 1][0], sw[i][0]
    b, a = sw[i - 1], sw[i]
    for start, end, d, c in q:
        if c != coll or d <= 5 or not (t0 <= start and end <= t1):
            continue
        ds = (a[2] - b[2]) / K
        print('  %s -> %s  duree %6.2fs  swap %+.2f Gio sur la minute  (%.3f Gio/s)  majflt %+d' % (
            start.strftime('%H:%M:%S'), end.strftime('%H:%M:%S'), d, ds, -ds / d if ds < 0 else 0.0, a[3] - b[3]))
