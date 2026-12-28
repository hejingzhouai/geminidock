<div align="center">

<a href="https://github.com/hejingzhouai/geminidock">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./docs/assets/logo-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="./docs/assets/logo.svg" />
    <img src="./docs/assets/logo.svg" width="68" height="68" alt="GeminiDock Logo" />
  </picture>
</a>

# GeminiDock

**Turn the native macOS Gemini.app (Task Mode) into a zero-popup background CLI and stdio MCP subagent.**

*Zero proxy · Zero popups · Native Swift `AXUIElement` · Concurrent non-blocking MCP · Optional Colab GPU extension*

<p>
  <a href="./README.md">简体中文</a> ·
  <strong>English</strong> ·
  <a href="./docs/setup.md">Setup</a> ·
  <a href="./docs/agents.md">Host Agents</a> ·
  <a href="./docs/colab-mcp.md">Colab GPU</a> ·
  <a href="./docs/reference.md">CLI &amp; MCP Ref</a> ·
  <a href="./CHANGELOG.md">Changelog</a>
</p>

<p>
  <a href="https://github.com/hejingzhouai/geminidock/actions/workflows/ci.yml">
    <img src="https://github.com/hejingzhouai/geminidock/actions/workflows/ci.yml/badge.svg" alt="macOS CI" />
  </a>
  <a href="./CHANGELOG.md">
    <img src="https://img.shields.io/badge/Version-v1.4.0-1a1a17?style=flat-square" alt="Version v1.4.0" />
  </a>
  <a href="./docs/setup.md">
    <img src="https://img.shields.io/badge/macOS-15%2B%20%C2%B7%20Apple%20Silicon-4e4d49?style=flat-square" alt="macOS 15+ Apple Silicon" />
  </a>
  <a href="./docs/setup.md">
    <img src="https://img.shields.io/badge/Python-3.9%2B%20%C2%B7%20Zero%20Deps-4e4d49?style=flat-square" alt="Python 3.9+ Zero Deps" />
  </a>
  <a href="https://github.com/hejingzhouai/geminidock/stargazers">
    <img src="https://img.shields.io/github/stars/hejingzhouai/geminidock?style=flat-square&color=2563eb" alt="GitHub Stars" />
  </a>
  <a href="./LICENSE">
    <img src="https://img.shields.io/github/license/hejingzhouai/geminidock?style=flat-square&color=1a1a17" alt="MIT License" />
  </a>
</p>

</div>

---

**GeminiDock** is an MIT-licensed local subagent bridge for **Antigravity**, **Codex (CLI & ChatGPT Desktop)**, **Claude Code**, **Cursor**, and **OpenClaw**. It never intercepts traffic, extracts cookies/tokens, or proxies third-party APIs — it strictly uses macOS Accessibility APIs (`AXUIElement`) with a pre-warmed **reusable conversation pool** to delegate coding, unit tests, documentation, and repo research to your locally signed-in `/Applications/Gemini.app` and collect `<project>/.gemini-task/<id>/result.md` without stealing focus or touching your clipboard.

> [!IMPORTANT]
> **Platform Requirements**: Because Google's official `/Applications/Gemini.app` is `arm64`-only on macOS 15+, the core bridge **requires Apple Silicon (M1–M4+) and macOS 15 (Sequoia)+**. Intel Macs and Windows are not supported for `Gemini.app` dispatch (Windows users can look at Gemini Web workflows like [GemLatch](https://github.com/DicSeek/gemlatch)). The optional [Colab GPU extension](./docs/colab-mcp.md) does not require `Gemini.app` and works on Intel Macs and Linux as well.

---

## Why GeminiDock

- **Normal Background Window, Zero-Popup Pool (Default 0s Reserve), Default New-Conv on Full & FCFS Queue** — Native Swift helper (`ax_helper.swift`) keeps `Gemini.app` as a normal background window after dispatch and deletion (never minimizing or stealing focus) and reuses pre-warmed idle slots first with zero popups (`conv_pool.json`). `RESERVE_SECONDS` defaults to `0` (override via `GEMINI_APP_RUN_RESERVE_SEC`) so finished slots are immediately eligible for reuse and excess-idle pruning, and skipping any same-mount `idle` slot logs the explicit reason to `stderr`. There is no hard per-mount total-session/concurrency cap — `MAX_IDLE_CONVS_PER_MOUNT=2` (override via `GEMINI_APP_RUN_MAX_IDLE_PER_MOUNT`) only limits how many idle slots stay in the pool after tasks finish. When no idle slot is free, `allow_folder_menu` defaults to `True` and creates a new conversation directly (under the serial `fresh-dispatch` lock with 1 backoff retry on exit `12`). Pass `--no-new-conv` or set `GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0` to restore reuse-only behavior. FCFS slot queueing (`--wait-slot` / MCP `wait_slot_minutes`, default `30` min, `0` fails immediately, 60s stderr heartbeat with queue position and elapsed wait time) now triggers only when auto-new-conv is disabled or when creating a new conversation still fails after retry (`fresh_fallback=reuse`). Also supports silent background `--model` / `GEMINI_APP_DEFAULT_MODEL` / MCP `model` switching via `AXMenuBar` ("Next Model").
- **Concurrent Non-Blocking stdio MCP** — Zero-dependency `mcp_server.py` supports `background=true`, `wait_seconds` (hands off as `running` before 3-minute client RPC timeouts without killing the task), `timeout_min`, `wait_slot_minutes` (default `30`, min `0`, forwarded to `--wait-slot`), and `status(task_id=...)`; worker-threaded dispatch keeps `status` and `ping` responsive on the same stdio connection.
- **Anti-Cross-Talk Guardrails, Serial Fresh Dispatch & Multi-Account Isolation** — Atomic `dispatch.lock` lease with live PID ownership; both `--fresh` and auto-new-conv on full pool run the full create-conversation lifecycle (new chat → folder select → Task Mode → capture `conv_id` → pool insert) serially under a single `dispatch.lock` (`fresh-dispatch`), retry once with a `5–10s` backoff (`GEMINI_APP_RUN_FRESH_RETRY_BACKOFF_SEC`) on exit `12` or missing `conv_id`, and automatically fall back to reusing an idle slot (or entering the FCFS wait queue) with `fresh_fallback=reuse` if still failing; plus real-time busy/`stop_button` checks, canonical mount-path disambiguation, and active-account resolution via `account_config` (`user1`/`user2`/`user3`).
- **Draft Safety, No Duplicate Sends & Late-Write Protection** — Skips 20h proactive restarts when an unsent composer draft exists (backs up `0600` before forced slow-app restarts), tags unconfirmed submits with `MAYBE_SENT`, and on dispatch timeout or missing `conv_id`, runs `find-task-conv` by `task_id` to recover `conv_id` if already started — only failing after confirming it never launched, stopping any suspect conversation, marking `.abandoned`, and writing `ABANDONED` as the final line of `result.md` to prevent late writes after re-dispatch. Stops immediately if you manually quit `Gemini.app`.
- **Safe `backup/` Cleanup on Conversation Deletion, On-the-Fly Silent Background GC, Ghost Slot Pruning, Any-Card Auto-Approve & Auto `connect-folder`** — Tasks ending (`done`/`failed`/`timeout`) no longer delete `backup/` immediately while the conversation remains in `conv_pool.json` or the sidebar for potential reuse. Cleanup is unified inside `delete_conv_safely`: during excess idle eviction (default `0`s reserve period, keeping 2 idle slots per mount), `gc-convs`, or abandoned conversation cleanup (re-dispatch / `fresh` fallback / exit `14`, removed from pool and marked `abandoned`), `~/.gemini/tasks/users/<alias>/<conv>/backup/` is deleted right after sidebar removal succeeds (and `conv-status` confirms not generating, not needs-attention, and no live task — never following symlinks or touching `workspace/`). All cleanup runs immediately on the fly in a silent normal background window (the `HIDIdleTime` deferral guardrail has been removed so user activity never blocks cleanup; if `Gemini.app` was minimized or hidden, `ax_helper.swift` restores it to a normal background window, silently deletes the conversation, and immediately restores focus to the previous frontmost non-Gemini app): every task end (completion/dispatch failure/signal) as well as `status`, `pool-status`, and dispatch entry runs a lightweight GC (capped at 10 items per trigger, override via `GEMINI_APP_RUN_AUTO_GC_MAX_ITEMS`) covering (1) ghost pool records missing from the sidebar (`conv_found=false` while `gemini_running=true`, removing the pool entry + orphan `backup/`), (2) excess idle conversations (>2 per mount, conv + backup), (3) abandoned conversations (conv + backup), (4) known-source old task orphan conversations (conv + backup), and (5) orphan `backup/` dirs absent from both pool and sidebar (`pending_conv_deletes.json` only buffers items temporarily busy, lock-contended, or beyond the per-trigger cap; unknown-source conversations are never auto-deleted, and `gc-convs` / `gc-backups` remain manual fallbacks). Auto-approves any confirmation card inside automated sessions (preferring persistent allow buttons, strictly isolated from normal user chats, logging every approval to `auto-approve.log`); and auto-runs zero-popup `connect-folder` when dispatching an unconnected directory (reloading Gemini.app in background only when completely idle).
- **Zero-Dependency macOS Compatibility** — Runs on stock `/usr/bin/python3` (3.9+) or Homebrew Python while skipping stale Intel interpreters, compiles `gemini-ax-helper` locally with `swiftc` to avoid Gatekeeper prompts, supports English & Simplified Chinese Gemini UIs, and ships `setup-agent.sh` + `doctor.sh`.
- **Optional Headless Colab GPU & Local Gateway Extensions** — One-click `setup-colab.sh` installs official `google-colab-cli` (headless GPU/TPU mode — zero browser tabs after a one-time Keychain login) alongside `googlecolab/colab-mcp` (browser notebook mode) behind a unified concurrent MCP bridge (`colab_mcp_bridge.py`); `setup-mcp.sh` deploys a schema-sanitized 17-tool `desktop-commander` loopback gateway.

---

## Quick Start

```bash
# 1. Clone and install (Apple Silicon + macOS 15+, builds Swift AX helper locally)
git clone https://github.com/hejingzhouai/geminidock.git
cd geminidock
bash install.sh --add-path

# 2. Wire up Antigravity / Codex / Claude Code / Cursor idempotently (.bak backups created)
bash scripts/setup-agent.sh --agent all

# 3. Grant Accessibility permission in System Settings -> Privacy & Security -> Accessibility
#    (On macOS 27.3+, app-scoped System & App Protection Override grants limited to Gemini.app are supported)
#    Add ~/.local/share/geminidock/gemini-ax-helper AND your host app(s):
#    Antigravity.app / ChatGPT.app (Codex) / Cursor.app / Terminal / Warp / iTerm2
#    (If a host app was updated, remove with '-' and re-add with '+')

# 4. Add your parent folder (e.g. ~/projects) in Gemini App Settings -> Tasks -> Connected Folders,
#    then pre-warm 2 reusable slots and verify:
geminidock prepare-pool --dir ~/projects --count 2
bash scripts/doctor.sh
```

Restart your host app (`⌘Q` and reopen) to load the `gemini-app` MCP tools (`dispatch`, `followup`, `status`).

### Fresh Conversation Mode (`--fresh`), Auto New-Conv & FCFS Slot Queue (`--wait-slot`)

By default (`fresh=false`), GeminiDock reuses idle conversations from the pre-warmed pool for zero-popup dispatch. There is no hard per-mount total-session/concurrency cap — `MAX_IDLE_CONVS_PER_MOUNT=2` (override via `GEMINI_APP_RUN_MAX_IDLE_PER_MOUNT`) only caps how many idle slots stay in the pool after tasks finish. When no idle slot is free, `allow_folder_menu` defaults to `True` and creates a new conversation directly (under the serial `fresh-dispatch` lock with 1 backoff retry on exit `12`). Pass `--no-new-conv` or set `GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0` to restore reuse-only behavior.

FCFS slot queueing (`--wait-slot <min>` / `GEMINI_APP_RUN_WAIT_SLOT_MIN` / MCP `wait_slot_minutes`, default `30` min, minimum `0` for immediate exit `13`, printing a stderr heartbeat every 60s) now triggers only when auto-new-conv is disabled (`--no-new-conv` / `GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0`) or when creating a new conversation still fails after retry (`fresh_fallback=reuse`).

When you want strict context isolation (a brand-new Gemini conversation per task), pass `--fresh` on the CLI or `fresh: true` in MCP `dispatch` (not applicable to `followup`, which always continues `conv_id`). Fresh dispatch runs serially under `dispatch.lock` (`fresh-dispatch`), retries once after a `5–10s` backoff (`GEMINI_APP_RUN_FRESH_RETRY_BACKOFF_SEC`) on exit `12` or missing `conv_id`, and automatically falls back to idle-slot reuse (or the FCFS queue) with `fresh_fallback=reuse` if the retry still fails:

```bash
# Force a brand-new conversation per task
geminidock --dir ~/projects/my-app --brief examples/brief-template.md --fresh --timeout 20

# Reuse-only mode (disable auto-new-conv) with FCFS slot queueing
geminidock --dir ~/projects/my-app --brief examples/brief-template.md --no-new-conv --wait-slot 30 --timeout 20
```

```json
{"dir": "~/projects/my-app", "brief_text": "...", "fresh": true, "wait_slot_minutes": 30}
```

### Optional: Google Colab Headless GPU Extension (`google-colab-cli` + `colab-mcp`)

```bash
bash setup-colab.sh
colab whoami   # One-time OAuth login saved to macOS Keychain; 100% headless thereafter
```

Installs isolated `uv` Python 3.13 runtimes for official [google-colab-cli](https://github.com/googlecolab/google-colab-cli) (headless `colab_gpu_run`, `colab_session_new/exec/stop`, `colab_file_op` for T4/L4/A100/H100/TPU) and [colab-mcp](https://github.com/googlecolab/colab-mcp) (browser `.ipynb` editing) behind `colab_mcp_bridge.py`. For compute/ML jobs only — do not use Colab to host public LLM reverse proxies. See [docs/colab-mcp.md](./docs/colab-mcp.md).

---

## Repository Structure

```text
geminidock/
├── gemini-app-run          # Main CLI scheduler (fair lock, pool, anti-cross-talk, draft safety)
├── ax_helper.swift         # Native Swift AXUIElement helper (zero-popup dispatch & model switch)
├── mcp_server.py           # Concurrent non-blocking stdio MCP server (zero dependencies)
├── colab_mcp_bridge.py     # Dual-mode Colab MCP bridge (headless google-colab-cli + browser colab-mcp)
├── run_status.py           # Task status aggregation & terminal renderer
├── install.sh              # Local build & install script (Apple Silicon / macOS 15+ check)
├── setup-colab.sh          # Optional Google Colab GPU extension installer
├── setup-mcp.sh            # Optional desktop-commander loopback gateway installer
├── uninstall.sh            # Clean uninstaller (--dry-run / --all)
├── scripts/                # setup-agent.sh & doctor.sh (25-point diagnostics)
├── skills/                 # gemini-app & colab-gpu Agent Skills
├── docs/                   # Setup, host agents, Colab GPU, network gateway & CLI/MCP reference
├── examples/               # Brief template & host MCP config examples
└── test_*.py               # 136 zero-dependency unit tests (stock Python 3.9+ verified)
```

---

## Local Development & Verification

```bash
swiftc -O -framework Cocoa -framework ApplicationServices ax_helper.swift -o gemini-ax-helper
/usr/bin/python3 -m unittest test_colab_mcp_bridge.py test_mcp_server.py test_gemini_app_run.py
bash install.sh --dry-run && bash setup-colab.sh --dry-run
bash scripts/doctor.sh
```

---

## Documentation

- [README.md](./README.md) — Simplified Chinese full guide (default, with risk notes, model split table & FAQ)
- [docs/setup.md](./docs/setup.md) — macOS installation, Gatekeeper, TCC permission matrix & uninstall
- [docs/agents.md](./docs/agents.md) — Antigravity, Codex, Claude Code & Cursor integration guide
- [docs/colab-mcp.md](./docs/colab-mcp.md) — Google Colab GPU compute extension (`colab-mcp` + universal bridge)
- [docs/network-mcp.md](./docs/network-mcp.md) — Web access, `desktop-commander` loopback gateway & Gemini v1.153+ notes
- [docs/reference.md](./docs/reference.md) — Full CLI commands, exit codes, env vars, MCP schema & zero-popup design
- [CHANGELOG.md](./CHANGELOG.md) — Release history

---

## Star History

<a href="https://www.star-history.com/#hejingzhouai/geminidock&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=hejingzhouai/geminidock&type=Date&theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=hejingzhouai/geminidock&type=Date" />
    <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=hejingzhouai/geminidock&type=Date" />
  </picture>
</a>

---

## License

Released under the [MIT License](./LICENSE).
