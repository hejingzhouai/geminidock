#!/usr/bin/env python3
"""Automatic context injection, document kit bundling, and docx fidelity checks for GeminiDock."""

from __future__ import annotations

import hashlib
import os
import re
import shutil
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

BASE_PRIVACY_DENY_PARTS = {
    ".ssh",
    ".gnupg",
    ".aws",
}

SCAN_SKIP_BASE_DIRS = {
    ".gemini-task",
    ".git",
    "node_modules",
    "__pycache__",
    ".venv",
    ".geminidock-staging",
}

DOC_EXTS = {".docx", ".doc", ".pdf", ".pptx", ".xlsx"}
HASH_EXTS = {".docx", ".pptx", ".xlsx"}

ACADEMIC_BRIEF_RE = re.compile(
    r"(作业|报告|论文|文档|封面|评分|量规|声明页|模板|word|docx|assignment|report|essay|worksheet|rubric|declaration)",
    re.IGNORECASE,
)
DOC_WORK_RE = re.compile(
    r"(docx|word|文档|报告|作业|填写|模板|表格|封面|ppt|excel|论文)",
    re.IGNORECASE,
)
COURSE_CODE_RE = re.compile(r"\b([A-Za-z]{2,4}\d{3,4})\b")
PLACEHOLDER_RE = re.compile(
    r"(?:\b(?:TODO|TBD|FIXME)\b|\[insert\b|\[填写|\[待填|Lorem ipsum)",
    re.IGNORECASE,
)
FRONTMATTER_TEXT_RE = re.compile(
    r"(rubric|grading|marks|declaration|student\s*id|评分|量规|封面|学号)",
    re.IGNORECASE,
)

W_NS = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"
IGNORED_SHD_FILLS = {"", "auto", "ffffff", "000000", "none"}

INJECTED_MARKER = "<!-- geminidock-context-injected -->"
DEFAULT_KIT_DIR = "~/.cache/geminidock-kit"


def _get_privacy_deny_parts() -> set[str]:
    parts = set(BASE_PRIVACY_DENY_PARTS)
    extra = os.environ.get("GEMINI_APP_PRIVATE_DIRS", "")
    for item in extra.split(","):
        cleaned = item.strip()
        if cleaned:
            parts.add(cleaned)
    return parts


def _get_scan_skip_dirs() -> set[str]:
    return SCAN_SKIP_BASE_DIRS | _get_privacy_deny_parts()


def _is_private_path(path: Path) -> bool:
    deny = _get_privacy_deny_parts()
    return any(part in deny for part in path.parts)


def _walk_limited(root_dir: Path, max_depth: int, max_entries: int | None = None):
    """Walk root_dir up to max_depth while skipping excluded/private directories and symlinks."""
    if not root_dir.is_dir() or _is_private_path(root_dir):
        return
    skip_dirs = _get_scan_skip_dirs()
    base_parts = len(root_dir.parts)
    yielded = 0
    for cur_root, dirs, files in os.walk(root_dir, followlinks=False):
        cur_path = Path(cur_root)
        depth = len(cur_path.parts) - base_parts
        dirs[:] = sorted(
            d
            for d in dirs
            if d not in skip_dirs
            and not os.path.islink(os.path.join(cur_root, d))
            and depth < max_depth
        )
        for fname in sorted(files):
            fp = cur_path / fname
            if fp.is_symlink() or _is_private_path(fp):
                continue
            yield fp, fp.relative_to(root_dir).as_posix()
            yielded += 1
            if max_entries is not None and yielded >= max_entries:
                return


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def _truncate_text(text: str, limit: int) -> str:
    if len(text) <= limit:
        return text
    return text[:limit].rstrip() + "\n...(已截断)"


def detect_task_kind(orig_project_dir: Path, brief_text: str) -> dict:
    """Detect whether the dispatched task is document/academic work and scan local source files."""
    source_docs: list[str] = []
    source_docx_files: list[str] = []

    for fp, rel in _walk_limited(orig_project_dir, max_depth=2, max_entries=80):
        ext = fp.suffix.lower()
        if ext in DOC_EXTS:
            source_docs.append(rel)
            if ext == ".docx":
                source_docx_files.append(rel)

    dir_str = str(orig_project_dir)
    is_academic_dir = bool(ACADEMIC_BRIEF_RE.search(brief_text))
    is_doc_task = is_academic_dir or (bool(source_docs) and bool(DOC_WORK_RE.search(brief_text)))

    seen_codes: set[str] = set()
    course_codes: list[str] = []
    for m in COURSE_CODE_RE.finditer(f"{dir_str}\n{brief_text[:2000]}"):
        code = m.group(1).upper()
        if code not in seen_codes:
            seen_codes.add(code)
            course_codes.append(code)

    return {
        "is_doc_task": is_doc_task,
        "is_academic_dir": is_academic_dir,
        "source_docs": source_docs,
        "source_docx_files": source_docx_files,
        "course_codes": course_codes,
    }


def collect_project_rules(orig_project_dir: Path) -> list[tuple[str, str]]:
    """Collect up to 2 nearest GEMINI.md / AGENTS.md files without walking above ~/Documents."""
    docs_root = (Path.home() / "Documents").resolve()
    start = orig_project_dir.resolve()
    if _is_private_path(start):
        return []

    in_documents = False
    try:
        start.relative_to(docs_root)
        in_documents = True
    except ValueError:
        in_documents = False

    candidates_dirs: list[Path] = []
    cur = start
    if in_documents:
        while True:
            candidates_dirs.append(cur)
            if cur == docs_root or cur.parent == cur:
                break
            cur = cur.parent
    else:
        candidates_dirs.append(cur)
        if cur.parent != cur and cur.parent != Path.home():
            candidates_dirs.append(cur.parent)

    collected: list[tuple[str, str]] = []
    seen_paths: set[str] = set()
    for d in candidates_dirs:
        if _is_private_path(d):
            continue
        for name in ("GEMINI.md", "AGENTS.md"):
            fp = d / name
            if not fp.is_file() or fp.is_symlink():
                continue
            rp = str(fp.resolve())
            if rp in seen_paths:
                continue
            try:
                content = fp.read_text(encoding="utf-8", errors="replace").strip()
            except OSError:
                continue
            if not content:
                continue
            seen_paths.add(rp)
            collected.append((str(fp), _truncate_text(content, 2500)))
            if len(collected) >= 2:
                return collected
    return collected


def bundle_academic_kit(task_dir: Path, course_codes: list[str]) -> dict:
    """Copy configured non-sensitive kit files into task_dir/_kit so Gemini.app can access them."""
    kit_dir = task_dir / "_kit"
    kit_files: list[str] = []
    template_files: list[str] = []
    signature_files: list[str] = []
    profile_text = ""
    course_rules: list[tuple[str, str]] = []
    copied_names: set[str] = set()

    def _copy_file(src: Path, dst_name: str) -> bool:
        if dst_name in copied_names:
            return False
        if _is_private_path(src) or src.is_symlink() or not src.is_file():
            return False
        try:
            kit_dir.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, kit_dir / dst_name)
            copied_names.add(dst_name)
            kit_files.append(dst_name)
            return True
        except OSError:
            return False

    builder_env = os.environ.get("GEMINI_APP_DOCX_BUILDER", "").strip()
    if builder_env:
        _copy_file(Path(builder_env).expanduser(), "docx_builder.py")

    kit_root_raw = os.environ.get("GEMINI_APP_KIT_DIR", "").strip() or DEFAULT_KIT_DIR
    kit_root = Path(kit_root_raw).expanduser()
    if kit_root.is_dir() and not _is_private_path(kit_root):
        profile_path = kit_root / "profile.yaml"
        if _copy_file(profile_path, "profile.yaml"):
            try:
                profile_text = _truncate_text(
                    profile_path.read_text(encoding="utf-8", errors="replace").strip(), 1200
                )
            except OSError:
                profile_text = ""

        for search_dir in (kit_root, kit_root / "cover_templates"):
            if search_dir.is_dir() and not search_dir.is_symlink() and not _is_private_path(search_dir):
                for entry in sorted(search_dir.glob("*.docx")):
                    if _copy_file(entry, entry.name):
                        template_files.append(entry.name)

        for search_dir in (kit_root, kit_root / "signature"):
            if search_dir.is_dir() and not search_dir.is_symlink() and not _is_private_path(search_dir):
                for entry in sorted(search_dir.glob("*.png")):
                    if _copy_file(entry, entry.name):
                        signature_files.append(entry.name)

        code_set = {c.lower() for c in course_codes}
        course_rules_dir = kit_root / "course_rules"
        if code_set and course_rules_dir.is_dir() and not course_rules_dir.is_symlink() and not _is_private_path(course_rules_dir):
            for entry in sorted(course_rules_dir.glob("*.md")):
                if entry.name.lower() == "readme.md":
                    continue
                if entry.stem.lower() in code_set and _copy_file(entry, entry.name):
                    try:
                        text = _truncate_text(
                            entry.read_text(encoding="utf-8", errors="replace").strip(), 2000
                        )
                        course_rules.append((entry.name, text))
                    except OSError:
                        continue

    return {
        "kit_files": kit_files,
        "template_files": template_files,
        "signature_files": signature_files,
        "profile_text": profile_text,
        "course_rules": course_rules,
    }


def enrich_brief(raw_brief: str, orig_project_dir: Path, task_dir: Path, project_dir: Path) -> tuple[str, dict]:
    """Inject project rules, universal engineering rules, and (for doc tasks) bundled kit + fidelity red lines."""
    if os.environ.get("GEMINI_APP_NO_CONTEXT_INJECT") == "1" or INJECTED_MARKER in raw_brief:
        return raw_brief, {
            "injected": False,
            "is_doc_task": False,
            "kit_bundled": False,
            "project_rules_count": 0,
            "source_docs_count": 0,
        }

    kind = detect_task_kind(orig_project_dir, raw_brief)
    project_rules = collect_project_rules(orig_project_dir)
    kit_info: dict = {
        "kit_files": [],
        "template_files": [],
        "signature_files": [],
        "profile_text": "",
        "course_rules": [],
    }
    kit_bundled = False
    kit_rel = f".gemini-task/{task_dir.name}/_kit"

    if kind["is_doc_task"]:
        kit_info = bundle_academic_kit(task_dir, kind["course_codes"])
        kit_bundled = bool(kit_info["kit_files"])

    has_builder = "docx_builder.py" in kit_info["kit_files"]
    parts: list[str] = [INJECTED_MARKER]

    if kind["is_doc_task"]:
        source_docs_line = (
            "；".join(f"`{s}`" for s in kind["source_docs"][:15])
            if kind["source_docs"]
            else "（当前目录未扫到现成 `.docx`/`.pdf`/`.pptx`/`.xlsx`，请仍检查子目录）"
        )
        builder_fill_hint = (
            f"并用 `python3 {kit_rel}/docx_builder.py fill-template` 原位填写（先运行 `python3 {kit_rel}/docx_builder.py inspect \"<源文件>\" --non-empty` 查看结构）"
            if has_builder
            else "并在副本中原位填写"
        )
        builder_create_hint = (
            f"新建 `.docx` 优先使用 `{kit_rel}/docx_builder.py create`（通过 stdin 传 Markdown/JSON），"
            if has_builder
            else "新建 `.docx` 时，"
        )
        redline_lines = [
            "## 【硬性红线 · 文档与作业保真规范（动笔前必读）】",
            f"1. **先读清全部题目与要求**：动笔前必须完整阅读目录内原始题目/要求/模板文件：{source_docs_line}。逐条落实格式（字体、字号、行距、页边距、对齐缩进、引用格式）、字数上下限、语言和段落结构，并在 `result.md` 附「题目要求核对表」。",
            "2. **严禁自编封面页、学术诚信声明页、评分页/量规页**：",
            f"   - 目录中有原始可编辑 `.docx`/`.pptx`/`.xlsx` 源文件时：**绝对不改原文件，绝对不重建文档**；必须复制原文件到新文件名，{builder_fill_hint}，100% 保留原有文字、表格结构、单元格底纹颜色（`w:shd`）、边框、字体与分页。",
        ]
        if kit_info["template_files"]:
            tpl_list = "、".join(f"`{kit_rel}/{fn}`" for fn in kit_info["template_files"])
            sig_note = ""
            if kit_info["signature_files"]:
                sig_list = "、".join(f"`{kit_rel}/{fn}`" for fn in kit_info["signature_files"])
                sig_note = f"，如需签名可使用 {sig_list}"
            redline_lines.append(
                f"   - 未提供模板但明确要求标准封面时：请复制已同步的模板 {tpl_list} 原位填写{sig_note}，绝不手绘。"
            )
        redline_lines.extend(
            [
                "   - 未提供也未要求封面/声明/评分页时：**只交付正文，严禁擅自加封面、声明页或评分页**。",
                f"3. **{builder_create_hint}保持自然朴素黑白文档风**（黑字白底、素色细框，避免花哨色块与模板腔）；**严禁在工作目录遗留一次性 `.py` 临时脚本**。",
                "4. 缺失真实数据或个人经历时不得编造，在草稿标 `[待补]` 并在 `result.md` 说明缺口；正文禁出现助手口吻（如“以下按评分标准作答”）。",
                "5. 交付前必检：原文件未改动、新 `.docx` 结构有效、无 `TODO/TBD/FIXME/[insert` 占位符、无残留 `.py` 临时脚本。",
            ]
        )
        parts.append("\n".join(redline_lines))

    parts.append(f"## 任务需求\n\n{raw_brief.strip()}")

    ctx_lines: list[str] = [
        "## 【自动继承的上下文与执行规范】",
        "- 通用工程规范：先读已有代码/文档再动手；改代码必须运行实测命令并自修报错至通过；不编造数据、日志或引用；`result.md` 控制在 ≤80 行，写清改动文件、实测输出、未尽项，末行单独写 `DONE`。",
    ]

    if project_rules:
        ctx_lines.append("")
        ctx_lines.append("### 项目规则（自动继承自 `GEMINI.md` / `AGENTS.md`）")
        for rpath, rtext in project_rules:
            ctx_lines.append(f"#### 来源：`{rpath}`\n{rtext}")

    if kind["is_doc_task"]:
        ctx_lines.append("")
        ctx_lines.append(f"### 文档工具包（已同步至 `{kit_rel}/`）")
        if kit_info["kit_files"]:
            ctx_lines.append("- 可用文件：" + "、".join(f"`{kit_rel}/{fn}`" for fn in kit_info["kit_files"]))
        else:
            ctx_lines.append("- 未检测到本地工具包缓存，请仅依赖项目目录内源文件与保守黑白排版。")
        if kit_info["profile_text"]:
            ctx_lines.append(f"\n#### 配置文件（`profile.yaml`）\n```yaml\n{kit_info['profile_text']}\n```")
        for cname, ctext in kit_info["course_rules"]:
            ctx_lines.append(f"\n#### 领域/课程规则（`{cname}`）\n{ctext}")

    parts.append("\n".join(ctx_lines))
    enriched = "\n\n".join(parts).strip() + "\n"

    return enriched, {
        "injected": True,
        "is_doc_task": kind["is_doc_task"],
        "kit_bundled": kit_bundled,
        "project_rules_count": len(project_rules),
        "source_docs_count": len(kind["source_docs"]),
    }


def _count_colored_docx_shd(docx_path: Path) -> int:
    """Count non-neutral colored <w:shd w:fill='...'> elements in word/document.xml."""
    try:
        with zipfile.ZipFile(docx_path, "r") as zf:
            if "word/document.xml" not in zf.namelist():
                return 0
            xml_bytes = zf.read("word/document.xml")
        root = ET.fromstring(xml_bytes)
    except Exception:
        return 0
    count = 0
    for elem in root.iter(f"{W_NS}shd"):
        fill = str(elem.attrib.get(f"{W_NS}fill") or elem.attrib.get("fill") or "").strip().lower()
        if fill not in IGNORED_SHD_FILLS:
            count += 1
    return count


def _extract_docx_text(docx_path: Path) -> tuple[bool, str]:
    """Validate Zip/XML integrity of a .docx and return extracted plain text from word/document.xml."""
    try:
        with zipfile.ZipFile(docx_path, "r") as zf:
            if "word/document.xml" not in zf.namelist():
                return False, ""
            xml_bytes = zf.read("word/document.xml")
        root = ET.fromstring(xml_bytes)
    except Exception:
        return False, ""
    chunks = [t.text for t in root.iter(f"{W_NS}t") if t.text]
    return True, " ".join(chunks)


def snapshot_doc_baseline(project_dir: Path) -> dict:
    """Record SHA-256 hashes of existing Office files, colored shading counts, and existing .py files."""
    docx_hashes: dict[str, str] = {}
    docx_shaded_tables: dict[str, int] = {}
    py_files: list[str] = []

    for fp, rel in _walk_limited(project_dir, max_depth=3):
        ext = fp.suffix.lower()
        if ext in HASH_EXTS:
            try:
                docx_hashes[rel] = _sha256_file(fp)
            except OSError:
                continue
            if ext == ".docx":
                docx_shaded_tables[rel] = _count_colored_docx_shd(fp)
        elif ext == ".py":
            py_files.append(rel)

    return {
        "docx_hashes": docx_hashes,
        "docx_shaded_tables": docx_shaded_tables,
        "py_files": sorted(py_files),
    }


def check_doc_deliverables(project_dir: Path, baseline: dict, brief_text: str = "", result_text: str = "") -> list[str]:
    """Verify source files are untouched, new .docx files are valid/clean/colored properly, and no temp .py remains."""
    issues: list[str] = []
    old_hashes: dict[str, str] = baseline.get("docx_hashes") or {}
    old_shaded: dict[str, int] = baseline.get("docx_shaded_tables") or {}
    old_py: set[str] = set(baseline.get("py_files") or [])

    # 1. Source integrity check
    for rel, expected_hash in old_hashes.items():
        fp = project_dir / rel
        if not fp.is_file():
            issues.append(f"原源文件 `{rel}` 已缺失或被移动；请恢复原文件不动，另存新文件名交付。")
            continue
        try:
            cur_hash = _sha256_file(fp)
        except OSError as exc:
            issues.append(f"无法校验原源文件 `{rel}`：{exc}")
            continue
        if cur_hash != expected_hash:
            issues.append(
                f"原源文件 `{rel}` 被直接修改了（SHA-256 变化）；必须恢复原文件，复制副本后原位填写交付。"
            )

    has_colored_source = any(int(v) >= 2 for v in old_shaded.values())
    new_docx_paths: list[tuple[str, Path]] = []
    new_py_paths: list[str] = []

    for fp, rel in _walk_limited(project_dir, max_depth=3):
        ext = fp.suffix.lower()
        if ext == ".docx" and rel not in old_hashes:
            new_docx_paths.append((rel, fp))
        elif ext == ".py" and rel not in old_py:
            new_py_paths.append(rel)

    # 2. New .docx checks
    for rel, fp in new_docx_paths:
        valid_xml, text = _extract_docx_text(fp)
        if not valid_xml:
            issues.append(f"新建文档 `{rel}` 不是合法有效的 OOXML `.docx`（无法解析 `word/document.xml`）。")
            continue
        m = PLACEHOLDER_RE.search(text)
        if m:
            issues.append(f"新建文档 `{rel}` 仍残留占位符 `{m.group(0)}`，请补全或清理。")
        if has_colored_source and _count_colored_docx_shd(fp) == 0 and FRONTMATTER_TEXT_RE.search(text):
            issues.append(
                f"新建文档 `{rel}` 含封面/声明/评分页内容但丢失了原模板的彩色表格底纹（`w:shd` 变为 0）；"
                "严禁自绘或重建模板页，请直接复制原 `.docx` 模板并原位填写。"
            )

    # 3. Leftover temporary .py scripts check
    if new_docx_paths and new_py_paths:
        shown = "、".join(f"`{p}`" for p in new_py_paths[:5])
        issues.append(f"检测到工作目录残留临时 Python 脚本（{shown}）；请清理这些残留 `.py` 文件。")

    return issues
