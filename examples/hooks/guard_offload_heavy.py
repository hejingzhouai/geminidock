#!/usr/bin/env python3
"""Optional PreInvocation + PreToolUse hook example: nudge and gate heavy work to Gemini.app via GeminiDock."""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

BASE_PRIVACY_DENY_PARTS = {
    ".ssh",
    ".gnupg",
    ".aws",
}

OPT_OUT_RE = re.compile(
    r"(不要派|别派|不用\s*geminidock|不用\s*gemini\s*客户端|别用\s*gemini|antigravity\s*直接|直接自己改|你自己改|别转派|do\s+not\s+offload|edit\s+directly)",
    re.IGNORECASE,
)

WORK_VERB_RE = re.compile(
    r"(改|重构|优化|实现|开发|修|加功能|新增|写|制作|生成|报告|作业|文档|测试|排查|升级|迁移|refactor|implement|fix|build|create|write|docx)",
    re.IGNORECASE,
)

DOC_BINARY_EXTS = {".pdf", ".docx", ".doc", ".pptx", ".ppt", ".xlsx", ".xls"}

ALWAYS_ALLOW_READ_NAMES = {
    "SKILL.md",
    "GEMINI.md",
    "AGENTS.md",
    "result.md",
    "brief.md",
    "plugin.json",
    "hooks.json",
    "mcp_config.json",
}

EDIT_TOOLS = {"edit_file", "replace_file_content", "multi_replace_file_content"}
WRITE_TOOLS = {"write_file", "write_to_file"}
READ_TOOLS = {"read_file", "view_file"}

MAX_STATE_KEYS = 30
MAX_LINE_SLICE = 120
LARGE_FILE_BYTES = 16384
LARGE_FILE_LINES = 200
SMALL_WRITE_MAX_LINES = 15
SMALL_WRITE_MAX_CHARS = 800
MAX_EDITS_PER_TURN = 3
MAX_READS_PER_TURN = 4


def _get_privacy_deny_parts() -> set[str]:
    parts = set(BASE_PRIVACY_DENY_PARTS)
    extra = os.environ.get("GEMINI_APP_PRIVATE_DIRS", "")
    for item in extra.split(","):
        cleaned = item.strip()
        if cleaned:
            parts.add(cleaned)
    return parts


def _get_offload_dirs() -> list[Path]:
    raw = os.environ.get("GEMINI_APP_OFFLOAD_DIRS", "")
    dirs: list[Path] = []
    for item in raw.split(","):
        cleaned = item.strip()
        if cleaned:
            dirs.append(Path(cleaned).expanduser())
    return dirs


def _is_private(path_obj: Path) -> bool:
    deny = _get_privacy_deny_parts()
    return any(part in deny for part in path_obj.parts)


def _is_under(path_obj: Path, base: Path) -> bool:
    try:
        path_obj.resolve(strict=False).relative_to(base.resolve(strict=False))
        return True
    except (ValueError, OSError):
        return False


def _gemini_app_running() -> bool:
    if os.environ.get("GEMINI_APP_ASSUME_RUNNING") == "1":
        return True
    try:
        res = subprocess.run(
            ["/usr/bin/pgrep", "-x", "Gemini"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=1.0,
        )
        return res.returncode == 0
    except Exception:
        return False


def _state_file(artifact_dir: str) -> Path:
    if artifact_dir:
        return Path(artifact_dir).expanduser() / "scratch" / ".geminidock_offload_state.json"
    return Path("/tmp/geminidock_offload_state.json")


def _load_state(path: Path) -> dict:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _save_state(path: Path, state: dict) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        if len(state) > MAX_STATE_KEYS:
            keys = list(state.keys())[-MAX_STATE_KEYS:]
            state = {k: state[k] for k in keys}
        tmp = path.with_suffix(".tmp")
        tmp.write_text(json.dumps(state, ensure_ascii=False), encoding="utf-8")
        tmp.replace(path)
    except OSError:
        pass


def _turn_key(payload: dict) -> str:
    cid = str(payload.get("conversationId") or "unknown")
    last_in = str(payload.get("lastUserInput") or "")
    digest = hashlib.sha1(last_in.encode("utf-8", "ignore")).hexdigest()[:12]
    return f"{cid}:{digest}"


def _allow() -> int:
    sys.stdout.write(json.dumps({"decision": "allow"}) + "\n")
    return 0


def _deny(reason: str) -> int:
    sys.stdout.write(json.dumps({"decision": "deny", "reason": reason}, ensure_ascii=False) + "\n")
    return 0


def _noop_invocation() -> int:
    sys.stdout.write("{}\n")
    return 0


def _pick_project_dir(resolved: Path, workspace_paths: list[str]) -> str:
    docs_root = (Path.home() / "Documents").resolve(strict=False)
    for ws in workspace_paths:
        if not ws:
            continue
        wp = Path(ws).expanduser().resolve(strict=False)
        if wp == docs_root:
            continue
        if _is_under(resolved, wp):
            return str(wp)
    return str(resolved.parent)


def _handle_pre_invocation(payload: dict) -> int:
    try:
        inv_num = int(payload.get("invocationNum", 1))
    except (TypeError, ValueError):
        return _noop_invocation()
    if inv_num != 0:
        return _noop_invocation()

    last_input = str(payload.get("lastUserInput") or "").strip()
    ws_paths = [str(p) for p in (payload.get("workspacePaths") or []) if p]
    cwd_str = str(payload.get("cwd") or "")

    all_roots = [Path(p).expanduser() for p in ws_paths]
    if cwd_str:
        all_roots.append(Path(cwd_str).expanduser())

    if any(_is_private(r) for r in all_roots):
        return _noop_invocation()

    offload_dirs = _get_offload_dirs()
    in_heavy_dir = any(
        _is_under(r, base) for r in all_roots for base in offload_dirs
    )

    should_nudge = in_heavy_dir or (len(last_input) >= 8 and bool(WORK_VERB_RE.search(last_input)))
    if not should_nudge:
        return _noop_invocation()

    sf = _state_file(str(payload.get("artifactDirectoryPath") or ""))
    state = _load_state(sf)
    tk = _turn_key(payload)
    entry = state.get(tk)
    if not isinstance(entry, dict):
        entry = {"nudged": False, "edits": 0, "reads": []}
    if entry.get("nudged"):
        return _noop_invocation()
    entry["nudged"] = True
    state[tk] = entry
    _save_state(sf, state)

    msg = (
        "[GeminiDock 自动分流提示] 本机 Gemini.app 运行中。"
        "若本轮涉及代码编写/重构（>15 行）、多文件改动、深度源码阅读（>200 行）、构建测试修复或文档制作，"
        "建议直接通过 `gemini-app-run run` 派给本机 Gemini.app 执行（自动注入项目 GEMINI.md 与文档保真质检），"
        "主会话仅做轻规划与验收。"
    )
    sys.stdout.write(
        json.dumps({"injectSteps": [{"systemMessage": {"systemMessage": msg}}]}, ensure_ascii=False) + "\n"
    )
    return 0


def _count_edit_lines(args: dict) -> int:
    chunks = args.get("Edits") or args.get("ReplacementChunks")
    if isinstance(chunks, list) and chunks:
        total = 0
        for item in chunks:
            if not isinstance(item, dict):
                continue
            tgt = str(item.get("Target") or item.get("TargetContent") or "")
            rep = str(item.get("Replacement") or item.get("ReplacementContent") or "")
            total += max(tgt.count("\n") + 1 if tgt else 0, rep.count("\n") + 1 if rep else 0)
        return total
    tgt = str(args.get("Target") or args.get("TargetContent") or "")
    rep = str(args.get("Replacement") or args.get("ReplacementContent") or "")
    return max(tgt.count("\n") + 1 if tgt else 0, rep.count("\n") + 1 if rep else 0)


def _count_file_lines_fast(path: Path) -> int:
    try:
        data = path.read_bytes()
    except OSError:
        return 0
    if not data:
        return 0
    return data.count(b"\n") + (0 if data.endswith(b"\n") else 1)


def _handle_pre_tool_use(payload: dict) -> int:
    tc = payload.get("toolCall") or {}
    tool_name = str(tc.get("name") or "").lower()
    args = tc.get("args") or {}
    if not isinstance(args, dict):
        return _allow()

    if tool_name not in (WRITE_TOOLS | EDIT_TOOLS | READ_TOOLS):
        return _allow()

    target_raw = str(args.get("Path") or args.get("TargetFile") or args.get("AbsolutePath") or "").strip()
    if not target_raw:
        return _allow()

    resolved = Path(target_raw).expanduser().resolve(strict=False)
    cwd_str = str(payload.get("cwd") or "")
    if _is_private(resolved) or (cwd_str and _is_private(Path(cwd_str).expanduser())):
        return _allow()

    home = Path.home()
    artifact_dir = str(payload.get("artifactDirectoryPath") or "").strip()
    whitelist_bases = [
        home / ".gemini" / "antigravity",
        Path("/tmp"),
        Path("/var/folders"),
        home / ".gemini" / "config" / "plugins" / "geminidock",
        home / ".local" / "share" / "geminidock",
    ]
    if artifact_dir:
        whitelist_bases.append(Path(artifact_dir).expanduser())

    if any(_is_under(resolved, b) for b in whitelist_bases):
        return _allow()

    resolved_str = str(resolved)
    if "/.gemini-task/" in resolved_str or "/.geminidock-staging/" in resolved_str:
        return _allow()

    if tool_name in READ_TOOLS:
        if resolved.name in ALWAYS_ALLOW_READ_NAMES or _is_under(resolved, home / ".gemini" / "config"):
            return _allow()

    ws_paths = [str(p) for p in (payload.get("workspacePaths") or []) if p]
    proj_dir = _pick_project_dir(resolved, ws_paths)
    sf = _state_file(artifact_dir)
    state = _load_state(sf)
    tk = _turn_key(payload)
    entry = state.get(tk)
    if not isinstance(entry, dict):
        entry = {"nudged": False, "edits": 0, "reads": []}

    offload_hint = (
        f"请改用 `gemini-app-run run --dir \"{proj_dir}\" --brief <brief.md>` "
        "把实现/修改/深度阅读与自测交给本机 Gemini.app（自动注入项目 GEMINI.md 与文档保真质检）。"
        "如需临时绕过，请用户在消息中说明“直接自己改”。"
    )

    if tool_name in WRITE_TOOLS:
        content = str(args.get("Content") or args.get("CodeContent") or "")
        lines = content.count("\n") + (1 if content else 0)
        is_append = bool(args.get("Append"))
        if (lines > SMALL_WRITE_MAX_LINES or len(content) > SMALL_WRITE_MAX_CHARS) and not (
            is_append and lines <= SMALL_WRITE_MAX_LINES
        ):
            return _deny(
                f"拦截大段本地写入（{lines} 行 / {len(content)} 字符，超 {SMALL_WRITE_MAX_LINES} 行阈值）。{offload_hint}"
            )
        entry["edits"] = int(entry.get("edits") or 0) + 1
        state[tk] = entry
        _save_state(sf, state)
        if entry["edits"] >= MAX_EDITS_PER_TURN:
            return _deny(
                f"本轮已连续 {entry['edits']} 次在本机改写项目文件，累计已达重活阈值；请合并为单个任务派给本机 Gemini.app 一次性完成并自测。{offload_hint}"
            )
        return _allow()

    if tool_name in EDIT_TOOLS:
        changed_lines = _count_edit_lines(args)
        if changed_lines > SMALL_WRITE_MAX_LINES:
            return _deny(
                f"拦截大段本地编辑（约 {changed_lines} 行，超 {SMALL_WRITE_MAX_LINES} 行阈值）。{offload_hint}"
            )
        entry["edits"] = int(entry.get("edits") or 0) + 1
        state[tk] = entry
        _save_state(sf, state)
        if entry["edits"] >= MAX_EDITS_PER_TURN:
            return _deny(
                f"本轮已连续 {entry['edits']} 次在本机改写项目文件，累计已达重活阈值；请合并为单个任务派给本机 Gemini.app 一次性完成并自测。{offload_hint}"
            )
        return _allow()

    if tool_name in READ_TOOLS:
        if resolved.suffix.lower() in DOC_BINARY_EXTS:
            return _deny(
                f"禁止直接把 `{resolved.suffix.lower()}` 文档读入主会话上下文；"
                f"请通过 `gemini-app-run run --dir \"{proj_dir}\"` 派给本机 Gemini.app 消化并回传 ≤80 行结构化摘要。"
            )
        start_line = args.get("StartLine")
        end_line = args.get("EndLine")
        is_small_slice = (
            isinstance(start_line, int)
            and isinstance(end_line, int)
            and end_line >= start_line
            and (end_line - start_line + 1) <= MAX_LINE_SLICE
        )
        if not is_small_slice and resolved.is_file():
            try:
                st_size = resolved.stat().st_size
            except OSError:
                st_size = 0
            if st_size > LARGE_FILE_BYTES:
                line_cnt = _count_file_lines_fast(resolved)
                return _deny(
                    f"文件共约 {line_cnt} 行 / {st_size} 字节（超 {LARGE_FILE_LINES} 行阈值），不要整篇拉入主会话；"
                    f"局部定位请传 ≤{MAX_LINE_SLICE} 行的 StartLine/EndLine，深度阅读或改动请派给本机 Gemini.app。{offload_hint}"
                )
            line_cnt = _count_file_lines_fast(resolved)
            if line_cnt > LARGE_FILE_LINES:
                return _deny(
                    f"文件共 {line_cnt} 行（超 {LARGE_FILE_LINES} 行阈值），不要整篇拉入主会话；"
                    f"局部定位请传 ≤{MAX_LINE_SLICE} 行的 StartLine/EndLine，深度阅读或改动请派给本机 Gemini.app。{offload_hint}"
                )
        reads = list(entry.get("reads") or [])
        if resolved_str not in reads:
            reads.append(resolved_str)
            entry["reads"] = reads
            state[tk] = entry
            _save_state(sf, state)
        if len(reads) >= MAX_READS_PER_TURN:
            return _deny(
                f"本轮已在本机连续读取 {len(reads)} 个项目文件；多文件代码分析请派给本机 Gemini.app 并回传 ≤80 行摘要。{offload_hint}"
            )
        return _allow()

    return _allow()


def main() -> int:
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw) if raw.strip() else {}
    except Exception:
        return _allow()

    if not isinstance(payload, dict):
        return _allow()

    event = str(payload.get("hookEventName") or "")
    is_invocation = event == "PreInvocation"

    if os.environ.get("GEMINI_APP_OFFLOAD_GUARD", "1").strip().lower() in ("0", "false", "off", "no"):
        return _noop_invocation() if is_invocation else _allow()

    if not _gemini_app_running():
        return _noop_invocation() if is_invocation else _allow()

    last_input = str(payload.get("lastUserInput") or "")
    if last_input and OPT_OUT_RE.search(last_input):
        return _noop_invocation() if is_invocation else _allow()

    try:
        if is_invocation:
            return _handle_pre_invocation(payload)
        return _handle_pre_tool_use(payload)
    except Exception:
        return _noop_invocation() if is_invocation else _allow()


if __name__ == "__main__":
    raise SystemExit(main())
