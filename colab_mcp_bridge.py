#!/usr/bin/env python3
"""Dual-mode stdio MCP bridge for Google Colab (zero third-party deps, Python 3.9+).

Supports two official Google Colab backends in one unified MCP server:
1. Headless GPU/TPU CLI Mode (recommended, zero browser tabs after one-time login):
   Wraps Google's official `googlecolab/google-colab-cli` (`colab`), exposing:
   - `colab_headless_status`: check auth (`whoami`), active sessions (`sessions`), and compute balance (`usage`)
   - `colab_gpu_run`: ephemeral `colab run` (provision GPU/TPU -> execute -> auto-release VM)
   - `colab_session_new` / `colab_session_exec` / `colab_session_stop`: persistent warm GPU kernel lifecycle
   - `colab_file_op`: `ls` / `upload` / `download` / `rm` / `install` (remote `uv`)
2. Browser Notebook Proxy Mode (backward-compatible visual `.ipynb` editing):
   Wraps Google's official `googlecolab/colab-mcp`, forwarding native tools &
   `notifications/tools/list_changed` while statically exposing `colab_connect`,
   `colab_status`, `colab_list_tools`, `colab_call_tool` so strict MCP hosts work reliably.
"""

from __future__ import annotations

import collections
import concurrent.futures
import json
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
SERVER_INFO = {"name": "geminidock-colab-mcp", "version": "2.0.0"}
PROTOCOL_VERSION = "2024-11-05"

_STANDARD_PATHS = [
    "/opt/homebrew/bin",
    "/opt/homebrew/sbin",
    "/usr/local/bin",
    str(Path.home() / ".local" / "bin"),
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin",
]

VALID_GPUS = frozenset({"T4", "L4", "G4", "A100", "H100"})
VALID_TPUS = frozenset({"V5E1", "V6E1"})
VALID_AUTH_MODES = frozenset({"oauth2", "adc"})
_ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
_ENV_KEY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
_DEFAULT_MAX_OUTPUT_CHARS = 200_000

HEADLESS_TOOL_NAMES = frozenset({
    "colab_headless_status",
    "colab_gpu_run",
    "colab_session_new",
    "colab_session_exec",
    "colab_session_stop",
    "colab_file_op",
})

BROWSER_TOOL_NAMES = frozenset({
    "colab_connect",
    "colab_status",
    "colab_list_tools",
    "colab_call_tool",
})

BRIDGE_TOOL_NAMES = HEADLESS_TOOL_NAMES | BROWSER_TOOL_NAMES

BRIDGE_TOOLS: list[dict[str, Any]] = [
    {
        "name": "colab_headless_status",
        "description": (
            "无头 GPU 模式自检：查看官方 google-colab-cli 安装状态、当前登录账号（colab whoami）、"
            "活跃云端会话（colab sessions）以及算力单元余额（colab usage），无需打开浏览器。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "auth": {
                    "type": "string",
                    "enum": ["oauth2", "adc"],
                    "description": "可选：鉴权方式（默认读 GEMINIDOCK_COLAB_AUTH 或 oauth2）",
                },
            },
        },
    },
    {
        "name": "colab_gpu_run",
        "description": (
            "无头一次性云端算力执行（封装官方 colab run）：自动申请指定 CPU/GPU/TPU 运行时，"
            "执行传入的 Python 代码或本地脚本，返回 stdout/stderr 后自动释放 VM（防算力单元泄漏）。"
            "适合训练评测、批量 OCR/ASR、数据分析等独立任务。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "code": {
                    "type": "string",
                    "description": "要执行的 Python 代码正文（与 script_path 二选一）",
                },
                "script_path": {
                    "type": "string",
                    "description": "本机 Python 脚本绝对路径（与 code 二选一）",
                },
                "gpu": {
                    "type": "string",
                    "enum": ["T4", "L4", "G4", "A100", "H100"],
                    "description": "可选：GPU 型号（不传且不传 tpu 则使用 CPU；可用型号取决于 Colab 账号档位）",
                },
                "tpu": {
                    "type": "string",
                    "enum": ["V5E1", "V6E1"],
                    "description": "可选：TPU 型号（与 gpu 互斥）",
                },
                "high_mem": {
                    "type": "boolean",
                    "description": "是否请求高内存机型（仅 Colab Pro/Pro+ 支持），默认 false",
                    "default": False,
                },
                "keep": {
                    "type": "boolean",
                    "description": "执行完毕后是否保留 VM 不销毁（默认 false 自动释放；若为 true 建议同时指定 session）",
                    "default": False,
                },
                "session": {
                    "type": "string",
                    "description": "可选：会话名称（配合 keep=true 方便后续用 colab_session_exec 复用）",
                },
                "script_args": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "可选：传给脚本的命令行参数列表",
                },
                "env": {
                    "type": "object",
                    "description": "可选：注入到远端内核的环境变量键值对（KEY: VALUE）",
                },
                "timeout_sec": {
                    "type": "integer",
                    "description": "总超时秒数（默认 600，范围 15-3600）",
                    "default": 600,
                },
                "auth": {
                    "type": "string",
                    "enum": ["oauth2", "adc"],
                    "description": "可选：鉴权方式（oauth2 或 adc）",
                },
            },
        },
    },
    {
        "name": "colab_session_new",
        "description": (
            "无头创建一个命名持久 Colab 运行时（封装 colab new -s <session>），"
            "跨多次 colab_session_exec 保留 Python 导入、变量与 GPU 显存状态。用完请务必调用 colab_session_stop 释放。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "session": {
                    "type": "string",
                    "description": "会话名称（必填，例如 gpu1，便于后续复用与销毁）",
                },
                "gpu": {
                    "type": "string",
                    "enum": ["T4", "L4", "G4", "A100", "H100"],
                    "description": "可选：GPU 型号（不传且不传 tpu 则创建 CPU 会话）",
                },
                "tpu": {
                    "type": "string",
                    "enum": ["V5E1", "V6E1"],
                    "description": "可选：TPU 型号（与 gpu 互斥）",
                },
                "high_mem": {
                    "type": "boolean",
                    "description": "是否请求高内存机型（需 Colab Pro/Pro+），默认 false",
                    "default": False,
                },
                "timeout_sec": {
                    "type": "integer",
                    "description": "创建会话超时秒数（默认 180，范围 15-600）",
                    "default": 180,
                },
                "auth": {
                    "type": "string",
                    "enum": ["oauth2", "adc"],
                    "description": "可选：鉴权方式（oauth2 或 adc）",
                },
            },
            "required": ["session"],
        },
    },
    {
        "name": "colab_session_exec",
        "description": (
            "在已有无头持久 Colab 会话中执行 Python 代码或本地 .py/.ipynb 文件（封装 colab exec），"
            "复用同一内核状态（无需重复导入模型/权重）。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "session": {
                    "type": "string",
                    "description": "目标会话名称（由 colab_session_new 创建）",
                },
                "code": {
                    "type": "string",
                    "description": "通过 stdin 执行的 Python / IPython 代码（与 file_path 二选一）",
                },
                "file_path": {
                    "type": "string",
                    "description": "本机 .py 或 .ipynb 文件路径（直接读取发往远端执行，与 code 二选一）",
                },
                "output_image": {
                    "type": "string",
                    "description": "可选：将远端生成的图像/图表保存到本机的路径",
                },
                "env": {
                    "type": "object",
                    "description": "可选：注入到远端内核的环境变量键值对",
                },
                "timeout_sec": {
                    "type": "integer",
                    "description": "执行超时秒数（默认 600，范围 15-3600）",
                    "default": 600,
                },
                "auth": {
                    "type": "string",
                    "enum": ["oauth2", "adc"],
                    "description": "可选：鉴权方式（oauth2 或 adc）",
                },
            },
            "required": ["session"],
        },
    },
    {
        "name": "colab_session_stop",
        "description": "停止并释放指定无头 Colab 会话（或传 all=true 停止全部活跃会话），避免持续占用算力单元。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "session": {
                    "type": "string",
                    "description": "要停止的会话名称（当 all=false 时必填）",
                },
                "all": {
                    "type": "boolean",
                    "description": "是否停止全部活跃会话（对应 colab stop --all），默认 false",
                    "default": False,
                },
                "auth": {
                    "type": "string",
                    "enum": ["oauth2", "adc"],
                    "description": "可选：鉴权方式（oauth2 或 adc）",
                },
            },
        },
    },
    {
        "name": "colab_file_op",
        "description": (
            "无头 Colab 会话远端文件与依赖操作：支持 ls（列文件）、upload（上传本地文件）、"
            "download（下载远端产物）、rm（删除远端文件）及 install（远端 uv/pip 装包）。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "session": {
                    "type": "string",
                    "description": "目标会话名称",
                },
                "action": {
                    "type": "string",
                    "enum": ["ls", "upload", "download", "rm", "install"],
                    "description": "操作类型：ls | upload | download | rm | install",
                },
                "local_path": {
                    "type": "string",
                    "description": "本机文件路径（upload / download 时必填）",
                },
                "remote_path": {
                    "type": "string",
                    "description": "远端路径（ls 默认 /content；upload / download / rm 时必填）",
                },
                "packages": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "要安装的 Python 包列表（action=install 时必填，如 ['torch', 'transformers']）",
                },
                "timeout_sec": {
                    "type": "integer",
                    "description": "超时秒数（默认 300，范围 15-1800）",
                    "default": 300,
                },
                "auth": {
                    "type": "string",
                    "enum": ["oauth2", "adc"],
                    "description": "可选：鉴权方式（oauth2 或 adc）",
                },
            },
            "required": ["session", "action"],
        },
    },
    {
        "name": "colab_connect",
        "description": (
            "[浏览器模式] 打开并连接浏览器中的 Google Colab 会话（底层调用官方 colab-mcp 的 "
            "open_colab_browser_connection），等待用户在浏览器中确认授权后，自动拉取并返回所有已解锁的 "
            "Colab Notebook 工具及其参数 Schema。日常跑脚本优先用无头工具 colab_gpu_run / colab_session_*。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "timeout_sec": {
                    "type": "integer",
                    "description": "等待浏览器确认连接的超时秒数（默认 75，范围 15-180）",
                    "default": 75,
                },
            },
        },
    },
    {
        "name": "colab_status",
        "description": "[浏览器模式] 查看官方 colab-mcp 子进程状态、浏览器 Colab 会话是否已连接，以及当前已解锁的工具名称列表。",
        "inputSchema": {
            "type": "object",
            "properties": {},
        },
    },
    {
        "name": "colab_list_tools",
        "description": (
            "[浏览器模式] 实时查询官方 colab-mcp 当前可用的全部上游工具及其完整参数 Schema"
            "（当宿主客户端不支持 notifications/tools/list_changed 自动刷新工具列表时使用）。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {},
        },
    },
    {
        "name": "colab_call_tool",
        "description": (
            "[浏览器模式] 调用官方 colab-mcp 已解锁的任意上游 Notebook 工具（例如 add_code_cell、run_code_cell、"
            "get_cells、update_cell、delete_cell 等）。若尚未连接，请先调用 colab_connect。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {
                    "type": "string",
                    "description": "上游 Colab 工具名（从 colab_connect 或 colab_list_tools 获取）",
                },
                "arguments": {
                    "type": "object",
                    "description": "传给该上游工具的参数对象（默认空对象 {}）",
                },
                "timeout_sec": {
                    "type": "integer",
                    "description": "单次工具调用超时秒数（默认 300，范围 5-1800）",
                    "default": 300,
                },
            },
            "required": ["name"],
        },
    },
]


def _subprocess_env() -> dict[str, str]:
    env = os.environ.copy()
    cur = [p for p in env.get("PATH", "").split(":") if p]
    for p in _STANDARD_PATHS:
        if p not in cur:
            cur.append(p)
    env["PATH"] = ":".join(cur)
    env.setdefault("NO_COLOR", "1")
    env.setdefault("TERM", "dumb")
    return env


def _strip_ansi(text: str) -> str:
    return _ANSI_RE.sub("", text or "")


def _decode_maybe_bytes(val: str | bytes | None) -> str:
    if val is None:
        return ""
    if isinstance(val, bytes):
        return val.decode("utf-8", errors="replace")
    return str(val)


def _max_output_chars() -> int:
    raw = os.environ.get("GEMINIDOCK_COLAB_MAX_OUTPUT_CHARS", "").strip()
    if raw:
        try:
            val = int(raw)
            if val >= 256:
                return val
        except ValueError:
            pass
    return _DEFAULT_MAX_OUTPUT_CHARS


def _truncate_output(text: str, limit: int | None = None) -> tuple[str, bool]:
    cap = _max_output_chars() if limit is None else max(256, int(limit))
    if len(text) <= cap:
        return text, False
    head = cap // 2
    tail = cap - head
    omitted = len(text) - cap
    marker = f"\n... [输出过长已截断，省略 {omitted} 字符] ...\n"
    return f"{text[:head]}{marker}{text[-tail:]}", True


def _parse_bool_arg(args: dict[str, Any], key: str, default: bool = False) -> tuple[bool, str | None]:
    val = args.get(key)
    if val is None:
        return default, None
    if isinstance(val, bool):
        return val, None
    if isinstance(val, int) and val in (0, 1):
        return bool(val), None
    if isinstance(val, str):
        low = val.strip().lower()
        if not low:
            return default, None
        if low in ("true", "1", "yes"):
            return True, None
        if low in ("false", "0", "no"):
            return False, None
    return default, f"参数 {key} 必须是布尔值。"


def _validate_session_name(session: str) -> str | None:
    if not session:
        return "缺少必填参数 session。"
    if session.startswith("-"):
        return f"非法 session 名称（不能以 '-' 开头）：{session}"
    if any(ch.isspace() or ord(ch) < 32 for ch in session):
        return f"非法 session 名称（不能包含空白或控制字符）：{session}"
    return None


def _validate_cli_value(val: str, label: str) -> str | None:
    if "\x00" in val:
        return f"参数 {label} 包含非法空字节。"
    if val.startswith("-"):
        return f"参数 {label} 不能以 '-' 开头：{val}"
    return None


def _validate_env_map(env_map: Any) -> tuple[list[str], str | None]:
    if env_map is None:
        return [], None
    if not isinstance(env_map, dict):
        return [], "参数 env 必须是键值对对象。"
    out: list[str] = []
    for k, v in env_map.items():
        ks = str(k).strip()
        if not ks or not _ENV_KEY_RE.match(ks):
            return [], f"非法环境变量名：{k!r}（仅允许字母、数字与下划线，且不能以数字开头）。"
        if isinstance(v, bool) or not isinstance(v, (str, int, float)):
            return [], f"环境变量 {ks} 的值必须是字符串或数字。"
        vs = str(v)
        if "\x00" in vs:
            return [], f"环境变量 {ks} 的值包含非法空字节。"
        out.extend(["--env", f"{ks}={vs}"])
    return out, None


def _kill_process_group(proc: subprocess.Popen[Any]) -> None:
    """终止并彻底收割子进程及其整个进程组（含父先退孙留占管道、孙忽略 SIGTERM 等场景）。"""
    pgid = proc.pid
    can_killpg = pgid > 1 and pgid != os.getpgrp()

    def _group_alive() -> bool:
        if not can_killpg:
            return proc.poll() is None
        try:
            os.killpg(pgid, 0)
            return True
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
        except OSError:
            return proc.poll() is None

    if _group_alive() or proc.poll() is None:
        if can_killpg:
            try:
                os.killpg(pgid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            except OSError:
                if proc.poll() is None:
                    try:
                        proc.terminate()
                    except OSError:
                        pass
        elif proc.poll() is None:
            try:
                proc.terminate()
            except OSError:
                pass

        deadline = time.monotonic() + 2.0
        while time.monotonic() < deadline:
            if proc.poll() is not None and not _group_alive():
                break
            time.sleep(0.05)

        if _group_alive() or proc.poll() is None:
            if can_killpg:
                try:
                    os.killpg(pgid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                except OSError:
                    if proc.poll() is None:
                        try:
                            proc.kill()
                        except OSError:
                            pass
            elif proc.poll() is None:
                try:
                    proc.kill()
                except OSError:
                    pass

    try:
        proc.wait(timeout=2.0)
    except Exception:
        pass


def resolve_colab_mcp_cmd() -> list[str]:
    """Resolve the official browser-mode colab-mcp executable command."""
    env_bin = (
        os.environ.get("GEMINIDOCK_COLAB_MCP_BIN")
        or os.environ.get("COLAB_MCP_BIN")
        or ""
    ).strip()
    if env_bin:
        p = Path(env_bin).expanduser()
        if p.suffix == ".py":
            return [sys.executable, str(p)]
        return [str(p)]

    candidates = [
        SCRIPT_DIR / "colab-mcp" / ".venv" / "bin" / "colab-mcp",
        Path.home() / ".local" / "share" / "geminidock" / "colab-mcp" / ".venv" / "bin" / "colab-mcp",
    ]
    for cand in candidates:
        if cand.is_file() and os.access(cand, os.X_OK):
            return [str(cand)]

    which_bin = shutil.which("colab-mcp", path=_subprocess_env().get("PATH"))
    if which_bin:
        return [which_bin]

    return [str(candidates[0])]


def resolve_colab_cli_cmd() -> list[str]:
    """Resolve the official headless google-colab-cli (`colab`) executable command."""
    env_bin = (
        os.environ.get("GEMINIDOCK_COLAB_CLI_BIN")
        or os.environ.get("COLAB_CLI_BIN")
        or ""
    ).strip()
    if env_bin:
        p = Path(env_bin).expanduser()
        if p.suffix == ".py":
            return [sys.executable, str(p)]
        return [str(p)]

    candidates = [
        SCRIPT_DIR / "colab-mcp" / ".cli-venv" / "bin" / "colab",
        Path.home() / ".local" / "share" / "geminidock" / "colab-mcp" / ".cli-venv" / "bin" / "colab",
    ]
    for cand in candidates:
        if cand.is_file() and os.access(cand, os.X_OK):
            return [str(cand)]

    which_bin = shutil.which("colab", path=_subprocess_env().get("PATH"))
    if which_bin:
        return [which_bin]

    return [str(candidates[0])]


def _looks_like_auth_needed(text: str) -> bool:
    low = (text or "").lower()
    markers = (
        "enter authorization code",
        "accounts.google.com/o/oauth2",
        "applicationdefaultauthcode",
        "eoferror",
        "eof when reading a line",
        "401 unauthorized",
        "403 forbidden",
        "invalid_grant",
        "could not automatically determine credentials",
        "no credentials",
        "not authenticated",
        "reauthentication is needed",
    )
    return any(m in low for m in markers)


def _auth_recovery_hint(auth_mode: str) -> str:
    if auth_mode == "adc":
        return (
            "尚未检测到有效的 Google ADC 凭据。请在终端运行一次：\n"
            "gcloud auth application-default login "
            "--scopes=openid,https://www.googleapis.com/auth/cloud-platform,"
            "https://www.googleapis.com/auth/userinfo.email,"
            "https://www.googleapis.com/auth/colaboratory"
        )
    return (
        "尚未完成 Colab 无头 CLI 一次性登录授权。请在终端运行一次 `colab whoami`，"
        "打开终端打印的 Google 授权链接登录账号并将授权码粘贴回终端；"
        "Token 写入系统钥匙串后，之后即可永久无头后台运行。"
    )


class _PendingRPC:
    def __init__(self) -> None:
        self.event = threading.Event()
        self.response: dict[str, Any] | None = None
        self.error: str | None = None


class ColabMCPBridge:
    """Thread-safe dual-mode MCP server: headless google-colab-cli + browser colab-mcp."""

    def __init__(
        self,
        upstream_cmd: list[str] | None = None,
        cli_cmd: list[str] | None = None,
        client_out=None,
    ) -> None:
        self.upstream_cmd = upstream_cmd or resolve_colab_mcp_cmd()
        self.cli_cmd = cli_cmd or resolve_colab_cli_cmd()
        self._client_out = client_out or sys.stdout
        self._client_write_lock = threading.Lock()
        self._upstream_write_lock = threading.Lock()
        self._lifecycle_lock = threading.RLock()
        self._startup_lock = threading.Lock()
        self._pending_lock = threading.Lock()
        self._active_cli_lock = threading.Lock()
        self._active_cli_procs: set[subprocess.Popen[Any]] = set()

        self._proc: subprocess.Popen[str] | None = None
        self._started = False
        self._last_start_error = ""
        self._next_rpc_id = 100000
        self._pending: dict[int, _PendingRPC] = {}
        self._stderr_tail: collections.deque[str] = collections.deque(maxlen=40)
        self._cached_upstream_tools: list[dict[str, Any]] = []
        self._list_changed_event = threading.Event()

    def _emit_client(self, payload: dict[str, Any]) -> None:
        line = json.dumps(payload, ensure_ascii=False) + "\n"
        with self._client_write_lock:
            self._client_out.write(line)
            self._client_out.flush()

    def _is_proc_alive(self) -> bool:
        return self._proc is not None and self._proc.poll() is None

    def _fail_all_pending(self, reason: str) -> None:
        with self._pending_lock:
            items = list(self._pending.values())
            self._pending.clear()
        for slot in items:
            slot.error = reason
            slot.event.set()

    def _stderr_reader_loop(self, proc: subprocess.Popen[str]) -> None:
        assert proc.stderr is not None
        try:
            for raw in proc.stderr:
                text = raw.rstrip("\r\n")
                if text:
                    self._stderr_tail.append(text)
        except Exception:
            pass

    def _stdout_reader_loop(self, proc: subprocess.Popen[str]) -> None:
        assert proc.stdout is not None
        try:
            for raw in proc.stdout:
                line = raw.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except json.JSONDecodeError:
                    self._stderr_tail.append(f"[non-json stdout] {line[:200]}")
                    continue
                if not isinstance(msg, dict):
                    continue

                if "id" in msg and ("result" in msg or "error" in msg):
                    rpc_id = msg.get("id")
                    with self._pending_lock:
                        slot = self._pending.pop(rpc_id, None) if isinstance(rpc_id, int) else None
                    if slot is not None:
                        slot.response = msg
                        slot.event.set()
                    continue

                method = msg.get("method")
                if "id" in msg and method:
                    try:
                        self._send_upstream_raw({"jsonrpc": "2.0", "id": msg["id"], "result": {}})
                    except Exception:
                        pass
                    continue

                if method:
                    if method == "notifications/tools/list_changed":
                        self._list_changed_event.set()
                        self._emit_client({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
                    elif method in ("notifications/progress", "notifications/message"):
                        self._emit_client(msg)
        finally:
            is_current = False
            with self._lifecycle_lock:
                if self._proc is proc:
                    is_current = True
                    self._started = False
            rc = proc.poll()
            if rc is None:
                try:
                    rc = proc.wait(timeout=1.0)
                except Exception:
                    rc = proc.poll()
            if is_current:
                self._fail_all_pending(f"上游 colab-mcp 进程已退出 (exit={rc})")

    def _send_upstream_raw(self, payload: dict[str, Any]) -> None:
        proc = self._proc
        if proc is None or proc.stdin is None or proc.poll() is not None:
            raise RuntimeError("上游 colab-mcp 未运行")
        line = json.dumps(payload, ensure_ascii=False) + "\n"
        with self._upstream_write_lock:
            proc.stdin.write(line)
            proc.stdin.flush()

    def _rpc_upstream(self, method: str, params: dict[str, Any] | None = None, timeout_sec: float = 30.0) -> dict[str, Any]:
        with self._pending_lock:
            self._next_rpc_id += 1
            rpc_id = self._next_rpc_id
            slot = _PendingRPC()
            self._pending[rpc_id] = slot

        req: dict[str, Any] = {"jsonrpc": "2.0", "id": rpc_id, "method": method}
        if params is not None:
            req["params"] = params

        try:
            self._send_upstream_raw(req)
        except Exception as exc:
            with self._pending_lock:
                self._pending.pop(rpc_id, None)
            raise RuntimeError(f"发送上游请求失败 ({method}): {exc}") from exc

        if not slot.event.wait(timeout=timeout_sec):
            with self._pending_lock:
                self._pending.pop(rpc_id, None)
            raise TimeoutError(f"等待上游 colab-mcp 响应超时（{method}，>{timeout_sec:.0f}s）")

        if slot.error is not None:
            raise RuntimeError(slot.error)
        assert slot.response is not None
        return slot.response

    def ensure_started(self, timeout_sec: float | None = None) -> tuple[bool, str]:
        if timeout_sec is None:
            try:
                timeout_sec = float(os.environ.get("GEMINIDOCK_COLAB_STARTUP_TIMEOUT_SEC", "20"))
            except ValueError:
                timeout_sec = 20.0

        with self._lifecycle_lock:
            if self._started and self._is_proc_alive():
                return True, ""

        with self._startup_lock:
            with self._lifecycle_lock:
                if self._started and self._is_proc_alive():
                    return True, ""

                self._cleanup_proc_locked()
                exe = self.upstream_cmd[0]
                if "/" in exe and not Path(exe).exists():
                    self._last_start_error = (
                        f"未找到官方 colab-mcp 可执行文件：{exe}。"
                        "请先运行 bash setup-colab.sh 完成安装。"
                    )
                    return False, self._last_start_error

                try:
                    proc = subprocess.Popen(
                        self.upstream_cmd,
                        stdin=subprocess.PIPE,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                        text=True,
                        errors="replace",
                        bufsize=1,
                        env=_subprocess_env(),
                        start_new_session=True,
                    )
                except OSError as exc:
                    self._last_start_error = (
                        f"启动官方 colab-mcp 失败 ({' '.join(self.upstream_cmd)}): {exc}。"
                        "请运行 bash setup-colab.sh 重新安装。"
                    )
                    return False, self._last_start_error

                self._proc = proc
                self._stderr_tail.clear()
                threading.Thread(target=self._stdout_reader_loop, args=(proc,), daemon=True).start()
                threading.Thread(target=self._stderr_reader_loop, args=(proc,), daemon=True).start()

            try:
                init_resp = self._rpc_upstream(
                    "initialize",
                    {
                        "protocolVersion": PROTOCOL_VERSION,
                        "capabilities": {},
                        "clientInfo": SERVER_INFO,
                    },
                    timeout_sec=timeout_sec,
                )
                if "error" in init_resp:
                    raise RuntimeError(f"上游 initialize 失败: {init_resp['error']}")
                self._send_upstream_raw({"jsonrpc": "2.0", "method": "notifications/initialized"})
                with self._lifecycle_lock:
                    self._started = True
                    self._last_start_error = ""
                try:
                    self._refresh_upstream_tools(timeout_sec=5.0)
                except Exception:
                    pass
                return True, ""
            except Exception as exc:
                tail = " | ".join(list(self._stderr_tail)[-5:])
                err = f"初始化官方 colab-mcp 失败: {exc}" + (f" (stderr: {tail})" if tail else "")
                with self._lifecycle_lock:
                    self._last_start_error = err
                    if self._proc is proc:
                        self._cleanup_proc_locked()
                return False, err

    def _cleanup_proc_locked(self) -> None:
        proc = self._proc
        self._proc = None
        self._started = False
        if proc is None:
            return
        _kill_process_group(proc)
        for stream in (proc.stdin, proc.stdout, proc.stderr):
            try:
                if stream is not None:
                    stream.close()
            except Exception:
                pass

    def close(self) -> None:
        with self._active_cli_lock:
            active_cli = list(self._active_cli_procs)
            self._active_cli_procs.clear()
        for cli_proc in active_cli:
            try:
                _kill_process_group(cli_proc)
            except Exception:
                pass
        with self._lifecycle_lock:
            self._cleanup_proc_locked()
        self._fail_all_pending("colab-mcp 桥接进程正在关闭")

    # ------------------------------------------------------------------
    # Headless google-colab-cli helpers & tool handlers
    # ------------------------------------------------------------------

    def _cli_exists(self) -> bool:
        if len(self.cli_cmd) >= 2 and self.cli_cmd[0] == sys.executable:
            return Path(self.cli_cmd[1]).is_file()
        exe = self.cli_cmd[0]
        if "/" in exe:
            return Path(exe).is_file() and os.access(exe, os.X_OK)
        return shutil.which(exe, path=_subprocess_env().get("PATH")) is not None

    @staticmethod
    def _resolve_auth_mode(args: dict[str, Any]) -> str:
        raw = str(args.get("auth") or os.environ.get("GEMINIDOCK_COLAB_AUTH") or "oauth2").strip().lower()
        return raw if raw in VALID_AUTH_MODES else "oauth2"

    @staticmethod
    def _validate_accelerator(args: dict[str, Any]) -> tuple[str, str, str | None]:
        gpu = str(args.get("gpu") or "").strip().upper()
        tpu = str(args.get("tpu") or "").strip().upper()
        if gpu and tpu:
            return "", "", "参数 gpu 与 tpu 互斥，不能同时指定。"
        if gpu and gpu not in VALID_GPUS:
            return "", "", f"不支持的 gpu 型号：{gpu}（允许值：{', '.join(sorted(VALID_GPUS))}）。"
        if tpu and tpu not in VALID_TPUS:
            return "", "", f"不支持的 tpu 型号：{tpu}（允许值：{', '.join(sorted(VALID_TPUS))}）。"
        return gpu, tpu, None

    @staticmethod
    def _clamp_timeout(raw: Any, default_sec: float, min_sec: float = 15.0, max_sec: float = 3600.0) -> float:
        if raw is None or isinstance(raw, bool):
            return default_sec
        try:
            val = float(raw)
            if not math.isfinite(val):
                return default_sec
            return max(min_sec, min(max_sec, val))
        except (TypeError, ValueError):
            return default_sec

    def _run_colab_cli(
        self,
        subargs: list[str],
        *,
        auth_mode: str = "oauth2",
        stdin_text: str | None = None,
        timeout_sec: float = 120.0,
    ) -> dict[str, Any]:
        if not self._cli_exists():
            return {
                "ok": False,
                "exit_code": 127,
                "stdout": "",
                "stderr": f"未找到官方 google-colab-cli 可执行文件：{self.cli_cmd[-1]}。请运行 bash setup-colab.sh 安装。",
                "auth_required": False,
            }

        full_cmd = list(self.cli_cmd) + ["--auth", auth_mode] + list(subargs)
        try:
            proc = subprocess.Popen(
                full_cmd,
                stdin=subprocess.PIPE if stdin_text is not None else subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                errors="replace",
                env=_subprocess_env(),
                start_new_session=True,
            )
        except OSError as exc:
            return {
                "ok": False,
                "exit_code": 126,
                "stdout": "",
                "stderr": f"调用 colab CLI 失败：{exc}",
                "auth_required": False,
            }

        with self._active_cli_lock:
            self._active_cli_procs.add(proc)
        try:
            raw_out, raw_err = proc.communicate(input=stdin_text, timeout=timeout_sec)
            stdout_full = _strip_ansi(_decode_maybe_bytes(raw_out)).strip()
            stderr_full = _strip_ansi(_decode_maybe_bytes(raw_err)).strip()
            combined = f"{stdout_full}\n{stderr_full}"
            auth_needed = proc.returncode != 0 and _looks_like_auth_needed(combined)
            stdout, out_trunc = _truncate_output(stdout_full)
            stderr, err_trunc = _truncate_output(stderr_full)
            return {
                "ok": proc.returncode == 0,
                "exit_code": proc.returncode,
                "stdout": stdout,
                "stderr": stderr,
                "stdout_truncated": out_trunc,
                "stderr_truncated": err_trunc,
                "auth_required": auth_needed,
            }
        except subprocess.TimeoutExpired as exc:
            _kill_process_group(proc)
            rem_out, rem_err = "", ""
            try:
                rem_out, rem_err = proc.communicate(timeout=2.0)
            except Exception:
                pass
            stdout_full = _strip_ansi(_decode_maybe_bytes(exc.stdout) + _decode_maybe_bytes(rem_out)).strip()
            stderr_full = _strip_ansi(_decode_maybe_bytes(exc.stderr) + _decode_maybe_bytes(rem_err)).strip()
            stdout, out_trunc = _truncate_output(stdout_full)
            stderr, err_trunc = _truncate_output(stderr_full)
            return {
                "ok": False,
                "exit_code": 124,
                "stdout": stdout,
                "stderr": f"执行超时（>{timeout_sec:.0f}s）" + (f"：{stderr}" if stderr else ""),
                "stdout_truncated": out_trunc,
                "stderr_truncated": err_trunc,
                "auth_required": False,
            }
        finally:
            with self._active_cli_lock:
                self._active_cli_procs.discard(proc)
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                try:
                    if stream is not None:
                        stream.close()
                except Exception:
                    pass

    def _format_cli_tool_result(
        self,
        res: dict[str, Any],
        *,
        auth_mode: str,
        extra: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "ok": res["ok"],
            "exit_code": res["exit_code"],
            "stdout": res["stdout"],
            "stderr": res["stderr"],
        }
        if res.get("stdout_truncated"):
            payload["stdout_truncated"] = True
        if res.get("stderr_truncated"):
            payload["stderr_truncated"] = True
        if extra:
            payload.update(extra)
        if res.get("auth_required"):
            payload["auth_required"] = True
            payload["hint"] = _auth_recovery_hint(auth_mode)
        return {
            "isError": not res["ok"],
            "content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}],
        }

    def _handle_colab_headless_status(self, args: dict[str, Any]) -> dict[str, Any]:
        auth_mode = self._resolve_auth_mode(args)
        installed = self._cli_exists()
        if not installed:
            payload = {
                "cli_installed": False,
                "cli_cmd": self.cli_cmd,
                "auth_mode": auth_mode,
                "authenticated": False,
                "error": "未安装官方 google-colab-cli，请运行 bash setup-colab.sh 完成安装。",
            }
            return {"isError": True, "content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}]}

        ver_res = self._run_colab_cli(["version"], auth_mode=auth_mode, timeout_sec=15.0)
        who_res = self._run_colab_cli(["whoami"], auth_mode=auth_mode, timeout_sec=20.0)
        authenticated = bool(who_res["ok"] and not who_res["auth_required"])
        sessions_text = ""
        usage_text = ""
        if authenticated:
            sess_res = self._run_colab_cli(["sessions"], auth_mode=auth_mode, timeout_sec=20.0)
            sessions_text = sess_res["stdout"] or sess_res["stderr"]
            usage_res = self._run_colab_cli(["usage"], auth_mode=auth_mode, timeout_sec=20.0)
            usage_text = usage_res["stdout"] or usage_res["stderr"]

        payload = {
            "cli_installed": True,
            "cli_cmd": self.cli_cmd,
            "cli_version": ver_res["stdout"] if ver_res["ok"] else "",
            "auth_mode": auth_mode,
            "authenticated": authenticated,
            "whoami": who_res["stdout"] if authenticated else "",
            "sessions": sessions_text,
            "usage": usage_text,
            "hint": "" if authenticated else _auth_recovery_hint(auth_mode),
        }
        if not authenticated and who_res["stderr"]:
            payload["auth_detail"] = who_res["stderr"][:400]
        return {
            "isError": False,
            "content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}],
        }

    def _handle_colab_gpu_run(self, args: dict[str, Any]) -> dict[str, Any]:
        auth_mode = self._resolve_auth_mode(args)
        code = args.get("code")
        script_path_raw = str(args.get("script_path") or "").strip()
        if (code is None or str(code) == "") and not script_path_raw:
            return {"isError": True, "content": [{"type": "text", "text": "colab_gpu_run 必须提供 code 或 script_path 之一。"}]}
        if code and script_path_raw:
            return {"isError": True, "content": [{"type": "text", "text": "code 与 script_path 只需提供一个。"}]}

        gpu, tpu, accel_err = self._validate_accelerator(args)
        if accel_err:
            return {"isError": True, "content": [{"type": "text", "text": accel_err}]}

        timeout_sec = self._clamp_timeout(args.get("timeout_sec"), default_sec=600.0, min_sec=15.0, max_sec=3600.0)
        keep, keep_err = _parse_bool_arg(args, "keep", False)
        if keep_err:
            return {"isError": True, "content": [{"type": "text", "text": keep_err}]}
        high_mem, hm_err = _parse_bool_arg(args, "high_mem", False)
        if hm_err:
            return {"isError": True, "content": [{"type": "text", "text": hm_err}]}
        session = str(args.get("session") or "").strip()
        if session:
            sess_err = _validate_session_name(session)
            if sess_err:
                return {"isError": True, "content": [{"type": "text", "text": sess_err}]}

        subargs = ["run", "--timeout", str(int(timeout_sec))]
        if session:
            subargs.extend(["-s", session])
        if gpu:
            subargs.extend(["--gpu", gpu])
        if tpu:
            subargs.extend(["--tpu", tpu])
        if high_mem:
            subargs.append("--high-mem")
        if keep:
            subargs.append("--keep")

        env_flags, env_err = _validate_env_map(args.get("env"))
        if env_err:
            return {"isError": True, "content": [{"type": "text", "text": env_err}]}
        subargs.extend(env_flags)

        temp_script: Path | None = None
        try:
            if script_path_raw:
                script_p = Path(script_path_raw).expanduser().resolve()
                if not script_p.is_file():
                    return {"isError": True, "content": [{"type": "text", "text": f"本地脚本不存在：{script_p}"}]}
                target_script = str(script_p)
            else:
                fd, tmp_name = tempfile.mkstemp(prefix="geminidock-colab-", suffix=".py")
                temp_script = Path(tmp_name)
                with os.fdopen(fd, "w", encoding="utf-8") as f:
                    f.write(str(code))
                os.chmod(tmp_name, 0o600)
                target_script = tmp_name

            # 插入 `--` 终止 colab run 自身选项解析，防止 script_args 中的 `--keep`/`--gpu` 反向注入 CLI 标志
            subargs.extend(["--", target_script])
            script_args = args.get("script_args")
            if script_args is not None:
                if not isinstance(script_args, list):
                    return {"isError": True, "content": [{"type": "text", "text": "参数 script_args 必须是字符串数组。"}]}
                for x in script_args:
                    if not isinstance(x, str):
                        return {"isError": True, "content": [{"type": "text", "text": "参数 script_args 的每一项都必须是字符串。"}]}
                    xs = x
                    if "\x00" in xs:
                        return {"isError": True, "content": [{"type": "text", "text": "参数 script_args 包含非法空字节。"}]}
                    subargs.append(xs)

            res = self._run_colab_cli(subargs, auth_mode=auth_mode, timeout_sec=timeout_sec + 60.0)
            extra = {
                "accelerator": gpu or tpu or "CPU",
                "vm_released": (not keep) and res["ok"],
            }
            if session:
                extra["session"] = session
            return self._format_cli_tool_result(res, auth_mode=auth_mode, extra=extra)
        finally:
            if temp_script is not None:
                try:
                    temp_script.unlink(missing_ok=True)
                except OSError:
                    pass

    def _handle_colab_session_new(self, args: dict[str, Any]) -> dict[str, Any]:
        auth_mode = self._resolve_auth_mode(args)
        session = str(args.get("session") or "").strip()
        sess_err = _validate_session_name(session)
        if sess_err:
            return {"isError": True, "content": [{"type": "text", "text": sess_err}]}
        gpu, tpu, accel_err = self._validate_accelerator(args)
        if accel_err:
            return {"isError": True, "content": [{"type": "text", "text": accel_err}]}
        high_mem, hm_err = _parse_bool_arg(args, "high_mem", False)
        if hm_err:
            return {"isError": True, "content": [{"type": "text", "text": hm_err}]}

        timeout_sec = self._clamp_timeout(args.get("timeout_sec"), default_sec=180.0, min_sec=15.0, max_sec=600.0)
        subargs = ["new", "-s", session]
        if gpu:
            subargs.extend(["--gpu", gpu])
        if tpu:
            subargs.extend(["--tpu", tpu])
        if high_mem:
            subargs.append("--high-mem")

        res = self._run_colab_cli(subargs, auth_mode=auth_mode, timeout_sec=timeout_sec)
        extra: dict[str, Any] = {"session": session, "accelerator": gpu or tpu or "CPU"}
        if not res["ok"] and ("400" in res["stderr"] or "400" in res["stdout"]) and (gpu or tpu):
            extra["hint"] = f"账号当前可能未开通 {gpu or tpu} 配额，可改用 gpu='T4' 或省略 gpu 参数使用 CPU。"
        return self._format_cli_tool_result(res, auth_mode=auth_mode, extra=extra)

    def _handle_colab_session_exec(self, args: dict[str, Any]) -> dict[str, Any]:
        auth_mode = self._resolve_auth_mode(args)
        session = str(args.get("session") or "").strip()
        sess_err = _validate_session_name(session)
        if sess_err:
            return {"isError": True, "content": [{"type": "text", "text": sess_err}]}
        code = args.get("code")
        file_path_raw = str(args.get("file_path") or "").strip()
        if (code is None or str(code) == "") and not file_path_raw:
            return {"isError": True, "content": [{"type": "text", "text": "colab_session_exec 必须提供 code 或 file_path 之一。"}]}
        if code and file_path_raw:
            return {"isError": True, "content": [{"type": "text", "text": "code 与 file_path 只需提供一个。"}]}

        timeout_sec = self._clamp_timeout(args.get("timeout_sec"), default_sec=600.0, min_sec=15.0, max_sec=3600.0)
        subargs = ["exec", "-s", session, "--timeout", str(int(timeout_sec))]
        stdin_text: str | None = None
        if file_path_raw:
            fp = Path(file_path_raw).expanduser().resolve()
            if not fp.is_file():
                return {"isError": True, "content": [{"type": "text", "text": f"本地文件不存在：{fp}"}]}
            subargs.extend(["-f", str(fp)])
        else:
            stdin_text = str(code)

        output_image = str(args.get("output_image") or "").strip()
        if output_image:
            subargs.extend(["--output-image", str(Path(output_image).expanduser().resolve())])

        env_flags, env_err = _validate_env_map(args.get("env"))
        if env_err:
            return {"isError": True, "content": [{"type": "text", "text": env_err}]}
        subargs.extend(env_flags)

        res = self._run_colab_cli(subargs, auth_mode=auth_mode, stdin_text=stdin_text, timeout_sec=timeout_sec + 30.0)
        return self._format_cli_tool_result(res, auth_mode=auth_mode, extra={"session": session})

    def _handle_colab_session_stop(self, args: dict[str, Any]) -> dict[str, Any]:
        auth_mode = self._resolve_auth_mode(args)
        stop_all, all_err = _parse_bool_arg(args, "all", False)
        if all_err:
            return {"isError": True, "content": [{"type": "text", "text": all_err}]}
        session = str(args.get("session") or "").strip()
        if not stop_all:
            if not session:
                return {"isError": True, "content": [{"type": "text", "text": "请提供 session 名称，或传 all=true 停止全部活跃会话。"}]}
            sess_err = _validate_session_name(session)
            if sess_err:
                return {"isError": True, "content": [{"type": "text", "text": sess_err}]}
        subargs = ["stop", "--all"] if stop_all else ["stop", "-s", session]
        res = self._run_colab_cli(subargs, auth_mode=auth_mode, timeout_sec=60.0)
        return self._format_cli_tool_result(res, auth_mode=auth_mode, extra={"session": session, "all": stop_all})

    def _handle_colab_file_op(self, args: dict[str, Any]) -> dict[str, Any]:
        auth_mode = self._resolve_auth_mode(args)
        session = str(args.get("session") or "").strip()
        action = str(args.get("action") or "").strip().lower()
        sess_err = _validate_session_name(session)
        if sess_err:
            return {"isError": True, "content": [{"type": "text", "text": sess_err}]}
        if action not in ("ls", "upload", "download", "rm", "install"):
            return {"isError": True, "content": [{"type": "text", "text": f"不支持的 action：{action}（支持 ls/upload/download/rm/install）。"}]}

        timeout_sec = self._clamp_timeout(args.get("timeout_sec"), default_sec=300.0, min_sec=15.0, max_sec=1800.0)
        local_path = str(args.get("local_path") or "").strip()
        remote_path = str(args.get("remote_path") or "").strip()
        if remote_path:
            rp_err = _validate_cli_value(remote_path, "remote_path")
            if rp_err:
                return {"isError": True, "content": [{"type": "text", "text": rp_err}]}

        if action == "ls":
            subargs = ["ls", "-s", session]
            if remote_path:
                subargs.append(remote_path)
        elif action == "upload":
            if not local_path or not remote_path:
                return {"isError": True, "content": [{"type": "text", "text": "upload 必须提供 local_path 与 remote_path。"}]}
            lp = Path(local_path).expanduser().resolve()
            if not lp.is_file():
                return {"isError": True, "content": [{"type": "text", "text": f"本地待上传文件不存在：{lp}"}]}
            subargs = ["upload", "-s", session, str(lp), remote_path]
        elif action == "download":
            if not remote_path or not local_path:
                return {"isError": True, "content": [{"type": "text", "text": "download 必须提供 remote_path 与 local_path。"}]}
            subargs = ["download", "-s", session, remote_path, str(Path(local_path).expanduser().resolve())]
        elif action == "rm":
            if not remote_path:
                return {"isError": True, "content": [{"type": "text", "text": "rm 必须提供 remote_path。"}]}
            subargs = ["rm", "-s", session, remote_path]
        else:  # install
            pkgs = args.get("packages")
            if not isinstance(pkgs, list):
                return {"isError": True, "content": [{"type": "text", "text": "install 必须提供非空 packages 列表。"}]}
            clean_pkgs: list[str] = []
            for p in pkgs:
                if not isinstance(p, str):
                    return {"isError": True, "content": [{"type": "text", "text": "参数 packages 的每一项都必须是字符串。"}]}
                ps = p.strip()
                if not ps:
                    continue
                p_err = _validate_cli_value(ps, "packages")
                if p_err:
                    return {"isError": True, "content": [{"type": "text", "text": p_err}]}
                clean_pkgs.append(ps)
            if not clean_pkgs:
                return {"isError": True, "content": [{"type": "text", "text": "install 必须提供非空 packages 列表。"}]}
            subargs = ["install", "-s", session] + clean_pkgs

        res = self._run_colab_cli(subargs, auth_mode=auth_mode, timeout_sec=timeout_sec)
        return self._format_cli_tool_result(res, auth_mode=auth_mode, extra={"session": session, "action": action})

    # ------------------------------------------------------------------
    # Browser colab-mcp helpers & tool handlers (backward-compatible)
    # ------------------------------------------------------------------

    def _refresh_upstream_tools(self, timeout_sec: float = 8.0) -> list[dict[str, Any]]:
        resp = self._rpc_upstream("tools/list", {}, timeout_sec=timeout_sec)
        if "error" in resp:
            raise RuntimeError(f"上游 tools/list 失败: {resp['error']}")
        tools = (resp.get("result") or {}).get("tools") or []
        if isinstance(tools, list):
            self._cached_upstream_tools = [t for t in tools if isinstance(t, dict) and t.get("name")]
        return list(self._cached_upstream_tools)

    @staticmethod
    def _unlocked_tools_from(upstream_tools: list[dict[str, Any]]) -> list[dict[str, Any]]:
        return [t for t in upstream_tools if t.get("name") != "open_colab_browser_connection"]

    @staticmethod
    def _summarize_tool(tool: dict[str, Any]) -> dict[str, Any]:
        return {
            "name": tool.get("name", ""),
            "description": tool.get("description", ""),
            "inputSchema": tool.get("inputSchema") or {"type": "object", "properties": {}},
        }

    def _merged_tools_list(self) -> list[dict[str, Any]]:
        ok, _ = self.ensure_started()
        upstream_tools: list[dict[str, Any]] = []
        if ok:
            try:
                upstream_tools = self._refresh_upstream_tools(timeout_sec=5.0)
            except Exception:
                upstream_tools = list(self._cached_upstream_tools)
        merged = list(BRIDGE_TOOLS)
        seen = set(BRIDGE_TOOL_NAMES)
        for tool in upstream_tools:
            name = str(tool.get("name") or "")
            if name and name not in seen:
                merged.append(tool)
                seen.add(name)
        return merged

    def _handle_colab_status(self) -> dict[str, Any]:
        ok, err = self.ensure_started()
        upstream_tools: list[dict[str, Any]] = []
        if ok:
            try:
                upstream_tools = self._refresh_upstream_tools(timeout_sec=5.0)
            except Exception as exc:
                err = str(exc)
        unlocked = self._unlocked_tools_from(upstream_tools)
        payload = {
            "upstream_running": ok and self._is_proc_alive(),
            "upstream_cmd": self.upstream_cmd,
            "headless_cli_installed": self._cli_exists(),
            "headless_cli_cmd": self.cli_cmd,
            "connected": len(unlocked) > 0,
            "unlocked_tool_count": len(unlocked),
            "unlocked_tools": [t["name"] for t in unlocked],
            "all_upstream_tools": [t["name"] for t in upstream_tools],
            "error": err or self._last_start_error,
        }
        return {
            "isError": not ok,
            "content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}],
        }

    def _handle_colab_list_tools(self) -> dict[str, Any]:
        ok, err = self.ensure_started()
        if not ok:
            return {"isError": True, "content": [{"type": "text", "text": err}]}
        try:
            upstream_tools = self._refresh_upstream_tools(timeout_sec=10.0)
        except Exception as exc:
            return {"isError": True, "content": [{"type": "text", "text": f"获取 Colab 工具列表失败: {exc}"}]}
        unlocked = self._unlocked_tools_from(upstream_tools)
        payload = {
            "connected": len(unlocked) > 0,
            "unlocked_tool_count": len(unlocked),
            "tools": [self._summarize_tool(t) for t in upstream_tools],
            "hint": (
                "已连接 Colab 浏览器会话，可使用 colab_call_tool(name=..., arguments=...) 调用上述任意工具。"
                if unlocked
                else "当前尚未连接 Colab 浏览器会话；如只需无头跑 GPU 脚本请优先用 colab_gpu_run，如需编辑网页 Notebook 请调用 colab_connect。"
            ),
        }
        return {"content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}]}

    def _handle_colab_connect(self, args: dict[str, Any]) -> dict[str, Any]:
        ok, err = self.ensure_started()
        if not ok:
            return {"isError": True, "content": [{"type": "text", "text": err}]}

        timeout_sec = self._clamp_timeout(args.get("timeout_sec"), default_sec=75.0, min_sec=15.0, max_sec=180.0)

        self._list_changed_event.clear()
        try:
            resp = self._rpc_upstream(
                "tools/call",
                {"name": "open_colab_browser_connection", "arguments": {}},
                timeout_sec=timeout_sec,
            )
        except Exception as exc:
            return {"isError": True, "content": [{"type": "text", "text": f"连接 Colab 失败: {exc}"}]}

        if "error" in resp:
            return {"isError": True, "content": [{"type": "text", "text": f"open_colab_browser_connection 返回错误: {resp['error']}"}]}

        call_result = resp.get("result") or {}
        self._list_changed_event.wait(timeout=1.0)
        upstream_tools: list[dict[str, Any]] = []
        try:
            upstream_tools = self._refresh_upstream_tools(timeout_sec=8.0)
        except Exception:
            upstream_tools = list(self._cached_upstream_tools)

        unlocked = self._unlocked_tools_from(upstream_tools)
        raw_text = ""
        for item in call_result.get("content") or []:
            if isinstance(item, dict) and item.get("type") == "text":
                raw_text += str(item.get("text") or "")
        structured = call_result.get("structuredContent") or {}
        reported_ok = (structured.get("result") is True) or (raw_text.strip().lower() == "true")
        connected = len(unlocked) > 0 or reported_ok

        payload = {
            "connected": connected,
            "message": (
                f"已连接浏览器中的 Google Colab 会话，共解锁 {len(unlocked)} 个 Notebook 工具。"
                "可直接用 colab_call_tool(name=..., arguments=...) 调用。"
                if connected
                else "未能在超时时间内完成 Colab 浏览器连接。请在刚打开的 Colab 标签页中登录 Google 账号并点击允许连接，然后重新调用 colab_connect。"
            ),
            "unlocked_tool_count": len(unlocked),
            "tools": [self._summarize_tool(t) for t in unlocked],
        }
        return {
            "isError": not connected,
            "content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}],
        }

    def _handle_colab_call_tool(self, args: dict[str, Any]) -> dict[str, Any]:
        tool_name = str(args.get("name") or "").strip()
        if not tool_name:
            return {"isError": True, "content": [{"type": "text", "text": "缺少必填参数 name（上游 Colab 工具名）。"}]}
        if tool_name in BRIDGE_TOOL_NAMES:
            return {"isError": True, "content": [{"type": "text", "text": f"不能通过 colab_call_tool 递归调用桥接工具 {tool_name}。"}]}

        tool_args = args.get("arguments")
        if tool_args is None:
            tool_args = {}
        if not isinstance(tool_args, dict):
            return {"isError": True, "content": [{"type": "text", "text": "参数 arguments 必须是 JSON 对象。"}]}

        timeout_sec = self._clamp_timeout(args.get("timeout_sec"), default_sec=300.0, min_sec=5.0, max_sec=1800.0)
        return self._forward_upstream_tool(tool_name, tool_args, timeout_sec=timeout_sec)

    def _forward_upstream_tool(self, tool_name: str, tool_args: dict[str, Any], timeout_sec: float = 300.0) -> dict[str, Any]:
        ok, err = self.ensure_started()
        if not ok:
            return {"isError": True, "content": [{"type": "text", "text": err}]}
        try:
            resp = self._rpc_upstream(
                "tools/call",
                {"name": tool_name, "arguments": tool_args},
                timeout_sec=timeout_sec,
            )
        except Exception as exc:
            return {"isError": True, "content": [{"type": "text", "text": f"调用上游工具 {tool_name} 失败: {exc}"}]}

        if "error" in resp:
            err_msg = resp["error"].get("message") if isinstance(resp["error"], dict) else str(resp["error"])
            return {
                "isError": True,
                "content": [
                    {
                        "type": "text",
                        "text": (
                            f"调用上游工具 {tool_name} 失败：{err_msg}\n"
                            "提示：若尚未连接浏览器或标签页已断开，请先调用 colab_connect，再用 colab_list_tools 确认可用工具名。"
                        ),
                    }
                ],
            }
        result = resp.get("result")
        if isinstance(result, dict):
            return result
        return {"content": [{"type": "text", "text": json.dumps(result, ensure_ascii=False)}]}

    @staticmethod
    def _valid_rpc_id(raw_id: Any) -> bool:
        return isinstance(raw_id, (str, int)) and not isinstance(raw_id, bool)

    def handle_request(self, req: dict[str, Any]) -> dict[str, Any] | None:
        method = req.get("method")
        has_id = "id" in req
        req_id = req.get("id")
        raw_params = req.get("params")

        if not isinstance(method, str) or not method.strip():
            safe_id = req_id if self._valid_rpc_id(req_id) else None
            return {"jsonrpc": "2.0", "id": safe_id, "error": {"code": -32600, "message": "Invalid Request: method must be a non-empty string"}}

        if method == "notifications/initialized" or not has_id:
            return None
        if not self._valid_rpc_id(req_id):
            return {"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Invalid Request: id must be a string or integer"}}

        if raw_params is None:
            params: dict[str, Any] = {}
        elif isinstance(raw_params, dict):
            params = raw_params
        else:
            return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32602, "message": "Invalid params: params must be an object"}}

        if method == "initialize":
            self.ensure_started()
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": PROTOCOL_VERSION,
                    "capabilities": {"tools": {"listChanged": True}},
                    "serverInfo": SERVER_INFO,
                },
            }

        if method == "ping":
            return {"jsonrpc": "2.0", "id": req_id, "result": {}}

        if method == "tools/list":
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"tools": self._merged_tools_list()},
            }

        if method == "tools/call":
            name = str(params.get("name") or "")
            raw_args = params.get("arguments")
            if raw_args is None:
                args: dict[str, Any] = {}
            elif isinstance(raw_args, dict):
                args = raw_args
            else:
                return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32602, "message": "Invalid params: arguments must be an object"}}

            if name == "colab_headless_status":
                res = self._handle_colab_headless_status(args)
            elif name == "colab_gpu_run":
                res = self._handle_colab_gpu_run(args)
            elif name == "colab_session_new":
                res = self._handle_colab_session_new(args)
            elif name == "colab_session_exec":
                res = self._handle_colab_session_exec(args)
            elif name == "colab_session_stop":
                res = self._handle_colab_session_stop(args)
            elif name == "colab_file_op":
                res = self._handle_colab_file_op(args)
            elif name == "colab_connect":
                res = self._handle_colab_connect(args)
            elif name == "colab_status":
                res = self._handle_colab_status()
            elif name == "colab_list_tools":
                res = self._handle_colab_list_tools()
            elif name == "colab_call_tool":
                res = self._handle_colab_call_tool(args)
            elif name:
                t_sec = 75.0 if name == "open_colab_browser_connection" else 300.0
                res = self._forward_upstream_tool(name, args, timeout_sec=t_sec)
            else:
                return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32602, "message": "Missing tool name"}}
            return {"jsonrpc": "2.0", "id": req_id, "result": res}

        return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": f"Method not found: {method}"}}


def main() -> int:
    bridge = ColabMCPBridge()
    interrupted = False

    def _on_signal(_signum, _frame):
        nonlocal interrupted
        interrupted = True
        # 仅触发主线程退出，交由 finally 先行 bridge.close() 杀掉活跃子进程组再非阻塞关闭线程池
        sys.exit(0)

    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)

    def _dispatch_worker(req: dict[str, Any]) -> None:
        try:
            resp = bridge.handle_request(req)
        except Exception as exc:
            req_id = req.get("id")
            if req_id is None:
                return
            resp = {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32603, "message": f"Internal error: {exc}"}}
        if resp is not None:
            bridge._emit_client(resp)

    pool = concurrent.futures.ThreadPoolExecutor(max_workers=6, thread_name_prefix="colab-mcp-worker")
    try:
        for raw in sys.stdin:
            line = raw.strip()
            if not line:
                continue
            try:
                req = json.loads(line)
            except json.JSONDecodeError as exc:
                bridge._emit_client({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": f"Parse error: {exc}"}})
                continue
            if not isinstance(req, dict):
                bridge._emit_client({"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Invalid Request: request must be a JSON object"}})
                continue
            if req.get("method") == "tools/call":
                pool.submit(_dispatch_worker, req)
            else:
                _dispatch_worker(req)
    finally:
        if interrupted:
            bridge.close()
            pool.shutdown(wait=False, cancel_futures=True)
        else:
            pool.shutdown(wait=True)
            bridge.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
