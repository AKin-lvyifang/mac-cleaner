<p align="center"><img src="docs/icon.png" width="128"></p>

<h1 align="center">Mac Cleaner</h1>

<p align="center">常驻菜单栏的 macOS 内存清理工具 · 1.2.0</p>

## 用法

1. **左键点菜单栏图标**立即手动清理，随后弹出明细。后台 Chrome 达到 2 GB 时可能重启，请先保存网页内容。
2. **右键点图标**查看上次结果、调整白名单、开关自动清理或安装管理员助手。
3. 图标变橙表示内存紧张，变红表示严重。自动清理后短暂显示可用内存变化，不弹菜单。压力仍高时若显示 Chrome 占用，点提示可打开重启菜单。

## 清理什么

| 对象 | 手动清理 | 自动清理 |
| --- | --- | --- |
| 已确认废弃的开发服务器 | 运行超过 1 小时，原工作目录已删除，整棵进程树无 TCP 连接和未知子进程时结束 | 另需连续观测闲置满 10 分钟 |
| 疑似闲置的开发服务器 | 运行超过 1 小时，工作目录仍在，菜单栏工具连续观察满 1 小时，整棵进程树 CPU 基本不增长、磁盘读写计数不变且无连接时结束 | 只展示 |
| 不监听端口的孤儿进程 | 运行超过 10 分钟且没有连接、未知子进程等保护条件时结束 | 要求运行超过 1 小时，且连续观测整棵进程树闲置满 1 小时 |
| 独立的闲置 AI 会话 | 只按独立会话规则处理 Claude 桌面版和后台 Codex。整棵待结束的进程树连续 2 小时没有 CPU 和磁盘读写活动，且父进程链完整，才会结束 | 不处理 |
| 系统后台服务 | 文件同步、邮件、照片分析等指定用户服务超过 512 MB，或指定系统服务超过 1 GB 时处理。音频服务仅在麦克风空闲时重启 | 不处理 |
| Chrome | 达到 2 GB 且在后台时正常退出并带 `--restore-last-session` 重开。在前台时只显示可点的「重启 Chrome（约 X GB）」 | 不重启 |

开发服务器和孤儿进程限当前用户的指定运行程序，例如 node、Python、bun、deno。Claude 和 Codex 即使脱离父进程也不走这两条规则。父进程仍在、由系统托管、仍连接终端、身份不清或有活动连接的进程会受保护。手动清理可能结束很久没有访问的本地预览服务。需要长期保留时可将对应进程名加入白名单。

### 不碰什么

- VibeBoss 整棵进程树，包括 Agent、MCP、渲染进程和资源监控。
- 飞书、独立的飞书服务及其 MCP。飞书和微信默认在白名单，飞书还有独立保护规则。
- 公司管理和安全软件、WindowServer、白名单中的 App 和进程及其子进程。
- 已观察到属于受保护宿主的子进程，父进程退出后仍保留保护，直到 Mac Cleaner 重启。
- 不清磁盘缓存。查询超时、端口记录不完整、端口状态与内核不符或系统托管查询失败，整轮保护。发送信号前再次核对身份和子进程。

通过右键菜单的「白名单…」点「+」，选择正在运行的 App 或输入进程名。按进程名添加会保护所有同名进程。

### 自动清理

默认开启。平时只读系统提供的进程信息，不启动外部查询命令，没有额外常驻服务。清理和预览时再运行 `lsof`、`launchctl` 和 `top`。

每 30 秒查看系统内存压力，首次发现紧张或严重后持续满 60 秒才触发，两次自动清理至少间隔 10 分钟。压力恢复后重新计时。刚启动或命令行预览没有连续观测记录，自动档不会选中任何进程。观测期间有连接、子树变化、磁盘读写计数增长、CPU 超标或采样中断就重新计时。开发服务每 30 秒 CPU 合计需低于 100 毫秒，其他残留要求 CPU 不增长。自动档只请求进程正常退出，不强制结束，不重启 App 或系统服务。手动档在身份与条件复核通过后可强制结束没有响应的目标。

明细中的单项数字是清理前的占用估计，包含被压缩的部分。总数显示清理前后系统可用内存的实测变化，按空闲页与非活跃页估算。其他程序也在使用内存，所以有时变化为零或负数。

### Chrome

重启只在手动操作中发生，麦克风占用不再阻止重启。**网页会议、下载、未提交表单和无痕窗口可能被打断或丢失。** 普通标签由 Chrome 自己恢复，部分后台标签可能自动加载。

Chrome 进程树不完整时跳过重启。仅在本工具重启 Chrome 且确认主进程和相关辅助进程均已退出时，将「内存节省程序」的节省程度调为最大，保留原来的功能开关。改动前在 Chrome 用户目录中保存一份 `Local State.maccleaner-*.bak`。已经是最大档、配置损坏、备份失败或浏览器还在运行时跳过修改。不会修改企业策略。

### 管理员助手（可选）

只能在手动清理中处理指定系统服务。旧版助手无法核实目标身份，明细会提示「管理员助手需要更新」。此时会跳过相关服务，从右键菜单点「更新管理员助手…」可更新。未安装时显示「安装管理员助手…」。

新版助手只接受一个明确的 PID。发送正常退出请求前，助手会重新核对系统目录、固定服务名单、启动时间和用户。安装时将入口脚本和专用程序放到只有 root 能改的目录，sudo 只放行入口脚本。

如果从源码单独安装助手，先用普通账户编译专用程序，再安装。

```bash
mkdir -p build
swiftc -D PID_HELPER -O MacCleaner.swift -o build/MacCleanerHelper
sudo ./install-helper.sh
```

卸载助手可运行 `sudo ./install-helper.sh --uninstall`。

## 安装

**下载安装包**：到 [Releases](https://github.com/AKin-lvyifang/mac-cleaner/releases/latest) 下载 `MacCleaner-x.y.z.dmg`，打开后把 Mac Cleaner 拖进「应用程序」，再从「应用程序」里打开它。Apple 芯片和 Intel 都能用，需要 macOS 13+。

第一次打开时系统会拦住（这个 App 没有花钱做 Apple 的开发者认证）。到「系统设置 → 隐私与安全性」最下面点「仍要打开」，或者在终端运行：

```bash
xattr -dr com.apple.quarantine "/Applications/Mac Cleaner.app"
```

打开后它会自己登记开机自启。右键菜单里的「安装管理员助手…」会弹出系统的密码框，装好后才能重启 `fseventsd` 这类 root 服务。

**从源码编译**（需要 Xcode Command Line Tools：`xcode-select --install`）：

```bash
git clone https://github.com/AKin-lvyifang/mac-cleaner.git
cd mac-cleaner
./build.sh
```

`./build.sh --dmg` 会另外生成安装包。构建脚本同时会替换并重启已安装的 App。只想验证编译时可运行 `mkdir -p build && swiftc -O MacCleaner.swift -o build/MacCleaner-dev`。

## 命令行

先在终端运行 `MC="/Applications/Mac Cleaner.app/Contents/MacOS/MacCleaner"`。

| 命令 | 行为 |
| --- | --- |
| `"$MC" --dry-run` | 只读预览，列出待清理项和受保护原因 |
| `"$MC" --dry-run --json` | 只输出 JSON 清单，单独使用 `--json` 也只预览 |
| `"$MC" --clean` | **真实执行手动清理**，可能重启后台 Chrome |
| `"$MC" --clean --json` | **真实执行**，输出清单、逐项结果和可用内存变化 |

命令行每次独立启动，无法使用菜单栏进程的连续观测记录。工作目录仍在的开发服务器会标明「观测不足」。若同时指定预览和执行，优先预览。

清单版本为 1。`targets` 包含 PID 和启动时间 `startedAt`（Unix 微秒），`defaultSelected` 表示手动清理默认执行，`autoEligible` 表示允许自动清理。`footprintBytes` 为原占用字节数。执行结果包括 `terminated`、`restarted`、`skipped`、`failed`，`availableDeltaBytes` 是系统可用内存变化。

## 卸载

```bash
launchctl bootout gui/$(id -u)/io.github.maccleaner
rm ~/Library/LaunchAgents/io.github.maccleaner.plist
rm -rf "/Applications/Mac Cleaner.app"
sudo rm -f /Library/PrivilegedHelperTools/io.github.maccleaner.helper /Library/PrivilegedHelperTools/io.github.maccleaner.helper-pid /etc/sudoers.d/maccleaner   # 装过管理员助手的话
```

## License

MIT
