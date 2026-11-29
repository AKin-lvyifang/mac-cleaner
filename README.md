<p align="center"><img src="docs/icon.png" width="128"></p>

<h1 align="center">Mac Cleaner</h1>

<p align="center">常驻菜单栏、点一下就释放内存的 macOS 小工具。自身占用约 12 MB。</p>

---

## 为什么

电脑用久了会卡，通常不是「缓存没清」，而是一堆**已经不用、却还占着内存的进程**：关了窗口却没退出的 node / python / MCP 服务、闲置几小时的 AI Agent 会话、跑了好几天越吃越多的 Chrome 和飞书。Mac Cleaner 专门清这些，不做「清空系统缓存」这种只能好看几分钟的事。

## 用法

- **左键点图标**：立即清理，图标旁显示释放了多少（如 `−2.3 GB`）
- **右键**：查看上次清理明细 / 白名单 / 退出
- 图标变橙 / 变红：内存压力紧张 / 严重

## 清理什么

| 类别 | 规则 | 不碰 |
| --- | --- | --- |
| 残留后台进程 | 父进程已退出的 `node` `python` `npx` `uv` `bun` `deno` `claude` `codex` 等 | launchd 托管的服务、在监听端口的进程、启动不足 10 分钟的进程 |
| 闲置 AI 会话 | Claude 桌面版里 2 小时没有 CPU 活动的会话（连同其 MCP 子进程），以及派发后留在后台、2 小时没动静的 Codex | 正在工作的会话 |
| 系统后台服务 | `fileproviderd`（iCloud 文件）、`exchangesyncd`（邮件同步）、`cloudd`、`photoanalysisd` 等用久了会涨到几个 GB 的服务，真实占用 > 500 MB 就结束，系统会自动重开干净的 | 公司的管理和安全软件 |
| root 系统服务（需管理员助手） | `fseventsd`、`mds`、`audiomxd`、`coreaudiod` 真实占用 > 1 GB 时重启 | 音频服务在开会时不动 |
| Chrome | 总占用 > 2 GB 且不在前台 → 退出并带 `--restore-last-session` 重开，标签页会恢复 | 正在前台使用时；麦克风在用（开会）时 |
| 飞书 / Lark | 总占用 > 1.2 GB 且不在前台 → 退出并重开 | 同上 |

**白名单**：右键 →「白名单…」，名单里的 App 和进程任何规则都不碰。点「+」从正在运行的 App 里选，或输入进程名。飞书和微信默认在名单里。

占用按「真实占用」算（含被系统压缩的部分），所以能抓到活动监视器里看着不大、实际塞满压缩区的进程。清不掉的大户会在明细里点名，例如 `WindowServer 10 GB(注销才能放)`。

阈值写在 `MacCleaner.swift` 开头，按需修改。

### 管理员助手（可选）

`fseventsd` 这类服务以 root 运行，普通程序重启不了。装一次助手后，点清理不用再输密码：

```bash
sudo ./install-helper.sh
```

它做两件事：把 `helper.sh` 放到 `/Library/PrivilegedHelperTools/`（只有 root 能改），并在 `/etc/sudoers.d/maccleaner` 里只放行这一个程序。助手只接受写死的几个服务名，其他参数一律拒绝。卸载：`sudo ./install-helper.sh --uninstall`。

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

`./build.sh --dmg` 会另外生成安装包。先看看会清理什么、不真正动手：

```bash
"/Applications/Mac Cleaner.app/Contents/MacOS/MacCleaner" --dry-run
```

## 卸载

```bash
launchctl bootout gui/$(id -u)/io.github.maccleaner
rm ~/Library/LaunchAgents/io.github.maccleaner.plist
rm -rf "/Applications/Mac Cleaner.app"
sudo rm -f /Library/PrivilegedHelperTools/io.github.maccleaner.helper /etc/sudoers.d/maccleaner   # 装过管理员助手的话
```

## 注意

- Chrome 重启时，网页里未提交的表单内容会丢失。
- 「开会」通过「是否有程序正在录音」判断，戴耳机听歌不算。
- 只结束当前用户自己的进程，不需要管理员权限。

## License

MIT
