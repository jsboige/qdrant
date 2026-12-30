"""Plus longue fenetre sans AUCUN defaut (5xx ou >5 s) sur tout le trafic de la collection.

usage: docker logs qdrant_production --since 6h 2>&1 | python clean_window.py <collection>

Pourquoi cet instrument (mesure du 30/11, dossier §10.33) : `read_episodes.py` ne
compte que les LECTURES et `write_concurrency.py` que les ECRITURES ; le critere de
cloture du data plane porte sur TOUT le trafic (0 x 5xx ET 0 reponse > 5 s sur >= 60
min). Aucun des deux ne repond au critere seul.

Deux pieges mesures, que cet instrument rend visibles :
  - une fenetre sans defaut peut ne contenir AUCUNE requete vecteur (30/11 : 21,3 min,
    0 requete vecteur) -> elle ne prouve rien ; le compte est imprime ;
  - un 5xx sur /snapshots est le POST de la snapshot de la passe de nuit, pas du
    trafic client : compter les 5xx par route avant de conclure.

Lecture seule (stdin). Sondes de lane exclues (Referer lane-sweep-probe).
Aucune requete n'est emise vers le moteur.
"""
import re
import sys
from datetime import datetime, timedelta

LINE = re.compile(
    r'^(\S+?)Z\s+\S+\s+\S+:\s+\S+\s+"(\w+) (\S+) HTTP/[\d.]+"\s+(\d{3})\s+(\d+)\s+'
    r'"([^"]*)"\s+"([^"]*)"\s+([\d.]+)'
)

coll = sys.argv[1] if len(sys.argv) > 1 else 'roo_tasks_semantic_index'
needle = '/collections/%s/' % coll

req = []
for line in sys.stdin:
    m = LINE.match(line.strip())
    if not m or 'lane-sweep-probe' in m.group(6):
        continue
    if needle not in m.group(3):
        continue
    end = datetime.fromisoformat(m.group(1)[:19])  # une ligne est datee par sa FIN
    dur = float(m.group(8))
    req.append((end - timedelta(seconds=dur), end, dur, int(m.group(4)), m.group(2), m.group(3)))
req.sort()

if not req:
    print('aucune requete')
    raise SystemExit(2)

print('requetes collection: %d  de %s a %s' % (
    len(req), req[0][0].strftime('%d/%m %H:%M:%S'), req[-1][0].strftime('%d/%m %H:%M:%S')))

def faulty(r):
    return r[3] >= 500 or r[2] > 5.0

bad = [r for r in req if faulty(r)]
print('defauts (5xx ou >5s): %d  (5xx=%d, >5s=%d)' % (
    len(bad), sum(1 for r in bad if r[3] >= 500), sum(1 for r in bad if r[2] > 5.0)))
for r in bad:
    if r[3] >= 500:
        print('  5xx: %s %s %s -> %d en %.1fs' % (
            r[1].strftime('%d/%m %H:%M:%S'), r[4], r[5], r[3], r[2]))

# Plus longue fenetre sans defaut : bornee par les defauts (debut du defaut suivant).
best = (0.0, None, None, 0)
start = req[0][1]
count = 0
for r in req:
    if faulty(r):
        if start is not None:
            span = (r[0] - start).total_seconds()
            if span > best[0]:
                best = (span, start, r[0], count)
        start = None
        count = 0
    else:
        if start is None:
            start = r[1]
        count += 1
if start is not None:
    span = (req[-1][1] - start).total_seconds()
    if span > best[0]:
        best = (span, start, req[-1][1], count)

print('plus longue fenetre SANS defaut (tout le trafic): %.1f min  %s -> %s  (%d requetes saines)' % (
    best[0] / 60.0,
    best[1].strftime('%d/%m %H:%M:%S') if best[1] else '-',
    best[2].strftime('%d/%m %H:%M:%S') if best[2] else '-',
    best[3]))
if best[1] and best[2]:
    inside = [r for r in req if r[0] >= best[1] and r[1] <= best[2]]
    vq = [r for r in inside if r[4] == 'POST' and '/points/query' in r[5]]
    puts = [r for r in inside if r[4] == 'PUT']
    print('  requetes vecteur dans la fenetre: %d  (max %.2fs)' % (
        len(vq), max([r[2] for r in vq]) if vq else -1.0))
    print('  ecritures PUT dans la fenetre: %d  (max %.2fs)' % (
        len(puts), max([r[2] for r in puts]) if puts else -1.0))
    # Rappel du piege UNIQUEMENT quand il s'applique (mesure du 30/12 : la ligne
    # etait inconditionnelle et lisait « la fenetre ne prouve rien » meme
    # quand la fenetre contenait des requetes vecteur).
    if not vq:
        print('  -> 0 requete vecteur = la fenetre ne prouve rien (regle du skill 3 bis).')
