# 从源码构建和修改

这一页写给想自己编译或改 ChatPal 的人。只是使用的话不需要读。

ChatPal 是一个原生 macOS 应用，用 Swift 写成，没有第三方依赖。全部源码在 `Sources/` 下的 7 个文件里。

## 构建

需要 Xcode 命令行工具。没有的话先安装：

```bash
xcode-select --install
```

克隆仓库后，在仓库根目录运行：

```bash
./build.sh
```

生成的应用在 `build/ChatPal.app`。自己编译的应用不会被系统拦截，直接打开即可：

```bash
open build/ChatPal.app
```

`build.sh` 会优先用钥匙串里的 Apple Development 证书签名。这样重新编译后不用再授权屏幕录制。没有证书时改用临时签名，每次重新编译都要重新授权。

## 打包给别人

```bash
./package.sh
```

这个脚本编译出同时支持 Apple 芯片和 Intel 芯片的版本，打成 `dist/ChatPal-<版本号>.zip`。版本号取自 `Info.plist`。

## 源码怎么组织

| 文件 | 负责什么 |
|-|-|
| `main.swift` | 启动、浮窗和圆点的窗口行为、全局快捷键、命令行自测 |
| `Views.swift` | 界面和界面状态 |
| `LLM.swift` | 设置、提示词、模型输出的解析、Claude API 和 OpenAI 兼容接口 |
| `Codex.swift` | 通过本机 Codex 调用 GPT |
| `Screen.swift` | 截取聊天窗口，把文字粘贴进聊天输入框 |
| `Memory.swift` | 记忆的存储、更新、遗忘和整理 |
| `Feishu.swift` | 生成飞书文档和关联图，同步到飞书 |

## 一次读屏是怎么走的

1. `Screen.swift` 截取最前面那个应用的窗口。
2. `Views.swift` 把截图、已有记忆和说话风格交给 `LLM.swift`。
3. 模型按固定的分节格式返回，每一节以 `### 标题` 开头。界面边接收边解析边显示。「对话记录」一节收完时，浮窗跟踪的对话和联系人一起换成这个人的。
4. 返回结束后，`Memory.swift` 应用「记忆更新」一节里的改动。
5. 记忆保存后，`Feishu.swift` 在大约 12 秒后同步到飞书。

提示词都在 `LLM.swift` 的 `Prompts` 里。想调整输出的风格或格式，改这里。

## 不打开界面做测试

应用带一组命令行入口，用你保存的设置跑一次请求并打印结果。下面的例子里，`BIN` 指 `build/ChatPal.app/Contents/MacOS/ChatPal`。

分析一条对方的消息：

```bash
$BIN --cli read "sounds good, lmk when it's ready"
```

把草稿改写成英文，第二个参数是对方的消息，可以省略：

```bash
$BIN --cli reply "好的，我今晚发你" "any update?"
```

对一张截图跑读屏流程：

```bash
$BIN --cli image <截图文件路径>
```

截取某个应用的窗口并跑读屏流程，应用名可以省略：

```bash
$BIN --cli screen "Google Chrome"
```

检查本机 GPT 或本机 Claude 是否已登录（和设置页的状态行是同一个检查，不发请求）：

```bash
$BIN --cli login
```

查看当前的记忆：

```bash
$BIN --cli memory
```

测试时不想动真实的记忆，在任意命令后面加 `-memory.file <路径>`，记忆会读写到这个文件。

## 数据文件

| 位置 | 内容 |
|-|-|
| `~/Library/Application Support/ChatPal/memory.json` | 记忆 |
| `~/Library/Application Support/ChatPal/keys.json` | API Key |
| `defaults read local.chatpal` | 其余设置 |
