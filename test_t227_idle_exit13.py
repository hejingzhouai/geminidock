#!/usr/bin/env python3
"""T227 问题2（空闲槽误退 13 / invalid_convs / model 切错污槽 / --no-new-conv 死等）回归测试。

全程使用 tempfile.TemporaryDirectory() 与隔离的 fake ax_helper，
绝不触碰真实 /tmp/gemini-app-run-state 或 ~/.gemini。
"""

import json
import os
import stat
import subprocess
import tempfile
import time
import unittest
from pathlib import Path


WT_DIR = Path(__file__).resolve().parent
CLI_BIN = WT_DIR / "gemini-app-run"

FAKE_HELPER_PY = r'''#!/usr/bin/env python3
import json
import os
import sys
from pathlib import Path


def parse_args(argv):
    cmd = argv[1] if len(argv) > 1 else ""
    opts = {}
    multi = {"--preferred-conv": [], "--exclude-conv": []}
    flags = set()
    i = 2
    while i < len(argv):
        tok = argv[i]
        if tok in multi and i + 1 < len(argv):
            multi[tok].append(argv[i + 1])
            i += 2
        elif tok.startswith("--") and i + 1 < len(argv) and not argv[i + 1].startswith("--"):
            opts[tok] = argv[i + 1]
            i += 2
        else:
            flags.add(tok)
            i += 1
    return cmd, opts, multi, flags


def log_call(rec):
    log_path = os.environ.get("FAKE_HELPER_LOG", "")
    if log_path:
        with open(log_path, "a", encoding="utf-8") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")


def next_counter(name):
    cpath = Path(os.environ["FAKE_COUNTER_FILE"])
    data = {}
    if cpath.exists():
        try:
            data = json.loads(cpath.read_text(encoding="utf-8"))
        except Exception:
            data = {}
    data[name] = int(data.get(name, 0)) + 1
    cpath.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    return data[name]


def main():
    cmd, opts, multi, flags = parse_args(sys.argv)
    connected = [os.path.realpath(p) for p in json.loads(os.environ.get("FAKE_CONNECTED_FOLDERS", "[]"))]
    conv_status_map = json.loads(os.environ.get("FAKE_CONV_STATUS_BY_ID", "{}"))
    # Allow dynamically created convs to be tracked across subprocess calls
    created_file = Path(os.environ["FAKE_CREATED_CONVS_FILE"])
    created_convs = set()
    if created_file.exists():
        try:
            created_convs = set(json.loads(created_file.read_text(encoding="utf-8")))
        except Exception:
            created_convs = set()

    if cmd == "resolve-mount":
        target = os.path.realpath(opts.get("--dir", ""))
        mount_dir = ""
        mode = "unconnected"
        for root in connected:
            if target == root:
                mount_dir = root
                mode = "exact"
                break
            if target.startswith(root + os.sep):
                mount_dir = root
                mode = "parent"
                break
        resp = {"ok": True, "folder_mode": mode, "mount_dir": mount_dir, "target_dir": target}
        log_call({"cmd": cmd, "target": target, "resp": resp})
        print(json.dumps(resp, ensure_ascii=False))
        return 0

    if cmd == "conv-status":
        cid = opts.get("--conv-id", "")
        st = conv_status_map.get(cid)
        if st is None and cid in created_convs:
            st = "idle"
        if st is None:
            st = "idle"
        if st == "not_found":
            resp = {
                "ok": True,
                "gemini_running": True,
                "conv_id": cid,
                "conv_found": False,
                "status": "unknown",
                "still_running": False,
                "needs_attention": False,
                "has_new_message": False,
            }
        elif st == "needs_attention":
            resp = {
                "ok": True,
                "gemini_running": True,
                "conv_id": cid,
                "conv_found": True,
                "status": "needs_attention",
                "still_running": False,
                "needs_attention": True,
                "has_new_message": False,
            }
        elif st == "running":
            resp = {
                "ok": True,
                "gemini_running": True,
                "conv_id": cid,
                "conv_found": True,
                "status": "running",
                "still_running": True,
                "needs_attention": False,
                "has_new_message": False,
            }
        else:
            resp = {
                "ok": True,
                "gemini_running": True,
                "conv_id": cid,
                "conv_found": True,
                "status": "idle",
                "still_running": False,
                "needs_attention": False,
                "has_new_message": True,
            }
        log_call({"cmd": cmd, "conv_id": cid, "status": st})
        print(json.dumps(resp, ensure_ascii=False))
        return 0

    if cmd == "probe-status":
        cid = opts.get("--conv-id", "")
        resp = {
            "ok": True,
            "conv_id": cid,
            "conv_found": True,
            "status": "idle",
            "still_running": False,
            "needs_attention": False,
            "has_new_message": True,
            "reply_text": "DONE",
        }
        log_call({"cmd": cmd, "conv_id": cid})
        print(json.dumps(resp, ensure_ascii=False))
        return 0

    if cmd == "delete-conv":
        cid = opts.get("--conv-id", "")
        log_call({"cmd": cmd, "conv_id": cid})
        print(json.dumps({"ok": True, "conv_id": cid, "deleted": True}, ensure_ascii=False))
        return 0

    if cmd == "dispatch":
        call_no = next_counter("dispatch")
        preferred = multi["--preferred-conv"]
        excluded = multi["--exclude-conv"]
        allow_folder_menu = "--allow-folder-menu" in flags
        fresh = "--fresh" in flags
        model = opts.get("--model", "")
        target_dir = opts.get("--dir", "")
        mount_dir = opts.get("--mount-dir", target_dir)

        def write_done_result():
            gt = Path(target_dir) / ".gemini-task"
            if gt.is_dir():
                for sub in sorted(gt.iterdir(), reverse=True):
                    if sub.is_dir() and not (sub / "result.md").exists():
                        (sub / "result.md").write_text("ok\nDONE\n", encoding="utf-8")
                        break

        log_rec = {
            "cmd": "dispatch",
            "call_no": call_no,
            "preferred_convs": preferred,
            "excluded_convs": excluded,
            "allow_folder_menu": allow_folder_menu,
            "fresh": fresh,
            "model": model,
            "mount_dir": mount_dir,
        }

        scenario = os.environ.get("FAKE_SCENARIO", "")

        if scenario == "ghost_then_serial_neon":
            write_done_result()
            if call_no == 1:
                cid = "sidebar.conversation.c_new001"
                created_convs.add(cid)
                created_file.write_text(json.dumps(sorted(created_convs)), encoding="utf-8")
                resp = {
                    "ok": True,
                    "conv_id": cid,
                    "mount_dir": mount_dir,
                    "dispatch_mode": "new_menu",
                    "model_tier": model or "Neon",
                    "model_changed": bool(model),
                    "model_readable": True,
                }
                log_rec["resp"] = resp
                log_call(log_rec)
                print(json.dumps(resp, ensure_ascii=False))
                return 0
            else:
                cid = preferred[0] if preferred else "sidebar.conversation.c_new001"
                resp = {
                    "ok": True,
                    "conv_id": cid,
                    "mount_dir": mount_dir,
                    "dispatch_mode": "reuse",
                    "model_tier": model or "Neon",
                    "model_changed": False,
                    "model_readable": True,
                }
                log_rec["resp"] = resp
                log_call(log_rec)
                print(json.dumps(resp, ensure_ascii=False))
                return 0

        if scenario == "invalid_convs_with_healthy":
            write_done_result()
            if call_no == 1:
                resp = {
                    "ok": True,
                    "conv_id": "sidebar.conversation.c_good1",
                    "mount_dir": mount_dir,
                    "dispatch_mode": "reuse",
                    "invalid_convs": [
                        "sidebar.conversation.c_bad1",
                        "sidebar.conversation.c_bad2",
                    ],
                }
            else:
                cid = preferred[0] if preferred else "sidebar.conversation.c_good1"
                resp = {
                    "ok": True,
                    "conv_id": cid,
                    "mount_dir": mount_dir,
                    "dispatch_mode": "reuse",
                }
            log_rec["resp"] = resp
            log_call(log_rec)
            print(json.dumps(resp, ensure_ascii=False))
            return 0

        if scenario == "no_new_conv_zero_busy":
            resp = {
                "ok": False,
                "code": 13,
                "dispatch_mode": "reuse_failed",
                "pool_all_busy": False,
                "error": "无可用空闲复用槽位（未允许新建对话）",
            }
            log_rec["resp"] = resp
            log_call(log_rec)
            print(json.dumps(resp, ensure_ascii=False))
            return 13

        if scenario == "no_new_conv_busy_then_free":
            if call_no == 1:
                resp = {
                    "ok": False,
                    "code": 13,
                    "dispatch_mode": "reuse_failed",
                    "pool_all_busy": True,
                    "error": "所有复用槽位均在忙（pool_all_busy）",
                }
                log_rec["resp"] = resp
                log_call(log_rec)
                print(json.dumps(resp, ensure_ascii=False))
                return 13
            else:
                write_done_result()
                cid = preferred[0] if preferred else "sidebar.conversation.c_busy1"
                resp = {
                    "ok": True,
                    "conv_id": cid,
                    "mount_dir": mount_dir,
                    "dispatch_mode": "reuse",
                }
                log_rec["resp"] = resp
                log_call(log_rec)
                print(json.dumps(resp, ensure_ascii=False))
                return 0

        if scenario == "model_switch_fail_exit14":
            cid = preferred[0] if preferred else "sidebar.conversation.c_healthy"
            resp = {
                "ok": False,
                "code": 14,
                "conv_id": cid,
                "dispatch_mode": "reuse",
                "model_changed": False,
                "available_models": ["Fast", "Thinking", "Pro", "Neon"],
                "error": f"模型切换失败：未找到目标模型 {model}",
            }
            log_rec["resp"] = resp
            log_call(log_rec)
            print(json.dumps(resp, ensure_ascii=False))
            return 14

        resp = {"ok": False, "code": 13, "error": f"unknown scenario: {scenario}"}
        log_rec["resp"] = resp
        log_call(log_rec)
        print(json.dumps(resp, ensure_ascii=False))
        return 13

    print(json.dumps({"ok": True, "cmd": cmd}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
'''


class TestT227IdleExit13(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="t227_idle_exit13_")
        self.root = Path(self._tmp.name)
        self.state_dir = self.root / "state"
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.tasks_base = self.root / "gemini_tasks"
        self.tasks_base.mkdir(parents=True, exist_ok=True)
        self.parent_a = self.root / "workspace_parent"
        self.child_a = self.parent_a / "proj_sub"
        self.child_a.mkdir(parents=True, exist_ok=True)
        self.brief = self.child_a / "brief.md"
        self.brief.write_text("测试任务简报\n", encoding="utf-8")

        self.helper_bin = self.root / "fake_ax_helper.py"
        self.helper_bin.write_text(FAKE_HELPER_PY, encoding="utf-8")
        self.helper_bin.chmod(self.helper_bin.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

        self.log_file = self.root / "helper.log.jsonl"
        self.counter_file = self.root / "counter.json"
        self.created_convs_file = self.root / "created_convs.json"

    def tearDown(self):
        self._tmp.cleanup()

    def _base_env(self, extra=None):
        env = os.environ.copy()
        for k in list(env.keys()):
            if k.startswith("GEMINI_APP_") or k.startswith("FAKE_"):
                env.pop(k, None)
        env.update({
            "GEMINI_APP_RUN_STATE_DIR": str(self.state_dir),
            "GEMINI_APP_RUN_HELPER_BIN": str(self.helper_bin),
            "GEMINI_APP_RUN_TASKS_BASE_DIR": str(self.tasks_base),
            "GEMINI_APP_RUN_HID_IDLE_SEC": "0",
            "GEMINI_APP_RUN_SKIP_PID_CMD_CHECK": "1",
            "GEMINI_APP_RUN_RESERVE_SEC": "0",
            "GEMINI_APP_RUN_AUTO_DELETE_CONVS": "0",
            "FAKE_HELPER_LOG": str(self.log_file),
            "FAKE_COUNTER_FILE": str(self.counter_file),
            "FAKE_CREATED_CONVS_FILE": str(self.created_convs_file),
            "FAKE_CONNECTED_FOLDERS": json.dumps([str(self.parent_a)]),
        })
        if extra:
            env.update(extra)
        return env

    def _read_logs(self):
        if not self.log_file.exists():
            return []
        return [
            json.loads(line)
            for line in self.log_file.read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]

    def _write_pool(self, convs):
        pool_file = self.state_dir / "conv_pool.json"
        pool_file.write_text(json.dumps({"conversations": convs}, ensure_ascii=False), encoding="utf-8")
        return pool_file

    def _read_pool(self):
        pool_file = self.state_dir / "conv_pool.json"
        if not pool_file.exists():
            return {}
        return json.loads(pool_file.read_text(encoding="utf-8")).get("conversations", {})

    def test_1_ghost_idle_slots_auto_pruned_new_with_model_and_serial_reuses(self):
        """场景1：3 个 ghost idle 槽（busy=0）自动清理并带 --model Neon 新建，终态后串行 --model Neon 干净复用不退 13。"""
        mount = os.path.realpath(str(self.parent_a))
        ghosts = [
            "sidebar.conversation.c_ghost_001",
            "sidebar.conversation.c_ghost_002",
            "sidebar.conversation.c_ghost_003",
        ]
        self._write_pool({
            gid: {
                "mount_dir": mount,
                "status": "idle",
                "busy_pid": 0,
                "task_id": "",
                "turns": 1,
                "last_used_ts": 100.0 + idx,
                "last_done": True,
                "last_outcome": "done",
            }
            for idx, gid in enumerate(ghosts)
        })

        env = self._base_env({
            "FAKE_SCENARIO": "ghost_then_serial_neon",
            "FAKE_CONV_STATUS_BY_ID": json.dumps({gid: "not_found" for gid in ghosts}),
        })

        # 第一次派发：应自动清除 3 个 ghost 槽，带 --model Neon 走新建
        t0 = time.monotonic()
        p1 = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
             "--model", "Neon", "--wait-slot", "30", "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p1.returncode, 0, (p1.stdout, p1.stderr))
        self.assertLess(time.monotonic() - t0, 15.0)
        self.assertNotIn("进入等待队列", p1.stderr)

        dispatches_1 = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches_1), 1, dispatches_1)
        self.assertEqual(dispatches_1[0]["model"], "Neon")
        self.assertEqual(dispatches_1[0]["preferred_convs"], [])
        self.assertTrue(dispatches_1[0]["allow_folder_menu"])

        pool_after_1 = self._read_pool()
        for gid in ghosts:
            self.assertNotIn(gid, pool_after_1)
        self.assertIn("sidebar.conversation.c_new001", pool_after_1)
        self.assertEqual(pool_after_1["sidebar.conversation.c_new001"]["status"], "idle")
        self.assertTrue(pool_after_1["sidebar.conversation.c_new001"]["last_done"])

        # 第二次串行派发：复用 c_new001 并透传 --model Neon，不退 13
        p2 = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
             "--model", "Neon", "--wait-slot", "30", "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p2.returncode, 0, (p2.stdout, p2.stderr))
        dispatches_all = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches_all), 2, dispatches_all)
        self.assertEqual(dispatches_all[1]["model"], "Neon")
        self.assertEqual(dispatches_all[1]["preferred_convs"], ["sidebar.conversation.c_new001"])

    def test_2_reuse_ok_with_invalid_convs_marks_dirty_pool_status_and_skips_next(self):
        """场景2：2 个 bad invalid_convs + 1 个 healthy 槽，code=0 成功复用时将 bad 槽标脏，pool-status 展示不可复用，下次跳过 bad 槽。"""
        mount = os.path.realpath(str(self.parent_a))
        bad1 = "sidebar.conversation.c_bad1"
        bad2 = "sidebar.conversation.c_bad2"
        good1 = "sidebar.conversation.c_good1"
        self._write_pool({
            bad1: {
                "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                "turns": 1, "last_used_ts": 300.0, "last_done": True, "last_outcome": "done",
            },
            bad2: {
                "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                "turns": 1, "last_used_ts": 200.0, "last_done": True, "last_outcome": "done",
            },
            good1: {
                "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                "turns": 1, "last_used_ts": 100.0, "last_done": True, "last_outcome": "done",
            },
        })

        env = self._base_env({
            "FAKE_SCENARIO": "invalid_convs_with_healthy",
            "FAKE_CONV_STATUS_BY_ID": json.dumps({bad1: "idle", bad2: "idle", good1: "idle"}),
            "GEMINI_APP_RUN_MAX_IDLE_PER_MOUNT": "5",
        })

        # 第一次派发：单次 dispatch 成功，同时返回 invalid_convs=[bad1, bad2]
        p1 = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
             "--wait-slot", "30", "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p1.returncode, 0, (p1.stdout, p1.stderr))
        dispatches_1 = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches_1), 1, dispatches_1)

        pool_after_1 = self._read_pool()
        for bad in (bad1, bad2):
            self.assertIs(pool_after_1[bad]["last_done"], False)
            self.assertEqual(pool_after_1[bad]["last_outcome"], "mount_mismatch")
        self.assertIs(pool_after_1[good1]["last_done"], True)
        self.assertEqual(pool_after_1[good1]["status"], "idle")

        # pool-status 必须展示 不可复用=mount_mismatch，且健康槽不带该标记
        ps = subprocess.run(
            [str(CLI_BIN), "pool-status"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(ps.returncode, 0, (ps.stdout, ps.stderr))
        lines = ps.stdout.splitlines()
        bad1_line = next((l for l in lines if bad1 in l), "")
        bad2_line = next((l for l in lines if bad2 in l), "")
        good1_line = next((l for l in lines if good1 in l), "")
        self.assertIn("不可复用=mount_mismatch", bad1_line)
        self.assertIn("不可复用=mount_mismatch", bad2_line)
        self.assertTrue(good1_line)
        self.assertNotIn("不可复用=", good1_line)

        # 下次派发应跳过 bad1/bad2，仅选中 healthy 槽 good1
        p2 = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
             "--wait-slot", "30", "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p2.returncode, 0, (p2.stdout, p2.stderr))
        dispatches_all = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches_all), 2, dispatches_all)
        self.assertEqual(dispatches_all[1]["preferred_convs"], [good1])

    def test_3_no_new_conv_zero_busy_fails_fast_without_30min_queue(self):
        """场景3：--no-new-conv / GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0 且 busy=0（空池 & 全 needs_attention）在 30 分钟 wait-slot 下毫秒级快速退 13。"""
        mount = os.path.realpath(str(self.parent_a))

        # 子场景 A：空池 + --no-new-conv + GEMINI_APP_RUN_WAIT_SLOT_MIN=30
        self._write_pool({})
        env_empty = self._base_env({
            "FAKE_SCENARIO": "no_new_conv_zero_busy",
            "GEMINI_APP_RUN_WAIT_SLOT_MIN": "30",
        })
        t0 = time.monotonic()
        p_empty = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
             "--no-new-conv", "--timeout", "1", "--poll", "0.2"],
            env=env_empty, capture_output=True, text=True,
        )
        elapsed_empty = time.monotonic() - t0
        self.assertEqual(p_empty.returncode, 13, (p_empty.stdout, p_empty.stderr))
        self.assertLess(elapsed_empty, 5.0, f"空池不应进入 30 分钟排队，耗时 {elapsed_empty:.2f}s")
        self.assertNotIn("进入等待队列", p_empty.stderr)
        self.assertIn("prepare-pool", p_empty.stderr)
        dispatches_empty = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches_empty), 1, dispatches_empty)

        # 子场景 B：全 needs_attention（busy=0）+ GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0 + GEMINI_APP_RUN_WAIT_SLOT_MIN=30
        self.log_file.unlink(missing_ok=True)
        self.counter_file.unlink(missing_ok=True)
        na1 = "sidebar.conversation.c_na1"
        na2 = "sidebar.conversation.c_na2"
        self._write_pool({
            na1: {
                "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                "turns": 1, "last_used_ts": 100.0, "last_done": True, "last_outcome": "done",
            },
            na2: {
                "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                "turns": 1, "last_used_ts": 110.0, "last_done": True, "last_outcome": "done",
            },
        })
        env_na = self._base_env({
            "FAKE_SCENARIO": "no_new_conv_zero_busy",
            "GEMINI_APP_RUN_ALLOW_FOLDER_MENU": "0",
            "GEMINI_APP_RUN_WAIT_SLOT_MIN": "30",
            "FAKE_CONV_STATUS_BY_ID": json.dumps({na1: "needs_attention", na2: "needs_attention"}),
        })
        t1 = time.monotonic()
        p_na = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
             "--timeout", "1", "--poll", "0.2"],
            env=env_na, capture_output=True, text=True,
        )
        elapsed_na = time.monotonic() - t1
        self.assertEqual(p_na.returncode, 13, (p_na.stdout, p_na.stderr))
        self.assertLess(elapsed_na, 5.0, f"全 needs_attention 不应进入 30 分钟排队，耗时 {elapsed_na:.2f}s")
        self.assertNotIn("进入等待队列", p_na.stderr)
        self.assertIn("prepare-pool", p_na.stderr)
        dispatches_na = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches_na), 1, dispatches_na)

    def test_4_no_new_conv_with_real_busy_enters_queue_and_dispatches_when_free(self):
        """场景4：--no-new-conv 且存在真实 busy（pool_all_busy=True）时，仍进入有界等待队列并在槽位空闲后成功派发。"""
        mount = os.path.realpath(str(self.parent_a))
        slot1 = "sidebar.conversation.c_busy1"
        self._write_pool({
            slot1: {
                "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                "turns": 1, "last_used_ts": 100.0, "last_done": True, "last_outcome": "done",
            },
        })
        env = self._base_env({
            "FAKE_SCENARIO": "no_new_conv_busy_then_free",
            "FAKE_CONV_STATUS_BY_ID": json.dumps({slot1: "idle"}),
            "GEMINI_APP_RUN_WAIT_SLOT_POLL_SEC": "0.1",
            "GEMINI_APP_RUN_WAIT_SLOT_HEARTBEAT_SEC": "0.15",
        })
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
             "--no-new-conv", "--wait-slot", "1", "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        self.assertIn("进入等待队列", p.stderr)
        dispatches = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches), 2, dispatches)
        self.assertTrue(all(not d["allow_folder_menu"] for d in dispatches))

    def test_5_model_switch_fail_exit14_preserves_healthy_slot_no_redispatch(self):
        """场景5：--model NonExistent 在 reuse 时返回 code=14 + available_models，退 14 且原健康槽保持 last_done=True、仅 1 次 dispatch 不重派。"""
        mount = os.path.realpath(str(self.parent_a))
        healthy = "sidebar.conversation.c_healthy"
        self._write_pool({
            healthy: {
                "mount_dir": mount,
                "status": "idle",
                "busy_pid": 0,
                "task_id": "",
                "turns": 2,
                "last_used_ts": 500.0,
                "last_done": True,
                "last_outcome": "done",
            },
        })
        env = self._base_env({
            "FAKE_SCENARIO": "model_switch_fail_exit14",
            "FAKE_CONV_STATUS_BY_ID": json.dumps({healthy: "idle"}),
        })
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
             "--model", "NonExistent", "--wait-slot", "30", "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 14, (p.stdout, p.stderr))
        self.assertIn("NonExistent", p.stderr)

        logs = self._read_logs()
        dispatches = [r for r in logs if r["cmd"] == "dispatch"]
        deletes = [r for r in logs if r["cmd"] == "delete-conv"]
        self.assertEqual(len(dispatches), 1, dispatches)
        self.assertFalse(dispatches[0]["fresh"])
        self.assertEqual(deletes, [], f"模型切换失败不应删除健康槽: {deletes}")

        pool_after = self._read_pool()
        self.assertIn(healthy, pool_after)
        self.assertEqual(pool_after[healthy]["status"], "idle")
        self.assertIs(pool_after[healthy]["last_done"], True)
        self.assertEqual(pool_after[healthy]["last_outcome"], "done")


if __name__ == "__main__":
    unittest.main()
