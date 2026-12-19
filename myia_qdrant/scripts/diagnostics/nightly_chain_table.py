"""Tableau par nuit : build de la nightly, chaine de requetes vecteur qui la suit, defauts autour.

usage: python nightly_chain_table.py [--archive-dir DIR] [--extra LOG ...] [--collection NAME]
                                     [--chain-from HH:MM] [--chain-to HH:MM]
                                     [--window-sec N] [--rest-hours H]

    --archive-dir  dossier des dumps d'acces archives (defaut D:/qdrant-backups/access-logs) ;
                   chaque *.log.gz y est lu, les lignes en double se deduisent
    --extra        dump(s) complementaire(s), en clair (ex. le dump du cycle en cours)
    --chain-from / --chain-to  bornes (UTC) de la fenetre ou l'on cherche, chaque nuit,
                   la premiere requete vecteur  (defaut 01:30 / 01:45)
    --window-sec   duree de la fenetre d'association, apres le debut de la chaine (defaut 300)
    --rest-hours   duree de la fenetre de reference, apres la fenetre d'association (defaut 4)

Pourquoi cet instrument (mesure du 19/12, dossier 10.46) : le premier defaut de la collection
tombait a 01:37Z plusieurs nuits de suite, vingt minutes apres le debut du build du cliche
(01:17Z). Deux lectures etaient possibles : le build degrade le moteur a +20 min, ou un client
planifie cherche a heure fixe. Seul un tableau par NUIT les separe : la date de debut de la
chaine de requetes vecteur, son ecart au debut du build, et le taux de defauts autour.

Trois pieges que cet instrument rend visibles :
  - une ligne d'acces est datee par sa FIN : le debut d'une requete = fin - duree. Dater le
    defaut par sa fin fausse son rang d'autant que la reponse ete lente (30 s sur un 500) ;
  - les appels a /snapshots sont ceux de la passe de nuit, pas du trafic client : ils sont
    exclus des defauts et comptes a part ;
  - deux planifications quotidiennes se suivent TOUJOURS du meme ecart : un ecart constant ne
    prouve aucun lien de cause, il nomme deux horloges.

Defaut = 5xx ou reponse > 5 s, tout trafic client de la collection.
Lecture seule : aucun fichier n'est ecrit, aucune requete n'est emise vers le moteur.
Les sondes de la lane (Referer lane-sweep-probe) sont exclues ; l'e2e (curl) et le KPI ne
portent pas ce referer et restent dans le compte (a 01:30-01:45Z, la lane n'en emet pas).
"""
import argparse
import collections
import glob
import gzip
import os
import re
import sys
from datetime import datetime, timedelta

LINE = re.compile(
    r'^(\S+?)Z\s+\S+\s+\S+:\s+\S+\s+"(\w+) (\S+) HTTP/[\d.]+"\s+(\d{3})\s+(\d+)\s+'
    r'"([^"]*)"\s+"([^"]*)"\s+([\d.]+)'
)
SNAPSHOT_MARK = 'Creating collection snapshot '

p = argparse.ArgumentParser(description='tableau par nuit : build, chaine vecteur, defauts')
p.add_argument('--archive-dir', default='D:/qdrant-backups/access-logs')
p.add_argument('--extra', nargs='*', default=[])
p.add_argument('--collection', default='roo_tasks_semantic_index')
p.add_argument('--chain-from', default='01:30')
p.add_argument('--chain-to', default='01:45')
p.add_argument('--window-sec', type=int, default=300)
p.add_argument('--rest-hours', type=float, default=4.0)
a = p.parse_args()

needle = '/collections/%s/' % a.collection
paths = sorted(glob.glob(os.path.join(a.archive_dir, '*.log.gz')))
for ext in a.extra:
    paths += sorted(glob.glob(ext)) or [ext]

reqs = {}      # cle = ligne entiere (deduction des dumps qui se recouvrent)
builds = []    # debuts de build du cliché de la collection
snap_lines = collections.Counter()
files_read = 0
for path in paths:
    if not os.path.isfile(path):
        print('absent: %s' % path, file=sys.stderr)
        continue
    opener = gzip.open if path.endswith('.gz') else open
    with opener(path, 'rt', encoding='utf-8', errors='replace') as f:
        for line in f:
            if SNAPSHOT_MARK in line:
                if a.collection + '-' in line:
                    builds.append(datetime.fromisoformat(line[:19]))
                continue
            if needle not in line:
                continue
            m = LINE.match(line.rstrip('\n'))
            if not m or 'lane-sweep-probe' in m.group(6):
                continue
            if '/snapshots' in m.group(3):
                snap_lines['exclus'] += 1
                continue
            reqs[m.group(0)] = 1
    files_read += 1

recs = []
for key in reqs:
    ts, verb, uri, status, size, referer, ua, dur = LINE.match(key).groups()
    if verb == 'POST' and ('/points/query' in uri or '/points/search' in uri):
        kind = 'vector'
    elif verb == 'PUT':
        kind = 'PUT'
    elif 'scroll' in uri:
        kind = 'scroll'
    elif 'count' in uri:
        kind = 'count'
    else:
        kind = 'other'
    end = datetime.fromisoformat(ts[:19])
    d = float(dur)
    recs.append((end - timedelta(seconds=d), end, kind, int(status), d, ua))
recs.sort()

if not recs:
    print('aucune requete')
    raise SystemExit(2)

h0, m0 = (int(x) for x in a.chain_from.split(':'))
h1, m1 = (int(x) for x in a.chain_to.split(':'))
cfrom, cto = timedelta(hours=h0, minutes=m0), timedelta(hours=h1, minutes=m1)
win = timedelta(seconds=a.window_sec)
rest = timedelta(hours=a.rest_hours)


def faulty(r):
    return r[3] >= 500 or r[4] > 5.0


def family(ua):
    """Nom court de la famille du client (le conteneur ne voit qu'une adresse client)."""
    low = ua.lower()
    if low.startswith('qdrant-js'):
        return 'qdrant-js'
    if low.startswith('python-urllib'):
        return 'vigie-python'
    if low.startswith('curl'):
        return 'curl'
    return ua[:16] or '-'


def hhmmss(t):
    return t.strftime('%H:%M:%S')


print('fichiers lus: %d | requetes client de la collection (dedupliquees): %d | debut(s) de build: %d | '
      'lignes /snapshots exclues: %d' % (files_read, len(recs), len(builds), snap_lines['exclus']))
print('periode: %s -> %s (UTC)' % (recs[0][0].strftime('%Y-%m-%d %H:%M:%S'), recs[-1][0].strftime('%Y-%m-%d %H:%M:%S')))
print()
print('nuit   | build    | chaine (debut 1re requete vecteur) n familles | ecart build (s) | '
      'defauts [chaine-60 s ; chaine+%d s] | reste du build [+%d s ; +%.0f h] | couverture 00:30-01:30Z'
      % (a.window_sec, a.window_sec, a.rest_hours))

days = sorted(set(r[0].strftime('%Y-%m-%d') for r in recs))
tot = collections.Counter()
for day in days:
    d0 = datetime.strptime(day, '%Y-%m-%d')
    chain = [r for r in recs if d0 + cfrom <= r[0] < d0 + cto and r[2] == 'vector']
    if not chain:
        continue
    cs = min(r[0] for r in chain)
    before = [b for b in builds if cs - timedelta(minutes=60) <= b <= cs]
    build = max(before) if before else None
    in_win = [r for r in recs if cs - timedelta(seconds=60) <= r[0] <= cs + win]
    bad_win = [r for r in in_win if faulty(r)]
    in_rest = [r for r in recs if cs + win <= r[0] < cs + rest]
    bad_rest = [r for r in in_rest if faulty(r)]
    cover = sum(1 for r in recs if d0 + timedelta(minutes=30) <= r[0] < d0 + timedelta(minutes=90))
    rest_h = a.rest_hours - a.window_sec / 3600.0
    tot['nights'] += 1
    tot['chain'] += len(chain)
    tot['win'] += len(bad_win)
    tot['rest'] += len(bad_rest)
    tot['cover'] += cover
    by_kind = dict(sorted(collections.Counter(r[2] for r in bad_win).items()))
    families = '+'.join(sorted(set(family(r[5]) for r in chain)))
    gap = '%+d' % round((cs - build).total_seconds()) if build else '-'
    print('%s | %s | %s n=%-2d %-22s | %5s | %3d %-44s | %6.1f/h (%4d / %.2f h) | %d' % (
        day[5:], hhmmss(build) if build else 'none', hhmmss(cs), len(chain), families[:22], gap,
        len(bad_win), str(by_kind)[:44],
        len(bad_rest) / rest_h, len(bad_rest), rest_h,
        cover))

if not tot['nights']:
    print('(aucune nuit avec une requete vecteur entre %s et %sZ)' % (a.chain_from, a.chain_to))
    raise SystemExit(0)

win_h = tot['nights'] * (a.window_sec + 60) / 3600.0
rest_h = tot['nights'] * (a.rest_hours - a.window_sec / 3600.0)
print()
print('TOTAL nuits=%d | chaine: %d requetes vecteur | fenetre d association: %d defauts en %.1f min = %.1f/h | '
      'reste du build: %d defauts en %.1f h = %.1f/h | rapport x%.1f' % (
          tot['nights'], tot['chain'], tot['win'], win_h * 60, tot['win'] / win_h,
          tot['rest'], rest_h, tot['rest'] / rest_h,
          (tot['win'] / win_h) / (tot['rest'] / rest_h) if tot['rest'] else float('inf')))
