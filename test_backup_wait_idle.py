#!/usr/bin/env python3
"""
cleanup_conv_backup 有限等待 idle 窗口与 drain_pending_backup_cleanups(skip_conv_ids) 单元测试。
全程使用 tempfile.TemporaryDirectory() 隔离 STATE_DIR / TASKS_DIR / POOL_FILE / GEMINI_APP_RUN_TASKS_BASE_DIR，
绝不触碰真实 /tmp/gemini-app-run-state 或 ~/.gemini。
"""

import fcntl
import importlib.machinery
import importlib.util
import json
import os
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

WORK_DIR = Path(__file__).resolve().parent
CLI_BIN = WORK_DIR / "gemini-app-run"


def _load_cli_module(state_dir: Path, tasks_base: Path):
    prev_state = os.environ.get("GEMINI_APP_RUN_STATE_DIR")
    prev_tasks = os.environ.get("GEMINI_APP_RUN_TASKS_BASE_DIR")
    os.environ["GEMINI_APP_RUN_STATE_DIR"] = str(state_dir)
    os.environ["GEMINI_APP_RUN_TASKS_BASE_DIR"] = str(tasks_base)
    try:
        loader = importlib.machinery.SourceFileLoader("gemini_app_run_wait_idle_mod", str(CLI_BIN))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        assert spec is not None
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)
        return mod
    finally:
        if prev_state is None:
            os.environ.pop("GEMINI_APP_RUN_STATE_DIR", None)
        else:
            os.environ["GEMINI_APP_RUN_STATE_DIR"] = prev_state
        if prev_tasks is None:
            os.environ.pop("GEMINI_APP_RUN_TASKS_BASE_DIR", None)
        else:
            os.environ["GEMINI_APP_RUN_TASKS_BASE_DIR"] = prev_tasks


class TestBackupWaitIdle(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="test-backup-wait-idle-")
        self.root = Path(self._tmp.name)
        self.state_dir = self.root / "state"
        self.tasks_base = self.root / "gemini_tasks"
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.tasks_base.mkdir(parents=True, exist_ok=True)

        self._env_patch = mock.patch.dict(
            os.environ,
            {
                "GEMINI_APP_RUN_STATE_DIR": str(self.state_dir),
                "GEMINI_APP_RUN_TASKS_BASE_DIR": str(self.tasks_base),
                "GEMINI_APP_RUN_CLEANUP_BACKUP": "1",
            },
        )
        self._env_patch.start()
        self.mod = _load_cli_module(self.state_dir, self.tasks_base)
        self.mod.STATE_DIR = self.state_dir
        self.mod.TASKS_DIR = self.state_dir / "tasks"
        self.mod.LOCK_FILE = self.state_dir / "dispatch.lock"
        self.mod.POOL_FILE = self.state_dir / "conv_pool.json"
        self.mod.TASKS_DIR.mkdir(parents=True, exist_ok=True)

    def tearDown(self):
        self._env_patch.stop()
        self._tmp.cleanup()

    def _create_fake_conv_backup(self, conv_id: str, payload: bytes = b"x" * 128) -> tuple[Path, Path]:
        short_cid = self.mod._normalize_backup_conv_id(conv_id)
        conv_dir = self.tasks_base / "users" / "default" / short_cid
        bdir = conv_dir / "backup"
        wdir = conv_dir / "workspace"
        bdir.mkdir(parents=True, exist_ok=True)
        wdir.mkdir(parents=True, exist_ok=True)
        (bdir / "snap.bin").write_bytes(payload)
        (wdir / "keep.txt").write_text("keep", encoding="utf-8")
        return bdir, wdir

    def _read_pending(self) -> dict:
        pf = self.mod._pending_backup_cleanups_file()
        if not pf.is_file():
            return {}
        raw = json.loads(pf.read_text(encoding="utf-8")).get("pending", {})
        return {self.mod._normalize_backup_conv_id(k): v for k, v in raw.items()}

    @staticmethod
    def _status_in_progress() -> tuple[bool, dict]:
        return True, {
            "gemini_running": True,
            "conv_found": True,
            "in_progress": True,
            "needs_attention": False,
        }

    @staticmethod
    def _status_idle() -> tuple[bool, dict]:
        return True, {
            "gemini_running": True,
            "conv_found": True,
            "in_progress": False,
            "needs_attention": False,
        }

    @staticmethod
    def _status_needs_attention() -> tuple[bool, dict]:
        return True, {
            "gemini_running": True,
            "conv_found": True,
            "in_progress": False,
            "needs_attention": True,
        }

    def test_1_in_progress_then_idle_deletes_backup_without_pending(self):
        """in_progress -> in_progress -> idle：等待后当场删 backup/，保留 workspace/，不写入待清单。"""
        cid = "c_wait_idle_01"
        bdir, wdir = self._create_fake_conv_backup(cid)
        responses = [
            self._status_in_progress(),
            self._status_in_progress(),
            self._status_idle(),
        ]
        probe_calls = []

        def fake_probe(full_cid: str):
            probe_calls.append(full_cid)
            return responses.pop(0)

        with mock.patch.object(self.mod, "try_check_conv_status_nonblocking", side_effect=fake_probe):
            rm_dirs, rm_bytes = self.mod.cleanup_conv_backup(
                cid,
                last_outcome="done",
                wait_in_progress_sec=2.0,
                wait_poll_sec=0.01,
            )

        self.assertEqual(len(probe_calls), 3)
        self.assertEqual(rm_dirs, 1)
        self.assertGreaterEqual(rm_bytes, 128)
        self.assertFalse(bdir.exists(), "转 idle 后应当场删除 backup/")
        self.assertTrue((wdir / "keep.txt").is_file(), "workspace/ 必须保留")
        self.assertNotIn(cid, self._read_pending(), "当场清理成功后不应写入 pending_backup_cleanups.json")

    def test_2_continuous_in_progress_times_out_preserves_backup_and_enqueues(self):
        """持续 in_progress 超过 wait_in_progress_sec：绝不删 backup/，写入待清单 reason=in_progress。"""
        cid = "c_wait_timeout_02"
        bdir, wdir = self._create_fake_conv_backup(cid)
        probe_calls = []

        def fake_probe(full_cid: str):
            probe_calls.append(full_cid)
            return self._status_in_progress()

        with mock.patch.object(self.mod, "try_check_conv_status_nonblocking", side_effect=fake_probe):
            rm_dirs, rm_bytes = self.mod.cleanup_conv_backup(
                cid,
                last_outcome="done",
                wait_in_progress_sec=0.06,
                wait_poll_sec=0.015,
            )

        self.assertEqual((rm_dirs, rm_bytes), (0, 0))
        self.assertGreaterEqual(len(probe_calls), 2, "超时前应进行多轮探测")
        self.assertTrue(bdir.is_dir(), "超时仍 in_progress 绝不删 backup/")
        self.assertTrue((wdir / "keep.txt").is_file())
        pending = self._read_pending()
        self.assertIn(cid, pending)
        self.assertEqual(pending[cid].get("reason"), "in_progress")

    def test_3_needs_attention_during_wait_aborts_immediately(self):
        """等待期间出现 needs_attention：立即中止等待（不耗满超时），不删 backup/，写入待清单。"""
        cid = "c_wait_attn_03"
        bdir, wdir = self._create_fake_conv_backup(cid)
        responses = [
            self._status_in_progress(),
            self._status_needs_attention(),
        ]
        probe_calls = []

        def fake_probe(full_cid: str):
            probe_calls.append(full_cid)
            return responses.pop(0)

        t0 = time.monotonic()
        with mock.patch.object(self.mod, "try_check_conv_status_nonblocking", side_effect=fake_probe):
            rm_dirs, rm_bytes = self.mod.cleanup_conv_backup(
                cid,
                last_outcome="done",
                wait_in_progress_sec=5.0,
                wait_poll_sec=0.01,
            )
        elapsed = time.monotonic() - t0

        self.assertEqual((rm_dirs, rm_bytes), (0, 0))
        self.assertEqual(len(probe_calls), 2)
        self.assertLess(elapsed, 1.0, "出现 needs_attention 应立即中止等待，不应耗满 5s 超时")
        self.assertTrue(bdir.is_dir(), "needs_attention 绝不删 backup/")
        self.assertTrue((wdir / "keep.txt").is_file())
        pending = self._read_pending()
        self.assertIn(cid, pending)
        self.assertEqual(pending[cid].get("reason"), "needs_attention")

    def test_4_live_task_or_reserved_during_wait_aborts_immediately(self):
        """等待期间会话被新任务占用（live_task）或进入 reserved：立即中止等待，不删 backup/。"""
        # 子场景 A：等待期间被新存活任务占用
        cid_live = "c_wait_live_04a"
        bdir_live, wdir_live = self._create_fake_conv_backup(cid_live)
        live_probe_calls = []
        round_idx = {"n": 0}

        def fake_live_occupied(exclude_pid: int = 0):
            round_idx["n"] += 1
            return set() if round_idx["n"] == 1 else {cid_live}

        def fake_probe_live(full_cid: str):
            live_probe_calls.append(full_cid)
            return self._status_in_progress()

        t0 = time.monotonic()
        with (
            mock.patch.object(self.mod, "collect_live_occupied_conv_ids", side_effect=fake_live_occupied),
            mock.patch.object(self.mod, "try_check_conv_status_nonblocking", side_effect=fake_probe_live),
        ):
            rm_dirs, rm_bytes = self.mod.cleanup_conv_backup(
                cid_live,
                last_outcome="done",
                wait_in_progress_sec=5.0,
                wait_poll_sec=0.01,
            )
        elapsed_live = time.monotonic() - t0

        self.assertEqual((rm_dirs, rm_bytes), (0, 0))
        self.assertEqual(len(live_probe_calls), 1, "第二轮复查 live_task 命中后应直接中止，不再探 conv-status")
        self.assertLess(elapsed_live, 1.0)
        self.assertTrue(bdir_live.is_dir())
        self.assertTrue((wdir_live / "keep.txt").is_file())
        self.assertEqual(self._read_pending().get(cid_live, {}).get("reason"), "live_task")

        # 子场景 B：等待期间进入池有效保留期（reserved）
        cid_res = "c_wait_res_04b"
        bdir_res, wdir_res = self._create_fake_conv_backup(cid_res)
        res_probe_calls = []
        orig_sleep = self.mod.time.sleep

        def sleep_and_reserve(sec: float):
            pool_payload = {
                "conversations": {
                    f"sidebar.conversation.{cid_res}": {
                        "state": "idle",
                        "reserved_until": time.time() + 300.0,
                    }
                }
            }
            self.mod.POOL_FILE.write_text(json.dumps(pool_payload), encoding="utf-8")
            orig_sleep(min(sec, 0.01))

        def fake_probe_res(full_cid: str):
            res_probe_calls.append(full_cid)
            return self._status_in_progress()

        t1 = time.monotonic()
        with (
            mock.patch.object(self.mod.time, "sleep", side_effect=sleep_and_reserve),
            mock.patch.object(self.mod, "try_check_conv_status_nonblocking", side_effect=fake_probe_res),
        ):
            rm_dirs, rm_bytes = self.mod.cleanup_conv_backup(
                cid_res,
                last_outcome="done",
                wait_in_progress_sec=5.0,
                wait_poll_sec=0.01,
            )
        elapsed_res = time.monotonic() - t1

        self.assertEqual((rm_dirs, rm_bytes), (0, 0))
        self.assertEqual(len(res_probe_calls), 1, "第二轮复查 reserved 命中后应直接中止，不再探 conv-status")
        self.assertLess(elapsed_res, 1.0)
        self.assertTrue(bdir_res.is_dir())
        self.assertTrue((wdir_res / "keep.txt").is_file())
        self.assertEqual(self._read_pending().get(cid_res, {}).get("reason"), "reserved")

    def test_5_does_not_hold_dispatch_lock_during_wait_sleep(self):
        """等待 sleep 期间绝不持有 dispatch.lock（非阻塞 flock(LOCK_EX|LOCK_NB) 必成功）。"""
        cid = "c_wait_nolock_05"
        bdir, wdir = self._create_fake_conv_backup(cid)
        responses = [
            self._status_in_progress(),
            self._status_in_progress(),
            self._status_idle(),
        ]
        lock_checks: list[bool] = []
        orig_sleep = self.mod.time.sleep

        def sleep_hook(sec: float):
            with open(self.mod.LOCK_FILE, "a+", encoding="utf-8") as lf:
                try:
                    fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                    lock_checks.append(True)
                    fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
                except BlockingIOError:
                    lock_checks.append(False)
            orig_sleep(min(sec, 0.01))

        with (
            mock.patch.object(self.mod.time, "sleep", side_effect=sleep_hook),
            mock.patch.object(self.mod, "try_check_conv_status_nonblocking", side_effect=lambda _: responses.pop(0)),
        ):
            rm_dirs, rm_bytes = self.mod.cleanup_conv_backup(
                cid,
                last_outcome="done",
                wait_in_progress_sec=2.0,
                wait_poll_sec=0.01,
            )

        self.assertEqual(len(lock_checks), 2, "应在两次 in_progress 等待 sleep 中验证锁状态")
        self.assertTrue(all(lock_checks), "等待 sleep 期间不应持有 dispatch.lock")
        self.assertEqual(rm_dirs, 1)
        self.assertGreaterEqual(rm_bytes, 128)
        self.assertFalse(bdir.exists())
        self.assertTrue((wdir / "keep.txt").is_file())

    def test_6_zero_wait_single_probe_and_drain_skip_conv_ids(self):
        """wait_in_progress_sec=0.0 单次探测即入队不等待；drain_pending_backup_cleanups(skip_conv_ids) 跳过刚入队会话。"""
        cid_busy = "c_wait_zero_06a"
        cid_other = "c_wait_other_06b"
        bdir_busy, wdir_busy = self._create_fake_conv_backup(cid_busy)
        bdir_other, wdir_other = self._create_fake_conv_backup(cid_other)

        # 将 cid_other 放入池内空闲态，便于验证 drain 正常清理其他会话
        self.mod.POOL_FILE.write_text(
            json.dumps(
                {
                    "conversations": {
                        f"sidebar.conversation.{cid_other}": {
                            "state": "idle",
                            "reserved_until": 0,
                        }
                    }
                }
            ),
            encoding="utf-8",
        )
        self.mod.enqueue_pending_backup_cleanup(cid_other, reason="in_progress", last_outcome="done")

        probe_calls: list[str] = []
        sleep_calls: list[float] = []

        with (
            mock.patch.object(self.mod.time, "sleep", side_effect=lambda s: sleep_calls.append(s)),
            mock.patch.object(
                self.mod,
                "try_check_conv_status_nonblocking",
                side_effect=lambda fc: (probe_calls.append(fc), self._status_in_progress())[1],
            ),
        ):
            rm_dirs, rm_bytes = self.mod.cleanup_conv_backup(
                cid_busy,
                last_outcome="timeout",
                wait_in_progress_sec=0.0,
                wait_poll_sec=0.01,
            )

        self.assertEqual((rm_dirs, rm_bytes), (0, 0))
        self.assertEqual(len(probe_calls), 1, "wait_in_progress_sec=0.0 应仅单次探测")
        self.assertEqual(len(sleep_calls), 0, "wait_in_progress_sec=0.0 不应 sleep")
        self.assertTrue(bdir_busy.is_dir())
        self.assertIn(cid_busy, self._read_pending())

        # 调用 drain_pending_backup_cleanups 并通过 skip_conv_ids 跳过 cid_busy
        drain_probes: list[str] = []

        def fake_drain_probe(full_cid: str):
            drain_probes.append(full_cid)
            return self._status_idle()

        with mock.patch.object(self.mod, "try_check_conv_status_nonblocking", side_effect=fake_drain_probe):
            d_dirs, d_bytes = self.mod.drain_pending_backup_cleanups(
                max_items=10,
                skip_conv_ids={f"sidebar.conversation.{cid_busy}"},
            )

        self.assertEqual(d_dirs, 1)
        self.assertGreaterEqual(d_bytes, 128)
        self.assertEqual(drain_probes, [f"sidebar.conversation.{cid_other}"], "skip_conv_ids 指定的会话不应被再次探测")
        self.assertTrue(bdir_busy.is_dir(), "被 skip 的会话 backup/ 应保持不动")
        self.assertTrue((wdir_busy / "keep.txt").is_file())
        self.assertFalse(bdir_other.exists(), "未 skip 的空闲会话应被正常补清")
        self.assertTrue((wdir_other / "keep.txt").is_file())
        pending_after = self._read_pending()
        self.assertIn(cid_busy, pending_after)
        self.assertNotIn(cid_other, pending_after)


if __name__ == "__main__":
    unittest.main()
