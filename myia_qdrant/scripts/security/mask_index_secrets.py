"""Masquage des secrets dans les points de l'index Qdrant (issue roo-extensions #5917).

usage: python mask_index_secrets.py --fingerprints FILE --report REPORT.json [--execute]
                                     [--backup-dir DIR] [--restore BACKUP.json.gz]
                                     [--collection NAME] [--env-file FILE]

Ce que fait l'outil, dans cet ordre :
  1. lit le RAPPORT de recensement (produit par `count_index_secrets.py`) et en tire la liste
     des points a traiter (les points ou une empreinte a ete vue) ;
  2. relit chaque point (payload + vecteur) ;
  3. remplace, DANS LE TEXTE DU POINT, chaque valeur dont l'empreinte sha256 correspond a une
     empreinte de la liste, par un marqueur `[REDACTE:<nom>]` ;
  4. **recalcule le vecteur** a partir du texte masque (le vecteur de l'indexeur est l'embedding
     de `chunk.content` -- un texte masque avec un ancien vecteur ne se retrouve plus) ;
  5. ecrit une SAUVEGARDE (payload + vecteur d'origine) hors depot ;
  6. n'ecrit dans l'index QUE si `--execute` est donne ;
  7. `--restore BACKUP` reecrit les points d'origine (retour arriere verifie).

Contraintes tenues :
  - AUCUNE valeur n'est affichee, journalee ou ecrite sur une ligne de commande : seuls des
    empreintes (prefixe sha256 sur 16 hex), des identifiants de point, des champs et des comptes
    sortent de l'outil ;
  - la cle de l'API Qdrant et la cle d'embedding sont lues EN PROCESSUS et envoyees en-tete ;
  - par defaut, l'outil ne fait AUCUNE ecriture (dry-run) ;
  - le masquage ne vaut QUE si la source est masquee aussi : au-dessus de 5 M points, le
    `preflightDedupByChunkId` de l'indexeur est saute, donc une re-indexation REECRIT le point
    et rendrait la valeur (`VectorIndexer.ts` l. 1439-1443).
"""
import argparse
import base64
import gzip
import json
import os
import struct
import sys
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

from count_index_secrets import (Qdrant, build_index, candidates, load_fingerprints,  # noqa: E402
                                sha_prefix, SKIP_FIELDS, DIM)

VERSION = "1.0.0"
DEFAULT_ENV = os.path.join(HERE, "..", "..", ".env.production")
DEFAULT_BACKUP = "D:/qdrant-backups/secret-mask"
MARKER = "[REDACTE:%s]"


# --------------------------------------------------------------------------------------------
# texte
# --------------------------------------------------------------------------------------------
def mask_text(text, index, names):
    """Remplace chaque valeur dont l'empreinte est connue par son marqueur.

    Rend (texte masque, nombre de valeurs masquees). Les positions sont prises du texte courant
    (elles ne sont pas reprises du rapport) : le texte peut avoir bouge depuis le recensement.
    """
    hits = []
    for (s, e), (value, shape) in candidates(text).items():
        h = sha_prefix(value)
        for key in index.get(h[:16], ()):
            if h.startswith(key[1]):
                hits.append((s, e, names[key[1]]))
                break
    if not hits:
        return text, 0
    hits.sort()
    out, last, n = [], 0, 0
    for s, e, name in hits:
        if s < last:                     # chevauchement : on garde le premier
            continue
        out.append(text[last:s])
        out.append(MARKER % name)
        last = e
        n += 1
    out.append(text[last:])
    return "".join(out), n


def mask_payload(payload, index, names):
    """Masque tous les champs texte du payload. Rend (payload masque, {champ: n})."""
    out = dict(payload or {})
    counts = {}
    for key, value in list(out.items()):
        if not isinstance(value, str) or key in SKIP_FIELDS:
            continue
        masked, n = mask_text(value, index, names)
        if n:
            out[key] = masked
            counts[key] = n
    return out, counts


# --------------------------------------------------------------------------------------------
# embedding
# --------------------------------------------------------------------------------------------
class Embedder(object):
    """Client d'embedding OpenAI-compatible. La cle est lue en processus, jamais en argument."""

    def __init__(self, env_file):
        self.base, self.key, self.model = self._read(env_file)

    @staticmethod
    def _read(env_file):
        base = key = model = None
        with open(env_file, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.strip()
                if line.startswith("EMBEDDING_API_BASE_URL") and "=" in line:
                    base = line.split("=", 1)[1].strip().strip('"').strip("'")
                elif line.startswith("EMBEDDING_API_KEY") and "=" in line:
                    key = line.split("=", 1)[1].strip().strip('"').strip("'")
                elif line.startswith("EMBEDDING_MODEL") and "=" in line:
                    model = line.split("=", 1)[1].strip().strip('"').strip("'")
        if not (base and key and model):
            raise SystemExit("env incomplet dans %s (EMBEDDING_API_BASE_URL / _KEY / _MODEL)" % env_file)
        return base.rstrip("/"), key, model

    def embed(self, text):
        body = json.dumps({"input": text, "model": self.model}).encode("utf-8")
        req = urllib.request.Request(self.base + "/embeddings", data=body, method="POST")
        req.add_header("Authorization", "Bearer " + self.key)
        req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=120) as resp:
                doc = json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            raise SystemExit("embedding HTTP %d" % exc.code)
        vec = (doc.get("data") or [{}])[0].get("embedding")
        if not vec or len(vec) != DIM:
            raise SystemExit("embedding inattendu : %s dims" % (len(vec) if vec else "aucun"))
        return vec


def cosine(a, b):
    dot = sum(x * y for x, y in zip(a, b))
    na = sum(x * x for x in a) ** 0.5
    nb = sum(y * y for y in b) ** 0.5
    return (dot / (na * nb)) if na and nb else 0.0


# --------------------------------------------------------------------------------------------
# auto-test
# --------------------------------------------------------------------------------------------
def selftest():
    """Controles de la fonction de masquage, sans Qdrant et sans reseau."""
    checks = []

    def check(name, cond):
        checks.append((name, bool(cond)))

    value = "essai-a-blanc-5917-" + "a1b2c3d4e5f6" * 3      # 48 caracteres, forme alnum
    prefix = sha_prefix(value)
    index = build_index([("CLE_ESSAI", prefix)])
    names = {prefix: "CLE_ESSAI"}

    text = "avant %s apres" % value
    masked, n = mask_text(text, index, names)
    check("la valeur est masquee", n == 1 and value not in masked)
    check("le marqueur porte le nom de la cle", "[REDACTE:CLE_ESSAI]" in masked)
    check("le reste du texte est intact", masked.startswith("avant ") and masked.endswith(" apres"))

    # une valeur qui n'est pas dans la liste reste intacte
    other = "0123456789abcdef0123456789abcdef"
    masked2, n2 = mask_text("rien %s rien" % other, index, names)
    check("une valeur inconnue n'est pas masquee", n2 == 0 and other in masked2)

    # deux occurrences
    masked3, n3 = mask_text("%s et %s" % (value, value), index, names)
    check("deux occurrences sont masquees", n3 == 2 and value not in masked3)

    # payload : les champs non textuels et les champs d'identifiant sont laisses tels quels
    payload = {"content": text, "count": 3, "chunk_id": value, "contentHash": "0" * 64}
    mp, counts = mask_payload(payload, index, names)
    check("le champ texte est masque", counts == {"content": 1} and value not in mp["content"])
    check("un champ non textuel est intact", mp["count"] == 3)
    check("un champ d'identifiant est intact", mp["chunk_id"] == value)

    # vecteur : aller-retour encode/decode
    vec = [0.5, -1.25, 3.0]
    check("aller-retour du vecteur exact", decode_vector(encode_vector(vec)) == vec)
    check("cosine d'un vecteur avec lui-meme = 1", abs(cosine(vec, vec) - 1.0) < 1e-9)

    failed = [n for n, ok in checks if not ok]
    for n, ok in checks:
        if not ok:
            print("  FAIL %s" % n)
    print("selftest mask_index_secrets.py : %d controles, %d echec(s)" % (len(checks), len(failed)))
    return 0 if not failed else 1


# --------------------------------------------------------------------------------------------
# points
# --------------------------------------------------------------------------------------------
def report_point_ids(report):
    """Les points a traiter : tous ceux ou le recensement a vu une empreinte."""
    ids = []
    for scope in report.get("scopes", []):
        for hit in scope.get("hits", []):
            for ev in hit.get("evidence", []):
                pid = ev.get("point_id")
                if pid and pid not in ids:
                    ids.append(pid)
    return ids


def retrieve(q, collection, point_ids, batch=64):
    """Relit les points (payload + vecteur) par groupes."""
    out = {}
    for i in range(0, len(point_ids), batch):
        chunk = point_ids[i:i + batch]
        st, res = q.call("/collections/%s/points" % collection,
                         {"ids": chunk, "with_payload": True, "with_vector": True})
        if st != 200:
            raise SystemExit("retrieve HTTP %d sur %d points" % (st, len(chunk)))
        for point in (res or {}).get("result", []) or []:
            out[str(point["id"])] = point
    return out


def encode_vector(vec):
    return base64.b64encode(struct.pack("<%df" % len(vec), *vec)).decode("ascii")


def decode_vector(blob):
    raw = base64.b64decode(blob.encode("ascii"))
    return list(struct.unpack("<%df" % (len(raw) // 4), raw))


# --------------------------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------------------------
def main():
    ap = argparse.ArgumentParser(description="masque les secrets dans les points de l'index")
    ap.add_argument("--fingerprints", help="fichier `<nom> <prefixe sha256>`")
    ap.add_argument("--report", help="rapport JSON du recensement (count_index_secrets.py)")
    ap.add_argument("--restore", help="sauvegarde JSON.gz a reecrire (retour arriere)")
    ap.add_argument("--collection", default="roo_tasks_semantic_index")
    ap.add_argument("--base", default="http://127.0.0.1:6333")
    ap.add_argument("--env-file", default=DEFAULT_ENV)
    ap.add_argument("--backup-dir", default=DEFAULT_BACKUP)
    ap.add_argument("--execute", action="store_true", help="ecrire dans l'index (defaut : dry-run)")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--out")
    args = ap.parse_args()

    if args.selftest:
        return selftest()

    q = Qdrant(args.base, args.env_file)

    # ---- retour arriere ----
    if args.restore:
        with gzip.open(args.restore, "rt", encoding="utf-8") as fh:
            backup = json.load(fh)
        if not args.execute:
            print("DRY-RUN : %d points seraient reecrits a l'etat d'origine (ajouter --execute)"
                  % len(backup["points"]))
            return 0
        points = [{"id": p["id"], "vector": decode_vector(p["vector_b64"]),
                   "payload": p["payload"]} for p in backup["points"]]
        st, res = q.call("/collections/%s/points?wait=true" % args.collection,
                         {"points": points}, method="PUT")
        if st != 200:
            raise SystemExit("restauration refusee HTTP %d : %s" % (st, json.dumps(res)[:300]))
        print("RESTAURATION : %d points reecrits (etat d'origine)" % len(points))
        return 0

    if not args.fingerprints or not args.report:
        raise SystemExit("--fingerprints et --report sont obligatoires")

    fps = load_fingerprints(args.fingerprints)
    index = build_index(fps)
    names = {prefix: name for name, prefix in fps}
    with open(args.report, "r", encoding="utf-8") as fh:
        report = json.load(fh)
    ids = report_point_ids(report)
    if not ids:
        raise SystemExit("aucun point dans le rapport")

    print("masquage #5917 — outil v%s — collection %s — %d points" % (VERSION, args.collection, len(ids)))
    print("mode : %s" % ("EXECUTION (ecriture dans l'index)" if args.execute else "DRY-RUN (aucune ecriture)"))

    points = retrieve(q, args.collection, ids)
    missing = [i for i in ids if i not in points]
    if missing:
        print("  points introuvables : %d" % len(missing))

    embedder = Embedder(args.env_file)
    plan = []
    total_masked = 0
    for pid, point in points.items():
        payload = point.get("payload") or {}
        masked, counts = mask_payload(payload, index, names)
        n = sum(counts.values())
        if not n:
            continue
        total_masked += n
        old_vec = point.get("vector") or []
        plan.append({"id": pid, "payload": masked, "counts": counts, "old_vector": old_vec,
                     "task_id": payload.get("task_id"), "fields": sorted(counts)})
    plan.sort(key=lambda p: p["id"])

    print("  points a masquer : %d (occurrences : %d)" % (len(plan), total_masked))
    for item in plan[:10]:
        print("    %s  %s  %s" % (item["id"], item["fields"], item["counts"]))
    if len(plan) > 10:
        print("    ... %d autres" % (len(plan) - 10))

    if not args.execute:
        print("DRY-RUN : rien n'a ete ecrit. Relancer avec --execute apres la porte [REPAIRED].")
        return 0

    # ---- sauvegarde AVANT l'ecriture ----
    os.makedirs(args.backup_dir, exist_ok=True)
    stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
    backup_path = os.path.join(args.backup_dir, "backup-%s.json.gz" % stamp)
    backup = {"collection": args.collection, "created_utc": stamp,
              "points": [{"id": p["id"], "payload": points[p["id"]].get("payload") or {},
                          "vector_b64": encode_vector(points[p["id"]].get("vector") or [0.0] * DIM),
                          "task_id": p["task_id"]} for p in plan]}
    with gzip.open(backup_path, "wt", encoding="utf-8") as fh:
        json.dump(backup, fh)
    with gzip.open(backup_path, "rt", encoding="utf-8") as fh:
        reread = json.load(fh)
    if len(reread["points"]) != len(plan):
        raise SystemExit("sauvegarde illisible : %d points contre %d" % (len(reread["points"]), len(plan)))
    print("  sauvegarde : %s (%d points, relue)" % (backup_path, len(reread["points"])))

    # ---- embeddings + ecriture ----
    cosines = []
    written = 0
    for i, item in enumerate(plan):
        vec = embedder.embed(item["payload"].get("content") or "")
        if item["old_vector"]:
            cosines.append(cosine(item["old_vector"], vec))
        body = {"points": [{"id": item["id"], "vector": vec, "payload": item["payload"]}]}
        st, res = q.call("/collections/%s/points?wait=true" % args.collection, body, method="PUT")
        if st != 200:
            raise SystemExit("ecriture refusee HTTP %d sur %s : %s" % (st, item["id"], json.dumps(res)[:200]))
        written += 1
        if written % 10 == 0:
            print("    %d/%d points ecrits" % (written, len(plan)))

    if cosines:
        cosines.sort()
        print("  cosine(ancien vecteur, nouveau vecteur) : min %.4f median %.4f max %.4f"
              % (cosines[0], cosines[len(cosines) // 2], cosines[-1]))
    print("  points ecrits : %d" % written)
    print("  SAUVEGARDE : %s  (retour arriere : --restore %s)" % (backup_path, backup_path))
    return 0


if __name__ == "__main__":
    sys.exit(main())
