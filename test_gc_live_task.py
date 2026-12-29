#!/usr/bin/env python3
"""
gemini-app-run GC live_task 判定与清理回归单元测试（Block B4）。
全程使用 tempfile.TemporaryDirectory() 隔离 STATE_DIR / TASKS_DIR / POOL_FILE / GEMINI_APP_RUN_TASKS_BASE_DIR，
绝不触碰宿主机真实的 /tmp/gemini-app-run-state 或 ~/.gemini/tasks，也不调用真实 Gemini.app。
"""

from __future__ import annotations

import argparse
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

WORK_DIR = Path(__file__).resolve().parent
CLI_BIN = WORK_DIR / "gemini-app-run"

EXPECTED_ACTIVE_STATUSES = {"queued", "dispatching", "running", "starting", "waiting_slot"}
EXPECTED_TERMINAL_STATUSES = {"done", "failed", "abandoned", "cancelled", "exited", "partial", "timeout"}


class TestGcLiveTask(unittest.TestCase):
    """覆盖 live_task 白名单、OS PID 复用防护、终态放行、死进程/宽限期、池交叉核对及自动 GC 孤儿收集。"""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="gapp-gc-live-test-")
        self.root = Path(self.tmp.name).resolve()
        self.state_dir = self.root / "state"
        self.tasks_base_dir = self.root / "gemini_tasks"
        self.mount_dir = self.root / "mount_a"
        self.mount_dir.mkdir(parents=True, exist_ok=True)

        self._saved_env = {}
        env_overrides = {
            "GEMINI_APP_RUN_STATE_DIR": str(self.state_dir),
            "GEMINI_APP_RUN_TASKS_BASE_DIR": str(self.tasks_base_dir),
            "GEMINI_APP_RUN_RESERVE_SEC": "0",
            "GEMINI_APP_RUN_HID_IDLE_SEC": "0",
            "GEMINI_APP_RUN_AUTO_GC_FRESH_GRACE_SEC": "120",
        }
        for k, v in env_overrides.items():
            self._saved_env[k] = os.environ.get(k)
            os.environ[k] = v

        self.mod = self._load_cli_module(self.state_dir)

    def tearDown(self):
        for k, old_v in self._saved_env.items():
            if old_v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = old_v
        self.tmp.cleanup()

    @staticmethod
    def _load_cli_module(state_dir: Path):
        mod_name = f"gemini_app_run_gc_test_{id(state_dir)}"
        loader = importlib.machinery.SourceFileLoader(mod_name, str(CLI_BIN))
        spec = importlib.util.spec_from_loader(mod_name, loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)
        mod.STATE_DIR = state_dir
        mod.TASKS_DIR = state_dir / "tasks"
        mod.TASK_ID_LOCK_FILE = state_dir / "task_id.lock"
        mod.TASK_ID_REGISTRY_DIR = state_dir / "task_ids"
        mod.LOCK_FILE = state_dir / "dispatch.lock"
        mod.LOCK_QUEUE_DIR = state_dir / "lock_queue"
        mod.SLOT_QUEUE_DIR = state_dir / "slot_queue"
        mod.LOCK_HOLD_LOG_FILE = state_dir / "lock_hold.jsonl"
        mod.HELPER_METRICS_FILE = state_dir / "helper_metrics.jsonl"
        mod.APP_HEALTH_STATE_FILE = state_dir / "app_health.json"
        mod.POOL_FILE = state_dir / "conv_pool.json"
        mod.ensure_state_dirs()
        return mod

    def _write_task(
        self,
        filename: str,
        *,
        task_id: str,
        conv_id: str,
        status=...,
        pid: int = 0,
        mtime: float | None = None,
        extra: dict | None = None,
    ) -> Path:
        payload = {
            "task_id": task_id,
            "conv_id": conv_id,
            "pid": pid,
            "mount_dir": str(self.mount_dir),
            "dir": str(self.mount_dir),
            "started_ts": time.time() - 30.0,
        }
        if status is not ...:
            payload["status"] = status
        if extra:
            payload.update(extra)
        path = self.mod.TASKS_DIR / filename
        path.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        if mtime is not None:
            os.utime(path, (mtime, mtime))
        return path

    def _write_pool(self, conversations: dict) -> Path:
        self.mod.POOL_FILE.write_text(
            json.dumps({"conversations": conversations}, ensure_ascii=False, indent=2),
            encoding="utf-8",
        )
        return self.mod.POOL_FILE

    def _make_backup_dir(self, short_cid: str, user_alias: str = "user1") -> Path:
        bdir = self.tasks_base_dir / "users" / user_alias / short_cid / "backup"
        bdir.mkdir(parents=True, exist_ok=True)
        (bdir / "dummy.txt").write_text("backup-fixture", encoding="utf-8")
        return bdir

    def _run_gc_convs_dry_run(self, sidebar_convs: list[dict], keep: int = 0) -> tuple[int, dict]:
        args = argparse.Namespace(keep=keep, dry_run=True, json=True)
        buf = io.StringIO()
        with mock.patch.object(
            self.mod,
            "run_helper_json",
            return_value=(0, {"ok": True, "gemini_running": True, "conversations": sidebar_convs}),
        ):
            with contextlib.redirect_stdout(buf):
                rc = self.mod.cmd_gc_convs(args)
        return rc, json.loads(buf.getvalue())

    def _run_gc_backups_dry_run(self, status_by_cid: dict[str, dict] | None = None) -> tuple[int, dict]:
        args = argparse.Namespace(dry_run=True, json=True)
        buf = io.StringIO()

        def fake_status(full_cid: str, *, allow_tool: bool = False):
            if status_by_cid and full_cid in status_by_cid:
                return True, status_by_cid[full_cid]
            return True, {"ok": True, "gemini_running": True, "conv_found": False}

        with mock.patch.object(self.mod, "try_check_conv_status_nonblocking", side_effect=fake_status):
            with contextlib.redirect_stdout(buf):
                rc = self.mod.cmd_gc_backups(args)
        return rc, json.loads(buf.getvalue())

    # ------------------------------------------------------------------
    # 场景 1：终态不挡清理（核心回归）
    # ------------------------------------------------------------------

    def test_terminal_statuses_not_live_in_collectors(self):
        """所有 7 种终态即使赋予存活 pid=os.getpid() 且 mtime 仅 1 秒前，也不应被判为 live_task。"""
        self.assertEqual(self.mod.TERMINAL_TASK_STATUSES, EXPECTED_TERMINAL_STATUSES)
        self.assertEqual(self.mod.ACTIVE_TASK_STATUSES, EXPECTED_ACTIVE_STATUSES)

        now = time.time()
        for idx, st_name in enumerate(sorted(EXPECTED_TERMINAL_STATUSES)):
            self._write_task(
                f"t-term-{idx}.json",
                task_id=f"t-term-{idx}",
                conv_id=f"sidebar.conversation.c_term_{st_name}",
                status=st_name,
                pid=os.getpid(),
                mtime=now - 1.0,
            )

        self.assertEqual(self.mod.collect_live_occupied_conv_ids(), set())
        self.assertEqual(self.mod._collect_non_terminal_or_fresh_task_conv_ids(), set())
        self.assertFalse(self.mod.has_other_live_tasks())

    def test_terminal_statuses_not_blocked_in_gc_convs_and_gc_backups(self):
        """终态任务（存活 PID + 刚更新）在 gc-convs --dry-run（超额与孤儿）与 gc-backups --dry-run 中均不标 live_task。"""
        now = time.time()
        sidebar = []
        pool_convs = {}
        expected_full_cids = set()

        for idx, st_name in enumerate(sorted(EXPECTED_TERMINAL_STATUSES)):
            short_cid = f"c_term_gc_{st_name}"
            full_cid = f"sidebar.conversation.{short_cid}"
            expected_full_cids.add(full_cid)
            self._write_task(
                f"t-term-gc-{idx}.json",
                task_id=f"t-term-gc-{idx}",
                conv_id=full_cid,
                status=st_name,
                pid=os.getpid(),
                mtime=now - 1.0,
            )
            sidebar.append({
                "conv_id": full_cid,
                "title": f"终态-{st_name}",
                "in_progress": False,
                "needs_attention": False,
            })
            self._make_backup_dir(short_cid)
            # 前 3 个放进池作为超额空闲，其余作为孤儿任务
            if idx < 3:
                pool_convs[full_cid] = {
                    "mount_dir": str(self.mount_dir),
                    "status": "idle",
                    "busy_pid": 0,
                    "task_id": "",
                    "turns": 1,
                    "last_used_ts": now - 100.0 - idx,
                    "last_done": True,
                    "last_outcome": "done",
                }
        self._write_pool(pool_convs)

        rc_convs, data_convs = self._run_gc_convs_dry_run(sidebar, keep=0)
        self.assertEqual(rc_convs, 0, data_convs)
        live_skipped_convs = [s for s in data_convs["skipped"] if s.get("reason") == "live_task"]
        self.assertEqual(live_skipped_convs, [], data_convs)
        planned_ids = {item["conv_id"] for item in data_convs["deleted"]}
        self.assertEqual(planned_ids, expected_full_cids, data_convs)

        # gc-backups --dry-run：池内为 idle（conv_found=True），孤儿为 not_found（conv_found=False）
        status_map = {}
        for full_cid in expected_full_cids:
            if full_cid in pool_convs:
                status_map[full_cid] = {
                    "ok": True,
                    "gemini_running": True,
                    "conv_found": True,
                    "in_progress": False,
                    "needs_attention": False,
                }
            else:
                status_map[full_cid] = {"ok": True, "gemini_running": True, "conv_found": False}
        rc_bk, data_bk = self._run_gc_backups_dry_run(status_map)
        self.assertEqual(rc_bk, 0, data_bk)
        live_skipped_bk = [s for s in data_bk["skipped"] if s.get("reason") == "live_task"]
        self.assertEqual(live_skipped_bk, [], data_bk)
        cleaned_ids = {item["conv_id"] for item in data_bk["cleaned"]}
        self.assertEqual(cleaned_ids, expected_full_cids, data_bk)

    def test_terminal_status_not_blocked_in_delete_conv_safely(self):
        """终态任务（存活 PID + 刚更新）调用 delete_conv_safely 不应被 live_task 拒绝。"""
        now = time.time()
        full_cid = "sidebar.conversation.c_term_del_01"
        self._write_task(
            "t-term-del.json",
            task_id="t-term-del",
            conv_id=full_cid,
            status="done",
            pid=os.getpid(),
            mtime=now - 1.0,
        )
        with (
            mock.patch.object(
                self.mod,
                "try_check_conv_status_nonblocking",
                return_value=(True, {
                    "ok": True,
                    "gemini_running": True,
                    "conv_found": True,
                    "in_progress": False,
                    "needs_attention": False,
                }),
            ),
            mock.patch.object(
                self.mod,
                "run_helper_json",
                return_value=(0, {"ok": True, "conv_id": full_cid, "conv_found": True, "deleted": True}),
            ) as mock_helper,
        ):
            res = self.mod.delete_conv_safely(full_cid, mount_dir=str(self.mount_dir), enqueue_if_deferred=False)
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["status"], "deleted", res)
        self.assertNotEqual(res.get("reason"), "live_task", res)
        mock_helper.assert_called_once_with(["delete-conv", "--conv-id", full_cid])

    # ------------------------------------------------------------------
    # 场景 2：running + 存活 runner 进程必须挡清理（保护现网在跑任务）
    # ------------------------------------------------------------------

    def test_active_running_queued_dispatching_live_runner_blocks_collectors(self):
        """running / queued / dispatching + 存活 runner 进程必须命中全部活任务收集器。"""
        active_cases = ("running", "queued", "dispatching")
        expected_shorts = set()
        for st_name in active_cases:
            short_cid = f"c_active_{st_name}"
            expected_shorts.add(short_cid)
            self._write_task(
                f"t-active-{st_name}.json",
                task_id=f"t-active-{st_name}",
                conv_id=f"sidebar.conversation.{short_cid}",
                status=st_name,
                pid=os.getpid(),
            )

        self.assertEqual(self.mod.collect_live_occupied_conv_ids(), expected_shorts)
        self.assertEqual(self.mod._collect_non_terminal_or_fresh_task_conv_ids(), expected_shorts)
        self.assertTrue(self.mod.has_other_live_tasks())

    def test_active_live_runner_blocks_gc_convs_gc_backups_and_delete(self):
        """running / queued / dispatching + 存活 runner 进程在 gc-convs、gc-backups、delete_conv_safely 中均须标 live_task 跳过。"""
        active_cases = ("running", "queued", "dispatching")
        sidebar = []
        expected_full_cids = set()
        for st_name in active_cases:
            short_cid = f"c_live_blk_{st_name}"
            full_cid = f"sidebar.conversation.{short_cid}"
            expected_full_cids.add(full_cid)
            self._write_task(
                f"t-live-blk-{st_name}.json",
                task_id=f"t-live-blk-{st_name}",
                conv_id=full_cid,
                status=st_name,
                pid=os.getpid(),
            )
            sidebar.append({
                "conv_id": full_cid,
                "title": f"在跑-{st_name}",
                "in_progress": False,
                "needs_attention": False,
            })
            self._make_backup_dir(short_cid)

        rc_convs, data_convs = self._run_gc_convs_dry_run(sidebar, keep=0)
        self.assertEqual(rc_convs, 0, data_convs)
        self.assertEqual(data_convs["deleted"], [], data_convs)
        skipped_convs = {s["conv_id"]: s["reason"] for s in data_convs["skipped"]}
        for full_cid in expected_full_cids:
            self.assertEqual(skipped_convs.get(full_cid), "live_task", data_convs)

        rc_bk, data_bk = self._run_gc_backups_dry_run()
        self.assertEqual(rc_bk, 0, data_bk)
        self.assertEqual(data_bk["cleaned"], [], data_bk)
        skipped_bk = {s["conv_id"]: s["reason"] for s in data_bk["skipped"]}
        for full_cid in expected_full_cids:
            self.assertEqual(skipped_bk.get(full_cid), "live_task", data_bk)

        for full_cid in expected_full_cids:
            res = self.mod.delete_conv_safely(full_cid, mount_dir=str(self.mount_dir), enqueue_if_deferred=False)
            self.assertFalse(res["ok"], res)
            self.assertEqual(res["status"], "skipped", res)
            self.assertEqual(res["reason"], "live_task", res)

    # ------------------------------------------------------------------
    # 场景 3：running + 进程已死（陈旧 vs 宽限期）
    # ------------------------------------------------------------------

    def test_stale_dead_running_process_not_blocked_and_pool_reaped(self):
        """陈旧死进程（running + 死 PID + mtime=now-600）不挡清理，且 reap_dead_pool_leases 将池槽回收为 idle。"""
        now = time.time()
        short_cid = "c_stale_dead_01"
        full_cid = f"sidebar.conversation.{short_cid}"
        dead_pid = 999999
        self._write_task(
            "t-stale-dead.json",
            task_id="t-stale-dead",
            conv_id=full_cid,
            status="running",
            pid=dead_pid,
            mtime=now - 600.0,
        )
        self._write_pool({
            full_cid: {
                "mount_dir": str(self.mount_dir),
                "status": "busy",
                "busy_pid": dead_pid,
                "task_id": "t-stale-dead",
                "turns": 1,
                "last_used_ts": now - 600.0,
                "last_done": False,
                "last_outcome": "running",
            }
        })
        self._make_backup_dir(short_cid)

        with mock.patch.object(self.mod, "pid_alive", return_value=False):
            self.assertEqual(self.mod.collect_live_occupied_conv_ids(), set())
            self.assertEqual(self.mod._collect_non_terminal_or_fresh_task_conv_ids(), set())

            sidebar = [{"conv_id": full_cid, "title": "陈旧死进程", "in_progress": False, "needs_attention": False}]
            rc_convs, data_convs = self._run_gc_convs_dry_run(sidebar, keep=0)
            self.assertEqual(rc_convs, 0, data_convs)
            self.assertEqual([s for s in data_convs["skipped"] if s.get("reason") == "live_task"], [], data_convs)
            self.assertEqual([d["conv_id"] for d in data_convs["deleted"]], [full_cid], data_convs)

            rc_bk, data_bk = self._run_gc_backups_dry_run({
                full_cid: {
                    "ok": True,
                    "gemini_running": True,
                    "conv_found": True,
                    "in_progress": False,
                    "needs_attention": False,
                }
            })
            self.assertEqual(rc_bk, 0, data_bk)
            self.assertEqual([s for s in data_bk["skipped"] if s.get("reason") == "live_task"], [], data_bk)
            self.assertEqual([c["conv_id"] for c in data_bk["cleaned"]], [full_cid], data_bk)

            pool = self.mod.load_pool()
            changed = self.mod.reap_dead_pool_leases(pool)
            self.assertTrue(changed)
            entry = pool["conversations"][full_cid]
            self.assertEqual(entry["status"], "idle")
            self.assertEqual(entry["busy_pid"], 0)
            self.assertEqual(entry["task_id"], "")

    def test_fresh_grace_period_protects_running_but_not_done(self):
        """宽限期内（mtime=now-5）的 running 任务（pid=0 或刚建槽死 PID）受保护；但 done 即使 mtime=now-1 也不受宽限期保护。"""
        now = time.time()
        self._write_task(
            "t-fresh-pid0.json",
            task_id="t-fresh-pid0",
            conv_id="sidebar.conversation.c_fresh_pid0",
            status="running",
            pid=0,
            mtime=now - 5.0,
        )
        self._write_task(
            "t-fresh-deadpid.json",
            task_id="t-fresh-deadpid",
            conv_id="sidebar.conversation.c_fresh_deadpid",
            status="running",
            pid=999998,
            mtime=now - 5.0,
        )
        self._write_task(
            "t-fresh-done.json",
            task_id="t-fresh-done",
            conv_id="sidebar.conversation.c_fresh_done",
            status="done",
            pid=0,
            mtime=now - 1.0,
        )
        with mock.patch.object(self.mod, "pid_alive", return_value=False):
            protected = self.mod._collect_non_terminal_or_fresh_task_conv_ids()
        self.assertIn("c_fresh_pid0", protected)
        self.assertIn("c_fresh_deadpid", protected)
        self.assertNotIn("c_fresh_done", protected)

    # ------------------------------------------------------------------
    # 场景 4：OS PID 复用与 PermissionError 防护
    # ------------------------------------------------------------------

    def test_same_user_runner_process_and_live_runner_pid_permission_error(self):
        """os.kill 抛 PermissionError（跨用户/系统进程复用 PID）时，两函数均必须返回 False。"""
        fake_pid = 43210
        with mock.patch.object(self.mod.os, "kill", side_effect=PermissionError("Operation not permitted")):
            self.assertFalse(self.mod._is_same_user_runner_process(fake_pid))
            self.assertFalse(self.mod.is_live_runner_pid(fake_pid))

    def test_same_user_runner_process_and_live_runner_pid_os_pid_reuse_non_runner(self):
        """os.kill 成功但 ps 命令行是非 runner 进程（如 SafariPlatformSupport.Helper）时，返回 False。"""
        fake_pid = 43210
        fake_ps = subprocess.CompletedProcess(
            args=["ps", "-p", str(fake_pid), "-o", "command="],
            returncode=0,
            stdout="/System/Library/Frameworks/SafariServices.framework/Versions/A/XPCServices/SafariPlatformSupport.Helper\n",
            stderr="",
        )
        with (
            mock.patch.object(self.mod.os, "kill", return_value=None),
            mock.patch.object(self.mod.subprocess, "run", return_value=fake_ps),
        ):
            self.assertFalse(self.mod._is_same_user_runner_process(fake_pid))
            self.assertFalse(self.mod.is_live_runner_pid(fake_pid))

    def test_same_user_runner_process_and_live_runner_pid_valid_runner_and_geminidock(self):
        """os.kill 成功且 ps 命令行包含 gemini-app-run 或 geminidock 时，返回 True。"""
        fake_pid = 43210
        for cmdline in (
            "python3 /Users/x/.local/bin/gemini-app-run --dir /tmp\n",
            "/usr/bin/python3 /Users/x/geminidock/runner.py --task 1\n",
        ):
            fake_ps = subprocess.CompletedProcess(
                args=["ps", "-p", str(fake_pid), "-o", "command="],
                returncode=0,
                stdout=cmdline,
                stderr="",
            )
            with (
                mock.patch.object(self.mod.os, "kill", return_value=None),
                mock.patch.object(self.mod.subprocess, "run", return_value=fake_ps),
            ):
                self.assertTrue(self.mod._is_same_user_runner_process(fake_pid), cmdline)
                self.assertTrue(self.mod.is_live_runner_pid(fake_pid), cmdline)

    def test_same_user_runner_process_and_live_runner_pid_process_lookup_error_and_bounds(self):
        """os.kill 抛 ProcessLookupError 或 pid <= 0 时返回 False；pid == os.getpid() 返回 True。"""
        fake_pid = 43210
        with mock.patch.object(self.mod.os, "kill", side_effect=ProcessLookupError("No such process")):
            self.assertFalse(self.mod._is_same_user_runner_process(fake_pid))
            self.assertFalse(self.mod.is_live_runner_pid(fake_pid))

        self.assertFalse(self.mod._is_same_user_runner_process(0))
        self.assertFalse(self.mod._is_same_user_runner_process(-5))
        self.assertFalse(self.mod.is_live_runner_pid(0))
        self.assertFalse(self.mod.is_live_runner_pid(-5))
        self.assertTrue(self.mod._is_same_user_runner_process(os.getpid()))
        self.assertTrue(self.mod.is_live_runner_pid(os.getpid()))

    # ------------------------------------------------------------------
    # 场景 5：缺失/空/未知 status 白名单保护
    # ------------------------------------------------------------------

    def test_missing_empty_or_unknown_status_not_treated_as_live_task(self):
        """缺 status、status=''、status='weird_unknown' 且 pid=os.getpid() 时，不得被白名单判为 live_task。"""
        cases = [
            ("t-no-status.json", "t-no-status", "c_status_missing", ...),
            ("t-empty-status.json", "t-empty-status", "c_status_empty", ""),
            ("t-weird-status.json", "t-weird-status", "c_status_weird", "weird_unknown"),
        ]
        sidebar = []
        for fname, tid, short_cid, st_val in cases:
            full_cid = f"sidebar.conversation.{short_cid}"
            self._write_task(
                fname,
                task_id=tid,
                conv_id=full_cid,
                status=st_val,
                pid=os.getpid(),
                mtime=time.time() - 1.0,
            )
            sidebar.append({
                "conv_id": full_cid,
                "title": tid,
                "in_progress": False,
                "needs_attention": False,
            })
            self._make_backup_dir(short_cid)

        self.assertEqual(self.mod.collect_live_occupied_conv_ids(), set())
        self.assertEqual(self.mod._collect_non_terminal_or_fresh_task_conv_ids(), set())
        self.assertFalse(self.mod.has_other_live_tasks())

        rc_convs, data_convs = self._run_gc_convs_dry_run(sidebar, keep=0)
        self.assertEqual(rc_convs, 0, data_convs)
        self.assertEqual([s for s in data_convs["skipped"] if s.get("reason") == "live_task"], [], data_convs)

        rc_bk, data_bk = self._run_gc_backups_dry_run()
        self.assertEqual(rc_bk, 0, data_bk)
        self.assertEqual([s for s in data_bk["skipped"] if s.get("reason") == "live_task"], [], data_bk)

        for _fname, _tid, short_cid, _st_val in cases:
            full_cid = f"sidebar.conversation.{short_cid}"
            with (
                mock.patch.object(
                    self.mod,
                    "try_check_conv_status_nonblocking",
                    return_value=(True, {
                        "ok": True,
                        "gemini_running": True,
                        "conv_found": True,
                        "in_progress": False,
                        "needs_attention": False,
                    }),
                ),
                mock.patch.object(
                    self.mod,
                    "run_helper_json",
                    return_value=(0, {"ok": True, "conv_id": full_cid, "conv_found": True, "deleted": True}),
                ),
            ):
                res = self.mod.delete_conv_safely(full_cid, mount_dir=str(self.mount_dir), enqueue_if_deferred=False)
            self.assertTrue(res["ok"], res)
            self.assertNotEqual(res.get("reason"), "live_task", res)

    # ------------------------------------------------------------------
    # 场景 6：conv_pool.json 陈旧 status="busy" 交叉核对
    # ------------------------------------------------------------------

    def test_pool_stale_busy_cross_checked_against_terminal_task(self):
        """池条目 status=busy + 存活 busy_pid，但关联 task_id 在 TASKS_DIR 已为 done，须识别为陈旧租约并放行清理/回收。"""
        now = time.time()
        short_cid = "c_pool_stale_busy"
        full_cid = f"sidebar.conversation.{short_cid}"
        task_id = "t-already-done"

        self._write_task(
            f"{task_id}.json",
            task_id=task_id,
            conv_id=full_cid,
            status="done",
            pid=os.getpid(),
            mtime=now - 1.0,
        )
        entry = {
            "mount_dir": str(self.mount_dir),
            "status": "busy",
            "busy_pid": os.getpid(),
            "task_id": task_id,
            "turns": 2,
            "last_used_ts": now - 20.0,
            "last_done": False,
            "last_outcome": "running",
        }
        self._write_pool({full_cid: entry})
        self._make_backup_dir(short_cid)

        self.assertFalse(self.mod._is_pool_entry_live_busy(entry, terminal_task_ids={task_id}))
        self.assertNotIn(short_cid, self.mod.collect_live_occupied_conv_ids())
        self.assertNotIn(short_cid, self.mod._collect_non_terminal_or_fresh_task_conv_ids())

        # gc-convs --dry-run 不标 live_task
        sidebar = [{"conv_id": full_cid, "title": "陈旧busy", "in_progress": False, "needs_attention": False}]
        rc_convs, data_convs = self._run_gc_convs_dry_run(sidebar, keep=0)
        self.assertEqual(rc_convs, 0, data_convs)
        self.assertEqual([s for s in data_convs["skipped"] if s.get("reason") == "live_task"], [], data_convs)
        self.assertEqual([d["conv_id"] for d in data_convs["deleted"]], [full_cid], data_convs)

        # gc-backups --dry-run 不标 live_task
        rc_bk, data_bk = self._run_gc_backups_dry_run({
            full_cid: {
                "ok": True,
                "gemini_running": True,
                "conv_found": True,
                "in_progress": False,
                "needs_attention": False,
            }
        })
        self.assertEqual(rc_bk, 0, data_bk)
        self.assertEqual([s for s in data_bk["skipped"] if s.get("reason") == "live_task"], [], data_bk)
        self.assertEqual([c["conv_id"] for c in data_bk["cleaned"]], [full_cid], data_bk)

        # delete_conv_safely 不标 live_task
        with (
            mock.patch.object(
                self.mod,
                "try_check_conv_status_nonblocking",
                return_value=(True, {
                    "ok": True,
                    "gemini_running": True,
                    "conv_found": True,
                    "in_progress": False,
                    "needs_attention": False,
                }),
            ),
            mock.patch.object(
                self.mod,
                "run_helper_json",
                return_value=(0, {"ok": True, "conv_id": full_cid, "conv_found": True, "deleted": True}),
            ),
        ):
            res = self.mod.delete_conv_safely(full_cid, mount_dir=str(self.mount_dir), enqueue_if_deferred=False)
        self.assertTrue(res["ok"], res)
        self.assertNotEqual(res.get("reason"), "live_task", res)

        # reap_dead_pool_leases 将其回收为 idle
        self._write_pool({full_cid: dict(entry)})
        pool = self.mod.load_pool()
        changed = self.mod.reap_dead_pool_leases(pool)
        self.assertTrue(changed)
        reaped = pool["conversations"][full_cid]
        self.assertEqual(reaped["status"], "idle")
        self.assertEqual(reaped["busy_pid"], 0)
        self.assertEqual(reaped["task_id"], "")

    def test_pool_idle_last_done_not_live_task(self):
        """池条目 status=idle 且 last_done=True 绝不被判为 live_task。"""
        now = time.time()
        short_cid = "c_pool_idle_done"
        full_cid = f"sidebar.conversation.{short_cid}"
        entry = {
            "mount_dir": str(self.mount_dir),
            "status": "idle",
            "busy_pid": 0,
            "task_id": "",
            "turns": 1,
            "last_used_ts": now - 60.0,
            "last_done": True,
            "last_outcome": "done",
        }
        self._write_pool({full_cid: entry})
        self._make_backup_dir(short_cid)

        self.assertFalse(self.mod._is_pool_entry_live_busy(entry))
        self.assertNotIn(short_cid, self.mod.collect_live_occupied_conv_ids())
        self.assertNotIn(short_cid, self.mod._collect_non_terminal_or_fresh_task_conv_ids())
        self.assertFalse(self.mod.has_other_live_tasks())

        sidebar = [{"conv_id": full_cid, "title": "空闲已完成", "in_progress": False, "needs_attention": False}]
        rc_convs, data_convs = self._run_gc_convs_dry_run(sidebar, keep=0)
        self.assertEqual(rc_convs, 0, data_convs)
        self.assertEqual([s for s in data_convs["skipped"] if s.get("reason") == "live_task"], [], data_convs)
        self.assertEqual([d["conv_id"] for d in data_convs["deleted"]], [full_cid], data_convs)

        rc_bk, data_bk = self._run_gc_backups_dry_run({
            full_cid: {
                "ok": True,
                "gemini_running": True,
                "conv_found": True,
                "in_progress": False,
                "needs_attention": False,
            }
        })
        self.assertEqual(rc_bk, 0, data_bk)
        self.assertEqual([s for s in data_bk["skipped"] if s.get("reason") == "live_task"], [], data_bk)
        self.assertEqual([c["conv_id"] for c in data_bk["cleaned"]], [full_cid], data_bk)

    # ------------------------------------------------------------------
    # 场景 7：自动 GC 孤儿候选收集
    # ------------------------------------------------------------------

    def test_auto_gc_orphan_collector_includes_terminal_tasks_with_reused_pid(self):
        """done / failed 旧任务（不在池）即使 pid=os.getpid()（模拟 PID 复用），仍须被孤儿候选收集器纳入。"""
        now = time.time()
        done_full = "sidebar.conversation.c_orphan_done"
        failed_full = "sidebar.conversation.c_orphan_failed"
        running_full = "sidebar.conversation.c_orphan_running"

        self._write_task(
            "t-orphan-done.json",
            task_id="t-orphan-done",
            conv_id=done_full,
            status="done",
            pid=os.getpid(),
            mtime=now - 10.0,
        )
        self._write_task(
            "t-orphan-failed.json",
            task_id="t-orphan-failed",
            conv_id=failed_full,
            status="failed",
            pid=os.getpid(),
            mtime=now - 5.0,
        )
        self._write_task(
            "t-orphan-running.json",
            task_id="t-orphan-running",
            conv_id=running_full,
            status="running",
            pid=os.getpid(),
            mtime=now - 2.0,
        )

        live_occupied = self.mod.collect_live_occupied_conv_ids()
        protected = self.mod._collect_non_terminal_or_fresh_task_conv_ids()
        _abandoned, orphans = self.mod._collect_task_abandoned_and_orphan_conv_ids(
            live_occupied=live_occupied,
            pool_cids=set(),
            gone_set=set(),
            protected_cids=protected,
        )
        orphan_cids = {cid for cid, _mdir in orphans}
        self.assertIn(done_full, orphan_cids, orphans)
        self.assertIn(failed_full, orphan_cids, orphans)
        self.assertNotIn(running_full, orphan_cids, orphans)


if __name__ == "__main__":
    unittest.main()
