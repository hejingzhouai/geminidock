#!/usr/bin/env bash
set -euo pipefail

AGENT="all"
DRY_RUN=0
UPGRADE=0
UNINSTALL=0
INSTALL_UV=0
HEADLESS_ONLY=0
INSTALL_DIR="${GEMINIDOCK_DIR:-${GEMINI_APP_KIT_DIR:-$HOME/.local/share/geminidock}}"
COLAB_REPO_URL="${GEMINIDOCK_COLAB_MCP_REPO:-git+https://github.com/googlecolab/colab-mcp}"
COLAB_CLI_PKG="${GEMINIDOCK_COLAB_CLI_PKG:-google-colab-cli}"

usage() {
  cat <<'EOF'
用法 / Usage: bash setup-colab.sh [OPTIONS]

安装并接入可选的 Google Colab GPU 算力扩展（双模式）：
  1. 无头 GPU 模式（默认推荐）：基于官方 googlecolab/google-colab-cli，一次终端登录写入系统钥匙串后
     全程纯后台无头申请 CPU/GPU/TPU（T4/L4/G4/A100/H100/TPU v5e1/v6e1），不弹浏览器。
  2. 浏览器 Notebook 模式（可选保留）：基于官方 googlecolab/colab-mcp，支持可视化编辑网页 .ipynb。

选项 / Options:
  --agent <target>   接入的宿主 Agent（默认 all，自动检测本机已安装宿主）
                     可选：antigravity | codex | claude | cursor | all | none
  --prefix <dir>     指定 GeminiDock 安装目录（默认 ~/.local/share/geminidock）
  --headless-only    仅安装无头 google-colab-cli，不安装浏览器版 colab-mcp
  --upgrade          重新拉取并升级官方 google-colab-cli 与 colab-mcp
  --install-uv       若本机未安装 uv，自动执行官方脚本安装 uv
  --dry-run          仅演练并打印将执行的操作，不写入磁盘
  --uninstall        移除本地 Colab 运行时、软链及各宿主中的 colab-mcp 配置与 Skill
  -h, --help         显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent)
      if [[ $# -lt 2 ]]; then echo "错误：--agent 需要指定目标" >&2; exit 2; fi
      AGENT="$2"; shift 2 ;;
    --prefix)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then echo "错误：--prefix 需要指定非空目录" >&2; exit 2; fi
      INSTALL_DIR="$2"; shift 2 ;;
    --headless-only) HEADLESS_ONLY=1; shift ;;
    --upgrade) UPGRADE=1; shift ;;
    --install-uv) INSTALL_UV=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1（使用 --help 查看用法）" >&2; exit 2 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

resolve_python3() {
  for p in "/opt/homebrew/bin/python3" "/usr/local/bin/python3" "$(command -v python3 2>/dev/null || true)" "/usr/bin/python3"; do
    if [[ -n "$p" && -x "$p" ]] && "${p}" --version >/dev/null 2>&1; then
      echo "$p"
      return 0
    fi
  done
  echo "错误：未找到可用的 python3" >&2
  exit 1
}

resolve_uv() {
  for p in "$HOME/.local/bin/uv" "/opt/homebrew/bin/uv" "/usr/local/bin/uv" "$HOME/.cargo/bin/uv" "$(command -v uv 2>/dev/null || true)"; do
    if [[ -n "$p" && -x "$p" ]]; then
      echo "$p"
      return 0
    fi
  done
  return 1
}

PYTHON_BIN="$(resolve_python3)"
INSTALL_DIR="$("$PYTHON_BIN" -c 'import os, sys; print(os.path.realpath(os.path.expanduser(sys.argv[1])))' "$INSTALL_DIR")"
HOME_REAL="$("$PYTHON_BIN" -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$HOME")"
is_unsafe_target_dir() {
  local d="$1"
  case "$d" in
    ""|"/"|"$HOME"|"$HOME_REAL"|"$HOME/.local"|"$HOME/.local/bin"|"$HOME/.local/share"|"$HOME_REAL/.local"|"$HOME_REAL/.local/bin"|"$HOME_REAL/.local/share"|"$HOME/Library"|"$HOME/Library/"*|"$HOME_REAL/Library"|"$HOME_REAL/Library/"*|"$HOME/Desktop"|"$HOME/Documents"|"$HOME/Downloads"|"/Users"|"/Applications"|"/tmp"|"/private/tmp"|"/usr"|"/usr/local"|"/opt"|"/opt/homebrew"|"/etc"|"/var"|"/Library"|"/System"|"/private"|"/bin"|"/sbin")
      return 0 ;;
  esac
  if [[ "$d" =~ ^/Users/[^/]+$ ]]; then
    return 0
  fi
  return 1
}
if is_unsafe_target_dir "$INSTALL_DIR"; then
  echo "错误：安装目录不安全，请指定独立子目录（当前: ${INSTALL_DIR}）" >&2
  exit 2
fi
COLAB_DIR="$INSTALL_DIR/colab-mcp"
VENV_DIR="$COLAB_DIR/.venv"
CLI_VENV_DIR="$COLAB_DIR/.cli-venv"
COLAB_BIN="$VENV_DIR/bin/colab-mcp"
CLI_BIN="$CLI_VENV_DIR/bin/colab"
CLI_LINK="$HOME/.local/bin/colab"
BRIDGE_SRC="$SCRIPT_DIR/colab_mcp_bridge.py"
BRIDGE_DST="$INSTALL_DIR/colab_mcp_bridge.py"
SKILL_SRC="$SCRIPT_DIR/skills/colab-gpu"
if [[ ! -d "$SKILL_SRC" && -d "$INSTALL_DIR/skills/colab-gpu" ]]; then
  SKILL_SRC="$INSTALL_DIR/skills/colab-gpu"
fi
if [[ ! -f "$BRIDGE_SRC" && -f "$BRIDGE_DST" ]]; then
  BRIDGE_SRC="$BRIDGE_DST"
fi
MCP_PATH_ENV="$(dirname "${PYTHON_BIN}"):/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

if [[ "$UNINSTALL" -eq 1 ]]; then
  echo "=== 卸载 GeminiDock Colab GPU 扩展 (colab-mcp + google-colab-cli) ==="
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将删除目录: $COLAB_DIR"
    echo "[dry-run] 将删除桥接脚本: $BRIDGE_DST"
    echo "[dry-run] 若 $CLI_LINK 指向 $COLAB_DIR 将一并移除"
    echo "[dry-run] 将清理 ~/.agents/skills/colab-gpu、~/.codex/skills/colab-gpu、~/.claude/skills/colab-gpu"
    echo "[dry-run] 将从 Antigravity / Codex / Claude Code / Cursor 移除 colab-mcp 配置"
    exit 0
  fi

  if [[ -L "$CLI_LINK" ]]; then
    LINK_TARGET="$(readlink "$CLI_LINK" || true)"
    if [[ "$LINK_TARGET" == "$COLAB_DIR/"* ]]; then
      rm -f "$CLI_LINK"
    fi
  fi
  if [[ -d "$COLAB_DIR" ]] && [[ -n "$(ls -A "$COLAB_DIR" 2>/dev/null || true)" ]] && \
     [[ ! -d "$COLAB_DIR/.cli-venv" && ! -d "$COLAB_DIR/.venv" && ! -e "$COLAB_DIR/run-colab-mcp.sh" ]]; then
    echo "错误：目录 ${COLAB_DIR} 不包含 Colab 扩展特征文件，为防止误删已中止卸载。" >&2
    exit 2
  fi
  rm -rf "$COLAB_DIR"
  rm -f "$BRIDGE_DST"
  rm -rf "$HOME/.agents/skills/colab-gpu" "$HOME/.codex/skills/colab-gpu" "$HOME/.claude/skills/colab-gpu"

  for jf in "$HOME/.gemini/config/mcp_config.json" "$HOME/.cursor/mcp.json"; do
    if [[ -f "$jf" ]]; then
      "$PYTHON_BIN" - "$jf" <<'PY'
import json, os, shutil, stat, sys
from pathlib import Path
p = Path(sys.argv[1])
target = p.resolve() if p.is_symlink() else p
try:
    d = json.loads(target.read_text(encoding="utf-8"))
except Exception:
    sys.exit(0)
if isinstance(d, dict) and isinstance(d.get("mcpServers"), dict) and "colab-mcp" in d["mcpServers"]:
    shutil.copy2(target, target.with_suffix(".json.bak"))
    del d["mcpServers"]["colab-mcp"]
    mode = stat.S_IMODE(target.stat().st_mode)
    tmp = target.with_name(f".{target.name}.{os.getpid()}.tmp")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(d, ensure_ascii=False, indent=2) + "\n")
        os.chmod(tmp, mode)
        tmp.replace(target)
    finally:
        if tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass
PY
    fi
  done

  if [[ -f "$HOME/.codex/config.toml" ]]; then
    "$PYTHON_BIN" - "$HOME/.codex/config.toml" <<'PY'
import os, re, shutil, stat, sys
from pathlib import Path
p = Path(sys.argv[1])
target = p.resolve() if p.is_symlink() else p
t = target.read_text(encoding="utf-8")
# 块到下一个表头为止；表头上方的空行和注释属于用户自己的配置，要留下
nt = re.sub(r'(?ms)^[ \t]*\[mcp_servers\.(?:"colab-mcp"|colab-mcp)(?:\.[^\]]+)?\][^\n]*(?:\n.*?)?(?=(?:^[ \t]*(?:#[^\n]*)?(?:\n|\Z))*(?:^[ \t]*\[[^\n]*\][ \t]*(?:#[^\n]*)?$|\Z))', "", t)
if nt != t:
    shutil.copy2(target, target.with_suffix(".toml.bak"))
    cleaned = re.sub(r"\n{3,}", "\n\n", nt).strip()
    out_text = (cleaned + "\n") if cleaned else ""
    mode = stat.S_IMODE(target.stat().st_mode)
    tmp = target.with_name(f".{target.name}.{os.getpid()}.tmp")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(out_text)
        os.chmod(tmp, mode)
        tmp.replace(target)
    finally:
        if tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass
PY
  fi

  if command -v claude >/dev/null 2>&1; then
    claude mcp remove colab-mcp >/dev/null 2>&1 || true
  fi

  echo "✓ 已完成 Colab GPU 扩展卸载与清理"
  exit 0
fi

echo "=== GeminiDock Colab GPU 扩展安装（无头 google-colab-cli + 浏览器 colab-mcp） ==="
echo "安装目录: $COLAB_DIR"
echo "宿主 Python: $PYTHON_BIN"

UV_BIN=""
if UV_BIN="$(resolve_uv)"; then
  echo "✓ 检测到 uv: $UV_BIN ($("$UV_BIN" --version 2>/dev/null || echo 'unknown'))"
else
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 未检测到 uv（正式安装需先装 uv，或传入 --install-uv）"
  elif [[ "$INSTALL_UV" -eq 1 ]]; then
    echo "未检测到 uv，正在通过官方脚本安装 uv..."
    curl -LsSf https://astral.sh/uv/install.sh | sh
    UV_BIN="$(resolve_uv || true)"
    if [[ -z "$UV_BIN" ]]; then
      echo "错误：安装 uv 后仍未找到可执行文件，请检查 PATH 后重试。" >&2
      exit 1
    fi
    echo "✓ uv 安装完成: $UV_BIN"
  else
    echo "错误：未检测到 uv（官方 google-colab-cli 与 colab-mcp 需要 uv 来管理隔离的 Python 3.13 运行时）。" >&2
    echo "请先安装 uv（任选一种），或加 --install-uv 重跑本脚本：" >&2
    echo "  brew install uv" >&2
    echo "  # 或官方脚本：" >&2
    echo "  curl -LsSf https://astral.sh/uv/install.sh | sh" >&2
    exit 1
  fi
fi

if [[ ! -f "$BRIDGE_SRC" ]]; then
  echo "错误：未找到桥接脚本 $BRIDGE_SRC" >&2
  exit 1
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] 将在 $CLI_VENV_DIR 创建独立 Python 3.13 虚拟环境并安装无头 CLI: $COLAB_CLI_PKG"
  echo "[dry-run] 将创建命令软链: $CLI_LINK -> $CLI_BIN"
  if [[ "$HEADLESS_ONLY" -eq 0 ]]; then
    echo "[dry-run] 将在 $VENV_DIR 创建独立 Python 3.13 虚拟环境并安装浏览器版: $COLAB_REPO_URL"
  else
    echo "[dry-run] 已启用 --headless-only，跳过浏览器版 colab-mcp 安装"
  fi
  echo "[dry-run] 将复制桥接脚本到: $BRIDGE_DST"
  echo "[dry-run] 将生成包装脚本: $COLAB_DIR/run-colab-mcp.sh"
  echo "[dry-run] 将实测 colab_mcp_bridge.py stdio MCP 握手与无头 CLI 检查"
else
  mkdir -p "$INSTALL_DIR" "$COLAB_DIR" "$HOME/.local/bin"
  if [[ "$BRIDGE_SRC" != "$BRIDGE_DST" ]]; then
    cp -f "$BRIDGE_SRC" "$BRIDGE_DST"
  fi
  chmod +x "$BRIDGE_DST"

  # 1. 安装无头官方 google-colab-cli（独立 .cli-venv，与 colab-mcp 依赖彻底隔离）
  if [[ "$UPGRADE" -eq 1 || ! -x "$CLI_BIN" ]]; then
    echo "正在安装官方无头 google-colab-cli 到隔离环境 ($CLI_VENV_DIR)..."
    if [[ ! -x "$CLI_VENV_DIR/bin/python" ]]; then
      "$UV_BIN" venv --python 3.13 "$CLI_VENV_DIR"
    fi
    if [[ "$UPGRADE" -eq 1 ]]; then
      "$UV_BIN" pip install --python "$CLI_VENV_DIR/bin/python" --upgrade "$COLAB_CLI_PKG"
    else
      "$UV_BIN" pip install --python "$CLI_VENV_DIR/bin/python" "$COLAB_CLI_PKG"
    fi
  else
    echo "✓ 已检测到本地无头 google-colab-cli（跳过重装；如需升级请加 --upgrade）: $CLI_BIN"
  fi

  if [[ ! -x "$CLI_BIN" ]]; then
    echo "错误：安装完成后未找到 $CLI_BIN" >&2
    exit 1
  fi
  ln -sfn "$CLI_BIN" "$CLI_LINK"
  echo "✓ 无头 colab CLI 就绪: $CLI_LINK -> $CLI_BIN ($("$CLI_BIN" version 2>/dev/null || echo 'ok'))"

  # 2. 安装浏览器版官方 colab-mcp（可选保留用于交互式 .ipynb 编辑）
  if [[ "$HEADLESS_ONLY" -eq 0 ]]; then
    if [[ "$UPGRADE" -eq 1 || ! -x "$COLAB_BIN" ]]; then
      echo "正在安装官方浏览器版 googlecolab/colab-mcp 到隔离环境 ($VENV_DIR)..."
      if [[ ! -x "$VENV_DIR/bin/python" ]]; then
        "$UV_BIN" venv --python 3.13 "$VENV_DIR"
      fi
      if [[ "$UPGRADE" -eq 1 ]]; then
        "$UV_BIN" pip install --python "$VENV_DIR/bin/python" --upgrade --reinstall-package colab-mcp "$COLAB_REPO_URL"
      else
        "$UV_BIN" pip install --python "$VENV_DIR/bin/python" "$COLAB_REPO_URL"
      fi
    else
      echo "✓ 已检测到本地浏览器版 colab-mcp（跳过重装；如需升级请加 --upgrade）: $COLAB_BIN"
    fi
    if [[ ! -x "$COLAB_BIN" ]]; then
      echo "错误：安装完成后未找到 $COLAB_BIN" >&2
      exit 1
    fi
  fi

  "$PYTHON_BIN" - "$COLAB_DIR/run-colab-mcp.sh" "$MCP_PATH_ENV" "$CLI_BIN" "$COLAB_BIN" "$PYTHON_BIN" "$BRIDGE_DST" <<'PY'
import os, shlex, sys
from pathlib import Path
out_p, env_path, cli_bin, colab_bin, py_bin, bridge_dst = sys.argv[1:7]
content = (
    "#!/usr/bin/env bash\n"
    "set -euo pipefail\n"
    f"export PATH={shlex.quote(env_path)}:\"${{PATH:-}}\"\n"
    f"export GEMINIDOCK_COLAB_CLI_BIN={shlex.quote(cli_bin)}\n"
    f"export GEMINIDOCK_COLAB_MCP_BIN={shlex.quote(colab_bin)}\n"
    f"exec {shlex.quote(py_bin)} {shlex.quote(bridge_dst)} \"$@\"\n"
)
p = Path(out_p)
p.write_text(content, encoding="utf-8")
os.chmod(p, 0o755)
PY
  echo "✓ 本地 Colab 双模式运行时与桥接脚本就绪"

  echo "正在验证 colab-mcp 桥接层 stdio 握手..."
  VERIFY_OUT="$("$PYTHON_BIN" - "$PYTHON_BIN" "$BRIDGE_DST" "$COLAB_BIN" "$CLI_BIN" "$HEADLESS_ONLY" <<'PY'
import json, os, subprocess, sys

py_bin, bridge_path, colab_bin, cli_bin, headless_only = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5] == "1"
env = os.environ.copy()
env["GEMINIDOCK_COLAB_MCP_BIN"] = colab_bin
env["GEMINIDOCK_COLAB_CLI_BIN"] = cli_bin
p = subprocess.Popen(
    [py_bin, bridge_path],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    env=env,
)
try:
    def rpc(obj):
        p.stdin.write(json.dumps(obj) + "\n")
        p.stdin.flush()
        return json.loads(p.stdout.readline())

    rpc({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "setup-colab", "version": "2.0"}}})
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
    p.stdin.flush()
    r2 = rpc({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
    tools = [t["name"] for t in r2["result"]["tools"]]
    r3 = rpc({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "colab_headless_status", "arguments": {}}})
    hs = json.loads(r3["result"]["content"][0]["text"])
    if not hs.get("cli_installed"):
        raise RuntimeError(f"headless cli not installed: {hs}")
    if not headless_only:
        r4 = rpc({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "colab_status", "arguments": {}}})
        bs = json.loads(r4["result"]["content"][0]["text"])
        if not bs.get("upstream_running"):
            raise RuntimeError(f"browser colab-mcp not running: {bs.get('error')}")
    auth_tag = "已登录" if hs.get("authenticated") else "待首次终端登录 (colab whoami)"
    print(f"{len(tools)} 工具 ({','.join(tools[:6])}...) | 无头认证: {auth_tag}")
finally:
    p.terminate()
    try:
        p.wait(timeout=3)
    except Exception:
        p.kill()
PY
)"
  echo "✓ stdio MCP 握手通过: ${VERIFY_OUT}"
fi

install_shared_colab_skill() {
  local dest="$HOME/.agents/skills/colab-gpu"
  if [[ ! -d "$SKILL_SRC" ]]; then
    return
  fi
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将安装 Skill 到 ${dest}"
    return
  fi
  mkdir -p "$dest"
  cp -R "$SKILL_SRC/." "$dest/"
  echo "✓ 已安装通用 Skill: $dest/SKILL.md"
}

setup_antigravity() {
  echo ""
  echo "--- 配置 Antigravity (colab-mcp) ---"
  install_shared_colab_skill
  local cfg="$HOME/.gemini/config/mcp_config.json"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将合并写入 $cfg -> mcpServers.colab-mcp"
    return
  fi
  mkdir -p "$(dirname "$cfg")"
  "$PYTHON_BIN" - "$cfg" "$PYTHON_BIN" "$BRIDGE_DST" "$MCP_PATH_ENV" "$COLAB_BIN" "$CLI_BIN" <<'PY'
import json, os, shutil, stat, sys
from pathlib import Path
cfg_path, py_bin, bridge_path, env_path, colab_bin, cli_bin = Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6]
target = cfg_path.resolve() if cfg_path.is_symlink() else cfg_path
data = {}
orig_mode = None
if target.is_file():
    orig_mode = stat.S_IMODE(target.stat().st_mode)
    shutil.copy2(target, target.with_suffix(".json.bak"))
    raw = target.read_text(encoding="utf-8").strip()
    if raw:
        try:
            data = json.loads(raw)
        except json.JSONDecodeError as exc:
            raise SystemExit(f"错误：配置文件不是有效 JSON，原文件已备份至 {target.with_suffix('.json.bak')}: {exc}")
    if not isinstance(data, dict):
        data = {}
servers = data.get("mcpServers")
if not isinstance(servers, dict):
    servers = {}
    data["mcpServers"] = servers
servers["colab-mcp"] = {
    "command": py_bin,
    "args": [bridge_path],
    "env": {
        "PATH": env_path,
        "GEMINIDOCK_COLAB_CLI_BIN": cli_bin,
        "GEMINIDOCK_COLAB_MCP_BIN": colab_bin,
    },
}
target.parent.mkdir(parents=True, exist_ok=True)
mode = orig_mode if orig_mode is not None else 0o600
tmp = target.with_name(f".{target.name}.{os.getpid()}.tmp")
fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
    os.chmod(tmp, mode)
    tmp.replace(target)
finally:
    if tmp.exists():
        try:
            tmp.unlink()
        except OSError:
            pass
PY
  echo "✓ 已写入 Antigravity MCP: ${cfg}（重启 Antigravity 生效）"
}

setup_codex() {
  echo ""
  echo "--- 配置 Codex (CLI / ChatGPT Desktop) (colab-mcp) ---"
  install_shared_colab_skill
  local cfg="$HOME/.codex/config.toml"
  local skill_link="$HOME/.codex/skills/colab-gpu"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将创建软链 $skill_link -> $HOME/.agents/skills/colab-gpu"
    echo "[dry-run] 将幂等写入 [mcp_servers.colab-mcp] 到 $cfg"
    return
  fi
  if [[ -d "$HOME/.agents/skills/colab-gpu" ]]; then
    mkdir -p "$HOME/.codex/skills"
    ln -sfn "$HOME/.agents/skills/colab-gpu" "$skill_link"
    echo "✓ 已创建 Codex Skill 软链: $skill_link"
  fi
  mkdir -p "$(dirname "$cfg")"
  "$PYTHON_BIN" - "$cfg" "$PYTHON_BIN" "$BRIDGE_DST" "$MCP_PATH_ENV" "$COLAB_BIN" "$CLI_BIN" <<'PY'
import json, os, re, shutil, stat, sys
from pathlib import Path

cfg_path, py_bin, bridge_path, env_path, colab_bin, cli_bin = Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6]
target = cfg_path.resolve() if cfg_path.is_symlink() else cfg_path
block = (
    "[mcp_servers.colab-mcp]\n"
    f"command = {json.dumps(py_bin)}\n"
    f"args = [{json.dumps(bridge_path)}]\n"
    "startup_timeout_sec = 30\n"
    "tool_timeout_sec = 900\n"
    f"env = {{ PATH = {json.dumps(env_path)}, GEMINIDOCK_COLAB_CLI_BIN = {json.dumps(cli_bin)}, GEMINIDOCK_COLAB_MCP_BIN = {json.dumps(colab_bin)} }}\n"
)

orig_mode = None
if target.is_file():
    orig_mode = stat.S_IMODE(target.stat().st_mode)
    shutil.copy2(target, target.with_suffix(".toml.bak"))
    text = target.read_text(encoding="utf-8")
else:
    text = ""

# 块到下一个表头为止；表头上方的空行和注释属于用户自己的配置，要留下
pattern = re.compile(r'(?ms)^[ \t]*\[mcp_servers\.(?:"colab-mcp"|colab-mcp)(?:\.[^\]]+)?\][^\n]*(?:\n.*?)?(?=(?:^[ \t]*(?:#[^\n]*)?(?:\n|\Z))*(?:^[ \t]*\[[^\n]*\][ \t]*(?:#[^\n]*)?$|\Z))')
if pattern.search(text):
    replaced = [False]

    def _replace_once(_match):
        if not replaced[0]:
            replaced[0] = True
            return block + "\n"
        return ""

    new_text = re.sub(r"\n{3,}", "\n\n", pattern.sub(_replace_once, text)).rstrip() + "\n"
else:
    sep = "\n\n" if text and not text.endswith("\n\n") else ("\n" if text and not text.endswith("\n") else "")
    new_text = text + sep + block

target.parent.mkdir(parents=True, exist_ok=True)
mode = orig_mode if orig_mode is not None else 0o600
tmp = target.with_name(f".{target.name}.{os.getpid()}.tmp")
fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(new_text)
    os.chmod(tmp, mode)
    tmp.replace(target)
finally:
    if tmp.exists():
        try:
            tmp.unlink()
        except OSError:
            pass
PY
  echo "✓ 已写入 Codex MCP: ${cfg}（重启 Codex / ChatGPT 桌面端生效）"
}

setup_claude() {
  echo ""
  echo "--- 配置 Claude Code (colab-mcp) ---"
  local dest="$HOME/.claude/skills/colab-gpu"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将安装 Skill 到 $dest"
    echo "[dry-run] 将执行: claude mcp add -s user colab-mcp -- $COLAB_DIR/run-colab-mcp.sh"
    return
  fi
  if [[ -d "$SKILL_SRC" ]]; then
    mkdir -p "$dest"
    cp -R "$SKILL_SRC/." "$dest/"
    echo "✓ 已安装 Claude Code Skill: $dest/SKILL.md"
  fi
  if command -v claude >/dev/null 2>&1; then
    claude mcp remove colab-mcp >/dev/null 2>&1 || true
    claude mcp add -s user colab-mcp -- "$COLAB_DIR/run-colab-mcp.sh"
    echo "✓ 已通过 claude CLI 注册 user 级 MCP: colab-mcp"
  else
    echo "提示：未检测到 claude CLI，安装 Claude Code 后可运行："
    echo "  claude mcp add -s user colab-mcp -- $COLAB_DIR/run-colab-mcp.sh"
  fi
}

setup_cursor() {
  echo ""
  echo "--- 配置 Cursor (colab-mcp) ---"
  local cfg="$HOME/.cursor/mcp.json"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将合并写入 $cfg -> mcpServers.colab-mcp"
    return
  fi
  mkdir -p "$(dirname "$cfg")"
  "$PYTHON_BIN" - "$cfg" "$PYTHON_BIN" "$BRIDGE_DST" "$MCP_PATH_ENV" "$COLAB_BIN" "$CLI_BIN" <<'PY'
import json, os, shutil, stat, sys
from pathlib import Path
cfg_path, py_bin, bridge_path, env_path, colab_bin, cli_bin = Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6]
target = cfg_path.resolve() if cfg_path.is_symlink() else cfg_path
data = {}
orig_mode = None
if target.is_file():
    orig_mode = stat.S_IMODE(target.stat().st_mode)
    shutil.copy2(target, target.with_suffix(".json.bak"))
    raw = target.read_text(encoding="utf-8").strip()
    if raw:
        try:
            data = json.loads(raw)
        except json.JSONDecodeError as exc:
            raise SystemExit(f"错误：配置文件不是有效 JSON，原文件已备份至 {target.with_suffix('.json.bak')}: {exc}")
    if not isinstance(data, dict):
        data = {}
servers = data.get("mcpServers")
if not isinstance(servers, dict):
    servers = {}
    data["mcpServers"] = servers
servers["colab-mcp"] = {
    "command": py_bin,
    "args": [bridge_path],
    "env": {
        "PATH": env_path,
        "GEMINIDOCK_COLAB_CLI_BIN": cli_bin,
        "GEMINIDOCK_COLAB_MCP_BIN": colab_bin,
    },
}
target.parent.mkdir(parents=True, exist_ok=True)
mode = orig_mode if orig_mode is not None else 0o600
tmp = target.with_name(f".{target.name}.{os.getpid()}.tmp")
fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
    os.chmod(tmp, mode)
    tmp.replace(target)
finally:
    if tmp.exists():
        try:
            tmp.unlink()
        except OSError:
            pass
PY
  echo "✓ 已写入 Cursor MCP: ${cfg}（重启 Cursor 生效）"
}

case "$AGENT" in
  antigravity) setup_antigravity ;;
  codex) setup_codex ;;
  claude) setup_claude ;;
  cursor) setup_cursor ;;
  none)
    echo ""
    echo "已按 --agent none 跳过宿主 MCP 写入，可直接调用: $COLAB_DIR/run-colab-mcp.sh"
    ;;
  all)
    FOUND=0
    if [[ -d "/Applications/Antigravity.app" || -d "$HOME/.gemini/config" ]]; then
      setup_antigravity; FOUND=1
    fi
    if [[ -d "$HOME/.codex" ]] || command -v codex >/dev/null 2>&1; then
      setup_codex; FOUND=1
    fi
    if [[ -d "$HOME/.claude" ]] || command -v claude >/dev/null 2>&1; then
      setup_claude; FOUND=1
    fi
    if [[ -d "/Applications/Cursor.app" || -d "$HOME/.cursor" ]]; then
      setup_cursor; FOUND=1
    fi
    if [[ "$FOUND" -eq 0 ]]; then
      echo ""
      echo "未自动检测到 Antigravity / Codex / Claude Code / Cursor。"
      echo "本地运行时已就绪，可手动将其接入任何 MCP 客户端："
      echo "  命令: $COLAB_DIR/run-colab-mcp.sh"
    fi
    ;;
  *)
    echo "错误：不支持的 --agent 值 '${AGENT}'（可选：antigravity | codex | claude | cursor | all | none）" >&2
    exit 2
    ;;
esac

echo ""
echo "=== Colab GPU 扩展配置完成 ==="
echo "下一步："
echo "1. 首次使用无头 GPU 模式，在终端执行一次授权（Token 存入 macOS 钥匙串后永久免弹浏览器）："
echo "   colab whoami"
echo "2. 重启对应的宿主应用（Antigravity / ChatGPT 桌面端 / Cursor）以加载新版 colab-mcp 工具。"
echo "3. 在对话中对 Agent 说：「用无头 Colab T4 GPU 跑一下 nvidia-smi 测试环境」。"
echo "4. 合规提醒：仅用于计算与实验任务，用完持久会话及时 colab stop 释放算力；请勿搭建常驻公网 LLM 反代。"
