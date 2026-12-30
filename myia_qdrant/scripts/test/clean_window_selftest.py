"""Auto-test de clean_window.py (lecture seule, journal factice sur stdin).

Trois cas verifies :
  A) une fenetre SANS defaut qui CONTIENT une requete vecteur -> le rappel
     « 0 requete vecteur = la fenetre ne prouve rien » ne doit PAS etre imprime
     (piege mesure le 30/12 : la ligne etait inconditionnelle) ;
  B) une fenetre SANS defaut SANS requete vecteur -> le rappel DOIT etre imprime ;
  C) un defaut (500) borne la fenetre -> la fenetre ne doit pas le traverser.

usage: python myia_qdrant/scripts/test/clean_window_selftest.py
"""
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOOL = HERE.parent / 'diagnostics' / 'clean_window.py'
COLL = 'roo_tasks_semantic_index'
REMINDER = 'ne prouve rien'

fails = []
total = 0


def check(name, cond, detail=''):
    global total
    total += 1
    print('%-58s %s %s' % (name, 'OK' if cond else 'ECHEC', detail))
    if not cond:
        fails.append(name)


def line(ts, method, path, status=200, size=85, ua='qdrant-js/1.20.0', dur=0.100):
    return ('%s  INFO actix_web::middleware::logger: 172.18.0.1 "%s %s HTTP/1.1" %d %d "-" "%s" %.6f'
            % (ts, method, path, status, size, ua, dur))


def run(lines):
    p = subprocess.run([sys.executable, str(TOOL), COLL],
                       input='\n'.join(lines) + '\n', capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


base = '/collections/%s' % COLL
scroll = base + '/points/scroll'
query = base + '/points/query'
put = base + '/points?wait=false'

# A) fenetre propre AVEC requete vecteur
out = run([
    line('2026-12-30T06:00:00.000000Z', 'POST', scroll, dur=0.100),
    line('2026-12-30T06:01:00.000000Z', 'POST', query, dur=0.420),
    line('2026-12-30T06:02:00.000000Z', 'PUT', put, dur=0.050),
])[1]
check('A1 fenetre propre : requetes vecteur = 1', 'requetes vecteur dans la fenetre: 1' in out)
check('A2 fenetre propre AVEC vecteur : pas de rappel', REMINDER not in out)
check('A3 fenetre propre : defauts = 0', 'defauts (5xx ou >5s): 0' in out)

# B) fenetre propre SANS requete vecteur
out = run([
    line('2026-12-30T06:00:00.000000Z', 'POST', scroll, dur=0.100),
    line('2026-12-30T06:01:00.000000Z', 'PUT', put, dur=0.050),
])[1]
check('B1 fenetre propre : requetes vecteur = 0', 'requetes vecteur dans la fenetre: 0' in out)
check('B2 fenetre propre SANS vecteur : rappel imprime', REMINDER in out)

# C) un 500 borne la fenetre
out = run([
    line('2026-12-30T06:00:00.000000Z', 'POST', scroll, dur=0.100),
    line('2026-12-30T06:01:00.000000Z', 'POST', query, status=500, dur=0.100),
    line('2026-12-30T06:02:00.000000Z', 'PUT', put, dur=0.050),
])[1]
check('C1 un defaut compte', 'defauts (5xx ou >5s): 1' in out)
m = re.search(r'plus longue fenetre SANS defaut \(tout le trafic\): ([0-9.]+) min', out)
check('C2 la fenetre est bornee par le defaut', bool(m) and float(m.group(1)) < 2.0,
      '(%s min)' % (m.group(1) if m else '?'))
check('C3 la fenetre ne contient pas le defaut', 'requetes vecteur dans la fenetre: 0' in out)

# D) journal vide -> exit 2
rc, out, _ = run([])
check('D1 journal vide : exit 2', rc == 2, '(rc=%d)' % rc)

print('\n%d verification(s), %d echec(s)' % (total, len(fails)))
if fails:
    for f in fails:
        print('  ECHEC:', f)
    raise SystemExit(1)
raise SystemExit(0)
