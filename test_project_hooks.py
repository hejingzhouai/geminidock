#!/usr/bin/env python3
"""Unit tests for project_hooks.py."""

import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import project_hooks


class ProjectHooksTest(unittest.TestCase):
    def test_redact_secrets(self) -> None:
        fake_sk = "sk-" + "1234567890abcdefghijklmnop"
        fake_google = "AIza" + "SyA12345678901234567890123456789012"
        fake_gh = "ghp_" + "1234567890123456789012345678901234"
        raw = (
            f"api_key = {fake_sk}\n"
            f"google = {fake_google}\n"
            f"gh = {fake_gh}\n"
            "normal text stays intact"
        )
        redacted, count = project_hooks.redact_secrets(raw)
        self.assertEqual(count, 3)
        self.assertNotIn(fake_sk, redacted)
        self.assertNotIn(fake_google, redacted)
        self.assertNotIn(fake_gh, redacted)
        self.assertIn("[REDACTED_SECRET]", redacted)
        self.assertIn("normal text stays intact", redacted)

    def test_resolve_memory_paths_project_and_override(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.dict(os.environ, {"GEMINI_APP_MEMORY_ROOT": tmp}):
                mem, journal = project_hooks.resolve_memory_paths(project="my-app")
                self.assertEqual(mem, Path(tmp) / "my-app" / "memory.md")
                self.assertEqual(journal, Path(tmp) / "my-app" / "journal.md")

                custom = Path(tmp) / "custom" / "notes.md"
                mem2, journal2 = project_hooks.resolve_memory_paths(project="ignored", memory_file=str(custom))
                self.assertEqual(mem2, custom.resolve())
                self.assertEqual(journal2, custom.resolve().parent / "journal.md")

    def test_prepare_brief_injects_memory_and_redacts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mem_path = Path(tmp) / "memory.md"
            mem_path.write_text("# 项目背景\n使用 Python 3.12", encoding="utf-8")
            fake_tok = "sk-" + "abcdef1234567890abcdef1234"
            brief = f"请修复 bug，token={fake_tok}"

            out, meta = project_hooks.prepare_brief_text(
                brief,
                memory_path=mem_path,
                inject_memory=True,
                redact=True,
            )
            self.assertTrue(meta["memory_injected"])
            self.assertEqual(meta["secret_redactions"], 1)
            self.assertIn("使用 Python 3.12", out)
            self.assertIn("[REDACTED_SECRET]", out)
            self.assertNotIn(fake_tok, out)

            out_no_mem, meta_no_mem = project_hooks.prepare_brief_text(
                brief,
                memory_path=mem_path,
                inject_memory=False,
                redact=True,
            )
            self.assertFalse(meta_no_mem["memory_injected"])
            self.assertNotIn("使用 Python 3.12", out_no_mem)

    def test_append_journal_entry_redacts_and_appends(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            journal = Path(tmp) / "proj" / "journal.md"
            fake_key = "sk-" + "1234567890abcdefghijklmnop"
            ok = project_hooks.append_journal_entry(
                journal,
                task_id="20261229-120000",
                conv_id="conv-1",
                project_dir=Path("/tmp/demo"),
                brief_text=f"check key {fake_key}",
                result_text="all good\nDONE",
                redact=True,
            )
            self.assertTrue(ok)
            content = journal.read_text(encoding="utf-8")
            self.assertIn("20261229-120000", content)
            self.assertIn("conv-1", content)
            self.assertIn("[REDACTED_SECRET]", content)
            self.assertNotIn(fake_key, content)

    def test_archive_and_cleanup_task_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            proj = Path(tmp) / "repo"
            task_root = proj / ".gemini-task"
            task_dir = task_root / "20261229-120000"
            task_dir.mkdir(parents=True)
            (task_dir / "brief.md").write_text("brief", encoding="utf-8")
            result_path = task_dir / "result.md"
            result_path.write_text("ok\nDONE\n", encoding="utf-8")
            archive_root = Path(tmp) / "state" / "archive"

            archived = project_hooks.archive_and_cleanup_task_dir(
                task_dir,
                archive_root,
                "20261229-120000",
                result_path,
            )
            self.assertEqual(archived, archive_root / "20261229-120000" / "result.md")
            self.assertTrue(archived.is_file())
            self.assertIn("DONE", archived.read_text(encoding="utf-8"))
            self.assertFalse(task_dir.exists())
            self.assertFalse(task_root.exists())


if __name__ == "__main__":
    unittest.main()
