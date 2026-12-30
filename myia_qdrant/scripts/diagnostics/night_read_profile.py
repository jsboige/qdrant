"""Profil de lecture par NUIT, d'une collection, sur un corpus de journaux archives (lecture seule).

usage: python night_read_profile.py --collection NAME [--archive-dir DIR] [--extra LOG ...]
                                     [--from-hour HH] [--to-hour HH]
                                     [--chain-from HH:MM] [--chain-to HH:MM]
                                     [--protocol-from HH:MM] [--protocol-to HH:MM]
                                     [--out FILE] [--csv]

Pourquoi cet instrument (30/12/2026, issue roo-extensions #5526) : la question posee est
« depuis le deplacement du tir d'evaluation, tes nuits sont-elles sans l'episode de lectures
lentes ? ». Un tableau par nuit, avec la COUVERTURE de chaque nuit, repond a la question ;
un souvenir du dernier cycle ne la repond pas ([[feedback_fixed_gap_two_clocks]]).

Ce que rend la table, par nuit (nuit = [D from-hour:00Z, D to-hour:00Z], D = date UTC) :
  - couverture   : nombre de requetes de la collection vues dans la nuit (0 = nuit NON MESURABLE,
                   pas « nuit sans defaut ») ;
  - lectures     : n, defauts (5xx ou > 5 s), 5xx, > 5 s ;
  - vecteur      : n requetes `POST .../points/query`, dont > 5 s ;
  - chaine       : heure de la 1re requete vecteur dans [chain-from, chain-to] et familles de UA ;
  - fenetre propre: plus longue fenetre sans AUCUN defaut (tout trafic de la collection) dans la
                   nuit, avec le nombre de requetes vecteur qu'elle contient (une fenetre propre
                   sans requete vecteur ne prouve rien) ;
  - ecritures    : n ecritures (PUT points / PUT index / POST payload), dont > 5 s ;
  - defauts [P]  : defauts dont le DEBUT tombe dans la fenetre de protocole [protocol-from,
                   protocol-to] (defaut 01:37-01:43Z, la fenetre de lecture de l'issue #5526) ;
  - 1er defaut   : le premier defaut de la nuit (heure de debut, type, statut, famille de UA).

Regles de lecture :
  - une ligne d'acces est datee a sa FIN ; le debut = fin - duree. Les defauts sont dates par
    leur DEBUT (sinon une reponse lente se voit attribuer la mauvaise heure) ;
  - les appels a /snapshots sont la passe de nuit, pas du trafic client : exclus ;
  - les sondes de la lane (Referer lane-sweep-probe) sont exclues ;
  - les sondes de la lane sur `POST .../points/search` sont exclues PAR LEUR CLIENT : `curl/`
    (l'e2e de la lane) et `PowerShell` (le script de sweep). Mesure 30/12 sur l'archive : les
    47 requetes `curl` DEFECTUEUSES sont toutes des `POST points/search` (l'e2e), et la famille
    PowerShell (247 requetes) n'a qu'un seul defaut, du meme type ; sans cette exclusion, ces
    sondes fermaient des fenetres « propres » qui sont en fait du trafic client ;
  - les doublons (meme ligne rejouee dans deux dumps) sont dedupliques ;
  - une nuit sans dump est **non mesurable** : elle est rendue telle quelle, jamais « propre ».

⚠ Les fins de chemin REELES portent une chaine de requete (`PUT .../points?wait=false`) : la
classification se fait sur le chemin SANS la chaine de requete, jamais sur le chemin brut.
Mesure 30/12 : sur 72 h de journal reel, `PUT points?wait=` = 14 553 requetes dont 529 defauts
(5xx ou > 5 s) — un test `endswith('/points')` les laissait TOUTES hors du profil, et les
fenetres « propres » etaient alors surestimees. C'est l'auto-test qui l'a vu.

Lecture seule : aucun fichier n'est ecrit (sauf --out), aucune requete n'est emise vers le moteur.
"""
import argparse
import gzip
import os
import re
import sys
from datetime import datetime, timedelta

LINE = re.compile(r'^(\S+?)Z\s+\S+\s+\S+:\s+\S+\s+"(\w+) (\S+) HTTP/[\d.]+"\s+(\d{3})\s+(\d+)\s+"([^"]*)"\s+"([^"]*)"\s+([\d.]+)')

# Lecture : fin de chemin -> nature. Ecriture : (methode, fin de chemin) -> nature.
READ_TAILS = {
    'points/scroll': 'scroll',
    'points/count': 'count',
    'points/query': 'query',
    'points/search': 'search',
    'points': 'retrieve',
}
WRITE_TAILS = {
    ('PUT', 'points'): 'PUT-points',
    ('PUT', 'index'): 'PUT-index',
    ('POST', 'points/payload'): 'POST-payload',
}
WRITE_KINDS = set(WRITE_TAILS.values())


def parse_line(line, coll_prefix):
    """Rend (debut, fin, statut, duree, nature, UA, chemin) ou None."""
    m = LINE.match(line.strip())
    if not m:
        return None
    end = datetime.fromisoformat(m.group(1)[:19])
    meth, path = m.group(2), m.group(3)
    if coll_prefix not in path:
        return None
    if '/snapshots' in path:                      # passe de nuit, pas du trafic client
        return None
    if 'lane-sweep-probe' in m.group(6):          # sonde de la lane
        return None
    st, dur = int(m.group(4)), float(m.group(8))
    base, _, _query = path.partition('?')         # le chemin reel porte une chaine de requete
    if not base.startswith(coll_prefix):
        return None
    tail = base[len(coll_prefix):]
    # SONDES DE LA LANE : l'e2e (`curl`) et le script de sweep (PowerShell) interrogent
    # `POST /points/search` sans porter de Referer ; leur lenteur ne dit rien du trafic client.
    # Mesure 30/12 sur l'archive : 47 defauts `curl` sur 47 requetes `POST points/search`, tous
    # a eux (l'e2e), et 1 defaut PowerShell du meme type sur 247 requetes de la famille.
    if tail == 'points/search' and (m.group(7).startswith('curl/') or 'PowerShell' in m.group(7)):
        return None
    if meth == 'POST' and tail in READ_TAILS:
        kind = READ_TAILS[tail]
    elif (meth, tail) in WRITE_TAILS:
        kind = WRITE_TAILS[(meth, tail)]
    else:
        return None
    return (end - timedelta(seconds=dur), end, st, dur, kind, m.group(7), path)


def iter_lines(paths):
    for p in paths:
        if p.endswith('.gz'):
            with gzip.open(p, 'rt', encoding='utf-8', errors='replace') as fh:
                for line in fh:
                    yield line
        else:
            with open(p, 'r', encoding='utf-8', errors='replace') as fh:
                for line in fh:
                    yield line


def fam(ua):
    if ua.startswith('qdrant-js'):
        return 'qdrant-js'
    if ua.startswith('Python-urllib'):
        return 'vigie-python'
    if ua.startswith('curl'):
        return 'curl'
    if 'po2026' in ua:
        return 'vigie-po2026'
    return ua.split('/')[0][:18] or '?'


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--collection', required=True)
    ap.add_argument('--archive-dir', default='D:/qdrant-backups/access-logs')
    ap.add_argument('--extra', action='append', default=[])
    ap.add_argument('--from-hour', type=int, default=0)
    ap.add_argument('--to-hour', type=int, default=6)
    ap.add_argument('--chain-from', default='01:30')
    ap.add_argument('--chain-to', default='01:45')
    ap.add_argument('--protocol-from', default='01:37')
    ap.add_argument('--protocol-to', default='01:43')
    ap.add_argument('--min-coverage', type=int, default=50,
                    help='requetes en dessous desquelles la nuit est rendue NON MESURABLE')
    ap.add_argument('--out', default=None)
    ap.add_argument('--csv', action='store_true')
    args = ap.parse_args()

    C = '/collections/%s/' % args.collection
    paths = []
    if os.path.isdir(args.archive_dir):
        paths += sorted(os.path.join(args.archive_dir, f) for f in os.listdir(args.archive_dir)
                        if f.startswith('access_') and f.endswith('.log.gz'))
    paths += [p for p in args.extra if os.path.exists(p)]

    seen = set()
    rows = []
    for line in iter_lines(paths):
        r = parse_line(line, C)
        if r is None:
            continue
        key = (r[0].isoformat(), r[1].isoformat(), r[2], r[3], r[4], r[5], r[6])
        if key in seen:
            continue
        seen.add(key)
        rows.append(r)
    rows.sort(key=lambda r: (r[0], r[1]))

    ch_f = datetime.strptime(args.chain_from, '%H:%M').time()
    ch_t = datetime.strptime(args.chain_to, '%H:%M').time()
    pr_f = datetime.strptime(args.protocol_from, '%H:%M').time()
    pr_t = datetime.strptime(args.protocol_to, '%H:%M').time()

    nights = {}
    for r in rows:
        d = r[0].date()
        if args.from_hour <= r[0].hour < args.to_hour:
            nights.setdefault(d, []).append(r)

    lines_out = []
    if args.csv:
        lines_out.append('nuit,couverture,lectures_n,lectures_defauts,5xx,plus5s,vecteur_n,vecteur_plus5s,'
                         'chaine_1re,chaine_familles,fenetre_propre_min,fenetre_vecteur,ecritures_n,ecritures_plus5s,'
                         'mesurable,defauts_protocole,premier_defaut')
    else:
        lines_out.append('nuit   | couv | lect n/def  5xx  >5s | vect n >5s | chaine (1re vecteur) | '
                         'fenetre propre (min, vect dedans) | ecrit n >5s | mesurable | '
                         'defauts [%s-%s] | 1er defaut' % (args.protocol_from, args.protocol_to))
        lines_out.append('-' * 200)

    for d in sorted(nights):
        rs = nights[d]
        covers = len(rs)
        reads = [r for r in rs if r[4] not in WRITE_KINDS]
        writes = [r for r in rs if r[4] in WRITE_KINDS]
        vectors = [r for r in reads if r[4] == 'query']
        rdef = [r for r in reads if r[2] >= 500 or r[3] > 5]
        wdef = [r for r in writes if r[2] >= 500 or r[3] > 5]
        vdef = [r for r in vectors if r[2] >= 500 or r[3] > 5]
        measurable = covers >= args.min_coverage

        # chaine : 1re requete vecteur (par son DEBUT) dans la fenetre [chain-from, chain-to]
        chain = None
        for r in vectors:
            if ch_f <= r[0].time() <= ch_t:
                chain = r
                break
        chain_fams = sorted({fam(r[5]) for r in vectors if ch_f <= r[0].time() <= ch_t})

        # fenetre de protocole : defauts dont le debut tombe dedans
        pdef = [r for r in rs if (r[2] >= 500 or r[3] > 5) and pr_f <= r[0].time() <= pr_t]

        # 1er defaut de la nuit (par son debut)
        alldef = sorted([r for r in rs if r[2] >= 500 or r[3] > 5], key=lambda r: r[0])
        first_def = alldef[0] if alldef else None

        # plus longue fenetre sans defaut, tout trafic, dans la nuit
        bad_times = sorted({r[0] for r in rs if r[2] >= 500 or r[3] > 5})
        best = timedelta(0)
        best_pair = None
        prev = min(r[0] for r in rs)
        for t in bad_times:
            g = t - prev
            if g > best:
                best = g
                best_pair = (prev, t)
            prev = max(prev, t)
        g = max(r[1] for r in rs) - prev
        if g > best:
            best = g
            best_pair = (prev, max(r[1] for r in rs))
        vq_in_best = 0
        if best_pair:
            vq_in_best = sum(1 for r in vectors if best_pair[0] <= r[0] <= best_pair[1])

        chain_txt = ('%s %s' % (chain[0].strftime('%H:%M:%S'), ','.join(chain_fams))) if chain else 'aucune'
        win_txt = ('%.1f min (%s -> %s), %d vect' % (best.total_seconds() / 60,
                                                    best_pair[0].strftime('%H:%M:%S'),
                                                    best_pair[1].strftime('%H:%M:%S'), vq_in_best)
                   if best_pair else 'n/a')
        first_txt = ('%s %s %d %s' % (first_def[0].strftime('%H:%M:%S'), first_def[4], first_def[2],
                                     fam(first_def[5])) if first_def else 'aucun')
        if args.csv:
            lines_out.append('%s,%d,%d,%d,%d,%d,%d,%d,%s,%s,%.1f,%d,%d,%d,%s,%d,%s' % (
                d, covers, len(reads), len(rdef), sum(1 for r in reads if r[2] >= 500),
                sum(1 for r in reads if r[3] > 5), len(vectors), len(vdef),
                chain[0].strftime('%H:%M:%S') if chain else '', '|'.join(chain_fams),
                best.total_seconds() / 60, vq_in_best, len(writes), len(wdef),
                'oui' if measurable else 'NON', len(pdef), first_txt))
        else:
            lines_out.append('%s | %4d | %5d/%-4d %3d %4d | %4d %4d | %-22s | %-46s | %4d %4d | %s | %6d | %s' % (
                d.strftime('%m-%d'), covers, len(reads), len(rdef),
                sum(1 for r in reads if r[2] >= 500), sum(1 for r in reads if r[3] > 5),
                len(vectors), len(vdef), chain_txt, win_txt, len(writes), len(wdef),
                'oui' if measurable else 'NON (couverture < %d)' % args.min_coverage,
                len(pdef), first_txt))

    header = ('fichiers lus: %d | requetes de la collection (dedupliquees): %d | nuits: %d | '
              'fenetre %02d:00Z-%02d:00Z | chaine %s-%s | protocole %s-%s' %
              (len(paths), len(rows), len(nights), args.from_hour, args.to_hour,
               args.chain_from, args.chain_to, args.protocol_from, args.protocol_to))
    out = '\n'.join([header, ''] + lines_out)
    print(out)
    if args.out:
        with open(args.out, 'w', encoding='utf-8', newline='\n') as fh:
            fh.write(out + '\n')
    return 0


if __name__ == '__main__':
    sys.exit(main())
