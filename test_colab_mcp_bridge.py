#!/usr/bin/env python3
"""Unit tests for dual-mode colab_mcp_bridge.py (headless google-colab-cli + browser colab-mcp) and setup-colab.sh."""

from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

import colab_mcp_bridge

REPO_DIR = Path(__file__).resolve().parent
BRIDGE_SCRIPT = REPO_DIR / "colab_mcp_bridge.py"
SETUP_COLAB_SCRIPT = REPO_DIR / "setup-colab.sh"

FAKE_UPSTREAM_SOURCE = r'''#!/usr/bin/env python3
import json
import sys

connected = False

INITIAL_TOOLS = [
    {
        "name": "open_colab_browser_connection",
        "description": "Opens a connection to Google Colab browser session.",
        "inputSchema": {"type": "object", "properties": {}},
    }
]

UNLOCKED_TOOLS = INITIAL_TOOLS + [
    {
        "name": "add_code_cell",
        "description": "Adds a Python code cell to the connected Colab notebook.",
        "inputSchema": {
            "type": "object",
            "properties": {"code": {"type": "string"}},
            "required": ["code"],
        },
    },
    {
        "name": "run_code_cell",
        "description": "Runs a code cell in the connected Colab runtime.",
        "inputSchema": {
            "type": "object",
            "properties": {"cell_id": {"type": "string"}},
            "required": ["cell_id"],
        },
    },
]

def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    req = json.loads(line)
    method = req.get("method")
    req_id = req.get("id")
    params = req.get("params") or {}

    if method == "notifications/initialized" or req_id is None:
        continue
    if method == "initialize":
        emit({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": "2024-11-05",
                "capabilities": {"tools": {"listChanged": True}},
                "serverInfo": {"name": "FakeColabMCP", "version": "1.0.0"},
            },
        })
        continue
    if method == "tools/list":
        emit({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {"tools": UNLOCKED_TOOLS if connected else INITIAL_TOOLS},
        })
        continue
    if method == "tools/call":
        name = params.get("name")
        args = params.get("arguments") or {}
        if name == "open_colab_browser_connection":
            connected = True
            emit({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
            emit({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": "true"}],
                    "structuredContent": {"result": True},
                },
            })
            continue
        if name == "crash_now":
            sys.exit(42)
        if not connected:
            emit({
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": f"Tool {name} not available before connection"},
            })
            continue
        if name == "add_code_cell":
            emit({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": json.dumps({"cell_id": "cell-1", "code": args.get("code", "")})}]
                },
            })
            continue
        if name == "run_code_cell":
            emit({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": f"executed {args.get('cell_id')}: NVIDIA T4 OK"}]
                },
            })
            continue
        emit({
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32601, "message": f"Unknown tool: {name}"},
        })
        continue
    emit({
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    })
'''

FAKE_CLI_SOURCE = r'''#!/usr/bin/env python3
import json
import os
import sys
import time
from pathlib import Path

args = sys.argv[1:]
# Strip global --auth <mode>
auth_mode = "oauth2"
if len(args) >= 2 and args[0] == "--auth":
    auth_mode = args[1]
    args = args[2:]

sub = args[0] if args else ""

if sub == "version":
    print("google-colab-cli 0.9.9-mock")
    sys.exit(0)

if os.environ.get("FAKE_COLAB_UNAUTH") == "1":
    sys.stderr.write("Please visit https://accounts.google.com/o/oauth2/auth\nEnter authorization code: EOFError\n")
    sys.exit(1)

if sub == "whoami":
    print(f"email: user@example.com (auth={auth_mode})")
    sys.exit(0)
if sub == "sessions":
    print("gpu1  T4  running")
    sys.exit(0)
if sub == "usage":
    print("compute_units: 95.0 remaining")
    sys.exit(0)
if sub == "new":
    if "H100" in args and os.environ.get("FAKE_DENY_H100") == "1":
        sys.stderr.write("HTTP 400: H100 quota unavailable")
        sys.exit(1)
    print(json.dumps({"cmd": "new", "args": args, "auth": auth_mode}))
    sys.exit(0)
if sub == "run":
    # 模拟真实 CLI 选项解析：遇 `--` 才终止 colab run 自身选项，其后依次为 script 与 script_args
    parsed_gpu = ""
    parsed_keep = False
    script_path = ""
    script_args = []
    i = 1
    in_positional = False
    while i < len(args):
        tok = args[i]
        if not in_positional:
            if tok == "--":
                in_positional = True
                i += 1
                continue
            if tok == "--keep":
                parsed_keep = True
                i += 1
                continue
            if tok == "--high-mem":
                i += 1
                continue
            if tok in ("--gpu", "--tpu", "--timeout", "-s", "--env") and i + 1 < len(args):
                if tok == "--gpu":
                    parsed_gpu = args[i + 1]
                i += 2
                continue
            if not tok.startswith("-"):
                script_path = tok
                in_positional = True
                i += 1
                continue
            i += 1
        else:
            if not script_path:
                script_path = tok
            else:
                script_args.append(tok)
            i += 1
    content = Path(script_path).read_text(encoding="utf-8") if script_path and Path(script_path).is_file() else ""
    if "SLOW_GPU" in content:
        time.sleep(1.2)
    print(json.dumps({
        "cmd": "run",
        "args": args,
        "code": content,
        "auth": auth_mode,
        "parsed_gpu": parsed_gpu,
        "parsed_keep": parsed_keep,
        "script_args": script_args,
    }))
    sys.exit(0)
if sub == "exec":
    stdin_code = ""
    if "-f" in args:
        f_idx = args.index("-f") + 1
        stdin_code = Path(args[f_idx]).read_text(encoding="utf-8")
    else:
        stdin_code = sys.stdin.read()
    print(json.dumps({"cmd": "exec", "args": args, "code": stdin_code, "auth": auth_mode}))
    sys.exit(0)
if sub in ("stop", "ls", "upload", "download", "rm", "install"):
    print(json.dumps({"cmd": sub, "args": args, "auth": auth_mode}))
    sys.exit(0)

sys.stderr.write(f"unknown subcommand: {sub}\n")
sys.exit(2)
'''


class _BridgeClient:
    def __init__(self, upstream_bin: str, cli_bin: str = "", extra_env: dict[str, str] | None = None) -> None:
        env = os.environ.copy()
        env["GEMINIDOCK_COLAB_MCP_BIN"] = upstream_bin
        if cli_bin:
            env["GEMINIDOCK_COLAB_CLI_BIN"] = cli_bin
        if extra_env:
            env.update(extra_env)
        self.proc = subprocess.Popen(
            [sys.executable, str(BRIDGE_SCRIPT)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        self.notifications: list[dict] = []

    def send(self, payload: dict) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(payload, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()

    def rpc(self, req_id: int, method: str, params: dict | None = None) -> dict:
        req: dict = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            req["params"] = params
        self.send(req)
        assert self.proc.stdout is not None
        while True:
            raw = self.proc.stdout.readline()
            if not raw:
                raise RuntimeError("Bridge stdout closed unexpectedly")
            msg = json.loads(raw)
            if "id" not in msg:
                self.notifications.append(msg)
                continue
            if msg.get("id") == req_id:
                return msg

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.terminate()
            self.proc.wait(timeout=3)
        for stream in (self.proc.stdout, self.proc.stderr):
            try:
                if stream:
                    stream.close()
            except Exception:
                pass


class TestColabMCPBridge(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory(prefix="colab-bridge-test-")
        self.fake_upstream = Path(self.tmpdir.name) / "fake_colab_mcp.py"
        self.fake_upstream.write_text(FAKE_UPSTREAM_SOURCE, encoding="utf-8")
        os.chmod(self.fake_upstream, 0o755)
        self.fake_cli = Path(self.tmpdir.name) / "fake_colab_cli.py"
        self.fake_cli.write_text(FAKE_CLI_SOURCE, encoding="utf-8")
        os.chmod(self.fake_cli, 0o755)

    def tearDown(self) -> None:
        self.tmpdir.cleanup()

    def test_full_connect_unlock_and_dual_call_paths(self) -> None:
        client = _BridgeClient(str(self.fake_upstream), str(self.fake_cli))
        try:
            init_resp = client.rpc(
                1,
                "initialize",
                {
                    "protocolVersion": "2024-11-05",
                    "capabilities": {},
                    "clientInfo": {"name": "unit-test", "version": "2.0"},
                },
            )
            self.assertEqual(init_resp["result"]["capabilities"]["tools"]["listChanged"], True)
            client.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

            list1 = client.rpc(2, "tools/list", {})
            tool_names_before = [t["name"] for t in list1["result"]["tools"]]
            for expected in (
                "colab_headless_status",
                "colab_gpu_run",
                "colab_session_new",
                "colab_session_exec",
                "colab_session_stop",
                "colab_file_op",
                "colab_connect",
                "colab_status",
                "colab_list_tools",
                "colab_call_tool",
                "open_colab_browser_connection",
            ):
                self.assertIn(expected, tool_names_before)
            self.assertNotIn("run_code_cell", tool_names_before)

            status1 = client.rpc(3, "tools/call", {"name": "colab_status", "arguments": {}})
            st1_data = json.loads(status1["result"]["content"][0]["text"])
            self.assertTrue(st1_data["upstream_running"])
            self.assertTrue(st1_data["headless_cli_installed"])
            self.assertFalse(st1_data["connected"])

            locked = client.rpc(4, "tools/call", {"name": "colab_call_tool", "arguments": {"name": "run_code_cell", "arguments": {"cell_id": "c1"}}})
            self.assertTrue(locked["result"]["isError"])
            self.assertIn("colab_connect", locked["result"]["content"][0]["text"])

            conn = client.rpc(5, "tools/call", {"name": "colab_connect", "arguments": {}})
            self.assertFalse(conn["result"]["isError"])
            conn_data = json.loads(conn["result"]["content"][0]["text"])
            self.assertTrue(conn_data["connected"])
            self.assertEqual([t["name"] for t in conn_data["tools"]], ["add_code_cell", "run_code_cell"])
            self.assertTrue(any(n.get("method") == "notifications/tools/list_changed" for n in client.notifications))

            add_res = client.rpc(
                6,
                "tools/call",
                {"name": "colab_call_tool", "arguments": {"name": "add_code_cell", "arguments": {"code": "print('hi')"}}},
            )
            self.assertFalse(add_res["result"].get("isError", False))
            self.assertEqual(json.loads(add_res["result"]["content"][0]["text"])["cell_id"], "cell-1")

            run_res = client.rpc(7, "tools/call", {"name": "run_code_cell", "arguments": {"cell_id": "cell-1"}})
            self.assertFalse(run_res["result"].get("isError", False))
            self.assertIn("NVIDIA T4 OK", run_res["result"]["content"][0]["text"])

            rec = client.rpc(8, "tools/call", {"name": "colab_call_tool", "arguments": {"name": "colab_gpu_run"}})
            self.assertTrue(rec["result"]["isError"])
            self.assertIn("递归", rec["result"]["content"][0]["text"])
        finally:
            client.close()

    def test_headless_gpu_lifecycle_and_file_ops(self) -> None:
        client = _BridgeClient(str(self.fake_upstream), str(self.fake_cli))
        try:
            client.rpc(1, "initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}})
            client.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

            # 1. Headless status
            hs = client.rpc(2, "tools/call", {"name": "colab_headless_status", "arguments": {}})
            self.assertFalse(hs["result"]["isError"])
            hs_data = json.loads(hs["result"]["content"][0]["text"])
            self.assertTrue(hs_data["cli_installed"])
            self.assertTrue(hs_data["authenticated"])
            self.assertIn("user@example.com", hs_data["whoami"])
            self.assertIn("95.0", hs_data["usage"])

            # 2. Ephemeral GPU run with inline code
            run_r = client.rpc(
                3,
                "tools/call",
                {
                    "name": "colab_gpu_run",
                    "arguments": {
                        "code": "import torch; print(torch.cuda.is_available())",
                        "gpu": "T4",
                        "env": {"FOO": "BAR"},
                        "script_args": ["--epochs", "2"],
                        "timeout_sec": 120,
                    },
                },
            )
            self.assertFalse(run_r["result"]["isError"], run_r)
            run_data = json.loads(run_r["result"]["content"][0]["text"])
            self.assertTrue(run_data["vm_released"])
            self.assertEqual(run_data["accelerator"], "T4")
            inner = json.loads(run_data["stdout"])
            self.assertEqual(inner["cmd"], "run")
            self.assertIn("--gpu", inner["args"])
            self.assertIn("T4", inner["args"])
            self.assertIn("FOO=BAR", inner["args"])
            self.assertIn("--epochs", inner["args"])
            self.assertIn("torch.cuda.is_available", inner["code"])

            # 3. Invalid GPU rejected before calling CLI (blocks silent A100 fallback)
            bad_gpu = client.rpc(4, "tools/call", {"name": "colab_gpu_run", "arguments": {"code": "print(1)", "gpu": "RTX9999"}})
            self.assertTrue(bad_gpu["result"]["isError"])
            self.assertIn("不支持的 gpu", bad_gpu["result"]["content"][0]["text"])

            # 4. Persistent session new -> exec -> file ops -> stop
            new_r = client.rpc(5, "tools/call", {"name": "colab_session_new", "arguments": {"session": "gpu1", "gpu": "L4", "high_mem": True}})
            self.assertFalse(new_r["result"]["isError"])
            new_inner = json.loads(json.loads(new_r["result"]["content"][0]["text"])["stdout"])
            self.assertEqual(new_inner["args"], ["new", "-s", "gpu1", "--gpu", "L4", "--high-mem"])

            exec_r = client.rpc(6, "tools/call", {"name": "colab_session_exec", "arguments": {"session": "gpu1", "code": "print('warm')"}})
            self.assertFalse(exec_r["result"]["isError"])
            exec_inner = json.loads(json.loads(exec_r["result"]["content"][0]["text"])["stdout"])
            self.assertEqual(exec_inner["code"], "print('warm')")

            local_f = Path(self.tmpdir.name) / "data.csv"
            local_f.write_text("a,b\n1,2\n", encoding="utf-8")
            up_r = client.rpc(
                7,
                "tools/call",
                {"name": "colab_file_op", "arguments": {"session": "gpu1", "action": "upload", "local_path": str(local_f), "remote_path": "/content/data.csv"}},
            )
            self.assertFalse(up_r["result"]["isError"])
            inst_r = client.rpc(
                8,
                "tools/call",
                {"name": "colab_file_op", "arguments": {"session": "gpu1", "action": "install", "packages": ["torch", "accelerate"]}},
            )
            self.assertFalse(inst_r["result"]["isError"])
            inst_inner = json.loads(json.loads(inst_r["result"]["content"][0]["text"])["stdout"])
            self.assertEqual(inst_inner["args"], ["install", "-s", "gpu1", "torch", "accelerate"])

            stop_r = client.rpc(9, "tools/call", {"name": "colab_session_stop", "arguments": {"session": "gpu1"}})
            self.assertFalse(stop_r["result"]["isError"])
            stop_inner = json.loads(json.loads(stop_r["result"]["content"][0]["text"])["stdout"])
            self.assertEqual(stop_inner["args"], ["stop", "-s", "gpu1"])
        finally:
            client.close()

    def test_headless_unauthenticated_returns_clear_login_hint_without_hanging(self) -> None:
        client = _BridgeClient(str(self.fake_upstream), str(self.fake_cli), extra_env={"FAKE_COLAB_UNAUTH": "1"})
        try:
            client.rpc(1, "initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}})
            client.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

            hs = client.rpc(2, "tools/call", {"name": "colab_headless_status", "arguments": {}})
            data = json.loads(hs["result"]["content"][0]["text"])
            self.assertTrue(data["cli_installed"])
            self.assertFalse(data["authenticated"])
            self.assertIn("colab whoami", data["hint"])

            run_r = client.rpc(3, "tools/call", {"name": "colab_gpu_run", "arguments": {"code": "print(1)", "gpu": "T4"}})
            self.assertTrue(run_r["result"]["isError"])
            run_data = json.loads(run_r["result"]["content"][0]["text"])
            self.assertTrue(run_data.get("auth_required"))
            self.assertIn("colab whoami", run_data.get("hint", ""))
        finally:
            client.close()

    def test_concurrent_headless_status_not_blocked_by_slow_gpu_run(self) -> None:
        client = _BridgeClient(str(self.fake_upstream), str(self.fake_cli))
        try:
            client.rpc(1, "initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}})
            client.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

            t0 = time.monotonic()
            client.send({
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {"name": "colab_gpu_run", "arguments": {"code": "SLOW_GPU", "gpu": "T4"}},
            })
            client.send({
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": {"name": "colab_headless_status", "arguments": {}},
            })
            assert client.proc.stdout is not None
            msg1 = json.loads(client.proc.stdout.readline())
            t1 = time.monotonic() - t0
            msg2 = json.loads(client.proc.stdout.readline())
            t2 = time.monotonic() - t0

            self.assertEqual(msg1["id"], 3, (msg1, msg2))
            self.assertLess(t1, 0.9, f"status blocked for {t1:.2f}s")
            self.assertEqual(msg2["id"], 2)
            self.assertGreaterEqual(t2, 1.0)
        finally:
            client.close()

    def test_upstream_crash_recovers_cleanly_on_next_call(self) -> None:
        client = _BridgeClient(str(self.fake_upstream), str(self.fake_cli))
        try:
            client.rpc(1, "initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}})
            client.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

            crash_resp = client.rpc(2, "tools/call", {"name": "colab_call_tool", "arguments": {"name": "crash_now"}})
            self.assertTrue(crash_resp["result"]["isError"])

            status = client.rpc(3, "tools/call", {"name": "colab_status", "arguments": {}})
            st_data = json.loads(status["result"]["content"][0]["text"])
            self.assertTrue(st_data["upstream_running"])
            self.assertFalse(st_data["connected"])
        finally:
            client.close()

    def test_missing_upstream_and_cli_degrade_gracefully(self) -> None:
        missing_mcp = str(Path(self.tmpdir.name) / "does-not-exist-colab-mcp")
        missing_cli = str(Path(self.tmpdir.name) / "does-not-exist-colab-cli")
        client = _BridgeClient(missing_mcp, missing_cli)
        try:
            init_resp = client.rpc(1, "initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}})
            self.assertIn("result", init_resp)
            tools_resp = client.rpc(2, "tools/list", {})
            names = [t["name"] for t in tools_resp["result"]["tools"]]
            self.assertIn("colab_gpu_run", names)
            self.assertIn("colab_connect", names)

            st_b = client.rpc(3, "tools/call", {"name": "colab_status", "arguments": {}})
            self.assertTrue(st_b["result"]["isError"])
            self.assertIn("setup-colab.sh", json.loads(st_b["result"]["content"][0]["text"])["error"])

            st_h = client.rpc(4, "tools/call", {"name": "colab_headless_status", "arguments": {}})
            self.assertTrue(st_h["result"]["isError"])
            self.assertIn("setup-colab.sh", json.loads(st_h["result"]["content"][0]["text"])["error"])
        finally:
            client.close()

    def test_setup_colab_dry_run_scripts(self) -> None:
        for extra in (["--dry-run"], ["--headless-only", "--dry-run"], ["--uninstall", "--dry-run"]):
            proc = subprocess.run(
                ["bash", str(SETUP_COLAB_SCRIPT), *extra],
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(proc.returncode, 0, msg=proc.stderr + proc.stdout)

    def test_malformed_jsonrpc_requests_and_non_dict_arguments(self) -> None:
        client = _BridgeClient(str(self.fake_upstream), str(self.fake_cli))
        try:
            assert client.proc.stdin is not None and client.proc.stdout is not None
            for raw in ("[]", "null", "123", "{}", json.dumps({"jsonrpc": "2.0", "id": None, "method": "ping"})):
                client.proc.stdin.write(raw + "\n")
                client.proc.stdin.flush()
                resp = json.loads(client.proc.stdout.readline())
                self.assertEqual(resp["error"]["code"], -32600, resp)

            # 纯 Notification（不含 id）静默不回包
            client.send({"jsonrpc": "2.0", "method": "notifications/cancelled"})

            # 布尔工具兼容整数 0/1 且空串回退 default
            self.assertEqual(colab_mcp_bridge._parse_bool_arg({"k": 1}, "k", False), (True, None))
            self.assertEqual(colab_mcp_bridge._parse_bool_arg({"k": 0}, "k", True), (False, None))
            self.assertEqual(colab_mcp_bridge._parse_bool_arg({"k": ""}, "k", True), (True, None))

            bad_params = client.rpc(10, "tools/call", ["not-an-object"])  # type: ignore[arg-type]
            self.assertEqual(bad_params["error"]["code"], -32602, bad_params)

            bad_args = client.rpc(11, "tools/call", {"name": "colab_headless_status", "arguments": "not-an-object"})
            self.assertEqual(bad_args["error"]["code"], -32602, bad_args)

            # 服务仍健壮可响应 ping
            pong = client.rpc(12, "ping", {})
            self.assertEqual(pong["result"], {})
        finally:
            client.close()

    def test_option_injection_and_string_bool_safety(self) -> None:
        client = _BridgeClient(str(self.fake_upstream), str(self.fake_cli))
        try:
            client.rpc(1, "initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}})
            client.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

            # all="false" 绝不能误判成 True 进而触发 colab stop --all 杀掉全部会话
            stop_false = client.rpc(2, "tools/call", {"name": "colab_session_stop", "arguments": {"all": "false"}})
            self.assertTrue(stop_false["result"]["isError"], stop_false)
            self.assertIn("session", stop_false["result"]["content"][0]["text"])

            # keep="false" 正常按自动释放处理
            run_keep_false = client.rpc(
                3,
                "tools/call",
                {"name": "colab_gpu_run", "arguments": {"code": "print(1)", "keep": "false"}},
            )
            self.assertFalse(run_keep_false["result"]["isError"], run_keep_false)
            self.assertTrue(json.loads(run_keep_false["result"]["content"][0]["text"])["vm_released"])

            # 选项注入拦截：session / packages / remote_path / env key
            bad_calls = [
                ("colab_session_new", {"session": "--gpu"}),
                ("colab_session_new", {"session": "bad name"}),
                ("colab_file_op", {"session": "gpu1", "action": "install", "packages": ["--index-url=http://127.0.0.1"]}),
                ("colab_file_op", {"session": "gpu1", "action": "rm", "remote_path": "-rf"}),
                ("colab_gpu_run", {"code": "print(1)", "env": {"BAD=KEY": "1"}}),
                # 非字符串值不能被 str() 静默变成 "None"/"True" 传给远端
                ("colab_gpu_run", {"code": "print(1)", "env": {"FOO": None}}),
                ("colab_gpu_run", {"code": "print(1)", "env": {"FOO": True}}),
                ("colab_gpu_run", {"code": "print(1)", "script_args": [None]}),
                ("colab_file_op", {"session": "gpu1", "action": "install", "packages": [None]}),
                ("colab_file_op", {"session": "gpu1", "action": "install", "packages": [123]}),
                ("colab_session_exec", {"session": "gpu1", "code": "print(1)", "env": {"FOO": None}}),
            ]
            for idx, (tool_name, tool_args) in enumerate(bad_calls, start=4):
                resp = client.rpc(idx, "tools/call", {"name": tool_name, "arguments": tool_args})
                self.assertTrue(resp["result"]["isError"], (tool_name, tool_args, resp))

            # env schema 只声明 object，数字值此前可用，继续接受
            numeric_env = client.rpc(
                99,
                "tools/call",
                {"name": "colab_gpu_run", "arguments": {"code": "print(1)", "env": {"OMP_NUM_THREADS": 4}}},
            )
            self.assertFalse(numeric_env["result"]["isError"], numeric_env)
            numeric_inner = json.loads(json.loads(numeric_env["result"]["content"][0]["text"])["stdout"])
            self.assertIn("OMP_NUM_THREADS=4", numeric_inner["args"])
        finally:
            client.close()

    def test_cli_timeout_kills_process_group_and_preserves_partial_output(self) -> None:
        child_pid_file = Path(self.tmpdir.name) / "grandchild.pid"
        slow_cli = Path(self.tmpdir.name) / "slow_pgroup_cli.py"
        slow_cli.write_text(
            f"#!{sys.executable}\n"
            "import subprocess, sys, time\n"
            "from pathlib import Path\n"
            f"child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'])\n"
            f"Path({str(child_pid_file)!r}).write_text(str(child.pid), encoding='utf-8')\n"
            "sys.stdout.write('partial-before-timeout\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(30)\n",
            encoding="utf-8",
        )
        slow_cli.chmod(0o755)

        bridge = colab_mcp_bridge.ColabMCPBridge(
            upstream_cmd=[str(self.fake_upstream)],
            cli_cmd=[sys.executable, str(slow_cli)],
        )
        try:
            res = bridge._run_colab_cli(["run"], timeout_sec=0.6)
            self.assertFalse(res["ok"])
            self.assertEqual(res["exit_code"], 124)
            self.assertIn("partial-before-timeout", res["stdout"])
            self.assertTrue(child_pid_file.is_file())
            grandchild_pid = int(child_pid_file.read_text(encoding="utf-8").strip())
            # 进程组已被清理，孙进程必须已退出
            deadline = time.monotonic() + 2.0
            alive = True
            while time.monotonic() < deadline:
                try:
                    os.kill(grandchild_pid, 0)
                    time.sleep(0.05)
                except ProcessLookupError:
                    alive = False
                    break
            self.assertFalse(alive, f"grandchild pid {grandchild_pid} leaked after timeout")
        finally:
            bridge.close()

    def test_large_output_truncation_and_invalid_utf8_resilience(self) -> None:
        noisy_cli = Path(self.tmpdir.name) / "noisy_cli.py"
        noisy_cli.write_text(
            f"#!{sys.executable}\n"
            "import sys\n"
            "sys.stdout.buffer.write(b'HEAD-' + (b'A' * 2000) + b'\\xff\\xfe-TAIL\\n')\n",
            encoding="utf-8",
        )
        noisy_cli.chmod(0o755)
        old_cap = os.environ.get("GEMINIDOCK_COLAB_MAX_OUTPUT_CHARS")
        os.environ["GEMINIDOCK_COLAB_MAX_OUTPUT_CHARS"] = "400"
        bridge = colab_mcp_bridge.ColabMCPBridge(
            upstream_cmd=[str(self.fake_upstream)],
            cli_cmd=[sys.executable, str(noisy_cli)],
        )
        try:
            res = bridge._run_colab_cli(["run"], timeout_sec=5.0)
            self.assertTrue(res["ok"])
            self.assertTrue(res["stdout_truncated"])
            self.assertIn("HEAD-", res["stdout"])
            self.assertIn("-TAIL", res["stdout"])
            self.assertIn("已截断", res["stdout"])
            self.assertLess(len(res["stdout"]), 600)
        finally:
            bridge.close()
            if old_cap is None:
                os.environ.pop("GEMINIDOCK_COLAB_MAX_OUTPUT_CHARS", None)
            else:
                os.environ["GEMINIDOCK_COLAB_MAX_OUTPUT_CHARS"] = old_cap

    def test_concurrent_ensure_started_does_not_kill_sibling_upstream(self) -> None:
        launch_log = Path(self.tmpdir.name) / "upstream_launches.log"
        slow_upstream = Path(self.tmpdir.name) / "slow_upstream.py"
        slow_upstream.write_text(
            f"#!{sys.executable}\n"
            "import json, os, sys, time\n"
            "from pathlib import Path\n"
            f"with Path({str(launch_log)!r}).open('a', encoding='utf-8') as f:\n"
            "    f.write(str(os.getpid()) + '\\n')\n"
            "for raw in sys.stdin:\n"
            "    line = raw.strip()\n"
            "    if not line:\n"
            "        continue\n"
            "    req = json.loads(line)\n"
            "    m, rid = req.get('method'), req.get('id')\n"
            "    if rid is None:\n"
            "        continue\n"
            "    if m == 'initialize':\n"
            "        time.sleep(0.25)\n"
            "        sys.stdout.write(json.dumps({'jsonrpc':'2.0','id':rid,'result':{'protocolVersion':'2024-11-05','capabilities':{},'serverInfo':{'name':'slow','version':'1'}}}) + '\\n')\n"
            "        sys.stdout.flush()\n"
            "    elif m == 'tools/list':\n"
            "        sys.stdout.write(json.dumps({'jsonrpc':'2.0','id':rid,'result':{'tools':[]}}) + '\\n')\n"
            "        sys.stdout.flush()\n",
            encoding="utf-8",
        )
        slow_upstream.chmod(0o755)

        bridge = colab_mcp_bridge.ColabMCPBridge(
            upstream_cmd=[sys.executable, str(slow_upstream)],
            cli_cmd=[sys.executable, str(self.fake_cli)],
        )
        try:
            results: list[tuple[bool, str]] = []
            barrier = threading.Barrier(4)

            def worker():
                barrier.wait()
                results.append(bridge.ensure_started(timeout_sec=5.0))

            threads = [threading.Thread(target=worker) for _ in range(4)]
            for t in threads:
                t.start()
            for t in threads:
                t.join(timeout=10)

            self.assertEqual(len(results), 4)
            self.assertTrue(all(ok for ok, _ in results), results)
            launched_pids = [ln for ln in launch_log.read_text(encoding="utf-8").splitlines() if ln.strip()]
            self.assertEqual(len(launched_pids), 1, f"expected 1 upstream launch, got {launched_pids}")
        finally:
            bridge.close()

    def test_script_args_option_separator_blocks_cli_flag_injection(self) -> None:
        client = _BridgeClient(str(self.fake_upstream), str(self.fake_cli))
        try:
            client.rpc(1, "initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}})
            client.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

            r = client.rpc(
                2,
                "tools/call",
                {
                    "name": "colab_gpu_run",
                    "arguments": {
                        "code": "print('ok')",
                        "gpu": "T4",
                        "keep": False,
                        "script_args": ["--keep", "--gpu", "H100", "--epochs", "3"],
                    },
                },
            )
            self.assertFalse(r["result"]["isError"], r)
            outer = json.loads(r["result"]["content"][0]["text"])
            inner = json.loads(outer["stdout"])
            self.assertEqual(inner["parsed_gpu"], "T4")
            self.assertFalse(inner["parsed_keep"])
            self.assertEqual(inner["script_args"], ["--keep", "--gpu", "H100", "--epochs", "3"])
        finally:
            client.close()

    def test_kill_process_group_reaps_orphan_and_sigterm_ignoring_grandchildren(self) -> None:
        def _assert_pid_dead(pid: int) -> None:
            deadline = time.monotonic() + 3.0
            alive = True
            while time.monotonic() < deadline:
                try:
                    os.kill(pid, 0)
                    time.sleep(0.05)
                except ProcessLookupError:
                    alive = False
                    break
            self.assertFalse(alive, f"grandchild pid {pid} leaked")

        # 反例 A：父进程先退出，但孙进程继承 stdout 管道写端占住管道直到超时
        gc_a_file = Path(self.tmpdir.name) / "gc_a.pid"
        cli_a = Path(self.tmpdir.name) / "parent_exits_orphan_holds_pipe.py"
        cli_a.write_text(
            f"#!{sys.executable}\n"
            "import subprocess, sys\n"
            "from pathlib import Path\n"
            "gc = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'])\n"
            f"Path({str(gc_a_file)!r}).write_text(str(gc.pid), encoding='utf-8')\n"
            "sys.exit(0)\n",
            encoding="utf-8",
        )
        cli_a.chmod(0o755)
        bridge_a = colab_mcp_bridge.ColabMCPBridge(upstream_cmd=[str(self.fake_upstream)], cli_cmd=[sys.executable, str(cli_a)])
        try:
            res_a = bridge_a._run_colab_cli(["run"], timeout_sec=0.5)
            self.assertEqual(res_a["exit_code"], 124)
            _assert_pid_dead(int(gc_a_file.read_text(encoding="utf-8").strip()))
        finally:
            bridge_a.close()

        # 反例 B：父进程响应 SIGTERM 秒退，但孙进程忽略 SIGTERM 必须升级 SIGKILL 才会被杀掉
        gc_b_file = Path(self.tmpdir.name) / "gc_b.pid"
        cli_b = Path(self.tmpdir.name) / "grandchild_ignores_sigterm.py"
        cli_b.write_text(
            f"#!{sys.executable}\n"
            "import subprocess, sys, time\n"
            "from pathlib import Path\n"
            "gc = subprocess.Popen([sys.executable, '-c', 'import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)'])\n"
            f"Path({str(gc_b_file)!r}).write_text(str(gc.pid), encoding='utf-8')\n"
            "time.sleep(30)\n",
            encoding="utf-8",
        )
        cli_b.chmod(0o755)
        bridge_b = colab_mcp_bridge.ColabMCPBridge(upstream_cmd=[str(self.fake_upstream)], cli_cmd=[sys.executable, str(cli_b)])
        try:
            res_b = bridge_b._run_colab_cli(["run"], timeout_sec=0.5)
            self.assertEqual(res_b["exit_code"], 124)
            _assert_pid_dead(int(gc_b_file.read_text(encoding="utf-8").strip()))
        finally:
            bridge_b.close()

    def test_sigterm_during_long_cli_call_exits_fast_and_kills_child_group(self) -> None:
        cli_pid_file = Path(self.tmpdir.name) / "long_cli.pid"
        long_cli = Path(self.tmpdir.name) / "long_blocking_cli.py"
        long_cli.write_text(
            f"#!{sys.executable}\n"
            "import os, sys, time\n"
            "from pathlib import Path\n"
            f"Path({str(cli_pid_file)!r}).write_text(str(os.getpid()), encoding='utf-8')\n"
            "time.sleep(60)\n",
            encoding="utf-8",
        )
        long_cli.chmod(0o755)

        client = _BridgeClient(str(self.fake_upstream), str(long_cli))
        try:
            client.rpc(1, "initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}})
            client.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
            client.send({
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {"name": "colab_gpu_run", "arguments": {"code": "print(1)", "timeout_sec": 60}},
            })
            # 等待无头 CLI 启动落盘 PID
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline and not cli_pid_file.is_file():
                time.sleep(0.05)
            self.assertTrue(cli_pid_file.is_file(), "long_cli did not start")
            cli_pid = int(cli_pid_file.read_text(encoding="utf-8").strip())

            t0 = time.monotonic()
            client.proc.send_signal(signal.SIGTERM)
            rc = client.proc.wait(timeout=5.0)
            elapsed = time.monotonic() - t0
            self.assertEqual(rc, 0)
            self.assertLess(elapsed, 4.5, f"bridge blocked too long on SIGTERM: {elapsed:.2f}s")

            # 底层活跃 CLI 进程组必须被 bridge.close() 一并杀干净
            dead_deadline = time.monotonic() + 2.0
            alive = True
            while time.monotonic() < dead_deadline:
                try:
                    os.kill(cli_pid, 0)
                    time.sleep(0.05)
                except ProcessLookupError:
                    alive = False
                    break
            self.assertFalse(alive, f"active CLI pid {cli_pid} leaked after bridge SIGTERM")
        finally:
            client.close()


if __name__ == "__main__":
    unittest.main()
