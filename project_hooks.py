#!/usr/bin/env python3
"""Optional project-memory, secret-redaction, and task-cleanup hooks for GeminiDock.

Zero external dependencies. Designed to store per-project memory at
`~/.local/share/geminidock/projects/<project>/{memory.md,journal.md}`
(configurable via `GEMINI_APP_MEMORY_ROOT` or `--memory-file`).
"""

from __future__ import annotations

import datetime
import os
import re
import shutil
from pathlib import Path

SECRET_PATTERNS = [
    re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"),
    re.compile(r"\bsk-[A-Za-z0-9_-]{20,}\b"),
    re.compile(r"\bAIza[0-9A-Za-z_-]{35}\b"),
    re.compile(r"\bgh[pousr]_[A-Za-z0-9]{30,}\b"),
    re.compile(r"\bxox[baprs]-[A-Za-z0-9-]{10,}\b"),
    re.compile(r"\bAKIA[0-9A-Z]{16}\b"),
]

DEFAULT_MEMORY_ROOT = Path.home() / ".local" / "share" / "geminidock" / "projects"
MAX_MEMORY_INJECT_CHARS = 8000
MAX_JOURNAL_ENTRY_CHARS = 6000


def get_memory_root() -> Path:
    raw = os.environ.get("GEMINI_APP_MEMORY_ROOT", "").strip()
    if raw:
        return Path(raw).expanduser()
    return DEFAULT_MEMORY_ROOT


def redact_secrets(text: str) -> tuple[str, int]:
    """Replace high-confidence inline secrets with `[REDACTED_SECRET]`."""
    count = 0
    for pattern in SECRET_PATTERNS:
        text, n = pattern.subn("[REDACTED_SECRET]", text)
        count += n
    return text, count


def resolve_memory_paths(project: str = "", memory_file: str = "") -> tuple[Path | None, Path | None]:
    """Resolve `(memory_md_path, journal_md_path)` from `--project` or `--memory-file`."""
    mem_file_str = (memory_file or "").strip()
    proj_str = (project or "").strip()
    if mem_file_str:
        mem_path = Path(mem_file_str).expanduser().resolve()
        return mem_path, mem_path.parent / "journal.md"
    if proj_str:
        safe_proj = re.sub(r"[^A-Za-z0-9._-]+", "_", proj_str).strip("._-")
        if not safe_proj:
            return None, None
        proj_dir = get_memory_root() / safe_proj
        return proj_dir / "memory.md", proj_dir / "journal.md"
    return None, None


def prepare_brief_text(
    raw_brief: str,
    *,
    memory_path: Path | None = None,
    inject_memory: bool = True,
    redact: bool = True,
) -> tuple[str, dict]:
    """Prepare `brief.md` contents with optional memory injection and secret redaction."""
    meta = {
        "memory_injected": False,
        "memory_chars": 0,
        "secret_redactions": 0,
    }
    text = raw_brief
    if redact:
        text, redactions = redact_secrets(text)
        meta["secret_redactions"] = redactions

    if inject_memory and memory_path and memory_path.is_file():
        try:
            mem_text = memory_path.read_text(encoding="utf-8", errors="replace").strip()
        except OSError:
            mem_text = ""
        if mem_text:
            if redact:
                mem_text, mem_redactions = redact_secrets(mem_text)
                meta["secret_redactions"] += mem_redactions
            if len(mem_text) > MAX_MEMORY_INJECT_CHARS:
                mem_text = mem_text[:MAX_MEMORY_INJECT_CHARS].rstrip() + "\n...(truncated)"
            header = (
                "## 长期项目记忆（只读背景参考）\n\n"
                f"{mem_text}\n\n"
                "---\n\n"
                "## 本次任务书\n\n"
            )
            text = header + text
            meta["memory_injected"] = True
            meta["memory_chars"] = len(mem_text)

    return text, meta


def append_journal_entry(
    journal_path: Path,
    *,
    task_id: str,
    conv_id: str,
    project_dir: Path,
    brief_text: str,
    result_text: str,
    redact: bool = True,
) -> bool:
    """Append a completed task summary to `journal.md`."""
    try:
        journal_path.parent.mkdir(parents=True, exist_ok=True)
        ts = datetime.datetime.now().isoformat(timespec="seconds")
        b_excerpt = brief_text.strip()
        r_excerpt = result_text.strip()
        if redact:
            b_excerpt, _ = redact_secrets(b_excerpt)
            r_excerpt, _ = redact_secrets(r_excerpt)
        if len(b_excerpt) > 1000:
            b_excerpt = b_excerpt[:1000].rstrip() + "\n...(truncated)"
        if len(r_excerpt) > MAX_JOURNAL_ENTRY_CHARS:
            r_excerpt = r_excerpt[:MAX_JOURNAL_ENTRY_CHARS].rstrip() + "\n...(truncated)"
        entry = (
            f"\n## {ts} · geminidock · task={task_id}"
            + (f" · conv={conv_id}" if conv_id else "")
            + "\n"
            f"- **dir**: `{project_dir}`\n\n"
            f"### Brief\n{b_excerpt}\n\n"
            f"### Result\n{r_excerpt}\n"
        )
        with journal_path.open("a", encoding="utf-8") as fh:
            fh.write(entry)
        return True
    except OSError:
        return False


def archive_and_cleanup_task_dir(
    task_dir: Path,
    archive_root: Path,
    task_id: str,
    result_path: Path,
) -> Path:
    """Copy task artifacts to `archive_root/<task_id>`, remove project `.gemini-task/<task_id>`,
    and remove `.gemini-task` if empty. Returns the surviving `result.md` path."""
    dest_dir = archive_root / task_id
    dest_dir.mkdir(parents=True, exist_ok=True)
    archived_result = dest_dir / result_path.name
    if task_dir.is_dir():
        for item in task_dir.iterdir():
            target = dest_dir / item.name
            try:
                if item.is_file():
                    shutil.copy2(item, target)
            except OSError:
                continue
        if not archived_result.is_file():
            return result_path
        task_root = task_dir.parent
        shutil.rmtree(task_dir, ignore_errors=True)
        try:
            if task_root.name == ".gemini-task" and task_root.is_dir() and not any(task_root.iterdir()):
                task_root.rmdir()
        except OSError:
            pass
        return archived_result
    return result_path
