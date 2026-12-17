"""Stage SQLite online backups for a single Restic job."""

import json
import os
import shutil
import sqlite3
import stat
import sys
import tempfile
import time
from contextlib import closing
from pathlib import Path


def record(registry, path, info):
    with registry.open("a", encoding="utf-8") as journal:
        print(json.dumps([str(path), info.st_dev, info.st_ino]), file=journal)


def cleanup(registry):
    if not registry.exists():
        return
    failed = False
    for entry in reversed(registry.read_text(encoding="utf-8").splitlines()):
        try:
            name, dev, ino = json.loads(entry)
            path = Path(name)
            if path.parent.resolve(strict=True) != path.parent:
                raise ValueError(f"symlink in cleanup path: {path.parent}")
            info = path.lstat()
            if (info.st_dev, info.st_ino) != (dev, ino):
                continue  # Not our file; never remove a replacement or a collision.
            if stat.S_ISDIR(info.st_mode):
                shutil.rmtree(path)
            else:
                path.unlink()
                print(f"SQLite backup removed: {path}", flush=True)
        except FileNotFoundError:
            pass
        except (OSError, ValueError) as error:
            print(f"SQLite backup cleanup: {error}", file=sys.stderr)
            failed = True
    if failed:
        raise ValueError("could not clean up all SQLite backup files")


def snapshot(source, target, registry):
    info = source.stat(follow_symlinks=False)
    if not stat.S_ISREG(info.st_mode) or info.st_size == 0:
        raise ValueError(f"not a nonempty regular file: {source}")
    with source.open("rb") as header:
        if header.read(16) != b"SQLite format 3\x00":
            raise ValueError(f"not a SQLite database: {source}")

    # Keep incomplete copies private and on the same filesystem as the target.
    work = Path(tempfile.mkdtemp(prefix=".restic-sqlite-", dir=target.parent))
    record(registry, work, work.lstat())
    tmp = work / "database"
    deadline = time.monotonic() + 120

    def progress(status, remaining, total):
        if time.monotonic() > deadline:
            raise TimeoutError(f"SQLite backup did not finish in time: {source}")

    with (
        closing(sqlite3.connect(source.as_uri() + "?mode=ro", uri=True, timeout=5)) as live,
        closing(sqlite3.connect(tmp)) as copy,
    ):
        live.backup(copy, pages=128, progress=progress)
        if copy.execute("PRAGMA journal_mode=DELETE").fetchone() != ("delete",):
            raise ValueError(f"cannot make a standalone backup: {source}")
        if copy.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
            raise ValueError(f"SQLite quick_check failed: {source}")

    # Keep the original ownership and permissions for restores.
    if os.geteuid() == 0:
        os.chown(tmp, info.st_uid, info.st_gid)
    tmp.chmod(stat.S_IMODE(info.st_mode) & 0o777)
    record(registry, target, tmp.lstat())
    # An atomic link publishes a complete copy and never overwrites a file.
    os.link(tmp, target)
    print(f"SQLite backup created: {target}", flush=True)
    shutil.rmtree(work)


def find_databases(root, patterns):
    matches = set()
    for pattern in patterns:
        if any(part in ("", ".", "..") for part in pattern.split("/")):
            raise ValueError(f"expected a relative database path or glob: {pattern!r}")
        if any(char in pattern for char in "*?["):
            matches.update(root.glob(pattern, recurse_symlinks=False))
        else:
            matches.add(root / pattern)
    matches = {
        path for path in matches
        if not path.stem.endswith("-backup")
        and not any(part.startswith(".restic-sqlite-") for part in path.relative_to(root).parts)
    }
    if not matches:
        raise ValueError(f"no SQLite databases matched in {root}")
    return sorted(matches)


def restic_pattern(path):
    # Restic's exclude-file parses Go filepath globs and expands dollar signs.
    if "\n" in path or "\r" in path or path != path.rstrip():
        raise ValueError(f"SQLite path cannot be represented in a Restic exclude file: {path!r}")
    return "".join("$$" if char == "$" else "\\" + char if char in r"\[]*?" else char for char in path)


def main(root, dest, patterns):
    root = Path(root)
    dest = Path(dest)
    if root.resolve(strict=True) != root:
        raise ValueError(f"symlink in state path: {root}")
    sources = find_databases(root, patterns)
    dest.mkdir(mode=0o700)
    registry = dest / "cleanup.jsonl"
    excludes = []
    for source in sources:
        if source.resolve(strict=True) != source:
            raise ValueError(f"symlink in SQLite path: {source}")
        excludes.extend(restic_pattern(str(source) + suffix) for suffix in ("", "-wal", "-shm", "-journal"))
        target = source.with_name(f"{source.stem}-backup{source.suffix}")
        if os.path.lexists(target):
            raise FileExistsError(f"will not overwrite existing SQLite backup path: {target}")
        snapshot(source, target, registry)

    (dest / "excludes").write_bytes(os.fsencode("\n".join(excludes) + "\n"))


if __name__ == "__main__":
    os.umask(0o077)
    try:
        if sys.argv[1] == "--cleanup":
            cleanup(Path(sys.argv[2]) / "cleanup.jsonl")
        else:
            main(sys.argv[1], sys.argv[2], sys.argv[3:])
    except (OSError, sqlite3.Error, ValueError) as error:
        sys.exit(f"SQLite backup hook failed: {error}")
