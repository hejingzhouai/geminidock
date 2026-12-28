# 把 Gemini App 当主力或增强联网能力（本地配置指南）

> 完整英文/进阶技术说明（含 Gemini App v1.153+ `RegisterDevice code=13` 修复原理与 Task 模式边界实测）见 [docs/network-mcp.md](docs/network-mcp.md)。

---

## 一、连本地文件夹（只能读写已连目录）

- **怎么连**：打开 `/Applications/Gemini.app` → **设置 → 任务 → 关联的文件夹**，添加你的顶层工作父目录（例如 `~/projects`、`~/work`）。
  - 验证命令：`gemini-app-run resolve-mount --dir ~/projects`
- **建议**：直接连顶级父目录，下面所有子仓库都会自动命中，不用逐个项目单独连。

---

## 二、联网检索与本机 `desktop-commander` 网关

- **默认已可联网检索**：Gemini App 任务模式内置 `google:search` 与 `google:browse`，做资料查询无需额外配置。
- **本机命令与联网网关（`setup-mcp.sh`）**：
  如需在宿主机通过 LaunchAgent 常驻 `http://127.0.0.1:18765/mcp` 网关（运行在你本人的 PATH、网络与钥匙串环境），装好 Node.js 18+ 后执行：
  ```bash
  bash setup-mcp.sh
  ```
  脚本会自动完成：
  1. 在 `~/.local/share/geminidock/mcp-gateway` 安装 `supergateway` 与 `@wonderwhy-er/desktop-commander`。
  2. 生成 `0600` 权限随机 Bearer Key（`apikey`）。
  3. 写入带 **JSON Schema 清洗** 的 `dc-nohint.mjs`（保留 17 个核心终端/文件工具、压缩至 ~9.6KB，剔除 `$schema` / `additionalProperties` / `anyOf` / 空 `{}`，彻底解决 Gemini App `RegisterDevice code=13` 报错）。
  4. 生成 `run-gateway.sh` 与 stdio 桥接脚本 `dc-bridge.sh`（可用于 Gemini App 主窗口「自定义 → 关联应用 → 连接器 → 自定义 → 本地 MCP」）。
  5. 注册常驻 LaunchAgent `~/Library/LaunchAgents/com.gemini-app.mcp-gateway.plist` 并自动做 HTTP 200 握手检查。
  6. 合并写入 `~/.gemini/config/mcp_config.json`（保留你原有的其他 MCP，自动留存 `.bak` 备份）。

> **重要实测说明（Gemini App v1.153+）**：即使 17 个工具注册成功（`Device registered successfully`），部分账号当前在 Task 模式下服务端开关 `enableLocalMcpDirectTools` 仍为 `false`，导致 Task 子代理暂不自动直出第三方本地 MCP。当前最稳的分工是：由 **Antigravity / Codex 主代理** 执行 `npm install` / `git push` / `gh` / `ssh` 等宿主机联网命令，把编码、重构、本地测试与网页搜索（`google:search`）派给 **Gemini App 子代理**。

---

## 三、规则与技能文件放哪里

- **给宿主 Agent（Antigravity / Codex）用的 `gemini-app` Skill**：放在 `~/.agents/skills/gemini-app/`（运行 `bash scripts/setup-agent.sh --agent all` 会自动处理），**不要**放到 `~/.gemini/config/skills/`，避免 Gemini App 自己误读导致套娃。
- **给 Gemini App 自己用的技能**：放 `~/.gemini/config/skills/`。
- **项目规则**：在具体项目根目录放 `GEMINI.md` 或 `AGENTS.md`。

---

## 四、独立新对话与缺槽自动新建（`--fresh` / `--no-new-conv` / MCP `fresh`）

- **默认行为（`fresh=false` + `allow_folder_menu=True`）**：有可复用空闲槽时仍优先从会话复用池（`conv_pool.json`）零弹窗复用；池中无可用空闲槽时，现默认直接走新建对话流程（沿用 `fresh-dispatch` 单锁串行与退出码 `12` 自动退避重试 `1` 次）。
- **恢复「仅复用、不新建」**：如需关闭无空闲槽自动新建，可传 CLI 参数 `--no-new-conv` 或设环境变量 `GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0`。
- **按需强制新开对话**：当多个独立任务不想共享同一对话历史、避免串上下文时，可显式开启 `fresh`（从首次派发起直接新建 Gemini 对话，不挑旧槽）：
  - **CLI 用法**：
    ```bash
    gemini-app-run --dir ~/projects/my-app --brief /tmp/gemini-brief.md --fresh --timeout 20
    ```
  - **MCP 用法**：调用 `dispatch(dir=..., brief_text=..., fresh=true)`（`fresh` 为可选布尔参数，默认 `false`，保持向后兼容）。
- **全程串行 + 自动重试**：`--fresh` 及无空闲槽自动新建全过程（新建对话→选文件夹→切任务模式→拿 `conv_id`→入池）在单一 `dispatch.lock`（`fresh-dispatch`）下全程原子串行；遇到退出码 `12` 或「派发未拿到 `conv_id`」时，自动退避 `5~10` 秒重试 `1` 次（可用环境变量 `GEMINI_APP_RUN_FRESH_RETRY_BACKOFF_SEC` 覆盖）。
- **重试仍失败自动退回复用**：若新建重试后仍失败，会自动改走复用空闲槽（无空闲槽时进入下方 FCFS 排队等待），任务状态记录 `fresh_fallback=reuse` 并在 stderr 明确提示，不再整单失败。

---

## 五、高并发排队、槽位上限、`backup/` 清理与防迟到写入

- **无空闲槽 FCFS 排队等待（`--wait-slot` / MCP `wait_slot_minutes`）**：
  - 仅在「关闭了自动新建（`--no-new-conv` / `GEMINI_APP_RUN_ALLOW_FOLDER_MENU=0`）」或「新建对话重试后仍失败（触发 `fresh_fallback=reuse`）」时，才会按先来先服务（FCFS）排队等待槽位释放。
  - CLI `--wait-slot <分钟>` 默认 `30`（环境变量 `GEMINI_APP_RUN_WAIT_SLOT_MIN` 可覆盖；`0` 表示立刻退出码 `13` 失败）；等待期间每 60 秒向 stderr 打印一行心跳（含当前第几位、已等待时长）；超时以退出码 `13` 失败并写明「等待 N 分钟无空闲槽」。
  - MCP `dispatch` 可选整数参数 `wait_slot_minutes`（默认 `30`，最小 `0`）并透传给 `--wait-slot`。
- **无总会话硬上限、默认 `0` 秒保留期，`MAX_IDLE_CONVS_PER_MOUNT=2` 仅限保留的空闲槽**：
  - 当前代码未设每目录总会话/并发硬上限；空闲槽保留期 `RESERVE_SECONDS` 默认为 `0` 秒（可用 `GEMINI_APP_RUN_RESERVE_SEC` 显式覆盖），任务结束后空闲槽不再被锁定 2 小时，立即可被下一次派发复用或参与超额清理；派发选槽跳过任何同目录 `idle` 槽时均向 `stderr` 打印明确原因。
  - `MAX_IDLE_CONVS_PER_MOUNT=2`（可用 `GEMINI_APP_RUN_MAX_IDLE_PER_MOUNT` 覆盖）限制每个挂载目录在任务结束后保留在复用池中的空闲槽数量，超出部分当场自动清理。
- **`backup/` 只在会话确定不再用时清理（统一收口 `delete_conv_safely`，普通后台窗口随用随清）**：
  - 只要会话还留在 `conv_pool.json` 或侧边栏中可能被复用，任务结束（`done`/`failed`/`timeout`）后不再立即删除其 `backup/`，避免提前破坏备份状态。
  - 当超额空闲会话被自动清理（每目录保留 2 个空闲槽）、`gc-convs` 清理，或被放弃会话（换对话重派 / `fresh` 退回复用 / 首派退出码 `14`，先从池摘除并标 `abandoned`）走删对话流程时，在侧边栏删除成功（且 `conv-status` 确认非生成中、非需要注意、无存活任务占用）的那一刻同步整删 `backup/`（绝不碰 `workspace/`、不跟软链）。
  - 已移除 `HIDIdleTime` 用户活跃延后护栏，`ax_helper.swift` 在派发与删除后保持 `Gemini.app` 为普通后台窗口（不再最小化；若窗口处于已最小化或隐藏状态，则在后台恢复为普通后台窗口后静默完成删除，并立即恢复原前台非 Gemini 应用焦点）。仅当目标会话仍忙碌/需要注意、低优先级锁忙或窗口暂不可用时才写入 `pending_conv_deletes.json`，`backup/` 一并延后至后续补删成功时再清。
  - `gc-backups` 与旧待清单 `pending_backup_cleanups.json` 补删仅清理「对应会话既不在 `conv_pool.json` 里、也不在侧边栏里（`conv_found=false`）」且无存活任务占用的孤儿 `backup/`。
- **随用随清全自动轻量清理与幽灵池记录自动清除（日常无需手动跑 `gc-convs` / `gc-backups`）**：
  - 自动触发点：每次任务结束（正常完成 / 超时 / 派发失败 / 信号中断）、`status`、`pool-status`、派发入口（`cmd_run`），当场立即执行（不受用户键鼠活跃影响），每次触发最多处理 `10` 条（可用 `GEMINI_APP_RUN_AUTO_GC_MAX_ITEMS` 覆盖）。
  - 自动覆盖 5 类：① 侧边栏已不存在（`conv_found=false` 且 `gemini_running=true`）的幽灵池记录（立即从 `conv_pool.json` 清除并清理孤儿 `backup/`）；② 超额空闲对话（每目录 >2）删对话+备份；③ 被放弃的会话删对话+备份；④ 能查到来源的旧任务孤儿对话删对话+备份；⑤ 已不在池且不在侧栏的孤儿 `backup/` 删掉。
  - 来源不明的对话绝不自动删；`gc-convs` / `gc-backups` 保留为手动兜底。
- **防迟到写入（回查恢复与 `ABANDONED` 标记）**：
  - 派发超时或未拿到 `conv_id` 时不会直接报失败，而是先按 `task_id` 回查侧边栏/会话正文（`find-task-conv`）确认是否已启动；命中则回填 `conv_id` 转入正常等待 `result.md`。
  - 确认未启动才报失败，并尝试停掉可疑会话、在任务目录写入 `.abandoned` 标记且在 `result.md` 末行追加 `ABANDONED`，防止调用方重派后出现迟到写入。
