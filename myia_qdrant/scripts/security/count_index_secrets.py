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
CHARGE : `--tasks` ne lit que les points des conversations nommees. Un balayage complet lirait les
~56 Gio de `payload_storage` et remettrait les pages froides en route (classe d'episodes de lecture
du dossier du 23/11) : il n'est pas implemente ici, il serait une decision.
"""
import argparse
import hashlib
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
import uuid

VERSION = "1.0.0"
DEFAULT_ENV = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".env.production")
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
    args = ap.parse_args()

    if args.selftest:
        return selftest()

    if not args.fingerprints:
        raise SystemExit("--fingerprints est requis (fichier : <nom> <prefixe sha256>)")
    fps = load_fingerprints(args.fingerprints)
    q = Qdrant(args.base, args.env_file)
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

    failed = [n for n, ok in checks if not ok]
    for n, ok in checks:
        if not ok:
            print("  FAIL %s" % n)
    print("selftest count_index_secrets.py v%s : %d controles, %d echec(s)" % (VERSION, len(checks), len(failed)))
    return 0 if not failed else 1


if __name__ == "__main__":
    sys.exit(main())
