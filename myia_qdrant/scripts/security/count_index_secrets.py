#!/usr/bin/env python3
"""Comptage SANS VALEUR d'empreintes de secrets dans l'index semantique Qdrant (surface « index », #5917).

Principe (lane myia-ai-01:qdrant, 30/12/2026, demande de myia-ai-01:roo-extensions) : une valeur
se reconnait par son EMPREINTE. On extrait du texte des points des candidats de formes connues,
on calcule leur sha256 et on le compare a des PREFIXES d'empreinte lus dans un fichier.
La valeur d'un secret n'est jamais lue, affichee, journalisee ni mise sur une ligne de commande ;
la cle d'API du moteur est lue dans le fichier d'env et placee en en-tete DANS le processus.

usage:
  count_index_secrets.py --fingerprints FP.txt [--tasks conv.json] [--task-id ID ...]
                         [--sample-windows N --sample-size M --sample-from ISO]
                         [--page-size N] [--max-ids N] [--out rapport.json] [--sleep S]
  count_index_secrets.py --fingerprints FP.txt --scan-all --state passe.json [--deadline ISO]
                         [--stop-file F] [--pages-per-sec R] [--limit N] [--max-ids N] [--out rapport.json]
      BALAYAGE COMPLET de la collection, sans filtre, une page a la fois (v1.1.0, 31/12/2026).
  count_index_secrets.py --selftest
  count_index_secrets.py --fingerprints FP.txt --plant-pilot [...]
      ESSAI A BLANC : ecrit UN point jetable portant une valeur d'essai aleatoire (jamais un vrai
      secret), verifie que le compteur le trouve, supprime le point et verifie sa disparition.

Fichier d'empreintes : une ligne par secret, `<nom> <prefixe sha256 (16 a 64 hex)>` ; `#` = commentaire.
Il n'est PAS versionne : les empreintes derivent de secrets reels.

Formes de candidats = celles de `scripts/security/secret-trace-workflow.py` (roo-extensions,
rx#5979) : hex, alnum, jwt, kv ; plus une forme large `run` dont on essaie aussi les variantes sans
ponctuation de bord (une valeur collee a un point ou a un signe egal echappe a la forme etroite).
Un candidat ne COMPTE que si son empreinte correspond.

La sortie porte des comptes, des identifiants de points, des noms de champs et des positions --
jamais une valeur. Le masquage se fait a part et reprend la valeur dans le texte du point lui-meme.

Lecture seule, sauf `--plant-pilot` (UN point jetable, supprime a la fin, disparition verifiee).
CHARGE : `--tasks` ne lit que les points des conversations nommees. Le balayage complet
(`--scan-all`) lit les ~56 Gio de `payload_storage` et remet les pages froides en route (classe
d'episodes de lecture du dossier du 23/11) : il ne se lance que dans une fenetre demandee aux lanes
porteuses, sous une veille du trafic REEL (`write_pass_watch.py --ignore-ua`), avec une ECHEANCE
(`--deadline`) et un fichier d'arret. Mesure 30/12 (2 572 pages de la collection de production,
charge utile comprise) : 0,108 s par page, 9,3 pages/s sans attente. Le rythme par defaut est
5 pages/s : precaution communiquee aux pairs le 30/12, pas une loi mesuree. Depuis la 1.1.1 ce
rythme est REEL : un debut de page au plus toutes les 1/R secondes, le temps de la page se deduisant
de l'attente. Mesure 31/12 (passe de production, 1 240 pages) : 5 pages/s nominaux donnaient
2,87 pages/s, l'attente de 0,2 s s'AJOUTANT aux ~0,15 s de chaque page.

Balayage complet -- arrets propres (l'etat est ecrit, la passe reprend apres le dernier identifiant
lu, aucune page n'est rejouee) : fichier d'arret present, echeance atteinte, borne `--limit`, fin du
balayage. Une erreur reseau laisse aussi l'etat : la page en echec n'est comptee nulle part.
La passe vaut pour les points LUS : un point ecrit pendant la passe peut manquer (identifiant
aleatoire). Codes de sortie : 0 = complet ; 4 = incomplet, arret propre ; 2 = erreur ; 3 = essai a
blanc en echec.
"""
import argparse
import calendar
import hashlib
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
import uuid

VERSION = "1.1.1"
DEFAULT_ENV = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".env.production")
# Nom de client de l'outil : chaque requete qu'il emet se reconnait dans le journal d'acces du moteur
# (le serveur ne voit qu'une adresse client), et la veille du trafic reel peut l'ecarter.
USER_AGENT = "qdrant-5917-count/" + VERSION
ROO_EXTENSIONS_SHAPES = "D:/roo-extensions/scripts/security/secret-trace-workflow.py"
DIM = 2560

# Formes de candidats : les quatre premieres sont IDENTIQUES a SHAPES de secret-trace-workflow.py.
SHAPES = {
    "hex": r"(?<![0-9a-fA-F])[0-9a-f]{32,128}(?![0-9a-fA-F])",
    "alnum": r"(?<![A-Za-z0-9_\-])[A-Za-z0-9_\-]{40,120}(?![A-Za-z0-9_\-])",
    "jwt": r"(?<![A-Za-z0-9_\-])eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}(?![A-Za-z0-9_\-])",
    "kv": r"(?i)(?:bearer|token|api[_-]?key|apikey|secret)[\s:=]+([A-Za-z0-9_\-\.]{20,120})",
}
SHAPE_RX = {name: re.compile(pattern) for name, pattern in SHAPES.items()}
# Forme large ajoutee par cette lane (« run ») : toute suite maximale de caracteres de jeton. Les quatre
# formes ci-dessus ont des bornes etroites -- `hex` ne prend que les minuscules, `alnum` exige 40
# caracteres, `kv` exige un mot-cle : une valeur ecrite en majuscules, plus courte, ou collee a
# `AUTH=` leur echappe. Un candidat ne compte que si son empreinte correspond, donc elargir ne coute
# que du calcul.
RUN_RX = re.compile(r"[A-Za-z0-9_\-\.=+/]{16,}")
RUN_SPLIT_MAX = 512     # au-dela (blobs base64, longues URL) : la suite entiere et ses bords seulement
RUN_SEPS = "=.+/"       # separateurs qui peuvent etre DANS une valeur (cle pointee, base64) ou AVANT
EDGE = ".=-_+/"
# champs dont la valeur est un identifiant ou une empreinte technique : jamais un secret
SKIP_FIELDS = {"chunk_id", "contentHash"}
PILOT_PREFIX = "__PILOT__"
# Balayage complet
SCAN_LABEL = "balayage-complet"
SCAN_STATE_EVERY = 20         # pages entre deux ecritures de l'etat de reprise
SCAN_PROGRESS_EVERY = 250     # pages entre deux lignes de progression (sur stderr)
SCAN_PACE_DEFAULT = 5.0       # debuts de page par seconde AU PLUS (reel depuis 1.1.1) : precaution du 30/12
                               # (mesure : 9,3 pages/s sans attente)
SCAN_PACE_MAX = 20.0          # au-dela : une faute de frappe, pas un choix
SCAN_SLOW_PAGE = 0.5          # s : au-dela, la passe attend au moins la duree de la page lente
SCAN_TIMEOUT = 60             # s par page
SCAN_ERROR_REASONS = ("error", "empty-page", "interrupted")
EXIT_ERROR = 2
EXIT_INCOMPLETE = 4


def sha_prefix(value):
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def run_candidates(text):
    """Candidats de la forme large : { (debut, fin) : valeur }.

    Pour chaque suite maximale : la suite entiere ; ses suffixes apres un separateur (`AUTH=VALEUR`,
    `a=b`) et ses prefixes avant (`VALEUR.` en fin de phrase) ; puis chacune sans sa ponctuation de
    bord. Une position ne porte qu'un candidat, le premier propose (la suite entiere d'abord).
    """
    out = {}

    def put(start, value):
        if len(value) >= 16 and (start, start + len(value)) not in out:
            out[(start, start + len(value))] = value

    for m in RUN_RX.finditer(text):
        base, value = m.start(), m.group(0)
        variants = [(0, value)]
        if len(value) <= RUN_SPLIT_MAX:
            for sep in RUN_SEPS:
                pos = [i for i, ch in enumerate(value) if ch == sep]
                for i in (pos[:40] + pos[-5:] if len(pos) > 45 else pos):
                    if i + 1 < len(value):
                        variants.append((i + 1, value[i + 1:]))
                    if i > 0:
                        variants.append((0, value[:i]))
        for off, val in variants:
            stripped, start = val, off
            for _ in range(3):
                if stripped and stripped[-1] in EDGE:
                    stripped = stripped[:-1]
            for _ in range(3):
                if stripped and stripped[0] in EDGE:
                    stripped = stripped[1:]
                    start += 1
            put(base + start, stripped)
    return out


def candidates(text):
    """Candidats d'un texte : { (debut, fin) : (valeur, forme) } -- un par position."""
    out = {}

    def put(start, end, value, shape):
        if len(value) >= 16 and (start, end) not in out:
            out[(start, end)] = (value, shape)

    for name, rx in SHAPE_RX.items():
        for m in rx.finditer(text):
            value = m.group(1) if rx.groups else m.group(0)
            if not value:
                continue
            start, end = (m.start(1), m.end(1)) if rx.groups else (m.start(0), m.end(0))
            put(start, end, value, name)
    for (start, end), value in run_candidates(text).items():
        put(start, end, value, "run")
    return out


def load_fingerprints(path):
    """`<nom> <prefixe>` par ligne. Refuse une ligne mal formee : un prefixe tronque ou absent
    ferait compter n'importe quoi -- ou rien."""
    fps = []
    with open(path, "r", encoding="utf-8") as fh:
        for no, line in enumerate(fh, 1):
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            parts = line.split()
            if len(parts) < 2 or not re.fullmatch(r"[0-9a-fA-F]{16,64}", parts[1]):
                raise SystemExit("empreinte mal formee ligne %d de %s : `<nom> <prefixe sha256 de 16 a 64 hex>`" % (no, path))
            fps.append((parts[0], parts[1].lower()))
    if not fps:
        raise SystemExit("aucune empreinte dans %s" % path)
    return fps


def build_index(fps):
    index = {}
    for name, prefix in fps:
        index.setdefault(prefix[:16], []).append((name, prefix))
    return index


def new_hits(keys):
    return {k: {"occ": 0, "points": 0, "shapes": {}, "evidence": [], "task_ids": {}} for k in keys}


def scan_point(point_id, payload, index, hits, max_ids):
    """Cherche dans TOUS les champs texte du payload. Rend l'ensemble des empreintes touchees."""
    touched = set()

    def walk(obj, field):
        if isinstance(obj, str):
            if field in SKIP_FIELDS:
                return
            for (s, e), (value, shape) in candidates(obj).items():
                h = sha_prefix(value)
                for key in index.get(h[:16], ()):
                    if h.startswith(key[1]):
                        rec = hits[key]
                        rec["occ"] += 1
                        rec["shapes"][shape] = rec["shapes"].get(shape, 0) + 1
                        if len(rec["evidence"]) < max_ids:
                            rec["evidence"].append({"point_id": str(point_id), "field": field, "start": s, "end": e, "shape": shape})
                        touched.add(key)
        elif isinstance(obj, list):
            for item in obj:
                walk(item, field)

    for k, v in (payload or {}).items():
        walk(v, k)
    tid = (payload or {}).get("task_id")
    for key in touched:
        hits[key]["points"] += 1
        if isinstance(tid, str):
            hits[key]["task_ids"][tid] = hits[key]["task_ids"].get(tid, 0) + 1
    return touched


class Qdrant(object):
    def __init__(self, base, env_file, timeout=120):
        self.base = base.rstrip("/")
        self.timeout = timeout
        self.key = self._read_key(env_file)

    @staticmethod
    def _read_key(env_file):
        with open(env_file, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.strip()
                if line.startswith("QDRANT__SERVICE__API_KEY") and "=" in line:
                    return line.split("=", 1)[1].strip().strip('"').strip("'")
        raise SystemExit("cle d'API absente de %s" % env_file)

    def call(self, path, body=None, method=None):
        data = json.dumps(body).encode("utf-8") if body is not None else None
        req = urllib.request.Request(self.base + path, data=data,
                                     method=method or ("POST" if data is not None else "GET"))
        req.add_header("api-key", self.key)
        req.add_header("Content-Type", "application/json")
        # le nom de client identifie l'outil dans le journal d'acces du moteur
        req.add_header("User-Agent", USER_AGENT)
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                raw = resp.read().decode("utf-8")
                return resp.status, (json.loads(raw) if raw else None)
        except urllib.error.HTTPError as exc:
            return exc.code, {"status": {"error": "HTTP %d" % exc.code}}

    def scroll(self, collection, body):
        st, res = self.call("/collections/%s/points/scroll" % collection, body)
        if st != 200:
            raise SystemExit("scroll HTTP %d : %s" % (st, json.dumps(res)[:300]))
        return res["result"]


def plant_pilot(q, collection):
    """UN point jetable : valeur d'essai ALEATOIRE (jamais un vrai secret), champ texte marque."""
    import secrets
    token = "pilot5917-" + secrets.token_hex(24)
    tag = secrets.token_hex(6)
    task_id = "5917-pilot-%s" % tag
    point_id = str(uuid.uuid5(uuid.NAMESPACE_URL, "qdrant-5917-pilot:" + tag))
    body = {"points": [{"id": point_id, "vector": [0.0] * DIM, "payload": {
        "task_id": task_id, "chunk_id": point_id, "chunk_type": "message_exchange", "role": "user",
        "source": "pilot_5917", "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "content": "essai a blanc #5917 : la valeur d'essai suit token=%s fin" % token,
        "content_summary": "essai a blanc #5917", "contentHash": "0" * 64}}]}
    st, res = q.call("/collections/%s/points?wait=true" % collection, body, method="PUT")
    if st != 200:
        raise SystemExit("ESSAI A BLANC : ecriture du point jetable refusee HTTP %d : %s" % (st, json.dumps(res)[:300]))
    # la valeur d'essai ne quitte pas ce processus : seule son empreinte est conservee
    return {"prefix": sha_prefix(token), "task_id": task_id, "point_id": point_id, "token_len": len(token)}


def delete_pilot(q, collection, pilot):
    """Supprime le point jetable et VERIFIE sa disparition (lecture par identifiant)."""
    st, _ = q.call("/collections/%s/points/delete?wait=true" % collection, {"points": [pilot["point_id"]]})
    if st != 200:
        return "delete HTTP %d" % st
    st, res = q.call("/collections/%s/points" % collection,
                     {"ids": [pilot["point_id"]], "with_payload": False, "with_vector": False})
    if st != 200:
        return "relecture HTTP %d" % st
    left = len(((res or {}).get("result") or []))
    return "supprime et relu absent" if left == 0 else "ENCORE PRESENT (%d)" % left


# ---------------------------------------------------------- balayage complet
def utc_now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def parse_deadline(text):
    """`AAAA-MM-JJTHH:MM:SSZ` -> epoch. Le fuseau est OBLIGATOIRE et la valeur est RELUE : une heure
    locale gardee pour de l'UTC, ou une heure impossible, arreterait la passe au mauvais moment."""
    if not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", text or ""):
        raise SystemExit("--deadline : heure UTC au format AAAA-MM-JJTHH:MM:SSZ (le Z est obligatoire)")
    try:
        epoch = calendar.timegm(time.strptime(text, "%Y-%m-%dT%H:%M:%SZ"))
    except ValueError:
        epoch = None
    if epoch is None or time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(epoch)) != text:
        raise SystemExit("--deadline : heure impossible : %s" % text)
    return epoch


def scan_checks(args):
    """Refus d'AVANT toute requete. Rend l'echeance (epoch) ou None."""
    if args.scan_all and not args.state:
        raise SystemExit("--scan-all exige --state : une passe de plusieurs heures sans point de reprise n'est pas lancee")
    if args.state and not args.scan_all:
        raise SystemExit("--state n'a de sens qu'avec --scan-all")
    if args.scan_all and (args.tasks or args.task_id or args.sample_windows or args.plant_pilot):
        raise SystemExit("--scan-all se lance seul : ni --tasks/--task-id, ni --sample-windows, ni --plant-pilot")
    if args.scan_all and args.sleep:
        raise SystemExit("--sleep ne s'applique pas au balayage complet : le rythme se regle par --pages-per-sec")
    if args.scan_all and args.page_size < 1:
        raise SystemExit("--page-size doit valoir au moins 1")
    if args.scan_all and not 0 < args.pages_per_sec <= SCAN_PACE_MAX:
        raise SystemExit("--pages-per-sec : strictement plus de 0 et au plus %.0f (defaut %.0f)"
                         % (SCAN_PACE_MAX, SCAN_PACE_DEFAULT))
    return parse_deadline(args.deadline) if args.deadline else None


def hits_dump(hits):
    return [{"name": n, "prefix": p, "occ": r["occ"], "points": r["points"], "shapes": dict(r["shapes"]),
             "task_ids": dict(r["task_ids"]), "evidence": list(r["evidence"])} for (n, p), r in sorted(hits.items())]


def hits_load(items, keys):
    """Inverse de `hits_dump`. Une empreinte qui n'est plus dans le fichier est ignoree : l'ensemble
    a deja ete compare par `load_state`."""
    hits = new_hits(keys)
    for it in items or []:
        key = (it["name"], it["prefix"])
        if key in hits:
            hits[key] = {"occ": int(it["occ"]), "points": int(it["points"]), "shapes": dict(it["shapes"]),
                         "task_ids": dict(it["task_ids"]), "evidence": list(it["evidence"])}
    return hits


def write_json_atomic(path, doc):
    """Remplacement atomique : un etat a moitie ecrit vaudrait une reprise fausse."""
    tmp = "%s.tmp" % path
    with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(doc, fh, ensure_ascii=False, indent=1)
    os.replace(tmp, path)


def load_state(path, collection, fps, args):
    """Etat d'une passe precedente (None s'il n'y en a pas). Refus, tous avant toute requete :
    illisible, d'une autre collection, ecrit avec un AUTRE ensemble d'empreintes (les points deja
    lus n'ont pas ete cherches avec les empreintes ajoutees : une reprise declarerait « complet » a
    tort), avec un autre `--max-ids`, ou deja complet."""
    if not os.path.exists(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as fh:
            doc = json.load(fh)
        for field in ("points_read", "pages", "passes", "hits", "last_id"):
            if field not in doc:
                raise ValueError("champ absent : %s" % field)
    except (ValueError, OSError) as exc:
        raise SystemExit("etat illisible (%s : %s) : le DEPLACER, la passe repartira du debut" % (path, exc))
    if doc.get("collection") != collection:
        raise SystemExit("l'etat %s est celui de la collection %s, pas de %s" % (path, doc.get("collection"), collection))
    if doc.get("fingerprint_names") != sorted(n for n, _ in fps):
        raise SystemExit("l'ensemble d'empreintes a change depuis la premiere passe : les points deja lus n'ont pas "
                         "ete cherches avec les empreintes ajoutees et une reprise declarerait « complet » a tort. "
                         "Deplacer l'etat %s pour tout relire." % path)
    if doc.get("max_ids") != args.max_ids:
        raise SystemExit("l'etat %s a ete ecrit avec --max-ids %s : le relancer avec cette valeur" % (path, doc.get("max_ids")))
    if doc.get("complete"):
        raise SystemExit("l'etat %s dit COMPLETE (%s) : rien a relire ; le supprimer pour tout relire" % (path, doc.get("updated_utc")))
    return doc


def collection_points(q, collection):
    """Nombre de points au depart (comptage du moteur) : la progression, rien d'autre. Une sonde
    muette n'arrete pas la passe : elle vaut None."""
    try:
        st, res = q.call("/collections/%s" % collection)
        if st == 200 and isinstance((res or {}).get("result"), dict):
            return res["result"].get("points_count")
    except Exception:  # noqa: BLE001 - une sonde muette n'est pas une raison d'arreter
        pass
    return None


def scan_exit(reason, complete):
    return 0 if complete else (EXIT_ERROR if reason in SCAN_ERROR_REASONS else EXIT_INCOMPLETE)


def scan_all(q, args, collection, index, keys, fps, state_path, stop_path, deadline,
             sleep=time.sleep, clock=time.time, progress=None):
    """Passe COMPLETE (sans filtre), une page a la fois. Rend l'etat final de la passe.

    La passe reprend APRES le dernier identifiant lu (`last_id`) : un arret propre ne rejoue aucune
    page, et les compteurs reprennent a la derniere ecriture de l'etat. Arrets propres (l'etat est
    ecrit) : fichier d'arret, echeance, borne --limit, fin du balayage. Une erreur laisse aussi
    l'etat : la page en echec n'est comptee nulle part et sera relue.
    """
    prev = load_state(state_path, collection, fps, args)
    hits = hits_load(prev["hits"], keys) if prev else new_hits(keys)
    total_read = prev["points_read"] if prev else 0
    total_pages = prev["pages"] if prev else 0
    passes = prev["passes"] + 1 if prev else 1
    offset = prev["last_id"] if prev else None
    started = prev["started_utc"] if prev else utc_now()
    points_count = prev["points_count_start"] if prev else collection_points(q, collection)
    lat_max = prev["latency_max"] if prev else 0.0
    backoffs_total = prev["backoffs"] if prev else 0
    read = pages = backoffs = 0
    seen = set()
    reason, complete, error = None, False, None
    t0 = clock()

    def save(last_id, why, done, err):
        write_json_atomic(state_path, {
            "tool": "count_index_secrets.py", "tool_version": VERSION, "collection": collection,
            "fingerprint_names": sorted(n for n, _ in fps), "max_ids": args.max_ids,
            "points_count_start": points_count, "started_utc": started, "updated_utc": utc_now(),
            "passes": passes, "points_read": total_read + read, "pages": total_pages + pages,
            "last_id": last_id, "complete": done, "reason": why, "error": err,
            "latency_max": round(lat_max, 3), "backoffs": backoffs_total + backoffs, "hits": hits_dump(hits)})

    save(offset, "start", False, None)
    try:
        while True:
            if os.path.exists(stop_path):
                reason = "stop-file"
                break
            if deadline is not None and clock() >= deadline:
                reason = "deadline"
                break
            body = {"limit": args.page_size, "with_payload": True, "with_vector": False}
            if offset is not None:
                body["offset"] = offset
            t_page = clock()
            res = q.scroll(collection, body)
            lat = clock() - t_page
            lat_max = max(lat_max, lat)
            pts = res.get("points") or []
            if not pts:
                # un balayage qui rend une page VIDE n'est pas arrive au bout : on ne boucle pas
                reason = "empty-page"
                break
            for p in pts:
                pl = p.get("payload") or {}
                if isinstance(pl.get("task_id"), str):
                    seen.add(pl["task_id"])
                scan_point(p.get("id"), pl, index, hits, args.max_ids)
            pages += 1
            read += len(pts)
            offset = res.get("next_page_offset")
            if pages % SCAN_STATE_EVERY == 0:
                save(offset, "running", False, None)
            elapsed = max(clock() - t0, 1e-9)
            if progress and pages % SCAN_PROGRESS_EVERY == 0:
                done = total_read + read
                progress("pages=%d, points lus=%d%s, %.2f pages/s, page la plus lente=%.3f s, occurrences=%d"
                         % (total_pages + pages, done, " (%.1f %%)" % (100.0 * done / points_count) if points_count else "",
                            pages / elapsed, lat_max, sum(r["occ"] for r in hits.values())))
            if offset is None:
                complete, reason = True, "end"
                break
            if args.limit and read >= args.limit:
                reason = "limit"
                break
            # le rythme est REEL : l'intervalle se compte entre deux DEBUTS de page, donc le temps de
            # la page (requete + balayage) se deduit de l'attente. Mesure 31/12 (passe de production,
            # 1 240 pages) : 5 pages/s nominaux donnaient 2,87 pages/s, l'attente de 0,2 s s'AJOUTANT
            # aux ~0,15 s de chaque page.
            wait = max(0.0, 1.0 / args.pages_per_sec - (clock() - t_page))
            if lat > SCAN_SLOW_PAGE:
                # une page lente dit que le moteur est a la peine : apres sa FIN la passe attend au
                # moins le temps que cette page a pris, au lieu d'enchainer
                wait = max(wait, lat)
                backoffs += 1
            if wait > 0:
                sleep(wait)
    except (Exception, SystemExit) as exc:
        error = "%s : %s" % (type(exc).__name__, str(exc)[:200])
        reason = "error"
    finally:
        if reason is None:
            reason = "interrupted"
        save(offset, reason, complete, error)
    return {"hits": hits, "read": read, "pages": pages, "seconds": round(clock() - t0, 1), "reason": reason,
            "complete": complete, "error": error, "seen": seen, "passes": passes,
            "total_read": total_read + read, "total_pages": total_pages + pages, "points_count": points_count,
            "lat_max": lat_max, "backoffs": backoffs, "backoffs_total": backoffs_total + backoffs}


def run_scan_all(args, fps, q):
    """Balayage complet : arrets propres, etat de reprise, rapport."""
    deadline = parse_deadline(args.deadline) if args.deadline else None
    index = build_index(fps)
    state_path = os.path.abspath(args.state)
    stop_path = os.path.abspath(args.stop_file or (args.state + ".stop"))

    def progress(text):
        sys.stderr.write("  [%s] %s\n" % (SCAN_LABEL, text))
        sys.stderr.flush()

    r = scan_all(q, args, args.collection, index, list(fps), fps, state_path, stop_path, deadline, progress=progress)
    if r["error"]:
        sys.stderr.write("  [%s] ERREUR a la page %d de cette passe : %s\n" % (SCAN_LABEL, r["pages"] + 1, r["error"]))
        sys.stderr.flush()
    code = scan_exit(r["reason"], r["complete"])
    report = {"tool": "count_index_secrets.py", "tool_version": VERSION, "generated_utc": utc_now(),
              "collection": args.collection, "base": args.base, "fingerprints": len(fps), "scopes": [],
              "scan": {"complete": r["complete"], "reason": r["reason"], "error": r["error"], "exit": code,
                       "state": state_path, "stop_file": stop_path, "passes": r["passes"],
                       "points_read_total": r["total_read"], "pages_total": r["total_pages"],
                       "points_count_start": r["points_count"], "page_latency_max": round(r["lat_max"], 3),
                       "backoffs": r["backoffs_total"], "pages_per_sec": args.pages_per_sec,
                       "page_size": args.page_size, "deadline_utc": args.deadline, "user_agent": USER_AGENT}}
    report["scopes"].append({"label": SCAN_LABEL, "points_read": r["read"], "pages": r["pages"],
                             "duration_s": r["seconds"], "task_ids_seen": len(r["seen"]), "windows": [],
                             "hits": summarise(r["hits"])})
    # le rapport est ECRIT avant le rendu (regle de l'outil)
    if args.out:
        write_json_atomic(args.out, report)
    print(render(report))
    return code


def load_task_ids(args):
    ids = list(args.task_id)
    if not args.tasks:
        return ids
    with open(args.tasks, "r", encoding="utf-8") as fh:
        raw = fh.read()
    try:
        doc = json.loads(raw)
    except ValueError:
        doc = None
    if isinstance(doc, dict) and isinstance(doc.get("conv"), list):
        ids += [c["task_id"] for c in doc["conv"] if isinstance(c, dict) and c.get("task_id")]
    elif isinstance(doc, list):
        ids += [x if isinstance(x, str) else x.get("task_id") for x in doc if isinstance(x, (str, dict))]
    else:
        ids += [l.strip() for l in raw.splitlines() if l.strip() and not l.lstrip().startswith("#")]
    return [i for i in ids if isinstance(i, str) and i]


def run(q, args, collection, index, keys, must, max_ids, sleep, label):
    """Balaye selon `must` et rend (points lus, pages, touches, taches vues)."""
    hits = new_hits(keys)
    read = pages = 0
    seen_tasks = set()
    offset = None
    while True:
        body = {"limit": args.page_size, "with_payload": True, "with_vector": False}
        if must:
            body["filter"] = {"must": must}
        if offset is not None:
            body["offset"] = offset
        res = q.scroll(collection, body)
        pts = res.get("points", [])
        pages += 1
        for p in pts:
            read += 1
            pl = p.get("payload") or {}
            if isinstance(pl.get("task_id"), str):
                seen_tasks.add(pl["task_id"])
            scan_point(p.get("id"), pl, index, hits, max_ids)
        if args.limit and read >= args.limit:
            break
        offset = res.get("next_page_offset")
        if offset is None:
            break
        if sleep:
            time.sleep(sleep)
        if pages % 25 == 0:
            sys.stderr.write("  [%s] %d pages, %d points lus\n" % (label, pages, read))
            sys.stderr.flush()
    return {"label": label, "points_read": read, "pages": pages, "task_ids_seen": len(seen_tasks), "hits": hits}


def summarise(hits):
    out = []
    for (name, prefix), rec in sorted(hits.items()):
        out.append({"name": name, "prefix": prefix, "occurrences": rec["occ"], "points": rec["points"],
                    "shapes": rec["shapes"], "tasks": len(rec["task_ids"]),
                    "tasks_evidence": sorted(rec["task_ids"].items())[:50], "evidence": rec["evidence"]})
    return out


def render(report):
    out = ["comptage #5917 (index semantique) — %s — collection %s — outil v%s" % (
        report["generated_utc"], report["collection"], report["tool_version"])]
    for s in report["scopes"]:
        out.append("  [%s] points lus: %d (%d pages, %.1f s) | taches vues: %d | occurrences: %d" % (
            s["label"], s["points_read"], s["pages"], s["duration_s"], s["task_ids_seen"],
            sum(h["occurrences"] for h in s["hits"])))
    out.append("empreintes cherchees: %d" % report["fingerprints"])
    if "scan" in report:
        s = report["scan"]
        share = " (%.1f %%)" % (100.0 * s["points_read_total"] / s["points_count_start"]) if s.get("points_count_start") else ""
        out.append("balayage complet : %s, raison : %s%s | passes : %d | points lus en tout : %d%s | pages en tout : %d"
                   " | page la plus lente : %.3f s | ralentissements : %d"
                   % ("COMPLET" if s["complete"] else "INCOMPLET", s["reason"],
                      (" : " + s["error"]) if s.get("error") else "", s["passes"], s["points_read_total"], share,
                      s["pages_total"], s["page_latency_max"], s["backoffs"]))
        out.append("etat de reprise : %s | fichier d'arret : %s | code de sortie : %d" % (s["state"], s["stop_file"], s["exit"]))
    for s in report["scopes"]:
        for h in s["hits"]:
            if h.get("occurrences") or s["label"] == report["scopes"][0]["label"]:
                out.append("  [%s] %-28s %s  points=%-5d occ=%-5d taches=%-3d formes=%s" % (
                    s["label"], h.get("name", "?"), h.get("prefix", ""), h.get("points", 0),
                    h.get("occurrences", 0), h.get("tasks", 0), json.dumps(h.get("shapes", {}))))
    if "pilot" in report:
        p = report["pilot"]
        out.append("essai a blanc: valeur d'essai (%d caracteres, aleatoire) trouvee %d fois — point jetable : %s — verdict %s" % (
            p["token_len"], p["found"], p["deleted"], p["verdict"]))
    return "\n".join(out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--fingerprints")
    ap.add_argument("--tasks")
    ap.add_argument("--task-id", action="append", default=[])
    ap.add_argument("--page-size", type=int, default=256)
    ap.add_argument("--max-ids", type=int, default=50)
    ap.add_argument("--out")
    ap.add_argument("--sleep", type=float, default=0.0, help="pause (s) entre deux pages")
    ap.add_argument("--limit", type=int, default=0, help=" borne de points par passage (0 = sans borne)")
    ap.add_argument("--sample-windows", type=int, default=0, help=" echantillon ailleurs : N fenetres")
    ap.add_argument("--sample-size", type=int, default=200, help=" points lus par fenetre d'echantillon")
    ap.add_argument("--sample-from", default="2025-10-01T00:00:00Z")
    ap.add_argument("--collection", default="roo_tasks_semantic_index")
    ap.add_argument("--base", default="http://127.0.0.1:6333")
    ap.add_argument("--env-file", default=DEFAULT_ENV)
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--plant-pilot", action="store_true")
    ap.add_argument("--scan-all", action="store_true",
                    help="balayage COMPLET de la collection, sans filtre (lecture seule) : fenetre demandee, veille, echeance")
    ap.add_argument("--state", help="balayage complet : fichier d'etat (reprise apres le dernier identifiant lu) -- OBLIGATOIRE")
    ap.add_argument("--stop-file", help="balayage complet : sa PRESENCE arrete proprement la passe (defaut : <state>.stop)")
    ap.add_argument("--deadline", help="balayage complet : heure UTC AAAA-MM-JJTHH:MM:SSZ de l'arret propre")
    ap.add_argument("--pages-per-sec", type=float, default=SCAN_PACE_DEFAULT,
                    help="balayage complet : rythme maximal REEL de pages, un debut de page au plus toutes les 1/R s "
                         "(defaut %(default)s)")
    args = ap.parse_args()

    if args.selftest:
        return selftest()

    if not args.fingerprints:
        raise SystemExit("--fingerprints est requis (fichier : <nom> <prefixe sha256>)")
    fps = load_fingerprints(args.fingerprints)
    scan_checks(args)
    q = Qdrant(args.base, args.env_file, timeout=SCAN_TIMEOUT if args.scan_all else 120)
    if args.scan_all:
        return run_scan_all(args, fps, q)
    task_ids = sorted(set(load_task_ids(args)))
    scopes = []

    pilot = None
    index = build_index(fps)
    if args.plant_pilot:
        pilot = plant_pilot(q, args.collection)
        index = build_index(fps + [(PILOT_PREFIX, pilot["prefix"])])

    keys = [(n, p) for n, p in fps]
    try:
        if args.plant_pilot:
            t0 = time.time()
            s = run(q, args, args.collection, index, keys + [(PILOT_PREFIX, pilot["prefix"])],
                    [{"key": "task_id", "match": {"value": pilot["task_id"]}}], args.max_ids, 0.0, "essai-a-blanc")
            s["duration_s"] = round(time.time() - t0, 1)
            scopes.append(s)
        if task_ids:
            t0 = time.time()
            s = run(q, args, args.collection, index, keys,
                    [{"key": "task_id", "match": {"any": task_ids}}], args.max_ids, args.sleep, "conversations-ciblees")
            s["duration_s"] = round(time.time() - t0, 1)
            s["task_ids_asked"] = len(task_ids)
            scopes.append(s)
        if args.sample_windows:
            t0 = time.time()
            s = {"label": "echantillon-ailleurs", "points_read": 0, "pages": 0, "task_ids_seen": 0,
                 "hits": new_hits(keys), "windows": []}
            start = time.strptime(args.sample_from, "%Y-%m-%dT%H:%M:%SZ")
            t_start, t_end = time.mktime(start), time.time()
            seen_tasks = set()
            for i in range(args.sample_windows):
                ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t_start + (t_end - t_start) * (i + 0.5) / args.sample_windows))
                res = q.scroll(args.collection, {"limit": args.sample_size, "with_payload": True, "with_vector": False,
                                                 "filter": {"must": [{"key": "timestamp", "range": {"gte": ts}}]}})
                pts = res.get("points", [])
                s["pages"] += 1
                for p in pts:
                    s["points_read"] += 1
                    pl = p.get("payload") or {}
                    if isinstance(pl.get("task_id"), str):
                        seen_tasks.add(pl["task_id"])
                    scan_point(p.get("id"), pl, index, s["hits"], args.max_ids)
                s["windows"].append({"from": ts, "points": len(pts), "first_timestamp": (pts[0].get("payload") or {}).get("timestamp") if pts else None})
                if args.sleep:
                    time.sleep(args.sleep)
            s["task_ids_seen"] = len(seen_tasks)
            s["duration_s"] = round(time.time() - t0, 1)
            scopes.append(s)
    finally:
        pilot_report = None
        if pilot:
            pk = (PILOT_PREFIX, pilot["prefix"])
            found = sum(s["hits"].get(pk, {}).get("occ", 0) for s in scopes)
            deleted = delete_pilot(q, args.collection, pilot)
            pilot_report = {"token_len": pilot["token_len"], "found": found, "deleted": deleted,
                            "verdict": "OK" if (found >= 1 and deleted.startswith("supprime")) else "ECHEC"}
            # le verdict de l'essai a blanc est affiche IMMEDIATEMENT : un bug de rapport ne doit
            # jamais pouvoir masquer la disparition du point jetable
            sys.stderr.write("ESSAI A BLANC : valeur d'essai trouvee %d fois ; point jetable : %s ; verdict %s\n"
                             % (found, deleted, pilot_report["verdict"]))
            sys.stderr.flush()

    report = {"tool": "count_index_secrets.py", "tool_version": VERSION,
              "generated_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
              "collection": args.collection, "base": args.base, "fingerprints": len(fps),
              "scopes": []}
    for s in scopes:
        entry = {"label": s["label"], "points_read": s["points_read"], "pages": s["pages"],
                 "duration_s": s.get("duration_s"), "task_ids_asked": s.get("task_ids_asked"),
                 "task_ids_seen": s["task_ids_seen"], "windows": s.get("windows", []),
                 "hits": summarise(s["hits"])}
        if s["label"] == "essai-a-blanc":
            # seule l'empreinte de la valeur d'essai est rapportee, jamais la valeur
            entry["hits"] = [{"name": PILOT_PREFIX, "prefix": pilot["prefix"] if pilot else "",
                              "occurrences": s["hits"][(PILOT_PREFIX, pilot["prefix"])]["occ"] if pilot else 0,
                              "points": s["hits"][(PILOT_PREFIX, pilot["prefix"])]["points"] if pilot else 0,
                              "tasks": s["hits"][(PILOT_PREFIX, pilot["prefix"])]["task_ids"].__len__() if pilot else 0,
                              "tasks_evidence": [], "evidence": [],
                              "shapes": s["hits"][(PILOT_PREFIX, pilot["prefix"])]["shapes"] if pilot else {}}]
        report["scopes"].append(entry)
    if pilot_report:
        report["pilot"] = pilot_report
    # le rapport est ECRIT avant le rendu : un bug d'affichage ne doit pas perdre le compte
    if args.out:
        with open(args.out, "w", encoding="utf-8", newline="\n") as fh:
            json.dump(report, fh, ensure_ascii=False, indent=1)
    print(render(report))
    if pilot_report and pilot_report["verdict"] != "OK":
        return 3
    return 0


# ---------------------------------------------------------------- auto-test
def selftest():
    import secrets
    import shutil
    import tempfile
    tmpdir = tempfile.mkdtemp(prefix="count_index_secrets_selftest_")
    checks = []

    def check(name, cond):
        checks.append((name, bool(cond)))

    hexv = secrets.token_hex(32)                                   # hex minuscules
    alnum = "ghp_" + secrets.token_hex(18)                          # 40 caracteres alnum
    jwt = "eyJ%s.%s.%s" % (secrets.token_hex(10), secrets.token_hex(10), secrets.token_hex(10))
    kv = secrets.token_urlsafe(30)                                  # apres `token=`
    dotted = "sk-ant-" + secrets.token_hex(16) + "." + secrets.token_hex(6) + "."  # point final
    # formes que les quatre formes etroites LOUPENT (mesure, selftest du 30/12) :
    upper = secrets.token_hex(12).upper()                           # hex en majuscules, 24 caracteres (< 40)
    short = secrets.token_hex(12)                                   # 24 caracteres : < 40
    nokw = "%s.%s" % (secrets.token_hex(6), secrets.token_hex(6))   # cle pointee, sans mot-cle, morceaux courts
    fps = [("HEX", sha_prefix(hexv)[:16]), ("ALNUM", sha_prefix(alnum)[:16]), ("JWT", sha_prefix(jwt)[:16]),
           ("KV", sha_prefix(kv)[:16]), ("DOTTED", sha_prefix(dotted.rstrip("."))[:16]),
           ("UPPER", sha_prefix(upper)[:16]), ("SHORT", sha_prefix(short)[:16]),
           ("NOKW", sha_prefix(nokw)[:16])]
    index = build_index(fps)
    text = "\n".join(["export A=%s" % alnum, "curl -H 'Authorization: Bearer %s'" % jwt, "x=%s" % kv,
                      "key %s" % dotted, "AUTH=%s" % nokw, "UP=%s" % upper, "S=%s." % short])
    hits = new_hits(fps)
    scan_point("p1", {"content": text, "content_summary": "  %s  " % hexv, "contentHash": sha_prefix("x")}, index, hits, 50)
    for name, _ in fps:
        check("forme detectee : %s" % name, hits[(name, dict(fps)[name])]["occ"] >= 1)
    check("un point compte par empreinte (points=1)", all(r["points"] == 1 for r in hits.values()))
    # les quatre formes etroites seules ne voient PAS ces trois la (c'est pourquoi `run` existe).
    # Mesure au selftest : une valeur hex MINUSCULE de 40 caracteres collee a `AUTH=` est vue par
    # `hex` et `alnum` -- ce n'est donc pas une de celles que la forme large rajoute.
    narrow_hits = 0
    for rx in SHAPE_RX.values():
        for m in rx.finditer(text):
            value = m.group(1) if rx.groups else m.group(0)
            narrow_hits += sum(1 for n, p in fps if n in ("UPPER", "SHORT", "NOKW") and sha_prefix(value).startswith(p))
    check("sans la forme large, majuscule / courte / pointee-sans-mot-cle sont vues 0 fois", narrow_hits == 0)

    # controle negatif : texte courant, aucun compte
    neg = new_hits(fps)
    scan_point("p2", {"content": "rien a voir : chemin D:/x/y.log, horodatage 2026-12-30T12:00:00Z, uuid 3f2a9c1e-77aa-4b1f-9c0d-52e1a6b7c8d9"},
               index, neg, 50)
    check("controle negatif = 0", sum(r["occ"] for r in neg.values()) == 0)
    # controle negatif 2 : une valeur de la bonne forme mais d'une AUTRE empreinte
    neg2 = new_hits(fps)
    scan_point("p3", {"content": "token=%s" % secrets.token_urlsafe(30)}, index, neg2, 50)
    check("autre valeur de meme forme = 0", sum(r["occ"] for r in neg2.values()) == 0)
    # champs ignores : une empreinte placee dans contentHash n'est pas comptee
    ign = new_hits(fps)
    scan_point("p4", {"contentHash": hexv}, index, ign, 50)
    check("contentHash ignore", sum(r["occ"] for r in ign.values()) == 0)
    # champ imbrique dans une liste
    nest = new_hits(fps)
    scan_point("p5", {"participants": ["user", "token=%s" % kv]}, index, nest, 50)
    check("liste (participants) analysee", nest[("KV", dict(fps)["KV"])]["occ"] >= 1)
    # taches recensees
    scan_point("p6", {"task_id": "t-1", "content": "token=%s" % kv}, index, nest, 50)
    check("task_id recensee", nest[("KV", dict(fps)["KV"])]["task_ids"].get("t-1") == 1)

    # empreintes : parse, refus des lignes mal formees
    import tempfile
    fd, path = tempfile.mkstemp(suffix=".txt")
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write("# commentaire\nA %s\nB %s  # court\n" % ("a" * 16, "b" * 16))
    check("parse de 2 empreintes", load_fingerprints(path) == [("A", "a" * 16), ("B", "b" * 16)])
    with open(path, "w", encoding="utf-8") as fh:
        fh.write("C abcdef\n")
    try:
        load_fingerprints(path)
        check("prefixe trop court refuse", False)
    except SystemExit:
        check("prefixe trop court refuse", True)
    os.remove(path)

    # accord avec les formes de roo-extensions quand le fichier est present (mesure, pas supposition)
    if os.path.exists(ROO_EXTENSIONS_SHAPES):
        try:
            import importlib.util
            spec = importlib.util.spec_from_file_location("stw", ROO_EXTENSIONS_SHAPES)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            check("4 formes identiques a secret-trace-workflow.py (%d formes la-bas)" % len(mod.SHAPES),
                  set(mod.SHAPES) == set(SHAPES) and all(mod.SHAPES[k] == SHAPES[k] for k in mod.SHAPES))
            data = text.encode("utf-8")
            for name, prefix in fps[:4]:
                target = {"algo": "sha256", "match": prefix}
                theirs = len(mod.scan_bytes(data, target, list(mod.SHAPES)))
                mine = sum(1 for (s, e), (v, sh) in candidates(text).items() if sha_prefix(v).startswith(prefix))
                check("meme compte que scan_bytes pour %s (%d/%d)" % (name, mine, theirs), mine == theirs)
        except Exception as exc:  # noqa: BLE001 - un echec d'import est un echec du controle
            check("formes de roo-extensions comparables (%s)" % exc, False)

    # la valeur ne sort jamais : ni valeur d'essai ni empreinte complete dans le rendu
    hits = new_hits(fps)
    scan_point("p1", {"task_id": "t-1", "content": text, "content_summary": hexv}, index, hits, 50)
    blob = json.dumps(summarise(hits)) + "\n".join(
        "%s %s %d" % (h["name"], h["prefix"], h["occurrences"]) for h in summarise(hits))
    check("aucune valeur d'essai dans la sortie", all(v not in blob for v in (hexv, alnum, jwt, kv, dotted.rstrip("."), upper, short, nokw)))
    check("seul le prefixe 16 hex dans la sortie", all(len(h["prefix"]) == 16 for h in summarise(hits)))

    checks += selftest_scan(tmpdir)
    shutil.rmtree(tmpdir, ignore_errors=True)

    failed = [n for n, ok in checks if not ok]
    for n, ok in checks:
        if not ok:
            print("  FAIL %s" % n)
    print("selftest count_index_secrets.py v%s : %d controles, %d echec(s)" % (VERSION, len(checks), len(failed)))
    return 0 if not failed else 1


def selftest_scan(tmpdir):
    """Controles du balayage complet : collection factice, horloge factice, aucun point reel lu
    (sauf l'unique requete serveur local de plus bas, sur 127.0.0.1, cle d'essai)."""
    import calendar as _cal
    import contextlib
    import http.server
    import io
    import secrets
    import threading
    checks = []

    def check(name, cond):
        checks.append((name, bool(cond)))

    def refused(name, fn):
        try:
            fn()
        except SystemExit:
            check(name, True)
        else:
            check(name, False)

    val = secrets.token_hex(24)
    fps = [("K1", sha_prefix(val)[:16])]
    index = build_index(fps)

    class Args(object):
        page_size = 2
        max_ids = 50
        limit = 0
        pages_per_sec = SCAN_PACE_DEFAULT

    def page(ids, nxt):
        return ([(i, {"task_id": "t-%s" % i, "content": "token=%s" % (val if i == "id-2" else secrets.token_hex(8))})
                 for i in ids], nxt)

    PAGES = [page(["id-1", "id-2"], "id-2"), page(["id-3", "id-4"], "id-4"), page(["id-5"], None)]

    class Fake(object):
        """Collection factice + horloge factice. `lat` duree d'une page ; `fail` numero de la requete en echec."""

        def __init__(self, pages=PAGES, lat=0.01, fail=None):
            self.pages, self.bodies, self.lat, self.fail, self.now, self.naps = list(pages), [], lat, fail, 1000.0, []
            self.starts = []  # horloge au DEBUT de chaque requete

        def scroll(self, collection, body):
            self.bodies.append(body)
            self.starts.append(self.now)
            if self.fail is not None and len(self.bodies) == self.fail:
                raise SystemExit("scroll HTTP 500 : factice")
            self.now += self.lat
            pts, nxt = self.pages.pop(0)
            return {"points": [{"id": i, "payload": pl} for i, pl in pts], "next_page_offset": nxt}

        def clock(self):
            return self.now

        def sleep(self, seconds):
            self.naps.append(seconds)
            self.now += seconds

    state = os.path.join(tmpdir, "state.json")
    stop = state + ".stop"

    def reset():
        for p in (state, stop, state + ".tmp"):
            if os.path.exists(p):
                os.remove(p)

    def run_scan(fake, args=None, deadline=None):
        return scan_all(fake, args or Args(), "coll", index, list(fps), fps, state, stop, deadline,
                        sleep=fake.sleep, clock=fake.clock)

    def state_doc():
        with open(state, "r", encoding="utf-8") as fh:
            return json.load(fh)

    # passe entiere
    reset()
    f = Fake()
    r = run_scan(f)
    doc = state_doc()
    check("balayage complet : 3 pages, 5 points, COMPLET (raison fin)",
          r["complete"] is True and r["reason"] == "end" and r["pages"] == 3 and r["read"] == 5)
    check("l'empreinte posee sur la page 2 est comptee (1 point, 1 occurrence)",
          r["hits"][fps[0]]["occ"] == 1 and r["hits"][fps[0]]["points"] == 1)
    check("aucune requete ne porte de filtre", all("filter" not in b for b in f.bodies))
    check("chaque page demande la charge utile, jamais le vecteur",
          all(b["with_payload"] is True and b["with_vector"] is False and b["limit"] == 2 for b in f.bodies))
    check("la 1re page part du debut, les suivantes apres le dernier identifiant lu",
          "offset" not in f.bodies[0] and f.bodies[1]["offset"] == "id-2" and f.bodies[2]["offset"] == "id-4")
    check("l'etat final dit complet et ne garde plus de point de reprise",
          doc["complete"] is True and doc["last_id"] is None and doc["reason"] == "end")
    check("l'etat ne porte aucune valeur", val not in open(state, "r", encoding="utf-8").read())
    check("le rythme est REEL : la page (0,01 s) compte dans l'intervalle, attente de 0,19 s, deux fois",
          len(f.naps) == 2 and all(abs(x - 0.19) < 1e-9 for x in f.naps))
    check("deux debuts de page consecutifs sont espaces d'exactement 0,2 s (5 pages/s REELS)",
          len(f.starts) == 3 and all(abs(b - a - 0.2) < 1e-9 for a, b in zip(f.starts, f.starts[1:])))
    check("pas de fichier temporaire laisse", not os.path.exists(state + ".tmp"))
    check("code de sortie d'une passe complete = 0", scan_exit(r["reason"], r["complete"]) == 0)

    # borne, puis reprise
    reset()
    limited = Args()
    limited.limit = 2
    r = run_scan(Fake(), limited)
    doc = state_doc()
    check("la borne --limit arrete proprement la passe (INCOMPLET, raison limite, code 4)",
          r["complete"] is False and r["reason"] == "limit" and r["pages"] == 1
          and scan_exit(r["reason"], r["complete"]) == EXIT_INCOMPLETE)
    check("l'etat garde le point de reprise et les compteurs de la passe",
          doc["last_id"] == "id-2" and doc["points_read"] == 2 and doc["pages"] == 1 and doc["passes"] == 1)
    f2 = Fake(PAGES[1:])
    r2 = run_scan(f2)
    check("la reprise repart APRES le dernier identifiant lu, sans rejouer de page",
          f2.bodies[0]["offset"] == "id-2" and r2["pages"] == 2)
    check("les compteurs s'additionnent (5 points, 3 pages, 2 passes)",
          r2["total_read"] == 5 and r2["total_pages"] == 3 and r2["passes"] == 2 and state_doc()["complete"] is True)
    check("l'occurrence d'une page lue a la passe 1 survive a la reprise", r2["hits"][fps[0]]["occ"] == 1)
    h = r2["hits"]
    check("etat : aller-retour des comptes sans perte", hits_load(hits_dump(h), fps) == h)
    check("etat : une empreinte qui n'est plus au fichier est ignoree",
          list(hits_load(hits_dump(h) + [{"name": "ZZ", "prefix": "0" * 16, "occ": 9, "points": 9, "shapes": {},
                                          "task_ids": {}, "evidence": []}], fps)) == fps)

    # fichier d'arret
    reset()
    open(stop, "w", encoding="utf-8").close()
    f = Fake()
    r = run_scan(f)
    check("fichier d'arret present avant le depart : aucune requete, raison stop-file",
          f.bodies == [] and r["reason"] == "stop-file" and r["pages"] == 0 and r["complete"] is False)
    reset()
    f = Fake()

    def stop_during(seconds):
        f.sleep(seconds)
        open(stop, "w", encoding="utf-8").close()
    r = scan_all(f, Args(), "coll", index, list(fps), fps, state, stop, None, sleep=stop_during, clock=f.clock)
    check("fichier d'arret pose pendant la passe : arret propre apres la page en cours",
          r["reason"] == "stop-file" and r["pages"] == 1 and state_doc()["last_id"] == "id-2"
          and scan_exit(r["reason"], r["complete"]) == EXIT_INCOMPLETE)

    # echeance
    reset()
    r = run_scan(Fake(), deadline=1000.1)
    check("echeance atteinte entre deux pages : arret propre, raison deadline, code 4",
          r["reason"] == "deadline" and r["pages"] == 1 and state_doc()["last_id"] == "id-2"
          and scan_exit(r["reason"], r["complete"]) == EXIT_INCOMPLETE)
    reset()
    check("echeance lointaine : la passe va au bout", run_scan(Fake(), deadline=9999.0)["complete"] is True)
    reset()
    r = run_scan(Fake(), deadline=999.0)
    check("echeance deja passee : aucune requete", r["reason"] == "deadline" and r["pages"] == 0)

    # ralentissement
    def gaps(fake):
        return [b - a for a, b in zip(fake.starts, fake.starts[1:])]

    reset()
    f = Fake(lat=0.9)
    r = run_scan(f)
    check("une page lente (0,9 s) fait attendre au moins ce temps, a chaque page lente",
          r["backoffs"] == 2 and len(f.naps) == 2 and all(abs(x - 0.9) < 1e-9 for x in f.naps))
    check("une page lente (0,9 s) : le debut suivant a 1,8 s (la page, PUIS l'attente), pas 0,9 s",
          r["backoffs"] == 2 and all(abs(g - 1.8) < 1e-9 for g in gaps(f)))
    reset()
    f = Fake(lat=0.3)
    r = run_scan(f)
    check("une page a 0,3 s ne ralentit pas et n'ajoute aucune attente : un debut tous les 0,3 s",
          r["backoffs"] == 0 and f.naps == [] and all(abs(g - 0.3) < 1e-9 for g in gaps(f)))

    # le rythme annonce est le rythme REEL (mesure 31/12 : l'attente s'ajoutait au temps de la page)
    reset()
    f = Fake(lat=0.148)
    r = run_scan(f)
    check("mesure 31/12 : page de 0,148 s a 5 pages/s => un debut de page tous les 0,2 s (avant : 0,348 s)",
          r["pages"] == 3 and all(abs(g - 0.2) < 1e-9 for g in gaps(f)) and all(abs(x - 0.052) < 1e-9 for x in f.naps))
    reset()
    fast = Args()
    fast.pages_per_sec = 10.0
    f = Fake(lat=0.01)
    r = run_scan(f, fast)
    check("--pages-per-sec 10 : un debut de page tous les 0,1 s (attente de 0,09 s)",
          all(abs(g - 0.1) < 1e-9 for g in gaps(f)) and all(abs(x - 0.09) < 1e-9 for x in f.naps))

    # erreur
    reset()
    f = Fake(fail=2)
    r = run_scan(f)
    doc = state_doc()
    check("une page en echec arrete la passe en ERREUR (code 2) ; cette page n'est comptee nulle part",
          r["reason"] == "error" and r["pages"] == 1 and r["read"] == 2 and scan_exit(r["reason"], False) == EXIT_ERROR)
    check("l'etat de reprise est celui de la derniere page LUE",
          doc["last_id"] == "id-2" and doc["complete"] is False and doc["reason"] == "error")
    check("le motif d'erreur est garde dans l'etat, sans la valeur d'essai",
          "factice" in doc["error"] and val not in json.dumps(doc))
    r2 = run_scan(Fake(PAGES[1:]))
    check("apres l'erreur la passe reprend et finit complete", r2["complete"] is True and r2["total_read"] == 5)
    reset()
    r = run_scan(Fake([page(["id-1"], "id-1"), ([], "x")]))
    check("une page VIDE rendue avec une suite n'est pas un PASS (raison empty-page, code 2)",
          r["reason"] == "empty-page" and r["pages"] == 1 and scan_exit(r["reason"], False) == EXIT_ERROR)

    # refus sur l'etat
    def refusal(label, mutate=None, args=None):
        reset()
        run_scan(Fake())
        doc = state_doc()
        if mutate:
            doc["complete"] = False
            mutate(doc)
        write_json_atomic(state, doc)
        refused(label, lambda: scan_all(Fake(), args or Args(), "coll", index, list(fps), fps, state, stop, None,
                                        sleep=lambda s: None, clock=lambda: 0.0))

    refusal("un etat COMPLETE est refuse (rien a relire)")
    refusal("un etat d'une AUTRE collection est refuse", lambda d: d.__setitem__("collection", "autre"))
    refusal("un etat ecrit avec un autre ensemble d'empreintes est refuse", lambda d: d.__setitem__("fingerprint_names", ["K1", "K2"]))
    other = Args()
    other.max_ids = 10
    refusal("un etat ecrit avec un autre --max-ids est refuse", lambda d: None, args=other)
    refusal("un etat sans champ est refuse", lambda d: d.pop("last_id"))
    reset()
    run_scan(Fake())
    with open(state, "w", encoding="utf-8") as fh:
        fh.write("{ pas du json")
    refused("un etat illisible est refuse",
            lambda: scan_all(Fake(), Args(), "coll", index, list(fps), fps, state, stop, None, sleep=lambda s: None, clock=lambda: 0.0))

    # echeance : lecture et refus
    check("echeance UTC lue et relue telle quelle",
          time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(parse_deadline("2026-12-31T13:00:00Z"))) == "2026-12-31T13:00:00Z"
          and parse_deadline("2026-12-31T13:00:00Z") - parse_deadline("2026-12-31T12:00:00Z") == 3600
          and parse_deadline("2026-12-31T13:00:00Z") == _cal.timegm((2026, 12, 31, 13, 0, 0)))
    for bad in ("2026-12-31T13:00:00", "2026-12-31T14:00:00+01:00", "2026-12-31T25:00:00Z", "2026-02-30T13:00:00Z", "31/12/2026 13:00"):
        refused("echeance refusee : %s" % bad, lambda b=bad: parse_deadline(b))

    # refus d'avant toute requete
    class A(object):
        scan_all, state, stop_file, deadline = False, None, None, None
        tasks, task_id, sample_windows, plant_pilot = None, [], 0, False
        pages_per_sec, page_size, sleep = SCAN_PACE_DEFAULT, 256, 0.0

    def refused_arg(label, **kw):
        a = A()
        for k, v in kw.items():
            setattr(a, k, v)
        refused(label, lambda: scan_checks(a))

    check("balayage complet bien forme : accepte, sans echeance", scan_checks(_set(A(), scan_all=True, state="s")) is None)
    check("balayage complet avec echeance : rendue en epoch", scan_checks(_set(A(), scan_all=True, state="s", deadline="2026-12-31T13:00:00Z")) == _cal.timegm((2026, 12, 31, 13, 0, 0)))
    check("hors balayage complet : rien a refuser (usages d'avant inchanges)", scan_checks(A()) is None)
    refused_arg("--scan-all sans --state est refuse", scan_all=True)
    refused_arg("--state sans --scan-all est refuse", state="s")
    refused_arg("--scan-all avec --plant-pilot est refuse", scan_all=True, state="s", plant_pilot=True)
    refused_arg("--scan-all avec --tasks est refuse", scan_all=True, state="s", tasks="conv.json")
    refused_arg("--scan-all avec --task-id est refuse", scan_all=True, state="s", task_id=["x"])
    refused_arg("--scan-all avec --sample-windows est refuse", scan_all=True, state="s", sample_windows=3)
    refused_arg("--scan-all avec --sleep est refuse", scan_all=True, state="s", sleep=0.1)
    refused_arg("--pages-per-sec nul est refuse", scan_all=True, state="s", pages_per_sec=0)
    refused_arg("--pages-per-sec negatif est refuse", scan_all=True, state="s", pages_per_sec=-1)
    refused_arg("--pages-per-sec 21 est refuse", scan_all=True, state="s", pages_per_sec=21)
    refused_arg("--page-size nul est refuse", scan_all=True, state="s", page_size=0)

    # rapport complet, par run_scan_all (sortie capturee, rythme reel : 0,4 s)
    class RA(Args):
        scan_all, stop_file, deadline = True, None, None
        collection, base = "coll", "http://127.0.0.1:1"
        out = None
    reset()
    out = os.path.join(tmpdir, "report.json")
    ra = RA()
    ra.state, ra.out = state, out
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        code = run_scan_all(ra, fps, Fake())
    text = buf.getvalue()
    with open(out, "r", encoding="utf-8") as fh:
        written = json.load(fh)
    check("run_scan_all : passe complete, code 0, sortie et rapport disent COMPLET / fin",
          code == 0 and "COMPLET, raison : end" in text and written["scan"]["complete"] is True and written["scan"]["exit"] == 0)
    check("run_scan_all : la sortie et le rapport ne portent aucune valeur", val not in text and val not in json.dumps(written))
    check("run_scan_all : le rapport garde le compte (1 point, 1 occurrence) et le nom de client",
          written["scopes"][0]["hits"][0]["points"] == 1 and written["scan"]["user_agent"] == USER_AGENT)
    reset()
    ra = RA()
    ra.state, ra.deadline = state, "1970-01-01T00:00:01Z"
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        code = run_scan_all(ra, fps, Fake())
    check("run_scan_all : echeance passee, code 4, sortie INCOMPLET / deadline, aucune page lue",
          code == EXIT_INCOMPLETE and "INCOMPLET, raison : deadline" in buf.getvalue() and state_doc()["pages"] == 0)
    reset()

    # le nom de client part bien sur le fil : unique requete REELLE de l'auto-test, serveur local,
    # cle d'essai aleatoire dans un fichier d'env jetable
    seen = {}

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            seen["ua"] = self.headers.get("User-Agent")
            seen["key"] = self.headers.get("api-key")
            self.rfile.read(int(self.headers.get("Content-Length") or 0))
            body = b'{"result":{"points":[],"next_page_offset":null}}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *unused):
            pass

    srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    env = os.path.join(tmpdir, "env.test")
    test_key = "test-" + secrets.token_hex(12)
    with open(env, "w", encoding="utf-8") as fh:
        fh.write("QDRANT__SERVICE__API_KEY=%s\n" % test_key)
    try:
        res = Qdrant("http://127.0.0.1:%d" % srv.server_address[1], env, timeout=SCAN_TIMEOUT).scroll("coll", {"limit": 1})
    finally:
        srv.shutdown()
        srv.server_close()
    # le nom attendu est ECRIT ici : comparer la constante a elle-meme ne verrait pas un remplacement
    check("la requete porte un User-Agent nomme (attribuable dans le journal d'acces)",
          seen.get("ua") == USER_AGENT == "qdrant-5917-count/" + VERSION)
    check("la cle d'API voyage en en-tete, construite dans le processus", seen.get("key") == test_key)
    check("une reponse vide est lue telle quelle", res == {"points": [], "next_page_offset": None})
    return checks


def _set(obj, **kw):
    for k, v in kw.items():
        setattr(obj, k, v)
    return obj


if __name__ == "__main__":
    sys.exit(main())
