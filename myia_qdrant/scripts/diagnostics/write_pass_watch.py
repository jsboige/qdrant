# -*- coding: utf-8 -*-
"""Surveillance d'une passe d'ecriture annoncee sur le moteur (lecture seule).

Contexte : une lane annonce une passe d'ecriture en lots sur une collection
`ws-*` et demande a la lane qdrant de surveiller les ecritures lentes et de
signaler toute degradation. L'outil poste, toutes les N secondes, un etat du
moteur sur TOUTE l'instance, et sort en code 3 si un defaut est vu.

But : etre capable de se declencher (pas seulement de regarder).
Sorties surveillees sur le journal d acces du conteneur :
  - PUT > 60 s            (lente anormale, tous collections)
  - PUT 400               (ecriture NON ACQUITTEE : chemin Timeout -> 400)
  - PUT 408               (horloges epuisees)
  - PUT 5xx               (erreur moteur)
  - lecture > 5 s ou 5xx sur la collection cible de la lane

usage:
  python write_pass_watch.py [minutes] [interval_s] [report_file]
  python write_pass_watch.py --selftest

Codes de sortie :
  0 = fenetre terminee, aucune degradation
  3 = degradation detectee (signaler a l ecrivain : lot a arreter)
  1 = instrument en echec (rien n est mesure)
  4 = auto-test en echec

Le journal d acces est lu par `docker logs qdrant_production` (jamais de secret
sur une ligne de commande ; aucune cle n est lue ici).
"""
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timezone

LINE = re.compile(r'^(\S+?)Z\s+\S+\s+\S+:\s+\S+\s+"(\w+) (\S+) HTTP/[\d.]+"\s+(\d{3})\s+(\d+)\s+"([^"]*)"\s+"([^"]*)"\s+([\d.]+)')
TARGET = 'roo_tasks_semantic_index'
SLOW_PUT = 60.0
SLOW_READ = 5.0

_lines = []


def emit(text):
    stamp = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    line = '[%s] %s' % (stamp, text)
    _lines.append(line)
    print(line, flush=True)


def classify(data):
    """Compteurs de defaut sur un journal d acces complet."""
    c = {'put_total': 0, 'put_slow': 0, 'put_600': 0, 'put_400': 0, 'put_408': 0,
         'put_5xx': 0, 'read_total': 0, 'read_defect': 0, 'read_5xx': 0}
    worst = []
    for raw in data.splitlines():
        m = LINE.match(raw.strip())
        if not m:
            continue
        meth, path, st, dur = m.group(2), m.group(3), int(m.group(4)), float(m.group(8))
        if meth == 'PUT' and path.split('?')[0].endswith('/points'):
            c['put_total'] += 1
            if dur > 5:
                c['put_slow'] += 1
            if dur > SLOW_PUT:
                c['put_600'] += 1
                worst.append((dur, path.split('?')[0], st))
            if st == 400:
                c['put_400'] += 1
            elif st == 408:
                c['put_408'] += 1
            elif st >= 500:
                c['put_5xx'] += 1
        if ('/collections/%s' % TARGET) in path and meth in ('GET', 'POST'):
            c['read_total'] += 1
            if dur > SLOW_READ:
                c['read_defect'] += 1
            if st >= 500:
                c['read_5xx'] += 1
    c['worst'] = sorted(worst, reverse=True)[:5]
    return c


def degraded(c):
    return bool(c['put_600'] or c['put_400'] or c['put_408'] or c['put_5xx'] or c['read_5xx'])


def read_logs(seconds):
    """Journal des `seconds` dernieres secondes (fenetre glissante)."""
    fake = os.environ.get('WATCH_FAKE_LOG')
    if fake and os.path.exists(fake):
        with open(fake, 'r', encoding='utf-8', errors='replace') as fh:
            return fh.read()
    out = subprocess.run(['docker', 'logs', 'qdrant_production', '--since', '%ds' % seconds],
                         capture_output=True, text=True, timeout=240)
    return out.stdout or (out.stderr or '')


def synthetic_line(ts, meth, path, st, size, ua, dur):
    return ('%sZ  INFO actix_web::middleware::logger: 172.18.0.1 "%s %s HTTP/1.1" %d %d "-" "%s" %.3f'
            % (ts, meth, path, st, size, ua, dur))


def selftest():
    """Controle negatif : l instrument DOIT voir les defauts qu on lui donne."""
    ok = True
    lines = [
        synthetic_line('2026-01-01T00:00:00.100000', 'PUT', '/collections/ws-x/points?wait=true', 200, 97, 'Python-urllib/3.11', 12.5),
        synthetic_line('2026-01-01T00:00:01.100000', 'PUT', '/collections/ws-x/points?wait=false', 400, 95, 'Python-urllib/3.11', 95.25),
        synthetic_line('2026-01-01T00:00:02.100000', 'PUT', '/collections/%s/points?wait=true' % TARGET, 408, 95, 'qdrant-js/1.20.0', 70.1),
        synthetic_line('2026-01-01T00:00:03.100000', 'POST', '/collections/%s/points/search' % TARGET, 500, 120, 'qdrant-js/1.20.0', 61.0),
        synthetic_line('2026-01-01T00:00:04.100000', 'POST', '/collections/%s/points/search' % TARGET, 200, 85, 'qdrant-js/1.20.0', 0.4),
        synthetic_line('2026-01-01T00:00:05.100000', 'GET', '/collections/%s' % TARGET, 200, 700, 'qdrant-js/1.20.0', 0.2),
    ]
    c = classify('\n'.join(lines) + '\n')
    checks = [
        ('PUT total = 3', c['put_total'] == 3),
        ('PUT > 60 s = 2', c['put_600'] == 2),
        ('PUT 400 = 1', c['put_400'] == 1),
        ('PUT 408 = 1', c['put_408'] == 1),
        ('lectures cible = 3', c['read_total'] == 3),
        ('lecture > 5 s = 1', c['read_defect'] == 1),
        ('lecture 5xx = 1', c['read_5xx'] == 1),
        ('degradation detectee', degraded(c) is True),
        ('la plus lente est listee', c['worst'] and c['worst'][0][0] == 95.25),
    ]
    clean = classify(synthetic_line('2026-01-01T00:00:06.100000', 'PUT', '/collections/ws-x/points', 200, 79, 'qdrant-js/1.20.0', 1.2) + '\n')
    checks.append(('un PUT sain ne degrade pas', degraded(clean) is False))
    checks.append(('un PUT sain compte', clean['put_total'] == 1))
    for label, res in checks:
        emit('auto-test %-34s : %s' % (label, 'OK' if res else 'ECHEC'))
        ok = ok and res
    emit('auto-test : %d/%d' % (sum(1 for _, r in checks if r), len(checks)))
    return ok


def main(argv):
    minutes = int(argv[0]) if len(argv) > 0 else 90
    interval = int(argv[1]) if len(argv) > 1 else 300
    report = argv[2] if len(argv) > 2 else None
    deadline = time.time() + minutes * 60
    first = True
    bad = False
    while True:
        try:
            data = read_logs(interval + 60)
        except Exception as exc:
            emit('SCAN-ERROR : rien n est mesure (%r)' % (exc,))
            return 1
        if not data.strip():
            emit('SCAN-ERROR : journal vide ; rien n est mesure')
            return 1
        c = classify(data)
        label = 'REFERENCE' if first else 'PASS'
        emit('%s (fenetre %ds) : PUT n=%d (>5s=%d, >60s=%d, 400=%d, 408=%d, 5xx=%d) | lectures %s : n=%d defaut=%d 5xx=%d'
             % (label, interval + 60, c['put_total'], c['put_slow'], c['put_600'], c['put_400'],
                c['put_408'], c['put_5xx'], TARGET, c['read_total'], c['read_defect'], c['read_5xx']))
        for d, p, s in c['worst']:
            emit('  PUT > %.0f s : %.1f s  status=%d  %s' % (SLOW_PUT, d, s, p))
        if degraded(c):
            bad = True
            emit('DEGRADATION : lot a arreter par l ecrivain ; details ci-dessus')
        first = False
        if time.time() >= deadline:
            break
        time.sleep(interval)
    emit('FIN de la fenetre de surveillance (%d min) : degradation=%s' % (minutes, bad))
    if report:
        with open(report, 'w', encoding='utf-8') as fh:
            fh.write('\n'.join(_lines) + '\n')
    return 3 if bad else 0


if __name__ == '__main__':
    if '--selftest' in sys.argv:
        sys.exit(0 if selftest() else 4)
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    sys.exit(main(args))
