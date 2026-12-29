#!/usr/bin/env python3
"""Unit tests for mcp_server.py concurrent non-blocking dispatch, model/timeout_min, and status(task_id)."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

import mcp_server


MOCK_CLI_BODY = """import json
import os
import sys
import time
from pathlib import Path

args = sys.argv[1:]
if args and args[0] == "status":
    print("mock status ok")
    sys.exit(0)

def arg_val(flag, default=""):
    if flag in args:
        idx = args.index(flag)
        if idx + 1 < len(args):
            return args[idx + 1]
    return default

brief_path = arg_val("--brief")
brief_text = Path(brief_path).read_text(encoding="utf-8")
state_dir = Path(os.environ["TEST_STATE_DIR"])
res_file = Path(os.environ["TEST_WORK_DIR"]) / f"result-{os.getpid()}.md"

if "FAIL_FAST" in brief_text:
    sys.stderr.write("mock error exit 13\\n")
    sys.exit(13)

model_val = arg_val("--model")
timeout_val = arg_val("--timeout")
fresh_flag = "--fresh" in args
wait_slot_val = arg_val("--wait-slot", "UNSET")

task_id = f"T-{os.getpid()}"
task_path = state_dir / "tasks" / f"{task_id}-{os.getpid()}.json"
meta = {
    "task_id": task_id,
    "pid": os.getpid(),
    "status": "running",
    "conv_id": "conv.mock.123",
    "dir": os.environ["TEST_WORK_DIR"],
    "result_path": str(res_file),
    "model_tier": model_val,
    "timeout": timeout_val,
    "brief_path": brief_path,
}
task_path.write_text(json.dumps(meta), encoding="utf-8")

if "SLOW" in brief_text:
    time.sleep(1.5)

if "NOISY_STDERR" in brief_text:
    sys.stderr.write("[gemini-app-run] 模拟尾部 stderr 日志\\n")

res_file.write_text(f"状态: ok\\nmodel={model_val}\\ntimeout={timeout_val}\\nfresh={int(fresh_flag)}\\nwait_slot={wait_slot_val}\\n\\n## 结果\\nMock OK\\n\\nDONE\\n", encoding="utf-8")
meta["status"] = "done"
task_path.write_text(json.dumps(meta), encoding="utf-8")
print(str(res_file))
"""


class McpServerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="test-geminidock-mcp-"))
        self.state_dir = self.tmp / "state"
        (self.state_dir / "tasks").mkdir(parents=True)
        self.mock_bin = self.tmp / "mock-gemini-app-run"
        self.mock_bin.write_text(f"#!{sys.executable}\n{MOCK_CLI_BODY}", encoding="utf-8")
        self.mock_bin.chmod(0o755)

        self.orig_cli = mcp_server.CLI_BIN
        self.orig_state = mcp_server.STATE_DIR
        self.orig_probe = mcp_server.BACKGROUND_PROBE_SECONDS
        self.orig_env = (os.environ.get("TEST_STATE_DIR"), os.environ.get("TEST_WORK_DIR"))

        mcp_server.CLI_BIN = self.mock_bin
        mcp_server.STATE_DIR = self.state_dir
        mcp_server.BACKGROUND_PROBE_SECONDS = 0.8
        os.environ["TEST_STATE_DIR"] = str(self.state_dir)
        os.environ["TEST_WORK_DIR"] = str(self.tmp)

    def tearDown(self) -> None:
        mcp_server.CLI_BIN = self.orig_cli
        mcp_server.STATE_DIR = self.orig_state
        mcp_server.BACKGROUND_PROBE_SECONDS = self.orig_probe
        for k, v in zip(("TEST_STATE_DIR", "TEST_WORK_DIR"), self.orig_env):
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_tools_list_schema(self) -> None:
        resp = mcp_server.handle_request({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        tools_by_name = {t["name"]: t for t in resp["result"]["tools"]}
        tools = {name: set(t["inputSchema"]["properties"].keys()) for name, t in tools_by_name.items()}
        self.assertEqual(set(tools.keys()), {"dispatch", "followup", "status"})
        self.assertTrue({"dir", "brief_text", "timeout", "timeout_min", "model", "fresh", "wait_slot_minutes", "background", "wait_seconds"}.issubset(tools["dispatch"]))
        self.assertTrue({"conv_id", "dir", "text", "timeout", "timeout_min", "model", "background", "wait_seconds"}.issubset(tools["followup"]))
        self.assertNotIn("fresh", tools["followup"])
        self.assertNotIn("wait_slot_minutes", tools["followup"])
        self.assertTrue({"all", "task_id"}.issubset(tools["status"]))
        fresh_prop = tools_by_name["dispatch"]["inputSchema"]["properties"]["fresh"]
        self.assertEqual(fresh_prop.get("type"), "boolean")
        self.assertIs(fresh_prop.get("default"), False)
        self.assertNotIn("fresh", tools_by_name["dispatch"]["inputSchema"]["required"])
        ws_prop = tools_by_name["dispatch"]["inputSchema"]["properties"]["wait_slot_minutes"]
        self.assertEqual(ws_prop.get("type"), "integer")
        self.assertEqual(ws_prop.get("default"), 30)
        self.assertNotIn("wait_slot_minutes", tools_by_name["dispatch"]["inputSchema"]["required"])

    def test_sync_fast_task_returns_done(self) -> None:
        res = mcp_server._run_dispatch(str(self.tmp), "FAST_TASK", 5, wait_seconds=5)
        self.assertFalse(res.get("isError"))
        data = json.loads(res["content"][0]["text"])
        self.assertEqual(data["status"], "done")
        self.assertEqual(data["conv_id"], "conv.mock.123")
        self.assertIn("Mock OK", data["result"])

    def test_sync_wait_seconds_hands_off_without_killing(self) -> None:
        res = mcp_server._run_dispatch(str(self.tmp), "SLOW_SYNC", 5, wait_seconds=0.4)
        self.assertFalse(res.get("isError"))
        data = json.loads(res["content"][0]["text"])
        self.assertEqual(data["status"], "running")
        self.assertTrue(data["task_id"].startswith("T-"))

        time.sleep(1.8)
        st = json.loads(mcp_server._run_status(task_id=data["task_id"])["content"][0]["text"])
        self.assertEqual(st["status"], "done")
        self.assertIn("Mock OK", st["result"])

    def test_background_dispatch_and_status_lookup(self) -> None:
        res = mcp_server._run_dispatch(str(self.tmp), "SLOW_BG", 5, background=True)
        self.assertFalse(res.get("isError"))
        data = json.loads(res["content"][0]["text"])
        self.assertEqual(data["status"], "running")
        self.assertGreater(data["pid"], 0)

        time.sleep(1.8)
        by_tid = json.loads(mcp_server._run_status(task_id=data["task_id"])["content"][0]["text"])
        by_pid = json.loads(mcp_server._run_status(task_id=str(data["pid"]))["content"][0]["text"])
        self.assertEqual(by_tid["status"], "done")
        self.assertEqual(by_pid["task_id"], data["task_id"])
        self.assertIn("Mock OK", by_tid["result"])

    def test_background_captures_fast_failure(self) -> None:
        res = mcp_server._run_dispatch(str(self.tmp), "FAIL_FAST", 5, background=True)
        self.assertTrue(res.get("isError"), res)
        self.assertIn("exit 13", res["content"][0]["text"])

    def test_status_missing_task_id_returns_error(self) -> None:
        res = mcp_server._run_status(task_id="non-existent-task-id")
        self.assertTrue(res.get("isError"))

    def test_model_and_timeout_min_and_stderr_isolation(self) -> None:
        resp = mcp_server.handle_request(
            {
                "jsonrpc": "2.0",
                "id": 9,
                "method": "tools/call",
                "params": {
                    "name": "dispatch",
                    "arguments": {
                        "dir": str(self.tmp),
                        "brief_text": "FAST_TASK NOISY_STDERR",
                        "timeout": 99,
                        "timeout_min": 22,
                        "model": "Neon",
                        "wait_seconds": 5,
                    },
                },
            }
        )
        res = resp["result"]
        self.assertFalse(res.get("isError"), res)
        data = json.loads(res["content"][0]["text"])
        self.assertEqual(data["status"], "done")
        self.assertEqual(data.get("model_tier"), "Neon")
        self.assertIn("model=Neon", data["result"])
        self.assertIn("timeout=22.0", data["result"])
        self.assertIn("Mock OK", data["result"])

    def test_same_second_background_dispatches_do_not_clobber_files(self) -> None:
        mcp_server.BACKGROUND_PROBE_SECONDS = 0.2
        r1 = mcp_server._run_dispatch(str(self.tmp), "SLOW_ONE", 5, background=True)
        r2 = mcp_server._run_dispatch(str(self.tmp), "SLOW_TWO", 5, background=True)
        d1 = json.loads(r1["content"][0]["text"])
        d2 = json.loads(r2["content"][0]["text"])
        self.assertEqual(d1["status"], "running")
        self.assertEqual(d2["status"], "running")
        self.assertNotEqual(d1["log_path"], d2["log_path"])
        self.assertNotEqual(d1["pid"], d2["pid"])
        time.sleep(1.8)

    def test_concurrent_status_not_blocked_by_long_dispatch_on_same_stdio_pipe(self) -> None:
        """Issue #5: 同一 stdio 连接上，长时 dispatch 等待期间发来的 status 必须立即返回而不排队阻塞。"""
        mcp_script = Path(__file__).resolve().parent / "mcp_server.py"
        env = os.environ.copy()
        env["GEMINI_APP_RUN_BIN"] = str(self.mock_bin)
        env["GEMINI_APP_RUN_STATE_DIR"] = str(self.state_dir)
        env["TEST_STATE_DIR"] = str(self.state_dir)
        env["TEST_WORK_DIR"] = str(self.tmp)

        proc = subprocess.Popen(
            [sys.executable, str(mcp_script)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        try:
            assert proc.stdin is not None and proc.stdout is not None
            proc.stdin.write(
                json.dumps(
                    {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "initialize",
                        "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}},
                    }
                )
                + "\n"
            )
            proc.stdin.flush()
            init_resp = json.loads(proc.stdout.readline())
            self.assertEqual(init_resp["id"], 1)

            t0 = time.monotonic()
            proc.stdin.write(
                json.dumps(
                    {
                        "jsonrpc": "2.0",
                        "id": 2,
                        "method": "tools/call",
                        "params": {
                            "name": "dispatch",
                            "arguments": {"dir": str(self.tmp), "brief_text": "SLOW_CONCURRENT", "wait_seconds": 5},
                        },
                    }
                )
                + "\n"
            )
            proc.stdin.write(
                json.dumps(
                    {
                        "jsonrpc": "2.0",
                        "id": 3,
                        "method": "tools/call",
                        "params": {"name": "status", "arguments": {"all": False}},
                    }
                )
                + "\n"
            )
            proc.stdin.flush()

            first_msg = json.loads(proc.stdout.readline())
            t_first = time.monotonic() - t0
            second_msg = json.loads(proc.stdout.readline())
            t_second = time.monotonic() - t0

            # status (id=3) 必须抢在 1.5s 的 dispatch (id=2) 完成前返回
            self.assertEqual(first_msg["id"], 3, (first_msg, second_msg))
            self.assertLess(t_first, 0.8, f"status took too long: {t_first:.2f}s")
            self.assertEqual(second_msg["id"], 2)
            self.assertGreaterEqual(t_second, 1.3)
            self.assertEqual(json.loads(second_msg["result"]["content"][0]["text"])["status"], "done")
        finally:
            try:
                if proc.stdin:
                    proc.stdin.close()
            except Exception:
                pass
            proc.wait(timeout=5)
            for s in (proc.stdout, proc.stderr):
                if s:
                    s.close()

    def test_status_marks_dead_pid_as_exited(self) -> None:
        # 使用已退出子进程 PID 模拟后台轮询进程异常中止
        dead_proc = subprocess.Popen([sys.executable, "-c", "pass"])
        dead_proc.wait(timeout=5)
        task_path = self.state_dir / "tasks" / f"T-dead-{dead_proc.pid}.json"
        task_path.write_text(
            json.dumps(
                {
                    "task_id": "T-dead",
                    "pid": dead_proc.pid,
                    "status": "running",
                    "conv_id": "conv.dead.1",
                    "dir": str(self.tmp),
                }
            ),
            encoding="utf-8",
        )
        res = mcp_server._run_status(task_id="T-dead")
        self.assertFalse(res.get("isError"), res)
        data = json.loads(res["content"][0]["text"])
        self.assertEqual(data["status"], "exited")
        self.assertIn("异常退出", data["error"])

    def test_null_optional_params_and_missing_required_params(self) -> None:
        # 可选参数显式传 null 时应回退默认值而非抛 TypeError；status(task_id=null) 应走全量状态而非搜 "None"
        resp_ok = mcp_server.handle_request(
            {
                "jsonrpc": "2.0",
                "id": 21,
                "method": "tools/call",
                "params": {
                    "name": "dispatch",
                    "arguments": {
                        "dir": str(self.tmp),
                        "brief_text": "FAST_TASK",
                        "timeout": None,
                        "timeout_min": None,
                        "wait_seconds": None,
                        "model": None,
                    },
                },
            }
        )
        self.assertIn("result", resp_ok, resp_ok)
        self.assertFalse(resp_ok["result"].get("isError"), resp_ok)
        data = json.loads(resp_ok["result"]["content"][0]["text"])
        self.assertEqual(data["status"], "done")
        self.assertIn("timeout=15.0", data["result"])

        st_null = mcp_server.handle_request(
            {
                "jsonrpc": "2.0",
                "id": 22,
                "method": "tools/call",
                "params": {"name": "status", "arguments": {"task_id": None}},
            }
        )
        self.assertFalse(st_null["result"].get("isError"), st_null)
        self.assertIn("mock status ok", st_null["result"]["content"][0]["text"])

        # 缺失必填参数应返回 JSON-RPC -32602 Invalid params，而不是 -32603 KeyError
        bad_req = mcp_server.handle_request(
            {
                "jsonrpc": "2.0",
                "id": 23,
                "method": "tools/call",
                "params": {"name": "dispatch", "arguments": {"dir": str(self.tmp)}},
            }
        )
        self.assertEqual(bad_req["error"]["code"], -32602, bad_req)

    def test_fresh_param_forwarding_and_default(self) -> None:
        """传 fresh=true 时命令行含 --fresh；不传或传 false/null 时不加 --fresh，保持向后兼容。"""
        resp_fresh = mcp_server.handle_request(
            {
                "jsonrpc": "2.0",
                "id": 31,
                "method": "tools/call",
                "params": {
                    "name": "dispatch",
                    "arguments": {
                        "dir": str(self.tmp),
                        "brief_text": "FAST_TASK",
                        "fresh": True,
                        "wait_seconds": 5,
                    },
                },
            }
        )
        self.assertFalse(resp_fresh["result"].get("isError"), resp_fresh)
        data_fresh = json.loads(resp_fresh["result"]["content"][0]["text"])
        self.assertEqual(data_fresh["status"], "done")
        self.assertIn("fresh=1", data_fresh["result"])

        resp_followup_fresh = mcp_server.handle_request(
            {
                "jsonrpc": "2.0",
                "id": 32,
                "method": "tools/call",
                "params": {
                    "name": "followup",
                    "arguments": {
                        "conv_id": "conv.mock.123",
                        "dir": str(self.tmp),
                        "text": "FAST_TASK",
                        "fresh": True,
                        "wait_seconds": 5,
                    },
                },
            }
        )
        self.assertFalse(resp_followup_fresh["result"].get("isError"), resp_followup_fresh)
        data_followup_fresh = json.loads(resp_followup_fresh["result"]["content"][0]["text"])
        self.assertIn("fresh=0", data_followup_fresh["result"])

        for req_id, extra_args in ((33, {}), (34, {"fresh": False}), (35, {"fresh": None})):
            args = {"dir": str(self.tmp), "brief_text": "FAST_TASK", "wait_seconds": 5}
            args.update(extra_args)
            resp_default = mcp_server.handle_request(
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "method": "tools/call",
                    "params": {"name": "dispatch", "arguments": args},
                }
            )
            self.assertFalse(resp_default["result"].get("isError"), resp_default)
            data_default = json.loads(resp_default["result"]["content"][0]["text"])
            self.assertIn("fresh=0", data_default["result"])

    def test_wait_slot_minutes_forwarding_and_validation(self) -> None:
        """dispatch 透传可选整数 wait_slot_minutes 到 --wait-slot，支持 0、省略/null，非法值返回 -32602。"""
        for req_id, ws_val, expected in (
            (41, 0, "wait_slot=0"),
            (42, 15, "wait_slot=15"),
            (43, None, "wait_slot=UNSET"),
        ):
            args = {"dir": str(self.tmp), "brief_text": "FAST_TASK", "wait_seconds": 5}
            if ws_val is not None:
                args["wait_slot_minutes"] = ws_val
            else:
                args["wait_slot_minutes"] = None
            resp = mcp_server.handle_request(
                {"jsonrpc": "2.0", "id": req_id, "method": "tools/call", "params": {"name": "dispatch", "arguments": args}}
            )
            self.assertFalse(resp["result"].get("isError"), resp)
            data = json.loads(resp["result"]["content"][0]["text"])
            self.assertIn(expected, data["result"])

        for req_id, bad_val in ((44, -1), (45, True), (46, 1.5)):
            resp_bad = mcp_server.handle_request(
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "method": "tools/call",
                    "params": {
                        "name": "dispatch",
                        "arguments": {"dir": str(self.tmp), "brief_text": "FAST_TASK", "wait_slot_minutes": bad_val},
                    },
                }
            )
            self.assertEqual(resp_bad["error"]["code"], -32602, resp_bad)

    def test_status_prefix_task_id_does_not_collide_with_suffix_sibling(self) -> None:
        parent = self.tmp / "parent"
        proj_a = parent / "proj_a"
        proj_b = parent / "proj_b"
        tid_a = "20261230-010000"
        tid_b = "20261230-010000-01"
        res_a = proj_a / ".gemini-task" / tid_a / "result.md"
        res_b = proj_b / ".gemini-task" / tid_b / "result.md"
        res_a.parent.mkdir(parents=True, exist_ok=True)
        res_b.parent.mkdir(parents=True, exist_ok=True)
        res_a.write_text("RESULT_PROJ_A\nDONE\n", encoding="utf-8")
        res_b.write_text("RESULT_PROJ_B\nDONE\n", encoding="utf-8")

        task_a_path = self.state_dir / "tasks" / f"{tid_a}-1001.json"
        task_b_path = self.state_dir / "tasks" / f"{tid_b}-1002.json"
        meta_a = {
            "task_id": tid_a,
            "pid": 1001,
            "status": "done",
            "conv_id": "conv.proj_a",
            "dir": str(proj_a),
            "result_path": str(res_a),
        }
        meta_b = {
            "task_id": tid_b,
            "pid": 1002,
            "status": "done",
            "conv_id": "conv.proj_b",
            "dir": str(proj_b),
            "result_path": str(res_b),
        }
        task_a_path.write_text(json.dumps(meta_a), encoding="utf-8")
        task_b_path.write_text(json.dumps(meta_b), encoding="utf-8")

        base_ts = time.time() - 60.0
        for round_idx, (mtime_a, mtime_b) in enumerate(
            (
                (base_ts, base_ts + 20.0),
                (base_ts + 40.0, base_ts + 20.0),
                (base_ts + 40.0, base_ts + 60.0),
                (base_ts + 80.0, base_ts + 60.0),
            )
        ):
            os.utime(task_a_path, (mtime_a, mtime_a))
            os.utime(task_b_path, (mtime_b, mtime_b))

            for tid, expected_pid, expected_dir, expected_res_path, expected_marker in (
                (tid_a, 1001, str(proj_a), str(res_a), "RESULT_PROJ_A"),
                (tid_b, 1002, str(proj_b), str(res_b), "RESULT_PROJ_B"),
            ):
                resp = mcp_server._run_status(task_id=tid)
                self.assertFalse(resp.get("isError"), (round_idx, tid, resp))
                data = json.loads(resp["content"][0]["text"])
                self.assertEqual(data["task_id"], tid, (round_idx, data))
                self.assertEqual(data["pid"], expected_pid, (round_idx, data))
                self.assertEqual(data["dir"], expected_dir, (round_idx, data))
                self.assertEqual(data["result_path"], expected_res_path, (round_idx, data))
                self.assertIn(expected_marker, data["result"], (round_idx, data))

    def test_concurrent_same_second_background_dispatch_two_subdirs_on_same_stdio(self) -> None:
        parent = self.tmp / "parent"
        proj_a = parent / "proj_a"
        proj_b = parent / "proj_b"
        proj_a.mkdir(parents=True, exist_ok=True)
        proj_b.mkdir(parents=True, exist_ok=True)

        same_sec_cli = self.tmp / "mock-same-second-cli"
        same_sec_cli_body = """import fcntl
import json
import os
import sys
import time
from pathlib import Path

args = sys.argv[1:]
if args and args[0] == "status":
    print("mock status ok")
    sys.exit(0)

def arg_val(flag, default=""):
    if flag in args:
        idx = args.index(flag)
        if idx + 1 < len(args):
            return args[idx + 1]
    return default

project_dir = Path(arg_val("--dir")).resolve()
state_dir = Path(os.environ["GEMINI_APP_RUN_STATE_DIR"])
tasks_dir = state_dir / "tasks"
reg_dir = state_dir / "task_ids"
lock_file = state_dir / "task_id.lock"
tasks_dir.mkdir(parents=True, exist_ok=True)
reg_dir.mkdir(parents=True, exist_ok=True)

base = "20261230-010000"
task_root = project_dir / ".gemini-task"
task_root.mkdir(parents=True, exist_ok=True)

with lock_file.open("a+", encoding="utf-8") as lf:
    fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
    try:
        taken = {p.stem for p in reg_dir.glob(f"{base}*.id")}
        for p in tasks_dir.glob(f"{base}*.json"):
            try:
                d = json.loads(p.read_text(encoding="utf-8"))
                if isinstance(d, dict) and d.get("task_id"):
                    taken.add(str(d["task_id"]))
            except Exception:
                pass
        idx = 0
        while True:
            cand = base if idx == 0 else f"{base}-{idx:02d}"
            reg_file = reg_dir / f"{cand}.id"
            tdir = task_root / cand
            if cand in taken or reg_file.exists() or tdir.exists():
                idx += 1
                continue
            try:
                tdir.mkdir(parents=False, exist_ok=False)
            except FileExistsError:
                idx += 1
                continue
            try:
                fd = os.open(str(reg_file), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
                os.write(fd, f"{cand}\\n".encode("utf-8"))
                os.close(fd)
            except FileExistsError:
                try:
                    tdir.rmdir()
                except OSError:
                    pass
                idx += 1
                continue
            task_id = cand
            task_dir = tdir
            break
    finally:
        fcntl.flock(lf.fileno(), fcntl.LOCK_UN)

pid = os.getpid()
started_ts = time.time()
res_file = task_dir / "result.md"
task_path = tasks_dir / f"{task_id}-{pid}.json"
marker = f"MARKER_{project_dir.name}"
meta = {
    "task_id": task_id,
    "pid": pid,
    "started_ts": started_ts,
    "status": "running",
    "conv_id": f"conv.{project_dir.name}.{pid}",
    "dir": str(project_dir),
    "result_path": str(res_file),
    "elapsed_sec": 0.0,
}
res_file.write_text(f"{marker} step=0\\n", encoding="utf-8")
task_path.write_text(json.dumps(meta), encoding="utf-8")

# 持续运行超过 2.5s 的后台短检窗口，并交替重写 state 文件制造 mtime 波动
for step in range(1, 29):
    time.sleep(0.15)
    meta["elapsed_sec"] = round(time.time() - started_ts, 2)
    res_file.write_text(f"{marker} step={step}\\n", encoding="utf-8")
    task_path.write_text(json.dumps(meta), encoding="utf-8")

res_file.write_text(f"{marker} final\\nDONE\\n", encoding="utf-8")
meta["status"] = "done"
meta["elapsed_sec"] = round(time.time() - started_ts, 2)
task_path.write_text(json.dumps(meta), encoding="utf-8")
print(str(res_file))
"""
        same_sec_cli.write_text(f"#!{sys.executable}\n{same_sec_cli_body}", encoding="utf-8")
        same_sec_cli.chmod(0o755)

        mcp_script = Path(__file__).resolve().parent / "mcp_server.py"
        env = os.environ.copy()
        env["GEMINI_APP_RUN_BIN"] = str(same_sec_cli)
        env["GEMINI_APP_RUN_STATE_DIR"] = str(self.state_dir)

        proc = subprocess.Popen(
            [sys.executable, str(mcp_script)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        try:
            assert proc.stdin is not None and proc.stdout is not None
            proc.stdin.write(
                json.dumps(
                    {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "initialize",
                        "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}},
                    }
                )
                + "\n"
            )
            proc.stdin.flush()
            init_resp = json.loads(proc.stdout.readline())
            self.assertEqual(init_resp["id"], 1)

            # 同一 stdio 管道背靠背同时发送两条 background=true 的 dispatch
            proc.stdin.write(
                json.dumps(
                    {
                        "jsonrpc": "2.0",
                        "id": 10,
                        "method": "tools/call",
                        "params": {
                            "name": "dispatch",
                            "arguments": {"dir": str(proj_a), "brief_text": "TASK_A", "background": True},
                        },
                    }
                )
                + "\n"
            )
            proc.stdin.write(
                json.dumps(
                    {
                        "jsonrpc": "2.0",
                        "id": 11,
                        "method": "tools/call",
                        "params": {
                            "name": "dispatch",
                            "arguments": {"dir": str(proj_b), "brief_text": "TASK_B", "background": True},
                        },
                    }
                )
                + "\n"
            )
            proc.stdin.flush()

            dispatch_resps = {}
            for _ in range(2):
                msg = json.loads(proc.stdout.readline())
                dispatch_resps[msg["id"]] = msg

            self.assertEqual(set(dispatch_resps.keys()), {10, 11})
            self.assertFalse(dispatch_resps[10]["result"].get("isError"), dispatch_resps[10])
            self.assertFalse(dispatch_resps[11]["result"].get("isError"), dispatch_resps[11])

            d_a = json.loads(dispatch_resps[10]["result"]["content"][0]["text"])
            d_b = json.loads(dispatch_resps[11]["result"]["content"][0]["text"])

            self.assertEqual(d_a["status"], "running", d_a)
            self.assertEqual(d_b["status"], "running", d_b)
            self.assertTrue(d_a["task_id"], d_a)
            self.assertTrue(d_b["task_id"], d_b)
            self.assertEqual({d_a["task_id"], d_b["task_id"]}, {"20261230-010000", "20261230-010000-01"})
            self.assertNotEqual(d_a["pid"], d_b["pid"])
            self.assertTrue(Path(d_a["result_path"]).is_relative_to(proj_a.resolve()), d_a)
            self.assertTrue(Path(d_b["result_path"]).is_relative_to(proj_b.resolve()), d_b)

            expected = {
                d_a["task_id"]: {
                    "pid": d_a["pid"],
                    "dir": str(proj_a.resolve()),
                    "result_path": d_a["result_path"],
                    "marker": "MARKER_proj_a",
                },
                d_b["task_id"]: {
                    "pid": d_b["pid"],
                    "dir": str(proj_b.resolve()),
                    "result_path": d_b["result_path"],
                    "marker": "MARKER_proj_b",
                },
            }

            req_id = 100
            seen_running = {d_a["task_id"]: False, d_b["task_id"]: False}
            seen_done = {d_a["task_id"]: False, d_b["task_id"]: False}
            rounds = 0

            def query_status(tid: str) -> dict:
                nonlocal req_id
                req_id += 1
                proc.stdin.write(
                    json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "method": "tools/call",
                            "params": {"name": "status", "arguments": {"task_id": tid}},
                        }
                    )
                    + "\n"
                )
                proc.stdin.flush()
                raw = json.loads(proc.stdout.readline())
                self.assertEqual(raw["id"], req_id, raw)
                self.assertFalse(raw["result"].get("isError"), raw)
                st = json.loads(raw["result"]["content"][0]["text"])
                exp = expected[tid]
                self.assertEqual(st["task_id"], tid, st)
                self.assertEqual(st["pid"], exp["pid"], st)
                self.assertEqual(st["dir"], exp["dir"], st)
                self.assertEqual(st["result_path"], exp["result_path"], st)
                self.assertIn(exp["marker"], st["result"], st)
                self.assertIn(st["status"], ("running", "done"), st)
                if st["status"] == "running":
                    seen_running[tid] = True
                elif st["status"] == "done":
                    seen_done[tid] = True
                    self.assertIn("DONE", st["result"], st)
                return st

            # 运行中交替查询多轮，随后等待完成后再交替验证，确保至少 5 轮且覆盖 running 与 done
            deadline = time.monotonic() + 8.0
            while time.monotonic() < deadline:
                rounds += 1
                query_status(d_a["task_id"])
                query_status(d_b["task_id"])
                if all(seen_done.values()) and rounds >= 5:
                    break
                time.sleep(0.25)

            self.assertGreaterEqual(rounds, 5)
            self.assertTrue(all(seen_running.values()), seen_running)
            self.assertTrue(all(seen_done.values()), seen_done)
        finally:
            try:
                if proc.stdin:
                    proc.stdin.close()
            except Exception:
                pass
            proc.wait(timeout=5)
            for s in (proc.stdout, proc.stderr):
                if s:
                    s.close()


if __name__ == "__main__":
    unittest.main()
