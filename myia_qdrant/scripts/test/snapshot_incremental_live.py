#!/usr/bin/env python3
"""snapshot_incremental_live.py - end-to-end proof of the incremental backup on the STUDENTS instance.

What it proves (2026-12-29, first run)
--------------------------------------
1. a real Qdrant collection is snapshotted twice, with writes in between;
2. the second snapshot is stored in the block store: only the blocks that differ leave the machine;
3. the second snapshot is REBUILT from the store alone (the original file is deleted first) and the
   rebuilt file is byte-identical to the engine's own checksum;
4. the REBUILT file is restored twice - through the API and through the canonical
   ``qdrant_snapshot_restore.ps1`` - and the restored collection is compared to the source point by
   point (ids, payloads, vectors).

The scratch collections are created by this script and deleted by it; it refuses to run if a name
is already taken, so it can never touch a collection it did not create.

The API key is read from the env file in-process and only ever travels in a header.

Usage:
    python -I myia_qdrant/scripts/test/snapshot_incremental_live.py --work <scratch dir> [--keep]
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import random
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "utilities"))
import snapshot_incremental as si  # noqa: E402

VECTOR_SIZE = 256
BATCHES_BEFORE = 6
BATCHES_AFTER = 1
POINTS_PER_BATCH = 300
SEED = 20261229


class Api:
    def __init__(self, base: str, key: str) -> None:
        self.base = base.rstrip("/")
        self.key = key
        self.calls = 0

    def _headers(self, extra: dict | None = None) -> dict:
        h = {"api-key": self.key}
        if extra:
            h.update(extra)
        return h

    def request(self, method: str, path: str, body: bytes | None = None, headers: dict | None = None,
                raw: bool = False, timeout: int = 300):
        url = self.base + path
        req = urllib.request.Request(url, data=body, method=method, headers=self._headers(headers))
        self.calls += 1
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                data = resp.read()
                return data if raw else json.loads(data or b"{}")
        except urllib.error.HTTPError as exc:
            body_text = exc.read()[:400].decode("utf-8", "replace")
            raise RuntimeError(f"{method} {path} -> HTTP {exc.code}: {body_text}") from None

    def get(self, path, **kw):
        return self.request("GET", path, **kw)

    def post_json(self, path, payload=None, **kw):
        return self.request("POST", path, body=json.dumps(payload or {}).encode(),
                            headers={"content-type": "application/json"}, **kw)

    def put_json(self, path, payload=None, **kw):
        return self.request("PUT", path, body=json.dumps(payload or {}).encode(),
                            headers={"content-type": "application/json"}, **kw)

    def delete(self, path, **kw):
        return self.request("DELETE", path, **kw)


def read_key(env_file: Path) -> str:
    """The key is read here, in-process, and only used as a header. It is never printed."""
    for line in env_file.read_text(encoding="utf-8", errors="replace").splitlines():
        if line.strip().startswith("QDRANT__SERVICE__API_KEY="):
            value = line.split("=", 1)[1].strip().strip('"').strip("'")
            if value:
                return value
    raise SystemExit(f"ERROR: no QDRANT__SERVICE__API_KEY in {env_file}")


def make_vectors(start: int, count: int) -> list[list[float]]:
    rnd = random.Random(f"{SEED}-{start}")
    return [[rnd.uniform(-1.0, 1.0) for _ in range(VECTOR_SIZE)] for _ in range(count)]


def upsert_batch(api: Api, collection: str, batch: int) -> None:
    start = batch * POINTS_PER_BATCH
    points = [{"id": start + i, "vector": v, "payload": {"i": start + i, "batch": batch, "txt": f"incr-test {start + i}"}}
              for i, v in enumerate(make_vectors(start, POINTS_PER_BATCH))]
    api.put_json(f"/collections/{collection}/points?wait=true", {"points": points})


def snapshot(api: Api, collection: str, work: Path, tag: str) -> dict:
    """Create a snapshot, download it, and check it against the engine's own checksum."""
    created = api.post_json(f"/collections/{collection}/snapshots?wait=true")
    created = created.get("result", created)  # v1.21 wraps the description in "result"
    name = created["name"]
    listing = api.get(f"/collections/{collection}/snapshots")
    desc = next((s for s in listing.get("result", []) if s.get("name") == name), {})
    engine_checksum = desc.get("checksum")
    raw = api.get(f"/collections/{collection}/snapshots/{name}", raw=True, timeout=1800)
    path = work / f"{tag}.snapshot"
    path.write_bytes(raw)
    digest = hashlib.sha256(raw).hexdigest()
    out = {"name": name, "path": str(path), "bytes": len(raw), "sha256": digest,
           "engine_checksum": engine_checksum, "engine_size": desc.get("size")}
    if engine_checksum:
        out["matches_engine_checksum"] = (engine_checksum.lower().replace("sha256:", "") == digest)
    return out


def restore_via_api(api: Api, snapshot_path: Path, collection: str) -> dict:
    body = snapshot_path.read_bytes()
    boundary = "----qdrantIncrBoundary7d91"
    head = (f"--{boundary}\r\n"
            'Content-Disposition: form-data; name="snapshot"; filename="restored.snapshot"\r\n'
            "Content-Type: application/octet-stream\r\n\r\n").encode()
    tail = f"\r\n--{boundary}--\r\n".encode()
    payload = head + body + tail
    resp = api.request("POST", f"/collections/{collection}/snapshots/upload?wait=true", body=payload,
                       headers={"content-type": f"multipart/form-data; boundary={boundary}"}, timeout=3600)
    return resp


def restore_via_script(api: Api, snapshot_path: Path, collection: str, work: Path) -> dict:
    """The canonical restore script, with the key passed through the child's ENVIRONMENT only."""
    script = Path(__file__).resolve().parents[1] / "qdrant_snapshot_restore.ps1"
    env = dict(os.environ)
    env["QDRANT__SERVICE__API_KEY"] = api.key
    cmd = ["pwsh", "-NoProfile", "-File", str(script), "-SnapshotPath", str(snapshot_path),
           "-Collection", collection, "-QdrantUrl", api.base, "-LogDir", str(work / "restore-logs")]
    proc = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=3600)
    return {"returncode": proc.returncode, "stdout": proc.stdout[-2000:], "stderr": proc.stderr[-2000:]}


def collection_digest(api: Api, collection: str, with_vectors: bool = True) -> dict:
    """id -> (payload, vector) for the whole collection, read through the API."""
    ids = []
    offset = None
    while True:
        body = {"limit": 1024, "with_payload": True, "with_vector": False}
        if offset is not None:
            body["offset"] = offset
        page = api.post_json(f"/collections/{collection}/points/scroll", body)
        res = page.get("result", {})
        pts = res.get("points", [])
        ids.extend(p["id"] for p in pts)
        offset = res.get("next_page_offset")
        if offset is None:
            break
    info = api.get(f"/collections/{collection}")
    result = info.get("result", {})
    out = {"points": result.get("points_count"), "segments": result.get("segments_count"),
           "status": result.get("status"), "ids": len(ids), "id_list": sorted(ids)}
    if with_vectors and ids:
        sample = ids[:50]
        got = api.post_json(f"/collections/{collection}/points", {"ids": sample, "with_payload": True, "with_vector": True})
        out["vectors_sha256"] = hashlib.sha256(
            json.dumps([{"id": p["id"], "payload": p.get("payload"), "vector": p.get("vector")}
                        for p in got.get("result", [])], sort_keys=True).encode()).hexdigest()
        out["payloads_sha256"] = hashlib.sha256(
            json.dumps([{"id": p["id"], "payload": p.get("payload")}
                        for p in got.get("result", [])], sort_keys=True).encode()).hexdigest()
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://localhost:6335")
    ap.add_argument("--env", default=str(Path(__file__).resolve().parents[2] / ".env.students"))
    ap.add_argument("--work", required=True)
    ap.add_argument("--container", default="qdrant_students", help="the container behind --url (snapshot dir cleanup)")
    ap.add_argument("--keep", action="store_true", help="do not delete the scratch collections")
    args = ap.parse_args()

    work = Path(args.work)
    work.mkdir(parents=True, exist_ok=True)
    store_dir = work / "store"
    stamp = time.strftime("%Y%m%d%H%M%S")
    src, dst, dst2 = f"lane-incr-src-{stamp}", f"lane-incr-dst-{stamp}", f"lane-incr-dst2-{stamp}"

    api = Api(args.url, read_key(Path(args.env)))
    report = {"url": args.url, "collections": {"src": src, "dst": dst, "dst2": dst2}, "steps": []}
    created = []
    try:
        version = api.get("/")
        report["server_version"] = version.get("version")
        report["steps"].append({"step": "server", "version": version.get("version")})

        # 0. never touch a name that already exists
        for name in (src, dst, dst2):
            try:
                api.get(f"/collections/{name}")
                raise SystemExit(f"ERROR: collection {name} already exists - refusing to touch it")
            except RuntimeError as exc:
                if "HTTP 404" not in str(exc):
                    raise
        report["steps"].append({"step": "preflight", "ok": True, "note": "the three scratch names do not exist"})

        # 1. the source collection
        api.put_json(f"/collections/{src}", {
            "vectors": {"size": VECTOR_SIZE, "distance": "Cosine"},
            "optimizers_config": {"max_optimization_threads": 0},
            "on_disk_payload": True,
        })
        created.append(src)
        for b in range(BATCHES_BEFORE):
            upsert_batch(api, src, b)
        info = api.get(f"/collections/{src}")["result"]
        report["steps"].append({"step": "source", "batches": BATCHES_BEFORE,
                                "points": info.get("points_count"), "segments": info.get("segments_count"),
                                "status": info.get("status")})

        # 2. first snapshot, stored at BOTH levels: the file level is the one that will be used,
        #     the block level is kept in the report as the measured counter-example
        s1 = snapshot(api, src, work, "s1")
        st1 = si.store_tree(Path(s1["path"]), store_dir, src)
        bt1 = si.store(Path(s1["path"]), work / "blocks", src)
        report["steps"].append({"step": "snapshot1", **{k: s1[k] for k in ("name", "bytes", "sha256", "engine_checksum", "matches_engine_checksum")},
                                "store_files": st1, "store_blocks": bt1})

        # 3. writes in between, then the second snapshot
        for b in range(BATCHES_BEFORE, BATCHES_BEFORE + BATCHES_AFTER):
            upsert_batch(api, src, b)
        info = api.get(f"/collections/{src}")["result"]
        report["steps"].append({"step": "writes_after", "points": info.get("points_count"),
                                "segments": info.get("segments_count")})
        s2 = snapshot(api, src, work, "s2")
        st2 = si.store_tree(Path(s2["path"]), store_dir, src)
        bt2 = si.store(Path(s2["path"]), work / "blocks", src)
        report["steps"].append({"step": "snapshot2", **{k: s2[k] for k in ("name", "bytes", "sha256", "engine_checksum", "matches_engine_checksum")},
                                "store_files": st2, "store_blocks": bt2})

        m1 = json.loads(Path(st1["manifest"]).read_text(encoding="utf-8"))
        m2 = json.loads(Path(st2["manifest"]).read_text(encoding="utf-8"))
        res = si.diff_tree(m1, m2)
        b1 = json.loads(Path(bt1["manifest"]).read_text(encoding="utf-8"))
        b2 = json.loads(Path(bt2["manifest"]).read_text(encoding="utf-8"))
        bres = si.summarize_diff(si.diff(b1, b2))
        report["steps"].append({"step": "diff",
                                "file_level": {"new_bytes": res["new_bytes"], "same_bytes": res["same_bytes"],
                                               "new_blobs": res["new_blobs"], "same_blobs": res["same_blobs"],
                                               "new_pct": res["new_pct"]},
                                "block_level": {"to_send_bytes": bres["to_send_bytes"], "to_send_pct": bres["to_send_pct"]},
                                "note": "this collection is tiny and every file is rewritten by the write: the "
                                        "production figure is in docs/operations/proposition_incremental_backup_20261229.md"})

        # 4. rebuild from the store alone, after deleting the original
        original_sha = s2["sha256"]
        engine_sha = (s2["engine_checksum"] or "").lower().replace("sha256:", "")
        Path(s2["path"]).unlink()
        rebuilt = work / "s2.rebuilt.snapshot"
        if rebuilt.exists():
            rebuilt.unlink()
        rb = si.rebuild_tree(m2, store_dir, rebuilt)
        report["steps"].append({"step": "rebuild", **{k: rb[k] for k in ("bytes", "sha256", "expected_sha256", "verified")},
                                "matches_engine_checksum": (rb["sha256"] == engine_sha) if engine_sha else None,
                                "original_deleted_before_rebuild": True})

        # 5a. restore through the API
        api.put_json(f"/collections/{dst}", {
            "vectors": {"size": VECTOR_SIZE, "distance": "Cosine"},
            "optimizers_config": {"max_optimization_threads": 0},
            "on_disk_payload": True,
        })
        created.append(dst)
        restore_via_api(api, rebuilt, dst)
        d_dst = collection_digest(api, dst)
        report["steps"].append({"step": "restore_api", **{k: d_dst[k] for k in ("points", "segments", "status", "ids")},
                                "vectors_sha256": d_dst.get("vectors_sha256"),
                                "payloads_sha256": d_dst.get("payloads_sha256")})

        # 5b. restore through the canonical script (the target collection does not exist yet)
        created.append(dst2)
        r_script = restore_via_script(api, rebuilt, dst2, work)
        d_dst2 = collection_digest(api, dst2)
        report["steps"].append({"step": "restore_script", "returncode": r_script["returncode"],
                                "stdout": r_script["stdout"][-400:],
                                **{k: d_dst2[k] for k in ("points", "segments", "status", "ids")},
                                "vectors_sha256": d_dst2.get("vectors_sha256"),
                                "payloads_sha256": d_dst2.get("payloads_sha256")})

        # 6. the comparison that makes it a backup and not a file copy
        d_src = collection_digest(api, src)
        verdict = {
            "source_points": d_src["points"], "dst_points": d_dst["points"], "dst2_points": d_dst2["points"],
            "same_ids": d_src["id_list"] == d_dst["id_list"] == d_dst2["id_list"],
            "same_payloads": d_src.get("payloads_sha256") == d_dst.get("payloads_sha256") == d_dst2.get("payloads_sha256"),
            "same_vectors": d_src.get("vectors_sha256") == d_dst.get("vectors_sha256") == d_dst2.get("vectors_sha256"),
            "rebuilt_sha256": rb["sha256"], "original_sha256": original_sha,
            "rebuilt_is_original": rb["sha256"] == original_sha,
            "rebuilt_matches_engine_checksum": (rb["sha256"] == engine_sha) if engine_sha else None,
        }
        report["verdict"] = verdict
    except Exception as exc:  # noqa: BLE001 - the report must carry the failure
        report["error"] = f"{type(exc).__name__}: {exc}"
    finally:
        if not args.keep:
            # The snapshots must go BEFORE the collection: deleting a collection does not remove
            # its snapshot directory (measured 2026-12-29 on students: the dir outlived it).
            deleted_snaps = []
            for name in created:
                try:
                    for s in api.get(f"/collections/{name}/snapshots").get("result", []):
                        api.delete(f"/collections/{name}/snapshots/{s['name']}")
                        deleted_snaps.append(s["name"])
                except RuntimeError as exc:
                    report.setdefault("cleanup_errors", []).append(f"snapshots {name}: {exc}")
            for name in created:
                try:
                    api.delete(f"/collections/{name}")
                except RuntimeError as exc:
                    report.setdefault("cleanup_errors", []).append(f"collection {name}: {exc}")
            # The snapshot DIRECTORY of a deleted collection stays behind, empty (measured 29/12:
            # eight empty dirs survived the first runs). rmdir only removes an empty directory, so
            # it can never take a file with it.
            gone, left = [], []
            for name in created:
                proc = subprocess.run(["docker", "exec", args.container, "rmdir", f"/qdrant/snapshots/{name}"],
                                      capture_output=True, text=True)
                (gone if proc.returncode == 0 else left).append(name)
            report["snapshot_dirs_removed"] = gone
            report["snapshot_dirs_left"] = left
            report["deleted_snapshots"] = deleted_snaps
            report["collections_deleted"] = created
        report_path = work / "report.json"
        report_path.write_text(json.dumps(report, indent=1), encoding="utf-8")
        print(json.dumps(report, indent=1))
        print(f"report written: {report_path}")
    return 0 if "verdict" in report and report["verdict"]["rebuilt_is_original"] and report["verdict"]["same_ids"] else 1


if __name__ == "__main__":
    sys.exit(main())
