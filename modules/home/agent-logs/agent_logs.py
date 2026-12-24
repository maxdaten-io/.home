"""Import agent session logs into a per-tenant bronze/silver/gold DuckDB store.

bronze  <data>/<tenant>/bronze/<tool>/*.parquet  one file per log, lines verbatim
silver  tables in <data>/<tenant>/agent-logs.duckdb, rebuilt from all of bronze
gold    views in the same database

Tenants never share a file. A log is stored only if it starts in one of the
tenant's `include` folders and none of its working directories or git remotes
matches `exclude`.
"""

import argparse
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

SQL_DIR = Path(os.environ.get("AGENT_LOGS_SQL", Path(__file__).parent / "sql"))
DUCKDB = os.environ.get("AGENT_LOGS_DUCKDB", "duckdb")
READ = "read_ndjson_objects({}, filename=true, ignore_errors=true, maximum_object_size=134217728)"
CHUNK = 25


def q(value):
    return "'" + str(value).replace("'", "''") + "'"


def duckdb(sql, db=":memory:", rows=False):
    cmd = [DUCKDB, "-no-init", "-bail", "-batch"] + (["-json"] if rows else []) + [str(db)]
    settings = "SET threads=4; SET memory_limit='6GB'; SET enable_progress_bar=false;\n"
    if db == ":memory:":
        settings += "SET preserve_insertion_order=true;\n"
    done = subprocess.run(cmd, input=settings + sql, capture_output=True, text=True)
    if done.returncode:
        raise RuntimeError(done.stderr.strip()[-2000:] or "duckdb failed")
    return json.loads(done.stdout or "[]") if rows else None


def discover(tenant):
    """Yield (tool, key, path). The key survives Codex compressing or archiving a log."""
    found = {}
    for root in map(Path, tenant["claude"]):
        for path in root.rglob("*.jsonl"):
            if "vercel-plugin" not in path.parts:  # plugin state, not a transcript
                found["claude", str(path.relative_to(root))] = path
    for root in map(Path, tenant["codex"]):
        for pattern in ("rollout-*.jsonl", "rollout-*.jsonl.zst"):
            for path in root.rglob(pattern):
                key = path.name.removesuffix(".zst")
                # While Codex compresses a log both exist; prefer the plain one.
                found.setdefault(("codex", key), path)
    return [(tool, key, path) for (tool, key), path in sorted(found.items())]


def classify(tenant, places):
    """places: working directories in order, then git remotes."""
    if any(re.search(tenant["exclude"], p) for p in places if tenant["exclude"]):
        return "excluded"
    first = next((p for p in places if p.startswith("/")), None)
    if first and any(first == i or first.startswith(i + "/") for i in tenant["include"]):
        return "included"
    return "unclear"


def scan_places(tool, paths):
    if tool == "claude":
        where = "json_extract_string(json, ['$.cwd'])"
    else:
        where = (
            "json_extract_string(json, ['$.payload.cwd', '$.payload.git.repository_url'])"
        )
    files = "[" + ",".join(q(p) for p in paths) + "]"
    rows = duckdb(
        f"""
        WITH lines AS (SELECT filename, row_number() OVER () AS n, unnest({where}) AS place
                       FROM {READ.format(files)}),
             places AS (SELECT filename, place, min(n) AS n FROM lines
                        WHERE place IS NOT NULL GROUP BY ALL)
        SELECT filename, to_json(list(place ORDER BY n)) AS places FROM places GROUP BY 1;
        """,
        rows=True,
    )
    result = {}
    for row in rows:
        places = row["places"]
        result[row["filename"]] = json.loads(places) if isinstance(places, str) else places
    return result


def import_batch(tenant, bronze, manifest, batch):
    """Copy a batch of changed logs; returns the number stored or removed."""
    tool = batch[0][0]
    places = scan_places(tool, [path for _, _, path, _ in batch])
    copies, changed = [], 0
    for _, key, path, stamp in batch:
        digest = hashlib.sha256(f"{tool}:{key}".encode()).hexdigest()[:24]
        target = bronze / tool / f"{digest}.parquet"
        state = classify(tenant, places.get(str(path), []))
        if state == "included":
            copies.append((key, path, stamp, digest, target, target.with_suffix(".tmp")))
            continue
        # A log can turn out to be excluded later, when its cwd changes.
        if target.exists():
            target.unlink()
            changed += 1
        manifest[digest] = {"stamp": stamp, "state": state}
    if not copies:
        return changed
    duckdb(
        "\n".join(
            f"""COPY (SELECT {q(tool)} AS tool, {q(key)} AS source, {q(path)} AS path,
                       row_number() OVER () AS line_no, now() AS imported_at,
                       json::VARCHAR AS raw
                FROM {READ.format(q(path))}) TO {q(tmp)} (FORMAT parquet, COMPRESSION zstd);"""
            for key, path, _, _, _, tmp in copies
        )
    )
    files = [f for c in copies for f in (c[4], c[5]) if f.exists()]
    sizes = {
        r["file_name"]: int(r["num_rows"])
        for r in duckdb(
            "SELECT file_name, num_rows FROM parquet_file_metadata(["
            + ",".join(q(f) for f in files)
            + "]);",
            rows=True,
        )
    }
    for _, _, stamp, digest, target, tmp in copies:
        if sizes[str(tmp)] < sizes.get(str(target), 0):
            # Logs only grow. If one shrank, the copy we hold is the better one.
            tmp.unlink()
            manifest[digest] = {"stamp": stamp, "state": "included", "shrunk": True}
            continue
        os.replace(tmp, target)
        manifest[digest] = {"stamp": stamp, "state": "included"}
        changed += 1
    return changed


def import_bronze(tenant, home, manifest):
    bronze = home / "bronze"
    for tool in ("claude", "codex"):
        (bronze / tool).mkdir(parents=True, exist_ok=True)
        for leftover in (bronze / tool).glob("*.tmp"):
            leftover.unlink()
    rules = hashlib.sha256(
        json.dumps([tenant["include"], tenant["exclude"]]).encode()
    ).hexdigest()[:12]
    pending = []
    for tool, key, path in discover(tenant):
        try:
            stat = path.stat()
        except FileNotFoundError:
            continue
        stamp = [stat.st_size, stat.st_mtime_ns, rules]
        digest = hashlib.sha256(f"{tool}:{key}".encode()).hexdigest()[:24]
        if manifest.get(digest, {}).get("stamp") != stamp:
            pending.append((tool, key, path, stamp))
    changed, failed = 0, []
    for tool in ("claude", "codex"):
        mine = [p for p in pending if p[0] == tool]
        for start in range(0, len(mine), CHUNK):
            batch = mine[start : start + CHUNK]
            try:
                changed += import_batch(tenant, bronze, manifest, batch)
            except RuntimeError:
                for item in batch:  # one bad log must not block the others
                    try:
                        changed += import_batch(tenant, bronze, manifest, [item])
                    except RuntimeError as error:
                        failed.append(f"{item[2].name}: {error}")
    return changed, failed


def sql_files():
    return [SQL_DIR / name for name in ("macros.sql", "claude.sql", "codex.sql", "silver.sql", "gold.sql")]


def build(home, accept_shrink=False):
    """Build silver and gold into a new file, check it, then swap it in."""
    db, tmp = home / "agent-logs.duckdb", home / "agent-logs.duckdb.new"
    tmp.unlink(missing_ok=True)
    Path(f"{tmp}.wal").unlink(missing_ok=True)
    parts = []
    for tool in ("claude", "codex"):
        glob = home / "bronze" / tool / "*.parquet"
        has_files = any(glob.parent.glob("*.parquet"))
        source = (
            f"SELECT source, path, line_no, raw FROM read_parquet({q(glob)})"
            if has_files
            else "SELECT ''::VARCHAR AS source, ''::VARCHAR AS path, 0::BIGINT AS line_no,"
            " NULL::VARCHAR AS raw WHERE false"
        )
        parts.append(f"CREATE TEMP VIEW bronze_{tool} AS {source};")
    parts += [f.read_text() for f in sql_files()]
    duckdb("\n".join(parts), db=tmp)
    if db.exists() and not accept_shrink:
        lost = duckdb(
            f"""ATTACH {q(db)} AS old (READ_ONLY); ATTACH {q(tmp)} AS new (READ_ONLY);
            SELECT o.source FROM old.sessions o JOIN new.bronze_sources b USING (tool, source)
            LEFT JOIN new.sessions n USING (tool, source)
            WHERE coalesce(n.messages, 0) < o.messages OR coalesce(n.tool_calls, 0) < o.tool_calls;""",
            rows=True,
        )
        if lost:
            raise RuntimeError(
                f"{len(lost)} sessions lost messages or tool calls (first: {lost[0]['source']}); "
                "kept the previous database. If intended: agent-logs refresh --accept-shrink"
            )
    os.replace(tmp, db)


def refresh(tenant, home, accept_shrink=False):
    home.mkdir(parents=True, exist_ok=True)
    with open(home / "refresh.lock", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return ["another refresh is running"], []
        state_file = home / "state.json"
        state = json.loads(state_file.read_text()) if state_file.exists() else {}
        manifest = state.setdefault("logs", {})
        started = time.monotonic()

        def save():
            part = state_file.with_suffix(".part")
            part.write_text(json.dumps(state))
            os.replace(part, state_file)

        changed, failed = import_bronze(tenant, home, manifest)
        imported = time.monotonic()
        sql_hash = hashlib.sha256(b"".join(f.read_bytes() for f in sql_files())).hexdigest()
        # Saved before the build, so a failed build is retried on the next run.
        state["dirty"] = bool(
            changed
            or state.get("dirty")
            or state.get("sql") != sql_hash
            or not (home / "agent-logs.duckdb").exists()
        )
        save()
        rebuilt = state["dirty"]
        if rebuilt:
            build(home, accept_shrink)
            state.update(dirty=False, sql=sql_hash)
            save()
        done = time.monotonic()
        states = [entry["state"] for entry in manifest.values()]
        info = [
            f"{changed} logs changed; {states.count('included')} stored, "
            f"{states.count('excluded')} excluded, {states.count('unclear')} unclear",
            f"import {imported - started:.1f}s, "
            + (f"rebuild {done - imported:.1f}s" if rebuilt else "no rebuild needed"),
        ]
        problems = [f"import failed: {f}" for f in failed]
        unknown = duckdb(
            "SELECT tool, record_type, records FROM unknown_records ORDER BY ALL;",
            db=home / "agent-logs.duckdb",
            rows=True,
        )
        if unknown:
            names = ", ".join(f"{u['tool']}:{u['record_type']}" for u in unknown)
            problems.append(f"unknown record types: {names}")
        return info, problems


def notify(home, text):
    """Notify once per distinct problem, not every hour."""
    seen = home / "last-problem"
    if (seen.read_text() if seen.exists() else "") == text:
        return
    seen.write_text(text)
    if text:
        script = "on run argv\ndisplay notification (item 1 of argv) with title \"agent-logs\"\nend run"
        subprocess.run(["/usr/bin/osascript", "-e", script, text[:200]], check=False)


def main():
    os.umask(0o077)  # logs contain whatever the tools printed, secrets included
    parser = argparse.ArgumentParser(prog="agent-logs", description=__doc__.splitlines()[0])
    parser.add_argument("--config", default=os.environ.get("AGENT_LOGS_CONFIG"))
    sub = parser.add_subparsers(dest="command", required=True)
    cmd = sub.add_parser("refresh", help="import changed logs and rebuild the database")
    cmd.add_argument("--tenant", help="default: every configured tenant")
    cmd.add_argument("--notify", action="store_true", help="macOS notification on new problems")
    cmd.add_argument("--accept-shrink", action="store_true", help="skip the lost-rows check")
    cmd = sub.add_parser("query", help="open the database read-only")
    cmd.add_argument("--tenant", required=True)
    cmd.add_argument("sql", nargs="?", help="omit for an interactive shell")
    args = parser.parse_args()
    if not args.config:
        parser.error("no config: pass --config or set AGENT_LOGS_CONFIG")
    config = json.loads(Path(args.config).read_text())
    tenants, data = config["tenants"], Path(config["dataDir"])
    if args.tenant and args.tenant not in tenants:
        parser.error(f"unknown tenant {args.tenant}; configured: {', '.join(tenants)}")
    if args.command == "query":
        db = data / args.tenant / "agent-logs.duckdb"
        os.execvp(DUCKDB, [DUCKDB, "-readonly", str(db)] + (["-c", args.sql] if args.sql else []))
    status = 0
    for name in [args.tenant] if args.tenant else tenants:
        home = data / name
        try:
            info, problems = refresh(tenants[name], home, args.accept_shrink)
        except (RuntimeError, OSError) as error:
            info, problems = [], [str(error)]
        for line in info:
            print(f"[{name}] {line}")
        for line in problems:
            print(f"[{name}] PROBLEM {line}", file=sys.stderr)
            status = 1
        if args.notify:
            notify(home, "; ".join(f"{name}: {p}" for p in problems))
    return status


if __name__ == "__main__":
    sys.exit(main())
