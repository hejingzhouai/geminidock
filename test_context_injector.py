#!/usr/bin/env python3
"""Unit tests for context_injector.py (offline, stdlib-only, isolated via tempfile)."""

from __future__ import annotations

import os
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

import context_injector


def _make_minimal_docx(path: Path, body_xml: str) -> None:
    """Create a minimal valid OOXML .docx file with the given <w:body> inner XML."""
    doc_xml = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
        f"<w:body>{body_xml}</w:body>"
        "</w:document>"
    )
    path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("word/document.xml", doc_xml)


class TestContextInjector(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.project_dir = self.root / "project_cs101"
        self.project_dir.mkdir(parents=True, exist_ok=True)
        self.task_dir = self.project_dir / ".gemini-task" / "20270101-000000"
        self.task_dir.mkdir(parents=True, exist_ok=True)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_doc_task_kit_bundling_and_redlines(self) -> None:
        kit_dir = self.root / "kit"
        (kit_dir / "cover_templates").mkdir(parents=True)
        (kit_dir / "signature").mkdir(parents=True)
        (kit_dir / "course_rules").mkdir(parents=True)
        (kit_dir / "profile.yaml").write_text("name: Sample Student\nid: S12345\n", encoding="utf-8")
        _make_minimal_docx(kit_dir / "cover_templates" / "Standard_Cover.docx", "<w:p><w:r><w:t>Cover</w:t></w:r></w:p>")
        (kit_dir / "signature" / "sig.png").write_bytes(b"\x89PNG\r\n\x1a\n")
        (kit_dir / "course_rules" / "CS101.md").write_text("Use IEEE citation style.\n", encoding="utf-8")
        (kit_dir / "course_rules" / "README.md").write_text("Should not be bundled.\n", encoding="utf-8")

        builder_path = self.root / "tools" / "docx_builder.py"
        builder_path.parent.mkdir(parents=True)
        builder_path.write_text("#!/usr/bin/env python3\nprint('ok')\n", encoding="utf-8")

        _make_minimal_docx(
            self.project_dir / "CS101_Prompt.docx",
            "<w:p><w:r><w:t>Assignment prompt</w:t></w:r></w:p>",
        )

        env = {
            "GEMINI_APP_KIT_DIR": str(kit_dir),
            "GEMINI_APP_DOCX_BUILDER": str(builder_path),
            "GEMINI_APP_NO_CONTEXT_INJECT": "",
        }
        with mock.patch.dict(os.environ, env, clear=False):
            enriched, meta = context_injector.enrich_brief(
                "Please complete the CS101 assignment report based on the template.",
                self.project_dir,
                self.task_dir,
                self.project_dir,
            )

        self.assertTrue(meta["injected"])
        self.assertTrue(meta["is_doc_task"])
        self.assertTrue(meta["kit_bundled"])
        self.assertEqual(meta["source_docs_count"], 1)

        bundled_dir = self.task_dir / "_kit"
        self.assertTrue((bundled_dir / "docx_builder.py").is_file())
        self.assertTrue((bundled_dir / "profile.yaml").is_file())
        self.assertTrue((bundled_dir / "Standard_Cover.docx").is_file())
        self.assertTrue((bundled_dir / "sig.png").is_file())
        self.assertTrue((bundled_dir / "CS101.md").is_file())
        self.assertFalse((bundled_dir / "README.md").exists())

        self.assertIn(context_injector.INJECTED_MARKER, enriched)
        self.assertIn("硬性红线", enriched)
        self.assertIn("Sample Student", enriched)
        self.assertIn("Use IEEE citation style.", enriched)
        self.assertIn("Standard_Cover.docx", enriched)
        self.assertIn("sig.png", enriched)

    def test_idempotency_marker_skips_reinjection(self) -> None:
        env = {"GEMINI_APP_KIT_DIR": str(self.root / "nonexistent"), "GEMINI_APP_NO_CONTEXT_INJECT": ""}
        with mock.patch.dict(os.environ, env, clear=False):
            first, meta1 = context_injector.enrich_brief(
                "Fix the login bug in app.py.",
                self.project_dir,
                self.task_dir,
                self.project_dir,
            )
            second, meta2 = context_injector.enrich_brief(
                first,
                self.project_dir,
                self.task_dir,
                self.project_dir,
            )

        self.assertTrue(meta1["injected"])
        self.assertFalse(meta2["injected"])
        self.assertEqual(first, second)

    def test_opt_out_env_var(self) -> None:
        raw = "Write a short assignment report."
        with mock.patch.dict(os.environ, {"GEMINI_APP_NO_CONTEXT_INJECT": "1"}, clear=False):
            enriched, meta = context_injector.enrich_brief(
                raw,
                self.project_dir,
                self.task_dir,
                self.project_dir,
            )
        self.assertEqual(enriched, raw)
        self.assertFalse(meta["injected"])
        self.assertFalse(meta["is_doc_task"])

    def test_project_gemini_md_inheritance_and_private_dir_skip(self) -> None:
        (self.project_dir / "GEMINI.md").write_text("Always run pytest before finishing.\n", encoding="utf-8")
        env = {"GEMINI_APP_KIT_DIR": str(self.root / "missing"), "GEMINI_APP_NO_CONTEXT_INJECT": ""}
        with mock.patch.dict(os.environ, env, clear=False):
            enriched, meta = context_injector.enrich_brief(
                "Refactor parser module.",
                self.project_dir,
                self.task_dir,
                self.project_dir,
            )
        self.assertTrue(meta["injected"])
        self.assertEqual(meta["project_rules_count"], 1)
        self.assertIn("Always run pytest before finishing.", enriched)

        # Private dir configured via GEMINI_APP_PRIVATE_DIRS should be skipped
        private_proj = self.root / "secret_vault"
        private_proj.mkdir()
        (private_proj / "GEMINI.md").write_text("Top secret rule.\n", encoding="utf-8")
        with mock.patch.dict(os.environ, {"GEMINI_APP_PRIVATE_DIRS": "secret_vault"}, clear=False):
            rules = context_injector.collect_project_rules(private_proj)
        self.assertEqual(rules, [])

    def test_check_doc_deliverables_source_modified(self) -> None:
        src = self.project_dir / "Template.docx"
        _make_minimal_docx(src, "<w:p><w:r><w:t>Original</w:t></w:r></w:p>")
        baseline = context_injector.snapshot_doc_baseline(self.project_dir)

        _make_minimal_docx(src, "<w:p><w:r><w:t>Mutated</w:t></w:r></w:p>")
        issues = context_injector.check_doc_deliverables(self.project_dir, baseline)
        self.assertTrue(any("SHA-256" in i for i in issues), f"Expected SHA-256 issue, got: {issues}")

    def test_check_doc_deliverables_lost_shading(self) -> None:
        colored_body = (
            '<w:tbl><w:tr>'
            '<w:tc><w:tcPr><w:shd w:val="clear" w:fill="4472C4"/></w:tcPr><w:p><w:r><w:t>Rubric</w:t></w:r></w:p></w:tc>'
            '<w:tc><w:tcPr><w:shd w:val="clear" w:fill="D9E1F2"/></w:tcPr><w:p><w:r><w:t>Marks</w:t></w:r></w:p></w:tc>'
            "</w:tr></w:tbl>"
        )
        _make_minimal_docx(self.project_dir / "Template.docx", colored_body)
        baseline = context_injector.snapshot_doc_baseline(self.project_dir)

        # New docx has rubric/declaration keywords but 0 colored w:shd
        _make_minimal_docx(
            self.project_dir / "Submission.docx",
            "<w:p><w:r><w:t>Grading Rubric and Student ID Declaration</w:t></w:r></w:p>",
        )
        issues = context_injector.check_doc_deliverables(self.project_dir, baseline)
        self.assertTrue(any("w:shd" in i for i in issues), f"Expected w:shd issue, got: {issues}")

    def test_check_doc_deliverables_leftover_py(self) -> None:
        _make_minimal_docx(self.project_dir / "Template.docx", "<w:p><w:r><w:t>Original</w:t></w:r></w:p>")
        baseline = context_injector.snapshot_doc_baseline(self.project_dir)

        _make_minimal_docx(self.project_dir / "Submission.docx", "<w:p><w:r><w:t>Completed essay</w:t></w:r></w:p>")
        (self.project_dir / "gen_doc.py").write_text("print('temp')\n", encoding="utf-8")
        issues = context_injector.check_doc_deliverables(self.project_dir, baseline)
        self.assertTrue(any("gen_doc.py" in i for i in issues), f"Expected leftover .py issue, got: {issues}")

    def test_check_doc_deliverables_placeholder_text(self) -> None:
        _make_minimal_docx(self.project_dir / "Template.docx", "<w:p><w:r><w:t>Original</w:t></w:r></w:p>")
        baseline = context_injector.snapshot_doc_baseline(self.project_dir)

        _make_minimal_docx(
            self.project_dir / "Submission.docx",
            "<w:p><w:r><w:t>Section 2: TODO add real analysis</w:t></w:r></w:p>",
        )
        issues = context_injector.check_doc_deliverables(self.project_dir, baseline)
        self.assertTrue(any("占位符" in i for i in issues), f"Expected placeholder issue, got: {issues}")

    def test_check_doc_deliverables_clean_copy_passes(self) -> None:
        colored_body = (
            '<w:tbl><w:tr>'
            '<w:tc><w:tcPr><w:shd w:val="clear" w:fill="4472C4"/></w:tcPr><w:p><w:r><w:t>Rubric</w:t></w:r></w:p></w:tc>'
            '<w:tc><w:tcPr><w:shd w:val="clear" w:fill="D9E1F2"/></w:tcPr><w:p><w:r><w:t>Marks</w:t></w:r></w:p></w:tc>'
            "</w:tr></w:tbl>"
        )
        _make_minimal_docx(self.project_dir / "Template.docx", colored_body)
        baseline = context_injector.snapshot_doc_baseline(self.project_dir)

        _make_minimal_docx(
            self.project_dir / "Submission.docx",
            colored_body + "<w:p><w:r><w:t>Final completed answer without placeholders.</w:t></w:r></w:p>",
        )
        issues = context_injector.check_doc_deliverables(self.project_dir, baseline)
        self.assertEqual(issues, [])


if __name__ == "__main__":
    unittest.main()
