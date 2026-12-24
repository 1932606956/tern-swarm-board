#!/usr/bin/env python3
"""Zero-dependency read engine for tern-swarm-board.

Reads local AGY swarm metadata, board messages, read-only SQLite conversation
summaries, worker transcript tails, hook bindings, and Tern ACP history deltas.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import sqlite3
import sys
import time
from typing import Any
from urllib.parse import quote, unquote, urlparse

BINDING_MAX_AGE_MS = 24 * 60 * 60 * 1000
SWARM_LIVE_WINDOW_MS = 15 * 60 * 1000
TRANSCRIPT_TAIL_BYTES = 49152
DEFAULT_ACTIVITY_LIMIT = 8
DEFAULT_MAX_MESSAGES = 200
PREVIEW_MAX_CHARS = 280
MAX_EXTRACTED_FILES = 6
MAX_SUMMARY_CHARS = 140

WORKING_STATUSES = ("CASCADE_RUN_STATUS_RUNNING", "CASCADE_RUN_STATUS_BUSY")
NON_AGY_AGENT_STEMS = frozenset({"omp", "claude", "codex", "copilot", "vibe"})
EXEC_SUFFIXES = (".exe", ".cmd", ".com", ".bat")
CMD_TOKEN_RE = re.compile(r'"([^"]*)"|\'([^\']*)\'|(\S+)')
ACP_BOARD_TRIGGER_RE = re.compile(r"^\s*/?swarm\s+board(?:\s|$)", re.IGNORECASE)
DONE_RE = re.compile(r"(?:^|\s)\[done\](?:\s|$)", re.IGNORECASE)
MENTION_RE = re.compile(r"(?<![A-Za-z0-9._%+-])@([A-Za-z0-9][A-Za-z0-9_-]*)")
TIME_SHORT_RE = re.compile(r"(\d{2}:\d{2}:\d{2})")
ISO_TS_RE = re.compile(
    r"^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:\d{2})?$"
)
SCREENSHOT_RE = re.compile(
    r"Screenshot:\s*([A-Za-z]:[\\/][^|\r\n]+?|/[^|\r\n]+?)(?:\s*\||$)"
)
MD_FILE_LINK_RE = re.compile(r"\[([^\]]+)\]\((file://[^)\s]+)\)", re.IGNORECASE)
WIN_PATH_RE = re.compile(
    r"(?<![A-Za-z0-9_])([A-Za-z]:[\\/][A-Za-z0-9._\-\\/\u4e00-\u9fff]+?\.[A-Za-z0-9]{1,10})(?::(\d+))?(?![A-Za-z0-9_])"
)
REL_PATH_RE = re.compile(
    r"(?<![A-Za-z0-9_:/\\.-])([A-Za-z0-9._-]+(?:[\\/][A-Za-z0-9._-]+)+\.[A-Za-z][A-Za-z0-9]{0,9})(?::(\d+))?(?![A-Za-z0-9_])"
)
NUMERIC_OR_DURATION_SEG_RE = re.compile(
    r"^\d+(?:\.\d+)?(?:ms|s|m|h|d|x|%|px|ch)?$", re.IGNORECASE
)
LINE_FRAGMENT_RE = re.compile(r"^L(\d+)(?:-L?\d+)?$", re.IGNORECASE)
TIMESTAMP_HEADER_RE = re.compile(r"^(?:Created|Completed)\s+At:\s*", re.IGNORECASE)


def _configure_stdout() -> None:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")


def _now_ms() -> int:
    return int(time.time() * 1000)


def _expand_path(raw: str) -> Path:
    return Path(os.path.expanduser(raw.strip()))


def _resolve_agy_dir() -> Path:
    override = os.environ.get("TERN_SWARM_AGY_DIR", "").strip()
    if override:
        return _expand_path(override)
    return Path.home() / ".gemini" / "antigravity-cli"


def _resolve_bindings_path() -> Path:
    for env_key in ("TERN_SWARM_BOARD_BINDINGS", "TERN_SWARM_BINDINGS_FILE"):
        override = os.environ.get(env_key, "").strip()
        if override:
            return _expand_path(override)
    if os.name == "nt":
        base = os.environ.get("LOCALAPPDATA", "").strip()
        root = Path(base) if base else Path.home() / "AppData" / "Local"
    else:
        base = os.environ.get("XDG_DATA_HOME", "").strip()
        root = Path(base) if base else Path.home() / ".local" / "share"
    return root / "tern" / "plugin-data" / "swarm-board" / "bindings.json"


def _resolve_acp_history_path() -> Path:
    override = os.environ.get("TERN_SWARM_ACP_HISTORY", "").strip()
    if override:
        return _expand_path(override)
    if os.name == "nt":
        base = os.environ.get("LOCALAPPDATA", "").strip()
        root = Path(base) if base else Path.home() / "AppData" / "Local"
    else:
        base = os.environ.get("XDG_DATA_HOME", "").strip()
        root = Path(base) if base else Path.home() / ".local" / "share"
    return root / "tern" / "acp" / "history"


def _read_json_file(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8", errors="replace"))
    except (OSError, ValueError):
        return None


def _write_json_atomic(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_name(f"{path.name}.{os.getpid()}.tmp")
    try:
        tmp_path.write_text(
            json.dumps(payload, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        os.replace(tmp_path, path)
    except OSError:
        try:
            if tmp_path.exists():
                tmp_path.unlink()
        except OSError:
            pass
        raise


def _uri_to_display_path(raw: str) -> str:
    text = str(raw or "").strip()
    if not text:
        return ""
    if text.lower().startswith("file://"):
        parsed = urlparse(text)
        decoded = unquote(parsed.path or "")
        if re.match(r"^/[A-Za-z]:", decoded):
            decoded = decoded[1:]
        if parsed.netloc and parsed.netloc.lower() != "localhost":
            text = f"//{parsed.netloc}{decoded}"
        else:
            text = decoded
    return text.replace("\\", "/")


def normalize_path(raw: str) -> str:
    path_str = _uri_to_display_path(raw)
    if not path_str:
        return ""
    while "//" in path_str[2:]:
        prefix = path_str[:2]
        path_str = prefix + re.sub(r"/{2,}", "/", path_str[2:])
    if len(path_str) > 3 or not re.match(r"^[A-Za-z]:/$", path_str):
        path_str = path_str.rstrip("/")
        if len(path_str) == 2 and re.match(r"^[A-Za-z]:$", path_str):
            path_str += "/"
    if os.name == "nt":
        return path_str.lower()
    if re.match(r"^[A-Za-z]:/", path_str):
        return path_str.lower()
    return path_str


def _days_from_civil(year: int, month: int, day: int) -> int:
    """Convert proleptic Gregorian date to days since 1970-01-01."""
    year -= 1 if month <= 2 else 0
    era = year // 400
    yoe = year - era * 400
    mp = month + (-3 if month > 2 else 9)
    doy = (153 * mp + 2) // 5 + day - 1
    doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468


def _parse_timestamp_ms(raw: str) -> int:
    text = str(raw or "").strip()
    if not text:
        return 0
    match = ISO_TS_RE.match(text)
    if not match:
        return 0
    year, month, day, hour, minute, second = (int(match.group(i)) for i in range(1, 7))
    frac = match.group(7) or ""
    tz_raw = match.group(8) or "Z"
    ms_frac = int((frac + "000")[:3]) if frac else 0
    try:
        days = _days_from_civil(year, month, day)
        total_sec = days * 86400 + hour * 3600 + minute * 60 + second
        if tz_raw != "Z":
            sign = 1 if tz_raw[0] == "+" else -1
            tz_h = int(tz_raw[1:3])
            tz_m = int(tz_raw[4:6])
            total_sec -= sign * (tz_h * 3600 + tz_m * 60)
        return total_sec * 1000 + ms_frac
    except ValueError:
        return 0


def _extract_time_short(raw: str) -> str:
    match = TIME_SHORT_RE.search(str(raw or ""))
    return match.group(1) if match else ""


def _collapse_snippet(text: str, limit: int) -> tuple[str, bool]:
    collapsed = re.sub(r"\s+", " ", str(text or "")).strip()
    if len(collapsed) <= limit:
        return collapsed, False
    if limit <= 3:
        return collapsed[:limit], True
    return collapsed[: limit - 3].rstrip() + "...", True


def _is_safe_id(value: str) -> bool:
    sid = str(value or "").strip()
    if not sid or sid in (".", ".."):
        return False
    return "/" not in sid and "\\" not in sid and ".." not in sid


def _to_int(value: Any, default: int = 0) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def _parse_workspace_uris(raw: Any) -> tuple[list[str], set[str]]:
    if not raw:
        return [], set()
    items: list[Any]
    if isinstance(raw, list):
        items = raw
    elif isinstance(raw, str):
        stripped = raw.strip()
        if not stripped:
            return [], set()
        try:
            parsed = json.loads(stripped)
            items = parsed if isinstance(parsed, list) else []
        except ValueError:
            return [], set()
    else:
        return [], set()

    display_paths: list[str] = []
    norm_paths: set[str] = set()
    for item in items:
        if not isinstance(item, str) or not item.strip():
            continue
        display = _uri_to_display_path(item)
        norm = normalize_path(item)
        if display and display not in display_paths:
            display_paths.append(display)
        if norm:
            norm_paths.add(norm)
    return display_paths, norm_paths


def load_summaries(agy_dir: Path) -> tuple[dict[str, dict[str, Any]], bool]:
    db_path = agy_dir / "conversation_summaries.db"
    if not db_path.is_file():
        return {}, False
    uri = f"file:{quote(db_path.as_posix(), safe='/:')}?mode=ro"
    desired_cols = (
        "conversation_id",
        "title",
        "workspace_uris",
        "status",
        "agent_name",
        "parent_conversation_id",
        "spawner_conversation_id",
        "killed",
        "not_fully_idle",
        "has_waiting_steps",
        "step_count",
        "last_modified_time",
    )
    con: sqlite3.Connection | None = None
    try:
        con = sqlite3.connect(uri, uri=True, timeout=0.5)
        existing_cols = {
            row[1]
            for row in con.execute("PRAGMA table_info(conversation_summaries)").fetchall()
        }
        if "conversation_id" not in existing_cols:
            return {}, False
        cols = [col for col in desired_cols if col in existing_cols]
        sql = f"SELECT {', '.join(cols)} FROM conversation_summaries"
        rows = con.execute(sql).fetchall()
    except (sqlite3.Error, OSError, ValueError):
        return {}, False
    finally:
        if con is not None:
            try:
                con.close()
            except sqlite3.Error:
                pass

    summaries: dict[str, dict[str, Any]] = {}
    for raw_row in rows:
        data = dict(zip(cols, raw_row))
        conv_id = str(data.get("conversation_id") or "").strip()
        if not conv_id:
            continue
        display_uris, norm_uris = _parse_workspace_uris(data.get("workspace_uris"))
        last_mod = str(data.get("last_modified_time") or "")
        summaries[conv_id] = {
            "conversation_id": conv_id,
            "title": str(data.get("title") or ""),
            "uris": display_uris,
            "norm_uris": norm_uris,
            "status": str(data.get("status") or ""),
            "agent_name": str(data.get("agent_name") or ""),
            "parent_conversation_id": str(data.get("parent_conversation_id") or "").strip(),
            "spawner_conversation_id": str(data.get("spawner_conversation_id") or "").strip(),
            "killed": _to_int(data.get("killed")),
            "not_fully_idle": _to_int(data.get("not_fully_idle")),
            "has_waiting_steps": _to_int(data.get("has_waiting_steps")),
            "step_count": _to_int(data.get("step_count")),
            "last_modified_time": last_mod,
            "last_modified_ms": _parse_timestamp_ms(last_mod),
        }
    return summaries, True


def load_bindings(bindings_path: Path) -> dict[str, dict[str, Any]]:
    data = _read_json_file(bindings_path)
    if not isinstance(data, dict):
        return {}
    panes = data.get("panes")
    if not isinstance(panes, dict):
        return {}
    result: dict[str, dict[str, Any]] = {}
    for key, val in panes.items():
        if isinstance(val, dict):
            result[str(key)] = val
    return result


def synthesize_member_status(
    member: dict[str, Any],
    summary: dict[str, Any] | None,
    db_available: bool,
) -> tuple[str, bool]:
    killed = bool(member.get("killed")) or str(member.get("phase") or "").upper() == "KILLED"
    if killed:
        return "killed", True

    if summary is not None and db_available:
        status = str(summary.get("status") or "")
        if status in WORKING_STATUSES or _to_int(summary.get("not_fully_idle")) == 1:
            return "working", False
        if _to_int(summary.get("has_waiting_steps")) == 1:
            return "waiting_input", False
        return "waiting", False

    if str(member.get("wake_mode") or "").lower() == "working":
        return "working", False
    return "waiting", False


def _member_sort_key(member: dict[str, Any]) -> tuple[int, int, str]:
    status = member["status"]
    name_l = member["name"].lower()
    is_coord = name_l == "coordinator" or str(member.get("role") or "").lower() == "coordinator"
    is_monitor = name_l == "monitor"
    role_rank = 0 if is_coord else (2 if is_monitor else 1)
    if status == "working":
        return (0, 0, name_l)
    if status == "waiting_input":
        return (1, role_rank, name_l)
    if status == "waiting":
        return (2, role_rank, name_l)
    return (3, 0, name_l)


def _normalize_plan(raw: Any) -> dict[str, Any] | None:
    if not isinstance(raw, dict):
        return None
    goal_raw = raw.get("goal")
    goal: dict[str, str] | None = None
    if isinstance(goal_raw, dict):
        g_title = str(goal_raw.get("title") or "")
        g_line = str(goal_raw.get("line") or "")
        if g_title or g_line:
            goal = {"title": g_title, "line": g_line}
    tasks_raw = raw.get("tasks")
    tasks: dict[str, str] = {}
    if isinstance(tasks_raw, dict):
        for k, v in tasks_raw.items():
            tasks[str(k)] = str(v or "")
    threads_raw = raw.get("threads")
    threads: list[dict[str, Any]] = []
    if isinstance(threads_raw, list):
        for item in threads_raw:
            if not isinstance(item, dict):
                continue
            item_tasks = item.get("tasks")
            threads.append(
                {
                    "id": str(item.get("id") or ""),
                    "title": str(item.get("title") or ""),
                    "goal": str(item.get("goal") or ""),
                    "tasks": [str(t) for t in item_tasks] if isinstance(item_tasks, list) else [],
                }
            )
    if goal is None and not tasks and not threads:
        return None
    return {"goal": goal, "tasks": tasks, "threads": threads}


def _read_board_stats(board_path: Path) -> tuple[int, int]:
    if not board_path.is_file():
        return 0, 0
    max_seq = 0
    count = 0
    try:
        with board_path.open("rb") as fh:
            for raw_line in fh:
                line = raw_line.decode("utf-8", errors="replace").strip()
                if not line:
                    continue
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(row, dict):
                    continue
                count += 1
                seq = _to_int(row.get("seq"))
                if seq > max_seq:
                    max_seq = seq
    except OSError:
        return 0, 0
    return max_seq, count


def _dir_updated_ms(swarm_dir: Path, summary_mod_ms: int) -> int:
    best_ms = summary_mod_ms
    for candidate in (
        swarm_dir,
        swarm_dir / "swarm.json",
        swarm_dir / "members.json",
        swarm_dir / "plan.json",
        swarm_dir / "board.jsonl",
    ):
        try:
            mtime_ms = int(candidate.stat().st_mtime * 1000)
            if mtime_ms > best_ms:
                best_ms = mtime_ms
        except OSError:
            continue
    return best_ms


def _build_member_list(
    members_raw: dict[str, Any],
    summaries: dict[str, dict[str, Any]],
    db_available: bool,
) -> tuple[list[dict[str, Any]], dict[str, int]]:
    members: list[dict[str, Any]] = []
    counts = {
        "working": 0,
        "waiting_input": 0,
        "waiting": 0,
        "active": 0,
        "killed": 0,
        "total": 0,
    }
    for name, info in members_raw.items():
        if not isinstance(info, dict):
            continue
        conv_id = str(info.get("conversation_id") or "").strip()
        summary = summaries.get(conv_id) if conv_id else None
        status, killed = synthesize_member_status(info, summary, db_available)
        counts[status] += 1
        counts["total"] += 1
        if status != "killed":
            counts["active"] += 1
        members.append(
            {
                "name": str(name),
                "conversation_id": conv_id,
                "role": str(info.get("role") or ""),
                "model": str(
                    info.get("applied_model")
                    or info.get("model")
                    or info.get("desired_model")
                    or ""
                ),
                "phase": str(info.get("phase") or ""),
                "wake_mode": str(info.get("wake_mode") or ""),
                "status": status,
                "killed": killed,
                "last_read_seq": _to_int(info.get("last_read_seq")),
                "wait_since": _to_int(info.get("wait_since")),
                "step_count": summary["step_count"] if summary else 0,
                "last_modified_time": summary["last_modified_time"] if summary else "",
            }
        )
    members.sort(key=_member_sort_key)
    return members, counts


def _public_swarm_summary(entry: dict[str, Any]) -> dict[str, Any]:
    return {
        "id": entry["id"],
        "title": entry["title"],
        "cwd": entry["cwd"],
        "created_at": entry["created_at"],
        "board_seq": entry["board_seq"],
        "updated_at_ms": entry["updated_at_ms"],
        "is_live": entry["is_live"],
        "working_members": entry["working_members"],
        "waiting_input_members": entry["waiting_input_members"],
        "waiting_members": entry["waiting_members"],
        "active_members": entry["active_members"],
        "killed_members": entry["killed_members"],
        "total_members": entry["total_members"],
    }


def scan_swarms(
    agy_dir: Path,
    summaries: dict[str, dict[str, Any]],
    db_available: bool,
    now_ms: int | None = None,
) -> list[dict[str, Any]]:
    brain_dir = agy_dir / "brain"
    if not brain_dir.is_dir():
        return []
    current_ms = _now_ms() if now_ms is None else now_ms
    entries: list[dict[str, Any]] = []
    try:
        conv_dirs = list(brain_dir.iterdir())
    except OSError:
        return []

    for conv_dir in conv_dirs:
        if not conv_dir.is_dir():
            continue
        swarm_dir = conv_dir / ".system_generated" / "swarm"
        if not swarm_dir.is_dir():
            continue
        if not any(
            (swarm_dir / name).is_file()
            for name in ("swarm.json", "members.json", "board.jsonl")
        ):
            continue
        swarm_json = _read_json_file(swarm_dir / "swarm.json")
        members_json = _read_json_file(swarm_dir / "members.json")
        plan_json = _read_json_file(swarm_dir / "plan.json")
        swarm_meta = swarm_json if isinstance(swarm_json, dict) else {}
        members_meta = members_json if isinstance(members_json, dict) else {}
        plan_meta = _normalize_plan(plan_json)

        swarm_id = str(swarm_meta.get("swarm_id") or conv_dir.name).strip()
        if not swarm_id:
            swarm_id = conv_dir.name
        summary = summaries.get(swarm_id) or summaries.get(conv_dir.name)
        goal_title = plan_meta["goal"]["title"] if plan_meta and plan_meta.get("goal") else ""
        title = str(
            members_meta.get("title")
            or (summary["title"] if summary else "")
            or goal_title
            or swarm_id
        )
        cwd = summary["uris"][0] if summary and summary["uris"] else ""
        norm_cwds = set(summary["norm_uris"]) if summary else set()
        created_at = str(swarm_meta.get("created_at") or "")
        board_seq, _ = _read_board_stats(swarm_dir / "board.jsonl")
        summary_mod_ms = summary["last_modified_ms"] if summary else 0
        updated_at_ms = _dir_updated_ms(swarm_dir, summary_mod_ms)

        raw_members = members_meta.get("members") if isinstance(members_meta.get("members"), dict) else {}
        members, counts = _build_member_list(raw_members, summaries, db_available)
        is_live = bool(
            counts["working"] > 0
            or counts["waiting_input"] > 0
            or (current_ms - updated_at_ms) <= SWARM_LIVE_WINDOW_MS
        )

        entries.append(
            {
                "id": swarm_id,
                "title": title,
                "cwd": cwd,
                "created_at": created_at,
                "board_seq": board_seq,
                "updated_at_ms": updated_at_ms,
                "is_live": is_live,
                "working_members": counts["working"],
                "waiting_input_members": counts["waiting_input"],
                "waiting_members": counts["waiting"] + counts["waiting_input"],
                "active_members": counts["active"],
                "killed_members": counts["killed"],
                "total_members": counts["total"],
                "_swarm_dir": swarm_dir,
                "_norm_cwds": norm_cwds,
                "_summary_mod_ms": summary_mod_ms,
                "_members": members,
                "_counts": counts,
                "_plan": plan_meta,
            }
        )

    entries.sort(key=lambda item: (item["updated_at_ms"], item["_summary_mod_ms"], item["id"]), reverse=True)
    return entries


def _clean_extracted_path(raw: str) -> str:
    return raw.strip().rstrip(".,;:)")


def _basename_label(path_str: str) -> str:
    normalized = path_str.replace("\\", "/").rstrip("/")
    return normalized.split("/")[-1] if "/" in normalized else normalized


def _add_file_entry(
    files: list[dict[str, Any]],
    seen: set[tuple[str, int | None]],
    label: str,
    path_str: str,
    line: int | None,
) -> None:
    if len(files) >= MAX_EXTRACTED_FILES:
        return
    clean_path = _clean_extracted_path(path_str).replace("\\", "/")
    if not clean_path:
        return
    key = (clean_path.lower() if os.name == "nt" else clean_path, line)
    if key in seen:
        return
    seen.add(key)
    final_label = (label or "").strip() or _basename_label(clean_path)
    files.append({"label": final_label, "path": clean_path, "line": line})


def _is_valid_relative_file_candidate(raw_path: str) -> bool:
    if raw_path.lower().startswith(("http:", "https:", "file:")):
        return False
    segments = [seg for seg in raw_path.replace("\\", "/").split("/") if seg]
    if len(segments) < 2:
        return False
    for seg in segments:
        if NUMERIC_OR_DURATION_SEG_RE.match(seg):
            return False
    filename = segments[-1]
    stem, sep, ext = filename.rpartition(".")
    if not sep or not stem or stem.isdigit() or not ext or not ext[0].isalpha():
        return False
    return True


def extract_files(text: str, max_files: int = MAX_EXTRACTED_FILES) -> list[dict[str, Any]]:
    files: list[dict[str, Any]] = []
    seen: set[tuple[str, int | None]] = set()
    content = str(text or "")
    # Blank out structured spans already handled so inner URIs/paths are not extracted twice.
    residual_chars = list(content)

    def _mask_span(span: tuple[int, int]) -> None:
        start, end = span
        for idx in range(start, end):
            if residual_chars[idx] != "\n":
                residual_chars[idx] = " "

    for match in SCREENSHOT_RE.finditer(content):
        if len(files) >= max_files:
            break
        raw_path = _clean_extracted_path(match.group(1))
        _add_file_entry(files, seen, _basename_label(raw_path), raw_path, None)
        _mask_span(match.span(1))

    for match in MD_FILE_LINK_RE.finditer(content):
        if len(files) >= max_files:
            break
        label = match.group(1).strip()
        raw_uri = match.group(2).strip()
        parsed = urlparse(raw_uri)
        line_num: int | None = None
        frag_match = LINE_FRAGMENT_RE.match(parsed.fragment or "")
        if frag_match:
            line_num = int(frag_match.group(1))
        decoded_path = _uri_to_display_path(raw_uri.split("#", 1)[0])
        _add_file_entry(files, seen, label, decoded_path, line_num)
        _mask_span(match.span(0))

    residual = "".join(residual_chars)

    for match in WIN_PATH_RE.finditer(residual):
        if len(files) >= max_files:
            break
        raw_path = match.group(1)
        line_num = int(match.group(2)) if match.group(2) else None
        _add_file_entry(files, seen, _basename_label(raw_path), raw_path, line_num)
        _mask_span(match.span())

    residual_rel = "".join(residual_chars)

    for match in REL_PATH_RE.finditer(residual_rel):
        if len(files) >= max_files:
            break
        raw_path = match.group(1)
        line_num = int(match.group(2)) if match.group(2) else None
        if not _is_valid_relative_file_candidate(raw_path):
            continue
        _add_file_entry(files, seen, _basename_label(raw_path), raw_path, line_num)

    return files[:max_files]


def parse_messages(
    board_path: Path, max_messages: int
) -> tuple[list[dict[str, Any]], int, int, int, int]:
    if not board_path.is_file():
        return [], 0, 0, 0, 0
    all_rows: list[dict[str, Any]] = []
    try:
        with board_path.open("rb") as fh:
            for raw_line in fh:
                line = raw_line.decode("utf-8", errors="replace").strip()
                if not line:
                    continue
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if isinstance(row, dict):
                    all_rows.append(row)
    except OSError:
        return [], 0, 0, 0, 0

    total = len(all_rows)
    briefs = sum(1 for row in all_rows if row.get("kind") == "brief")
    chats = total - briefs
    board_seq = max((_to_int(row.get("seq")) for row in all_rows), default=0)

    slice_rows = all_rows[-max_messages:] if max_messages > 0 else []
    messages: list[dict[str, Any]] = []
    for row in slice_rows:
        text = str(row.get("text") or "")
        time_raw = str(row.get("time") or "")
        kind = "brief" if row.get("kind") == "brief" else "chat"
        preview, truncated = _collapse_snippet(text, PREVIEW_MAX_CHARS)
        mentions = sorted({m.group(1) for m in MENTION_RE.finditer(text)})
        messages.append(
            {
                "seq": _to_int(row.get("seq")),
                "agent": str(row.get("agent") or ""),
                "text": text,
                "time": time_raw,
                "time_short": _extract_time_short(time_raw),
                "kind": kind,
                "is_done": bool(DONE_RE.search(text)),
                "mentions": mentions,
                "preview": preview,
                "truncated_preview": truncated,
                "char_count": len(text),
                "line_count": text.count("\n") + 1 if text else 0,
                "files": extract_files(text, MAX_EXTRACTED_FILES),
            }
        )
    return messages, total, briefs, chats, board_seq


def _summarize_tool_arg(args: Any) -> str:
    if not isinstance(args, dict):
        return ""
    for key in ("Path", "path", "Target", "Directory", "cwd"):
        val = args.get(key)
        if isinstance(val, str) and val.strip():
            clean = val.strip().strip('"').strip("'")
            return _basename_label(clean)[:36]
    summary = args.get("toolSummary")
    if isinstance(summary, str) and summary.strip():
        clean = summary.strip().strip('"').strip("'")
        return clean[:36]
    for key in ("action", "name", "query", "CommandLine"):
        val = args.get(key)
        if isinstance(val, str) and val.strip():
            snippet, _ = _collapse_snippet(val.strip().strip('"'), 36)
            return snippet
    return ""


def _summarize_tool_calls(tool_calls: Any) -> str:
    if not isinstance(tool_calls, list):
        return ""
    parts: list[str] = []
    for call in tool_calls:
        if not isinstance(call, dict):
            continue
        name = str(call.get("name") or "").strip()
        if not name:
            continue
        arg_hint = _summarize_tool_arg(call.get("args"))
        parts.append(f"{name}({arg_hint})" if arg_hint else name)
    summary, _ = _collapse_snippet(", ".join(parts), MAX_SUMMARY_CHARS)
    return summary


def _summarize_generic_content(content: Any) -> str:
    lines = str(content or "").splitlines()
    for raw_line in lines:
        line = raw_line.strip()
        if not line:
            continue
        if TIMESTAMP_HEADER_RE.match(line):
            continue
        if line.lower() == "command output:":
            continue
        snippet, _ = _collapse_snippet(line, MAX_SUMMARY_CHARS)
        return snippet
    return ""


def read_worker_activity(
    agy_dir: Path, worker_conv_id: str, limit: int = DEFAULT_ACTIVITY_LIMIT
) -> list[dict[str, Any]]:
    if not _is_safe_id(worker_conv_id):
        return []
    logs_dir = agy_dir / "brain" / worker_conv_id.strip() / ".system_generated" / "logs"
    transcript_path = logs_dir / "transcript.jsonl"
    if not transcript_path.is_file() or transcript_path.stat().st_size == 0:
        fallback = logs_dir / "transcript_full.jsonl"
        if not fallback.is_file():
            return []
        transcript_path = fallback

    try:
        size = transcript_path.stat().st_size
        offset = max(0, size - TRANSCRIPT_TAIL_BYTES)
        with transcript_path.open("rb") as fh:
            if offset > 0:
                fh.seek(offset)
            data = fh.read()
    except OSError:
        return []

    if offset > 0:
        newline_idx = data.find(b"\n")
        if newline_idx == -1:
            return []
        data = data[newline_idx + 1 :]

    entries: list[dict[str, Any]] = []
    for raw_line in data.decode("utf-8", errors="replace").splitlines():
        line = raw_line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except ValueError:
            continue
        if not isinstance(obj, dict):
            continue

        entry_type = str(obj.get("type") or "")
        status = str(obj.get("status") or "")
        step_index = _to_int(obj.get("step_index"))
        time_short = _extract_time_short(str(obj.get("created_at") or ""))

        if entry_type == "PLANNER_RESPONSE":
            tc_summary = _summarize_tool_calls(obj.get("tool_calls"))
            if tc_summary:
                entries.append(
                    {
                        "step_index": step_index,
                        "kind": "tool_call",
                        "summary": tc_summary,
                        "status": status,
                        "time_short": time_short,
                    }
                )
            elif isinstance(obj.get("thinking"), str) and obj["thinking"].strip():
                snippet, _ = _collapse_snippet(obj["thinking"], MAX_SUMMARY_CHARS)
                entries.append(
                    {
                        "step_index": step_index,
                        "kind": "thinking",
                        "summary": snippet,
                        "status": status,
                        "time_short": time_short,
                    }
                )
            elif isinstance(obj.get("content"), str) and obj["content"].strip():
                snippet, _ = _collapse_snippet(obj["content"], MAX_SUMMARY_CHARS)
                entries.append(
                    {
                        "step_index": step_index,
                        "kind": "reply",
                        "summary": snippet,
                        "status": status,
                        "time_short": time_short,
                    }
                )
        elif entry_type == "GENERIC":
            kind = "running" if status.upper() == "RUNNING" else "tool"
            summary = _summarize_generic_content(obj.get("content"))
            if not summary:
                summary = status or "step"
            entries.append(
                {
                    "step_index": step_index,
                    "kind": kind,
                    "summary": summary,
                    "status": status,
                    "time_short": time_short,
                }
            )

    return entries[-limit:] if limit > 0 else []


def _line_matches_acp_board_trigger(raw_line: str) -> bool:
    stripped = raw_line.strip()
    if not stripped:
        return False
    candidate = stripped
    try:
        decoded = json.loads(stripped)
        if isinstance(decoded, str):
            candidate = decoded.strip()
    except ValueError:
        pass
    return bool(ACP_BOARD_TRIGGER_RE.match(candidate))


def check_acp_board_trigger(acp_history_path: Path, state_file: Path | None) -> bool:
    if state_file is None:
        return False
    state_raw = _read_json_file(state_file)
    state: dict[str, Any] = dict(state_raw) if isinstance(state_raw, dict) else {}
    has_prev_offset = isinstance(state.get("acp_history_offset"), int) and not isinstance(
        state.get("acp_history_offset"), bool
    )
    prev_offset = int(state["acp_history_offset"]) if has_prev_offset else -1

    if not acp_history_path.is_file():
        return False
    try:
        cur_size = acp_history_path.stat().st_size
    except OSError:
        return False

    if not has_prev_offset or prev_offset < 0 or cur_size < prev_offset:
        state["acp_history_offset"] = cur_size
        try:
            _write_json_atomic(state_file, state)
        except OSError:
            pass
        return False

    if cur_size == prev_offset:
        return False

    triggered = False
    try:
        with acp_history_path.open("rb") as fh:
            fh.seek(prev_offset)
            delta = fh.read(cur_size - prev_offset)
        for line in delta.decode("utf-8", errors="replace").splitlines():
            if _line_matches_acp_board_trigger(line):
                triggered = True
                break
    except OSError:
        return False

    state["acp_history_offset"] = cur_size
    try:
        _write_json_atomic(state_file, state)
    except OSError:
        pass
    return triggered


def _split_command_tokens(cmd_or_prog: str) -> list[str]:
    text = str(cmd_or_prog or "").strip()
    if not text:
        return []
    tokens: list[str] = []
    for match in CMD_TOKEN_RE.finditer(text):
        tok = match.group(1) if match.group(1) is not None else (
            match.group(2) if match.group(2) is not None else match.group(3)
        )
        if tok:
            tokens.append(tok)
    return tokens


def _stem_from_token(token: str) -> str:
    first = str(token or "").strip().strip("\"'").replace("\\", "/").rstrip("/")
    if not first:
        return ""
    base = first.split("/")[-1].lower()
    for suffix in EXEC_SUFFIXES:
        if base.endswith(suffix):
            return base[: -len(suffix)]
    return base


def _extract_program_stem(cmd_or_prog: str) -> str:
    tokens = _split_command_tokens(cmd_or_prog)
    if not tokens:
        return ""
    return _stem_from_token(tokens[0])


def _is_non_agy_agent_pane(pane: dict[str, Any]) -> bool:
    if pane.get("is_non_agy_agent"):
        return True
    prog = str(pane.get("program") or "")
    if _stem_from_token(prog) in NON_AGY_AGENT_STEMS or _extract_program_stem(prog) in NON_AGY_AGENT_STEMS:
        return True
    if _extract_program_stem(str(pane.get("running_line") or "")) in NON_AGY_AGENT_STEMS:
        return True
    return False


def _is_agy_command_line(running_line: str) -> bool:
    tokens = _split_command_tokens(running_line)
    if not tokens:
        return False
    stem = _stem_from_token(tokens[0])
    if stem == "agy":
        return True
    if stem != "tern":
        return False
    rest = [tok.lower() for tok in tokens[1:]]
    if "acp" not in rest:
        return False
    for idx, tok in enumerate(rest):
        if tok == "--typed=agy":
            return True
        if tok == "--typed" and idx + 1 < len(rest) and rest[idx + 1] == "agy":
            return True
    return False


def _is_candidate_agy_pane(pane: dict[str, Any]) -> bool:
    if pane.get("is_agy_hint") is True:
        return True
    prog = str(pane.get("program") or "")
    if _stem_from_token(prog) == "agy" or _extract_program_stem(prog) == "agy":
        return True
    return _is_agy_command_line(str(pane.get("running_line") or ""))


def _make_empty_pane_result(is_agy: bool) -> dict[str, Any]:
    return {
        "is_agy": is_agy,
        "match_source": "",
        "conversation_id": "",
        "swarm_id": "",
        "has_swarm": False,
        "is_live": False,
        "title": "",
        "working_members": 0,
        "waiting_members": 0,
        "active_members": 0,
        "killed_members": 0,
        "total_members": 0,
        "board_seq": 0,
        "board_request_seq": 0,
        "swarm_active_at_ms": 0,
    }


def _populate_pane_from_match(
    match_source: str,
    conversation_id: str,
    swarm: dict[str, Any] | None,
    summary: dict[str, Any] | None,
    fallback_title: str,
    board_request_seq: int = 0,
    swarm_active_at_ms: int = 0,
) -> dict[str, Any]:
    if swarm is not None:
        return {
            "is_agy": True,
            "match_source": match_source,
            "conversation_id": conversation_id,
            "swarm_id": swarm["id"],
            "has_swarm": True,
            "is_live": bool(swarm["is_live"]),
            "title": swarm["title"],
            "working_members": swarm["working_members"],
            "waiting_members": swarm["waiting_members"],
            "active_members": swarm["active_members"],
            "killed_members": swarm["killed_members"],
            "total_members": swarm["total_members"],
            "board_seq": swarm["board_seq"],
            "board_request_seq": board_request_seq,
            "swarm_active_at_ms": swarm_active_at_ms,
        }
    return {
        "is_agy": True,
        "match_source": match_source,
        "conversation_id": conversation_id,
        "swarm_id": "",
        "has_swarm": False,
        "is_live": False,
        "title": (summary["title"] if summary else "") or fallback_title,
        "working_members": 0,
        "waiting_members": 0,
        "active_members": 0,
        "killed_members": 0,
        "total_members": 0,
        "board_seq": 0,
        "board_request_seq": board_request_seq,
        "swarm_active_at_ms": swarm_active_at_ms,
    }


def cmd_discover(args: argparse.Namespace) -> dict[str, Any]:
    now_ms = _now_ms()
    panes_raw: Any = []
    if args.panes_file:
        loaded = _read_json_file(Path(args.panes_file))
        if loaded is None:
            return {"ok": False, "error": f"Failed to read panes file: {args.panes_file}"}
        panes_raw = loaded
    elif args.panes_json:
        try:
            panes_raw = json.loads(args.panes_json)
        except ValueError as exc:
            return {"ok": False, "error": f"Invalid --panes-json: {exc}"}

    if not isinstance(panes_raw, list):
        return {"ok": False, "error": "Panes payload must be a JSON array"}
    panes = [item for item in panes_raw if isinstance(item, dict)]

    agy_dir = _resolve_agy_dir()
    bindings = load_bindings(_resolve_bindings_path())
    summaries, db_available = load_summaries(agy_dir)
    swarms = scan_swarms(agy_dir, summaries, db_available, now_ms=now_ms)
    swarms_by_id = {entry["id"]: entry for entry in swarms}

    results: dict[str, dict[str, Any]] = {}
    claimed_swarms: set[str] = set()
    unmatched: list[tuple[str, dict[str, Any]]] = []

    # Pass 1 (P0): exact Hook binding within 24h (after hard-excluding non-AGY agents).
    for pane in panes:
        pane_id = str(pane.get("pane", "")).strip()
        if not pane_id:
            continue
        if _is_non_agy_agent_pane(pane):
            results[pane_id] = _make_empty_pane_result(False)
            continue
        binding = bindings.get(pane_id)
        if binding is not None:
            conv_id = str(binding.get("conversation_id") or "").strip()
            updated_at = _to_int(binding.get("updated_at_ms"), 0)
            if conv_id and updated_at > 0 and (now_ms - updated_at) <= BINDING_MAX_AGE_MS:
                swarm = swarms_by_id.get(conv_id)
                if swarm is not None:
                    claimed_swarms.add(swarm["id"])
                results[pane_id] = _populate_pane_from_match(
                    "hook",
                    conv_id,
                    swarm,
                    summaries.get(conv_id),
                    str(pane.get("title") or ""),
                    board_request_seq=_to_int(binding.get("board_request_seq")),
                    swarm_active_at_ms=_to_int(binding.get("swarm_active_at_ms")),
                )
                continue
        unmatched.append((pane_id, pane))

    # Pass 2 (P1): top-level SQLite row matching normalized CWD and exact trimmed title.
    still_unmatched: list[tuple[str, dict[str, Any]]] = []
    top_level_rows = [
        row
        for row in summaries.values()
        if not row["parent_conversation_id"] and not row["spawner_conversation_id"]
    ]
    for pane_id, pane in unmatched:
        raw_cwd = str(pane.get("cwd") or "").strip()
        raw_title = str(pane.get("title") or "").strip()
        if raw_cwd and raw_title and top_level_rows:
            norm_cwd = normalize_path(raw_cwd)
            norm_title = raw_title.casefold()
            candidates = [
                row
                for row in top_level_rows
                if row["title"].strip()
                and row["title"].strip().casefold() == norm_title
                and norm_cwd in row["norm_uris"]
            ]
            if candidates:
                candidates.sort(
                    key=lambda row: (
                        1 if row["conversation_id"] in swarms_by_id else 0,
                        row["last_modified_ms"],
                        row["conversation_id"],
                    ),
                    reverse=True,
                )
                best = candidates[0]
                conv_id = best["conversation_id"]
                swarm = swarms_by_id.get(conv_id)
                if swarm is not None:
                    claimed_swarms.add(swarm["id"])
                results[pane_id] = _populate_pane_from_match(
                    "title_cwd",
                    conv_id,
                    swarm,
                    best,
                    raw_title,
                )
                continue
        still_unmatched.append((pane_id, pane))

    # Pass 3 (P2): candidate AGY pane matching newest live unclaimed swarm in normalized CWD.
    for pane_id, pane in still_unmatched:
        is_candidate = _is_candidate_agy_pane(pane)
        raw_cwd = str(pane.get("cwd") or "").strip()
        if is_candidate and raw_cwd:
            norm_cwd = normalize_path(raw_cwd)
            matched_swarm = next(
                (
                    entry
                    for entry in swarms
                    if entry["is_live"]
                    and entry["id"] not in claimed_swarms
                    and norm_cwd in entry["_norm_cwds"]
                ),
                None,
            )
            if matched_swarm is not None:
                claimed_swarms.add(matched_swarm["id"])
                results[pane_id] = _populate_pane_from_match(
                    "cwd_swarm",
                    matched_swarm["id"],
                    matched_swarm,
                    summaries.get(matched_swarm["id"]),
                    str(pane.get("title") or ""),
                )
                continue
        results[pane_id] = _make_empty_pane_result(is_candidate)

    state_file = Path(args.state_file) if args.state_file else None
    acp_trigger = check_acp_board_trigger(_resolve_acp_history_path(), state_file)

    return {
        "ok": True,
        "ts_ms": now_ms,
        "acp_board_trigger": acp_trigger,
        "panes": results,
        "swarms": [_public_swarm_summary(entry) for entry in swarms],
    }


def cmd_snapshot(args: argparse.Namespace) -> dict[str, Any]:
    now_ms = _now_ms()
    agy_dir = _resolve_agy_dir()
    summaries, db_available = load_summaries(agy_dir)
    swarms = scan_swarms(agy_dir, summaries, db_available, now_ms=now_ms)
    public_swarms = [_public_swarm_summary(entry) for entry in swarms]

    requested_id = str(args.swarm_id or "").strip()
    target: dict[str, Any] | None = None
    if requested_id:
        if not _is_safe_id(requested_id):
            return {"ok": True, "found": False, "ts_ms": now_ms, "swarms": public_swarms}
        target = next((entry for entry in swarms if entry["id"] == requested_id), None)
    elif swarms:
        target = swarms[0]

    if target is None:
        return {"ok": True, "found": False, "ts_ms": now_ms, "swarms": public_swarms}

    max_messages = max(0, _to_int(args.max_messages, DEFAULT_MAX_MESSAGES))
    messages, total_messages, briefs, chats, board_seq = parse_messages(
        target["_swarm_dir"] / "board.jsonl",
        max_messages,
    )

    counts = dict(target["_counts"])
    counts["messages"] = total_messages
    counts["briefs"] = briefs
    counts["chats"] = chats

    worker_id = str(args.worker_id or "").strip()
    worker_activity = (
        read_worker_activity(agy_dir, worker_id, DEFAULT_ACTIVITY_LIMIT)
        if worker_id
        else []
    )

    return {
        "ok": True,
        "found": True,
        "ts_ms": now_ms,
        "total_messages": total_messages,
        "swarm": {
            "id": target["id"],
            "title": target["title"],
            "cwd": target["cwd"],
            "created_at": target["created_at"],
            "board_seq": board_seq,
            "updated_at_ms": target["updated_at_ms"],
            "is_live": target["is_live"],
        },
        "plan": target["_plan"],
        "counts": counts,
        "members": target["_members"],
        "messages": messages,
        "worker_activity": worker_activity,
        "swarms": public_swarms,
    }


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Read-only AGY swarm reader for Tern.")
    subparsers = parser.add_subparsers(dest="command", required=True)

    discover_parser = subparsers.add_parser("discover", help="Discover AGY panes and swarms.")
    discover_parser.add_argument("--panes-file", default="", help="Path to JSON array of panes.")
    discover_parser.add_argument("--panes-json", default="", help="Inline JSON array of panes.")
    discover_parser.add_argument("--state-file", default="", help="Path to persistent reader state JSON.")

    snapshot_parser = subparsers.add_parser("snapshot", help="Fetch snapshot for a swarm.")
    snapshot_parser.add_argument("--swarm-id", default="", help="Target swarm/conversation ID.")
    snapshot_parser.add_argument("--worker-id", default="", help="Worker conversation ID for activity tail.")
    snapshot_parser.add_argument(
        "--max-messages",
        type=int,
        default=DEFAULT_MAX_MESSAGES,
        help="Maximum trailing board messages to include.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    _configure_stdout()
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.command == "discover":
        payload = cmd_discover(args)
    else:
        payload = cmd_snapshot(args)

    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    return 0 if payload.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main())
