# 💩 拉屎检测器

> 别再往我的 agent 目录里拉屎了！！！！！

Agent 的清理管家。谁往你的 agent 和 shell 配置里偷偷写东西，它告诉你并能一键还原；用久了堆起来的插件、Skill、MCP，它帮你找出来清掉。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/checkup-dark.png">
  <img alt="体检页" src="docs/screenshots/checkup-light.png" width="800">
</picture>

## 安装

需要 macOS 26 或更新的系统，Apple 芯片。从 [Releases](https://github.com/Junyi-Agent/poop-detector/releases) 下载，解压后拖进「应用程序」。没有做苹果公证，第一次打开请右键选「打开」。

自己构建：`./scripts/build-app.sh`

## 已知限制

- 是写入之后马上发现再还原，不是事先拦截。事先拦截要向 Apple 申请 Endpoint Security 权限。「锁定」是例外。
- 项目目录里的 `.claude/`、`.mcp.json` 不在范围内，交给 git。
- 插件缓存目录里的文件变化不报，否则每次自动更新都会响；新装插件会报。
- 助手依赖系统自带的 `eslogger`，Apple 声明它的输出格式可能随系统更新变化。
- `~/Library/Application Support/PoopDetector` 里有配置文件的备份，可能含密钥，权限设为仅本人可读。
