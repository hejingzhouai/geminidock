# 技术参考手册（CLI / 退出码 / MCP / 零弹窗架构）

[← 返回中文 README](../README.md) | [English README](../README.en.md)

---

## 1. CLI 子命令一览（`gemini-app-run`）

```bash
# 派发新任务（优先复用空闲槽，无空闲槽默认直接新建对话；--no-new-conv 关闭自动新建；--fresh 强制新开对话；--wait-slot 控制排队等待分钟数）
gemini-app-run --dir <项目目录> --brief <任务书.md> [--model <模型名>] [--fresh] [--no-new-conv] [--wait-slot 30] [--timeout 15] [--poll 2] [--allow-folder-menu] [--allow-open-panel]

# 在已有 Gemini App 对话中追问续做
gemini-app-run --dir <项目目录> --conv-id <conv_id> --brief <追问.md> [--model <模型名>] [--timeout 15]

# 会话复用池与目录挂载管理
gemini-app-run prepare-pool --dir <父目录> [--count 2]
gemini-app-run pool-status
gemini-app-run pool-free --dir <项目目录> [--json]
gemini-app-run resolve-mount --dir <项目目录> [--json]
gemini-app-run setup-roots [父目录 ...]
gemini-app-run connect-folder --dir <父目录>

# 状态观测、会话（gc-convs 默认保留 MAX_IDLE_CONVS_PER_MOUNT=2）与孤儿备份清理、排查
gemini-app-run status [--all]
gemini-app-run gc-convs [--keep N] [--dry-run] [--json]
gemini-app-run gc-backups [--dry-run] [--json]
gemini-app-run check
gemini-app-run dump
gemini-app-run dismiss-backup-prompt
```

### 配套脚本一览

```bash
bash install.sh [--dry-run] [--add-path] [--skip-check] [--no-compile] [--prefix <目录>]
bash scripts/setup-agent.sh --agent <antigravity|codex|claude|cursor|all> [--dry-run] [--no-agents-md]
bash scripts/doctor.sh
bash setup-mcp.sh [--port 18765] [--dry-run] [--uninstall]
bash setup-colab.sh [--agent <antigravity|codex|claude|cursor|all|none>] [--headless-only] [--upgrade] [--install-uv] [--dry-run] [--uninstall]
bash uninstall.sh [--dry-run] [--all]
```

---

## 2. 退出码对照表

| 退出码 | 含义 | 常见原因与处理 |
| :---: | :--- | :--- |
| `0` | 成功 | `result.md` 最后一条非空行为 `DONE`；stdout 末行打印 `result.md` 绝对路径 |
| `2` | 参数错误 | 缺少 `--dir` / `--brief` 或路径不存在 |
| `10` | 缺少辅助功能权限 | 在「系统设置 → 隐私与安全性 → 辅助功能」勾选宿主应用与 `gemini-ax-helper`（macOS 27.3+ 支持在「系统与 App 保护覆盖」中仅限定授权给 `Gemini.app`；升级过的应用先 `-` 删再 `+` 加） |
| `11` | Gemini.app 不可用 | 未安装 `/Applications/Gemini.app` 或无法打开主窗口 |
| `12` | 会话或任务模式异常 | 无法新建对话或切换任务模式；`--fresh` 遇此错误会自动退避 5~10 秒重试 1 次，仍失败时自动退回复用空闲槽（`fresh_fallback=reuse`） |
| `13` | 目录未连、无空闲槽或派发超时 | 遇未连接目录时先零弹窗自动执行 `connect-folder` 写入书签并在空闲时后台重载菜单，仍失败才返回 `13`；无空闲槽时 `allow_folder_menu` 默认开启（`True`）直接新建对话（无每目录总会话/并发硬上限，`MAX_IDLE_CONVS_PER_MOUNT=2` 仅限完成后保留的空闲槽），仅在关闭自动新建（`--no-new-conv` / `GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0`）或新建重试仍失败（`fresh_fallback=reuse`）时按 FCFS 排队等待 `--wait-slot`（默认 30 分钟，每 60 秒打印心跳），超时报「等待 N 分钟无空闲槽」；派发超时/缺 `conv_id` 会先按 `task_id` 回查侧边栏尝试恢复，确认未启动才退 `13` 并标记 `.abandoned` 与 `result.md` 末行 `ABANDONED` |
| `14` | 发送提示词失败 | 后台写入 `AXValue` 或点击发送按钮失败 |
| `15` | 助手编译或运行失败 | 执行 `xcode-select --install` 后重跑 `bash install.sh` |
| `16` | 对话提前停顿无 `DONE` | 先读已生成的 `result.md`，拿到 `conv_id` 后用 `--conv-id` 追问续做 |
| `17` | 等待人工确认超时 | 检查对应 Gemini App 对话是否存在未自动放行的确认卡片 |
| `18` | 追问目标会话不健康 | `EXIT_CODE_CONV_UNHEALTHY`：追问目标会话在跑、需要注意或找不到，提示改用新派 |
| `19` | 会话持续失联 | `EXIT_CODE_CONV_LOST`：对话在侧栏持续找不到超过 `CONV_LOST_THRESHOLD_SEC`（默认 `600` 秒）且任务文件无动静 |
| `124` | 总超时 | 调大 `--timeout`，或读 `result.md` 后用 `--conv-id` 续跑 |
| `130` | 中断退出 | 收到 `SIGINT` / `SIGTERM` |

---

## 3. MCP Server 说明（`mcp_server.py`）

极简 JSON-RPC 2.0 stdio MCP 服务（`protocolVersion: "2024-11-05"`，兼容 Python 3.9+，零第三方依赖）。

### 暴露工具

1. **`dispatch`**
   - 必填：`dir`（目标项目绝对路径）、`brief_text`（任务书正文）
   - 可选：`timeout` / `timeout_min`（后台总超时，分钟，默认 `15`；`timeout_min` 优先）、`model`（指定模型名称，如 `Neon` / `Hydrogen`）、`fresh`（布尔值，默认 `false`；设为 `true` 时透传 `--fresh` 强制新开对话，全程持 `dispatch.lock` 串行并在退出码 12/缺 `conv_id` 时退避重试 1 次，仍失败则自动退回复用并记 `fresh_fallback=reuse`）、`wait_slot_minutes`（可选非负整数，默认 `30`；透传 `--wait-slot`，仅在关闭自动新建（`--no-new-conv` / `GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0`）或新建重试仍失败（`fresh_fallback=reuse`）时按 FCFS 排队等待，`0` 表示不等待立刻失败）、`background`（布尔值，设为 `true` 在 2.5s 快速健康探测后直接返回 `running`）、`wait_seconds`（同步等待上限，默认 `145` 秒、上限 `165` 秒；超时不杀进程，平滑转为 `running` 避免客户端 3 分钟 RPC 超时）
   - 返回 JSON 文本：完成时 `{ "status": "done", "task_id": "...", "result_path": "...", "conv_id": "...", "result": "..." }`（触发退回复用时额外附带 `"fresh_fallback": "reuse"`）；仍在运行返回 `{ "status": "running", "pid": ..., "task_id": "...", "conv_id": "...", "result_path": "...", "log_path": "..." }`
2. **`followup`**
   - 必填：`conv_id`（已有对话 ID）、`dir`（项目绝对路径）、`text`（追问内容）
   - 可选：`timeout` / `timeout_min`、`model`、`background`、`wait_seconds`（含义同 `dispatch`；`followup` 固定续接原对话，不支持 `fresh`）
   - 返回结构同 `dispatch`
3. **`status`**
   - 可选：`all`（布尔值，默认 `false`）、`task_id`（指定任务 ID 或 PID，返回该任务结构化状态与最新 `result.md` 正文）
   - 说明：`mcp_server.py` 对 `tools/call` 采用并发工作线程分发，长时 `dispatch` / `followup` 等待期间同一 stdio 连接上的 `status` 与 `ping` 立即响应不阻塞。

---

## 4. 环境变量

| 变量名 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `GEMINIDOCK_DIR` | `~/.local/share/geminidock` | 安装根目录 |
| `GEMINI_APP_RUN_BIN` | `<脚本目录>/gemini-app-run` | 覆盖 `mcp_server.py` 调用的 CLI 路径 |
| `GEMINI_APP_RUN_STATE_DIR` | `/tmp/gemini-app-run-state` | 任务状态、派发公平锁（`dispatch.lock`）、槽位池（`conv_pool.json`）、待删会话队列（`pending_conv_deletes.json`）、旧孤儿备份待清队列（`pending_backup_cleanups.json`）与自动放行日志（`auto-approve.log`）目录 |
| `GEMINI_APP_RUN_HELPER_BIN` | `<脚本目录>/gemini-ax-helper` | 覆盖原生 Swift 助手路径（测试用） |
| `GEMINI_APP_RUN_PLIST` | `~/Library/Preferences/com.google.GeminiMacOS.plist` | 覆盖 Gemini App 配置 plist 路径（测试用） |
| `GEMINI_APP_RUN_ACCOUNT_CONFIG` | `~/Library/Application Support/com.google.GeminiMacOS/account_config` | 覆盖 Gemini App 当前账号配置文件路径（多账号解析与测试用） |
| `GEMINI_APP_RUN_USER_ALIAS` | 自动从 `account_config` 读取 | 强制指定 Gemini App 账号别名（如 `user2`、`user3`），覆盖自动检测 |
| `GEMINI_APP_DEFAULT_MODEL` | 空（沿用界面当前模型） | 派发/追问时的默认模型名（如 `Neon`）；未传 `--model` 时生效，零弹窗自动切换 |
| `GEMINI_APP_RUN_PREPARE_IDLE_WAIT_SEC` | `25` | `prepare-pool` 建槽后等待初始化回复完成并进入空闲状态的最大秒数 |
| `GEMINI_APP_RUN_ALLOW_FOLDER_MENU` | `1` | 默认开启（`allow_folder_menu=True`），无空闲槽时直接新建对话（单锁串行 + 退出码 `12` 自动退避重试 1 次）；设为 `0` 或传 `--no-new-conv` 可恢复旧的「仅复用、不新建」行为 |
| `GEMINI_APP_RUN_WAIT_SLOT_MIN` | `30` | 关闭自动新建或新建对话重试仍失败（`fresh_fallback=reuse`）时，按 FCFS 排队等待的最长分钟数（`--wait-slot` 优先；设为 `0` 恢复立刻退出 `13`） |
| `GEMINI_APP_RUN_MAX_IDLE_PER_MOUNT` | `2` | 每个挂载目录在任务结束后保留在 `conv_pool.json` 中的最大空闲槽位数，超出部分随用随清立即淘汰（当前未设每目录总会话/并发硬上限） |
| `GEMINI_APP_RUN_RESERVE_SEC` | `0` | 任务结束后空闲槽位对原调用方的保留秒数（默认 `0` 秒，避免锁死 2 小时导致新建而不复用、也不阻塞超额清理；支持显式覆盖；`pool_candidates_for_mount_detailed` 跳过任何同目录 `idle` 槽时均向 `stderr` 打印明确原因） |
| `GEMINI_APP_RUN_FRESH_RETRY_BACKOFF_SEC` | `5~10`（随机） | `--fresh` 及无空闲槽自动新建遇退出码 `12` 或未拿到 `conv_id` 时重试前的退避等待秒数 |
| `GEMINI_APP_MAX_POOL_BUSY_RETRIES` | `3` | `--wait-slot 0` 模式下显式启用时，派发遇 `pool_all_busy` 的最大重试次数 |
| `GEMINI_APP_POOL_BUSY_RETRY_WAIT_SECS` | `10` | 派发遇 `pool_all_busy` 时每次重试前的退避等待秒数（等待期间若手动关闭 Gemini.app 会立即中止） |
| `GEMINI_APP_RUN_ALLOW_OPEN_PANEL` | `0` | 设为 `1` 允许未连目录时回退系统文件选择框 |
| `GEMINI_APP_RUN_CLEANUP_BACKUP` | `1` | 设为 `0`/`false`/`no`/`off` 关闭自动整删 `backup/`（兼容旧变量 `GEMINI_APP_RUN_CLEANUP_BACKUP_DB`）。任务结束（`done`/`failed`/`timeout`）后不论会话是否回池，立即在 `conv-status` 确认非生成中、非需要注意、无存活任务占用且未处于有效保留期时整删该会话的 `backup/`（绝不碰 `workspace/`、对话目录与池登记，不跟软链；删除前严格校验 `.../users/<user>/<conv_id>/backup` 路径层级，路径不符直接跳过并打日志；若会话仍在跑或处于有效保留期则跳过并记入 `pending_backup_cleanups.json`）；`delete_conv_safely` 删会话成功后同样同步整删 `backup/`；`gc-backups` 与 `pending_backup_cleanups.json` 补清同时清理孤儿 `backup/` 与池内空闲（未在跑、未处于有效保留期）会话的 `backup/`，只跳过正在跑、已预留、需要注意及非池侧栏会话 |
| `GEMINI_APP_RUN_AUTO_GC_MAX_ITEMS` | `10` | 随用随清全自动轻量清理（挂钩于任务结束 / `status` / `pool-status` / 派发入口，在普通后台窗口下当场静默执行）每次触发最多处理条数；依次自动处理 ① 侧边栏已不存在（`conv_found=false` 且 `gemini_running=true`）的幽灵池记录清除 + 孤儿 `backup/` 清理、② 超额空闲对话（每目录 >2）对话+备份、③ 被放弃会话对话+备份、④ 有明确任务记录来源的旧任务孤儿对话+备份、⑤ 不在池且不在侧栏的孤儿 `backup/`；绝不自动删来源不明对话，`gc-convs` / `gc-backups` 仅作手动兜底 |
| `GEMINI_APP_RUN_AUTO_DELETE_CONVS` | `1` | 控制任务结束与待删队列是否自动删除超额空闲、被放弃及孤儿对话（设为 `0`/`false`/`no`/`off` 关闭） |
| `GEMINI_APP_RUN_AUTO_GC_SKIP_TTL_SEC` | `600` | 自动清理扫描 `backup/` 时，对仍在侧栏的个人/非池对话跳过复查的冷却秒数 |
| `GEMINI_APP_RUN_AUTO_GC_POOL_ALIVE_TTL_SEC` | `60` | `status` / `pool-status` 幽灵池记录审计时，已确认存活池条目的缓存秒数 |
| `GEMINI_APP_RUN_AUTO_GC_FRESH_GRACE_SEC` | `120` | 保护新建或派发中、尚未写入池的非终态任务对话免被误判为孤儿/超额清理的宽限秒数 |
| `GEMINI_APP_RUN_TASKS_BASE_DIR` | `~/.gemini/tasks` | 覆盖自动清理与 `gc-backups` 扫描 `users/<alias>/<conv>/backup/` 的根目录 |
| `GEMINI_APP_RUN_WAIT_SLOT_HEARTBEAT_SEC` | `60` | FCFS 槽位排队等待期间向 `stderr` 打印心跳日志的间隔秒数（下限 `0.05`） |
| `GEMINI_APP_RUN_WAIT_SLOT_POLL_SEC` | `2` | FCFS 槽位排队等待期间的轮询间隔秒数（下限 `0.05`） |
| `GEMINI_APP_RUN_HELPER_TIMEOUT_SEC` | `150` | 调用 `gemini-ax-helper`（`conv-status` 除外）的单次超时秒数（下限 `0.2`） |
| `GEMINI_APP_RUN_CONV_STATUS_TIMEOUT_SEC` | `60` | 调用 `gemini-ax-helper conv-status` 的专用超时秒数（下限 `0.2`） |
| `GEMINI_APP_RUN_DISPATCH_TIMEOUT_SEC` | `480` | 派发阶段整体超时秒数（下限 `0.2`），超时后释放锁并退出 `13` |
| `GEMINI_APP_RUN_CONNECT_RELOAD` | `1` | `connect-folder` 新写入书签且 Gemini.app 空闲无草稿时是否自动后台重载菜单（有在跑任务绝不重启；设为 `0` 关闭） |
| `GEMINI_APP_DC_PORT` | `18765` | 可选 `desktop-commander` HTTP 网关监听端口 |
| `GEMINIDOCK_COLAB_CLI_BIN` | `~/.local/share/geminidock/colab-mcp/.cli-venv/bin/colab` | 覆盖 `colab_mcp_bridge.py` 调用的官方无头 `google-colab-cli` 路径 |
| `GEMINIDOCK_COLAB_AUTH` | `oauth2` | 无头 `google-colab-cli` 鉴权方式（`oauth2` 钥匙串默认，或 `adc`） |
| `GEMINIDOCK_COLAB_MCP_BIN` | `~/.local/share/geminidock/colab-mcp/.venv/bin/colab-mcp` | 覆盖 `colab_mcp_bridge.py` 启动的浏览器版 `colab-mcp` 路径 |
| `GEMINIDOCK_COLAB_STARTUP_TIMEOUT_SEC` | `20` | `colab_mcp_bridge.py` 等待上游 `colab-mcp` 初始化握手的最大秒数 |

---

## 5. 零弹窗纯后台架构原理

### 为什么直接点「文件夹」会抢焦点？

每次新建对话点击文件夹按钮都会触发 `ConnectedFolderNSMenu`（`NSMenu.popUpMenuPositioningItem:atLocation:inView:`）：
- 主窗口在后台时，`NSMenu.popUp` 会执行 `orderFront` 直接把 Gemini 窗口顶到屏幕最顶层盖住用户正在看的窗口；
- 即使隐藏（`⌘H`）或最小化，菜单浮层（`layer=101`）仍会短暂弹出，内嵌搜索框会抢走键盘焦点。

### `GeminiDock` 如何实现 0 浮窗、0 升层、0 抢焦点？

- **零弹窗会话复用池（`conv_pool.json`，默认 `0` 秒保留期）**：默认派发全程仅做侧边栏 `AXPress` 切换 → `AXValue` 写入提示词 → `AXPress(send_button)`；`RESERVE_SECONDS` 默认 `0` 秒使任务结束后的空闲槽可立即被复用，代码中禁止对 `Gemini.app` 执行抢焦点的 `AXRaise` / `NSApp.activate` 与不带 `-g` 的 `open`。
- **普通后台窗口驻留与随用随清静默删除**：`ax_helper.swift` 在派发与删除会话后保持 `Gemini.app` 为普通后台窗口（不再执行 `minimize_gemini` 将窗口最小化）；执行侧边栏删除时若检测到 `Gemini.app` 已被最小化或隐藏，会在后台将其恢复为普通后台窗口后静默完成删除，并立即通过 `restorePreviousNonGeminiApp` 将焦点恢复给原前台非 Gemini 应用，无需 `HIDIdleTime` 空闲等待即可做到随用随清且不打断用户当前操作。
- **四重防串话护栏**：
  1. `fcntl.flock`（`dispatch.lock`）下原子租用 `conv_id` 并绑定存活进程 PID，进程退出自动回收；
  2. 实时检查侧边栏「进行中 / 需要注意」状态与正文 `stop_button`；
  3. 跳过侧边栏 `AXOutline` 检查正文精确 `mount_dir` 路径与自动化特征，防止混淆同名目录（如 `~/work` 与 `~/Projects/work`）并杜绝误用用户私聊；
  4. 每次派发独立生成 `<项目>/.gemini-task/<task_id>/` 目录，并在开场词附带「独立新任务：忽略本对话此前所有历史消息」隔离声明。
