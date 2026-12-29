#!/usr/bin/env python3
"""snapshot_incremental.py - member-level deduplication for Qdrant ``.snapshot`` files.

Why
---
Qdrant has no incremental snapshot: every call to ``POST /collections/<c>/snapshots`` writes a
complete archive. But that archive is an UNCOMPRESSED tar whose members are laid out one per
segment (measured 2026-12-29 on a v1.21.0 production snapshot and on a v1.20.x students one):

    0/segments/<segment uuid>.tar   x N   each segment is a tar of its own, header mtime = 0
    0/wal/open-N, 0/wal/first-index       sparse WAL members (real mtime, change every time)
    0/newest_clocks.json, 0/replica_state.json, 0/shard_config.json
    version.info, config.json, shard_key_mapping.json, payload_index.json

A segment that did not change between two snapshots is the SAME bytes in both archives, so its
block (512-byte header + content + padding) can be stored once and shared. Only the blocks that
differ have to leave the machine.

What it does
------------
  scan     list the member blocks of a snapshot (offset, length, sha256) -> manifest JSON
  store    copy every block that the store does not hold yet (content-addressed) + the manifest
  diff     compare two manifests: added / changed / removed blocks and their bytes
  rebuild  rebuild the complete snapshot from the store, then verify its sha256
  prune    list the blobs no manifest references any more (nothing is deleted without --execute)

A block is addressed by the sha256 of its bytes, so a rebuild is a plain concatenation and the
rebuilt file is byte-identical to the original: ``rebuild`` exits 2 when it is not.

The store is a directory tree, so it maps one-to-one onto any file target (a disk, a Drive
folder through the existing uploader)::

    <store>/blobs/<first two hex digits>/<sha256>
    <store>/manifests/<collection>/<snapshot file name>.json

Standard library only. Nothing here talks to Qdrant or to Drive.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import tarfile
import time
from pathlib import Path

TOOL = "snapshot_incremental.py/1.0"
BLOCK = 512
CHUNK = 8 << 20  # 8 MiB read unit


class ToolError(Exception):
    """A failure that is reported as a message, not a traceback."""


# ---------------------------------------------------------------- hashing / copying

def sha256_range(path: Path, start: int, length: int | None = None) -> tuple[str, int]:
    """sha256 of ``length`` bytes of ``path`` from ``start`` (to the end when length is None)."""
    h = hashlib.sha256()
    done = 0
    with open(path, "rb", buffering=0) as f:
        f.seek(start)
        while length is None or done < length:
            want = CHUNK if length is None else min(CHUNK, length - done)
            buf = f.read(want)
            if not buf:
                break
            h.update(buf)
            done += len(buf)
    return h.hexdigest(), done


def sha256_file(path: Path) -> str:
    digest, _ = sha256_range(path, 0, None)
    return digest


def copy_range(src: Path, start: int, length: int, dst: Path) -> str:
    """Copy exactly ``length`` bytes; the partial file is renamed only once complete and hashed."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    part = dst.with_name(dst.name + ".part")
    h = hashlib.sha256()
    done = 0
    try:
        with open(src, "rb", buffering=0) as fin, open(part, "wb", buffering=0) as fout:
            fin.seek(start)
            while done < length:
                buf = fin.read(min(CHUNK, length - done))
                if not buf:
                    raise ToolError(f"short read on {src}: {done} of {length} bytes")
                fout.write(buf)
                h.update(buf)
                done += len(buf)
            fout.flush()
            os.fsync(fout.fileno())
    except BaseException:
        part.unlink(missing_ok=True)
        raise
    os.replace(part, dst)
    return h.hexdigest()


# ---------------------------------------------------------------- scan

def scan(path: Path, with_hash: bool = True) -> dict:
    """Member table of a snapshot tar.

    Member i owns the byte range [offset_i, offset_{i+1}) - header, content, padding and, for a
    sparse member, its sparse map. The last member ends where the archive's end-of-archive marker
    begins; everything after it is the zero tail.
    """
    size = os.path.getsize(path)
    started = time.time()
    with tarfile.open(path, "r:") as tf:
        members = tf.getmembers()
        end_marker = tf.offset  # offset of the first zero block of the end-of-archive marker
    if not members:
        raise ToolError(f"{path}: no tar member found - not a Qdrant snapshot?")
    table = []
    for i, m in enumerate(members):
        start = m.offset
        end = members[i + 1].offset if i + 1 < len(members) else end_marker
        length = end - start
        if length <= 0 or length % BLOCK:
            raise ToolError(f"{path}: member {m.name!r} has an impossible block length {length}")
        if with_hash:
            digest, n = sha256_range(path, start, length)
            if n != length:
                raise ToolError(f"{path}: short read on member {m.name!r}")
        else:
            digest = None
        table.append({
            "name": m.name,
            "type": (m.type or b"0").decode("ascii", "replace"),
            "size": m.size,
            "offset": start,
            "length": length,
            "sha256": digest,
        })
    tail = size - end_marker
    if tail < 2 * BLOCK:
        raise ToolError(f"{path}: no end-of-archive marker (tail = {tail} bytes)")
    # The tail must be zeros: a rebuild writes zeros, anything else would not round-trip.
    zeros = bytes(CHUNK)
    with open(path, "rb", buffering=0) as f:
        f.seek(end_marker)
        left = tail
        while left:
            buf = f.read(min(CHUNK, left))
            if not buf:
                raise ToolError(f"{path}: short read in the tail")
            if buf.strip(b"\0"):
                raise ToolError(f"{path}: {buf.strip(b'\0').__len__()} non-zero byte(s) after the last member")
            left -= len(buf)
    manifest = {
        "tool": TOOL,
        "snapshot": path.name,
        "size": size,
        "members": table,
        "tail_bytes": tail,
        "hashed": bool(with_hash),
    }
    if with_hash:
        manifest["sha256"] = sha256_file(path)
        manifest["scan_seconds"] = round(time.time() - started, 3)
    return manifest


def is_segment(member: dict) -> bool:
    return member["name"].startswith("0/segments/") and member["name"].endswith(".tar")


# ---------------------------------------------------------------- store

def blob_path(store: Path, digest: str) -> Path:
    return store / "blobs" / digest[:2] / digest


def manifest_path(store: Path, manifest: dict, collection: str) -> Path:
    return store / "manifests" / collection / (manifest["snapshot"] + ".json")


def store(snapshot: Path, store_dir: Path, collection: str, with_hash: bool = True) -> dict:
    manifest = scan(snapshot, with_hash)
    if not with_hash:
        raise ToolError("store needs block hashes (scan --no-hash is a listing only)")
    stats = {"blocks": len(manifest["members"]), "new_blocks": 0, "new_bytes": 0,
             "reused_blocks": 0, "reused_bytes": 0}
    for mem in manifest["members"]:
        digest = mem["sha256"]
        dst = blob_path(store_dir, digest)
        if dst.exists() and dst.stat().st_size == mem["length"]:
            stats["reused_blocks"] += 1
            stats["reused_bytes"] += mem["length"]
            continue
        written = copy_range(snapshot, mem["offset"], mem["length"], dst)
        if written != digest:
            dst.unlink(missing_ok=True)
            raise ToolError(f"blob {digest} read back as {written} - source changed under us")
        stats["new_blocks"] += 1
        stats["new_bytes"] += mem["length"]
    out = manifest_path(store_dir, manifest, collection)
    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_name(out.name + ".part")
    tmp.write_text(json.dumps(manifest, indent=1), encoding="utf-8")
    os.replace(tmp, out)
    stats["snapshot_bytes"] = manifest["size"]
    stats["manifest"] = str(out)
    return stats


# ---------------------------------------------------------------- diff

def diff(old: dict, new: dict) -> dict:
    old_by_hash = {m["sha256"]: m for m in old["members"]}
    old_names = {m["name"] for m in old["members"]}
    new_hashes = {m["sha256"] for m in new["members"]}
    res = {"same": [], "changed": [], "added": [], "removed": []}
    for m in new["members"]:
        if m["sha256"] in old_by_hash:
            res["same"].append(m)
        elif m["name"] in old_names:
            res["changed"].append(m)
        else:
            res["added"].append(m)
    for m in old["members"]:
        if m["sha256"] not in new_hashes:
            res["removed"].append(m)
    return res


def summarize_diff(res: dict) -> dict:
    out = {}
    for key, items in res.items():
        out[key + "_blocks"] = len(items)
        out[key + "_bytes"] = sum(m["length"] for m in items)
    to_send = out["changed_bytes"] + out["added_bytes"]
    total = out["same_bytes"] + to_send
    out["to_send_bytes"] = to_send
    out["new_total_bytes"] = total
    out["to_send_pct"] = round(100.0 * to_send / total, 3) if total else 0.0
    return out


# ---------------------------------------------------------------- rebuild

def rebuild(manifest: dict, store_dir: Path, out: Path, verify: bool = True) -> dict:
    """Concatenate the blocks listed by the manifest, then the zero tail.

    Every blob is hashed while it is copied; a blob whose bytes do not match its name stops the
    rebuild (exit 2) - a silent corruption must not become a 'restored' collection.
    """
    started = time.time()
    out.parent.mkdir(parents=True, exist_ok=True)
    part = out.with_name(out.name + ".part")
    whole = hashlib.sha256()
    copied = 0
    try:
        with open(part, "wb", buffering=0) as fout:
            for mem in manifest["members"]:
                src = blob_path(store_dir, mem["sha256"])
                if not src.exists():
                    raise ToolError(f"missing blob {mem['sha256']} (member {mem['name']})")
                h = hashlib.sha256()
                left = mem["length"]
                with open(src, "rb", buffering=0) as fin:
                    while left:
                        buf = fin.read(min(CHUNK, left))
                        if not buf:
                            raise ToolError(f"blob {mem['sha256']} is short by {left} bytes")
                        fout.write(buf)
                        h.update(buf)
                        whole.update(buf)
                        left -= len(buf)
                got = h.hexdigest()
                if got != mem["sha256"]:
                    raise ToolError(f"blob {mem['sha256']} read back as {got} - corrupted store")
                copied += mem["length"]
            pad = bytes(CHUNK)
            left = manifest["tail_bytes"]
            while left:
                n = min(CHUNK, left)
                fout.write(pad[:n])
                whole.update(pad[:n])
                left -= n
            fout.flush()
            os.fsync(fout.fileno())
    except BaseException:
        part.unlink(missing_ok=True)
        raise
    if out.exists():
        raise ToolError(f"{out} already exists - remove it first (nothing overwritten)")
    os.replace(part, out)
    result = {"out": str(out), "bytes": copied + manifest["tail_bytes"], "expected_bytes": manifest["size"],
              "sha256": whole.hexdigest(), "seconds": round(time.time() - started, 3)}
    if result["bytes"] != manifest["size"]:
        raise ToolError(f"rebuilt {result['bytes']} bytes, manifest says {manifest['size']}")
    expected = manifest.get("sha256")
    if expected:
        result["expected_sha256"] = expected
        result["verified"] = (expected == result["sha256"])
        if verify and not result["verified"]:
            raise ToolError(f"rebuilt file hashes to {result['sha256']}, original is {expected}")
    else:
        result["verified"] = None
    return result


# ---------------------------------------------------------------- prune

def prune(store_dir: Path) -> dict:
    referenced = set()
    manifests = sorted((store_dir / "manifests").rglob("*.json")) if (store_dir / "manifests").exists() else []
    for mf in manifests:
        doc = json.loads(mf.read_text(encoding="utf-8"))
        if "tree" in doc:
            def collect(container: dict) -> None:
                for node in container["members"]:
                    if node["kind"] == "tar":
                        collect(node["inner"])
                    else:
                        referenced.add(node["data"])
            collect(doc["tree"])
        else:
            for mem in doc["members"]:
                referenced.add(mem["sha256"])
    orphans = []
    blobs_root = store_dir / "blobs"
    if blobs_root.exists():
        for blob in sorted(blobs_root.glob("*/*")):
            if blob.is_file() and blob.stem not in referenced:
                orphans.append(blob)
    return {"manifests": len(manifests), "referenced": len(referenced),
            "orphans": len(orphans), "orphan_bytes": sum(b.stat().st_size for b in orphans),
            "orphan_list": [str(b) for b in orphans]}


def _print_tree(container: dict, depth: int) -> None:
    for node in container["members"]:
        pad = "  " * depth
        if node["kind"] == "tar":
            print(f"{pad}{node['name']}  [tar {node['size']} bytes]")
            _print_tree(node["inner"], depth + 1)
        else:
            print(f"{pad}{node['name']}  [{node['data_length']} bytes] {node.get('data', '-')}")


# ---------------------------------------------------------------- tree (file level)
#
# The block level above is the wrong unit for a collection that is being written to - measured
# 2026-12-29: between two snapshots of the same collection EVERY segment block differs (a write
# touches the id tracker of each segment, and a restart rewrites the deleted-flag files), so
# block-level reuse was 0.2 %. One level down, a segment tar is itself a tar of plain files, and
# only the files that really changed differ. The tree store separates what identifies a file
# (its CONTENT, hashed without its tar header) from what makes the archive byte-identical (the
# headers, packed once per snapshot): a file rewritten with the same content costs nothing.
#
# manifest = a tree of tar containers; every member carries the index of its 512-byte header in
# the snapshot's header pack, and every leaf the sha256 of its data:
#
#   {"kind":"tar","members":[{"name":..,"header":<index in pack>,
#        "kind":"tar","size":..,"padding":..,"inner":{"members":[..],"tail_bytes":..}}
#       or {"kind":"blob","data":"<sha256>","data_length":..}], "tail_bytes":..}

class SubFile:
    """A seekable read-only view of [start, end) of a file, with positions relative to start."""

    def __init__(self, path: Path, start: int, end: int) -> None:
        self.f = open(path, "rb", buffering=0)
        self.start = start
        self.end = end
        self.pos = start

    def read(self, n: int = -1) -> bytes:
        if n is None or n < 0:
            n = self.end - self.pos
        n = min(n, self.end - self.pos)
        if n <= 0:
            return b""
        self.f.seek(self.pos)
        buf = self.f.read(n)
        self.pos += len(buf)
        return buf

    def seek(self, offset: int, whence: int = 0) -> int:
        base = (self.start, self.pos, self.end)[whence]
        self.pos = min(max(base + offset, self.start), self.end)
        return self.tell()

    def tell(self) -> int:
        return self.pos - self.start

    def close(self) -> None:
        self.f.close()


def _assert_zeros(path: Path, off: int, length: int, what: str) -> None:
    with open(path, "rb", buffering=0) as f:
        f.seek(off)
        left = length
        while left:
            buf = f.read(min(CHUNK, left))
            if not buf:
                raise ToolError(f"{path}: short read in {what}")
            if buf.strip(b"\0"):
                raise ToolError(f"{path}: non-zero bytes in {what}")
            left -= len(buf)


def _is_nested_tar(path: Path, data_offset: int) -> bool:
    with open(path, "rb", buffering=0) as f:
        f.seek(data_offset + 257)
        return f.read(5) == b"ustar"


def _roundup(n: int) -> int:
    return (n + BLOCK - 1) // BLOCK * BLOCK


def _tree_leaves(manifest: dict):
    """Every leaf node of a tree manifest, in traversal order."""
    def walk(container: dict):
        for node in container["members"]:
            if node["kind"] == "tar":
                yield from walk(node["inner"])
            else:
                yield node
    yield from walk(manifest["tree"])


def scan_tree(path: Path, with_hash: bool = True) -> tuple[dict, bytes]:
    """Tree manifest of a snapshot and its header pack (every tar header, in traversal order).

    Returns (manifest, header_pack). ``header_pack`` is b"" when with_hash is False.
    """
    size = os.path.getsize(path)
    started = time.time()
    pack = bytearray()

    def walk(container_start: int, container_size: int) -> dict:
        sub = SubFile(path, container_start, container_start + container_size)
        try:
            with tarfile.open(fileobj=sub, mode="r:") as tf:
                members = tf.getmembers()
                end_marker = tf.offset
        except tarfile.ReadError as exc:
            raise ToolError(f"{path}: not a tar archive at offset {container_start}: {exc}") from None
        finally:
            sub.close()
        if not members:
            raise ToolError(f"{path}: no tar member at offset {container_start}")
        nodes = []
        with open(path, "rb", buffering=0) as f:
            for i, m in enumerate(members):
                start = m.offset
                nxt = members[i + 1].offset if i + 1 < len(members) else end_marker
                block_len = nxt - start
                if block_len < BLOCK or block_len % BLOCK:
                    raise ToolError(f"{path}: member {m.name!r} has an impossible block length {block_len}")
                abs_header = container_start + start
                f.seek(abs_header)
                header = f.read(BLOCK)
                if len(header) != BLOCK:
                    raise ToolError(f"{path}: short read on the header of {m.name!r}")
                node = {"name": m.name, "type": (m.type or b"0").decode("ascii", "replace"),
                        "size": m.size, "block": block_len}
                if with_hash:
                    node["header"] = len(pack) // BLOCK
                    pack.extend(header)
                body_length = block_len - BLOCK
                data_offset = container_start + m.offset_data
                if (m.name.endswith(".tar") and (m.type or b"0") in (b"0", b"\x00")
                        and m.size >= 2 * BLOCK and _is_nested_tar(path, data_offset)):
                    node["kind"] = "tar"
                    node["inner"] = walk(data_offset, m.size)
                    # the member's body is the inner tar (m.size bytes) then padding to the next header
                    node["padding"] = block_len - BLOCK - m.size
                else:
                    node["kind"] = "blob"
                    if (m.type or b"0") in (b"0", b"\x00") and not m.sparse:
                        # a plain file: its content, hashed without header or padding
                        node["data_length"] = m.size
                        node["padding"] = body_length - m.size
                    else:
                        # sparse or special: the stored representation is kept opaque
                        node["data_length"] = body_length
                        node["padding"] = 0
                    if with_hash:
                        node["data"], n = sha256_range(path, abs_header + BLOCK, node["data_length"])
                        if n != node["data_length"]:
                            raise ToolError(f"{path}: short read on {m.name!r}")
                nodes.append(node)
        tail = container_size - end_marker
        if tail < 0:
            raise ToolError(f"{path}: the archive at offset {container_start} ends inside a member")
        return {"members": nodes, "tail_bytes": tail}

    tree = walk(0, size)

    leaves = []

    def collect(container: dict) -> None:
        for node in container["members"]:
            if node["kind"] == "tar":
                collect(node["inner"])
            else:
                leaves.append(node)
    collect(tree)
    manifest = {
        "tool": TOOL, "level": "tree", "snapshot": path.name, "size": size, "tree": tree,
        "leaf_count": len(leaves), "leaf_bytes": sum(n["data_length"] for n in leaves),
        "hashed": bool(with_hash),
    }
    if with_hash:
        _check_tree_zeros(path, manifest)
        manifest["sha256"] = sha256_file(path)
        manifest["header_pack_sha256"] = hashlib.sha256(pack).hexdigest()
        manifest["header_count"] = len(pack) // BLOCK
        manifest["scan_seconds"] = round(time.time() - started, 3)
    return manifest, bytes(pack)


def _check_tree_zeros(path: Path, manifest: dict) -> None:
    """The bytes a rebuild writes as zeros must be zeros in the original."""
    with open(path, "rb", buffering=0) as f:
        def zeros(off: int, length: int, what: str) -> None:
            f.seek(off)
            left = length
            while left:
                buf = f.read(min(CHUNK, left))
                if not buf:
                    raise ToolError(f"{path}: short read in {what}")
                if buf.strip(b"\0"):
                    raise ToolError(f"{path}: non-zero bytes in {what}")
                left -= len(buf)

        def walk(container_start: int, container_size: int, container: dict) -> None:
            sub = SubFile(path, container_start, container_start + container_size)
            try:
                with tarfile.open(fileobj=sub, mode="r:") as tf:
                    members = tf.getmembers()
                    end_marker = tf.offset
            finally:
                sub.close()
            zeros(container_start + end_marker, container_size - end_marker, "the tail of a tar")
            for i, (m, node) in enumerate(zip(members, container["members"])):
                if m.name != node["name"] or m.size != node["size"]:
                    raise ToolError(f"{path}: the archive changed under us at {m.name!r}")
                nxt = members[i + 1].offset if i + 1 < len(members) else end_marker
                if node["kind"] == "tar":
                    walk(container_start + m.offset_data, m.size, node["inner"])
                    node["padding"] = nxt - m.offset - BLOCK - m.size
                    zeros(container_start + m.offset_data + m.size, node["padding"], f"the padding after {m.name!r}")
                else:
                    zeros(container_start + m.offset + BLOCK + node["data_length"], node["padding"],
                          f"the padding after {m.name!r}")
        walk(0, manifest["size"], manifest["tree"])


def store_tree(snapshot: Path, store_dir: Path, collection: str) -> dict:
    manifest, pack = scan_tree(snapshot, with_hash=True)
    stats = {"leaves": manifest["leaf_count"], "leaf_bytes": manifest["leaf_bytes"],
             "new_blobs": 0, "new_bytes": 0, "reused_blobs": 0, "reused_bytes": 0}
    _walk_leaves_add_offsets(snapshot, manifest)
    for leaf in manifest["_leaves"]:
        digest = leaf["data"]
        dst = blob_path(store_dir, digest)
        if dst.exists() and dst.stat().st_size == leaf["data_length"]:
            stats["reused_blobs"] += 1
            stats["reused_bytes"] += leaf["data_length"]
            continue
        written = copy_range(snapshot, leaf["_offset"], leaf["data_length"], dst)
        if written != digest:
            dst.unlink(missing_ok=True)
            raise ToolError(f"blob {digest} read back as {written} - source changed under us")
        stats["new_blobs"] += 1
        stats["new_bytes"] += leaf["data_length"]
    packs = store_dir / "packs"
    packs.mkdir(parents=True, exist_ok=True)
    pack_dst = packs / (manifest["header_pack_sha256"] + ".pack")
    if not pack_dst.exists():
        tmp = pack_dst.with_name(pack_dst.name + ".part")
        tmp.write_bytes(pack)
        os.replace(tmp, pack_dst)
        stats["pack_bytes"] = len(pack)
    else:
        stats["pack_bytes"] = 0
    out = manifest_path(store_dir, manifest, collection)
    _write_manifest(out, manifest)
    stats["snapshot_bytes"] = manifest["size"]
    stats["manifest"] = str(out)
    stats["to_send_bytes"] = stats["new_bytes"] + stats["pack_bytes"]
    return stats


def _write_manifest(out: Path, manifest: dict) -> None:
    out.parent.mkdir(parents=True, exist_ok=True)
    clean = {k: v for k, v in manifest.items() if not k.startswith("_")}
    tmp = out.with_name(out.name + ".part")
    tmp.write_text(json.dumps(clean, indent=1), encoding="utf-8")
    os.replace(tmp, out)


def _walk_leaves_add_offsets(path: Path, manifest: dict) -> None:
    """Absolute offset of every leaf's data in the file (kept out of the stored manifest)."""
    leaves = []

    def walk(container_start: int, container_size: int, container: dict) -> None:
        sub = SubFile(path, container_start, container_start + container_size)
        try:
            with tarfile.open(fileobj=sub, mode="r:") as tf:
                members = tf.getmembers()
        finally:
            sub.close()
        for m, node in zip(members, container["members"]):
            node["_header_offset"] = container_start + m.offset
            if node["kind"] == "tar":
                walk(container_start + m.offset_data, m.size, node["inner"])
            else:
                node["_offset"] = container_start + m.offset + BLOCK
                leaves.append(node)
    walk(0, manifest["size"], manifest["tree"])
    manifest["_leaves"] = leaves


def rebuild_tree(manifest: dict, store_dir: Path, out: Path, verify: bool = True) -> dict:
    """Rebuild the snapshot from the header pack and the data blobs, verifying every blob on the way."""
    started = time.time()
    pack_path = store_dir / "packs" / (manifest["header_pack_sha256"] + ".pack")
    if not pack_path.exists():
        raise ToolError(f"missing header pack {pack_path.name}")
    pack = pack_path.read_bytes()
    if hashlib.sha256(pack).hexdigest() != manifest["header_pack_sha256"]:
        raise ToolError("the header pack does not hash to its name - corrupted store")
    if len(pack) != manifest["header_count"] * BLOCK:
        raise ToolError("the header pack has the wrong length - corrupted store")
    out.parent.mkdir(parents=True, exist_ok=True)
    part = out.with_name(out.name + ".part")
    whole = hashlib.sha256()
    stats = {"blobs": 0, "blob_bytes": 0, "zeros": 0}

    def emit(buf: bytes) -> None:
        fout.write(buf)
        whole.update(buf)

    try:
        with open(part, "wb", buffering=0) as fout:
            def put_blob(digest: str, length: int, what: str) -> None:
                src = blob_path(store_dir, digest)
                if not src.exists():
                    raise ToolError(f"missing blob {digest} ({what})")
                h = hashlib.sha256()
                left = length
                with open(src, "rb", buffering=0) as fin:
                    while left:
                        buf = fin.read(min(CHUNK, left))
                        if not buf:
                            raise ToolError(f"blob {digest} is short by {left} bytes ({what})")
                        emit(buf)
                        h.update(buf)
                        left -= len(buf)
                if h.hexdigest() != digest:
                    raise ToolError(f"blob {digest} read back as {h.hexdigest()} - corrupted store ({what})")
                stats["blobs"] += 1
                stats["blob_bytes"] += length

            def put_zeros(length: int) -> None:
                pad = bytes(CHUNK)
                left = length
                while left:
                    n = min(CHUNK, left)
                    emit(pad[:n])
                    left -= n
                stats["zeros"] += length

            def walk(container: dict) -> None:
                for node in container["members"]:
                    i = node["header"]
                    emit(pack[i * BLOCK:(i + 1) * BLOCK])
                    if node["kind"] == "tar":
                        walk(node["inner"])
                        put_zeros(node["inner"]["tail_bytes"])
                        put_zeros(node["padding"])
                    else:
                        put_blob(node["data"], node["data_length"], node["name"])
                        put_zeros(node["padding"])
            walk(manifest["tree"])
            put_zeros(manifest["tree"]["tail_bytes"])
            fout.flush()
            os.fsync(fout.fileno())
    except BaseException:
        part.unlink(missing_ok=True)
        raise
    if out.exists():
        raise ToolError(f"{out} already exists - remove it first (nothing overwritten)")
    os.replace(part, out)
    result = {"out": str(out), "bytes": os.path.getsize(out), "expected_bytes": manifest["size"],
              "sha256": whole.hexdigest(), "seconds": round(time.time() - started, 3), **stats}
    if result["bytes"] != manifest["size"]:
        raise ToolError(f"rebuilt {result['bytes']} bytes, manifest says {manifest['size']}")
    expected = manifest.get("sha256")
    if expected:
        result["expected_sha256"] = expected
        result["verified"] = (expected == result["sha256"])
        if verify and not result["verified"]:
            raise ToolError(f"rebuilt file hashes to {result['sha256']}, original is {expected}")
    else:
        result["verified"] = None
    return result


def diff_tree(old: dict, new: dict) -> dict:
    """Leaf by leaf: a file is 'same' when its CONTENT hash is already known, whatever its header."""
    old_by_hash: dict[str, int] = {}

    def collect(container: dict, into: dict) -> None:
        for node in container["members"]:
            if node["kind"] == "tar":
                collect(node["inner"], into)
            else:
                into.setdefault(node["data"], node["data_length"])
    collect(old["tree"], old_by_hash)
    res = {"same_blobs": 0, "same_bytes": 0, "new_blobs": 0, "new_bytes": 0, "containers": []}
    seen: set[str] = set()

    def walk_container(container: dict, name: str) -> None:
        same = new = 0
        for node in container["members"]:
            if node["kind"] == "tar":
                walk_container(node["inner"], node["name"])
            elif node["data"] in old_by_hash:
                same += node["data_length"]
                res["same_blobs"] += 1
                res["same_bytes"] += node["data_length"]
            else:
                new += node["data_length"]
                res["new_blobs"] += 1
                res["new_bytes"] += node["data_length"]
                seen.add(node["data"])
        if new:
            res["containers"].append({"name": name, "new_bytes": new, "same_bytes": same})
    walk_container(new["tree"], "<root>")
    total = res["same_bytes"] + res["new_bytes"]
    res["leaf_bytes"] = total
    res["new_pct"] = round(100.0 * res["new_bytes"] / total, 3) if total else 0.0
    res["containers"].sort(key=lambda c: -c["new_bytes"])
    return res


# ---------------------------------------------------------------- selftest

def _make_tar(path: Path, files: list[tuple[str, bytes]], mtime: int = 0) -> None:
    import io
    with tarfile.open(path, "w", format=tarfile.GNU_FORMAT) as tf:
        for name, data in files:
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mtime = mtime
            info.mode = 0o644
            tf.addfile(info, io.BytesIO(data))


def selftest(fixture: Path | None = None, fixture_pair: list | None = None) -> int:
    checks = {"ok": 0, "failed": 0}

    def check(cond: bool, label: str) -> None:
        checks["ok" if cond else "failed"] += 1
        print(("PASS " if cond else "FAIL ") + label)

    import tempfile
    with tempfile.TemporaryDirectory(prefix="qdrant_incr_selftest_") as tmp:
        root = Path(tmp)
        store_dir = root / "store"
        rnd = __import__("random").Random(20261229)
        seg = lambda n: bytes(rnd.getrandbits(8) for _ in range(n))  # noqa: E731  (small inputs only)
        a_members = [("0/segments/aaaa.tar", seg(70_000)), ("0/segments/bbbb.tar", seg(3_000)),
                     ("0/segments/cccc.tar", seg(1500)), ("config.json", b'{"vectors":{"size":4}}'),
                     ("version.info", b"0.6.0")]
        b_members = [("0/segments/aaaa.tar", a_members[0][1]),            # unchanged
                     ("0/segments/bbbb.tar", seg(3_000)),                  # same name, same size, other bytes
                     ("0/segments/dddd.tar", seg(9_000)),                  # added
                     ("config.json", b'{"vectors":{"size":4}}'),           # unchanged
                     ("version.info", b"0.6.0")]
        # cccc is removed in B
        a_path, b_path = root / "a.snapshot", root / "b.snapshot"
        _make_tar(a_path, a_members)
        _make_tar(b_path, b_members)

        ma = scan(a_path)
        mb = scan(b_path)
        check(ma["size"] == sum(m["length"] for m in ma["members"]) + ma["tail_bytes"],
              "T1 scan: blocks + tail == file size (A)")
        check([m["name"] for m in ma["members"]] == [n for n, _ in a_members], "T1 scan: member order kept (A)")
        check(ma["sha256"] == sha256_file(a_path), "T1 scan: whole-file sha256 equals an independent hash")
        check(all(m["sha256"] == sha256_range(a_path, m["offset"], m["length"])[0] for m in ma["members"]),
              "T1 scan: block hashes equal an independent range hash")
        check(all(m["length"] % BLOCK == 0 for m in ma["members"]), "T1 scan: every block is a multiple of 512")

        sa = store(a_path, store_dir, "coll")
        check(sa["new_blocks"] == len(a_members) and sa["reused_blocks"] == 0, "T2 store: first store writes every block")
        check(sa["new_bytes"] == sum(m["length"] for m in ma["members"]), "T2 store: bytes written == block bytes")
        check(len(list((store_dir / "blobs").glob("*/*"))) == len(a_members), "T2 store: one blob file per block")
        check(manifest_path(store_dir, ma, "coll").exists(), "T2 store: manifest written")
        sa2 = store(a_path, store_dir, "coll")
        check(sa2["new_blocks"] == 0 and sa2["reused_blocks"] == len(a_members), "T2 store: same file stored again writes nothing")
        sb = store(b_path, store_dir, "coll")
        check(sb["new_blocks"] == 2 and sb["reused_blocks"] == 3, "T3 store: B stores only its 2 differing blocks")
        check(not list((store_dir / "blobs").rglob("*.part")), "T2 store: no .part left behind")

        res = diff(ma, mb)
        summ = summarize_diff(res)
        check([m["name"] for m in res["same"]] == ["0/segments/aaaa.tar", "config.json", "version.info"],
              "T3 diff: unchanged blocks named")
        check([m["name"] for m in res["changed"]] == ["0/segments/bbbb.tar"], "T3 diff: same name + same size + other bytes = changed")
        check([m["name"] for m in res["added"]] == ["0/segments/dddd.tar"], "T3 diff: added block named")
        check(sorted(m["name"] for m in res["removed"]) == ["0/segments/bbbb.tar", "0/segments/cccc.tar"],
              "T3 diff: the blocks A held and B does not are named (the replaced one and the dropped one)")
        check(summ["to_send_bytes"] == sb["new_bytes"], "T3 diff: bytes to send == bytes the store had to write")

        b_copy = root / "b.snapshot.original"
        b_copy.write_bytes(b_path.read_bytes())
        b_path.unlink()
        rb = rebuild(json.loads(manifest_path(store_dir, mb, "coll").read_text(encoding="utf-8")), store_dir, root / "b.rebuilt")
        check(rb["sha256"] == sha256_file(b_copy) == mb["sha256"], "T4 rebuild: rebuilt file is byte-identical to the original")
        check(not (root / "b.rebuilt.part").exists(), "T4 rebuild: no .part left behind")

        blob_b = blob_path(store_dir, [m for m in mb["members"] if m["name"] == "0/segments/bbbb.tar"][0]["sha256"])
        keep = blob_b.read_bytes()
        damaged = bytearray(keep)
        damaged[600] ^= 0x5A
        blob_b.write_bytes(bytes(damaged))
        try:
            rebuild(mb, store_dir, root / "b.corrupt")
            check(False, "T5 rebuild: a damaged blob stops the rebuild")
        except ToolError as exc:
            check("read back as" in str(exc) and not (root / "b.corrupt").exists(), "T5 rebuild: a damaged blob stops the rebuild")
        blob_b.write_bytes(keep[:2000])
        try:
            rebuild(mb, store_dir, root / "b.short")
            check(False, "T6 rebuild: a truncated blob stops the rebuild")
        except ToolError as exc:
            check("short" in str(exc) and not (root / "b.short.part").exists(), "T6 rebuild: a truncated blob stops the rebuild")
        blob_b.write_bytes(keep)

        empty = root / "empty_store"
        try:
            rebuild(mb, empty, root / "b.nowhere")
            check(False, "T7 rebuild: an empty store cannot rebuild")
        except ToolError as exc:
            check("missing blob" in str(exc), "T7 rebuild: an empty store cannot rebuild")

        pr = prune(store_dir)
        # cccc's blob is referenced by A's manifest only; both manifests are still there
        check(pr["orphans"] == 0 and pr["referenced"] == len({m["sha256"] for m in ma["members"] + mb["members"]}),
              "T8 prune: nothing is an orphan while both manifests exist")
        manifest_path(store_dir, ma, "coll").unlink()
        pr = prune(store_dir)
        check(pr["orphans"] == 2, "T8 prune: the two blocks only A referenced become orphans (listed, not deleted)")
        check(all(Path(p).exists() for p in pr["orphan_list"]), "T8 prune: an orphan is only listed")

        listing = scan(a_path, with_hash=False)
        check(all(m["sha256"] is None for m in listing["members"]) and "sha256" not in listing,
              "T9 scan --no-hash: a listing carries no hash")

        not_a_tar = root / "not_a_snapshot"
        not_a_tar.write_bytes(b"this is not a tar archive at all\n" * 10)
        try:
            scan(not_a_tar)
            check(False, "T10 scan: a non-tar file is refused")
        except (ToolError, tarfile.ReadError):
            check(True, "T10 scan: a non-tar file is refused")

        # A member whose content lives outside the 512-alignment is impossible, so a file with
        # junk after the archive must be refused rather than silently round-tripped.
        junk = root / "junk.snapshot"
        _make_tar(junk, a_members)
        with open(junk, "ab") as f:
            f.write(b"\x01")
        try:
            scan(junk)
            check(False, "T11 scan: non-zero bytes after the archive are refused")
        except ToolError:
            check(True, "T11 scan: non-zero bytes after the archive are refused")

        # ---- file level (tree) ------------------------------------------------------
        # A segment tar inside the snapshot, itself a tar of plain files.
        seg_a = root / "seg_a.tar"
        seg_b = root / "seg_b.tar"
        _make_tar(seg_a, [("snapshot/files/vector_storage/matrix.dat", b"A" * 40_000),
                          ("snapshot/files/id_tracker.mappings", b"id" * 3_000),
                          ("snapshot/files/segment.json", b'{"v":1}')])
        _make_tar(seg_b, [("snapshot/files/vector_storage/matrix.dat", b"A" * 40_000),
                          ("snapshot/files/id_tracker.mappings", b"id" * 3_000),
                          ("snapshot/files/segment.json", b'{"v":1}')], mtime=1)
        seg_c = root / "seg_c.tar"
        _make_tar(seg_c, [("snapshot/files/vector_storage/matrix.dat", b"A" * 40_000 + b"NEW"),
                          ("snapshot/files/id_tracker.mappings", b"id" * 3_000),
                          ("snapshot/files/segment.json", b'{"v":1}')])

        def make_outer(path: Path, segment: Path, seg_mtime: int = 0) -> None:
            import io as _io
            with tarfile.open(path, "w", format=tarfile.GNU_FORMAT) as tf:
                for name, data in (("0/segments/seg1.tar", segment.read_bytes()),
                                   ("0/replica_state.json", b'{"state":"ok"}'),
                                   ("config.json", b'{"vectors":{"size":4}}')):
                    info = tarfile.TarInfo(name)
                    info.size = len(data)
                    info.mtime = seg_mtime
                    info.mode = 0o644
                    tf.addfile(info, _io.BytesIO(data))
                # a member with a real mtime, to prove the headers are packed, not guessed
                info = tarfile.TarInfo("0/newest_clocks.json")
                info.size = 2
                info.mtime = 1700000000
                tf.addfile(info, _io.BytesIO(b"{}"))

        outer_a, outer_b, outer_c = root / "outer_a.snapshot", root / "outer_b.snapshot", root / "outer_c.snapshot"
        make_outer(outer_a, seg_a)
        make_outer(outer_b, seg_b)
        make_outer(outer_c, seg_c)

        tstore = root / "tree_store"
        ta, pack_a = scan_tree(outer_a)
        check(ta["leaf_count"] == 6, f"T13 tree scan: the nested segment tar is opened (leaves={ta['leaf_count']})")
        check(len(pack_a) == ta["header_count"] * BLOCK, "T13 tree scan: the header pack holds every tar header")
        check(ta["leaf_bytes"] == 40_000 + 6_000 + 7 + 14 + 22 + 2, "T13 tree scan: the leaf bytes are the files' bytes")
        st_a = store_tree(outer_a, tstore, "coll")
        check(st_a["new_blobs"] == 6 and st_a["new_bytes"] == ta["leaf_bytes"], "T13 tree store: every file stored once")
        st_b = store_tree(outer_b, tstore, "coll")
        check(st_b["new_bytes"] == 0, "T13 tree store: the same files with a different mtime cost 0 data bytes")
        check(st_b["pack_bytes"] > 0, "T13 tree store: the header pack is written (it is what makes the archive identical)")
        st_c = store_tree(outer_c, tstore, "coll")
        check(st_c["new_bytes"] == 40_003, "T13 tree store: only the grown file is new (whole file, no chunking yet)")
        d_tree = diff_tree(ta, scan_tree(outer_c)[0])
        check(d_tree["new_bytes"] == 40_003 and d_tree["same_bytes"] == 46_045 - 40_000,
              "T13 tree diff: the changed file is counted, the others are reused")
        check(d_tree["containers"] and d_tree["containers"][0]["name"].endswith("seg1.tar"),
              "T13 tree diff: the container that changed is named")

        outer_copy = root / "outer_a.copy"
        outer_copy.write_bytes(outer_a.read_bytes())
        outer_a.unlink()
        rb_tree = rebuild_tree(ta, tstore, root / "outer_a.rebuilt")
        check(rb_tree["sha256"] == sha256_file(outer_copy) == ta["sha256"],
              "T14 tree rebuild: the rebuilt archive is byte-identical to the original")
        check(rb_tree["blobs"] == 6, "T14 tree rebuild: one blob per file")

        leaves = [n for n in _tree_leaves(ta)]
        blob = blob_path(tstore, leaves[0]["data"])
        keep = blob.read_bytes()
        damaged = bytearray(keep)
        damaged[5] ^= 0x33
        blob.write_bytes(bytes(damaged))
        try:
            rebuild_tree(ta, tstore, root / "outer_a.corrupt")
            check(False, "T15 tree rebuild: a damaged file blob stops the rebuild")
        except ToolError as exc:
            check("read back as" in str(exc), "T15 tree rebuild: a damaged file blob stops the rebuild")
        blob.write_bytes(keep)

        pack_file = tstore / "packs" / (ta["header_pack_sha256"] + ".pack")
        pack_keep = pack_file.read_bytes()
        damaged_pack = bytearray(pack_keep)
        damaged_pack[0] ^= 0x5A  # the first byte of a member name (the tail of a header is NUL padding)
        pack_file.write_bytes(bytes(damaged_pack))
        try:
            rebuild_tree(ta, tstore, root / "outer_a.badpack")
            check(False, "T16 tree rebuild: a damaged header pack stops the rebuild")
        except ToolError as exc:
            check("header pack" in str(exc) and not (root / "outer_a.badpack.part").exists(),
                  "T16 tree rebuild: a damaged header pack stops the rebuild")
        pack_file.write_bytes(pack_keep)
        # a pack whose bytes are gone
        pack_file.unlink()
        try:
            rebuild_tree(ta, tstore, root / "outer_a.nopack")
            check(False, "T16 tree rebuild: a missing header pack stops the rebuild")
        except ToolError as exc:
            check("missing header pack" in str(exc), "T16 tree rebuild: a missing header pack stops the rebuild")
        pack_file.write_bytes(pack_keep)
        # an empty file is a legal member (header only): a blob of zero byte
        empty_seg = root / "seg_empty.tar"
        _make_tar(empty_seg, [("snapshot/files/empty.dat", b""), ("snapshot/files/segment.json", b'{"v":1}')])
        make_outer(root / "outer_e.snapshot", empty_seg)
        te, _ = scan_tree(root / "outer_e.snapshot")
        se = store_tree(root / "outer_e.snapshot", tstore, "coll")
        re_ = rebuild_tree(te, tstore, root / "outer_e.rebuilt")
        check(any(n["data_length"] == 0 for n in _tree_leaves(te)) and re_["sha256"] == te["sha256"],
                "T16 tree: an empty file round-trips (header-only member)")

        if fixture is not None:
            fx = Path(fixture)
            mfx = scan(fx)
            checksum_file = Path(str(fx) + ".checksum")
            reference = checksum_file.read_text(encoding="utf-8").strip() if checksum_file.exists() else sha256_file(fx)
            check(mfx["sha256"] == reference, "T12 fixture: whole-file sha256 equals the engine's .checksum")
            sparse = [m for m in mfx["members"] if m["type"] == "S"]
            check(len(sparse) >= 1, f"T12 fixture: {len(sparse)} sparse WAL member(s) parsed")
            check(all(is_segment(m) for m in mfx["members"] if m["name"].endswith(".tar")),
                  f"T12 fixture: {sum(1 for m in mfx['members'] if is_segment(m))} segment members")
            fx_store = root / "fixture_store"
            sfx = store(fx, fx_store, "fixture")
            check(sfx["new_blocks"] == len(mfx["members"]), "T12 fixture: every block stored")
            sfx2 = store(fx, fx_store, "fixture")
            check(sfx2["new_blocks"] == 0 and sfx2["reused_bytes"] == fx.stat().st_size - mfx["tail_bytes"],
                  "T12 fixture: storing the same real snapshot again writes 0 bytes")
            rfx = rebuild(mfx, fx_store, root / "fixture.rebuilt")
            check(rfx["sha256"] == reference and rfx["bytes"] == fx.stat().st_size,
                  "T12 fixture: rebuilt real snapshot is byte-identical")
            # the same real snapshot at file level
            tfx, _tpack = scan_tree(fx)
            check(tfx["leaf_count"] > len(mfx["members"]) and tfx["sha256"] == reference,
                  f"T17 fixture tree: {tfx['leaf_count']} files inside {len(mfx['members'])} blocks, whole-file hash kept")
            check(all(n["kind"] == "blob" for n in _tree_leaves(tfx)), "T17 fixture tree: every leaf is a file")
            check(any(n["padding"] > 0 for n in _tree_leaves(tfx)), "T17 fixture tree: plain files are stored without their padding")
            tstore_fx = root / "fixture_tree_store"
            s_tfx = store_tree(fx, tstore_fx, "fixture")
            check(s_tfx["new_blobs"] <= tfx["leaf_count"] and s_tfx["new_bytes"] <= tfx["leaf_bytes"],
                  "T17 fixture tree store: one blob per distinct file, the files' bytes and nothing else")
            s_tfx2 = store_tree(fx, tstore_fx, "fixture")
            check(s_tfx2["new_bytes"] == 0 and s_tfx2["reused_blobs"] == tfx["leaf_count"],
                  "T17 fixture tree store: the same real snapshot again writes 0 data bytes")
            r_tfx = rebuild_tree(tfx, tstore_fx, root / "fixture.tree.rebuilt")
            check(r_tfx["sha256"] == reference and r_tfx["bytes"] == fx.stat().st_size,
                  "T17 fixture tree rebuild: rebuilt real snapshot is byte-identical")

        if fixture_pair:
            # Two real snapshots of ONE collection, taken apart: the measurement that decides
            # which level is worth sending. Printed, and checked for consistency with the store.
            s1, s2 = (Path(p) for p in fixture_pair)
            blk_store = root / "pair_blocks"
            t1 = store(s1, blk_store, "pair")
            t2 = store(s2, blk_store, "pair")
            file_store = root / "pair_files"
            u1 = store_tree(s1, file_store, "pair")
            u2 = store_tree(s2, file_store, "pair")
            m1t = json.loads(Path(u1["manifest"]).read_text(encoding="utf-8"))
            m2t = json.loads(Path(u2["manifest"]).read_text(encoding="utf-8"))
            d = diff_tree(m1t, m2t)
            total2 = m2t["size"]
            print(f"PAIR second snapshot: {total2} bytes")
            print(f"PAIR block level (a whole segment tar): {t2['new_bytes']} bytes to send "
                  f"({100.0 * t2['new_bytes'] / total2:.3f} %), {t2['new_blocks']} blocks")
            print(f"PAIR file level (a file inside a segment): {u2['new_bytes']} data bytes + "
                  f"{u2['pack_bytes']} header bytes + manifest = {u2['new_bytes'] + u2['pack_bytes']} to send "
                  f"({100.0 * (u2['new_bytes'] + u2['pack_bytes']) / total2:.3f} %), {u2['new_blobs']} files")
            check(t2["new_bytes"] > 0 and u2["new_bytes"] < t2["new_bytes"],
                  "T18 pair: the file level sends less than the block level on two real snapshots")
            # The store sends at most what the diff counts: a file whose content is already in the
            # store - even twice in the same snapshot - is written once.
            check(u2["new_bytes"] <= d["new_bytes"], "T18 pair: the store never sends more than the diff counts")
            check(u2["new_bytes"] + u2["reused_bytes"] == m2t["leaf_bytes"],
                  "T18 pair: sent + reused == every file byte of the second snapshot")

    print(f"SELFTEST {'OK' if not checks['failed'] else 'FAILED'}: {checks['ok']} passed, {checks['failed']} failed")
    return 0 if not checks["failed"] else 1


# ---------------------------------------------------------------- cli

def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("scan", help="list the member blocks of a snapshot")
    p.add_argument("snapshot", type=Path)
    p.add_argument("--json", type=Path, help="write the manifest here")
    p.add_argument("--no-hash", action="store_true", help="headers only (fast, no sha256)")
    p.add_argument("--tree", action="store_true", help="file level: open the segment tars (the useful one)")
    p = sub.add_parser("store", help="store the blocks the store does not hold yet")
    p.add_argument("snapshot", type=Path)
    p.add_argument("--store", type=Path, required=True)
    p.add_argument("--collection", required=True)
    p.add_argument("--tree", action="store_true", help="file level: open the segment tars (the useful one)")
    p = sub.add_parser("diff", help="compare two manifests")
    p.add_argument("old", type=Path)
    p.add_argument("new", type=Path)
    p.add_argument("--tree", action="store_true", help="compare file contents")
    p = sub.add_parser("rebuild", help="rebuild a snapshot from the store and verify it")
    p.add_argument("manifest", type=Path)
    p.add_argument("--store", type=Path, required=True)
    p.add_argument("-o", "--out", type=Path, required=True)
    p.add_argument("--no-verify", action="store_true", help="do not fail when the hashes differ (reported only)")
    p.add_argument("--tree", action="store_true", help="file level")
    p = sub.add_parser("prune", help="list the blobs no manifest references")
    p.add_argument("--store", type=Path, required=True)
    p.add_argument("--tree", action="store_true", help="read tree manifests")
    p = sub.add_parser("selftest", help="run the regression checks")
    p.add_argument("--fixture", type=Path, help="a real .snapshot (with its .checksum) to round-trip")
    p.add_argument("--fixture-pair", nargs=2, type=Path, metavar=("S1", "S2"),
                   help="two real snapshots of ONE collection: measures block-level vs file-level reuse")
    args = ap.parse_args(argv)

    try:
        if args.cmd == "scan":
            if args.tree:
                m, _pack = scan_tree(args.snapshot, with_hash=not args.no_hash)
                _print_tree(m["tree"], 0)
                print(f"TREE members={len(m['tree']['members'])} leaves={m['leaf_count']} leaf_bytes={m['leaf_bytes']} "
                      f"size={m['size']} headers={m.get('header_count', '-')} sha256={m.get('sha256', '-')} "
                      f"scan_seconds={m.get('scan_seconds', '-')}")
                if args.json:
                    args.json.parent.mkdir(parents=True, exist_ok=True)
                    args.json.write_text(json.dumps(m, indent=1), encoding="utf-8")
                    print(f"manifest written: {args.json}")
                return 0
            m = scan(args.snapshot, with_hash=not args.no_hash)
            for mem in m["members"]:
                print(f"{mem['offset']:>14d} {mem['length']:>14d} {mem['type']} {mem['sha256'] or '-':<64} {mem['name']}")
            print(f"members={len(m['members'])} segments={sum(1 for x in m['members'] if is_segment(x))} "
                  f"size={m['size']} tail={m['tail_bytes']} sha256={m.get('sha256', '-')} scan_seconds={m.get('scan_seconds', '-')}")
            if args.json:
                args.json.parent.mkdir(parents=True, exist_ok=True)
                args.json.write_text(json.dumps(m, indent=1), encoding="utf-8")
                print(f"manifest written: {args.json}")
        elif args.cmd == "store":
            if args.tree:
                s = store_tree(args.snapshot, args.store, args.collection)
                total = s["new_bytes"] + s["reused_bytes"]
                print(json.dumps(s, indent=1))
                print(f"STORE-TREE {args.snapshot.name}: leaves={s['leaves']} new={s['new_blobs']} "
                      f"new_bytes={s['new_bytes']} ({(100.0 * s['new_bytes'] / total) if total else 0:.3f} %) "
                      f"reused_bytes={s['reused_bytes']} pack_bytes={s['pack_bytes']} manifest={s['manifest']}")
                return 0
            s = store(args.snapshot, args.store, args.collection)
            total = s["new_bytes"] + s["reused_bytes"]
            print(json.dumps(s, indent=1))
            print(f"STORE {args.snapshot.name}: blocks={s['blocks']} new={s['new_blocks']} "
                  f"new_bytes={s['new_bytes']} ({(100.0 * s['new_bytes'] / total) if total else 0:.3f} %) "
                  f"reused_bytes={s['reused_bytes']} manifest={s['manifest']}")
        elif args.cmd == "diff":
            old_m = json.loads(args.old.read_text(encoding="utf-8"))
            new_m = json.loads(args.new.read_text(encoding="utf-8"))
            if args.tree:
                res = diff_tree(old_m, new_m)
                print("DIFF-TREE " + json.dumps(res, indent=1))
                return 0
            res = diff(old_m, new_m)
            summ = summarize_diff(res)
            for key in ("changed", "added", "removed", "same"):
                for mem in res[key]:
                    print(f"{key.upper():<8} {mem['length']:>14d} {mem['name']}")
            print("DIFF " + json.dumps(summ))
        elif args.cmd == "rebuild":
            manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
            if args.tree:
                r = rebuild_tree(manifest, args.store, args.out, verify=not args.no_verify)
                print("REBUILD-TREE " + json.dumps(r))
                if r["verified"] is False:
                    print("REBUILD NOT VERIFIED: the rebuilt file is not the original", file=sys.stderr)
                    return 2
                return 0
            r = rebuild(manifest, args.store, args.out, verify=not args.no_verify)
            print("REBUILD " + json.dumps(r))
            if r["verified"] is False:
                print("REBUILD NOT VERIFIED: the rebuilt file is not the original", file=sys.stderr)
                return 2
        elif args.cmd == "prune":
            print("PRUNE " + json.dumps(prune(args.store), indent=1))
        elif args.cmd == "selftest":
            return selftest(args.fixture, args.fixture_pair)
    except ToolError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2
    except (OSError, tarfile.TarError, KeyError, ValueError) as exc:
        print(f"ERROR: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
