#!/usr/bin/env bash
set -euo pipefail

DRY_RUN=0
REMOVE_ALL=0
INSTALL_DIR="${GEMINIDOCK_DIR:-${GEMINI_APP_KIT_DIR:-$HOME/.local/share/geminidock}}"
BIN_LINK="$HOME/.local/bin/gemini-app-run"
DOCK_LINK="$HOME/.local/bin/geminidock"
PLIST_LABEL="com.gemini-app.mcp-gateway"
PLIST_PATH="$HOME/Library/LaunchAgents/$PLIST_LABEL.plist"

usage() {
  cat <<'EOF'
用法 / Usage: bash uninstall.sh [OPTIONS]

卸载 GeminiDock 主程序、CLI 软链以及可选的 desktop-commander LaunchAgent。

选项 / Options:
  --dry-run        仅打印将要删除的内容，不执行删除
  --all            同时清理 Antigravity / Codex / Claude Code / Cursor 中的 gemini-app MCP 与 Skill 配置
  --prefix <dir>   指定自定义安装目录（默认 ~/.local/share/geminidock）
  -h, --help       显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --all) REMOVE_ALL=1; shift ;;
    --prefix)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "错误：--prefix 需要指定非空目录路径" >&2
        exit 2
      fi
      INSTALL_DIR="$2"
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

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

normalize_dir_path() {
  local raw="$1"
  if [[ -z "$raw" ]]; then
    return 1
  fi
  if [[ -n "$PYTHON_BIN" ]]; then
    "$PYTHON_BIN" -c 'import os, sys; print(os.path.realpath(os.path.expanduser(sys.argv[1])))' "$raw"
    return $?
  fi
  local expanded="$raw"
  case "$expanded" in
    "~") expanded="$HOME" ;;
    "~/"*) expanded="$HOME/${expanded#~/}" ;;
  esac
  if [[ -d "$expanded" ]]; then
    (cd "$expanded" 2>/dev/null && pwd -P)
    return $?
  fi
  if [[ "$expanded" != /* || "$expanded" == *"/.."* || "$expanded" == *"../"* || "$expanded" == *"/." || "$expanded" == *"/./"* ]]; then
    return 1
  fi
  while [[ "$expanded" != "/" && "$expanded" == */ ]]; do
    expanded="${expanded%/}"
  done
  printf '%s\n' "$expanded"
}

if ! INSTALL_DIR="$(normalize_dir_path "$INSTALL_DIR")"; then
  echo "错误：无法安全解析安装目录路径，请传入绝对路径后重试。" >&2
  exit 2
fi
HOME_REAL="$(normalize_dir_path "$HOME" || printf '%s\n' "${HOME%/}")"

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
  echo "错误：拒绝卸载不安全目录（当前: ${INSTALL_DIR}），请检查 GEMINIDOCK_DIR 或 --prefix 参数。" >&2
  exit 2
fi

has_geminidock_sentinel() {
  local d="$1"
  [[ -e "$d/gemini-app-run" || -e "$d/ax_helper.swift" || -e "$d/mcp_server.py" || -e "$d/colab_mcp_bridge.py" || -e "$d/run_status.py" ]]
}

echo "=== 卸载 GeminiDock ==="

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] 将停止并删除 LaunchAgent: $PLIST_PATH"
  echo "[dry-run] 将删除软链: $DOCK_LINK 与 $BIN_LINK"
  echo "[dry-run] 将删除目录: $INSTALL_DIR"
  if [[ "$REMOVE_ALL" -eq 1 ]]; then
    echo "[dry-run] 将清理 ~/.agents/skills/gemini-app、~/.codex/skills/gemini-app、~/.claude/skills/gemini-app 及 colab-gpu Skill"
    echo "[dry-run] 将从 ~/.gemini/config/mcp_config.json、~/.codex/config.toml、~/.cursor/mcp.json 移除 gemini-app、colab-mcp 及 GeminiDock 托管的 desktop-commander 网关条目"
  fi
  exit 0
fi

if [[ -d "$INSTALL_DIR" ]] && [[ -n "$(ls -A "$INSTALL_DIR" 2>/dev/null || true)" ]] && ! has_geminidock_sentinel "$INSTALL_DIR"; then
  echo "错误：目录 ${INSTALL_DIR} 不包含 GeminiDock 特征文件（如 gemini-app-run / mcp_server.py），为防止误删用户目录已中止卸载。" >&2
  exit 2
fi

launchctl bootout "gui/$(id -u)/$PLIST_LABEL" 2>/dev/null || launchctl unload "$PLIST_PATH" 2>/dev/null || true
rm -f "$PLIST_PATH"
rm -f "$BIN_LINK" "$DOCK_LINK"
if [[ -L "$HOME/.local/bin/colab" ]]; then
  COLAB_TARGET="$(readlink "$HOME/.local/bin/colab" || true)"
  if [[ "$COLAB_TARGET" == "$INSTALL_DIR/colab-mcp/"* ]]; then
    rm -f "$HOME/.local/bin/colab"
  fi
fi
rm -rf "$INSTALL_DIR"
echo "✓ 已删除主程序与软链"

if [[ "$REMOVE_ALL" -eq 1 ]]; then
  rm -rf "$HOME/.agents/skills/gemini-app" "$HOME/.codex/skills/gemini-app" "$HOME/.claude/skills/gemini-app" \
         "$HOME/.agents/skills/colab-gpu" "$HOME/.codex/skills/colab-gpu" "$HOME/.claude/skills/colab-gpu"
  for jf in "$HOME/.gemini/config/mcp_config.json" "$HOME/.cursor/mcp.json"; do
    if [[ -f "$jf" && -n "$PYTHON_BIN" ]]; then
      "$PYTHON_BIN" - "$jf" "$INSTALL_DIR" "${GEMINI_APP_DC_PORT:-18765}" <<'PY'
import json, os, re, shutil, stat, sys
from pathlib import Path
p, install_dir, port = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
target = p.resolve() if p.is_symlink() else p
try:
    d = json.loads(target.read_text(encoding="utf-8"))
except Exception:
    sys.exit(0)
servers = d.get("mcpServers") if isinstance(d, dict) else None
if not isinstance(servers, dict):
    sys.exit(0)

def _is_geminidock_dc(entry):
    if not isinstance(entry, dict):
        return False
    url = str(entry.get("url") or "").strip()
    cmd = str(entry.get("command") or "")
    args = [str(a) for a in (entry.get("args") or [])] if isinstance(entry.get("args"), list) else []
    managed_url = url in {f"http://127.0.0.1:{port}/mcp", "http://127.0.0.1:18765/mcp"} or bool(
        re.fullmatch(r"http://127\.0\.0\.1:\d+/mcp/?", url) and isinstance(entry.get("headers"), dict) and "Authorization" in entry["headers"]
    )
    managed_bridge = any((install_dir in s or "mcp-gateway/dc-bridge.sh" in s) for s in [cmd, *args])
    return managed_url or managed_bridge

changed = False
for k in ("gemini-app", "colab-mcp"):
    if k in servers:
        del servers[k]
        changed = True
if "desktop-commander" in servers and _is_geminidock_dc(servers["desktop-commander"]):
    del servers["desktop-commander"]
    changed = True
if changed:
    shutil.copy2(target, target.with_suffix(".json.bak"))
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
  if [[ -f "$HOME/.codex/config.toml" && -n "$PYTHON_BIN" ]]; then
    "$PYTHON_BIN" - "$HOME/.codex/config.toml" <<'PY'
import os, re, shutil, stat, sys
from pathlib import Path
p = Path(sys.argv[1])
target = p.resolve() if p.is_symlink() else p
t = target.read_text(encoding="utf-8")
# 块到下一个表头为止；表头上方的空行和注释属于用户自己的配置，要留下
end = r'(?=(?:^[ \t]*(?:#[^\n]*)?(?:\n|\Z))*(?:^[ \t]*\[[^\n]*\][ \t]*(?:#[^\n]*)?$|\Z))'
nt = re.sub(r'(?ms)^[ \t]*\[mcp_servers\.(?:"gemini-app"|gemini-app)(?:\.[^\]]+)?\][^\n]*(?:\n.*?)?' + end, "", t)
nt = re.sub(r'(?ms)^[ \t]*\[mcp_servers\.(?:"colab-mcp"|colab-mcp)(?:\.[^\]]+)?\][^\n]*(?:\n.*?)?' + end, "", nt)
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
    claude mcp remove gemini-app >/dev/null 2>&1 || true
    claude mcp remove colab-mcp >/dev/null 2>&1 || true
  fi
  echo "✓ 已清理各宿主 Agent 中的 gemini-app / colab-mcp Skill 与 MCP 配置"
else
  echo "提示：如需同时清理各宿主 Agent 的 MCP / Skill 配置，可加 --all 参数。"
fi
