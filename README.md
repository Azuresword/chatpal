# ChatPal

ChatPal 是一个 macOS 桌面浮窗，帮母语是中文的人用英文聊天。它读你屏幕上的聊天窗口，告诉你对方在说什么，并提前写好你接下来可能想说的话。

![读完对方的消息后，浮窗给出语境、译文、解读和预测的回复](docs/assets/panel.jpg)

- **读懂对方**：译文、俚语解释、口语还是正式语境。
- **替你想好怎么回**：三句预测的回复，点一下填进聊天输入框，由你检查后发送。
- **记住每个人**：对方是谁、聊过什么、约定了什么，下次接着说。
- **学你的说话方式**：替你写的话听起来像你本人。

平时它只是屏幕上的一个小圆点，用的时候才展开。

## 快速开始

1. 在[发布页面](https://github.com/Azuresword/chatpal/releases/latest)下载 `ChatPal-<版本号>.zip`，解压后拖进「应用程序」。
2. 第一次打开会被系统拦住。到「系统设置 → 隐私与安全性」点「仍要打开」。
3. 在设置里选一个 AI 服务。电脑上有已登录 ChatGPT 的 Codex 或已登录的 Claude Code 时，不需要 API Key。
4. 把光标放在聊天软件的输入框里，按 `⌃⌥R`。

需要 macOS 14 或更高版本，Apple 芯片和 Intel 芯片都支持。

## 文档

在线阅读：<https://heygo.gitbook.io/chatpal>

文档的源文件在 [`docs/`](docs/README.md) 目录，推送到 `main` 后在线版会自动更新。

| 想做什么 | 看哪一页 |
|-|-|
| 装起来 | [安装和首次设置](docs/install.md) |
| 选 AI 服务 | [选择 AI 服务](docs/ai-services.md) |
| 学会用 | [日常使用](docs/usage.md) |
| 了解它记了什么 | [记忆是怎么工作的](docs/memory.md) |
| 知道数据去了哪 | [数据去了哪里](docs/privacy.md) |
| 自己编译或修改 | [从源码构建和修改](docs/development.md) |

## 从源码构建

需要 Xcode 命令行工具。

```bash
./build.sh
```

```bash
open build/ChatPal.app
```
