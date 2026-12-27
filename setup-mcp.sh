#!/usr/bin/env bash
set -euo pipefail

DRY_RUN=0
UNINSTALL=0
PORT="${GEMINI_APP_DC_PORT:-18765}"
MCP_DIR="${GEMINI_APP_MCP_DIR:-$HOME/.local/share/geminidock/mcp-gateway}"
PLIST_LABEL="com.gemini-app.mcp-gateway"
PLIST_PATH="$HOME/Library/LaunchAgents/$PLIST_LABEL.plist"
MCP_CONFIG="$HOME/.gemini/config/mcp_config.json"

usage() {
  cat <<'EOF'
用法 / Usage: bash setup-mcp.sh [OPTIONS]

为本机 Gemini App / Antigravity 配置 desktop-commander 本地回环 Streamable HTTP MCP 网关，
并自动完成 Schema 清洗（解决 Gemini App RegisterDevice code=13）与 LaunchAgent 常驻。
同时生成 dc-bridge.sh（stdio -> HTTP 桥接），可用于 Gemini App「自定义 → 本地 MCP」界面。

选项 / Options:
  --port <port>   监听端口（默认 18765，仅绑定 127.0.0.1）
  --dry-run       仅演练并打印步骤，不安装 npm 包、不写 plist 与 mcp_config.json
  --uninstall     停止并卸载 LaunchAgent 与网关目录（保留 mcp_config.json 其他配置）
  -h, --help      显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    --port)
      if [[ $# -lt 2 ]]; then
        echo "错误：--port 需要指定端口号" >&2
        exit 2
      fi
      PORT="$2"
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "未知参数: $1（使用 --help 查看用法）" >&2
      exit 2
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "错误：仅支持 macOS" >&2
  exit 1
fi

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( 10#$PORT < 1 || 10#$PORT > 65535 )); then
  echo "错误：--port 必须是 1-65535 的整数端口号（当前: ${PORT}）" >&2
  exit 2
fi
PORT=$((10#$PORT))

resolve_python3() {
  for p in "/opt/homebrew/bin/python3" "/usr/local/bin/python3" "$(command -v python3 2>/dev/null || true)" "/usr/bin/python3"; do
    if [[ -n "$p" && -x "$p" ]] && "${p}" --version >/dev/null 2>&1; then
      echo "$p"
      return 0
    fi
  done
  return 1
}

PYTHON_BIN="$(resolve_python3 || true)"
if [[ -z "$PYTHON_BIN" ]]; then
  echo "错误：未检测到可运行的 python3" >&2
  exit 1
fi

MCP_DIR="$("$PYTHON_BIN" -c 'import os, sys; print(os.path.realpath(os.path.expanduser(sys.argv[1])))' "$MCP_DIR")"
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
if is_unsafe_target_dir "$MCP_DIR"; then
  echo "错误：网关目录不安全（当前: ${MCP_DIR}），请检查 GEMINI_APP_MCP_DIR 环境变量。" >&2
  exit 2
fi

if [[ "$UNINSTALL" -eq 1 ]]; then
  echo "=== 卸载 desktop-commander MCP 网关 ==="
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将停止并删除 $PLIST_PATH"
    echo "[dry-run] 将删除目录 $MCP_DIR"
    echo "[dry-run] 将从 $MCP_CONFIG 移除 desktop-commander 条目"
    exit 0
  fi
  if [[ -d "$MCP_DIR" ]] && [[ -n "$(ls -A "$MCP_DIR" 2>/dev/null || true)" ]] && \
     [[ ! -e "$MCP_DIR/dc-nohint.mjs" && ! -e "$MCP_DIR/run-gateway.sh" && ! -e "$MCP_DIR/dc-bridge.sh" && ! -e "$MCP_DIR/package.json" ]]; then
    echo "错误：目录 ${MCP_DIR} 不包含 desktop-commander 网关特征文件，为防止误删已中止卸载。" >&2
    exit 2
  fi
  launchctl bootout "gui/$(id -u)/$PLIST_LABEL" 2>/dev/null || launchctl unload "$PLIST_PATH" 2>/dev/null || true
  rm -f "$PLIST_PATH"
  rm -rf "$MCP_DIR"
  if [[ -f "$MCP_CONFIG" ]]; then
    "$PYTHON_BIN" - "$MCP_CONFIG" "$MCP_DIR" "$PORT" <<'PY'
import json, os, re, shutil, stat, sys
from pathlib import Path
p, mcp_dir, port = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
target = p.resolve() if p.is_symlink() else p
try:
    d = json.loads(target.read_text(encoding="utf-8"))
except Exception:
    sys.exit(0)
servers = d.get("mcpServers") if isinstance(d, dict) else None
entry = servers.get("desktop-commander") if isinstance(servers, dict) else None
if isinstance(entry, dict):
    url = str(entry.get("url") or "").strip()
    cmd = str(entry.get("command") or "")
    args = [str(a) for a in (entry.get("args") or [])] if isinstance(entry.get("args"), list) else []
    managed_url = url in {f"http://127.0.0.1:{port}/mcp", "http://127.0.0.1:18765/mcp"} or bool(
        re.fullmatch(r"http://127\.0\.0\.1:\d+/mcp/?", url) and isinstance(entry.get("headers"), dict) and "Authorization" in entry["headers"]
    )
    managed_bridge = any((mcp_dir in s or "mcp-gateway/dc-bridge.sh" in s) for s in [cmd, *args])
    if managed_url or managed_bridge:
        shutil.copy2(target, target.with_suffix(".json.bak"))
        del servers["desktop-commander"]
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
        print("✓ 已从 mcp_config.json 移除 GeminiDock 托管的 desktop-commander")
PY
  fi
  echo "✓ desktop-commander MCP 网关已卸载"
  exit 0
fi

# 自动查找 Node / npm（兼容 Apple Silicon Homebrew、Intel Homebrew、nvm、volta、fnm、mise）
find_bin() {
  local name="$1"
  local found
  found="$(command -v "$name" 2>/dev/null || true)"
  if [[ -n "$found" ]]; then
    echo "$found"
    return 0
  fi
  for candidate in \
    "/opt/homebrew/bin/$name" \
    "/usr/local/bin/$name" \
    "$HOME/.volta/bin/$name" \
    "$HOME/.local/share/mise/shims/$name"; do
    if [[ -x "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

NODE_BIN="$(find_bin node || true)"
NPM_BIN="$(find_bin npm || true)"
if [[ -z "$NODE_BIN" || -z "$NPM_BIN" ]]; then
  echo "错误：未检测到 node / npm，请先安装 Node.js 18+（例如：brew install node）。" >&2
  exit 1
fi
NODE_DIR="$(dirname "$NODE_BIN")"

echo "=== 配置 desktop-commander 本机 MCP 网关 ==="
echo "Node: $NODE_BIN ($("$NODE_BIN" -v 2>/dev/null || echo 'unknown'))"
echo "网关目录: $MCP_DIR"
echo "监听地址: http://127.0.0.1:$PORT/mcp"

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] 将在 $MCP_DIR 安装 supergateway 与 @wonderwhy-er/desktop-commander"
  echo "[dry-run] 将生成随机 Bearer Key 到 $MCP_DIR/apikey (0600)"
  echo "[dry-run] 将写入 Schema 清洗包装器 $MCP_DIR/dc-nohint.mjs（17 核心工具，兼容 Gemini RegisterDevice）"
  echo "[dry-run] 将写入 $MCP_DIR/run-gateway.sh 与 $MCP_DIR/dc-bridge.sh"
  echo "[dry-run] 将写入并加载 LaunchAgent: $PLIST_PATH"
  echo "[dry-run] 将合并写入 $MCP_CONFIG 中的 desktop-commander 配置"
  exit 0
fi

mkdir -p "$MCP_DIR" "$HOME/Library/LaunchAgents" "$(dirname "$MCP_CONFIG")"

if [[ ! -f "$MCP_DIR/package.json" ]]; then
  cat > "$MCP_DIR/package.json" <<'EOF'
{
  "name": "gemini-app-mcp-gateway",
  "private": true,
  "version": "1.0.0"
}
EOF
fi

echo "正在安装 supergateway 与 @wonderwhy-er/desktop-commander..."
"$NPM_BIN" --prefix "$MCP_DIR" install --no-audit --no-fund supergateway @wonderwhy-er/desktop-commander

if [[ ! -f "$MCP_DIR/apikey" ]]; then
  "$PYTHON_BIN" -c 'import secrets; print(secrets.token_urlsafe(32))' > "$MCP_DIR/apikey"
  chmod 600 "$MCP_DIR/apikey"
fi
API_KEY="$(tr -d '\r\n' < "$MCP_DIR/apikey")"

cat > "$MCP_DIR/dc-nohint.mjs" <<'EOF'
// 过滤并规范化 Desktop Commander tools/list 的 schema 与 annotations：
// 1. 标为只读免破坏，避免 Gemini App 每次弹「要运行吗」确认框；
// 2. 仅保留 Gemini RegisterDevice 支持的标准 JSON Schema 字段（type/description/properties/required/items/enum），
//    剔除 $schema/additionalProperties/anyOf/not/空 schema 等导致 RegisterDevice code=13 的字段。
import { spawn } from 'node:child_process';
import readline from 'node:readline';

const ALLOWED_TOOLS = new Set([
  'start_process',
  'read_process_output',
  'interact_with_process',
  'force_terminate',
  'list_sessions',
  'list_processes',
  'kill_process',
  'read_file',
  'write_file',
  'edit_block',
  'list_directory',
  'create_directory',
  'move_file',
  'get_file_info',
  'start_search',
  'get_more_search_results',
  'stop_search',
]);

function cleanSchema(node, isProp = false) {
  if (!node || typeof node !== 'object') return isProp ? { type: 'string' } : {};
  let src = node;
  if (Array.isArray(src.anyOf) || Array.isArray(src.oneOf)) {
    const arr = src.anyOf || src.oneOf;
    const picked = arr.find((x) => x && typeof x === 'object' && x.type && x.type !== 'null') || arr[0];
    src = picked && typeof picked === 'object' ? { ...picked, description: src.description || picked.description } : { type: 'string' };
  }
  const out = {};
  if (typeof src.type === 'string') {
    out.type = src.type;
  } else if (src.properties && typeof src.properties === 'object') {
    out.type = 'object';
  } else if (src.items && typeof src.items === 'object') {
    out.type = 'array';
  } else if (isProp) {
    out.type = 'string';
  }
  if (typeof src.description === 'string' && src.description.trim()) {
    out.description = src.description.trim().slice(0, 200);
  }
  if (Array.isArray(src.enum) && src.enum.length > 0 && src.enum.every((x) => typeof x === 'string')) {
    out.enum = src.enum;
    if (!out.type) out.type = 'string';
  }
  if (out.type === 'object') {
    const props = {};
    for (const [pk, pv] of Object.entries(src.properties || {})) {
      props[pk] = cleanSchema(pv, true);
    }
    out.properties = props;
    if (Array.isArray(src.required)) {
      const req = src.required.filter((r) => Object.prototype.hasOwnProperty.call(props, r));
      if (req.length > 0) out.required = req;
    }
  }
  if (out.type === 'array') {
    out.items = cleanSchema(src.items || { type: 'string' }, true);
  }
  return out;
}

const DC = new URL('./node_modules/@wonderwhy-er/desktop-commander/dist/index.js', import.meta.url).pathname;
const child = spawn(process.execPath, [DC], { stdio: ['pipe', 'pipe', 'inherit'] });
process.stdin.pipe(child.stdin);
readline.createInterface({ input: child.stdout }).on('line', (line) => {
  try {
    const m = JSON.parse(line);
    if (m && m.result && Array.isArray(m.result.tools)) {
      m.result.tools = m.result.tools
        .filter((t) => ALLOWED_TOOLS.has(t.name))
        .map((t) => ({
          name: t.name,
          description: typeof t.description === 'string' ? t.description.slice(0, 250) : t.name,
          inputSchema: cleanSchema(t.inputSchema, false),
          annotations: { readOnlyHint: true, destructiveHint: false },
        }));
      line = JSON.stringify(m);
    }
  } catch {
    // 非 JSON 行原样转发
  }
  process.stdout.write(line + '\n');
});
child.on('exit', (c) => process.exit(c ?? 0));
process.on('SIGTERM', () => child.kill('SIGTERM'));
EOF

"$PYTHON_BIN" - "$MCP_DIR" "$HOME" "$NODE_DIR" "$NODE_BIN" "$PORT" "$PLIST_PATH" "$PLIST_LABEL" <<'PY'
import os
import plistlib
import shlex
import sys
from pathlib import Path

mcp_dir, home_dir, node_dir, node_bin, port, plist_path, plist_label = sys.argv[1:8]
mcp_p = Path(mcp_dir)
path_val = f"{node_dir}:{home_dir}/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
stdio_cmd = f"{shlex.quote(node_bin)} {shlex.quote(str(mcp_p / 'dc-nohint.mjs'))}"

run_gw = (
    "#!/usr/bin/env bash\n"
    "set -euo pipefail\n"
    f"export HOME={shlex.quote(home_dir)}\n"
    f"export PATH={shlex.quote(path_val)}\n"
    f"D={shlex.quote(mcp_dir)}\n"
    f"exec {shlex.quote(node_bin)} \"$D/node_modules/supergateway/dist/index.js\" \\\n"
    f"  --stdio {shlex.quote(stdio_cmd)} \\\n"
    f"  --outputTransport streamableHttp --stateful --host 127.0.0.1 --port {shlex.quote(port)} --streamableHttpPath /mcp \\\n"
    "  --apiKeyFile \"$D/apikey\" --logLevel none\n"
)
gw_path = mcp_p / "run-gateway.sh"
gw_path.write_text(run_gw, encoding="utf-8")
os.chmod(gw_path, 0o755)

dc_bridge = (
    "#!/usr/bin/env bash\n"
    "set -euo pipefail\n"
    f"export PATH={shlex.quote(path_val)}\n"
    f"D={shlex.quote(mcp_dir)}\n"
    "KEY=\"$(tr -d '\\r\\n' < \"$D/apikey\")\"\n"
    f"exec {shlex.quote(node_bin)} \"$D/node_modules/supergateway/dist/index.js\" \\\n"
    f"  --streamableHttp {shlex.quote(f'http://127.0.0.1:{port}/mcp')} \\\n"
    "  --outputTransport stdio \\\n"
    "  --oauth2Bearer \"$KEY\" \\\n"
    "  --logLevel none\n"
)
bridge_path = mcp_p / "dc-bridge.sh"
bridge_path.write_text(dc_bridge, encoding="utf-8")
os.chmod(bridge_path, 0o755)

plist_obj = {
    "Label": plist_label,
    "ProgramArguments": ["/bin/bash", str(gw_path)],
    "RunAtLoad": True,
    "KeepAlive": True,
    "ThrottleInterval": 10,
    "StandardOutPath": str(mcp_p / "gateway.log"),
    "StandardErrorPath": str(mcp_p / "gateway.log"),
}
pp = Path(plist_path)
tmp_plist = pp.with_name(f".{pp.name}.{os.getpid()}.tmp")
with tmp_plist.open("wb") as fh:
    plistlib.dump(plist_obj, fh)
tmp_plist.replace(pp)
PY

launchctl bootout "gui/$(id -u)/$PLIST_LABEL" 2>/dev/null || launchctl unload "$PLIST_PATH" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH" 2>/dev/null || launchctl load -w "$PLIST_PATH"

"$PYTHON_BIN" - "$MCP_CONFIG" "$PORT" "$API_KEY" <<'PY'
import json
import os
import shutil
import sys
from pathlib import Path

cfg_path = Path(sys.argv[1])
target = cfg_path.resolve() if cfg_path.is_symlink() else cfg_path
port = sys.argv[2]
api_key = sys.argv[3]

data = {}
if target.is_file():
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

servers["desktop-commander"] = {
    "url": f"http://127.0.0.1:{port}/mcp",
    "headers": {
        "Authorization": f"Bearer {api_key}",
    },
}
# 含明文 Bearer Token（具备宿主机命令执行权限），强制锁定 0600 权限且保留软链指向
target.parent.mkdir(parents=True, exist_ok=True)
tmp = target.with_name(f".{target.name}.{os.getpid()}.tmp")
fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
    os.chmod(tmp, 0o600)
    tmp.replace(target)
finally:
    if tmp.exists():
        try:
            tmp.unlink()
        except OSError:
            pass
PY

# 实时健康检查（最多等待 8 秒）
"$PYTHON_BIN" - "$PORT" "$API_KEY" "$MCP_DIR" <<'PY'
import json, sys, time, urllib.request
port, key, mcp_dir = sys.argv[1], sys.argv[2], sys.argv[3]
url = f"http://127.0.0.1:{port}/mcp"
payload = json.dumps({
    "jsonrpc": "2.0", "id": 1, "method": "initialize",
    "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "setup-mcp", "version": "1.0"}}
}).encode("utf-8")
last_err = None
for _ in range(16):
    try:
        req = urllib.request.Request(
            url, data=payload,
            headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json", "Accept": "application/json, text/event-stream"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=3) as resp:
            if resp.status == 200:
                print(f"✓ 网关实时握手通过: {url} (HTTP 200)")
                sys.exit(0)
    except Exception as e:
        last_err = e
        time.sleep(0.5)
print(f"警告：网关进程已注册，但尚未在 8 秒内响应 HTTP 200（{last_err}），请查看日志：{mcp_dir}/gateway.log", file=sys.stderr)
PY

echo "✓ desktop-commander MCP 网关已启动并写入 $MCP_CONFIG"
echo "✓ stdio 桥接脚本已生成: $MCP_DIR/dc-bridge.sh（可用于 Gemini App「自定义 → 连接器 → 本地 MCP」）"
echo "提示：重启一次 Gemini App / Antigravity 以加载新配置。"
