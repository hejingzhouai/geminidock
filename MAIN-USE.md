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

## 四、独立新对话隔离（`--fresh` / MCP `fresh`）

- **默认行为（`fresh=false`）**：派发任务默认从会话复用池（`conv_pool.json`）挑选空闲旧对话以实现零弹窗派发。
- **按需强制新开对话**：当多个独立任务不想共享同一对话历史、避免串上下文时，可显式开启 `fresh`（从首次派发起直接新建 Gemini 对话，不挑旧槽）：
  - **CLI 用法**：
    ```bash
    gemini-app-run --dir ~/projects/my-app --brief /tmp/gemini-brief.md --fresh --timeout 20
    ```
  - **MCP 用法**：调用 `dispatch(dir=..., brief_text=..., fresh=true)`（`fresh` 为可选布尔参数，默认 `false`，保持向后兼容）。
- **全程串行 + 自动重试**：`--fresh` 新开对话全过程（新建对话→选文件夹→切任务模式→拿 `conv_id`→入池）在单一 `dispatch.lock`（`fresh-dispatch`）下全程原子串行；遇到退出码 `12` 或「派发未拿到 `conv_id`」时，自动退避 `5~10` 秒重试 `1` 次（可用环境变量 `GEMINI_APP_RUN_FRESH_RETRY_BACKOFF_SEC` 覆盖）。
- **重试仍失败自动退回复用**：若 `--fresh` 重试后仍失败，会自动改走复用空闲槽（无空闲槽时进入下方 FCFS 排队等待），任务状态记录 `fresh_fallback=reuse` 并在 stderr 明确提示，不再整单失败。

---

## 五、高并发排队、槽位上限与防迟到写入

- **无空闲槽 FCFS 排队等待（`--wait-slot` / MCP `wait_slot_minutes`）**：
  - 无空闲可复用会话且不允许建槽时，不再立刻以退出码 `13` 失败，改为按先来先服务（FCFS）排队等待槽位释放。
  - CLI 新增 `--wait-slot <分钟>`（默认 `30`；环境变量 `GEMINI_APP_RUN_WAIT_SLOT_MIN` 可覆盖；`0` 表示旧行为立刻失败）；等待期间每 60 秒向 stderr 打印一行心跳（含当前第几位、已等待时长）；超时仍以退出码 `13` 失败并写明「等待 N 分钟无空闲槽」。
  - MCP `dispatch` 新增可选整数参数 `wait_slot_minutes`（默认 `30`，最小 `0`）并透传给 `--wait-slot`。
- **每目录空闲槽默认上限 `3 → 6`**：
  - `MAX_IDLE_CONVS_PER_MOUNT` 默认上限已由 `3` 提升至 `6`（`GEMINI_APP_RUN_MAX_IDLE_PER_MOUNT` 环境变量仍可覆盖），以适配多 Agent 并发派活场景。
- **防迟到写入（回查恢复与 `ABANDONED` 标记）**：
  - 派发超时或未拿到 `conv_id` 时不会直接报失败，而是先按 `task_id` 回查侧边栏/会话正文（`find-task-conv`）确认是否已启动；命中则回填 `conv_id` 转入正常等待 `result.md`。
  - 确认未启动才报失败，并尝试停掉可疑会话、在任务目录写入 `.abandoned` 标记且在 `result.md` 末行追加 `ABANDONED`，防止调用方重派后出现迟到写入。
