# 变更日志 (Changelog)

本项目所有重要变更均记录于此。

## [Unreleased]

### 新增
- **自动上下文注入与文档保真质检（`context_injector.py`）**：
  - 新任务派发时自动继承项目目录（及父目录，不越过 `~/Documents`）中最近的最多 2 份 `GEMINI.md` / `AGENTS.md`，并支持通过 `GEMINI_APP_NO_CONTEXT_INJECT=1` 关闭及幂等标记防重复注入。
  - 自动识别文档/作业类任务，按需同步 `GEMINI_APP_KIT_DIR`（默认 `~/.cache/geminidock-kit`）下的 `profile.yaml`、`*.docx` 模板、`*.png` 签名、匹配的 `course_rules/*.md` 与可选 `GEMINI_APP_DOCX_BUILDER` 至 `.gemini-task/<task_id>/_kit/`，并前置文档保真红线。
  - 新增文档交付保真门禁（`GEMINI_APP_DOC_QUALITY_GATE`，默认开启）：启动前记录源 Office 文件 SHA-256 与彩色表格底纹（`w:shd`）基线，完成后自动检测源文件篡改、底纹丢失、残留占位符与临时 `.py` 脚本，不通过时复用同会话自动追问修复（`build_quality_followup_prompt` 新增 `require_five_sections` 参数）。
  - 新增隐私目录过滤配置 `GEMINI_APP_PRIVATE_DIRS`（内置跳过 `.ssh`、`.gnupg`、`.aws`）与离线单元测试 `test_context_injector.py`。
- **可选 Antigravity 重活分流 hook 示例**：新增 `examples/hooks/guard_offload_heavy.py` 与 `examples/hooks/README.md`，支持通过 `GEMINI_APP_OFFLOAD_DIRS`、`GEMINI_APP_PRIVATE_DIRS` 与 `GEMINI_APP_OFFLOAD_GUARD` 配置按需分流。

## [1.4.0] - 2026-12-16

### 新增
- **Google Colab 无头 GPU 运行模式（双模式升级）**：
  - `setup-colab.sh` 在独立隔离环境（`.cli-venv`）中安装官方 `googlecolab/google-colab-cli` 并创建 `~/.local/bin/colab` 软链（与浏览器版 `.venv` 依赖彻底隔离，新增 `--headless-only` 参数）；一次终端 `colab whoami` 授权存入系统钥匙串后，全程纯后台无头运行、无需打开浏览器标签页。
  - `colab_mcp_bridge.py` 升级为并发双模式 MCP 服务，保留原有浏览器 Notebook 工具并新增 6 个无头 GPU 工具：`colab_headless_status`、`colab_gpu_run`（`colab run` 一次性执行完自动释放 VM）、`colab_session_new`、`colab_session_exec`、`colab_session_stop` 与 `colab_file_op`（`ls` / `upload` / `download` / `rm` / `install`）；严格校验合法 GPU/TPU 型号防止静默回退 A100，未登录时快速返回清晰授权引导不卡死。
  - 更新 `skills/colab-gpu/SKILL.md`、`scripts/doctor.sh`（第 8 项同步检查无头 CLI 与登录态）、`uninstall.sh`、`docs/colab-mcp.md`、`README.md` 与 `test_colab_mcp_bridge.py`（扩充至 7 项双模式单测）。

## [1.3.1] - 2026-12-15

### 修复
- **防重复发送与重派（#9）**：移除 `inputAndSendPromptBackground` 发送未确认时的二次点击，延长单次确认窗口并在未确认时标记 `MAYBE_SENT`；`gemini-app-run` 遇到 `MAYBE_SENT` 时不再换新对话重派，避免同一任务重复发进两个对话。
- **修复 `pool_all_busy` 死循环狂点侧边栏与强拉起已关闭客户端（#10）**：
  - `ax_helper.swift` 精准区分「已登记槽位真实忙碌」与「已排除/目录不匹配的失效槽位」，新增 `invalid_convs` 回传失效槽位，不再把无关会话或坏槽位误判成 `pool_all_busy: true`。
  - `gemini-app-run` 对 `invalid_convs` 与 `followup` 命中防串话护栏的目录不匹配槽位自动标脏（`mount_mismatch`）踢出复用候选；为 `pool_all_busy` 增加最大重试次数（`GEMINI_APP_MAX_POOL_BUSY_RETRIES`，默认 `3`）与退避间隔（`GEMINI_APP_POOL_BUSY_RETRY_WAIT_SECS`，默认 `10s`）。
  - 重试循环与退避等待期间持续检查 `Gemini.app` 存活状态，用户手动关闭客户端后立即中止退出，不再强行拉起。

## [1.3.0] - 2026-12-14

### 新增与修复
- **MCP 并发非阻塞派发、防 3 分钟超时与按 ID 回收**（#6、#5）：
  - `dispatch` / `followup` 新增 `background`、`wait_seconds`（默认 `145s`，超时不杀进程平滑转 `running` 返回 `task_id` / `conv_id` / `pid`）与显式分钟参数别名 `timeout_min`；`status` 新增 `task_id` 参数直接返回结构化状态与最新 `result.md`。
  - `mcp_server.py` 改为并发工作线程处理 `tools/call`，同一 stdio 连接在长任务等待期间 `status` / `ping` 立即响应；分离 `stdout`/`stderr` 防日志干扰 `result_path`，使用全局递增序列 + UUID 命名防并发覆盖，并自动回收后台子进程杜绝僵尸进程。
- **零弹窗模型读取修复与后台切模型**（#7）：
  - 修复 `read-model` 用宽泛关键词误将 `project` 目录芯片识别为模型的问题，改为精准定位 `AXIdentifier == "tab_stop_model_selector"`。
  - 新增 `--model`、`GEMINI_APP_DEFAULT_MODEL` 与 MCP `model` 参数，通过 Gemini.app 菜单栏「下一个模型 / Next Model」零弹窗后台切换；目标不可用时自动恢复原模型并列出可选模型。
- **Codex MCP 长任务超时修复与幽灵槽位清理**（#8）：
  - `scripts/setup-agent.sh` 与 `examples/codex-config.toml` 默认写入 `tool_timeout_sec = 3600`，避免 Codex 默认 60s 切断长任务。
  - 预检（`filter_preferred_convs_live` / `cmd_run`）跳过侧边栏已删除的幽灵槽位（`gemini_running=true && conv_found=false`，同时保留主窗口暂时不可读的边界保护）。
- **Apple Silicon 遗留 Intel Python 兼容修复**（#4、#3）：
  - `scripts/setup-agent.sh` 与 `setup-colab.sh` 的 `resolve_python3()` 增加 `--version` 可运行校验，跳过 `Bad CPU type` 的旧 Intel `python3` 并将选中目录前置进 `PATH`。

## [1.2.0] - 2026-12-14

### 新增
- **Google Colab GPU 算力扩展（可选）**：基于 Google 官方 `googlecolab/colab-mcp` 新增一键安装脚本 `setup-colab.sh`、通用 stdio 桥接层 `colab_mcp_bridge.py`、`colab-gpu` Skill 与说明文档 `docs/colab-mcp.md`。
  - 使用 `uv` 在 `~/.local/share/geminidock/colab-mcp/.venv` 隔离安装 Python 3.13 运行时，避免 GUI 宿主找不到 `uvx` 与冷启动超时。
  - 透传官方原生工具及 `notifications/tools/list_changed`，同时静态暴露 `colab_connect`、`colab_status`、`colab_list_tools`、`colab_call_tool`，兼容不支持动态工具刷新的宿主（Antigravity / Codex / Cursor 等）。
  - `scripts/doctor.sh` 新增第 8 项可选 Colab GPU 扩展健康检查，`install.sh` / `uninstall.sh` 与 CI 同步集成并补充单元测试 `test_colab_mcp_bridge.py`。

## [1.1.2] - 2026-12-13

### 修复与改进
- **主动预防重启保护输入框草稿**：扩展 `composer-ready` 只读检测输入框未发送文本（不激活窗口、不碰剪贴板）；触发 20h 主动预防重启前若检测到草稿则直接跳过；慢速故障强制重启前将草稿自动落盘备份至 `/tmp/gemini-app-run-state/draft-backup-*.txt`（`0600` 权限）。
- **修复 `prepare-pool` 建槽后立即派活误判「进行中」与串话回退**：`prepare-pool-slot` 新增初始化完成后等待槽位真正进入空闲状态（最长 `25s`，可用 `GEMINI_APP_RUN_PREPARE_IDLE_WAIT_SEC` 调整），`cmd_prepare_pool` 同步兜底轮询；同时加固 `selectReusableMountedConversation`，切会话前严格等待目标侧栏项选中且未登记候选必须满足正文含完整挂载路径（与 `continue-conv` 防串话护栏一致）。
- **细化首次建槽文件夹菜单报错**：明确区分「目录已授权但菜单为空（Gemini.app 冷启动/窗口未唤醒）」「目录已授权但菜单不匹配」与「目录未授权」三种失败原因，减少误导。

## [1.1.1] - 2026-12-12

### 修复与改进
- **多账号已连接目录隔离**（PR #1）：无依赖解析 Gemini.app `account_config`（protobuf field 4 `active_user_alias`），按当前激活账号严格隔离读取 `<user_alias>_connected_folders_bookmarks`，支持 `GEMINI_APP_RUN_USER_ALIAS` / `GEMINI_APP_RUN_ACCOUNT_CONFIG` 环境变量覆盖，并在 `check`、`resolve-mount`、`doctor.sh` 中展示当前账号。
- **修正硬件与系统最低要求**：对齐官方 `/Applications/Gemini.app` 限制，明确仅支持 Apple Silicon (`arm64`) 与 macOS 15 (Sequoia)+；在 `install.sh` 与 `doctor.sh` 中加入架构与系统版本强校验。
- **补全核心文档与 FAQ**：在 `README.md` 与 `README.en.md` 新增工作原理与风控合规说明（明确非反代、不抓包）、模型思考强度限制与推荐分工表，并补齐合盖保活、多账号、默认模型切换、命令自动授权、并发与代理等高频 FAQ。
- **CI 稳定性与仓库卫生**：放宽 `test_conv_not_found_marks_app_state_lost_after_threshold` 的总超时窗口消除云端 Runner 抖动；将本地 `input/` 加入 `.gitignore`。

## [1.1.0] - 2026-12-12

### 新增
- **Agent 配置脚本**（`scripts/setup-agent.sh`）：自动配置 Antigravity、Codex（CLI & ChatGPT 桌面端）、Claude Code 与 Cursor，修改前自动备份 `.bak` 并锁定绝对路径 `python3` 与完整 `PATH`。
- **环境检查脚本**（`scripts/doctor.sh`）：检查 macOS 版本、CPU 架构、Python/`swiftc`、Gatekeeper 隔离属性、Gemini.app 状态、当前宿主应用 TCC 权限、已连目录、会话复用池、各宿主 MCP 实时握手以及可选 `desktop-commander` 网关。
- **一键干净卸载脚本**（`uninstall.sh`）：支持 `--dry-run` 与 `--all`。
- **GitHub Actions macOS CI**（`.github/workflows/ci.yml`）：自动校验 Swift 编译、Shell 语法与 Bash 3.2 UTF-8 安全、系统 Python 3.9 MCP 握手与全量单元测试。
- **完整中文优先文档体系**：默认中文 `README.md`、英文 `README.en.md`、四篇专题手册（`docs/setup.md`、`docs/agents.md`、`docs/network-mcp.md`、`docs/reference.md`）及 `examples/`。

### 修复
- **兼容 macOS 系统自带 Python 3.9**：为 `gemini-app-run`、`mcp_server.py`、`run_status.py` 补充 `from __future__ import annotations`，解决系统 `/usr/bin/python3`（3.9.6）报 `TypeError` 的问题。
- **修复 GUI 宿主极简 `PATH` 问题**：`mcp_server.py` 子进程自动补齐 `/opt/homebrew/bin`、`/usr/local/bin` 与 `~/.local/bin`。
- **跨架构（Apple Silicon / Intel）与 Gatekeeper 兼容**：`install.sh` 与 `gemini-app-run` 新增 `lipo -archs` 架构校验与临时文件原子重编，彻底规避下载包继承 `com.apple.quarantine` 弹窗。
- **修复 `ax_helper.swift` macOS 14+ 废弃警告**，实现 0 警告编译。
- **修复 macOS Bash 3.2 `set -u` 隐患**：修复 `install.sh` 中 `$CHECK_RC` 紧跟中文标点触发 `unbound variable` 的问题，并全量加固所有 Shell 脚本。
- **修复 `desktop-commander` 触发 `RegisterDevice code=13`**：在 `setup-mcp.sh` 内置 Schema 清洗包装器（17 核心工具、~9.6KB）并生成 `dc-bridge.sh`。

## [1.0.0] - 2026-12-11

### 新增
- 初始版本：零弹窗复用会话池派发引擎（`gemini-app-run`）、原生 Swift 辅助功能助手（`ax_helper.swift`）、stdio MCP 服务（`mcp_server.py`）、安装脚本（`install.sh`）与 `desktop-commander` 网关脚本（`setup-mcp.sh`）。
