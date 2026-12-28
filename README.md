<div align="center">

<a href="https://github.com/hejingzhouai/geminidock">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./docs/assets/logo-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="./docs/assets/logo.svg" />
    <img src="./docs/assets/logo.svg" width="68" height="68" alt="GeminiDock Logo" />
  </picture>
</a>

# GeminiDock

**把 macOS 原生 Gemini.app（任务模式）封装成纯后台、零弹窗的 CLI 与标准 MCP 子代理工具。**

_零反代 · 零弹窗 · 原生 Swift `AXUIElement` · 并发非阻塞 stdio MCP · 可选 Colab GPU 算力扩展_

<p>
  <strong>简体中文</strong> ·
  <a href="./README.en.md">English</a> ·
  <a href="./docs/setup.md">安装手册</a> ·
  <a href="./docs/agents.md">宿主接入</a> ·
  <a href="./docs/colab-mcp.md">Colab GPU</a> ·
  <a href="./docs/reference.md">CLI 与 MCP 参考</a> ·
  <a href="./CHANGELOG.md">更新日志</a>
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

**GeminiDock** 是 MIT 开源的本地子代理桥接工具。它不抓包、不反代、不提取 Cookie/Token，仅通过 macOS 官方辅助功能 API（`AXUIElement`）与预建的**复用会话池**，把独立编码、写测试、文档与仓内调研任务后台投递给本机已登录的 `/Applications/Gemini.app`，自动回收 `<项目>/.gemini-task/<id>/result.md` 并支持在同一对话内追问——全程不抢前台、不盖窗口、不动鼠标键盘与剪贴板。

> [!IMPORTANT]
> **平台限制**：核心功能强依赖 Google 官方 macOS 客户端 `/Applications/Gemini.app`，因此**仅支持 Apple Silicon（M1–M4+ `arm64`）与 macOS 15 (Sequoia)+**，不支持 Intel x86 Mac，暂不支持 Windows（Windows 用户可参考基于 Gemini 网页端的方案，如 [GemLatch](https://github.com/DicSeek/gemlatch)）。可选的 [Colab GPU 扩展](./docs/colab-mcp.md) 不依赖 `Gemini.app`，可在 Intel Mac / Linux 单独使用。

---

## 核心特性

- **真后台普通后台窗口、零弹窗复用池（默认 0 秒保留期）、默认缺槽直建与 FCFS 排队** — 原生 Swift 助手（`ax_helper.swift`）在派发与删除会话后保持 `Gemini.app` 为普通后台窗口（不最小化、不抢前台焦点），配合预建会话池（`conv_pool.json`）优先零弹窗复用空闲槽；空闲槽保留期 `RESERVE_SECONDS` 默认为 `0` 秒（任务完成后立即可复用并参与超额清理，可用 `GEMINI_APP_RUN_RESERVE_SEC` 显式覆盖），跳过任何同目录 `idle` 槽时均向 `stderr` 打印明确原因。当前未设每目录总会话/并发硬上限，`MAX_IDLE_CONVS_PER_MOUNT=2`（可用 `GEMINI_APP_RUN_MAX_IDLE_PER_MOUNT` 覆盖）仅限制任务结束后保留在复用池中的空闲槽数量。池中无可用空闲槽时，`allow_folder_menu` 默认开启（`True`），直接走新建对话流程（沿用 `fresh-dispatch` 单锁串行与退出码 `12` 自动退避重试 1 次）；如需恢复旧的「仅复用、不新建」行为，可传 `--no-new-conv` 或设 `GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0`。FCFS 排队（`--wait-slot` / MCP `wait_slot_minutes` 默认 `30` 分钟，`0` 立即失败，每 60 秒向 stderr 输出排队位次与已等待时长心跳）仅在关闭自动新建或新建对话重试后仍失败（触发 `fresh_fallback=reuse`）时触发。支持 `--model` / `GEMINI_APP_DEFAULT_MODEL` / MCP `model` 通过菜单栏「下一个模型」零弹窗后台切模型。
- **并发非阻塞 MCP 服务** — 零第三方依赖的 stdio MCP（`mcp_server.py`）支持 `background=true`、防 3 分钟客户端硬超时的 `wait_seconds`（超时不杀进程平滑返回 `running`）、`timeout_min` 显式分钟别名、`wait_slot_minutes` 槽位排队时长与 `status(task_id=...)` 按 ID 回收；工作线程并发响应，长任务等待期间同一连接的 `status` 与 `ping` 立即返回。
- **四重防串话、串行建槽与多账号隔离** — `dispatch.lock` 原子租用并绑定存活 PID；`--fresh` 及无空闲槽自动新建全过程均在单一 `dispatch.lock`（`fresh-dispatch`）下全程串行，遇退出码 `12` 或未拿到 `conv_id` 时自动退避 `5~10` 秒重试 1 次（可用 `GEMINI_APP_RUN_FRESH_RETRY_BACKOFF_SEC` 覆盖），重试仍失败则自动退回复用空闲槽（或进入 FCFS 排队）并记录 `fresh_fallback=reuse`；实时检查侧边栏忙碌/确认态与正文 `stop_button`；完整规范路径消歧并自动标脏失效槽位；自动读取 `account_config` 当前激活账号别名（`user1` / `user2` / `user3`），严格隔离不同账号已连接目录。
- **草稿保护、防重发与防迟到写入** — 20h 主动预防重启前只读检测输入框草稿（有草稿直接跳过），慢速故障重启前以 `0600` 权限落盘备份；发送未确认时带 `MAYBE_SENT` 标记禁止二次点击或换会话重派；派发超时或未拿到 `conv_id` 时先按 `task_id` 回查侧边栏/正文（`find-task-conv`）恢复，确认未启动才停掉可疑会话、标记 `.abandoned` 并在 `result.md` 末行写入 `ABANDONED` 防止重派后迟到写入；用户手动关闭 `Gemini.app` 立即中止不再强拉起。
- **会话删除时统一清 `backup/`、随用随清全自动轻量清理、幽灵槽自动清除、任意确认卡放行与自动挂载目录** — 只要会话仍留在 `conv_pool.json` 或侧边栏中可能被复用，任务结束（`done`/`failed`/`timeout`）后不再立即删除其 `backup/`，避免提前破坏备份状态。`backup/` 清理统一收口到 `delete_conv_safely`：超额空闲会话自动清理（默认 `0` 秒保留期，每目录保留 2 个空闲槽）、`gc-convs` 清理，或被放弃会话（换对话重派 / `fresh` 退回复用 / 首派退出码 `14`，先从池摘除并标 `abandoned`）走删对话流程时，在侧边栏删除成功（且 `conv-status` 确认非生成中、非需要注意、无存活任务占用）的那一刻同步整删 `~/.gemini/tasks/users/<alias>/<conv>/backup/`（绝不碰 `workspace/`、不跟软链）。所有清理均采用**随用随清 + 普通后台窗口静默执行**（已移除 `HIDIdleTime` 延后护栏，不再因用户操作电脑而拖延删除；`ax_helper.swift` 保持 `Gemini.app` 为普通后台窗口，遇已最小化/隐藏窗口时在后台恢复为普通后台窗口完成静默删除并立即恢复原前台非 Gemini 应用焦点）：每次任务结束（含正常结束/派发失败/信号中断）以及 `status` / `pool-status` / 派发入口都会当场执行轻量清理（单次最多处理 10 条，可用 `GEMINI_APP_RUN_AUTO_GC_MAX_ITEMS` 覆盖），依次自动清除 ① 侧边栏已不存在（`conv_found=false` 且 `gemini_running=true`）的幽灵池记录及其孤儿 `backup/`、② 超额空闲对话（每目录 >2）对话+备份、③ 被放弃会话对话+备份、④ 可查到来源的旧任务孤儿对话+备份、⑤ 不在池且不在侧栏的孤儿 `backup/`（仅在会话仍忙碌/锁忙/窗口暂不可用或超出单次配额时入 `pending_conv_deletes.json` 待下次触发补删；来源不明对话绝不自动删，`gc-convs` / `gc-backups` 仅作手动兜底）。在自动化租用会话中自动放行任意工具/命令/目录授权确认卡（优先「始终允许」等长期按钮，绝不碰普通聊天，并记录至状态目录 `auto-approve.log`）；派发遇到未连接目录时先零弹窗自动执行 `connect-folder` 写入书签（空闲时安全后台重载菜单），失败才返回退出码 `13`。
- **零依赖开箱兼容** — 兼容 macOS 系统自带 `/usr/bin/python3`（3.9+）与 Homebrew Python 3.10–3.15，跳过遗留 Intel Python；本机 `swiftc` 原子编译彻底规避 Gatekeeper 拦截；同时适配简中 / 英文界面，附带 `setup-agent.sh` 与 `doctor.sh`。
- **可选算力与联网扩展** — 内置 Google 官方 `google-colab-cli`（**无头 GPU 模式**，一次授权存入钥匙串后纯后台跑 T4/L4/A100/H100/TPU）与 `googlecolab/colab-mcp`（浏览器 Notebook 模式）双轨桥接（`setup-colab.sh`）；另提供 17 工具 Schema 清洗版 `desktop-commander` 本地回环网关（`setup-mcp.sh`）。

---

## 快速上手

### 1. 安装核心程序

需要 **Apple Silicon Mac + macOS 15+**、已登录且开通**任务（Task）模式**的 `/Applications/Gemini.app`，建议安装 Xcode CLI Tools（`xcode-select --install`）以本机编译免 Gatekeeper 拦截。

```bash
git clone https://github.com/hejingzhouai/geminidock.git
cd geminidock
bash install.sh --add-path
```

`install.sh` 会将程序安装至 `~/.local/share/geminidock`，本机编译 `gemini-ax-helper`，并创建 `~/.local/bin/geminidock` 与 `~/.local/bin/gemini-app-run` 软链。

### 2. 一键接入宿主 Agent

```bash
# 自动检测本机已安装的全部宿主并幂等接入（修改前自动备份 .bak）：
bash scripts/setup-agent.sh --agent all

# 或按需单独接入：
bash scripts/setup-agent.sh --agent antigravity
bash scripts/setup-agent.sh --agent codex
bash scripts/setup-agent.sh --agent claude
bash scripts/setup-agent.sh --agent cursor
```

执行完成后，**按 `⌘Q` 完全退出并重开**对应的宿主应用使 `gemini-app` MCP 生效。

### 3. 授予 macOS 辅助功能权限（仅需一次）

打开 **系统设置 → 隐私与安全性 → 辅助功能**（终端运行 `open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"`），添加并开启：

1. `~/.local/share/geminidock/gemini-ax-helper`（`open -R ~/.local/share/geminidock/gemini-ax-helper` 直接拖入）
2. 实际发起调用的宿主应用（`Antigravity.app` / `ChatGPT.app` / `Cursor.app` / 终端应用）

> [!TIP]
> - **macOS 27.3+**：系统将全局辅助功能拆分出按应用授权（「系统与 App 保护覆盖」），支持仅限定授权给 `Gemini.app`（`gemini-ax-helper` 已自动适配，无需放开全局控制）。
> - **应用升级后报错**：若宿主应用曾升级版本且开关已亮但仍报退出码 `10`，选中该应用点左下角 **`-` 删除再 `+` 重加**即可刷新 macOS TCC 签名记录。

### 4. 连接项目父目录、预建槽位并自检

1. 打开 `/Applications/Gemini.app` → **设置 → 任务 → 关联的文件夹**，添加你的顶层项目父目录（如 `~/projects` 或 `~/work`），其下所有子仓库自动生效。
2. 预建 2 个后台复用槽位并运行体检：

```bash
geminidock prepare-pool --dir ~/projects --count 2
bash scripts/doctor.sh
```

看到 **`体检汇总: PASS=... WARN=0 FAIL=0`** 即就绪。

---

## 宿主 Agent 支持矩阵

| 宿主 Agent | 配置文件 | Skill 路径 | 辅助功能授权目标 | 说明 |
| :--- | :--- | :--- | :--- | :--- |
| **Antigravity** | `~/.gemini/config/mcp_config.json` | `~/.agents/skills/gemini-app/SKILL.md` | `Antigravity.app` | 刻意不放入 `~/.gemini/config/skills/`，避免 Gemini App 读到套娃 |
| **Codex（CLI / ChatGPT 桌面端）** | `~/.codex/config.toml` | `~/.codex/skills/gemini-app`（软链） | `ChatGPT.app` 或终端 | 默认写入 `tool_timeout_sec = 3600` 并追加 [AGENTS-snippet.md](./AGENTS-snippet.md) |
| **Claude Code** | `claude mcp add -s user gemini-app` | `~/.claude/skills/gemini-app/SKILL.md` | 运行所在终端 / IDE | 自动通过 `claude` CLI 注册用户级 MCP |
| **Cursor** | `~/.cursor/mcp.json` | 通用 Skill 目录 | `Cursor.app` | 锁定本机可运行 `python3` 绝对路径与完整 `PATH` |
| **OpenClaw / Alma / 其他** | 标准 stdio `mcp_server.py` 或 CLI | — | 运行所在终端 / 宿主 | 支持 `timeout_min` 别名、并发 `status` 与异步 `background=true` |

---

## 日常使用（MCP 与 CLI）

### 通过 MCP 口头指挥

重启宿主后直接描述任务即可（例如：*「让 Gemini App 用 Neon 模型去 `~/projects/my-app` 给 `src/parser.py` 补齐单元测试并跑通，做完给我总结」*）。

| MCP 工具 | 参数 | 行为 |
| :--- | :--- | :--- |
| `dispatch` | `dir`, `brief_text`, `timeout` / `timeout_min`（分钟，默认 `15`）, `model`, `fresh`（布尔，默认 `false`）, `wait_slot_minutes`（整数，默认 `30`，最小 `0`）, `background`, `wait_seconds`（默认 `145`） | 在 `wait_seconds` 内完成返回 `done` + `result`；优先零弹窗复用空闲槽，无空闲槽时默认直接新建对话（`allow_folder_menu=True`），仅在关闭自动新建（`--no-new-conv` / `GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0`）或新建重试仍失败（`fresh_fallback=reuse`）时按 FCFS 排队等待 `wait_slot_minutes`（透传 `--wait-slot`）；超时或 `background=true` 时保留后台进程返回 `running` + `task_id` / `conv_id`（不触发客户端 3 分钟超时） |
| `followup` | `conv_id`, `dir`, `text`, `timeout` / `timeout_min`, `model`, `background`, `wait_seconds` | 在已有会话 `conv_id` 内追问续做，支持零弹窗切模型与异步返回（不支持 `fresh`） |
| `status` | `all`（默认 `false`）, `task_id`（任务 ID 或 PID） | 查全局状态或按 `task_id` 直接取结构化进度与最新 `result.md`；长任务等待期间同连接不阻塞 |

### 通过 CLI 直接调用

```bash
# 派发新任务并等待结果（优先复用空闲槽；无空闲槽默认直接新建对话）
geminidock --dir ~/projects/my-app --brief examples/brief-template.md --model Neon --timeout 20

# 恢复旧的「仅复用、不新建」行为，无空闲槽时按 FCFS 排队（默认 30 分钟；0 表示立刻退出码 13 失败）
geminidock --dir ~/projects/my-app --brief examples/brief-template.md --no-new-conv --wait-slot 15 --timeout 20

# 强制新开独立对话（全程串行 + 自动重试 1 次，仍失败自动退回复用空闲槽；默认关闭）
geminidock --dir ~/projects/my-app --brief examples/brief-template.md --fresh --timeout 20

# 在同一对话里追问
geminidock --dir ~/projects/my-app --conv-id <conv_id> --brief /tmp/followup.md

# 状态观测、复用池、会话与孤儿备份清理、环境检查
geminidock status --all
geminidock pool-status
geminidock gc-convs --dry-run
geminidock gc-backups --dry-run
geminidock resolve-mount --dir ~/projects/my-app
geminidock connect-folder --dir ~/projects
geminidock check
```

---

## 工作原理、风控边界与推荐分工

- **零反代、零抓包、零注入** — 不劫持网络流量、不转发第三方 API 请求、不绕过官方限流；任务全程由本机 `/Applications/Gemini.app` 读写已授权目录并写入 `result.md`。
- **合规与安全边界** — 仅用于已开通任务模式的个人账号正常额度，请勿多开账号刷量；纯本地运行无遥测，仅在带自动化特征的租用会话中自动放行确认卡（优先长期允许按钮，逐条记录到状态目录 `auto-approve.log`，绝不触碰普通用户聊天），绝不绕过 macOS TCC。
- **模型能力与推荐分工** — Gemini.app 任务模式暂不支持调节思考强度（effort），在大型复杂工程上弱于主力环境；按场景分工效果最好：

| 适合派给 GeminiDock（分担主力额度） | 建议留在主力 Agent（Antigravity / Codex / Claude Code） |
| :--- | :--- |
| 单文件或明确范围的局部修改、逻辑补充、Bug 修复 | 跨多文件大型重构、新建完整模块、复杂架构设计 |
| 补齐单元测试、类型标注、注释与项目文档 | 需要高思考强度（High / XHigh effort）的复杂排障 |
| 仓内代码阅读、日志梳理、结构分析 | 宿主机联网与鉴权命令（`npm install` / `git push` / `gh` / `ssh`） |
| 联网查资料、读公开网页（内置 `google:search` / `google:browse`） | 需要强上下文连续性与精细人工审批的主线开发 |

---

## 可选扩展

| 扩展 | 一键安装命令 | 依赖 | 说明 |
| :--- | :--- | :--- | :--- |
| **Google Colab 无头 GPU 算力节点** | `bash setup-colab.sh` | `uv` | 双模式支持：**无头 GPU 模式**（官方 `google-colab-cli`，一次 `colab whoami` 存钥匙串后不弹浏览器，提供 `colab_gpu_run` / `colab_session_*` / `colab_file_op` 并发 MCP 工具，直接申请 T4/L4/A100/H100/TPU）+ **浏览器 Notebook 模式**（官方 `colab-mcp`）。**仅用于计算任务，禁止搭建公网 LLM 反代**。详见 [docs/colab-mcp.md](./docs/colab-mcp.md) |
| **`desktop-commander` 本地回环网关** | `bash setup-mcp.sh` | Node.js 18+ | 常驻 `127.0.0.1:18765/mcp`（32 字节 Bearer Key 保护），内置 17 工具 Schema 清洗修复 Gemini App `RegisterDevice code=13` 并生成 `dc-bridge.sh`。详见 [docs/network-mcp.md](./docs/network-mcp.md) |

---

## 仓库结构

```text
geminidock/
├── gemini-app-run              # 主调度 CLI（公平锁、复用池、防串话、草稿保护、自愈重启）
├── ax_helper.swift             # 原生 Swift AXUIElement 助手（零弹窗派发、切模型、多账号解析）
├── mcp_server.py               # 并发非阻塞 stdio MCP 服务（dispatch / followup / status，零依赖）
├── colab_mcp_bridge.py         # 双模式 Colab MCP 桥接层（无头 google-colab-cli + 浏览器 colab-mcp）
├── run_status.py               # 任务状态汇总与终端渲染模块
├── install.sh                  # 本机编译安装脚本（arm64 / macOS 15+ 校验）
├── setup-colab.sh              # 可选 Google Colab GPU 扩展一键安装与宿主接入
├── setup-mcp.sh                # 可选 desktop-commander 回环网关部署与 Schema 清洗
├── uninstall.sh                # 完整卸载脚本（支持 --dry-run / --all）
├── scripts/
│   ├── setup-agent.sh          # Antigravity / Codex / Claude Code / Cursor 一键幂等接入
│   └── doctor.sh               # 8 大维度 25 项端到端环境自检脚本
├── skills/
│   ├── gemini-app/SKILL.md     # Gemini App 子代理调用规范
│   └── colab-gpu/SKILL.md      # Colab GPU 算力卸载规范与合规红线
├── docs/                       # 安装手册、宿主接入、Colab 指南、联网网关、技术参考与 SVG 图标
├── examples/                   # 任务书模板与各宿主 MCP 配置样例
└── test_*.py                   # 136 项零外部依赖单元测试（兼容系统自带 Python 3.9+）
```

---

## 本地开发与验证

```bash
# 1. 编译原生 Swift 助手（零警告）
swiftc -O -framework Cocoa -framework ApplicationServices ax_helper.swift -o gemini-ax-helper

# 2. 在系统自带 Python 3.9+ 运行全量 136 项单元测试
/usr/bin/python3 -m unittest test_colab_mcp_bridge.py test_mcp_server.py test_gemini_app_run.py

# 3. 检查 Shell 语法与安装脚本 dry-run
for s in install.sh setup-mcp.sh setup-colab.sh uninstall.sh scripts/setup-agent.sh scripts/doctor.sh; do bash -n "$s"; done
bash install.sh --dry-run && bash setup-colab.sh --dry-run

# 4. 本机实装与全项环境自检
bash install.sh && bash scripts/doctor.sh
```

---

## 常见问题与故障排查

- **合盖或休眠中断长任务**：在 Gemini.app **设置 → 任务** 开启「让此 Mac 保持唤醒状态以运行任务」；长批处理可在接电散热良好时另开终端跑 `caffeinate -dimsu`。
- **多账号登录需要切号吗**：不需要，自动读取 `account_config` 当前激活账号并严格隔离目录；也可用 `GEMINI_APP_RUN_USER_ALIAS=user2` 显式指定。
- **如何指定模型**：CLI 传 `--model Neon`、设置 `GEMINI_APP_DEFAULT_MODEL=Neon` 或在 MCP 中传 `model` 参数，后台零弹窗切换；不可用时自动恢复原模型并列出可选模型。
- **如何每次强制新开对话 / 如何禁止无空闲槽自动新建**：有空闲槽时默认零弹窗复用（`fresh=false`）；池中无空闲槽时 `allow_folder_menu` 默认开启（`True`）直接新建对话，并可传 `--no-new-conv` 或设 `GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0` 恢复「仅复用、不新建」行为（此时才触发 FCFS 排队）。若希望每个任务完全隔离上下文，CLI 加 `--fresh` 或 MCP 传 `fresh: true`，在单一 `dispatch.lock`（`fresh-dispatch`）下全程串行新建对话；若遇退出码 `12` 或未拿到 `conv_id` 会自动退避 `5~10` 秒重试 1 次（`GEMINI_APP_RUN_FRESH_RETRY_BACKOFF_SEC` 可覆盖），仍失败则自动退回复用空闲槽（或进入 FCFS 排队）并记录 `fresh_fallback=reuse`。
- **如何彻底卸载**：运行 `bash uninstall.sh`（加 `--all` 同时清理各宿主中的 `gemini-app` / `colab-mcp` 配置与 Skill）。

| 现象 / 退出码 | 根因 | 处理方式 |
| :--- | :--- | :--- |
| **非 Apple Silicon / macOS < 15** | 官方 `/Applications/Gemini.app` 仅支持 M 系列芯片与 macOS 15+ | Intel / Windows 无法跑核心模块；Windows 可看 [GemLatch](https://github.com/DicSeek/gemlatch)，Colab 扩展可单独使用 |
| **退出码 `10`** | 宿主或 `gemini-ax-helper` 缺少辅助功能授权，或升级后签名失效 | 跑 `bash scripts/doctor.sh` 确认宿主名，在「辅助功能」里先 **`-` 删除再 `+` 重加** |
| **Gatekeeper 拦截弹窗** | 预编译副本带 `com.apple.quarantine` 隔离标记 | 装 `xcode-select --install` 后重跑 `bash install.sh` 本机编译消除 |
| **退出码 `13`** | 目录未连接、FCFS 排队超时（「等待 N 分钟无空闲槽」，默认 `--wait-slot 30`，`0` 立刻失败）、或手动关闭了 Gemini.app | 在 Gemini 设置添加父目录；无空闲槽默认会自动新建（无每目录总会话/并发硬上限，`MAX_IDLE_CONVS_PER_MOUNT=2` 仅限完成后保留的空闲槽）。若已传 `--no-new-conv` / 设 `GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0` 或新建重试后退回复用导致排队，可去掉限制或调大 `--wait-slot` / `wait_slot_minutes` |
| **退出码 `14`（含 `MAYBE_SENT`）** | 已点发送但 UI 未及时清空，为防重复派发未再重试 | 先检查对应对话是否已收到任务，再决定追问或重派 |
| **派发超时 / 缺 `conv_id`（`ABANDONED`）** | 派发阶段超时或未拿到 `conv_id`，经 `find-task-conv` 按 `task_id` 回查确认未启动 | 已尝试停掉可疑会话并标记 `.abandoned` 与 `result.md` 末行 `ABANDONED` 防迟到写入；可安全重派新任务 |
| **退出码 `16` / `17` / `124`** | 对话提前停顿无 `DONE` / 等人工确认超时 / 总超时 | 读已生成的 `result.md`，用 `geminidock status --all` 拿 `conv_id` 追问续跑 |

---

## 文档导航

- **安装手册**：[docs/setup.md](./docs/setup.md) — Apple Silicon / macOS 15+、Gatekeeper、各宿主 TCC 权限矩阵与升级卸载
- **宿主接入**：[docs/agents.md](./docs/agents.md) — Antigravity、Codex、Claude Code、Cursor 配置详情与派活技巧
- **Colab GPU 扩展**：[docs/colab-mcp.md](./docs/colab-mcp.md) — 官方 `colab-mcp` 隔离部署、通用桥接层原理与合规边界
- **联网与网关**：[docs/network-mcp.md](./docs/network-mcp.md) — `desktop-commander` 网关、17 工具 Schema 清洗与 v1.153+ 说明
- **技术参考**：[docs/reference.md](./docs/reference.md) — 全部 CLI 子命令、退出码、环境变量、MCP Schema 与零弹窗架构
- **配置样例**：[examples/](./examples/) — 任务书模板与各宿主配置示例
- **更新日志**：[CHANGELOG.md](./CHANGELOG.md)

---

## 参与贡献

欢迎提交 Issue 与 Pull Request。提交前请确保本地通过原生 Swift 零警告编译、Shell 语法与 Bash 3.2 UTF-8 安全检查，以及系统自带 `/usr/bin/python3`（3.9+）下的全量单元测试（详见 [CI 工作流](https://github.com/hejingzhouai/geminidock/actions/workflows/ci.yml)）。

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

## 开源协议

基于 [MIT License](./LICENSE) 开源。
