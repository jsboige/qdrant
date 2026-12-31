# -*- coding: utf-8 -*-
"""Surveillance d'une passe d'ecriture annoncee sur le moteur (lecture seule).

Contexte : une lane annonce une passe d'ecriture en lots sur une collection
`ws-*` et demande a la lane qdrant de surveiller les ecritures lentes et de
signaler toute degradation. L'outil lit, toutes les N secondes, le journal
d'acces du conteneur sur TOUTE l'instance et SORT AU PREMIER DEFAUT (code 3) :
la session qui l'a lance en tache de fond est prevenu a l'instant du defaut,
pas a la fin de la fenetre.

Defauts qui declenchent la sortie immediate (code 3) :
  - ecriture > 60 s       voie d'ecriture bloquee, toutes collections. Une ecriture
                          est un POST/PUT/PATCH/DELETE sur .../points, /points/delete,
                          /points/vectors, /points/payload, /points/batch (routes lues
                          dans openapi/openapi-points.ytt.yaml au tag v1.21.0) ; les
                          lectures en POST (query, scroll, count...) ne comptent pas
  - ecriture wait_timeout `wait=true&timeout=N` answered at >= N - 0.5 s : le code
                          est 200, mais l'horloge du client a epuisee et l'ecriture
                          n'est PAS acquittee (UpdateStatus::WaitTimeout,
                          lib/collection/src/shards/local_shard/shard_ops.rs:198-216
                          au tag v1.21.0 : sans `timeout`, `wait=true` attend sans borne)
  - ecriture 400          ecriture NON ACQUITTEE : chemin Timeout -> 400
  - ecriture 408          horloges epuisees
  - ecriture 5xx          erreur moteur
  - lecture 5xx           sur la collection cible de la lane (chemin exact)
  - lecture en echec      sur la collection cible : statut 408 (le moteur a rendu son
                          erreur de timeout : la requete a ECHOUE) ou 429 (quota).
                          Mesure 30/12 21:50:20Z : un `query?timeout=30` rendu 408 a
                          30,01 s => la recherche semantique a echoue pour ce client.
                          401 et 404 sont EXCLUS : sonde sans cle, collection
                          inexistante -- ce ne sont pas des pannes du service
  - tempete de lectures   plus de READ_STORM lectures > 5 s sur la collection cible
                          dans UN scan ; mesure 30/12 sur 27 h : 15 defauts de lecture
                          en 6 groupes isoles, 5 au plus par fenetre de 360 s, tous
                          en 200 (max 12,17 s) ; un episode en bloc en produit des
                          dizaines. Une requete vecteur froide isolee ne declenche pas.
  - sonde lente          seulement avec --ignore-ua : PROBE_SLOW_TRIP (3) reponses > 5 s de la
                          sonde en UN scan. La charge de la sonde elle-meme n'est plus servie a
                          temps : la lane arrete sa passe.

Chaque scan imprime aussi ce qui ne declenche pas : ecritures > 5 s (n, max), lectures
> 5 s (n, max), lignes d'acces illisibles, ecritures de la collection annoncee, et -- avec
--ignore-ua -- les pages de la sonde (n, lentes, max).

Un scan dont aucune ligne d'acces n'est lisible (docker muet, conteneur arrete,
journal vide) n'est JAMAIS un PASS : « rien n'est mesure ». Deux echecs de suite
sont tolere et le scan suivant couvre le trou ; au troisieme l'outil abandonne
(code 1).

usage:
  python write_pass_watch.py [minutes] [interval_s] [report_file] [--collection <name>] [--ignore-ua <texte>]
  python write_pass_watch.py --selftest

  --collection <name>  la collection de l'ecrivain : son nombre d'ecritures est imprime
                      a chaque scan, pour que le rapport dise si la passe TOURNE
  --ignore-ua <texte>  les lectures de la collection cible dont le client (User-Agent) porte
                      ce texte sont comptees A PART comme « sonde » : une passe de LECTURE de
                      la lane (balayage #5917, 31/12) ne melange pas ses pages au trafic reel.
                      Un 5xx, un 408 ou un 429 de la sonde reste un echec qui declenche ;
                      un PUT de la sonde reste une ecriture.

Codes de sortie :
  0 = fenetre terminee, aucune degradation
  3 = degradation detectee, sortie IMMEDIATE (details dans le rapport ; si le defaut
      est sur la collection de l'ecrivain : lot a arreter par lui ; sinon attribuer
      avant d'arreter)
  1 = rien n'est mesure (instrument en echec, ou fenetre terminee sur un scan illisible)
  4 = auto-test en echec

Le journal d'acces est lu par `docker logs qdrant_production` (jamais de secret
sur une ligne de commande ; aucune cle n est lue ici).
"""
import os
import re
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

LINE = re.compile(r'^(\S+?)Z\s+\S+\s+\S+:\s+\S+\s+"(\w+) (\S+) HTTP/[\d.]+"\s+(\d{3})\s+(\d+)\s+"([^"]*)"\s+"([^"]*)"\s+([\d.]+)\s*$')
TARGET = 'roo_tasks_semantic_index'
SLOW_PUT = 60.0
SLOW_READ = 5.0
READ_STORM = 10
# Avec --ignore-ua : reponses > 5 s de la sonde, en UN scan, qui declenchent (la sonde n'est plus
# servie a temps : sa charge est a arreter). 3 = une page lente isolee ne compte pas, une serie si.
PROBE_SLOW_TRIP = 3
# Statuts de LECTURE qui sont un echec de la requete (pas une panne du service) :
# 408 = erreur de timeout du moteur, 429 = quota. 401/404 exclus (sonde sans cle,
# collection inexistante).
READ_FAIL_STATUS = frozenset((408, 429))
WAIT_TIMEOUT_MARGIN = 0.5
MAX_SCAN_FAILURES = 3
# Sous-chemins de /points qui sont des LECTURES (POST) : openapi/openapi-points.ytt.yaml
# et openapi/openapi-main.ytt.yaml au tag v1.21.0 (scroll, count, query, query/batch,
# query/groups, search/matrix/*). Les lectures en GET sont exclues par le verbe.
READ_SUBPATHS = {'scroll', 'count', 'query', 'search', 'recommend', 'discover',
                 'group', 'groups', 'facet', 'lookup'}

_lines = []
_report = None
_SELFTEST = False


def emit(text):
    stamp = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    line = '[%s] %s%s' % (stamp, '[AUTO-TEST] ' if _SELFTEST else '', text)
    _lines.append(line)
    print(line, flush=True)
    if _report:
        with open(_report, 'a', encoding='utf-8') as fh:
            fh.write(line + '\n')


def collection_of(path):
    parts = path.split('?')[0].split('/')
    return parts[2] if len(parts) >= 3 and parts[1] == 'collections' else '?'


def of_collection(path, name):
    """Chemin exact : /collections/<name> ou /collections/<name>/... (jamais un prefixe)."""
    rest = path.split('?')[0]
    return rest == '/collections/%s' % name or rest.startswith('/collections/%s/' % name)


def is_write(method, path):
    """Ecriture = POST/PUT/PATCH/DELETE sur /collections/<c>/points... dont le sous-chemin n'est pas une lecture.

    Les routes ecrites viennent de openapi/openapi-points.ytt.yaml et openapi/openapi-main.ytt.yaml
    au tag v1.21.0 : /points (POST et PUT), /points/delete, /points/vectors, /points/vectors/delete,
    /points/payload, /points/payload/delete, /points/payload/clear, /points/batch.
    Un ecrivain peut ecrire en POST comme en PUT : ne compter que les PUT aurait manque
    la passe Argumentum du 30/12 13:00Z (104 POST /points, tous 200).
    """
    if method not in ('POST', 'PUT', 'PATCH', 'DELETE'):
        return False
    parts = path.split('?')[0].split('/')
    if len(parts) < 4 or parts[1] != 'collections' or parts[3] != 'points':
        return False
    if len(parts) > 4 and parts[4] in READ_SUBPATHS:
        return False
    return True


def client_timer(path):
    """(wait, timeout) de la chaine de requete ; timeout en secondes ou None."""
    wait, timeout = None, None
    if '?' in path:
        for kv in path.split('?', 1)[1].split('&'):
            if kv.startswith('wait='):
                wait = kv[5:]
            elif kv.startswith('timeout='):
                try:
                    timeout = float(kv[8:])
                except ValueError:
                    timeout = None
    return wait, timeout


def classify(data, writer=None, ignore_ua=None):
    """Compteurs d'un journal d'acces. `measured` = lignes d'acces lues (0 = rien n'est mesure).

    `ignore_ua` : les lectures de la collection cible dont le client porte ce texte sont comptees
    a part (sonde) : n, lentes (> 5 s), max. Leurs echecs (5xx, 408, 429) restent des echecs."""
    c = {'measured': 0, 'access_like': 0, 'unparsed': 0, 'put_total': 0, 'put_slow': 0,
         'put_600': 0, 'put_wait_timeout': 0, 'put_400': 0, 'put_408': 0, 'put_5xx': 0,
         'put_max': 0.0, 'writer_put': 0, 'writer_put_slow': 0,
         'read_total': 0, 'read_defect': 0, 'read_5xx': 0, 'read_fail': 0, 'read_max': 0.0,
         'probe_total': 0, 'probe_slow': 0, 'probe_max': 0.0}
    worst, read_worst = [], []
    for raw in data.splitlines():
        if 'HTTP/' not in raw:
            continue
        c['access_like'] += 1
        m = LINE.match(raw.strip())
        if not m:
            c['unparsed'] += 1
            continue
        c['measured'] += 1
        ts, method, path, st = m.group(1), m.group(2), m.group(3), int(m.group(4))
        dur = float(m.group(8))
        if is_write(method, path):
            c['put_total'] += 1
            c['put_max'] = max(c['put_max'], dur)
            if dur > 5:
                c['put_slow'] += 1
            wait, timer = client_timer(path)
            reasons = []
            if dur > SLOW_PUT:
                c['put_600'] += 1
                reasons.append('>%.0f s' % SLOW_PUT)
            if wait == 'true' and timer is not None and dur >= timer - WAIT_TIMEOUT_MARGIN:
                c['put_wait_timeout'] += 1
                reasons.append('wait_timeout')
            if st == 400:
                c['put_400'] += 1
                reasons.append('400')
            elif st == 408:
                c['put_408'] += 1
                reasons.append('408')
            elif st >= 500:
                c['put_5xx'] += 1
                reasons.append('5xx')
            if reasons:
                worst.append((dur, ts, st, collection_of(path), method, path[:200], '+'.join(reasons)))
            if writer and of_collection(path, writer):
                c['writer_put'] += 1
                if dur > 5:
                    c['writer_put_slow'] += 1
        if of_collection(path, TARGET) and method in ('GET', 'POST'):
            probe = bool(ignore_ua) and ignore_ua in m.group(7)
            fail = st >= 500 or st in READ_FAIL_STATUS
            if probe:
                # une sonde de la lane : comptee a part, ses pages lentes ne sont pas le trafic reel
                c['probe_total'] += 1
                c['probe_max'] = max(c['probe_max'], dur)
                if dur > SLOW_READ:
                    c['probe_slow'] += 1
                if fail:
                    read_worst.append((dur, ts, st, path[:200], m.group(7)))
            else:
                c['read_total'] += 1
                c['read_max'] = max(c['read_max'], dur)
                if dur > SLOW_READ:
                    c['read_defect'] += 1
                    read_worst.append((dur, ts, st, path[:200], m.group(7)))
                elif fail:
                    read_worst.append((dur, ts, st, path[:200], m.group(7)))
            if fail:
                c['read_fail'] += 1
            if st >= 500:
                c['read_5xx'] += 1
    c['worst'] = sorted(worst, reverse=True)[:8]
    c['read_worst'] = sorted(read_worst, reverse=True)[:8]
    return c


def degraded(c):
    """Un seul defaut suffit : l'outil sort tout de suite. La sonde (comptee a part) a son seuil :
    PROBE_SLOW_TRIP pages lentes en UN scan."""
    return bool(c['put_600'] or c['put_wait_timeout'] or c['put_400'] or c['put_408']
                or c['put_5xx'] or c['read_5xx'] or c['read_fail'] or c['read_defect'] > READ_STORM
                or c.get('probe_slow', 0) >= PROBE_SLOW_TRIP)


def read_reason(st):
    """Motif d'une lecture listee : 5xx, statut d'echec, sinon « >5 s »."""
    if st >= 500:
        return '5xx'
    return str(st) if st in READ_FAIL_STATUS else '>5 s'


def docker_logs(seconds):
    out = subprocess.run(['docker', 'logs', 'qdrant_production', '--since', '%ds' % seconds],
                         capture_output=True, text=True, errors='replace', timeout=240)
    if out.returncode != 0:
        raise RuntimeError('docker logs rc=%d : %s' % (out.returncode, (out.stderr or '').strip()[-300:]))
    return (out.stdout or '') + '\n' + (out.stderr or '')


def report_scan(label, seconds, c, writer, ignore_ua=None):
    part = ' | ecritures %s : n=%d (>5s=%d)' % (writer, c['writer_put'], c['writer_put_slow']) if writer else ''
    probe = (' | sonde (%s) : n=%d lentes=%d max=%.2f s'
             % (ignore_ua, c['probe_total'], c['probe_slow'], c['probe_max'])) if ignore_ua else ''
    emit('%s (fenetre %ds) : ECRITURES n=%d (>5s=%d, >60s=%d, wait_timeout=%d, 400=%d, 408=%d, 5xx=%d, max=%.2f s)%s'
         ' | lectures %s : n=%d defaut=%d 5xx=%d echec=%d max=%.2f s | non lues=%d%s'
         % (label, seconds, c['put_total'], c['put_slow'], c['put_600'], c['put_wait_timeout'],
            c['put_400'], c['put_408'], c['put_5xx'], c['put_max'], part,
            TARGET, c['read_total'], c['read_defect'], c['read_5xx'], c['read_fail'], c['read_max'],
            c['unparsed'], probe))


def report_defects(c, writer, ignore_ua=None):
    emit('DEGRADATION : sortie IMMEDIATE au premier defaut ; defauts de ce scan :')
    for dur, ts, st, coll, method, path, reasons in c['worst']:
        who = 'ECRIVAIN' if writer and coll == writer else ('lane' if coll == TARGET else 'autre')
        emit('   ECRITURE %-16s %8.3f s  status=%d  [%s]  %s %s  %s'
             % (reasons, dur, st, who, method, ts, path))
    if ignore_ua and c.get('probe_slow', 0) >= PROBE_SLOW_TRIP:
        emit('   SONDE %s : %d reponses > %d s en UN scan -- la charge de la sonde elle-meme n est plus servie'
             ' a temps : la lane arrete sa passe' % (ignore_ua, c['probe_slow'], SLOW_READ))
    for dur, ts, st, path, ua in c['read_worst'][:READ_STORM + 3]:
        emit('   LECTURE %10s %8.3f s  status=%d  %s  %s  UA=%s' % (read_reason(st), dur, st, ts, path, ua))
    emit('   -> defaut sur la collection de l ecrivain : lot a arreter par lui ;'
        ' ailleurs : attribuer avant d arreter (nightly, envoi Drive, autre client)')


def run(minutes, interval, report, writer=None, scan=None, sleep=time.sleep, clock=time.time,
        ignore_ua=None):
    """Boucle de surveillance. `scan(seconds)` rend le texte du journal ou leve une exception."""
    global _report
    scan = scan if scan is not None else docker_logs
    _report = report
    if report:
        with open(report, 'w', encoding='utf-8'):
            pass
    start = clock()
    deadline = start + minutes * 60
    last_measured = start
    first = True
    failures = 0
    while True:
        now = clock()
        seconds = max(interval + 60, int(now - last_measured) + 60)
        label = 'REFERENCE' if first else 'PASS'
        c = None
        try:
            c = classify(scan(seconds), writer, ignore_ua)
        except Exception as exc:
            emit('SCAN-ERROR : rien n est mesure (%r)' % (exc,))
        if c is not None and c['measured'] == 0:
            emit('SCAN-ERROR : aucune ligne d acces lisible (%d candidate(s)) ; rien n est mesure'
                 % c['access_like'])
            c = None
        if c is None:
            failures += 1
            if failures >= MAX_SCAN_FAILURES:
                emit('ABANDON apres %d scans illisibles de suite : rien n est mesure' % failures)
                return 1
            if clock() >= deadline:
                emit('FIN de la fenetre (%d min) sur un scan NON MESURE : les %d derniers scans ne disent rien'
                     % (minutes, failures))
                return 1
            sleep(interval)
            continue
        failures = 0
        last_measured = now
        report_scan(label, seconds, c, writer, ignore_ua)
        if degraded(c):
            report_defects(c, writer, ignore_ua)
            return 3
        first = False
        if clock() >= deadline:
            break
        sleep(interval)
    emit('FIN de la fenetre de surveillance (%d min) : degradation=False' % minutes)
    return 0


def synthetic_line(ts, method, path, st, size, ua, dur):
    return ('%sZ  INFO actix_web::middleware::logger: 172.18.0.1 "%s %s HTTP/1.1" %d %d "-" "%s" %s'
            % (ts, method, path, st, size, ua, dur))


def selftest():
    """Controle negatif : l instrument DOIT voir les defauts qu on lui donne, sortir au premier, et ne jamais PASSER sur un scan illisible."""
    global _SELFTEST
    _SELFTEST = True
    ok = True
    checks = []

    def check(label, res):
        checks.append((label, bool(res)))

    tp = '/collections/%s' % TARGET
    base = [
        synthetic_line('2026-01-01T00:00:00.100000', 'PUT', '/collections/ws-x/points?wait=true', 200, 97, 'Python-urllib/3.11', '12.5'),
        synthetic_line('2026-01-01T00:00:01.100000', 'PUT', '/collections/ws-x/points?wait=false', 400, 95, 'Python-urllib/3.11', '95.25'),
        synthetic_line('2026-01-01T00:00:02.100000', 'PUT', '/collections/%s/points?wait=true' % TARGET, 408, 95, 'qdrant-js/1.20.0', '70.1'),
        synthetic_line('2026-01-01T00:00:03.100000', 'POST', '/collections/%s/points/search' % TARGET, 500, 120, 'qdrant-js/1.20.0', '61.0'),
        synthetic_line('2026-01-01T00:00:04.100000', 'POST', '/collections/%s/points/search' % TARGET, 200, 85, 'qdrant-js/1.20.0', '0.4'),
        synthetic_line('2026-01-01T00:00:05.100000', 'GET', tp, 200, 700, 'qdrant-js/1.20.0', '0.2'),
    ]
    c = classify('\n'.join(base) + '\n')
    check('ecritures totales = 3', c['put_total'] == 3)
    check('ecritures > 60 s = 2', c['put_600'] == 2)
    check('ecritures 400 = 1', c['put_400'] == 1)
    check('ecritures 408 = 1', c['put_408'] == 1)
    check('lectures cible = 3', c['read_total'] == 3)
    check('lecture > 5 s = 1', c['read_defect'] == 1)
    check('lecture 5xx = 1', c['read_5xx'] == 1)
    check('degradation detectee', degraded(c) is True)
    check('la plus lente est listee', c['worst'] and c['worst'][0][0] == 95.25)
    healthy = synthetic_line('2026-01-01T00:00:06.100000', 'PUT', '/collections/ws-x/points', 200, 79, 'qdrant-js/1.20.0', '1.2') + '\n'
    clean = classify(healthy)
    check('une ecriture saine ne degrade pas', degraded(clean) is False)
    check('une ecriture saine compte', clean['put_total'] == 1)

    # chemin exact : la collection-info sans slash compte, un prefixe voisin ne compte pas
    one = lambda line: classify(line + '\n')
    check('collection-info sans slash = 1 lecture', one(base[5])['read_total'] == 1)
    check('une collection de meme prefixe ne compte pas',
          one(synthetic_line('2026-01-01T00:00:07.100000', 'GET', tp + '_v2', 200, 700, 'qdrant-js/1.20.0', '9.0'))['read_total'] == 0)
    check('une collection de meme prefixe ne degrade pas',
          degraded(one(synthetic_line('2026-01-01T00:00:07.100000', 'GET', tp + '_v2', 500, 700, 'qdrant-js/1.20.0', '0.1'))) is False)

    # horloge du client (wait_timeout)
    wt = one(synthetic_line('2026-01-01T00:00:08.100000', 'PUT', '/collections/ws-x/points?wait=true&timeout=37', 200, 97, 'qdrant-js/1.20.0', '37.010000'))
    check('wait_timeout compte (37,01 s)', wt['put_wait_timeout'] == 1 and degraded(wt) is True)
    under = one(synthetic_line('2026-01-01T00:00:09.100000', 'PUT', '/collections/ws-x/points?wait=true&timeout=37', 200, 97, 'qdrant-js/1.20.0', '36.400000'))
    check('sous l horloge (36,40 s) ne compte pas', under['put_wait_timeout'] == 0 and degraded(under) is False)
    nowait = one(synthetic_line('2026-01-01T00:00:10.100000', 'PUT', '/collections/ws-x/points?wait=false&timeout=37', 200, 97, 'qdrant-js/1.20.0', '37.500000'))
    check('wait=false n a pas d horloge', nowait['put_wait_timeout'] == 0 and degraded(nowait) is False)
    longfree = one(synthetic_line('2026-01-01T00:00:11.100000', 'PUT', '/collections/ws-x/points?wait=true', 200, 97, 'qdrant-js/1.20.0', '36.900000'))
    check('wait=true sans timeout n a pas d horloge', longfree['put_wait_timeout'] == 0 and degraded(longfree) is False)

    # suppressions par filtre = ecritures
    dele = one(synthetic_line('2026-01-01T00:00:12.100000', 'PUT', '/collections/ws-x/points/delete?wait=true', 200, 97, 'qdrant-js/1.20.0', '61.000000'))
    check('PUT /points/delete est une ecriture', dele['put_total'] == 1 and dele['put_600'] == 1 and degraded(dele) is True)

    # verbes d'ecriture : POST (upsert en POST), et les lectures POST qui ne le sont pas
    post_up = one(synthetic_line('2026-01-01T00:00:12.100000', 'POST', '/collections/ws-x/points?wait=true', 200, 97, 'qdrant-js/1.20.0', '0.300000'))
    check('POST /points est une ecriture', post_up['put_total'] == 1)
    post_q = one(synthetic_line('2026-01-01T00:00:12.100000', 'POST', '/collections/ws-x/points/query', 200, 97, 'qdrant-js/1.20.0', '0.300000'))
    check('POST /points/query n est pas une ecriture', post_q['put_total'] == 0)
    post_s = one(synthetic_line('2026-01-01T00:00:12.100000', 'POST', '/collections/ws-x/points/scroll', 200, 97, 'qdrant-js/1.20.0', '0.300000'))
    check('POST /points/scroll n est pas une ecriture', post_s['put_total'] == 0)
    post_c = one(synthetic_line('2026-01-01T00:00:12.100000', 'POST', '/collections/ws-x/points/count', 200, 97, 'qdrant-js/1.20.0', '0.300000'))
    check('POST /points/count n est pas une ecriture', post_c['put_total'] == 0)
    post_b = one(synthetic_line('2026-01-01T00:00:12.100000', 'POST', '/collections/ws-x/points/batch', 200, 97, 'qdrant-js/1.20.0', '0.300000'))
    check('POST /points/batch est une ecriture', post_b['put_total'] == 1)
    post_p = one(synthetic_line('2026-01-01T00:00:12.100000', 'POST', '/collections/ws-x/points/payload', 200, 97, 'qdrant-js/1.20.0', '0.300000'))
    check('POST /points/payload est une ecriture', post_p['put_total'] == 1)
    idx = one(synthetic_line('2026-01-01T00:00:12.100000', 'PUT', '/collections/ws-x/index?wait=false', 200, 97, 'qdrant-js/1.20.0', '0.300000'))
    check('PUT /index n est pas une ecriture de points', idx['put_total'] == 0)

    # lignes illisibles
    torn = ('2026-01-01T00:00:13.100000Z  INFO actix_web::middleware::logger: 172.18.0.1 "GET %s/points/scroll HTTP/1.1" 200 85 "-" "qdrant-js/1.20.0" -0.500000\n' % tp)
    n = classify(healthy + torn)
    check('une ligne illisible est comptee, pas jetee', n['unparsed'] == 1 and n['measured'] == 1)

    # ecritures de l ecrivain
    w = classify(healthy + synthetic_line('2026-01-01T00:00:14.100000', 'PUT', '/collections/ws-w/points?wait=true', 200, 97, 'qdrant-js/1.20.0', '7.000000'), writer='ws-w')
    check('ecritures de l ecrivain comptees (n=1, lentes=1)', w['writer_put'] == 1 and w['writer_put_slow'] == 1)
    check('ecrivain non fourni : rien a compter', clean['writer_put'] == 0)

    # tempete de lectures : 10 ne declenchent pas, 11 declenchent
    def reads(k):
        return '\n'.join(synthetic_line('2026-01-01T00:01:%02d.100000' % i, 'POST', '%s/points/scroll' % tp, 200, 85, 'qdrant-js/1.20.0', '6.0')
                         for i in range(k)) + '\n'
    check('10 lectures > 5 s ne declenchent pas', degraded(classify(reads(READ_STORM))) is False)
    check('11 lectures > 5 s declenchent', degraded(classify(reads(READ_STORM + 1))) is True)
    check('les lectures lentes sont comptees', classify(reads(READ_STORM + 1))['read_defect'] == READ_STORM + 1)

    # lecture EN ECHEC (408/429) : la requete a rate, meme si elle a ete rapide
    r408 = one(synthetic_line('2026-01-01T00:02:00.100000', 'POST', '%s/points/query?timeout=30' % tp, 408, 120, 'qdrant-js/1.20.0', '30.014000'))
    check('une lecture 408 est un echec', r408['read_fail'] == 1 and degraded(r408) is True)
    r429 = one(synthetic_line('2026-01-01T00:02:01.100000', 'POST', '%s/points/query' % tp, 429, 60, 'qdrant-js/1.20.0', '0.500000'))
    check('une lecture 429 est un echec', r429['read_fail'] == 1 and degraded(r429) is True)
    r401 = one(synthetic_line('2026-01-01T00:02:02.100000', 'GET', tp, 401, 60, 'Python-urllib/3.14', '0.010000'))
    check('une lecture 401 n est pas un echec', r401['read_fail'] == 0 and degraded(r401) is False)
    r404 = one(synthetic_line('2026-01-01T00:02:03.100000', 'GET', tp, 404, 60, 'qdrant-js/1.20.0', '0.010000'))
    check('une lecture 404 n est pas un echec', r404['read_fail'] == 0 and degraded(r404) is False)

    # sonde comptee a part (--ignore-ua) : ses pages ne sont pas le trafic reel, ses echecs restent des echecs
    PROBE = 'qdrant-5917-count/1.1'

    def probe_line(sec, dur, st=200):
        return synthetic_line('2026-01-01T00:03:%02d.100000' % sec, 'POST', '%s/points/scroll' % tp, st, 120, PROBE, dur)

    real = synthetic_line('2026-01-01T00:03:40.100000', 'POST', '%s/points/query?timeout=30' % tp, 200, 85, 'qdrant-js/1.20.0', '0.3')
    mix = probe_line(0, '6.5') + '\n' + probe_line(1, '0.2') + '\n' + real + '\n'
    p = classify(mix, ignore_ua=PROBE)
    check('sonde : 2 pages comptees a part, 1 lente (max 6,5 s)', p['probe_total'] == 2 and p['probe_slow'] == 1 and p['probe_max'] == 6.5)
    check('sonde : ses pages ne sont pas le trafic reel (1 lecture, 0 defaut, max 0,3 s)',
          p['read_total'] == 1 and p['read_defect'] == 0 and p['read_max'] == 0.3 and degraded(p) is False)
    same = classify(mix)
    check('sans --ignore-ua : les memes lignes font 3 lectures dont 1 defaut (comportement d avant)',
          same['read_total'] == 3 and same['read_defect'] == 1 and same['probe_total'] == 0 and degraded(same) is False)
    check('un --ignore-ua vide ne compte aucune sonde', classify(mix, ignore_ua='')['probe_total'] == 0)
    real_slow = probe_line(0, '0.2') + '\n' + synthetic_line('2026-01-01T00:03:41.100000', 'POST', '%s/points/query?timeout=30' % tp, 200, 85, 'qdrant-js/1.20.0', '7.0') + '\n'
    rs = classify(real_slow, ignore_ua=PROBE)
    check('sonde : une lecture LENTE d un autre client reste un defaut du trafic reel', rs['probe_total'] == 1 and rs['read_defect'] == 1)
    check('sonde : une tempete de lectures REELLES declenche toujours',
          degraded(classify(reads(READ_STORM + 1) + probe_line(0, '0.2'), ignore_ua=PROBE)) is True)
    few = '\n'.join(probe_line(i, '6.0') for i in range(PROBE_SLOW_TRIP - 1)) + '\n'
    many = '\n'.join(probe_line(i, '6.0') for i in range(PROBE_SLOW_TRIP)) + '\n'
    check('%d pages lentes de la sonde ne declenchent pas' % (PROBE_SLOW_TRIP - 1), degraded(classify(few, ignore_ua=PROBE)) is False)
    check('%d pages lentes de la sonde en un scan declenchent' % PROBE_SLOW_TRIP,
          degraded(classify(many, ignore_ua=PROBE)) is True and classify(many, ignore_ua=PROBE)['probe_slow'] == PROBE_SLOW_TRIP)
    check('sans --ignore-ua, 3 pages lentes restent sous le seuil de tempete', degraded(classify(many)) is False)
    probe_one = lambda line: classify(line + '\n', ignore_ua=PROBE)
    pf = probe_one(probe_line(0, '30.014', 408))
    check('sonde : un 408 de la sonde reste un echec qui declenche', pf['probe_total'] == 1 and pf['read_fail'] == 1 and degraded(pf) is True)
    p5 = probe_one(probe_line(0, '0.5', 500))
    check('sonde : un 5xx de la sonde reste un echec qui declenche', p5['probe_total'] == 1 and p5['read_5xx'] == 1 and degraded(p5) is True)
    elsewhere = probe_one(synthetic_line('2026-01-01T00:03:50.100000', 'POST', '/collections/autre/points/scroll', 200, 85, PROBE, '6.0'))
    check('sonde : le client de la sonde sur une AUTRE collection n est pas comptee',
          elsewhere['probe_total'] == 0 and elsewhere['read_total'] == 0)
    pw = probe_one(synthetic_line('2026-01-01T00:03:51.100000', 'PUT', '/collections/ws-x/points?wait=true', 200, 97, PROBE, '61.0'))
    check('sonde : un PUT du client de la sonde reste une ecriture', pw['put_total'] == 1 and pw['put_600'] == 1 and degraded(pw) is True)
    n0 = len(_lines)
    report_scan('PASS', 120, p, None, PROBE)
    report_scan('PASS', 120, p, None)
    check('la ligne de scan porte la sonde a part', 'sonde (%s) : n=2 lentes=1 max=6.50 s' % PROBE in _lines[n0])
    check('sans --ignore-ua la ligne de scan ne parle pas de sonde', 'sonde' not in _lines[n0 + 1])
    check('parse_args : --collection et --ignore-ua lus',
          parse_args(['60', '120', 'r.out', '--collection', 'ws-w', '--ignore-ua', PROBE]) == (['60', '120', 'r.out'], 'ws-w', PROBE))
    check('parse_args : forme --ignore-ua=texte', parse_args(['--ignore-ua=%s' % PROBE]) == ([], None, PROBE))
    check('parse_args : sans sonde ni ecrivain', parse_args(['90', '300']) == (['90', '300'], None, None))
    import contextlib
    import io
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        code_help = main(['--help'])
    check('--help rend l usage et le code 0 (avant : ValueError, sortie 1)', code_help == 0 and 'usage' in buf.getvalue())

    # un scan illisible n'est pas une mesure
    check('une sortie d erreur docker n est pas une mesure', classify('Error response from daemon: No such container: qdrant_production\n')['measured'] == 0)
    check('un journal vide n est pas une mesure', classify('')['measured'] == 0)
    check('un journal sans ligne d acces n est pas une mesure', classify('2026-01-01T00:00:00.000000Z  WARN qdrant::shard: something\n')['measured'] == 0)
    check('une ligne illisible seule n est pas une mesure', classify(torn)['measured'] == 0)

    # boucle : horloge, sommeil et scans factices
    def harness(sequence):
        t, calls, naps = [0.0], [], []

        def fake_scan(seconds):
            calls.append(seconds)
            item = sequence[len(calls) - 1] if len(calls) <= len(sequence) else sequence[-1]
            if isinstance(item, Exception):
                raise item
            return item

        def fake_sleep(seconds):
            naps.append(seconds)
            t[0] += seconds
        return fake_scan, calls, naps, (lambda: t[0]), fake_sleep

    bad = '\n'.join(base) + '\n'
    sc, calls, naps, now, nap = harness([healthy, bad, healthy])
    n0 = len(_lines)
    code = run(30, 300, None, scan=sc, sleep=nap, clock=now)
    check('sortie 3 au premier defaut', code == 3)
    check('elle sort sans attendre la fin (2 scans, 1 sommeil)', len(calls) == 2 and naps == [300])
    check('le 1er scan mesure est la REFERENCE, le 2e un PASS',
          'REFERENCE (fenetre 360s)' in _lines[n0] and 'PASS (fenetre 360s)' in _lines[n0 + 1])

    sc, calls, naps, now, nap = harness([healthy])
    code = run(10, 300, None, scan=sc, sleep=nap, clock=now)
    check('fenetre saine : code 0 apres 3 scans', code == 0 and len(calls) == 3)

    err = RuntimeError('docker logs rc=1 : mock')
    sc, calls, naps, now, nap = harness([err, err, healthy, healthy])
    n0 = len(_lines)
    code = run(10, 300, None, scan=sc, sleep=nap, clock=now)
    check('2 scans illisibles sont tolere (code 0)', code == 0)
    check('le scan qui suit couvre le trou (fenetres 360, 360, 660 s)', calls == [360, 360, 660])
    check('un scan illisible ne porte jamais le mot PASS',
          sum(1 for x in _lines[n0:] if 'SCAN-ERROR' in x) == 2
          and all('PASS' not in x for x in _lines[n0:] if 'SCAN-ERROR' in x))
    check('seul le scan mesure est ecrit (1 ligne REFERENCE, 0 PASS)',
          sum(1 for x in _lines[n0:] if 'REFERENCE (fenetre' in x) == 1
          and sum(1 for x in _lines[n0:] if ' PASS (' in x) == 0)

    sc, calls, naps, now, nap = harness([err, err, err, healthy])
    code = run(60, 300, None, scan=sc, sleep=nap, clock=now)
    check('3 scans illisibles de suite : abandon, code 1', code == 1 and len(calls) == 3)

    sc, calls, naps, now, nap = harness([healthy, err])
    code = run(5, 300, None, scan=sc, sleep=nap, clock=now)
    check('fenetre terminee sur un scan illisible : code 1', code == 1)

    sc, calls, naps, now, nap = harness([healthy, bad])
    folder = tempfile.mkdtemp(prefix='write_pass_watch_selftest_')
    path = os.path.join(folder, 'report.log')
    code = run(30, 300, path, writer='ws-x', scan=sc, sleep=nap, clock=now)
    with open(path, 'r', encoding='utf-8') as fh:
        text = fh.read()
    os.remove(path)
    os.rmdir(folder)
    _report_reset()
    check('le rapport est ecrit a la sortie immediate', code == 3 and 'DEGRADATION : sortie IMMEDIATE' in text)
    check('le rapport nomme qui ecrit (ecrivain, lane)', '[ECRIVAIN] ' in text and '[lane] ' in text)
    check('le rapport porte le motif de chaque ecriture', '>60 s+400' in text and '>60 s+408' in text)

    # sonde lente dans la boucle : sortie au scan qui la voit, rapport nomme la sonde
    sc, calls, naps, now, nap = harness([many, healthy])
    folder = tempfile.mkdtemp(prefix='write_pass_watch_selftest_')
    path = os.path.join(folder, 'report.log')
    code = run(30, 300, path, scan=sc, sleep=nap, clock=now, ignore_ua=PROBE)
    with open(path, 'r', encoding='utf-8') as fh:
        text = fh.read()
    os.remove(path)
    os.rmdir(folder)
    _report_reset()
    check('sonde lente : sortie 3 au scan qui la voit, sans attendre (1 scan, 0 sommeil)', code == 3 and len(calls) == 1 and naps == [])
    check('le rapport nomme la sonde et le geste', 'SONDE %s : 3 reponses > 5 s' % PROBE in text and 'arrete sa passe' in text)
    sc, calls, naps, now, nap = harness([few])
    check('sonde peu lente : fenetre saine, code 0', run(5, 300, None, scan=sc, sleep=nap, clock=now, ignore_ua=PROBE) == 0)

    _SELFTEST = False
    for label, res in checks:
        emit('auto-test %-60s : %s' % (label, 'OK' if res else 'ECHEC'))
        ok = ok and res
    emit('auto-test : %d/%d' % (sum(1 for _, r in checks if r), len(checks)))
    return ok


def _report_reset():
    global _report
    _report = None


USAGE = ('usage : python write_pass_watch.py [minutes] [interval_s] [report_file] '
         '[--collection <name>] [--ignore-ua <texte>] | --selftest')


def parse_args(argv):
    """rend ([minutes, interval_s, report_file]), le nom de la collection de l'ecrivain, et le texte
    de User-Agent de la sonde (ou None)."""
    writer, ignore_ua, rest, i = None, None, [], 0
    while i < len(argv):
        if argv[i] == '--collection' and i + 1 < len(argv):
            writer = argv[i + 1]
            i += 2
            continue
        if argv[i].startswith('--collection='):
            writer = argv[i][len('--collection='):]
            i += 1
            continue
        if argv[i] == '--ignore-ua' and i + 1 < len(argv):
            ignore_ua = argv[i + 1]
            i += 2
            continue
        if argv[i].startswith('--ignore-ua='):
            ignore_ua = argv[i][len('--ignore-ua='):]
            i += 1
            continue
        rest.append(argv[i])
        i += 1
    return rest, writer, ignore_ua


def read_fake(path):
    with open(path, 'r', encoding='utf-8', errors='replace') as fh:
        return fh.read()


def main(argv):
    if any(a in ('-h', '--help') for a in argv):
        # avant le 31/12 : `--help` tombait dans int() et levait ValueError (sortie 1)
        print(USAGE)
        return 0
    rest, writer, ignore_ua = parse_args(argv)
    minutes = int(rest[0]) if len(rest) > 0 else 90
    interval = int(rest[1]) if len(rest) > 1 else 300
    report = rest[2] if len(rest) > 2 else None
    fake = os.environ.get('WATCH_FAKE_LOG')
    scan = None
    if fake:
        if not os.path.exists(fake):
            emit('WATCH_FAKE_LOG absent : %s ; rien n est mesure' % fake)
            return 1
        scan = lambda seconds: read_fake(fake)
    emit('SURVEILLANCE : %d min, un scan toutes les %d s, sortie IMMEDIATE au premier defaut%s%s'
         % (minutes, interval, (', ecrivain = %s' % writer) if writer else '',
            (', sonde = %s' % ignore_ua) if ignore_ua else ''))
    code = run(minutes, interval, report, writer=writer, scan=scan, ignore_ua=ignore_ua)
    _report_reset()
    return code


if __name__ == '__main__':
    if '--selftest' in sys.argv:
        sys.exit(0 if selftest() else 4)
    sys.exit(main(sys.argv[1:]))
