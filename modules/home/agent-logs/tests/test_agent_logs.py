"""End-to-end tests over made-up logs. Needs `duckdb` and `zstd` on PATH."""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parent.parent
DUCKDB = os.environ.get("AGENT_LOGS_DUCKDB", "duckdb")


def claude(cwd, n, kind, message, **extra):
    return {
        "type": kind, "uuid": f"u{n}", "timestamp": f"2026-01-01T00:00:{n:02}Z", "cwd": cwd,
        "sessionId": "x", "version": "2.1.0", "isSidechain": False, "message": message, **extra,
    }  # fmt: skip


def says(cwd, n, text, **extra):
    return claude(cwd, n, "user", {"role": "user", "content": text}, **extra)


def agent(cwd, n, mid, *blocks):
    return claude(cwd, n, "assistant", {"id": mid, "model": "m", "content": list(blocks)})


def text(value):
    return {"type": "text", "text": value}


def codex(n, kind, **payload):
    return {"timestamp": f"2026-02-01T00:00:{n:02}Z", "ordinal": n, "type": kind, "payload": payload}


def item(n, kind, value, turn="t"):
    return codex(n, "event_msg", type="item_completed", turn_id=turn,
                 item={"type": kind, "id": f"i{n}", "content": [text(value)]})  # fmt: skip


class AgentLogs(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        tenant = lambda inc, exc: {  # noqa: E731
            "claude": [str(self.dir / "claude")], "codex": [str(self.dir / "codex")],
            "include": [inc], "exclude": exc, "excludeCalls": exc and "github.com/acme",
        }  # fmt: skip
        self.config = self.dir / "config.json"
        self.config.write_text(json.dumps({
            "dataDir": str(self.dir / "data"),
            "tenants": {"private": tenant("/home/me", "(?i)acme"), "acme": tenant("/work/acme", "")},
        }))  # fmt: skip

    def write(self, name, *records):
        path = self.dir / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("".join(json.dumps(r) + "\n" for r in records))
        return path

    def run_cli(self, *args, code=0, duckdb=DUCKDB):
        done = subprocess.run(
            [sys.executable, str(ROOT / "agent_logs.py"), "--config", str(self.config), *args],
            capture_output=True, text=True, check=False, env=dict(os.environ, AGENT_LOGS_DUCKDB=duckdb),
        )  # fmt: skip
        self.assertEqual(done.returncode, code, done.stdout + done.stderr)
        return done.stdout + done.stderr

    def rows(self, sql, tenant="private"):
        db = self.dir / "data" / tenant / "agent-logs.duckdb"
        out = subprocess.run([DUCKDB, "-readonly", "-json", str(db), "-c", sql],
                             capture_output=True, text=True, check=True).stdout  # fmt: skip
        return json.loads(out or "[]")

    def test_claude_messages_tools_and_corrections(self):
        p = "/home/me/repo"
        self.write(
            "claude/repo/s1.jsonl",
            says(p, 1, "don't break the build while adding a flag"),
            agent(p, 2, "m1", text("On it.")),
            agent(p, 3, "m1", {"type": "tool_use", "id": "c1", "name": "Bash", "input": {"command": "rm x"}}),
            claude(p, 4, "user", {"content": [
                {"type": "tool_result", "tool_use_id": "c1", "is_error": True, "content": "declined"}]},
                permissionDecision={"decision": "reject", "source": "user_reject"}),
            says(p, 5, "<task-notification>no, wrong</task-notification>"),
            says(p, 6, "[Orca: no, this is not typed by the user]"),
            says(p, 7, "nein, nicht so. token=abcdefgh12345678"),
            {"type": "attachment", "timestamp": "2026-01-01T00:00:08Z", "cwd": p, "attachment": {
                "type": "queued_command", "commandMode": "prompt", "prompt": "stop, wrong file"}},
            says(p, 9, "[Request interrupted by user]"),
            says(p, 10, "use the other branch"),
            says(p, 11, "thanks"),
        )  # fmt: skip
        self.run_cli("refresh", "--tenant", "private")
        self.assertEqual(
            self.rows("SELECT author, count(*)::INT AS n FROM messages GROUP BY 1 ORDER BY 1"),
            [{"author": "agent", "n": 1}, {"author": "human", "n": 5},
             {"author": "interrupt", "n": 1}, {"author": "machine", "n": 2}],
        )  # fmt: skip
        found = self.rows("SELECT line_no::INT AS l, signals, user_said FROM corrections ORDER BY 1")
        self.assertEqual(
            [(r["l"], r["signals"]) for r in found],
            [(4, "rejected"), (7, "wording"), (8, "wording"), (10, "interrupted")],
        )
        self.assertIn("[masked]", found[1]["user_said"])
        self.assertNotIn("abcdefgh", found[1]["user_said"])

    def calls(self, *steps):
        """One Claude session; steps are (tool, input, output, is_error)."""
        p, records = "/home/me/repo", []
        for n, (name, given, output, bad) in enumerate(steps):
            use = {"type": "tool_use", "id": f"c{n}", "name": name, "input": given}
            result = {"type": "tool_result", "tool_use_id": f"c{n}", "is_error": bad, "content": output}
            records += [agent(p, 2 * n, f"m{n}", use), claude(p, 2 * n + 1, "user", {"content": [result]})]
        self.write("claude/repo/s.jsonl", *records)
        self.run_cli("refresh", "--tenant", "private")

    def test_failures_are_classified_by_the_error_line(self):
        bash = lambda c: {"command": c}  # noqa: E731
        self.calls(
            ("Bash", bash("cd /x && FOO=1 magick a.png"), "Exit code 127\nbash: line 1: magick: command not found", True),
            ("Bash", bash("rg needle"), "Exit code 1", True),
            ("Bash", bash("cargo test"), "Exit code 101\nerror: test failed", True),
            ("Bash", bash("foo --bad"), "Exit code 2\nlet x = \"not found\"\nerror: unexpected argument '--bad'", True),
            ("Bash", bash("git pull | tail -3"), "error: cannot pull with rebase", False),
            ("Read", {"file_path": "/a"}, "File does not exist.", True),
        )  # fmt: skip
        self.assertEqual(
            [tuple(r.values()) for r in self.rows(
                "SELECT error_type, cause, expected FROM tool_failures() ORDER BY cause, error_type")],
            [("not found", "Read", False), ("check failed", "cargo", True), ("wrong usage", "foo", False),
             ("hidden", "git", False), ("missing command", "magick", False), ("no match", "rg", True)],
        )  # fmt: skip

    def test_moment_shows_masked_context(self):
        self.calls(*[("Bash", {"command": f"step{n}"}, "token=abcdefgh12345678", n == 5) for n in range(10)])
        path = self.dir / "claude/repo/s.jsonl"
        out = self.run_cli("query", "--tenant", "private", f"FROM moment('{path}', 11, around := 2)")
        rows = [json.loads(line) for line in out.splitlines()]
        self.assertEqual([r["said"] for r in rows], ["step3", "step4", "step5", "step6", "step7"])
        self.assertEqual([r["here"] for r in rows], [False, False, True, False, False])
        self.assertNotIn("abcdefgh", out)

    def test_workaround_links_a_failure_to_what_worked(self):
        self.calls(
            ("Bash", {"command": "cd /repo && nix develop -c gradlew gate"}, "Exit code 1\nerror: not tracked", True),
            ("Bash", {"command": "cd /repo && git status"}, "clean", False),
            ("Bash", {"command": "cd /repo && nix develop . -c gradlew gate"}, "Exit code 1\nerror: still", True),
            ("Bash", {"command": "cd /repo && nix develop path:. -c gradlew gate"}, "ok", False),
            ("Bash", {"command": "frobnicate thing"}, "Exit code 1\nerror: nope", True),
        )
        rows = self.rows("SELECT failed_with, outcome, failed_attempts::INT AS n, working_call FROM workarounds ORDER BY line_no")
        self.assertEqual(
            [(r["failed_with"], r["outcome"], r["n"]) for r in rows],
            [("nix", "changed the call", 2), ("frobnicate", "dropped", 1)],
        )
        self.assertIn("path:.", rows[0]["working_call"])

    def test_expensive_calls_count_full_size_and_repeats(self):
        big = "x" * 40000
        self.calls(("Read", {"file_path": "/a"}, big, False), ("Read", {"file_path": "/a"}, big, False),
                   ("Read", {"file_path": "/a"}, "changed", False))  # fmt: skip
        self.assertEqual(
            self.rows("SELECT calls::INT AS c, total_ktokens AS t, repeats::INT AS r, repeat_ktokens AS k FROM expensive_calls()"),
            [{"c": 3, "t": 20, "r": 1, "k": 10}],
        )

    def test_codex_exit_codes_in_every_format(self):
        def call(n, name, given, output, *between):
            return [codex(n, "response_item", type="custom_tool_call", call_id=f"c{n}", name=name, input=given), *between,
                    codex(n, "response_item", type="custom_tool_call_output", call_id=f"c{n}", output=output)]  # fmt: skip

        nested = codex(4, "event_msg", type="item_completed", turn_id="t",
                       item={"type": "CommandExecution", "id": "x", "exit_code": 3})  # fmt: skip
        self.write(
            "codex/rollout-x-00000000-0000-0000-0000-00000000000c.jsonl",
            codex(0, "session_meta", cwd="/home/me/r"),
            *call(1, "exec_command", '{"cmd":"ls"}', "Chunk ID: a\nWall time: 2.5 seconds\nProcess exited with code 0\nOutput:\n"),
            *call(2, "apply_patch", "x", '{"output":"no","metadata":{"exit_code":1}}'),
            *call(3, "exec_command", '{"cmd":"sleep 9"}', "Wall time: 1 seconds\nProcess running with session ID 7\nOutput:\n"),
            *call(4, "exec", "run({cmd: 'make'})", "Script completed\nWall time 1 seconds\nOutput:\nboom", nested),
        )
        self.run_cli("refresh", "--tenant", "private")
        self.assertEqual(
            [tuple(r.values()) for r in self.rows("SELECT outcome, exit_code, program, duration_s FROM tool_calls ORDER BY line_no")],
            [("ok", 0, "ls", 2.5), ("failed", 1, None, 0.0), ("running", None, "sleep", 1.0), ("failed", 3, "make", 1.0)],
        )

    def test_forked_history_counts_once(self):
        p = "/home/me/repo"
        shared = [says(p, 1, "hello"), agent(p, 2, "m1", text("hi"))]
        self.write("claude/repo/a.jsonl", *shared)
        self.write("claude/repo/b.jsonl", *[{**r, "uuid": "new"} for r in shared], says(p, 3, "no, stop"))
        self.run_cli("refresh", "--tenant", "private")
        counts = self.rows("SELECT count(*)::INT AS n, count(*) FILTER (NOT is_copy)::INT AS own FROM messages")
        self.assertEqual(counts, [{"n": 5, "own": 3}])
        self.assertEqual(len(self.rows("FROM corrections")), 1)

    def test_codex_compression_keeps_one_session(self):
        name = "codex/2026/rollout-2026-02-01-00000000-0000-0000-0000-000000000001.jsonl"
        path = self.write(
            name,
            codex(0, "session_meta", cwd="/home/me/repo", cli_version="1"),
            item(1, "UserMessage", "do it"),
            item(2, "AgentMessage", "done"),
            codex(3, "response_item", type="function_call", call_id="c", name="shell", arguments="{}"),
            codex(4, "response_item", type="function_call_output", call_id="c", output="Exit code: 1"),
            codex(5, "event_msg", type="turn_aborted", reason="interrupted"),
            item(6, "UserMessage", "still not working", turn="t2"),
        )
        self.run_cli("refresh", "--tenant", "private")
        before = self.rows("SELECT * EXCLUDE path FROM sessions")
        subprocess.run(["zstd", "-q", "--rm", str(path)], check=True)
        self.run_cli("refresh", "--tenant", "private")
        self.assertEqual(self.rows("SELECT * EXCLUDE path FROM sessions"), before)
        self.assertEqual(self.rows("SELECT signals FROM corrections"), [{"signals": "interrupted, wording"}])
        self.assertEqual(self.rows("SELECT is_error FROM tool_calls"), [{"is_error": True}])

    def test_codex_inherited_history_is_a_copy(self):
        self.write(
            "codex/rollout-child-00000000-0000-0000-0000-000000000002.jsonl",
            codex(0, "session_meta", cwd="/home/me/r", parent_thread_id="p", subagent_history_start_ordinal=2),
            item(1, "UserMessage", "no, wrong"),
            item(2, "UserMessage", "no, also wrong"),
        )
        self.run_cli("refresh", "--tenant", "private")
        self.assertEqual(
            self.rows("SELECT author, is_copy FROM messages ORDER BY line_no"),
            [{"author": "machine", "is_copy": True}, {"author": "machine", "is_copy": False}],
        )

    def test_tenants_do_not_leak(self):
        self.write("claude/a/mine.jsonl", says("/home/me/repo", 1, "mine"))
        self.write("claude/b/theirs.jsonl", says("/work/acme/repo", 1, "theirs"))
        # Starts in a private folder, then moves into the client's.
        self.write("claude/c/mixed.jsonl", says("/home/me/repo", 1, "mixed"), says("/home/me/acme-x", 2, "x"))
        self.write("claude/d/other.jsonl", says("/somewhere/else", 1, "unknown origin"))
        self.write(
            "codex/rollout-1-00000000-0000-0000-0000-000000000003.jsonl",
            codex(0, "session_meta", cwd="/home/me/repo", git={"repository_url": "git@github.com:acme/x"}),
            item(1, "UserMessage", "by remote"),
        )
        out = self.run_cli("refresh")
        self.assertIn("[private] 1 logs changed; 1 stored, 3 excluded, 1 unclear", out)
        self.assertEqual(self.rows("SELECT text FROM messages"), [{"text": "mine"}])
        self.assertEqual(self.rows("SELECT text FROM messages", "acme"), [{"text": "theirs"}])
        state = (self.dir / "data/private/state.json").read_text()
        self.assertNotIn("acme", state.lower())

    def test_session_working_on_an_excluded_repo_is_not_stored(self):
        p = "/home/me/repo"
        use = lambda c: {"type": "tool_use", "id": "c", "name": "Bash", "input": {"command": c}}  # noqa: E731
        self.write("claude/a/s1.jsonl", says(p, 1, "x"), agent(p, 2, "m", use("gh pr view github.com/acme/r")))
        self.write("claude/a/s2.jsonl", says(p, 1, "github.com/acme is only mentioned"), agent(p, 2, "n", use("ls")))
        self.write(
            "codex/rollout-y-00000000-0000-0000-0000-00000000000d.jsonl",
            codex(0, "session_meta", cwd=p),
            codex(1, "response_item", type="function_call", call_id="c", name="shell", arguments="git clone github.com/acme/r"),
        )
        self.assertIn("1 stored, 2 excluded", self.run_cli("refresh", "--tenant", "private"))

    def test_front_row_pattern(self):
        self.set_rules(excludeCalls=(ROOT / "front-row-calls.regex").read_text().strip())
        touching = [
            {"command": "gh repo clone front-row/app"}, {"command": "gh pr list -R front-row-ai/app"},
            {"command": "git clone git@github.com:FrontRow/app"}, {"command": "gh search prs org:front-row"},
            {"command": "cat ~/Developer/frontrow/.envrc"}, {"command": "cd ~/Developer/frontrow && ls"},
            {"command": 'cd "/x/orca/workspaces/front-row-ai"'}, {"command": "git -C /x/frontrow status"},
            {"owner": "front-row", "repo": "app"}, {"file_path": "/x/workspaces/frontrow/triage/a.md"},
            {"cmd": "ls", "workdir": "/x/Developer/frontrow"},
            {"command": "set -e\ncd ~/Developer/frontrow\nls"}, {"command": "x\n\tpushd /y/frontrow"},
            {"command": "git \\\n-C /x/frontrow log"}, {"command": "for r in\nfront-row/app; do :; done"},
            {"command": "cat ~/.claude/projects/-Users-me-Developer-frontrow-app/x.jsonl"},
        ]  # fmt: skip
        naming = [
            {"command": "echo 'never work in ~/Developer/frontrow.'"}, {"content": "`~/Developer/frontrow/` = work"},
            {"command": "rg -i front-row docs"}, {"command": "jq . ~/.claude-frontrow/settings.json"},
            {"command": "cat ~/.colima/frontrow/colima.yaml"}, {"content": 'exclude = "(?i)front[-_]*row";'},
            {"content": "a CWD under\n~/Developer/frontrow/ = Front Row work account"},
        ]  # fmt: skip
        for n, given in enumerate(touching + naming):
            use = {"type": "tool_use", "id": f"c{n}", "name": "T", "input": given}
            self.write(f"claude/a/s{n:02}.jsonl", says("/home/me/r", 1, str(n)), agent("/home/me/r", 2, f"m{n}", text("I could cd ~/Developer/frontrow/app"), use))
            nested = json.dumps(given)
            self.write(
                f"codex/rollout-z-00000000-0000-0000-0000-0000000001{n:02}.jsonl",
                codex(0, "session_meta", cwd="/home/me/r"),
                codex(1, "response_item", type="function_call", call_id=f"d{n}", name="t", arguments=nested),
            )
        self.run_cli("refresh", "--tenant", "private")
        stored = {(r["tool"], int(r["n"])) for r in self.rows(
            "SELECT tool, CASE tool WHEN 'claude' THEN source[4:5] ELSE source[-8:-7] END AS n FROM sessions")}  # fmt: skip
        expected = range(len(touching), len(touching + naming))
        self.assertEqual(stored, {(tool, n) for tool in ("claude", "codex") for n in expected})

    def test_tool_failures_can_start_at_a_date(self):
        self.calls(("Bash", {"command": "crop.py"}, "Exit code 1\nModuleNotFoundError: No module named 'PIL'", True))
        self.assertEqual(
            self.rows("SELECT error_type, cause FROM tool_failures(since := '2025-12-31')"),
            [{"error_type": "missing module", "cause": "PIL"}],
        )
        self.assertEqual(self.rows("FROM tool_failures(since := '2026-01-02')"), [])

    def test_log_that_becomes_excluded_is_removed(self):
        rec = says("/home/me/repo", 1, "hello")
        self.write("claude/a/s.jsonl", rec)
        self.run_cli("refresh", "--tenant", "private")
        self.write("claude/a/s.jsonl", rec, says("/x/acme", 2, "secret"))
        self.run_cli("refresh", "--tenant", "private")
        self.assertEqual(self.rows("FROM messages"), [])
        self.assertEqual(list((self.dir / "data/private/bronze").rglob("*.parquet")), [])

    def set_rules(self, **rules):
        config = json.loads(self.config.read_text())
        config["tenants"]["private"].update(rules)
        self.config.write_text(json.dumps(config))

    def test_session_and_subagents_share_one_verdict(self):
        sub = says("/home/me/tmp", 2, "client work", isSidechain=True)
        self.write("claude/a/s1.jsonl", says("/x/acme", 1, "x"))
        self.write("claude/a/s1/subagents/agent-1.jsonl", sub)
        # Here the parent turns excluded only after its sub-agent was stored.
        self.write("claude/a/s2.jsonl", says("/home/me/r", 1, "ok"))
        self.write("claude/a/s2/subagents/agent-2.jsonl", sub)
        self.write("codex/rollout-p-00000000-0000-0000-0000-00000000000a.jsonl",
                   codex(0, "session_meta", id="A", cwd="/x/acme"))  # fmt: skip
        self.write("codex/rollout-c-00000000-0000-0000-0000-00000000000b.jsonl",
                   codex(0, "session_meta", id="B", parent_thread_id="A", cwd="/home/me/tmp"),
                   item(1, "UserMessage", "client work"))  # fmt: skip
        self.assertIn("2 stored, 4 excluded", self.run_cli("refresh", "--tenant", "private"))
        self.write("claude/a/s2.jsonl", says("/home/me/r", 1, "ok"), says("/x/acme", 3, "x"))
        self.assertIn("0 stored, 6 excluded", self.run_cli("refresh", "--tenant", "private"))
        self.assertEqual(self.rows("FROM messages"), [])

    def test_log_held_back_by_an_unclear_relative_is_stored_later(self):
        self.write("claude/a/s.jsonl", {"type": "mode"})  # no working directory yet
        self.write("claude/a/s/subagents/agent-1.jsonl", says("/home/me/r", 2, "sub"))
        self.assertIn("0 stored", self.run_cli("refresh", "--tenant", "private"))
        self.write("claude/a/s.jsonl", {"type": "mode"}, says("/home/me/r", 1, "main"))
        self.assertIn("2 stored", self.run_cli("refresh", "--tenant", "private"))
        self.assertEqual(len(self.rows("FROM messages")), 2)

    def test_unreadable_log_holds_its_session_back(self):
        main = self.write("claude/a/s.jsonl", says("/x/acme", 1, "x"))
        self.write("claude/a/s/subagents/agent-1.jsonl", says("/home/me/tmp", 2, "client work"))
        main.chmod(0)
        self.assertIn("0 stored", self.run_cli("refresh", "--tenant", "private", code=1))
        main.chmod(0o600)
        self.assertIn("2 excluded", self.run_cli("refresh", "--tenant", "private"))

    def test_exclusion_survives_a_rule_change_when_the_log_is_gone(self):
        main = self.write("claude/a/s.jsonl", says("/x/acme", 1, "x"))
        self.write("claude/a/s/subagents/agent-1.jsonl", says("/home/me/tmp", 2, "client work"))
        self.run_cli("refresh", "--tenant", "private")
        main.unlink()
        self.set_rules(exclude="(?i)acme|beta")
        self.assertIn("0 stored", self.run_cli("refresh", "--tenant", "private"))

    def test_log_growing_between_check_and_copy_is_not_stored(self):
        path = self.write("claude/a/s.jsonl", says("/home/me/r", 1, "ok"))
        self.write("claude/a/s/subagents/agent-1.jsonl", says("/home/me/tmp", 2, "client work"))
        # A duckdb that appends a client line to the log right before copying it.
        fake, real = self.dir / "duckdb", shutil.which(DUCKDB)
        line = json.dumps(says("/x/acme", 3, "x"))
        fake.write_text(
            f"#!/bin/sh\nsql=$(cat)\ncase \"$sql\" in *'COPY (SELECT'*) echo '{line}' >>'{path}';; esac\n"
            f"printf '%s' \"$sql\" | '{real}' \"$@\"\n"
        )
        fake.chmod(0o700)
        self.assertIn("0 stored, 2 excluded", self.run_cli("refresh", "--tenant", "private", duckdb=str(fake)))
        self.assertEqual(list((self.dir / "data/private/bronze").glob("*/*")), [])

    def test_new_rules_apply_to_stored_logs_whose_source_is_gone(self):
        gone = self.write("claude/a/s.jsonl", says("/home/me/beta", 1, "beta"))
        cut = self.write("claude/a/t.jsonl", says("/home/me/r", 1, "r"), says("/home/me/beta", 2, "beta"))
        self.write("claude/a/u.jsonl", says("/home/me/r", 1, "kept"))
        self.run_cli("refresh", "--tenant", "private")
        gone.unlink()
        cut.write_text(json.dumps(says("/home/me/r", 1, "r")) + "\n")
        self.set_rules(exclude="(?i)acme|beta")
        self.run_cli("refresh", "--tenant", "private")
        self.assertEqual(self.rows("SELECT text FROM messages"), [{"text": "kept"}])

    def test_removal_survives_a_failed_run(self):
        self.write("claude/a/s.jsonl", says("/home/me/r", 1, "secret"))
        self.run_cli("refresh", "--tenant", "private")
        self.set_rules(exclude="/home/me/r")
        env = dict(os.environ, AGENT_LOGS_SQL=str(self.dir / "broken"))
        (self.dir / "broken").mkdir()
        for name in ("macros", "claude", "codex", "silver", "gold"):
            (self.dir / "broken" / f"{name}.sql").write_text("SELECT broken;")
        cmd = [sys.executable, str(ROOT / "agent_logs.py"), "--config", str(self.config), "refresh", "--tenant", "private"]
        self.assertEqual(subprocess.run(cmd, env=env, capture_output=True, check=False).returncode, 1)
        self.assertTrue(json.loads((self.dir / "data/private/state.json").read_text())["dirty"])
        self.run_cli("refresh", "--tenant", "private")
        self.assertEqual(self.rows("FROM messages"), [])

    def test_secrets_are_masked_before_cutting(self):
        p, key = "/home/me/r", "ghp_" + "a" * 36
        self.write(
            "claude/a/s.jsonl",
            says(p, 1, "start"),
            agent(p, 2, "m", text(key + "b" * 1480)),
            says(p, 3, "no, " + "c" * 1980 + " " + key),
            agent(p, 4, "n", {"type": "tool_use", "id": "c", "name": "Bash", "input": {}}),
            claude(p, 5, "user", {"content": [
                {"type": "tool_result", "tool_use_id": "c", "content": "d" * 1980 + " " + key}]}),
        )  # fmt: skip
        self.run_cli("refresh", "--tenant", "private")
        shown = json.dumps(self.rows("FROM corrections") + self.rows("FROM tool_calls"))
        self.assertIn("no, ccc", shown)
        self.assertNotIn("ghp_", shown)
        self.assertNotIn("aaaa", shown)

    def test_incremental_import_and_kept_history(self):
        p = "/home/me/repo"
        one, two = says(p, 1, "one"), says(p, 2, "two")
        path = self.write("claude/a/s.jsonl", one)
        gone = self.write("claude/a/gone.jsonl", says(p, 3, "old session"))
        self.run_cli("refresh", "--tenant", "private")
        out = self.run_cli("refresh", "--tenant", "private")
        self.assertIn("0 logs changed", out)
        self.assertIn("no rebuild needed", out)
        gone.unlink()
        self.write("claude/a/s.jsonl", one, two)
        self.assertIn("1 logs changed", self.run_cli("refresh", "--tenant", "private"))
        path.write_text(json.dumps(one) + "\n")  # truncated by something else
        self.assertIn("0 logs changed", self.run_cli("refresh", "--tenant", "private"))
        texts = [r["text"] for r in self.rows("SELECT text FROM messages ORDER BY ts")]
        self.assertEqual(texts, ["one", "two", "old session"])

    def test_rebuild_from_bronze_is_identical(self):
        p = "/home/me/repo"
        self.write("claude/a/s.jsonl", says(p, 1, "one"), agent(p, 2, "m", text("x")), says(p, 3, "no"))
        self.run_cli("refresh", "--tenant", "private")
        tables = ("messages", "tool_calls", "sessions", "corrections")
        before = [self.rows(f"FROM {t} ORDER BY ALL") for t in tables]
        (self.dir / "data/private/agent-logs.duckdb").unlink()
        self.run_cli("refresh", "--tenant", "private")
        self.assertEqual([self.rows(f"FROM {t} ORDER BY ALL") for t in tables], before)

    def test_unknown_record_type_is_reported(self):
        self.write("claude/a/s.jsonl", says("/home/me/r", 1, "x"), {"type": "brand-new"})
        self.assertIn("claude:brand-new", self.run_cli("refresh", "--tenant", "private", code=1))

    def test_lost_rows_keep_the_previous_database(self):
        self.write("claude/a/s.jsonl", says("/home/me/r", 1, "x"))
        self.run_cli("refresh", "--tenant", "private")
        db = self.dir / "data/private/agent-logs.duckdb"
        subprocess.run([DUCKDB, str(db), "-c", "UPDATE sessions SET messages = 5"], check=True, capture_output=True)
        self.write("claude/a/s.jsonl", says("/home/me/r", 1, "x"), says("/home/me/r", 2, "y"))
        self.assertIn("lost messages", self.run_cli("refresh", "--tenant", "private", code=1))
        self.assertEqual(self.rows("SELECT messages::INT AS m FROM sessions"), [{"m": 5}])
        self.run_cli("refresh", "--tenant", "private", "--accept-shrink")
        self.assertEqual(self.rows("SELECT messages::INT AS m FROM sessions"), [{"m": 2}])


if __name__ == "__main__":
    unittest.main()
