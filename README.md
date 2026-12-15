<p align="center"><img src="docs/icon.png" width="128"></p>

<h1 align="center">Mac Cleaner</h1>

<p align="center">常驻菜单栏的 macOS 内存清理工具 · 1.3.0</p>

## 用法

1. **左键点菜单栏图标**打开面板：顶部是整机内存占用，下面按「可清理」「受保护」「系统关键」分组列出进程，每行有占用、占整机比例和一句原因，点箭头看结束后会怎样。
2. 勾选要结束的项，点「结束 N 项」。面板逐项显示进度，结束后显示可用内存变化。清理中关掉面板不会中断，再打开继续看进度。
3. 自动清理开关和白名单都在面板底部。白名单里可以从正在运行的应用里选，或直接输入进程名、应用名或服务种类。
4. **右键**点图标只有「退出」。
5. 图标变橙表示内存紧张，变红表示严重。自动清理后图标旁显示 4 秒可用内存变化，这 4 秒内点开面板看到的是这次的结果。

## 清理什么

| 对象 | 手动清理 | 自动清理 |
| --- | --- | --- |
| 已确认废弃的开发服务器 | 运行超过 1 小时，原工作目录已删除，无 TCP 连接且没有子进程时结束 | 另需连续观测闲置满 10 分钟 |
| 疑似闲置的开发服务器 | 运行超过 1 小时，工作目录仍在，菜单栏工具连续观察满 1 小时，整棵进程树 CPU 基本不增长、磁盘读写计数不变且无连接时结束 | 只展示 |
| 不监听端口的孤儿进程 | 运行超过 10 分钟且没有连接、子进程等保护条件时结束 | 要求运行超过 1 小时，且连续观测整棵进程树闲置满 1 小时 |
| 独立的闲置 AI 会话 | 只按独立会话规则处理 Claude 桌面版和后台 Codex。整棵待结束的进程树连续 2 小时没有 CPU 和磁盘读写活动，且父进程链完整，才会结束 | 不处理 |
| 系统后台服务 | 文件同步、邮件、照片分析等指定用户服务超过 512 MB 时处理。超过 1 GB 的 root 服务（如 `fseventsd`、`mds`）只在明细中列出 | 不处理 |
| Chrome | 只展示整棵进程树的占用，不退出、不重启 | 不处理 |

开发服务器和孤儿进程限当前用户的指定运行程序，例如 node、Python、bun、deno。Claude 和 Codex 即使脱离父进程也不走这两条规则。父进程仍在、有子进程、系统托管、属于系统会话、会话归属不明、仍连接终端或有活动连接时都会保护。手动清理可能结束很久没有访问的本地预览服务。需要长期保留时可将对应进程名加入白名单。

### 不碰什么

- VibeBoss 整棵进程树，包括 Agent、MCP、渲染进程和资源监控。
- 飞书、独立的飞书服务及其 MCP。飞书和微信默认在白名单，飞书还有独立保护规则。
- 公司管理和安全软件、WindowServer、白名单中的 App 和进程及其子进程。
- 已观察到属于受保护宿主的子进程，按 PID 和启动时间记住归属。即使当时读不到路径、后来父进程退出，也会继续保护，直到 Mac Cleaner 重启。
- 不清磁盘缓存。查询超时、端口记录不完整、端口状态与内核不符或系统托管查询失败，整轮保护。发送结束信号前再核对身份、子进程和活动计数。最后一次复查期间，整棵树有任何 CPU 或磁盘读写增长，都会跳过并重新计时。

在面板底部点「白名单」→「添加白名单」，选择正在运行的 App，或输入进程名、应用名或服务种类。手输名称去掉首尾空白后至少两个字符，不能含 `/`。名称忽略大小写，完整匹配其中任意一种就会保护。输入 `Vite` 只保护识别出的 Vite 服务，输入 `NODE` 也会保护运行在 node 上的 Vite 服务。

### 自动清理

默认开启。日常采样复用系统提供的进程信息，不启动外部查询命令，没有额外常驻服务。清理和预览时再运行 `lsof`、`launchctl` 和 `top`。

每 30 秒查看系统内存压力，首次发现紧张或严重后持续满 60 秒才触发，两次自动清理至少间隔 10 分钟。压力恢复后重新计时。刚启动或命令行预览没有连续观测记录，自动档不会选中任何进程。观测期间有连接、子树变化、磁盘读写计数增长、CPU 超标或采样中断就重新计时。开发服务每 30 秒 CPU 合计需低于 100 毫秒，其他残留要求 CPU 不增长。自动档只请求进程正常退出，不强制结束，不重启 App 或系统服务。手动档在身份与条件复核通过后可强制结束没有响应的目标。等待退出期间只要进程树有 CPU 或磁盘读写活动，即使随后又静止，也会放弃强制结束，重新累计闲置时间。

明细中的单项数字是清理前的占用估计，包含被压缩的部分。总数显示清理前后系统可用内存的实测变化，按空闲页与非活跃页估算。其他程序也在使用内存，所以有时变化为零或负数。

### Chrome

从 1.3.0 起，手动清理、自动清理和命令行都不会重启 Chrome。清单把 Chrome 和它的辅助进程列为受保护项，加入白名单后优先按白名单显示。

菜单栏 App 只在启动时检查一次「内存节省程序」。确认没有 Chrome 主进程或辅助进程后，才会读取设置，必要时把节省程度调为最大。不会改变功能开关。如果 Chrome 正在运行，或无法确认进程状态，本次就跳过。之后退出 Chrome 不会触发检查，等下次 Mac Cleaner 启动时再检查。

面板显示本次启动时确认的节省状态。无法确认时只显示占用。启动后在 Chrome 中修改设置，面板不会实时更新。

改动前在 Chrome 用户目录中保存一份原样备份 `Local State.maccleaner-*.bak`。只改原文件中代表节省程度的一个数字，其他内容逐字节保留。已经是最大档、配置损坏、目标字段缺失或格式异常、备份失败时不写。最终替换前再次检查 Chrome 是否退出和文件内容，有变化就放弃。不会修改企业策略。

## 安装

**下载安装包**：到 [Releases](https://github.com/AKin-lvyifang/mac-cleaner/releases/latest) 下载 `MacCleaner-x.y.z.dmg`，打开后把 Mac Cleaner 拖进「应用程序」，再从「应用程序」里打开它。Apple 芯片和 Intel 都能用，需要 macOS 13+。

第一次打开时系统会拦住（这个 App 没有花钱做 Apple 的开发者认证）。到「系统设置 → 隐私与安全性」最下面点「仍要打开」，或者在终端运行：

```bash
xattr -dr com.apple.quarantine "/Applications/Mac Cleaner.app"
```

打开后它会自己登记开机自启。

1.1.0 装过管理员助手的用户，可在新版源码目录运行 `sudo ./uninstall-helper.sh` 卸载旧助手。

**从源码编译**（需要 Xcode Command Line Tools：`xcode-select --install`）：

```bash
git clone https://github.com/AKin-lvyifang/mac-cleaner.git
cd mac-cleaner
./build.sh
```

`./build.sh --dmg` 会另外生成安装包。构建脚本同时会替换并重启已安装的 App。只想验证编译时可运行 `mkdir -p build && swiftc -O -target "$(uname -m)-apple-macos13.0" MacCleaner.swift Panel.swift -o build/MacCleaner-qa`，直接编译的程序会从仓库的 `assets/` 读面板图标。面板图标的来源和许可见 `assets/THIRD-PARTY-NOTICES.md`。

## 命令行

先在终端运行 `MC="/Applications/Mac Cleaner.app/Contents/MacOS/MacCleaner"`。

| 命令 | 行为 |
| --- | --- |
| `"$MC" --dry-run` | 只读预览，列出待清理项和受保护原因 |
| `"$MC" --dry-run --json` | 只输出 JSON 清单，单独使用 `--json` 也只预览 |
| `"$MC" --clean` | **真实执行手动清理**，按新生成清单的默认选择执行，不再重启后台 Chrome，也不改 Chrome 配置 |
| `"$MC" --clean --json` | **真实执行**，输出清单、逐项结果和可用内存变化 |

命令行所有模式都不会读写 Chrome 配置。每次独立启动，无法使用菜单栏进程的连续观测记录。工作目录仍在的开发服务器会标明「观测不足」。若同时指定预览和执行，优先预览。

清单的 `schemaVersion` 仍为 1。每项的 `serviceKind` 为 `node`、`vite`、`python` 之一，未识别或不适用时为 `null`。新增 `memory.totalBytes`（整机物理内存）和 `memory.availableBytes`（可用内存，读不到时为 `null`），单位都是字节。`targets` 包含 PID 和启动时间 `startedAt`（Unix 微秒），`defaultSelected` 表示手动清理默认执行，`autoEligible` 表示允许自动清理。`footprintBytes` 为原占用字节数。

执行报告中的 `plan` 是清理前的清单。`results` 逐项记录 `terminated`、`skipped` 或 `failed`。报告顶层的 `memory` 和 `pressureLevel` 是执行后重读的内存和压力档位。`availableDeltaBytes` 是清理前后可用内存的实测变化，可能为负，无法测量时省略。

## 卸载

```bash
launchctl bootout gui/$(id -u)/io.github.maccleaner
rm ~/Library/LaunchAgents/io.github.maccleaner.plist
rm -rf "/Applications/Mac Cleaner.app"
```

## License

MIT
