# Optional Antigravity Offload Hook Example

`guard_offload_heavy.py` 是一个**可选示例脚本**（不会随 `install.sh` 自动安装），用于在 Antigravity 主会话中自动提示并拦截大段写入（>15 行）、大文件整篇读取（>200 行）、二进制 Office/PDF 直读以及单轮高频多文件编辑，引导改为通过 `gemini-app-run run` 派给本机 `Gemini.app` 执行。

## 环境变量

| 变量名 | 默认值 | 说明 |
| --- | --- | --- |
| `GEMINI_APP_OFFLOAD_GUARD` | `1` | 设为 `0` / `false` / `off` / `no` 可完全关闭本 hook |
| `GEMINI_APP_OFFLOAD_DIRS` | 空 | 逗号分隔的目录列表（如 `~/Documents/Projects,~/Documents/Courses`）。命中时会在 `PreInvocation` 自动注入分流提示；留空时仅根据用户消息中的工作动词触发 |
| `GEMINI_APP_PRIVATE_DIRS` | 空 | 逗号分隔的隐私目录名列表，命中时跳过提示与拦截（内置始终跳过 `.ssh`、`.gnupg`、`.aws`） |

当本机未运行 `Gemini.app`，或用户消息中包含“直接自己改”“别转派”“edit directly”等关键词时，hook 会自动放行。

## 配置方式（`hooks.json`）

将脚本复制到本地路径（例如 `~/.gemini/hooks/guard_offload_heavy.py` 并 `chmod +x`），再按需添加到 Antigravity 的 `hooks.json`。注意 **`PreInvocation` 是扁平列表**，而 **`PreToolUse` 按 `matcher` 分组**：

```json
{
  "hooks": {
    "PreInvocation": [
      {
        "type": "command",
        "command": "python3 ~/.gemini/hooks/guard_offload_heavy.py"
      }
    ],
    "PreToolUse": [
      {
        "matcher": "write_to_file|replace_file_content|multi_replace_file_content|view_file|write_file|edit_file|read_file",
        "hooks": [
          {
            "type": "command",
            "command": "python3 ~/.gemini/hooks/guard_offload_heavy.py"
          }
        ]
      }
    ]
  }
}
```
