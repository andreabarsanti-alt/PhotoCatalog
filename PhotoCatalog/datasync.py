"""Keep the catalogs in git as text, transparently.

The catalog folder (~/Pictures/PhotoCatalogs) is a clone of the ``photocatalog`` branch of your own
private data repository (a setting; one data repository for all apps, one branch per app). Inside it, each catalog
``<name>/<name>.db`` has a text twin ``<name>/<name>.sql`` (a SQLite dump). Only the ``.sql`` is
committed; the ``.db`` is what the app works on and is never committed.

- ``restore()`` rebuilds a ``.db`` from its ``.sql`` when the ``.sql`` is newer than what the ``.db``
  was last built from or saved to (for example after a pull), or when the ``.db`` is missing.
- ``save()`` writes the ``.sql`` from the ``.db``.
- ``commit()`` saves every catalog and commits; ``sync()`` commits, pulls, restores and pushes.

Which ``.sql`` each ``.db`` matches is remembered in ``.git/photocatalog-sync.json`` (sha256 per
``.sql``), so the check costs one hash of the ``.sql`` and nothing is rebuilt needlessly.
"""

from __future__ import annotations

import hashlib
import json
import os
import sqlite3
import subprocess
from pathlib import Path

DATA_DIR = Path.home() / "Pictures" / "PhotoCatalogs"
# The data repository is a setting (your own private repository; the code is public, so no default URL):
# "data_repository" and "data_branch" in ~/.photocatalog_prefs.json, prefilled per installation.
PREFS_FILE = Path.home() / ".photocatalog_prefs.json"
DEFAULT_BRANCH = "photocatalog"


def _prefs() -> dict:
    try:
        return json.loads(PREFS_FILE.read_text())
    except Exception:
        return {}


def data_repository() -> str:
    return _prefs().get("data_repository", "")


def data_branch() -> str:
    return _prefs().get("data_branch") or DEFAULT_BRANCH


def set_data_repository(url: str, root: Path = DATA_DIR) -> None:
    """Saves the setting and, if the catalog folder is already a checkout, points its origin at ``url``."""
    p = _prefs()
    p["data_repository"] = url
    p.setdefault("data_branch", data_branch())
    PREFS_FILE.write_text(json.dumps(p, indent=2))
    if (root / ".git").exists():
        r = subprocess.run([GIT, "-C", str(root), "remote", "set-url", "origin", url], capture_output=True, text=True)
        if r.returncode != 0:
            raise SyncError(r.stderr.strip())


def current_repository(root: Path = DATA_DIR) -> str:
    """The catalog folder's origin, or the setting."""
    if (root / ".git").exists():
        r = subprocess.run([GIT, "-C", str(root), "remote", "get-url", "origin"], capture_output=True, text=True)
        if r.returncode == 0 and r.stdout.strip():
            return r.stdout.strip()
    return data_repository()

GIT = "/usr/bin/git" if Path("/usr/bin/git").exists() else "git"

GITIGNORE = """\
# Only the .sql text dumps are kept in git; the app rebuilds each .db from its .sql.
*.db
*.db-wal
*.db-shm
*.db.bak
*.tmp
icloud_downloads/
.DS_Store
"""


class SyncError(Exception):
    pass


# ── git ──────────────────────────────────────────────────────────────────────

def git(root: Path, *args: str) -> str:
    r = subprocess.run([GIT, "-C", str(root), *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise SyncError((r.stderr or r.stdout).strip() or f"git {args[0]} failed")
    return r.stdout


def repo_root(path: Path | str) -> Path | None:
    """The git work tree containing ``path``, or None."""
    p = Path(path)
    d = p if p.is_dir() else p.parent
    while not d.exists() and d != d.parent:
        d = d.parent
    try:
        return Path(git(d, "rev-parse", "--show-toplevel").strip())
    except (SyncError, OSError):
        return None


def _state_file(root: Path) -> Path:
    return Path(git(root, "rev-parse", "--absolute-git-dir").strip()) / "photocatalog-sync.json"


def _load_state(root: Path) -> dict:
    try:
        return json.loads(_state_file(root).read_text())
    except (OSError, ValueError, SyncError):
        return {}


def _save_state(root: Path, state: dict) -> None:
    f = _state_file(root)
    tmp = f.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=1, sort_keys=True))
    os.replace(tmp, f)


def _sha(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _key(root: Path, sql: Path) -> str:
    return str(sql.resolve().relative_to(root.resolve()))


def sql_of(db: Path | str) -> Path:
    return Path(db).with_suffix(".sql")


# ── one catalog ──────────────────────────────────────────────────────────────

def save(db: Path | str, root: Path | None = None) -> bool:
    """Write ``<name>.sql`` from ``<name>.db``. Returns True when the .sql changed."""
    db = Path(db)
    root = root or repo_root(db)
    if root is None or not db.exists():
        return False
    sql = sql_of(db)
    conn = sqlite3.connect(db, timeout=30)
    try:
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        text = "\n".join(conn.iterdump()) + "\n"
    finally:
        conn.close()
    data = text.encode()
    changed = not sql.exists() or sql.read_bytes() != data
    if changed:
        tmp = sql.with_suffix(".sql.tmp")
        tmp.write_bytes(data)
        os.replace(tmp, sql)
    state = _load_state(root)
    state[_key(root, sql)] = hashlib.sha256(data).hexdigest()
    _save_state(root, state)
    return changed


def needs_restore(db: Path | str, root: Path | None = None) -> bool:
    db = Path(db)
    sql = sql_of(db)
    root = root or repo_root(db)
    if root is None or not sql.exists():
        return False
    if not db.exists():
        return True
    return _load_state(root).get(_key(root, sql)) != _sha(sql)


def restore(db: Path | str, root: Path | None = None) -> bool:
    """Rebuild ``<name>.db`` from ``<name>.sql`` if needed. Returns True when it was rebuilt.

    The previous .db, if any, is kept as ``<name>.db.bak`` (not committed)."""
    db = Path(db)
    root = root or repo_root(db)
    if not needs_restore(db, root):
        return False
    sql = sql_of(db)
    data = sql.read_bytes()
    tmp = db.with_suffix(".db.tmp")
    tmp.unlink(missing_ok=True)
    conn = sqlite3.connect(tmp)
    try:
        conn.executescript(data.decode())
        conn.commit()
    finally:
        conn.close()
    if db.exists():
        for side in ("-wal", "-shm"):
            Path(str(db) + side).unlink(missing_ok=True)
        os.replace(db, db.with_suffix(".db.bak"))
    os.replace(tmp, db)
    state = _load_state(root)
    state[_key(root, sql)] = hashlib.sha256(data).hexdigest()
    _save_state(root, state)
    return True


# ── the whole folder ─────────────────────────────────────────────────────────

def is_repo(root: Path = DATA_DIR) -> bool:
    r = repo_root(root)
    return r is not None and r.resolve() == root.resolve()


def catalogs(root: Path = DATA_DIR) -> list[Path]:
    """Every catalog in the folder, by .db or by .sql (a .sql whose .db is not built yet counts)."""
    found = {p.with_suffix(".db") for p in root.rglob("*.sql")} | set(root.rglob("*.db"))
    return sorted(p for p in found if ".git" not in p.parts)


def restore_all(root: Path = DATA_DIR) -> list[Path]:
    if not is_repo(root):
        return []
    return [db for db in catalogs(root) if restore(db, root)]


def commit(message: str, root: Path = DATA_DIR) -> bool:
    """Save every catalog and commit what changed. Returns True when a commit was made."""
    if not is_repo(root):
        return False
    for db in catalogs(root):
        if db.exists():
            save(db, root)
    git(root, "add", "-A")
    if not git(root, "status", "--porcelain").strip():
        return False
    git(root, "commit", "-q", "-m", message)
    return True


def status(root: Path = DATA_DIR) -> dict:
    """{'repo', 'branch', 'changes', 'ahead', 'behind'} without touching the network."""
    if not is_repo(root):
        return {"repo": False}
    lines = git(root, "status", "--porcelain", "--branch").splitlines()
    head = lines[0] if lines else ""
    s = {"repo": True, "branch": head[3:].split("...")[0], "changes": len(lines) - 1, "ahead": 0, "behind": 0}
    for word in ("ahead", "behind"):
        if f"{word} " in head:
            s[word] = int(head.split(f"{word} ")[1].split(",")[0].split("]")[0])
    return s


def sync(root: Path = DATA_DIR) -> str:
    """Commit, pull (rebase), rebuild catalogs that changed, push. Returns a short report."""
    if not is_repo(root):
        raise SyncError(f"{root} is not a git checkout of the data repository (branch {data_branch()}).")
    commit("Update catalogs", root)
    try:
        git(root, "pull", "--rebase", "-q")
    except SyncError as e:
        try:
            git(root, "rebase", "--abort")
        except SyncError:
            pass
        raise SyncError(f"Pull failed, nothing was changed locally:\n{e}") from e
    rebuilt = restore_all(root)
    git(root, "push", "-q")
    report = "Synced"
    if rebuilt:
        report += " — updated from the other Mac: " + ", ".join(p.stem for p in rebuilt)
    return report


def clone(dest: Path = DATA_DIR, url: str | None = None) -> None:
    """Clone the data branch of the data repository (the setting, or ``url``) into ``dest`` (which must not
    exist or be empty)."""
    url = url or data_repository()
    if not url:
        raise SyncError("No data repository set (data_repository in ~/.photocatalog_prefs.json).")
    if dest.exists() and any(dest.iterdir()):
        raise SyncError(f"{dest} is not empty.")
    r = subprocess.run([GIT, "clone", "-q", "--branch", data_branch(), "--single-branch", url, str(dest)],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise SyncError(r.stderr.strip())
    restore_all(dest)


def connect_hook(db_path: str) -> None:
    """Called by db.connect(): make sure the .db is up to date with its .sql before it is opened."""
    try:
        restore(db_path)
    except Exception:
        pass   # never stop the app from opening a catalog because of sync bookkeeping
