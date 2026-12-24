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


def digest_of(tool, key):
    return hashlib.sha256(f"{tool}:{key}".encode()).hexdigest()[:24]


def scan(tool, relation):
    """Per log in `relation` (filename, json): its places in order, and thread ids."""
    if tool == "claude":
        place, link = "['$.cwd']", "[]::VARCHAR[]"
    else:
        place = "['$.payload.cwd', '$.payload.git.repository_url']"
        link = (
            "CASE WHEN json_extract_string(json, '$.type') = 'session_meta' THEN "
            "json_extract_string(json, ['$.payload.id', '$.payload.parent_thread_id']) END"
        )
    rows = duckdb(
        f"""
        WITH lines AS (SELECT filename, row_number() OVER () AS n,
                              json_extract_string(json, {place}) AS places, {link} AS links
                       FROM {relation}),
             found AS (SELECT filename, n, 'place' AS kind, unnest(places) AS value FROM lines
                       UNION ALL SELECT filename, n, 'link', unnest(links) FROM lines)
        SELECT filename, kind, value, min(n) AS n FROM found
        WHERE value IS NOT NULL GROUP BY ALL ORDER BY n;
        """,
        rows=True,
    )
    result = {}
    for row in rows:
        result.setdefault(row["filename"], {"place": [], "link": []})[row["kind"]].append(row["value"])
    return result


def scan_logs(tool, items):
    """items: (tool, key, path, stamp). Returns {digest: (state, links)}."""
    found = scan(tool, READ.format("[" + ",".join(q(i[2]) for i in items) + "]"))
    result = {}
    for _, key, path, _ in items:
        facts = found.get(str(path), {"place": [], "link": []})
        # <project>/<session>.jsonl and <project>/<session>/subagents/*.jsonl
        parts = Path(key).parts
        links = [parts[1].removesuffix(".jsonl")] if tool == "claude" and len(parts) > 1 else facts["link"]
        result[digest_of(tool, key)] = (facts["place"], links)
    return result


def in_chunks(items, work, failed):
    """Run work on chunks; when one fails, retry singly so one bad log blocks no other."""
    for start in range(0, len(items), CHUNK):
        batch = items[start : start + CHUNK]
        try:
            work(batch)
        except RuntimeError:
            for item in batch:
                try:
                    work([item])
                except RuntimeError as error:
                    failed.append(f"{item[2].name}: {error}")


def allowed(manifest):
    """Digests that may be stored. A session, its sub-agents and child threads
    stand or fall together: all of them must be `included`."""
    parent = {}

    def root(x):
        while parent.setdefault(x, x) != x:
            x = parent[x]
        return x

    for digest, entry in manifest.items():
        for link in entry["links"]:
            parent[root(link)] = root(digest)
    blocked = {root(d) for d, entry in manifest.items() if entry["state"] != "included"}
    return {d for d in manifest if root(d) not in blocked}


def copy_logs(bronze, items):
    tool = items[0][0]
    copies = []
    for _, key, path, _ in items:
        target = bronze / tool / f"{digest_of(tool, key)}.parquet"
        copies.append((key, path, target, target.with_suffix(".tmp")))
    duckdb(
        "\n".join(
            f"""COPY (SELECT {q(tool)} AS tool, {q(key)} AS source, {q(path)} AS path,
                       row_number() OVER () AS line_no, now() AS imported_at,
                       json::VARCHAR AS raw
                FROM {READ.format(q(path))}) TO {q(tmp)} (FORMAT parquet, COMPRESSION zstd);"""
            for key, path, _, tmp in copies
        )
    )
    files = [f for c in copies for f in c[2:] if f.exists()]
    rows = duckdb(
        f"SELECT file_name, num_rows FROM parquet_file_metadata([{','.join(map(q, files))}]);",
        rows=True,
    )
    sizes = {r["file_name"]: int(r["num_rows"]) for r in rows}
    changed = 0
    for _, _, target, tmp in copies:
        if sizes[str(tmp)] < sizes.get(str(target), 0):
            tmp.unlink()  # logs only grow; if one shrank, our copy is the better one
        else:
            os.replace(tmp, target)
            changed += 1
    return changed


def import_bronze(tenant, home, state, save):
    """Classify first, then store: nothing reaches bronze before its whole session passes."""
    bronze, manifest = home / "bronze", state["logs"]
    for tool in ("claude", "codex"):
        (bronze / tool).mkdir(parents=True, exist_ok=True)
        for leftover in (bronze / tool).glob("*.tmp"):
            leftover.unlink()
    # "2" is the version of the classification itself; raise it to recheck everything.
    rules = hashlib.sha256(json.dumps(["2", tenant["include"], tenant["exclude"]]).encode()).hexdigest()[:12]
    same_rules = state.get("rules") == rules

    def record(digest, places, links):
        verdict = classify(tenant, places)
        old = verdicts.get(digest)
        if old and old["state"] == "excluded":
            verdict = "excluded"  # stays excluded even if the log is later truncated
        verdicts[digest] = {"state": verdict, "links": links or (old or {}).get("links", [])}

    verdicts = {d: {"state": e["state"], "links": e["links"]} for d, e in manifest.items()} if same_rules else {}
    if not same_rules:
        # Judge stored copies by their own lines: their log may be gone or truncated.
        for tool in ("claude", "codex"):
            stored = sorted((bronze / tool).glob("*.parquet"))
            if not stored:
                continue
            files = "[" + ",".join(map(q, stored)) + "]"
            relation = f"(SELECT source AS filename, raw::JSON AS json FROM read_parquet({files}) ORDER BY source, line_no)"
            names = duckdb(f"SELECT DISTINCT source FROM read_parquet({files});", rows=True)
            found = scan(tool, relation)
            for name in (r["source"] for r in names):
                facts = found.get(name, {"place": [], "link": []})
                parts = Path(name).parts
                links = [parts[1].removesuffix(".jsonl")] if tool == "claude" and len(parts) > 1 else facts["link"]
                record(digest_of(tool, name), facts["place"], links)

    pending, failed = [], []
    for tool, key, path in discover(tenant):
        try:
            stat = path.stat()
        except FileNotFoundError:
            continue
        stamp = [stat.st_size, stat.st_mtime_ns]
        entry = manifest.get(digest_of(tool, key), {})
        if not same_rules or entry.get("stamp") != stamp:
            pending.append((tool, key, path, stamp))

    scanned = set()

    def scan_batch(batch):
        for digest, (places, links) in scan_logs(batch[0][0], batch).items():
            record(digest, places, links)
            scanned.add(digest)

    for tool in ("claude", "codex"):
        in_chunks([p for p in pending if p[0] == tool], scan_batch, failed)

    keep = allowed(verdicts)
    doomed = [f for f in bronze.glob("*/*.parquet") if f.stem not in keep]
    wanted = []
    for item in pending:
        digest = digest_of(item[0], item[1])
        stored = (bronze / item[0] / f"{digest}.parquet").exists()
        unchanged = stored and manifest.get(digest, {}).get("stamp") == item[3]
        if digest in scanned and digest in keep and not unchanged:
            wanted.append(item)
    if doomed or wanted:
        state["dirty"] = True  # durable before bronze changes, so a crash cannot hide it
        save()
    for file in doomed:
        file.unlink()
    changed, copied = len(doomed), set()

    def copy_batch(batch):
        nonlocal changed
        changed += copy_logs(bronze, batch)
        copied.update(digest_of(i[0], i[1]) for i in batch)

    for tool in ("claude", "codex"):
        in_chunks([w for w in wanted if w[0] == tool], copy_batch, failed)

    stamps = {digest_of(i[0], i[1]): i[3] for i in pending}
    logs = {}
    for digest, verdict in verdicts.items():
        stamp = manifest.get(digest, {}).get("stamp")
        if digest in copied or (digest in scanned and verdict["state"] != "included"):
            stamp = stamps[digest]
        elif digest not in keep or digest in {digest_of(w[0], w[1]) for w in wanted}:
            stamp = None  # held back by a relative, or the copy failed: look again next time
        logs[digest] = {"stamp": stamp, **verdict}
    state["logs"], state["rules"] = logs, rules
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
        state.setdefault("logs", {})
        started = time.monotonic()

        def save():
            part = state_file.with_suffix(".part")
            part.write_text(json.dumps(state))
            os.replace(part, state_file)

        changed, failed = import_bronze(tenant, home, state, save)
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
        # Count a log under its session's fate, not just its own verdict.
        keep = allowed(state["logs"])
        states = [
            "included" if d in keep else "unclear" if e["state"] == "unclear" else "excluded"
            for d, e in state["logs"].items()
        ]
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
