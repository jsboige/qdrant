"""Series de scrolls (parcours page par page) dans le journal d'acces Qdrant (lecture seule).

usage: python scroll_series.py <journal d'acces | -> [pages_min=20] [ecart_s=5]
   docker logs qdrant_production 2>&1 | python scroll_series.py - 100

Une serie = requetes POST .../points/scroll d'une MEME collection, chacune demarrant au
plus ecart_s apres la fin de la precedente : un parcours page par page, ou la page suivante
est demandee des que la precedente revient. Une ligne du journal est datee a sa FIN ; le
debut = fin - duree.

Pourquoi cet instrument (mesure du 22/12/2026, dossier des lectures lentes) : le journal
melange la collection cible et ~70 collections d'index de code `ws-*`. Ce jour-la (13:08 ->
18:38Z), 85 % des `scroll` du journal portaient sur une collection `ws-*` et 82 % des pages
appartenaient a 27 parcours de 100 pages ou plus : le comptage de couverture de
`codebase_search` (RSM), pages de 256 points, plafond 1 200 pages, sans filtre -- une charge
attendue, pas une indexation dereglee (roo-extensions#5641). Separer les collections AVANT
d'attribuer une charge au moteur.

Colonnes : pages | duree du parcours | temps moteur cumule | page la plus lente | 5xx |
octets median d'une page | nature : `>5kB` (pages pleines), `vide` (<= 200 o), `autre`.
Aucune requete n'est emise vers le moteur.

Duree NEGATIVE : le journal peut ecrire une duree avec un signe moins (`-1.551213`). Mesure le
22/12 : 64 lignes, toutes entre 13:27:15Z et 15:52:50Z, aucune dans cinq archives des 19 -> 22/12
(~1,9 M de lignes). Cause : l'horloge murale de la VM recule (rapporte par Maintenance, deux
services la corrigent en sens contraire ; jsboige/Maintenance#657), et **la duree imprimee est
murale elle aussi** -- lu dans le code au tag v1.20.2 : Qdrant monte `Logger::default()`
(src/actix/mod.rs:127), dont le `%T` final vaut `OffsetDateTime::now_utc() - entry_time`
(actix-web 4.19.0, src/middleware/logger.rs:625-627). Une duree negative = l'horloge a recule
pendant la requete. Verifie depuis ce journal : 24 ecarts negatifs de 0,31 a 1,03 s, cadence
30-31 s, entre le debut reconstitue d'une page de parcours (fin - duree) et la fin de la
precedente. **Une duree POSITIVE de cette plage peut aussi etre fausse de la taille d'un saut.**
Ici la page est COMPTABILISEE, sa duree est tenue pour inconnue (hors `somme_s`, hors `max_s`,
debut = fin de reponse). Les instruments qui terminent leur regex par `([\\d.]+)` ignorent ces
lignes.
"""
import collections
import re
import statistics
import sys
from datetime import datetime

LINE = re.compile(
    r'^(\S+?)Z\s+\S+\s+\S+:\s+\S+\s+"(\w+) (\S+) HTTP/[\d.]+"\s+(\d{3})\s+(\d+)\s+'
    r'"([^"]*)"\s+"([^"]*)"\s+(-?[\d.]+)'
)
SCROLL = re.compile(r'^/collections/([^/]+)/points/scroll(?:\?|$)')

path = sys.argv[1] if len(sys.argv) > 1 else '-'
MIN_PAGES = int(sys.argv[2]) if len(sys.argv) > 2 else 20
GAP = float(sys.argv[3]) if len(sys.argv) > 3 else 5.0


def hms(x):
    return '%02d:%02d:%05.2fZ' % (int(x // 3600) % 24, int(x % 3600 // 60), x % 60)


EPOCH = datetime(1970, 1, 1)


def epoch(s):
    """'2026-12-22T13:30:21.048721' -> secondes UTC (naif : le journal est en UTC)."""
    return (datetime.fromisoformat(s[:19]) - EPOCH).total_seconds() + (float(s[19:]) if len(s) > 19 else 0.0)


reqs = []                      # (debut, fin, collection, statut, octets, ua, duree | None)
nlines = unparsed = nneg = 0
stream = sys.stdin if path == '-' else open(path, encoding='utf-8', errors='replace')
for line in stream:
    nlines += 1
    m = LINE.match(line.strip())
    if not m:
        if 'HTTP/' in line:
            unparsed += 1
        continue
    if m.group(2) != 'POST':
        continue
    mm = SCROLL.match(m.group(3))
    if not mm:
        continue
    end = epoch(m.group(1))
    dur = None if m.group(8)[0] == '-' else float(m.group(8))   # duree negative = inconnue
    nneg += dur is None
    reqs.append((end - (dur or 0.0), end, mm.group(1), int(m.group(4)), int(m.group(5)), m.group(7), dur))
if path != '-':
    stream.close()
reqs.sort()
print('lignes %d | scroll %d | duree negative (inconnue) %d | autres non parsees %d' % (
    nlines, len(reqs), nneg, unparsed))
if not reqs:
    sys.exit(2)
print('fenetre %s -> %s' % (hms(reqs[0][0]), hms(reqs[-1][1])))

by_coll = collections.Counter(r[2] for r in reqs)
n_ws = sum(v for k, v in by_coll.items() if k.startswith('ws-'))
print('\nscroll par collection (top 8) -- collections ws-* : %d (%.0f%%)' % (n_ws, 100.0 * n_ws / len(reqs)))
for k, v in by_coll.most_common(8):
    print('  %-34s %6d' % (k, v))

# series par collection : nouvelle serie si l'ecart au debut depasse GAP
series = []
last_end = {}
cur = {}
for r in reqs:
    coll = r[2]
    if coll in last_end and r[0] - last_end[coll] <= GAP:
        series[cur[coll]].append(r)
    else:
        series.append([r])
        cur[coll] = len(series) - 1
    last_end[coll] = r[1]

big = [s for s in series if len(s) >= MIN_PAGES]
print('\nseries >= %d pages : %d (sur %d) -- %d pages, %.0f%% des scroll' % (
    MIN_PAGES, len(big), len(series), sum(len(s) for s in big),
    100.0 * sum(len(s) for s in big) / len(reqs)))
print('  %-28s %-9s %-9s %5s %7s %7s %7s %4s %7s  %-6s %s' % (
    'collection', 'debut', 'fin', 'pages', 'duree_s', 'somme_s', 'max_s', '5xx', 'octets', 'nature', 'client'))
for s in big:
    durs = [r[6] for r in s if r[6] is not None] or [0.0]
    med = statistics.median(r[4] for r in s)
    kind = '>5kB' if med >= 5000 else ('vide' if med <= 200 else 'autre')
    uas = collections.Counter(r[5] for r in s)
    print('  %-28s %-9s %-9s %5d %7.1f %7.1f %7.2f %4d %7d  %-6s %s%s' % (
        s[0][2], hms(s[0][0])[:8], hms(s[-1][1])[:8], len(s), s[-1][1] - s[0][0], sum(durs), max(durs),
        sum(1 for r in s if r[3] >= 500), med, kind, uas.most_common(1)[0][0],
        '' if len(uas) == 1 else ' (+%d clients)' % (len(uas) - 1)))

# rythme par 10 minutes, toutes collections
buck = collections.Counter()
bdur = collections.Counter()
bcoll = collections.defaultdict(set)
for r in reqs:
    b = int(r[1] // 600) * 600
    buck[b] += 1
    bdur[b] += r[6] or 0.0
    bcoll[b].add(r[2])
print('\npar 10 min : scroll / secondes de temps moteur scroll / collections distinctes')
for b in sorted(buck):
    print('  %s  n=%5d  duree=%7.1f s  colls=%2d' % (hms(b)[:8], buck[b], bdur[b], len(bcoll[b])))
