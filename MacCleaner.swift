// Mac Cleaner — 菜单栏一键清理：残留进程、闲置 AI 会话、后台 Chrome/飞书重启
// 左键点图标 = 清理；右键 = 查看结果 / 退出
// 命令行：MacCleaner --dry-run（只列出会清理什么，不动手）| --clean（直接清理）

import AppKit
import CoreAudio
import Darwin

// MARK: - 规则参数

let orphanNames: Set<String> = ["node", "python", "python3", "Python", "npx", "npm", "uv", "uvx",
                                "bun", "deno", "tsx", "claude", "codex"]
let orphanMinAge = TimeInterval(ProcessInfo.processInfo.environment["MC_ORPHAN_MIN_AGE"] ?? "") ?? 600  // 孤儿进程至少存在 10 分钟才清
let idleSessionAfter: TimeInterval = 2 * 3600     // AI 会话 2 小时没动静算闲置
let sampleInterval: TimeInterval = 10 * 60
let GB: UInt64 = 1 << 30

// 系统后台服务：用久了会越涨越大，结束后系统会自动重开一个干净的
let userServices: Set<String> = ["fileproviderd", "exchangesyncd", "cloudd", "bird", "photoanalysisd", "mediaanalysisd",
                                 "photolibraryd", "suggestd", "corespotlightd", "chronod", "NotificationCenter"]
let userServiceLimit = GB / 2
// 以 root 运行的系统服务：要靠管理员助手重启（install-helper.sh 安装，名单在助手里写死）
let rootServices: Set<String> = ["fseventsd", "audiomxd", "coreaudiod", "mds", "mds_stores"]
let audioServices: Set<String> = ["audiomxd", "coreaudiod"]   // 开会时不动
let rootServiceLimit = GB
let helperPath = "/Library/PrivilegedHelperTools/io.github.maccleaner.helper"
let reportLimit = GB                                          // 清不掉的大户超过这个数就在明细里点名

struct AppRule { let name: String; let bundleID: String; let limit: UInt64; let args: [String] }
let appRules = [
    AppRule(name: "Chrome", bundleID: "com.google.Chrome", limit: GB * 2, args: ["--restore-last-session"]),
    AppRule(name: "飞书", bundleID: "com.electron.lark", limit: GB * 12 / 10, args: []),
]

// MARK: - 白名单（设置窗口里可改；名单里的 App 和进程任何规则都不碰）

enum Whitelist {
    static let key = "whitelist"
    static let defaults = [["name": "飞书", "match": "com.electron.lark"], ["name": "飞书（新版）", "match": "com.bytedance.macos.feishu"], ["name": "微信", "match": "com.tencent.xinWeChat"]]
    static var items: [[String: String]] {
        get { UserDefaults.standard.array(forKey: key) as? [[String: String]] ?? defaults }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
    static func hasProc(_ p: Proc) -> Bool { items.contains { p.name == $0["match"] || p.path.contains($0["match"] ?? "\u{0}") } }
    static func hasApp(bundleID: String, path: String) -> Bool {
        items.contains { $0["match"] == bundleID || (path + "/").contains($0["match"] ?? "\u{0}") }
    }
}

// MARK: - 进程信息

struct Proc { let pid: pid_t, ppid: pid_t, uid: uid_t, start: Date, path: String; var footprint: UInt64; let cpu: UInt64, tty: Bool
    var name: String { (path as NSString).lastPathComponent }
}

/// 别的用户（root 等）的进程读不到占用，借系统的 top 补上；top 的 MEM 含被压缩的部分
func topFootprints() -> [pid_t: UInt64] {
    var out: [pid_t: UInt64] = [:]
    for line in shell("/usr/bin/top", ["-l", "1", "-stats", "pid,mem"]).split(separator: "\n") {
        let f = line.split(separator: " ")
        guard f.count == 2, let pid = pid_t(f[0]) else { continue }
        let m = f[1].trimmingCharacters(in: CharacterSet(charactersIn: "+-"))
        guard let unit = m.last, let v = Double(m.dropLast()) else { continue }
        let mul: Double = unit == "G" ? 1073741824 : unit == "M" ? 1048576 : unit == "K" ? 1024 : 1
        out[pid] = UInt64(v * mul)
    }
    return out
}

func allProcs(withOthers: Bool = false) -> [Proc] {
    let n = proc_listallpids(nil, 0)
    var pids = [pid_t](repeating: 0, count: Int(n) + 64)
    let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    var out: [Proc] = []
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    for pid in pids.prefix(Int(got)) where pid > 0 {
        var bsd = proc_bsdinfo()
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size)) <= 0 {
            // 别的用户的进程只给看简版信息
            var sh = proc_bsdshortinfo()
            guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &sh, Int32(MemoryLayout<proc_bsdshortinfo>.size)) > 0 else { continue }
            bsd.pbi_ppid = sh.pbsi_ppid; bsd.pbi_uid = sh.pbsi_uid; bsd.e_tdev = UInt32.max
        }
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { continue }
        var ri = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &ri) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        } == 0
        out.append(Proc(pid: pid, ppid: pid_t(bsd.pbi_ppid), uid: bsd.pbi_uid,
                        start: Date(timeIntervalSince1970: TimeInterval(bsd.pbi_start_tvsec)),
                        path: String(cString: buf), footprint: ok ? ri.ri_phys_footprint : 0,
                        cpu: ok ? ri.ri_user_time + ri.ri_system_time : 0, tty: bsd.e_tdev != UInt32.max))
    }
    if withOthers {
        let top = topFootprints()
        for i in out.indices where out[i].footprint == 0 { out[i].footprint = top[out[i].pid] ?? 0 }
    }
    return out
}

func shell(_ cmd: String, _ args: [String]) -> String {
    let p = Process(); p.executableURL = URL(fileURLWithPath: cmd); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

/// launchd 托管的进程（系统/用户服务）一律不碰
func launchdPIDs() -> Set<pid_t> {
    Set(shell("/bin/launchctl", ["list"]).split(separator: "\n").compactMap { pid_t($0.split(separator: "\t").first ?? "") })
}
/// 正在监听端口的进程（本地服务、开发服务器）一律不碰
func listeningPIDs() -> Set<pid_t> {
    Set(shell("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-t"]).split(separator: "\n").compactMap { pid_t($0) })
}

/// 有程序正在录音 = 可能在开会。按「哪个进程在用输入」判断，戴耳机听歌不算
func micInUse() -> Bool {
    func ids(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var out = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &out) == noErr else { return [] }
        return out
    }
    func flag(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var v: UInt32 = 0; var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &v) == noErr && v != 0
    }
    let system = AudioObjectID(kAudioObjectSystemObject)
    if #available(macOS 14.0, *) {
        return ids(system, kAudioHardwarePropertyProcessObjectList).contains { flag($0, kAudioProcessPropertyIsRunningInput) }
    }
    // 旧系统退回按设备判断：只看纯输入设备，避免耳机放歌被当成开会
    return ids(system, kAudioHardwarePropertyDevices).contains { dev in
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput,
                                           mElement: kAudioObjectPropertyElementMain)
        var outSize: UInt32 = 0
        AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &outSize)
        return outSize == 0 && flag(dev, kAudioDevicePropertyDeviceIsRunningSomewhere)
    }
}

func pressureLevel() -> Int {   // 1 正常 / 2 紧张 / 4 严重
    var v: Int32 = 0; var s = MemoryLayout<Int32>.size
    sysctlbyname("kern.memorystatus_vm_pressure_level", &v, &s, nil, 0)
    return Int(v)
}

func fmt(_ b: UInt64) -> String {
    b >= GB ? String(format: "%.1f GB", Double(b) / Double(GB)) : "\(b >> 20) MB"
}

// MARK: - 闲置 AI 会话采样（只看 CPU 时间有没有在涨）

final class IdleTracker {
    private var seen: [pid_t: (cpu: UInt64, since: Date)] = [:]
    static func isSession(_ p: Proc) -> Bool {
        (p.name == "claude" && p.path.contains("/Application Support/Claude/claude-code/"))
            || (p.name == "codex" && !p.tty && !p.path.contains("Codex.app"))   // 派发后留在后台的 Codex
    }
    func sample(_ procs: [Proc]) {
        var next: [pid_t: (UInt64, Date)] = [:]
        for p in procs where Self.isSession(p) {
            if let old = seen[p.pid], old.cpu == p.cpu { next[p.pid] = old } else { next[p.pid] = (p.cpu, Date()) }
        }
        seen = next.mapValues { (cpu: $0.0, since: $0.1) }
    }
    func idle(_ pid: pid_t) -> Bool {
        guard let s = seen[pid] else { return false }
        return Date().timeIntervalSince(s.since) >= idleSessionAfter
    }
}

// MARK: - 清理

struct Line { let text: String; let freed: UInt64 }

final class Cleaner {
    let tracker = IdleTracker()
    let me = getpid()

    func run(dryRun: Bool) -> [Line] {
        let procs = allProcs(withOthers: true)
        tracker.sample(procs)
        var handled: Set<pid_t> = []
        let byPid = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var kids: [pid_t: [pid_t]] = [:]
        for p in procs { kids[p.ppid, default: []].append(p.pid) }
        func tree(_ pid: pid_t) -> [pid_t] { [pid] + (kids[pid] ?? []).flatMap(tree) }
        let managed = launchdPIDs(), listening = listeningPIDs()
        let uid = getuid(), now = Date()
        var lines: [Line] = []
        var protected: Set<pid_t> = [me]
        var a = byPid[me]?.ppid ?? 0
        while a > 1, let p = byPid[a] { protected.insert(a); a = p.ppid }

        func kill(_ label: String, _ roots: [pid_t]) {
            let roots = roots.filter { byPid[$0].map(Whitelist.hasProc) != true }
            let pids = Array(Set(roots.flatMap(tree))).filter { !protected.contains($0) && !listening.contains($0) }
            guard !pids.isEmpty else { return }
            handled.formUnion(pids)
            let freed = pids.reduce(UInt64(0)) { $0 + (byPid[$1]?.footprint ?? 0) }
            var names: [String: Int] = [:]
            for r in roots { names[byPid[r]?.name ?? "?", default: 0] += 1 }
            let detail = names.sorted { $0.value > $1.value }.map { $0.value > 1 ? "\($0.key)×\($0.value)" : $0.key }
            lines.append(Line(text: "\(label)：" + detail.joined(separator: "、"), freed: freed))
            if dryRun { roots.forEach { print("  \(label): \($0) \(byPid[$0]?.path ?? "")") }; return }
            pids.forEach { Darwin.kill($0, SIGTERM) }
            Thread.sleep(forTimeInterval: 2)
            pids.forEach { Darwin.kill($0, SIGKILL) }   // 已退出的会静默失败
        }

        // 1. 残留后台进程：父进程已退出、被系统接管的 node/python/claude 等
        let orphans = procs.filter {
            $0.ppid == 1 && $0.uid == uid && orphanNames.contains($0.name) && !managed.contains($0.pid)
                && !listening.contains($0.pid) && now.timeIntervalSince($0.start) > orphanMinAge
        }.map(\.pid)
        kill("残留后台进程", orphans)

        // 2. 闲置 AI 会话：连同它的 MCP 子进程和外壳进程一起关
        let idle = procs.filter { IdleTracker.isSession($0) && tracker.idle($0.pid) }.map { p -> pid_t in
            if let parent = byPid[p.ppid], parent.name == "disclaimer" { return parent.pid }
            return p.pid
        }
        kill("闲置 AI 会话", idle)

        // 3. 涨得过大的系统后台服务：结束后系统自动重开
        func isSystem(_ p: Proc) -> Bool { p.path.hasPrefix("/System/") || p.path.hasPrefix("/usr/") }
        kill("系统后台服务", procs.filter {
            $0.uid == uid && userServices.contains($0.name) && isSystem($0) && $0.footprint > userServiceLimit
        }.map(\.pid))

        // 4. root 的系统服务：交给管理员助手重启（音频服务开会时不动）
        let meeting = micInUse()
        let bigRoot = procs.filter {
            $0.uid != uid && rootServices.contains($0.name) && isSystem($0) && $0.footprint > rootServiceLimit
                && !(meeting && audioServices.contains($0.name)) && !Whitelist.hasProc($0)
        }
        if !bigRoot.isEmpty {
            let names = Array(Set(bigRoot.map(\.name))).sorted()
            let size = bigRoot.reduce(UInt64(0)) { $0 + $1.footprint }
            if !FileManager.default.isExecutableFile(atPath: helperPath) {
                lines.append(Line(text: names.joined(separator: "、") + " 占 \(fmt(size))·需装管理员助手", freed: 0))
            } else if dryRun {
                lines.append(Line(text: "系统服务(管理员)：" + names.joined(separator: "、"), freed: size))
            } else {
                let out = shell("/usr/bin/sudo", ["-n", helperPath] + names)
                let ok = names.filter { out.contains("ok \($0)") }
                let freed = bigRoot.filter { ok.contains($0.name) }.reduce(UInt64(0)) { $0 + $1.footprint }
                handled.formUnion(bigRoot.filter { ok.contains($0.name) }.map(\.pid))
                lines.append(Line(text: ok.isEmpty ? "系统服务(管理员) 未能重启" : "系统服务(管理员)：" + ok.joined(separator: "、"), freed: freed))
            }
        }

        // 5. 后台占内存大的 Chrome / 飞书：退出后重开（开会时不动）
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        for rule in appRules where ProcessInfo.processInfo.environment["MC_NO_APPS"] == nil {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: rule.bundleID).first,
                  let url = app.bundleURL else { continue }
            if Whitelist.hasApp(bundleID: rule.bundleID, path: url.path) { continue }
            let prefix = url.path + "/"
            let used = procs.filter { $0.path.hasPrefix(prefix) }.reduce(UInt64(0)) { $0 + $1.footprint }
            if used < rule.limit { continue }
            if meeting { lines.append(Line(text: "\(rule.name) 跳过·会议中", freed: 0)); continue }
            if front == rule.bundleID { lines.append(Line(text: "\(rule.name) 跳过·正在用", freed: 0)); continue }
            if dryRun { lines.append(Line(text: "\(rule.name) 重启", freed: used)); continue }
            app.terminate()
            var waited = 0.0
            while !app.isTerminated && waited < 15 { Thread.sleep(forTimeInterval: 0.5); waited += 0.5 }
            guard app.isTerminated else { lines.append(Line(text: "\(rule.name) 未能退出", freed: 0)); continue }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false; cfg.arguments = rule.args
            NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            lines.append(Line(text: "\(rule.name) 重启", freed: used))
            handled.formUnion(procs.filter { $0.path.hasPrefix(prefix) }.map(\.pid))
        }

        // 6. 清不掉的大户点名，不让人猜
        let left = procs.filter { $0.footprint > reportLimit && !handled.contains($0.pid) }
            .sorted { $0.footprint > $1.footprint }.prefix(4)
            .map { "\($0.name) \(fmt($0.footprint))" + ($0.name == "WindowServer" ? "(注销才能放)" : "") }
        if !left.isEmpty { lines.append(Line(text: "还占着：" + left.joined(separator: "、"), freed: 0)) }
        return lines
    }
}

// MARK: - 白名单窗口

final class WhitelistWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private var window: NSWindow?
    private let table = NSTableView()

    func show() {
        if window == nil { build() }
        table.reloadData()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 340),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "白名单"; w.isReleasedWhenClosed = false; w.center()
        let col = NSTableColumn(identifier: .init("name")); col.width = 260
        table.addTableColumn(col); table.headerView = nil; table.rowHeight = 26
        table.dataSource = self; table.delegate = self
        let scroll = NSScrollView(frame: NSRect(x: 16, y: 52, width: 268, height: 272))
        scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder

        let add = NSPopUpButton(frame: NSRect(x: 14, y: 14, width: 48, height: 26), pullsDown: true)
        add.addItem(withTitle: "+"); add.menu?.delegate = self
        let del = NSButton(title: "−", target: self, action: #selector(remove))
        del.frame = NSRect(x: 64, y: 14, width: 36, height: 26); del.bezelStyle = .rounded
        w.contentView?.addSubview(scroll); w.contentView?.addSubview(add); w.contentView?.addSubview(del)
        window = w
    }

    func numberOfRows(in tableView: NSTableView) -> Int { Whitelist.items.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTableCellView()
        let label = NSTextField(labelWithString: Whitelist.items[row]["name"] ?? "")
        label.frame = NSRect(x: 6, y: 4, width: 240, height: 18)
        cell.addSubview(label)
        return cell
    }

    /// 「+」展开时列出正在运行的 App，点一下就加进名单
    func menuNeedsUpdate(_ menu: NSMenu) {
        while menu.items.count > 1 { menu.removeItem(at: 1) }
        let have = Set(Whitelist.items.compactMap { $0["name"] })
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleURL != nil && !have.contains($0.localizedName ?? "") }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        for a in apps {
            let it = NSMenuItem(title: a.localizedName ?? "?", action: #selector(addApp(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = ["name": a.localizedName ?? "?", "match": "/" + a.bundleURL!.lastPathComponent + "/"]
            menu.addItem(it)
        }
        menu.addItem(.separator())
        let other = NSMenuItem(title: "输入进程名…", action: #selector(addByName), keyEquivalent: ""); other.target = self
        menu.addItem(other)
    }

    @objc private func addApp(_ sender: NSMenuItem) {
        guard let e = sender.representedObject as? [String: String] else { return }
        Whitelist.items = Whitelist.items + [e]; table.reloadData()
    }
    @objc private func addByName() {
        let alert = NSAlert(); alert.messageText = "进程名"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        alert.accessoryView = field; alert.addButton(withTitle: "添加"); alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        let name = alert.runModal() == .alertFirstButtonReturn ? field.stringValue.trimmingCharacters(in: .whitespaces) : ""
        guard !name.isEmpty else { return }
        Whitelist.items = Whitelist.items + [["name": name, "match": name]]; table.reloadData()
    }
    @objc private func remove() {
        let row = table.selectedRow
        guard row >= 0 else { return }
        var items = Whitelist.items; items.remove(at: row); Whitelist.items = items; table.reloadData()
    }
}

// MARK: - 菜单栏

final class AppDelegate: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let cleaner = Cleaner()
    let whitelist = WhitelistWindow()
    var busy = false
    var last: [Line] = []
    var lastTime: Date?

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.action = #selector(click)
        item.button?.target = self
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        refreshIcon()
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.refreshIcon() }
        Timer.scheduledTimer(withTimeInterval: sampleInterval, repeats: true) { [weak self] _ in
            DispatchQueue.global(qos: .utility).async { self?.cleaner.tracker.sample(allProcs()) }
        }
        DispatchQueue.global(qos: .utility).async { self.cleaner.tracker.sample(allProcs()) }
        if CommandLine.arguments.contains("--whitelist") { whitelist.show() }
    }

    func refreshIcon(_ symbol: String = "memorychip") {
        guard let b = item.button else { return }
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Mac Cleaner")
        let level = pressureLevel()
        img?.isTemplate = level <= 1
        b.image = level <= 1 ? img
            : img?.withSymbolConfiguration(.init(paletteColors: [level >= 4 ? .systemRed : .systemOrange]))
    }

    @objc func click() {
        if NSApp.currentEvent?.type == .rightMouseUp { showMenu() } else { clean() }
    }

    func clean() {
        guard !busy else { return }
        busy = true
        refreshIcon("arrow.triangle.2.circlepath")
        DispatchQueue.global(qos: .userInitiated).async {
            let lines = self.cleaner.run(dryRun: false)
            DispatchQueue.main.async {
                self.busy = false; self.last = lines; self.lastTime = Date()
                self.refreshIcon()
                self.showMenu()   // 清理完直接弹出明细
            }
        }
    }

    func showMenu() {
        let m = NSMenu()
        if let t = lastTime {
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            let total = last.reduce(UInt64(0)) { $0 + $1.freed }
            m.addItem(withTitle: "\(f.string(from: t))  释放约 \(fmt(total))", action: nil, keyEquivalent: "")
            for l in last { m.addItem(withTitle: "    " + l.text + (l.freed > 0 ? "  " + fmt(l.freed) : ""), action: nil, keyEquivalent: "") }
            if last.isEmpty { m.addItem(withTitle: "    没有可清理的", action: nil, keyEquivalent: "") }
            m.addItem(.separator())
        }
        m.addItem(withTitle: "清理", action: #selector(menuClean), keyEquivalent: "").target = self
        m.addItem(withTitle: "白名单…", action: #selector(openWhitelist), keyEquivalent: "").target = self
        if !FileManager.default.isExecutableFile(atPath: helperPath) {
            m.addItem(withTitle: "安装管理员助手…", action: #selector(installHelper), keyEquivalent: "").target = self
        }
        m.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = m
        item.button?.performClick(nil)
        item.menu = nil
    }
    @objc func menuClean() { clean() }
    @objc func openWhitelist() { whitelist.show() }

    /// 弹系统的密码框，由用户自己输密码；装的是 App 自带的 install-helper.sh
    @objc func installHelper() {
        guard let script = Bundle.main.path(forResource: "install-helper", ofType: "sh") else { return }
        let source = "do shell script quoted form of \"\(script)\" & \" \" & quoted form of \"\(NSUserName())\" with administrator privileges"
        DispatchQueue.global(qos: .userInitiated).async { _ = shell("/usr/bin/osascript", ["-e", source]) }
    }
}

// MARK: - 入口

if CommandLine.arguments.contains("--dry-run") || CommandLine.arguments.contains("--clean") {
    let lines = Cleaner().run(dryRun: CommandLine.arguments.contains("--dry-run"))
    print("麦克风占用(会议): \(micInUse())  内存压力: \(pressureLevel())")
    lines.forEach { print($0.text + ($0.freed > 0 ? "  " + fmt($0.freed) : "")) }
    if lines.isEmpty { print("没有可清理的") }
    exit(0)
}

// 已经有一个在跑就不再开第二个
if let exe = Bundle.main.executablePath, allProcs().contains(where: { $0.path == exe && $0.pid != getpid() }) { exit(0) }

/// 装在「应用程序」里时，自己登记开机自启（登录时由系统拉起）
func ensureLoginItem() {
    let exe = Bundle.main.executablePath ?? ""
    guard exe.hasPrefix("/Applications/") || exe.hasPrefix(NSHomeDirectory() + "/Applications/") else { return }
    let plist = NSHomeDirectory() + "/Library/LaunchAgents/io.github.maccleaner.plist"
    let want: NSDictionary = ["Label": "io.github.maccleaner", "ProgramArguments": [exe], "RunAtLoad": true, "ProcessType": "Interactive"]
    if let have = NSDictionary(contentsOfFile: plist), have["ProgramArguments"] as? [String] == [exe] { return }
    try? FileManager.default.createDirectory(atPath: (plist as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    want.write(toFile: plist, atomically: true)
}
ensureLoginItem()


let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
