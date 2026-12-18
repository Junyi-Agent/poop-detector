# 💩 拉屎检测器

macOS 菜单栏工具。谁往你的 agent 配置和 shell 配置里偷偷写东西，就弹通知告诉你，并且可以一键还原。

## 使用

需要 macOS 26 或更新的系统。

```sh
./scripts/build-app.sh
cp -R "dist/拉屎检测器.app" /Applications/ && open "/Applications/拉屎检测器.app"
```

第一次启动会安静地记下现状，之后的改动才会提醒。检测器没开时发生的改动，下次启动会补报。

**想知道具体是哪个进程写的**，到「设置 → 精确归因」安装助手（需要管理员密码），再在「完全磁盘访问权限」里把
`/Library/PrivilegedHelperTools/local.poopdetector.helper` 加进去。不装也能用，但来源只能根据写入的内容推测，界面上会标「推测来源」。

## 盯哪些地方

| 类别 | 位置 |
| --- | --- |
| Hook、MCP、插件、环境变量 | 各 agent 目录的 `settings.json`、`hooks.json`、`mcp.json`、`config.toml` 等，以及 `~/.claude.json`、Claude Desktop、VS Code、Cursor |
| Skill、命令、子 agent、规则 | 各 agent 目录的 `skills/`、`commands/`、`agents/`、`rules/`、`hooks/` |
| 提示词 | `CLAUDE.md`、`AGENTS.md`、`GEMINI.md` 等 |
| Shell | `.zshrc`、`.zshenv`、`.zprofile`、`.bashrc`、`.profile`、`.gitconfig`、fish 等 |
| 开机启动 | `~/Library/LaunchAgents`、`/Library/LaunchAgents`、`/Library/LaunchDaemons` |

agent 目录按名字规则识别：`~/.xxx`、`~/.config/xxx` 以及少数嵌套位置，新冒出来的也算。规则在 `Sources/PoopCore/Targets.swift`。

「文件清单」会标出**失效**的残留：链接断了，或者 hook、MCP 要运行的程序已经不在。命令行用 `poopctl audit --dead`。

**一键清理**：在「文件清单」和「上下文」里，鼠标移到一行上会出现按钮。有开关的（插件、Codex 的 MCP）可以「停用」或「启用」，配置还留着；想彻底不要就「删除」。也可以多选后一起处理（⌫ 或右键）。删除时配置文件里只去掉那一项，Skill 文件夹和插件文件移到存放区；停用的项会标「已停用」。每次改动前都先备份，都能撤销。

JSON/TOML 按内容比较，只有 hook、MCP、插件、环境变量变了才报；改主题、换模型、刷新状态不会吵你。读取不监控。

## 界面

- **体检**（首页）：一键检查意外改动、失效配置、低频使用又白占上下文的东西，以及说明文件和 Skill 的写法。
- **菜单栏**：干净时是单色图标，有人改了配置时变成 💩 和来源数量。点开能直接保留或撤回。
- **动态**：同一个来源短时间内的改动合并成一条，说清楚谁、给哪些 agent、加了什么。
- **上下文**：每次会话带进去多少 token，哪些可以省。
- **文件清单**：现在装着的所有 hook、MCP、skill、插件，按来源归组。
- **设置**（⌘,）：开机启动、精确归因、名单、锁定。

## 体检

Agent 用得越久，配置越乱：装了不用的插件、卸载后留下的 hook、越写越长的 CLAUDE.md。体检把这些找出来，每一项都能撤销。

- **意外改动、失效配置、低频使用**：本地检查，不花 token，点进去就是对应的页面。
- **写法**：对照 Anthropic 官方指南检查你的 CLAUDE.md、AGENTS.md、记忆索引和 Skill。本地规则只查有明文依据的：Skill 的 name/description 是否合规、正文是否超过 500 行、CLAUDE.md 是否超过 200 行、`@` 引用写法、被 CLAUDE.md 遮住的 AGENTS.md、堆砌的 IMPORTANT/MUST、「拿不准就用」之类会让新模型过度触发的说法。
- **顺便让 Agent 审一遍**（可选）：开始前写明要发几个文件、约多少 token。它找矛盾、含糊、只说不要不说该做什么的指令，能直接改的给出逐字的修改。发送前去掉看起来像密钥的内容；它没有任何工具权限。
- **应用修改**：先给你看改动，原文件备份后再写；撤销时如果文件又被你改过，就不动它。这次改动不会被当成入侵。

命令行：`poopctl lint [--deep claude|codex]`

## 上下文诊断

「上下文」页列出 Claude Code 和 Codex 每次会话带进去的插件、skill、子 agent、MCP 和说明文件：占多少 token、载入几次、调用几次、上次什么时候用。
数据来自本机最近 30 天的会话日志，只取清单和调用记录，不保存对话内容。token 数按字数估算。

- **规则建议**：本地算，不联网。没把握的一律写「待评估」。
- **让 Agent 分析**：调用你自己的 `claude -p` 或 `codex exec`，用你的额度。只发送名称、说明、路径和次数；Claude 不带任何工具，Codex 在只读沙盒里运行。
- 只给卸载命令，不替你执行。

统计不到的：非延迟加载的 MCP 工具定义、Codex 的 MCP 占用、hook 和状态栏的实际用处。

命令行：`poopctl doctor [--days 30] [--ask claude|codex]`

## 处理方式

- **撤回**：只还原这一次的改动。JSON 只动相关的那个键，其余内容和注释不变。之后又被改过的地方会拒绝还原并说明。撤回错了可以撤销。移走的文件在 `~/Library/Application Support/PoopDetector/quarantine`，不会删除。
- **信任 / 拉黑**：信任后不再提醒，拉黑后自动还原。只对系统确认的来源生效。一分钟内反复写回三次就停手并提醒你。
- **锁定**：给文件加系统的不可变标记，写入直接失败。

## 已知限制

- 是写入之后马上发现再还原，不是事先拦截。事先拦截要向 Apple 申请 Endpoint Security 权限。「锁定」是例外。
- 项目目录里的 `.claude/`、`.mcp.json` 不在范围内，交给 git。
- 插件缓存目录里的文件变化不报，否则每次自动更新都会响；新装插件会报。
- 助手依赖系统自带的 `eslogger`，Apple 声明它的输出格式可能随系统更新变化。
- `~/Library/Application Support/PoopDetector` 里有配置文件的备份，可能含密钥，权限设为仅本人可读。

## 开发

```sh
./scripts/shots.sh /tmp/shots            # 截取所有页面，浅色和深色
swift test                              # 全部在临时 HOME 里跑
.build/release/poopctl audit            # 只读体检
POOP_HOME=/tmp/fake dist/拉屎检测器.app/Contents/MacOS/PoopDetector
```
