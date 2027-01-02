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
from unittest import mock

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

res_file.write_text(f"状态: ok\\nmodel={model_val}\\ntimeout={timeout_val}\\n\\n## 结果\\nMock OK\\n\\nDONE\\n", encoding="utf-8")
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


    def test_legacy_duplicate_task_id_requires_pid(self):
        for pid, folder in ((12345, "/a"), (12346, "/b")):
            (self.state_dir / "tasks" / f"legacy-{pid}.json").write_text(json.dumps({
                "task_id": "legacy", "pid": pid, "status": "done", "dir": folder}))
        result = mcp_server._run_status(task_id="legacy")
        self.assertTrue(result.get("isError"), result)
        self.assertIn("12345", result["content"][0]["text"])
        self.assertIn("12346", result["content"][0]["text"])
        for pid, folder in ((12345, "/a"), (12346, "/b")):
            result = mcp_server._run_status(task_id=str(pid))
            self.assertFalse(result.get("isError"), result)
            self.assertEqual(json.loads(result["content"][0]["text"])["dir"], folder)

    def test_tools_list_schema(self) -> None:
        resp = mcp_server.handle_request({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        tools = {t["name"]: set(t["inputSchema"]["properties"].keys()) for t in resp["result"]["tools"]}
        self.assertEqual(set(tools.keys()), {"dispatch", "followup", "status"})
        self.assertTrue({"dir", "brief_text", "timeout", "timeout_min", "model", "background", "wait_seconds"}.issubset(tools["dispatch"]))
        self.assertTrue({"conv_id", "dir", "text", "timeout", "timeout_min", "model", "background", "wait_seconds"}.issubset(tools["followup"]))
        self.assertTrue({"all", "task_id"}.issubset(tools["status"]))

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

    def test_malformed_jsonrpc_objects_and_invalid_params_do_not_crash(self) -> None:
        mcp_script = Path(__file__).resolve().parent / "mcp_server.py"
        env = os.environ.copy()
        env["GEMINI_APP_RUN_BIN"] = str(self.mock_bin)
        env["GEMINI_APP_RUN_STATE_DIR"] = str(self.state_dir)
        env["TEST_STATE_DIR"] = str(self.state_dir)
        env["TEST_WORK_DIR"] = str(self.tmp)

        payloads = [
            "[]",
            "null",
            "123",
            "{}",
            json.dumps({"jsonrpc": "2.0", "id": None, "method": "ping"}),
            json.dumps({"jsonrpc": "2.0", "id": 9}),
            json.dumps({"jsonrpc": "2.0", "method": "notifications/cancelled"}),
            json.dumps({"jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": ["not-a-dict"]}),
            json.dumps({"jsonrpc": "2.0", "id": 11, "method": "ping", "params": {}}),
        ]
        proc = subprocess.run(
            [sys.executable, str(mcp_script)],
            input="\n".join(payloads) + "\n",
            capture_output=True,
            text=True,
            timeout=15,
            env=env,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        resps = [json.loads(line) for line in proc.stdout.strip().splitlines()]
        # notifications/cancelled 无 id 静默不回包，其余 8 条均有响应
        self.assertEqual(len(resps), 8, resps)
        for i in range(6):
            self.assertEqual(resps[i]["error"]["code"], -32600, resps[i])
        self.assertEqual(resps[5]["id"], 9)
        self.assertEqual(resps[6]["id"], 10)
        self.assertEqual(resps[6]["error"]["code"], -32602)
        self.assertEqual(resps[7], {"jsonrpc": "2.0", "id": 11, "result": {}})

    def test_boolean_string_and_non_finite_numeric_args(self) -> None:
        # background="false" 不应被 bool("false") 错判成 True；同时校验整数 0/1 与空串回退 default
        self.assertTrue(mcp_server._parse_bool_arg({"flag": 1}, "flag", False))
        self.assertFalse(mcp_server._parse_bool_arg({"flag": 0}, "flag", True))
        self.assertTrue(mcp_server._parse_bool_arg({"flag": ""}, "flag", True))
        with self.assertRaises(ValueError):
            mcp_server._parse_bool_arg({"flag": 2}, "flag", False)

        # background="false" 不应被 bool("false") 错判成 True（SLOW_SYNC 耗时 1.5s > 0.8s 探测窗口，必须同步等到 done）
        resp_sync = mcp_server.handle_request(
            {
                "jsonrpc": "2.0",
                "id": 30,
                "method": "tools/call",
                "params": {
                    "name": "dispatch",
                    "arguments": {
                        "dir": str(self.tmp),
                        "brief_text": "SLOW_SYNC",
                        "background": "false",
                        "wait_seconds": 5,
                    },
                },
            }
        )
        self.assertFalse(resp_sync["result"].get("isError"), resp_sync)
        self.assertEqual(json.loads(resp_sync["result"]["content"][0]["text"])["status"], "done")

        # bool / NaN / Inf / 负 wait_seconds / 非法类型参数均返回 -32602
        bad_cases = [
            ("dispatch", {"dir": str(self.tmp), "brief_text": "x", "timeout": True}),
            ("dispatch", {"dir": str(self.tmp), "brief_text": "x", "timeout": "nan"}),
            ("dispatch", {"dir": str(self.tmp), "brief_text": "x", "timeout_min": "inf"}),
            ("dispatch", {"dir": str(self.tmp), "brief_text": "x", "wait_seconds": "nan"}),
            ("dispatch", {"dir": str(self.tmp), "brief_text": "x", "wait_seconds": -1}),
            ("dispatch", {"dir": str(self.tmp), "brief_text": "x", "wait_seconds": False}),
            ("dispatch", {"dir": str(self.tmp), "brief_text": "x", "background": "maybe"}),
            ("dispatch", {"dir": str(self.tmp), "brief_text": "x", "model": ["Neon"]}),
            ("status", {"all": "invalid-bool"}),
            ("status", {"task_id": True}),
            ("status", {"task_id": {"bad": 1}}),
        ]
        for idx, (tool_name, args) in enumerate(bad_cases, start=31):
            r = mcp_server.handle_request(
                {"jsonrpc": "2.0", "id": idx, "method": "tools/call", "params": {"name": tool_name, "arguments": args}}
            )
            self.assertEqual(r["error"]["code"], -32602, (tool_name, args, r))

    def test_option_injection_and_task_id_path_traversal_blocked(self) -> None:
        # 以 '-' 开头的 dir / model / conv_id 必须拒绝，防止 argparse 选项注入
        for name, args in (
            ("dispatch", {"dir": "-weird", "brief_text": "x"}),
            ("dispatch", {"dir": str(self.tmp), "brief_text": "x", "model": "--allow-open-panel"}),
            ("followup", {"dir": str(self.tmp), "text": "x", "conv_id": "--allow-open-panel"}),
        ):
            r = mcp_server.handle_request(
                {"jsonrpc": "2.0", "id": 40, "method": "tools/call", "params": {"name": name, "arguments": args}}
            )
            self.assertEqual(r["error"]["code"], -32602, (name, args, r))

        # 路径遍历、绝对路径、符号链接逃逸与 glob 通配符不得越权读取 tasks/ 之外的 JSON 文件
        outside_result = self.tmp / "secret.txt"
        outside_result.write_text("TOP_SECRET_DATA", encoding="utf-8")
        outside = self.state_dir / "secret.json"
        outside.write_text(
            json.dumps({"task_id": "secret", "status": "done", "result_path": str(outside_result)}),
            encoding="utf-8",
        )
        symlink_escape = self.state_dir / "tasks" / "symlink-escape.json"
        symlink_escape.symlink_to(outside)

        valid_task = self.state_dir / "tasks" / "T-valid-999.json"
        valid_task.write_text(
            json.dumps({"task_id": "T-valid", "pid": 999999, "status": "done", "conv_id": "conv.ok"}),
            encoding="utf-8",
        )

        for evil_tid in ("../secret", "..\\secret", str(outside.with_suffix("")), "symlink-escape", "secret", "*", "T-*", "[T]*"):
            st = mcp_server._run_status(task_id=evil_tid)
            self.assertTrue(st.get("isError"), (evil_tid, st))
            self.assertNotIn("TOP_SECRET_DATA", st["content"][0]["text"])

        # 合法整数 PID 仍正常命中
        ok_resp = mcp_server.handle_request(
            {
                "jsonrpc": "2.0",
                "id": 45,
                "method": "tools/call",
                "params": {"name": "status", "arguments": {"task_id": 999999}},
            }
        )
        self.assertFalse(ok_resp["result"].get("isError"), ok_resp)
        self.assertEqual(json.loads(ok_resp["result"]["content"][0]["text"])["task_id"], "T-valid")

    def test_pid_and_result_lookups_ignore_symlink_escape(self) -> None:
        outside_result = str(self.tmp / "outside-result.md")
        outside = self.state_dir / "secret.json"
        outside.write_text(
            json.dumps({
                "task_id": "T-secret",
                "pid": 424242,
                "result_path": outside_result,
                "conv_id": "conv.secret",
            }),
            encoding="utf-8",
        )
        (self.state_dir / "tasks" / "escape.json").symlink_to(outside)

        self.assertEqual(mcp_server._find_task_by_pid(424242), {})
        self.assertEqual(mcp_server._find_conv_id_for_result(outside_result), "")

        inside_result = str(self.tmp / "inside-result.md")
        (self.state_dir / "tasks" / "valid.json").write_text(
            json.dumps({
                "task_id": "T-inside",
                "pid": 424243,
                "result_path": inside_result,
                "conv_id": "conv.inside",
            }),
            encoding="utf-8",
        )
        self.assertEqual(mcp_server._find_task_by_pid(424243)["task_id"], "T-inside")
        self.assertEqual(mcp_server._find_conv_id_for_result(inside_result), "conv.inside")

    def test_bool_pid_is_not_treated_as_pid_one(self) -> None:
        (self.state_dir / "tasks" / "bool-pid.json").write_text(
            json.dumps({"task_id": "T-bool", "pid": True, "status": "running"}),
            encoding="utf-8",
        )
        self.assertEqual(mcp_server._find_task_by_pid(1), {})
        self.assertEqual(mcp_server._find_task_by_pid(True), {})
        with mock.patch.object(mcp_server, "_pid_alive") as mocked_alive:
            res = mcp_server._run_status(task_id="T-bool")
        self.assertFalse(res.get("isError"), res)
        mocked_alive.assert_not_called()

    def test_missing_cli_binary_cleans_up_temp_files_and_returns_tool_error(self) -> None:
        mcp_server.CLI_BIN = self.tmp / "nonexistent-gemini-app-run"
        res_d = mcp_server._run_dispatch(str(self.tmp), "FAST_TASK", 5, wait_seconds=2)
        self.assertTrue(res_d.get("isError"), res_d)
        self.assertEqual(list((self.state_dir / "mcp-briefs").glob("brief-*")), [])
        self.assertEqual(list((self.state_dir / "mcp-logs").glob("*")), [])

        res_s = mcp_server._run_status(show_all=False)
        self.assertTrue(res_s.get("isError"), res_s)

    def test_status_subprocess_does_not_steal_stdio_stdin_and_handles_invalid_utf8(self) -> None:
        noisy_bin = self.tmp / "mock-status-stdin"
        noisy_bin.write_text(
            f"#!{sys.executable}\n"
            "import sys\n"
            "data = sys.stdin.read()\n"
            "sys.stdout.buffer.write(b'stdin_len=' + str(len(data)).encode() + b' raw=\\xff\\xfe\\n')\n",
            encoding="utf-8",
        )
        noisy_bin.chmod(0o755)
        mcp_script = Path(__file__).resolve().parent / "mcp_server.py"
        env = os.environ.copy()
        env["GEMINI_APP_RUN_BIN"] = str(noisy_bin)
        env["GEMINI_APP_RUN_STATE_DIR"] = str(self.state_dir)

        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "status", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 2, "method": "ping", "params": {}},
        ]
        proc = subprocess.run(
            [sys.executable, str(mcp_script)],
            input="\n".join(json.dumps(r) for r in reqs) + "\n",
            capture_output=True,
            text=True,
            timeout=15,
            env=env,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        resps = {r["id"]: r for r in (json.loads(line) for line in proc.stdout.strip().splitlines())}
        self.assertIn("stdin_len=0", resps[1]["result"]["content"][0]["text"])
        self.assertEqual(resps[2]["result"], {})

    def test_detached_background_process_reaps_and_cleans_brief_file(self) -> None:
        mcp_server.BACKGROUND_PROBE_SECONDS = 0.2
        res = mcp_server._run_dispatch(str(self.tmp), "SLOW_CLEANUP", 5, background=True)
        self.assertFalse(res.get("isError"), res)
        data = json.loads(res["content"][0]["text"])
        self.assertEqual(data["status"], "running")

        deadline = time.monotonic() + 4.0
        while time.monotonic() < deadline:
            if not list((self.state_dir / "mcp-briefs").glob("brief-*")):
                break
            time.sleep(0.1)
        self.assertEqual(list((self.state_dir / "mcp-briefs").glob("brief-*")), [])
        self.assertEqual(list((self.state_dir / "mcp-logs").glob("out-*")), [])


if __name__ == "__main__":
    unittest.main()
