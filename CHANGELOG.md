# 变更日志 (Changelog)

本项目所有重要变更均记录于此。

## [Unreleased]

### 变更
- **默认 `0` 秒保留期、随用随清、幽灵池记录自动清除与普通后台窗口静默删除**：
  - **空闲槽默认 `0` 秒保留期（`RESERVE_SECONDS=0`）**：默认值由 `7200`（2 小时）改为 `0`，任务完成后空闲槽不再被锁定 2 小时，下一次同目录派发可立即复用，且超额空闲清理（每目录 `MAX_IDLE_CONVS_PER_MOUNT=2`）在任务结束 / `status` / `pool-status` / 派发入口立即生效；保留 `GEMINI_APP_RUN_RESERVE_SEC` 支持显式覆盖；`pool_candidates_for_mount_detailed` 跳过任何同目录 `idle` 槽时向 `stderr` 打印明确跳过原因。
  - **随用随清 + 普通后台窗口静默删除**：整段移除 `120s` `HIDIdleTime` 延后护栏，不再因用户键鼠活跃拖延删对话，任务结束当场删除超额空闲 / 被放弃 / 旧任务孤儿 / 幽灵会话及 `backup/`；`ax_helper.swift` 在派发与删除后保持 `Gemini.app` 为普通后台窗口（不再 `minimize_gemini`），遇到已最小化或隐藏状态时在后台恢复为普通后台窗口后静默完成删除，并立即将焦点切回原前台非 Gemini 应用。
  - **幽灵池记录全入口自动清除**：`conv_found=false` 且 `gemini_running=true` 的幽灵池记录检测扩展到 `status` / `pool-status` 的 `run_auto_lightweight_gc`，发现即从 `conv_pool.json` 清除并同步清理孤儿 `backup/`。
- **无空闲槽时默认直接新建对话（`allow_folder_menu` 默认 `True`，新增 `--no-new-conv`）**：
  - 有可复用空闲槽时仍优先零弹窗复用；池中无可用空闲槽时，现默认直接走新建对话流程（沿用 `fresh-dispatch` 单锁串行与退出码 `12` 自动退避重试 `1` 次）。
  - 如需恢复旧的「仅复用、不新建」行为，可传 CLI 参数 `--no-new-conv` 或设环境变量 `GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0`。
  - FCFS 排队（`--wait-slot` / MCP `wait_slot_minutes`，默认 `30` 分钟，`0` 立即失败）现在仅在「关闭了自动新建（`--no-new-conv` / `GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0`）」或「新建对话重试后仍失败（触发 `fresh_fallback=reuse`）」时触发。
  - 当前代码未设每目录总会话/并发硬上限；`MAX_IDLE_CONVS_PER_MOUNT=2` 仅限制任务结束后保留在复用池中的空闲槽数量（可用 `GEMINI_APP_RUN_MAX_IDLE_PER_MOUNT` 覆盖）。
- **任务结束与 `gc-backups` 自动清理池内空闲对话 `backup/`（含严格路径校验与在跑/预留保护）**：
  - 任务结束（`done`/`failed`/`timeout`）后不论会话是否回池，立即调用 `cleanup_conv_backup` 整删该会话的 `backup/`（保留对话本身、`workspace/` 与 `conv_pool.json` 登记，防止复用池空闲槽的 `backup/` 无限膨胀）；若会话仍在跑（`live_task` / `in_progress`）、需要注意或处于有效保留期（`_is_entry_actively_reserved`），则跳过并记入 `pending_backup_cleanups.json`。
  - `gc-backups` 与 `pending_backup_cleanups.json` 补清现对池内空闲（未在跑、未被预留）会话也清理 `backup/`（不删对话本身、不动池登记），仅跳过正在跑、已预留、需要注意及非池侧栏个人会话；超额空闲 / `gc-convs` / 被放弃会话走 `delete_conv_safely` 删侧栏成功后仍同步整删 `backup/`。
  - 所有 `backup/` 删除路径统一经过 `_is_valid_conv_backup_dir` 严格校验：只允许删除 `.../users/<user>/<conv_id>/backup` 这一层且不跟随软链，路径不符直接跳过并打印警告日志，禁止删到对话目录或更上层。
- **全自动轻量清理（`run_auto_lightweight_gc`，日常无需手动执行 `gc-convs` / `gc-backups`）**：
  - 自动挂钩于每次任务结束（正常完成 / 超时 / 派发失败 / 信号中断）、`status`、`pool-status`、派发入口（`cmd_run`），随用随清当场执行，每次触发最多处理 `10` 条（可用 `GEMINI_APP_RUN_AUTO_GC_MAX_ITEMS` 覆盖）。
  - 自动处理 5 类对象：① 侧边栏已不存在（`conv_found=false` 且 `gemini_running=true`）的幽灵池记录清除 + 孤儿 `backup/` 清理；② 超额空闲对话（每目录 >2）删对话+备份；③ 被放弃的会话删对话+备份；④ 能查到来源的旧任务孤儿对话删对话+备份；⑤ 不在池且不在侧栏（`conv_found=false`）的孤儿 `backup/`。
  - 来源不明的对话绝不自动删；`gc-convs` / `gc-backups` 保留为手动兜底。

### 新增
- **无空闲槽 FCFS 排队等待（`--wait-slot` / MCP `wait_slot_minutes`）**：
  - 在关闭自动新建或新建对话重试仍失败（触发 `fresh_fallback=reuse`）且无空闲可复用槽位时，不再立刻退出码 `13`，改为基于按目录隔离的票据队列（`slot_queue/`）按先来先服务（FCFS）排队等待槽位释放。
  - CLI 新增 `--wait-slot <分钟>` 参数（默认 `30`；环境变量 `GEMINI_APP_RUN_WAIT_SLOT_MIN` 可覆盖；`0` 表示旧行为立刻失败）；等待期间每 60 秒向 stderr 输出一行心跳（当前第几位、已等待多久），超时仍按退出码 `13` 失败并写明「等待 N 分钟无空闲槽」。
  - `mcp_server.py` 的 `dispatch` 工具 Schema 新增可选非负整数参数 `wait_slot_minutes`（默认 `30`）并透传 `--wait-slot`。
- **`--fresh` 失败自动退回复用空闲槽（`fresh_fallback=reuse`）**：
  - `--fresh` 新开对话重试后仍失败时，自动改走复用空闲槽（无空闲槽时衔接 FCFS 等槽排队），在任务状态 JSON 与 MCP 响应中记录 `fresh_fallback=reuse` 并在 stderr 写明，不再整单失败。
- **强制新开对话开关（`--fresh` / MCP `fresh`）**：
  - `gemini-app-run` 新增 `--fresh` 参数（默认关闭，向后兼容）：传入后从首次派发起即置 `force_new_conv=True`，跳过会话池旧槽预检与复用、自动新建独立 Gemini 对话，避免多任务共用同一对话串上下文。
  - `mcp_server.py` 的 `dispatch` 工具 Schema 新增可选布尔参数 `fresh`（默认 `false`），为 `true` 时透传 `--fresh` 给 `gemini-app-run`（`followup` 固定续接 `conv_id`，不暴露 `fresh`）。

### 改进
- **每目录保留空闲槽上限收敛为 `2`（`MAX_IDLE_CONVS_PER_MOUNT=2`）**：配合无总并发硬上限、缺槽默认直接新建对话与默认 `0` 秒保留期，任务结束后每挂载目录仅保留 `2` 个健康空闲槽供零弹窗快速复用，多余空闲槽随用随清释放侧边栏与 `backup/` 空间（仍可通过 `GEMINI_APP_RUN_MAX_IDLE_PER_MOUNT` 覆盖）。

### 修复
- **新开对话全程串行与自动重试**：`--fresh` 新开对话全过程（新建对话→选文件夹→切任务模式→拿 `conv_id`→入池）合并为单一 `fresh-dispatch` 排他锁避免并发抢 UI；`ax_helper.swift` 等待新 `conv_id` 窗口由 `3s` 延至 `5s`；遇到退出码 `12` 或「派发未拿到 `conv_id`」自动退避 `5~10` 秒重试 `1` 次（可通过 `GEMINI_APP_RUN_FRESH_RETRY_BACKOFF_SEC` 覆盖）。
- **防迟到写入（派发超时/缺 `conv_id` 回查恢复与 `ABANDONED` 标记）**：
  - `ax_helper.swift` 新增 `find-task-conv --task-id <id>` 子命令（按边界精确匹配 `task_id` 防前缀误中）；派发超时、未拿到 `conv_id` 或 `MAYBE_SENT` 时不再直接报失败，先按 `task_id` 以独立 20s 超时回查当前会话与侧边栏近期会话确认是否已启动；命中则回填 `conv_id` 转入正常等待 `result.md`。
  - 确认未启动才报失败，同时尝试停掉可疑会话、在任务目录写入 `.abandoned` 并将 `result.md` 末行标记为 `ABANDONED`，避免调用方重派后出现迟到写入。
- **修复自动重启误触发、跨目录 `task_id` 撞号与会话数据库备份清理**：
  - 连续 `dispatch` 超时统计忽略人为/环境变量改小超时的测试调用（`custom_timeout`），任一成功派发即清零且限定 30 分钟时效窗口（`GEMINI_APP_RUN_DISPATCH_TIMEOUT_WINDOW_SEC` 可覆盖）；存在活跃 `busy` 会话时禁止自动重启 App，改为本单退出码 `13` 供调用方重派。
  - `ax_helper.swift` 新增 `--fresh` / `--force-new` 标志跳过未登记旧会话扫描，杜绝 `--fresh` 误走 `reuse`；重试失败退回复用时优先选择 0 轮空槽并记录日志。
  - `create_task_dir` 改为加全局 `task_id.lock` 并跨全部任务记录（`tasks/` + `task_ids/`）查重，彻底杜绝两目录同秒并发 `task_id` 撞号。
  - （注：后续已由上方 `[Unreleased]` 的 `delete_conv_safely` 统一收口替代。）早期修复曾在任务结束后自动清理 `~/.gemini/tasks/users/<alias>/<conv>/backup/` 下的 `*.db` / `*.db-wal` / `*.db-shm`（不跟随软链、保留其他文件，可通过 `GEMINI_APP_RUN_CLEANUP_BACKUP_DB=0` 关闭），防止大数据库 APFS 克隆备份在库写入后占爆磁盘。
  - `status` 对已自动延时的运行中任务显示延时次数与当前上限分钟数。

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
