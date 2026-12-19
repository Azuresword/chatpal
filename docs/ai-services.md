# 选择 AI 服务

ChatPal 自己不带模型，每次分析都交给你选的 AI 服务。在设置页的「AI 服务」里有四种，选哪种取决于你手上有什么。

| 服务 | 需要什么 | 能读屏吗 |
|-|-|-|
| 本机 GPT | 电脑上装了 Codex 并用 ChatGPT 账号登录 | 能 |
| 本机 Claude | 电脑上装了 Claude Code 并登录 | 能 |
| Claude API | Anthropic 的 API Key | 能 |
| OpenAI 兼容 | 任何兼容 OpenAI 接口的服务的地址和 Key | 取决于模型 |

首次打开时 ChatPal 会自动检测：找到 Codex 就默认用「本机 GPT」，否则找 Claude Code，都没有就等你填 API Key。

## 本机 GPT

用你电脑上 Codex 的登录状态，不需要 API Key。

还没装的话，先安装 Codex 并登录：

```bash
npm install -g @openai/codex
```

```bash
codex login
```

有两点要知道：

- **它和你平时用 Codex 花的是同一份额度。** 设置页会显示本周已用的比例，你用着的时候最多每 5 分钟更新一次，超过 90% 时主界面也会提醒；换成别的 AI 服务后，这条提醒就不再显示。
- 每段新对话的第一次请求要多等约 5 秒，之后每次 1 到 2 秒。

「模型」一栏留空即可，ChatPal 会用你的账号默认可用的模型。

## 本机 Claude

用你电脑上 Claude Code 的登录状态，不需要 API Key。状态行显示未登录时，点「去登录」，或在终端里运行：

```bash
claude auth login
```

「模型」一栏默认是 `opus`。想更快可以改成 `sonnet` 或 `haiku`。

## Claude API

填入 Anthropic 的 API Key。默认模型是 `claude-opus-5-5`。「API 地址」只在你通过代理访问时才需要改。

## OpenAI 兼容

适用于 DeepSeek、通义千问、OpenAI，以及在本机运行的 Ollama。设置页有预设按钮，点一下会填好地址，你再填 Key 和模型名。

读屏需要模型能看图。只能处理文字的模型用不了读屏，但「粘贴」和手动输入照常可用。本机运行的模型不需要 Key。

## Key 存在哪

API Key 只保存在你的电脑上，路径是 `~/Library/Application Support/ChatPal/keys.json`，只有你的账号能读。它只会发给你填的那个 API 地址。
