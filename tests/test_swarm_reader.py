from __future__ import annotations

import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
sys.path.insert(0, str(SCRIPTS_DIR))

import swarm_reader  # noqa: E402


def create_summaries_db(agy_dir: Path, rows: list[dict[str, object]]) -> Path:
    db_path = agy_dir / "conversation_summaries.db"
    con = sqlite3.connect(str(db_path))
    try:
        con.execute(
            """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                workspace_uris TEXT NOT NULL DEFAULT '',
                status TEXT NOT NULL DEFAULT '',
                agent_name TEXT NOT NULL DEFAULT '',
                parent_conversation_id TEXT NOT NULL DEFAULT '',
                spawner_conversation_id TEXT NOT NULL DEFAULT '',
                killed NUMERIC NOT NULL DEFAULT 0,
                not_fully_idle NUMERIC NOT NULL DEFAULT 0,
                has_waiting_steps NUMERIC NOT NULL DEFAULT 0,
                step_count INTEGER NOT NULL DEFAULT 0,
                last_modified_time TEXT NOT NULL DEFAULT ''
            )
            """
        )
        for row in rows:
            con.execute(
                """
                INSERT INTO conversation_summaries (
                    conversation_id, title, workspace_uris, status, agent_name,
                    parent_conversation_id, spawner_conversation_id, killed,
                    not_fully_idle, has_waiting_steps, step_count, last_modified_time
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    row["conversation_id"],
                    row.get("title", ""),
                    row.get("workspace_uris", ""),
                    row.get("status", ""),
                    row.get("agent_name", ""),
                    row.get("parent_conversation_id", ""),
                    row.get("spawner_conversation_id", ""),
                    row.get("killed", 0),
                    row.get("not_fully_idle", 0),
                    row.get("has_waiting_steps", 0),
                    row.get("step_count", 0),
                    row.get("last_modified_time", ""),
                ),
            )
        con.commit()
    finally:
        con.close()
    return db_path


def create_swarm(
    agy_dir: Path,
    swarm_id: str,
    *,
    title: str = "Test Swarm",
    members: dict[str, dict[str, object]] | None = None,
    plan: dict[str, object] | None = None,
    board_lines: list[str] | None = None,
    mtime: float | None = None,
) -> Path:
    swarm_dir = agy_dir / "brain" / swarm_id / ".system_generated" / "swarm"
    swarm_dir.mkdir(parents=True, exist_ok=True)
    (swarm_dir / "swarm.json").write_text(
        json.dumps(
            {
                "version": 1,
                "backend": "local",
                "swarm_id": swarm_id,
                "created_at": "2026-12-24T11:10:03Z",
            }
        ),
        encoding="utf-8",
    )
    (swarm_dir / "members.json").write_text(
        json.dumps({"title": title, "members": members or {}}),
        encoding="utf-8",
    )
    if plan is not None:
        (swarm_dir / "plan.json").write_text(json.dumps(plan), encoding="utf-8")
    if board_lines is not None:
        (swarm_dir / "board.jsonl").write_text(
            "\n".join(board_lines) + "\n", encoding="utf-8"
        )
    if mtime is not None:
        for p in [swarm_dir, *swarm_dir.iterdir()]:
            os.utime(p, (mtime, mtime))
    return swarm_dir


class SwarmReaderTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.agy_dir = self.root / "agy"
        self.agy_dir.mkdir(parents=True, exist_ok=True)
        self.bindings_path = self.root / "bindings.json"
        self.acp_history = self.root / "history"
        self.state_file = self.root / "state.json"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _env(self, **extra: str) -> dict[str, str]:
        env = {
            "TERN_SWARM_AGY_DIR": str(self.agy_dir),
            "TERN_SWARM_BOARD_BINDINGS": str(self.bindings_path),
            "TERN_SWARM_ACP_HISTORY": str(self.acp_history),
        }
        env.update(extra)
        return env

    def _run_cli(self, *args: str, env_extra: dict[str, str] | None = None) -> tuple[int, dict[str, object]]:
        env = os.environ.copy()
        env.pop("TERN_SWARM_BINDINGS_FILE", None)
        env.update(self._env(**(env_extra or {})))
        proc = subprocess.run(
            [sys.executable, "-X", "utf8", "-B", str(SCRIPTS_DIR / "swarm_reader.py"), *args],
            capture_output=True,
            text=True,
            encoding="utf-8",
            env=env,
            check=False,
        )
        self.assertTrue(proc.stdout.strip(), f"Empty stdout; stderr={proc.stderr!r}")
        return proc.returncode, json.loads(proc.stdout)

    def test_normalize_path_handles_file_uris_and_percent_encoding(self) -> None:
        expected = "d:/workspace/demo/my app" if os.name == "nt" else "d:/Workspace/Demo/my app"
        self.assertEqual(
            swarm_reader.normalize_path("file:///d%3A/Workspace/Demo/my%20app/"),
            expected,
        )
        self.assertEqual(
            swarm_reader.normalize_path(r"D:\Workspace\Demo\my app"),
            expected,
        )

    def test_discover_priority_p0_p1_p2_and_claiming(self) -> None:
        now_ms = int(time.time() * 1000)
        ws_a = "D:/workspace/proj-a"
        ws_b = "D:/workspace/proj-b"
        ws_uri_a = json.dumps(["file:///d%3A/workspace/proj-a"])
        ws_uri_b = json.dumps(["file:///D:/workspace/proj-b"])

        create_summaries_db(
            self.agy_dir,
            [
                {
                    "conversation_id": "swarm-p0",
                    "title": "Hook Locked Swarm",
                    "workspace_uris": ws_uri_a,
                    "status": "CASCADE_RUN_STATUS_IDLE",
                    "not_fully_idle": 1,
                    "last_modified_time": "2026-12-24 11:00:00+00:00",
                },
                {
                    "conversation_id": "swarm-p1",
                    "title": "Alpha Session",
                    "workspace_uris": ws_uri_a,
                    "status": "CASCADE_RUN_STATUS_IDLE",
                    "last_modified_time": "2026-12-24 11:01:00+00:00",
                },
                {
                    "conversation_id": "worker-same-title",
                    "title": "Alpha Session",
                    "workspace_uris": ws_uri_a,
                    "parent_conversation_id": "swarm-p1",
                    "spawner_conversation_id": "swarm-p1",
                    "status": "CASCADE_RUN_STATUS_RUNNING",
                    "last_modified_time": "2026-12-24 11:59:00+00:00",
                },
                {
                    "conversation_id": "swarm-p2-old",
                    "title": "Older B",
                    "workspace_uris": ws_uri_b,
                    "status": "CASCADE_RUN_STATUS_IDLE",
                    "last_modified_time": "2026-12-24 10:00:00+00:00",
                },
                {
                    "conversation_id": "swarm-p2-new",
                    "title": "Newer B",
                    "workspace_uris": ws_uri_b,
                    "status": "CASCADE_RUN_STATUS_IDLE",
                    "last_modified_time": "2026-12-24 11:05:00+00:00",
                },
            ],
        )
        base_t = time.time() - 100
        create_swarm(
            self.agy_dir,
            "swarm-p0",
            title="Hook Locked Swarm",
            members={
                "coordinator": {"conversation_id": "swarm-p0", "role": "coordinator", "phase": "RUNNING"},
            },
            board_lines=[json.dumps({"seq": 3, "agent": "coordinator", "text": "hi", "time": "2026-12-24 19:00:00"})],
            mtime=base_t + 10,
        )
        create_swarm(
            self.agy_dir,
            "swarm-p1",
            title="Alpha Session",
            members={
                "coordinator": {"conversation_id": "swarm-p1", "role": "coordinator", "phase": "RUNNING"},
            },
            mtime=base_t + 20,
        )
        create_swarm(
            self.agy_dir,
            "swarm-p2-old",
            title="Older B",
            members={"coordinator": {"conversation_id": "swarm-p2-old", "role": "coordinator"}},
            mtime=base_t + 5,
        )
        create_swarm(
            self.agy_dir,
            "swarm-p2-new",
            title="Newer B",
            members={"coordinator": {"conversation_id": "swarm-p2-new", "role": "coordinator"}},
            mtime=base_t + 50,
        )

        self.bindings_path.write_text(
            json.dumps(
                {
                    "version": 1,
                    "panes": {
                        "1": {
                            "conversation_id": "swarm-p0",
                            "cwd": ws_a,
                            "updated_at_ms": now_ms - 1000,
                            "swarm_active_at_ms": now_ms - 500,
                            "last_swarm_action": "add",
                            "board_request_seq": 7,
                        },
                        "99": {
                            "conversation_id": "swarm-p0",
                            "cwd": ws_a,
                            "updated_at_ms": now_ms - (25 * 60 * 60 * 1000),
                        },
                    },
                }
            ),
            encoding="utf-8",
        )

        panes = [
            {"pane": 1, "cwd": ws_a, "title": "Arbitrary Title", "is_agy_hint": False},
            {"pane": 2, "cwd": ws_a, "title": "  alpha session  ", "is_agy_hint": False},
            {"pane": 3, "cwd": ws_b, "title": "pwsh", "running_line": "tern acp --typed=agy", "is_agy_hint": False},
            {"pane": 4, "cwd": ws_b, "title": "pwsh", "running_line": "pwsh.exe", "is_agy_hint": False},
            {"pane": 5, "cwd": ws_b, "title": "agy-2", "is_agy_hint": True},
        ]
        panes_file = self.root / "panes.json"
        panes_file.write_text(json.dumps(panes), encoding="utf-8")

        rc, out = self._run_cli(
            "discover", "--panes-file", str(panes_file), "--state-file", str(self.state_file)
        )
        self.assertEqual(rc, 0)
        self.assertTrue(out["ok"])
        self.assertFalse(out["acp_board_trigger"])
        p = out["panes"]

        self.assertEqual(p["1"]["match_source"], "hook")
        self.assertEqual(p["1"]["swarm_id"], "swarm-p0")
        self.assertEqual(p["1"]["board_seq"], 3)
        self.assertEqual(p["1"]["board_request_seq"], 7)
        self.assertEqual(p["1"]["working_members"], 1)

        self.assertEqual(p["2"]["match_source"], "title_cwd")
        self.assertEqual(p["2"]["swarm_id"], "swarm-p1")

        # Pane 3 claims newer unclaimed swarm in ws_b; Pane 5 gets the remaining older swarm.
        self.assertEqual(p["3"]["match_source"], "cwd_swarm")
        self.assertEqual(p["3"]["swarm_id"], "swarm-p2-new")

        self.assertFalse(p["4"]["is_agy"])
        self.assertFalse(p["4"]["has_swarm"])

        self.assertEqual(p["5"]["match_source"], "cwd_swarm")
        self.assertEqual(p["5"]["swarm_id"], "swarm-p2-old")

        # Verify TERN_SWARM_BINDINGS_FILE alias works as well.
        env_alias = {
            "TERN_SWARM_BOARD_BINDINGS": "",
            "TERN_SWARM_BINDINGS_FILE": str(self.bindings_path),
        }
        rc_alias, out_alias = self._run_cli(
            "discover", "--panes-json", json.dumps([panes[0]]), env_extra=env_alias
        )
        self.assertEqual(rc_alias, 0)
        self.assertEqual(out_alias["panes"]["1"]["match_source"], "hook")

    def test_discover_acp_board_trigger_delta_and_reset(self) -> None:
        self.acp_history.write_text('"/swarm board"\n"hello"\n', encoding="utf-8")
        panes_file = self.root / "panes.json"
        panes_file.write_text("[]", encoding="utf-8")

        # First run records current size and never misfires on historical lines.
        _, out1 = self._run_cli(
            "discover", "--panes-file", str(panes_file), "--state-file", str(self.state_file)
        )
        self.assertFalse(out1["acp_board_trigger"])

        # Appending unrelated prose mentioning swarm board must NOT trigger.
        with self.acp_history.open("a", encoding="utf-8") as fh:
            fh.write('"我想展示 agy的swarm board信息"\n')
        _, out2 = self._run_cli(
            "discover", "--panes-file", str(panes_file), "--state-file", str(self.state_file)
        )
        self.assertFalse(out2["acp_board_trigger"])

        # Appending JSON-encoded /swarm board triggers once.
        with self.acp_history.open("a", encoding="utf-8") as fh:
            fh.write('"/swarm board"\n')
        _, out3 = self._run_cli(
            "discover", "--panes-file", str(panes_file), "--state-file", str(self.state_file)
        )
        self.assertTrue(out3["acp_board_trigger"])

        # No new bytes -> false.
        _, out4 = self._run_cli(
            "discover", "--panes-file", str(panes_file), "--state-file", str(self.state_file)
        )
        self.assertFalse(out4["acp_board_trigger"])

        # Raw non-JSON line triggers too.
        with self.acp_history.open("a", encoding="utf-8") as fh:
            fh.write("SWARM BOARD\n")
        _, out5 = self._run_cli(
            "discover", "--panes-file", str(panes_file), "--state-file", str(self.state_file)
        )
        self.assertTrue(out5["acp_board_trigger"])

        # Shrunk/truncated file resets offset without firing.
        self.acp_history.write_text("swarm board\n", encoding="utf-8")
        _, out6 = self._run_cli(
            "discover", "--panes-file", str(panes_file), "--state-file", str(self.state_file)
        )
        self.assertFalse(out6["acp_board_trigger"])

    def test_discover_invalid_inputs_and_missing_db(self) -> None:
        create_swarm(
            self.agy_dir,
            "s-no-db",
            members={"w1": {"conversation_id": "c-w1", "wake_mode": "working"}},
        )
        # Missing DB degrades gracefully using wake_mode.
        rc_snap, snap = self._run_cli("snapshot")
        self.assertEqual(rc_snap, 0)
        self.assertTrue(snap["found"])
        self.assertEqual(snap["members"][0]["status"], "working")

        # Missing panes file returns ok: false.
        rc_bad, bad = self._run_cli("discover", "--panes-file", str(self.root / "missing.json"))
        self.assertEqual(rc_bad, 1)
        self.assertFalse(bad["ok"])

        # Corrupt SQLite DB degrades gracefully.
        (self.agy_dir / "conversation_summaries.db").write_text("not sqlite", encoding="utf-8")
        summaries, available = swarm_reader.load_summaries(self.agy_dir)
        self.assertFalse(available)
        self.assertEqual(summaries, {})

    def test_snapshot_status_sort_messages_and_files(self) -> None:
        create_summaries_db(
            self.agy_dir,
            [
                {
                    "conversation_id": "s-main",
                    "title": "Main Swarm",
                    "workspace_uris": json.dumps(["file:///D:/repo"]),
                    "status": "CASCADE_RUN_STATUS_IDLE",
                    "not_fully_idle": 0,
                    "step_count": 50,
                    "last_modified_time": "2026-12-24 11:10:00+00:00",
                },
                {
                    "conversation_id": "c-alpha",
                    "status": "CASCADE_RUN_STATUS_RUNNING",
                    "step_count": 12,
                },
                {
                    "conversation_id": "c-busy",
                    "status": "CASCADE_RUN_STATUS_BUSY",
                    "step_count": 8,
                },
                {
                    "conversation_id": "c-input",
                    "status": "CASCADE_RUN_STATUS_IDLE",
                    "has_waiting_steps": 1,
                    "step_count": 5,
                },
                {
                    "conversation_id": "c-wait",
                    "status": "CASCADE_RUN_STATUS_IDLE",
                    "step_count": 4,
                },
                {
                    "conversation_id": "c-monitor",
                    "status": "CASCADE_RUN_STATUS_IDLE",
                    "step_count": 3,
                },
                {
                    "conversation_id": "c-killed",
                    "status": "CASCADE_RUN_STATUS_RUNNING",
                    "step_count": 99,
                },
            ],
        )
        long_text = (
            "@verifier [done] 中文完成报告 "
            + ("长文本内容 " * 40)
            + "\nScreenshot: D:\\shots\\shot1.png | note\n"
            + "See [reader](file:///D:/repo/scripts/swarm_reader.py#L42-L60) "
            + "and D:\\repo\\host.luau:17 and agy-plugin/plugin.json "
            + "and a/b.txt and c/d.txt and e/f.txt and g/h.txt "
            + "ignore https://example.com/page.html and mail@example.com"
        )
        board_lines = [
            json.dumps(
                {
                    "seq": 1,
                    "agent": "coordinator",
                    "text": "@alpha start task",
                    "time": "2026-12-24 19:00:01",
                    "kind": "brief",
                }
            ),
            "{broken-jsonl-line",
            json.dumps(
                {
                    "seq": 2,
                    "agent": "alpha",
                    "text": "prefix x[done]y not done",
                    "time": "2026-12-24 19:01:02",
                }
            ),
            json.dumps(
                {
                    "seq": 3,
                    "agent": "alpha",
                    "text": long_text,
                    "time": "2026-12-24 19:02:03",
                },
                ensure_ascii=False,
            ),
        ]
        create_swarm(
            self.agy_dir,
            "s-main",
            title="中文 Swarm 看板",
            members={
                "coordinator": {"conversation_id": "s-main", "role": "coordinator", "model": "m1", "last_read_seq": 3},
                "zeta-wait": {"conversation_id": "c-wait", "role": "worker", "applied_model": "m2"},
                "monitor": {"conversation_id": "c-monitor", "role": "worker", "model": "m1"},
                "input-waiter": {"conversation_id": "c-input", "role": "worker", "model": "m1"},
                "busy-worker": {"conversation_id": "c-busy", "role": "worker", "model": "m1"},
                "alpha": {"conversation_id": "c-alpha", "role": "worker", "model": "m1"},
                "dead-worker": {"conversation_id": "c-killed", "role": "worker", "phase": "KILLED", "killed": True},
            },
            plan={
                "goal": {"title": "Goal", "line": "Line"},
                "tasks": {"alpha": "Build reader"},
                "threads": [{"id": "t1", "title": "Core", "goal": "Ship", "tasks": ["alpha"]}],
            },
            board_lines=board_lines,
        )

        rc, snap = self._run_cli("snapshot", "--swarm-id", "s-main", "--max-messages", "2")
        self.assertEqual(rc, 0)
        self.assertTrue(snap["found"])
        self.assertEqual(snap["total_messages"], 3)
        self.assertEqual(snap["swarm"]["title"], "中文 Swarm 看板")
        self.assertEqual(snap["swarm"]["board_seq"], 3)
        self.assertEqual(
            snap["counts"],
            {
                "working": 2,
                "waiting_input": 1,
                "waiting": 3,
                "active": 6,
                "killed": 1,
                "total": 7,
                "messages": 3,
                "briefs": 1,
                "chats": 2,
            },
        )
        self.assertEqual(
            [m["name"] for m in snap["members"]],
            ["alpha", "busy-worker", "input-waiter", "coordinator", "zeta-wait", "monitor", "dead-worker"],
        )
        self.assertEqual(len(snap["messages"]), 2)
        m2, m3 = snap["messages"]
        self.assertFalse(m2["is_done"])
        self.assertTrue(m3["is_done"])
        self.assertEqual(m3["mentions"], ["verifier"])
        self.assertTrue(m3["truncated_preview"])
        self.assertLessEqual(len(m3["preview"]), 280)
        self.assertEqual(m3["time_short"], "19:02:03")
        self.assertEqual(len(m3["files"]), 6)
        self.assertEqual(m3["files"][0], {"label": "shot1.png", "path": "D:/shots/shot1.png", "line": None})
        self.assertEqual(
            m3["files"][1],
            {"label": "reader", "path": "D:/repo/scripts/swarm_reader.py", "line": 42},
        )
        self.assertEqual(m3["files"][2], {"label": "host.luau", "path": "D:/repo/host.luau", "line": 17})
        self.assertEqual(m3["files"][3]["path"], "agy-plugin/plugin.json")

        # Empty/traversal swarm_id returns found: false.
        _, missing = self._run_cli("snapshot", "--swarm-id", "../escape")
        self.assertFalse(missing["found"])

    def test_worker_activity_tail_seek_and_fallback(self) -> None:
        worker_id = "worker-tail"
        logs_dir = self.agy_dir / "brain" / worker_id / ".system_generated" / "logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        transcript = logs_dir / "transcript.jsonl"

        padding_lines = [
            json.dumps(
                {
                    "step_index": i,
                    "type": "GENERIC",
                    "status": "DONE",
                    "created_at": "2026-12-24T11:00:00Z",
                    "content": "Created At: x\n" + ("P" * 1024),
                }
            )
            for i in range(60)
        ]
        tail_lines = [
            json.dumps(
                {
                    "step_index": 100,
                    "type": "PLANNER_RESPONSE",
                    "status": "DONE",
                    "created_at": "2026-12-24T11:10:01Z",
                    "tool_calls": [
                        {"name": "read_file", "args": {"Path": "D:/x/host.luau"}},
                        {"name": "edit_file", "args": {"Target": "D:/x/window.luau"}},
                    ],
                }
            ),
            json.dumps(
                {
                    "step_index": 101,
                    "type": "PLANNER_RESPONSE",
                    "status": "DONE",
                    "created_at": "2026-12-24T11:10:02Z",
                    "thinking": "Checking edge cases in parser",
                }
            ),
            json.dumps(
                {
                    "step_index": 102,
                    "type": "GENERIC",
                    "status": "RUNNING",
                    "created_at": "2026-12-24T11:10:03Z",
                    "content": "Created At: 2026-12-24T19:10:03+08:00\nCompleted At: pending\nRunning unit tests",
                }
            ),
            json.dumps(
                {
                    "step_index": 103,
                    "type": "PLANNER_RESPONSE",
                    "status": "DONE",
                    "created_at": "2026-12-24T11:10:04Z",
                    "content": "All green",
                }
            ),
        ]
        transcript.write_text("\n".join(padding_lines + tail_lines) + "\n", encoding="utf-8")
        self.assertGreater(transcript.stat().st_size, 49152)

        activity = swarm_reader.read_worker_activity(self.agy_dir, worker_id)
        self.assertEqual(len(activity), 8)
        self.assertEqual(activity[-4]["summary"], "read_file(host.luau), edit_file(window.luau)")
        self.assertEqual(activity[-3]["kind"], "thinking")
        self.assertEqual(activity[-2]["kind"], "running")
        self.assertEqual(activity[-2]["summary"], "Running unit tests")
        self.assertEqual(activity[-1]["kind"], "reply")
        self.assertEqual(activity[-1]["time_short"], "11:10:04")

        # Fallback to transcript_full.jsonl when transcript.jsonl is missing.
        worker_fb = "worker-fb"
        fb_logs = self.agy_dir / "brain" / worker_fb / ".system_generated" / "logs"
        fb_logs.mkdir(parents=True, exist_ok=True)
        (fb_logs / "transcript_full.jsonl").write_text(tail_lines[0] + "\n", encoding="utf-8")
        fb_activity = swarm_reader.read_worker_activity(self.agy_dir, worker_fb)
        self.assertEqual(len(fb_activity), 1)
        self.assertEqual(fb_activity[0]["step_index"], 100)

        # Traversal rejected.
        self.assertEqual(swarm_reader.read_worker_activity(self.agy_dir, "../escape"), [])

    def test_snapshot_empty_and_missing_plan(self) -> None:
        rc, empty = self._run_cli("snapshot")
        self.assertEqual(rc, 0)
        self.assertTrue(empty["ok"])
        self.assertFalse(empty["found"])
        self.assertEqual(empty["swarms"], [])

        create_swarm(self.agy_dir, "s-plain", title="No Plan")
        (self.agy_dir / "brain" / "s-plain" / ".system_generated" / "swarm" / "members.json").write_text(
            "{corrupt", encoding="utf-8"
        )
        rc2, snap2 = self._run_cli("snapshot")
        self.assertEqual(rc2, 0)
        self.assertTrue(snap2["found"])
        self.assertIsNone(snap2["plan"])
        self.assertEqual(snap2["members"], [])

    def test_discover_excludes_non_agy_agents_and_stale_p2_swarms(self) -> None:
        now = time.time()
        ws_omp = r"D:\workspace\sample-agy-parallel"
        ws_live = r"D:\workspace\live-app"
        ws_stale = r"D:\workspace\stale-app"

        create_summaries_db(
            self.agy_dir,
            [
                {
                    "conversation_id": "swarm-omp-dir",
                    "title": "Old OMP Dir Swarm",
                    "workspace_uris": json.dumps(["file:///D:/workspace/sample-agy-parallel"]),
                    "status": "CASCADE_RUN_STATUS_IDLE",
                    "last_modified_time": "2026-12-22 10:00:00+00:00",
                },
                {
                    "conversation_id": "swarm-stale",
                    "title": "Finished Old Swarm",
                    "workspace_uris": json.dumps(["file:///D:/workspace/stale-app"]),
                    "status": "CASCADE_RUN_STATUS_IDLE",
                    "last_modified_time": "2026-12-22 10:00:00+00:00",
                },
                {
                    "conversation_id": "swarm-working-old",
                    "title": "Old Mtime Still Working",
                    "workspace_uris": json.dumps(["file:///D:/workspace/live-app"]),
                    "status": "CASCADE_RUN_STATUS_RUNNING",
                    "last_modified_time": "2026-12-22 10:00:00+00:00",
                },
            ],
        )
        old_mtime = now - (2 * 24 * 3600)
        create_swarm(
            self.agy_dir,
            "swarm-omp-dir",
            title="Old OMP Dir Swarm",
            members={"coordinator": {"conversation_id": "swarm-omp-dir", "role": "coordinator"}},
            mtime=old_mtime,
        )
        create_swarm(
            self.agy_dir,
            "swarm-stale",
            title="Finished Old Swarm",
            members={"coordinator": {"conversation_id": "swarm-stale", "role": "coordinator"}},
            mtime=old_mtime,
        )
        create_swarm(
            self.agy_dir,
            "swarm-working-old",
            title="Old Mtime Still Working",
            members={"coordinator": {"conversation_id": "swarm-working-old", "role": "coordinator"}},
            mtime=old_mtime,
        )

        # Even a fresh hook binding must NOT attach to a hard-excluded non-AGY agent pane.
        self.bindings_path.write_text(
            json.dumps(
                {
                    "version": 1,
                    "panes": {
                        "10": {
                            "conversation_id": "swarm-omp-dir",
                            "cwd": ws_omp,
                            "updated_at_ms": int(now * 1000),
                        }
                    },
                }
            ),
            encoding="utf-8",
        )

        panes = [
            {
                "pane": 10,
                "cwd": ws_omp,
                "title": "Old OMP Dir Swarm",
                "program": r"C:\Users\alice\.local\bin\omp.exe",
                "running_line": r"C:\Users\alice\.local\bin\omp.exe --restore C:\sess\--sample-agy-parallel--\a.jsonl",
                "is_agy_hint": True,
            },
            {
                "pane": 11,
                "cwd": ws_omp,
                "title": "claude",
                "program": "pwsh.exe",
                "running_line": r'"C:\Program Files\Claude\claude.cmd" --dir sample-agy-parallel',
                "is_agy_hint": False,
            },
            {
                "pane": 12,
                "cwd": ws_omp,
                "title": "flag-excluded",
                "program": "agy.exe",
                "running_line": "agy.exe",
                "is_agy_hint": True,
                "is_non_agy_agent": True,
            },
            {
                "pane": 13,
                "cwd": ws_stale,
                "title": "agy-stale",
                "program": "tern.exe",
                "running_line": "tern.exe acp --typed agy",
                "is_agy_hint": False,
            },
            {
                "pane": 14,
                "cwd": ws_live,
                "title": "agy-live",
                "program": "tern.exe",
                "running_line": '"C:\\Program Files\\Tern\\tern.exe" acp --typed=agy',
                "is_agy_hint": False,
            },
            {
                "pane": 15,
                "cwd": ws_live,
                "title": "pwsh",
                "program": "pwsh.exe",
                "running_line": r'pwsh.exe -Command "echo --sample-agy-parallel agy"',
                "is_agy_hint": False,
            },
        ]
        panes_file = self.root / "panes_reg.json"
        panes_file.write_text(json.dumps(panes), encoding="utf-8")

        rc, out = self._run_cli("discover", "--panes-file", str(panes_file))
        self.assertEqual(rc, 0)
        p = out["panes"]
        swarms_by_id = {s["id"]: s for s in out["swarms"]}

        self.assertFalse(swarms_by_id["swarm-omp-dir"]["is_live"])
        self.assertFalse(swarms_by_id["swarm-stale"]["is_live"])
        self.assertTrue(swarms_by_id["swarm-working-old"]["is_live"])

        for excluded_id in ("10", "11", "12"):
            self.assertFalse(p[excluded_id]["is_agy"], f"pane {excluded_id} should not be AGY")
            self.assertFalse(p[excluded_id]["has_swarm"], f"pane {excluded_id} should not bind swarm")
            self.assertEqual(p[excluded_id]["match_source"], "")
            self.assertFalse(p[excluded_id]["is_live"])

        # Stale finished swarm stays in swarms list for manual viewing, never P2 auto-bound.
        self.assertTrue(p["13"]["is_agy"])
        self.assertFalse(p["13"]["has_swarm"])

        # Working swarm matches P2 even if mtime is > 15 min old.
        self.assertTrue(p["14"]["is_agy"])
        self.assertTrue(p["14"]["has_swarm"])
        self.assertTrue(p["14"]["is_live"])
        self.assertEqual(p["14"]["match_source"], "cwd_swarm")
        self.assertEqual(p["14"]["swarm_id"], "swarm-working-old")

        # Substring 'agy' in pwsh arguments must NOT qualify as candidate AGY.
        self.assertFalse(p["15"]["is_agy"])
        self.assertFalse(p["15"]["has_swarm"])

        self.assertEqual(swarm_reader._extract_program_stem(r'"C:\Program Files\OMP\omp.EXE" --foo'), "omp")
        self.assertEqual(swarm_reader._extract_program_stem("C:/bin/codex.bat run"), "codex")
        self.assertEqual(swarm_reader._extract_program_stem("copilot.cmd"), "copilot")
        self.assertEqual(swarm_reader._extract_program_stem("vibe.com"), "vibe")
        self.assertFalse(swarm_reader._is_candidate_agy_pane({"running_line": "tern acp --typed=omp"}))
        self.assertTrue(swarm_reader._is_candidate_agy_pane({"program": r"C:\bin\agy.exe"}))

    def test_extract_files_rejects_numeric_and_duration_ratios(self) -> None:
        self.assertEqual(
            swarm_reader.extract_files("adaptive 1.5s/3.0s polling, 0.58/0.42 ratio, v1.2/3.4"),
            [],
        )
        self.assertEqual(
            swarm_reader.extract_files("tokens 100ms/2.5s and 0.5s/foo.py and dir/3.py"),
            [],
        )
        self.assertEqual(
            swarm_reader.extract_files("Check scripts/swarm_reader.py:48 and locales/zh.toml"),
            [
                {"label": "swarm_reader.py", "path": "scripts/swarm_reader.py", "line": 48},
                {"label": "zh.toml", "path": "locales/zh.toml", "line": None},
            ],
        )

    def test_sqlite_ro_uri_used(self) -> None:
        db_path = create_summaries_db(self.agy_dir, [{"conversation_id": "x"}])
        called: list[tuple[str, dict[str, object]]] = []
        real_connect = sqlite3.connect

        def spy(target: str, *args: object, **kwargs: object) -> sqlite3.Connection:
            called.append((target, kwargs))
            return real_connect(target, *args, **kwargs)

        with mock.patch.object(swarm_reader.sqlite3, "connect", side_effect=spy):
            summaries, ok = swarm_reader.load_summaries(self.agy_dir)
        self.assertTrue(ok)
        self.assertIn("x", summaries)
        self.assertEqual(len(called), 1)
        self.assertTrue(called[0][0].startswith("file:"))
        self.assertIn("mode=ro", called[0][0])
        self.assertTrue(called[0][1].get("uri"))
        self.assertTrue(db_path.is_file())


if __name__ == "__main__":
    unittest.main()
