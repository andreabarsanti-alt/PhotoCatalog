"""Merge another catalog into this one.

    python -m PhotoCatalog.merge_catalog --db target.db --from other.db

The other catalog (a .db, or a .sql text dump) is only read. What it brings:

- **photos** — matched by ``source_file``. Photos the target does not have are added (with new ids);
  for photos both have, columns that are empty in the target are filled from the other catalog
  (e.g. hashes it computed); values the target already has are kept.
- **sources** — added; for a source both have, the later ``last_ingested`` is kept.
- **decisions** — added for photos without a decision in the target; when both decided, the more
  recent ``decided_at`` wins.
- **duplicate_groups** — groups of the other catalog are added (renumbered) for photos the target has
  not grouped yet. Run *Find Duplicates* (with *keep resolved*) afterwards for a clean grouping
  across both.

Older catalogs with fewer columns are fine: only columns both have are used.
"""

from __future__ import annotations

import argparse
import sqlite3
import sys
from pathlib import Path

from .db import connect, init_db


def _open_source(path: Path) -> sqlite3.Connection:
    if path.suffix == ".sql":
        conn = sqlite3.connect(":memory:")
        conn.executescript(path.read_text())
    else:
        conn = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    conn.row_factory = sqlite3.Row
    return conn


def _tables(conn) -> set[str]:
    return {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}


def _cols(conn, table: str) -> list[str]:
    return [r[1] for r in conn.execute(f"PRAGMA table_info({table})")]


def merge(target: sqlite3.Connection, src: sqlite3.Connection, log=print) -> dict:
    stats = {"photos_added": 0, "photos_filled": 0, "sources": 0, "decisions": 0, "groups": 0}
    src_tables = _tables(src)
    if "photos" not in src_tables:
        raise SystemExit("The other file is not a PhotoCatalog catalog (no photos table).")

    # ── photos ────────────────────────────────────────────────────────────────
    t_cols = _cols(target, "photos")
    common = [c for c in _cols(src, "photos") if c in t_cols and c != "id"]
    have = {r[0]: r[1] for r in target.execute("SELECT source_file, id FROM photos")}
    id_map: dict[int, int] = {}       # source photo id -> target photo id
    total = src.execute("SELECT COUNT(*) FROM photos").fetchone()[0]
    log(f"Photos in the other catalog: {total:,}")

    insert_sql = f"INSERT INTO photos ({', '.join(common)}) VALUES ({', '.join('?' * len(common))})"
    fill_cols = [c for c in common if c not in ("source_file", "ingested_at")]
    for row in src.execute(f"SELECT id, {', '.join(common)} FROM photos"):
        sf = row["source_file"]
        if sf not in have:
            cur = target.execute(insert_sql, [row[c] for c in common])
            have[sf] = cur.lastrowid
            stats["photos_added"] += 1
        else:
            sets = [c for c in fill_cols if row[c] is not None]
            if sets:
                cur = target.execute(
                    f"UPDATE photos SET {', '.join(f'{c} = COALESCE({c}, ?)' for c in sets)} "
                    f"WHERE id = ? AND ({' OR '.join(f'{c} IS NULL' for c in sets)})",
                    [row[c] for c in sets] + [have[sf]])
                stats["photos_filled"] += cur.rowcount > 0
        id_map[row["id"]] = have[sf]

    # ── sources ───────────────────────────────────────────────────────────────
    if "sources" in src_tables:
        for r in src.execute("SELECT source_type, source_path, last_ingested, photos_added FROM sources"):
            cur = target.execute("""
                INSERT INTO sources (source_type, source_path, last_ingested, photos_added)
                VALUES (?, ?, ?, ?)
                ON CONFLICT (source_type, source_path) DO UPDATE SET
                    last_ingested = MAX(last_ingested, excluded.last_ingested),
                    photos_added  = CASE WHEN excluded.last_ingested > last_ingested
                                         THEN excluded.photos_added ELSE photos_added END
            """, tuple(r))
            stats["sources"] += cur.rowcount > 0

    # ── decisions ─────────────────────────────────────────────────────────────
    if "decisions" in src_tables:
        for r in src.execute("SELECT photo_id, action, decided_at FROM decisions"):
            pid = id_map.get(r["photo_id"])
            if pid is None:
                continue
            cur = target.execute("""
                INSERT INTO decisions (photo_id, action, decided_at) VALUES (?, ?, ?)
                ON CONFLICT (photo_id) DO UPDATE SET action = excluded.action, decided_at = excluded.decided_at
                WHERE excluded.decided_at > decisions.decided_at
            """, (pid, r["action"], r["decided_at"]))
            stats["decisions"] += cur.rowcount > 0

    # ── duplicate groups ──────────────────────────────────────────────────────
    if "duplicate_groups" in src_tables:
        offset = target.execute("SELECT COALESCE(MAX(group_id), 0) FROM duplicate_groups").fetchone()[0]
        grouped = {(r[0], r[1]) for r in target.execute("SELECT strategy, photo_id FROM duplicate_groups")}
        new_groups = set()
        for r in src.execute("SELECT group_id, strategy, photo_id, match_info, found_at FROM duplicate_groups"):
            pid = id_map.get(r["photo_id"])
            if pid is None or (r["strategy"], pid) in grouped:
                continue
            target.execute(
                "INSERT INTO duplicate_groups (group_id, strategy, photo_id, match_info, found_at) VALUES (?,?,?,?,?)",
                (r["group_id"] + offset, r["strategy"], pid, r["match_info"], r["found_at"]))
            grouped.add((r["strategy"], pid))
            new_groups.add(r["group_id"])
        stats["groups"] = len(new_groups)

    target.commit()
    return stats


def main(argv: list[str] | None = None) -> None:
    ap = argparse.ArgumentParser(description="Merge another catalog (.db or .sql) into this one.")
    ap.add_argument("--db", required=True, help="catalog to merge into (created if missing)")
    ap.add_argument("--from", dest="src", required=True, help="catalog to merge from (.db or .sql); only read")
    args = ap.parse_args(argv)

    src_path, db_path = Path(args.src).expanduser(), Path(args.db).expanduser()
    if not src_path.exists():
        sys.exit(f"Not found: {src_path}")
    if src_path.resolve() == db_path.resolve():
        sys.exit("A catalog cannot be merged into itself.")
    db_path.parent.mkdir(parents=True, exist_ok=True)

    print(f"Merge  : {src_path}")
    print(f"Into   : {db_path}\n")
    target = connect(str(db_path))
    init_db(target)          # creates a new catalog, or brings an older one up to date
    src = _open_source(src_path)
    try:
        s = merge(target, src)
    finally:
        src.close()
        target.close()
    print(f"\nPhotos added           : {s['photos_added']:,}")
    print(f"Photos completed       : {s['photos_filled']:,}  (empty fields filled in)")
    print(f"Sources added/updated  : {s['sources']:,}")
    print(f"Decisions added/newer  : {s['decisions']:,}")
    print(f"Duplicate groups added : {s['groups']:,}")
    if s["photos_added"] and s["groups"]:
        print("\nTip: run Find Duplicates (keep resolved) for one grouping across both catalogs.")


if __name__ == "__main__":
    main()
