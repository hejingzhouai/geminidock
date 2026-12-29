#!/usr/bin/env python3
"""T30 (B5) 专项单元测试：
1. is_connect_reload_enabled() 环境变量 GEMINI_APP_RUN_HELPER_BIN 判定；
2. cmd_setup_roots() 新连接目录后循环外仅触发一次空闲重载，全 already_connected 不触发；
3. cmd_run 轮询中 GEMINI_APP_RUN_CONTINUE_CHECK_SEC=30 时，首检提速且 tool_allowed 命中后连续确认卡 ~5s 快检并完成 DONE。

全程使用 tempfile.TemporaryDirectory() 隔离 STATE_DIR / TASKS_DIR / POOL_FILE / HELPER_BIN，
不触碰宿主机真实 ~/.gemini-app-run 状态目录与 Gemini.app。
"""

from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import time
import types
import unittest
from pathlib import Path
from unittest import mock

CLI_BIN = Path(__file__).resolve().parent / "gemini-app-run"


def _load_cli_module(state_dir: Path, tasks_base: Path):
    prev_state = os.environ.get("GEMINI_APP_RUN_STATE_DIR")
    prev_tasks = os.environ.get("GEMINI_APP_RUN_TASKS_BASE_DIR")
    os.environ["GEMINI_APP_RUN_STATE_DIR"] = str(state_dir)
    os.environ["GEMINI_APP_RUN_TASKS_BASE_DIR"] = str(tasks_base)
    try:
        mod_name = f"gemini_app_run_t30_{os.getpid()}_{id(state_dir)}"
        loader = importlib.machinery.SourceFileLoader(mod_name, str(CLI_BIN))
        spec = importlib.util.spec_from_loader(mod_name, loader)
        assert spec is not None
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)
        mod.STATE_DIR = state_dir
        mod.TASKS_DIR = state_dir / "tasks"
        mod.LOCK_FILE = state_dir / "dispatch.lock"
        mod.POOL_FILE = state_dir / "conv_pool.json"
        mod.LOCK_QUEUE_DIR = state_dir / "lock_queue"
        mod.LOCK_HOLD_LOG_FILE = state_dir / "lock_hold.jsonl"
        mod.ensure_state_dirs()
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


class TestIsConnectReloadEnabled(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="t30_reload_env_")
        root = Path(self._tmp.name)
        self.mod = _load_cli_module(root / "state", root / "tasks_base")

    def tearDown(self):
        self._tmp.cleanup()

    def test_helper_bin_disables_reload_by_default(self):
        env = dict(os.environ)
        env.pop("GEMINI_APP_RUN_CONNECT_RELOAD", None)
        env.pop("GEMINI_APP_RUN_HELPER", None)
        env["GEMINI_APP_RUN_HELPER_BIN"] = "/tmp/fake"
        with mock.patch.dict(os.environ, env, clear=True):
            self.assertFalse(self.mod.is_connect_reload_enabled())

    def test_explicit_connect_reload_overrides_helper_bin(self):
        env = dict(os.environ)
        env["GEMINI_APP_RUN_HELPER_BIN"] = "/tmp/fake"
        env["GEMINI_APP_RUN_CONNECT_RELOAD"] = "1"
        with mock.patch.dict(os.environ, env, clear=True):
            self.assertTrue(self.mod.is_connect_reload_enabled())

    def test_both_cleared_returns_true(self):
        env = dict(os.environ)
        env.pop("GEMINI_APP_RUN_CONNECT_RELOAD", None)
        env.pop("GEMINI_APP_RUN_HELPER_BIN", None)
        env.pop("GEMINI_APP_RUN_HELPER", None)
        with mock.patch.dict(os.environ, env, clear=True):
            self.assertTrue(self.mod.is_connect_reload_enabled())


class TestCmdSetupRootsReload(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="t30_setup_roots_")
        self.root = Path(self._tmp.name)
        self.mod = _load_cli_module(self.root / "state", self.root / "tasks_base")
        self.dir_a = self.root / "proj_a"
        self.dir_b = self.root / "proj_b"
        self.dir_a.mkdir()
        self.dir_b.mkdir()

    def tearDown(self):
        self._tmp.cleanup()

    def test_triggers_reload_once_when_any_dir_newly_connected(self):
        dir_a_res = str(self.dir_a.resolve())
        dir_b_res = str(self.dir_b.resolve())

        def fake_helper(argv, timeout_sec=None):
            target = argv[argv.index("--dir") + 1]
            mode = "connected" if target == dir_b_res else "already_connected"
            return 0, {"ok": True, "folder_mode": mode, "foreground_sec": 0.01}

        reload_calls: list[tuple[str, int]] = []

        def fake_reload(target_dir: str, *, exclude_pid: int = 0):
            reload_calls.append((target_dir, exclude_pid))
            return True, "reloaded"

        args = types.SimpleNamespace(roots=[str(self.dir_a), str(self.dir_b)])
        with mock.patch.object(self.mod, "run_helper_json", side_effect=fake_helper), \
             mock.patch.object(self.mod, "maybe_reload_gemini_app_after_connect_locked", side_effect=fake_reload):
            rc = self.mod.cmd_setup_roots(args)

        self.assertEqual(rc, 0)
        self.assertEqual(len(reload_calls), 1)
        self.assertEqual(reload_calls[0], (dir_b_res, os.getpid()))

        # 两个目录均新连接时，仍应在循环结束后仅触发一次重载，合并目录列表
        def fake_helper_both(argv, timeout_sec=None):
            return 0, {"ok": True, "folder_mode": "connected", "foreground_sec": 0.01}

        reload_calls.clear()
        with mock.patch.object(self.mod, "run_helper_json", side_effect=fake_helper_both), \
             mock.patch.object(self.mod, "maybe_reload_gemini_app_after_connect_locked", side_effect=fake_reload):
            rc2 = self.mod.cmd_setup_roots(args)

        self.assertEqual(rc2, 0)
        self.assertEqual(len(reload_calls), 1)
        self.assertEqual(reload_calls[0], (f"{dir_a_res}, {dir_b_res}", os.getpid()))

    def test_no_reload_when_all_already_connected(self):
        def fake_helper(argv, timeout_sec=None):
            return 0, {"ok": True, "folder_mode": "already_connected", "foreground_sec": 0.01}

        reload_calls: list[tuple[str, int]] = []

        def fake_reload(target_dir: str, *, exclude_pid: int = 0):
            reload_calls.append((target_dir, exclude_pid))
            return True, "reloaded"

        args = types.SimpleNamespace(roots=[str(self.dir_a), str(self.dir_b)])
        with mock.patch.object(self.mod, "run_helper_json", side_effect=fake_helper), \
             mock.patch.object(self.mod, "maybe_reload_gemini_app_after_connect_locked", side_effect=fake_reload):
            rc = self.mod.cmd_setup_roots(args)

        self.assertEqual(rc, 0)
        self.assertEqual(len(reload_calls), 0)


class TestToolAllowedFastRecheck(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="t30_tool_recheck_")
        self.root = Path(self._tmp.name)
        self.state_dir = self.root / "state"
        self.tasks_base = self.root / "tasks_base"
        self.proj_dir = self.root / "proj"
        self.proj_dir.mkdir(parents=True)
        self.brief_path = self.root / "brief.md"
        self.brief_path.write_text("# test brief\nWrite DONE to result.md.\n", encoding="utf-8")
        self.log_path = self.root / "helper_calls.jsonl"
        self.counter_path = self.root / "conv_status_count.txt"
        self.helper_path = self.root / "fake_helper.py"
        self._write_fake_helper()

    def tearDown(self):
        self._tmp.cleanup()

    def _write_fake_helper(self):
        script = f"""#!/usr/bin/env python3
import json
import sys
import time
from pathlib import Path

PROJ_DIR = Path({str(self.proj_dir.resolve())!r})
LOG_PATH = Path({str(self.log_path)!r})
COUNTER_PATH = Path({str(self.counter_path)!r})

argv = sys.argv[1:]
cmd = argv[0] if argv else ""
now = time.time()

with LOG_PATH.open("a", encoding="utf-8") as f:
    f.write(json.dumps({{"cmd": cmd, "ts": now, "argv": argv}}) + "\\n")

if cmd == "resolve-mount":
    print(json.dumps({{"ok": True, "folder_mode": "exact", "mount_dir": str(PROJ_DIR)}}))
    sys.exit(0)

if cmd == "dispatch":
    print(json.dumps({{
        "ok": True,
        "conv_id": "c_t30_fast_recheck_001",
        "mount_dir": str(PROJ_DIR),
        "dispatch_mode": "new_menu",
    }}))
    sys.exit(0)

if cmd == "conv-status":
    cnt = int(COUNTER_PATH.read_text().strip()) if COUNTER_PATH.exists() else 0
    cnt += 1
    COUNTER_PATH.write_text(str(cnt), encoding="utf-8")
    if cnt == 1:
        print(json.dumps({{
            "ok": True,
            "conv_found": True,
            "in_progress": True,
            "tool_allowed": "Allow once #1",
        }}))
        sys.exit(0)
    if cnt == 2:
        # 第二张连续确认卡获批后，模拟任务写入 result.md 并以 DONE 结束
        task_root = PROJ_DIR / ".gemini-task"
        if task_root.is_dir():
            for td in sorted(task_root.iterdir()):
                if td.is_dir():
                    (td / "result.md").write_text("cards approved\\nDONE\\n", encoding="utf-8")
        print(json.dumps({{
            "ok": True,
            "conv_found": True,
            "in_progress": True,
            "tool_allowed": "Allow once #2",
        }}))
        sys.exit(0)
    print(json.dumps({{"ok": True, "conv_found": True, "in_progress": False}}))
    sys.exit(0)

print(json.dumps({{"ok": True}}))
sys.exit(0)
"""
        self.helper_path.write_text(script, encoding="utf-8")
        self.helper_path.chmod(self.helper_path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    def test_consecutive_tool_allowed_recheck_within_5s_under_30s_interval(self):
        env = dict(os.environ)
        env.update({
            "GEMINI_APP_RUN_STATE_DIR": str(self.state_dir),
            "GEMINI_APP_RUN_TASKS_BASE_DIR": str(self.tasks_base),
            "GEMINI_APP_RUN_HELPER_BIN": str(self.helper_path),
            "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "30",
            "GEMINI_APP_RUN_BACKUP_CHECK_SEC": "999",
            "GEMINI_APP_RUN_AUTO_RESTART": "0",
            "GEMINI_APP_RUN_CONNECT_RELOAD": "0",
        })

        t0 = time.time()
        proc = subprocess.run(
            [
                sys.executable,
                str(CLI_BIN),
                "--dir",
                str(self.proj_dir),
                "--brief",
                str(self.brief_path),
                "--timeout",
                "45",
                "--poll",
                "0.2",
            ],
            env=env,
            capture_output=True,
            text=True,
            timeout=50,
        )
        total_sec = time.time() - t0

        self.assertEqual(
            proc.returncode,
            0,
            f"子进程应以 DONE 正常退出，实际 rc={proc.returncode}\nstdout={proc.stdout}\nstderr={proc.stderr}",
        )

        calls = [
            json.loads(line)
            for line in self.log_path.read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        dispatch_ts = next(c["ts"] for c in calls if c["cmd"] == "dispatch")
        conv_status_ts = [c["ts"] for c in calls if c["cmd"] == "conv-status"]

        self.assertGreaterEqual(len(conv_status_ts), 2, f"应至少完成 2 次 conv-status，实际: {calls}")

        first_delay = conv_status_ts[0] - dispatch_ts
        recheck_gap = conv_status_ts[1] - conv_status_ts[0]

        # 首检应在 ~15s 内触发，而非等待完整的 30s
        self.assertLess(
            first_delay,
            20.0,
            f"首张确认卡检查耗时过长 ({first_delay:.2f}s)，未命中 15s 首检提速",
        )
        # 第一次 tool_allowed 命中后，第二次复检应在 ~5s 左右（远小于 30s）
        self.assertLess(
            recheck_gap,
            8.0,
            f"连续确认卡复检间隔过大 ({recheck_gap:.2f}s)，未命中 5s 快检调度",
        )
        self.assertLess(
            total_sec,
            28.0,
            f"整轮耗时 {total_sec:.2f}s 过长，说明未生效快检调度",
        )

        # 确认 result.md 以 DONE 结尾
        result_files = list((self.proj_dir / ".gemini-task").glob("*/result.md"))
        self.assertEqual(len(result_files), 1)
        self.assertTrue(result_files[0].read_text(encoding="utf-8").strip().endswith("DONE"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
