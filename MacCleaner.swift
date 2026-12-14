// Mac Cleaner — 常驻菜单栏。--dry-run [--json] 只读，--clean [--json] 手动执行。
import AppKit
import CoreAudio
import Darwin

// MARK: - 规则

let GB: UInt64 = 1 << 30
let orphanNames: Set<String> = ["node", "python", "python3", "Python", "npx", "npm", "uv", "uvx",
                                "bun", "deno", "tsx", "claude", "codex"]
func ageLimit(_ key: String, _ fallback: TimeInterval) -> TimeInterval {
    guard let value = Double(ProcessInfo.processInfo.environment[key] ?? ""), value.isFinite, value >= 0 else { return fallback }
    return value
}
let orphanMinAge = ageLimit("MC_ORPHAN_MIN_AGE", 600)
let devServerMinAge = ageLimit("MC_DEV_SERVER_MIN_AGE", 3600)
let devServerIdleAfter: TimeInterval = 3600
let idleSessionAfter: TimeInterval = 7200
let sampleInterval: TimeInterval = 30
let devServerCPUPerSecond = 0.1 / sampleInterval  // 每 30 秒 100 毫秒，按实际采样间隔折算
let userServices: Set<String> = ["fileproviderd", "exchangesyncd", "cloudd", "bird", "photoanalysisd", "mediaanalysisd",
                                 "photolibraryd", "suggestd", "corespotlightd", "chronod", "NotificationCenter"]
let rootServices: Set<String> = ["fseventsd", "audiomxd", "coreaudiod", "mds", "mds_stores"]
let audioServices: Set<String> = ["audiomxd", "coreaudiod"]
let helperPath = "/Library/PrivilegedHelperTools/io.github.maccleaner.helper"
let chromeID = "com.google.Chrome"
let chromeLimit = 2 * GB

enum Whitelist {
    static let key = "whitelist"
    static let defaults = [["name": "飞书", "match": "com.electron.lark"], ["name": "微信", "match": "com.tencent.xinWeChat"]]
    static var items: [[String: String]] {
        get { UserDefaults.standard.array(forKey: key) as? [[String: String]] ?? defaults }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

// MARK: - 进程快照

struct Target: Codable, Hashable {
    let pid: pid_t
    let startedAt: Int64  // Unix 微秒，保留完整的内核启动时间
}

struct Proc {
    let target: Target, ppid: pid_t, uid: uid_t, path: String, tty: Bool
    var footprint: UInt64
    let cpu: UInt64?
    var pid: pid_t { target.pid }
    var name: String { (path as NSString).lastPathComponent }
    var age: TimeInterval { Date().timeIntervalSince1970 - Double(target.startedAt) / 1e6 }
    var identified: Bool { target.startedAt > 0 && !path.isEmpty }
}

func readProc(_ pid: pid_t) -> Proc? {
    var bsd = proc_bsdinfo()
    var start: Int64 = 0
    if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size {
        start = Int64(bsd.pbi_start_tvsec) * 1_000_000 + Int64(bsd.pbi_start_tvusec)
    } else {
        // 其他用户常常只允许读简版，启动时间另外从内核取。读不到的只能展示。
        var sh = proc_bsdshortinfo()
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &sh, Int32(MemoryLayout<proc_bsdshortinfo>.size)) == MemoryLayout<proc_bsdshortinfo>.size else { return nil }
        bsd.pbi_ppid = sh.pbsi_ppid; bsd.pbi_uid = sh.pbsi_uid
        bsd.e_tdev = 0  // 简版读不到终端状态，按仍连着终端保护
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.size
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        if sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size {
            start = Int64(info.kp_proc.p_starttime.tv_sec) * 1_000_000 + Int64(info.kp_proc.p_starttime.tv_usec)
        }
    }
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let path = proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
    var ri = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &ri) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    } == 0
    return Proc(target: Target(pid: pid, startedAt: start), ppid: pid_t(bsd.pbi_ppid), uid: bsd.pbi_uid,
                path: path, tty: bsd.e_tdev != UInt32.max, footprint: ok ? ri.ri_phys_footprint : 0,
                cpu: ok ? ri.ri_user_time + ri.ri_system_time : nil)
}

func shell(_ cmd: String, _ args: [String]) -> String? {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: cmd); p.arguments = args
    p.standardOutput = pipe; p.standardError = pipe
    guard (try? p.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationReason == .exit, p.terminationStatus == 0 else { return nil }
    return String(data: data, encoding: .utf8)
}

/// 别的用户（root 等）的进程读不到占用，借系统的 top 补上；top 的 MEM 含被压缩的部分
func topFootprints() -> [pid_t: UInt64] {
    var out: [pid_t: UInt64] = [:]
    for line in (shell("/usr/bin/top", ["-l", "1", "-stats", "pid,mem"]) ?? "").split(separator: "\n") {
        let f = line.split(separator: " ")
        guard f.count == 2, let pid = pid_t(f[0]) else { continue }
        let m = f[1].trimmingCharacters(in: CharacterSet(charactersIn: "+-"))
        guard let unit = m.last, let v = Double(m.dropLast()) else { continue }
        let mul: Double = unit == "G" ? 1073741824 : unit == "M" ? 1048576 : unit == "K" ? 1024 : 1
        out[pid] = UInt64(v * mul)
    }
    return out
}

func allProcs() -> [Proc]? {
    let count = proc_listallpids(nil, 0)
    guard count > 0 else { return nil }
    var ids = [pid_t](repeating: 0, count: Int(count) + 128)
    let got = proc_listallpids(&ids, Int32(ids.count * MemoryLayout<pid_t>.size))
    guard got > 0, got < ids.count else { return nil }
    return ids.prefix(Int(got)).filter { $0 > 0 }.compactMap(readProc)
}

// 有的子进程可能未能读取，或在快照后刚启动。直接向内核核对每一级，留一格检测多出的子进程。
func completeTree(_ group: [Proc]) -> Bool {
    let children = Dictionary(grouping: group, by: \.ppid)
    return group.allSatisfy { p in
        let expected = Set((children[p.pid] ?? []).map(\.pid))
        var ids = [pid_t](repeating: 0, count: expected.count + 1)
        let size = Int32(ids.count * MemoryLayout<pid_t>.stride)
        let count = proc_listchildpids(p.pid, &ids, size)
        return count == expected.count && Set(ids.prefix(expected.count)) == expected
    }
}

enum DirectoryState { case present, missing, unknown }

func directoryState(_ pid: pid_t) -> DirectoryState {
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return .unknown }
    let bytes = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { Array($0.prefix { $0 != 0 }) }
    guard let path = String(bytes: bytes, encoding: .utf8), path.hasPrefix("/"),
          bytes.count < MAXPATHLEN - 1, info.pvi_cdir.vip_vi.vi_stat.vst_ino != 0 else { return .unknown }
    var st = stat()
    if stat(path, &st) == 0 {
        return st.st_ino == info.pvi_cdir.vip_vi.vi_stat.vst_ino && st.st_dev == info.pvi_cdir.vip_vi.vi_stat.vst_dev ? .present : .unknown
    }
    // 权限、挂载或其他读取错误不能推断为目录被删除。
    return errno == ENOENT && !path.hasPrefix("/Volumes/") ? .missing : .unknown
}

struct Checks {
    var managed = Set<pid_t>(), listening = Set<pid_t>(), connected = Set<pid_t>()

    static func read(using run: (String, [String]) -> String? = shell) -> Checks? {
        guard let jobs = run("/bin/launchctl", ["list"])?.split(separator: "\n"),
              jobs.first?.split(separator: "\t") == ["PID", "Status", "Label"], jobs.count > 1,
              let sockets = run("/usr/sbin/lsof", ["-nP", "-iTCP", "-FpfT"]) else { return nil }
        var result = Checks()
        for row in jobs.dropFirst() {
            let fields = row.split(separator: "\t", maxSplits: 2)
            guard fields.count == 3 else { return nil }
            if fields[0] == "-" { continue }
            guard let pid = pid_t(fields[0]) else { return nil }
            result.managed.insert(pid)
        }
        // lsof 的机器格式按进程和文件描述符分组。截断、警告或缺失 TCP 状态都视为查询失败。
        var pid: pid_t?, pending = false, found = false
        for line in sockets.split(separator: "\n") {
            if line.hasPrefix("p") {
                guard !pending, let id = pid_t(line.dropFirst()) else { return nil }
                pid = id
            } else if line.hasPrefix("f") {
                guard !pending, pid != nil else { return nil }
                pending = true
            } else if line.hasPrefix("TST=") {
                guard pending, let id = pid else { return nil }
                pending = false; found = true
                switch line.dropFirst(4) {
                case "LISTEN": result.listening.insert(id)
                case "CLOSED", "TIME_WAIT": break
                default: result.connected.insert(id)  // 包括建连、关闭中与未知状态
                }
            } else if !line.hasPrefix("T") { return nil }
        }
        return found && !pending ? result : nil
    }
}

/// 有程序正在录音 = 可能在开会。按「哪个进程在用输入」判断，戴耳机听歌不算
func micInUse() -> Bool {
    func ids(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> [AudioObjectID]? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size) == noErr, size > 0 else { return nil }
        var out = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &out) == noErr else { return nil }
        return out
    }
    func flag(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var v: UInt32 = 0; var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &v) != noErr || v != 0
    }
    let system = AudioObjectID(kAudioObjectSystemObject)
    if #available(macOS 14.0, *) {
        return ids(system, kAudioHardwarePropertyProcessObjectList)?.contains { flag($0, kAudioProcessPropertyIsRunningInput) } ?? true
    }
    // 旧系统退回按设备判断：只看纯输入设备，避免耳机放歌被当成开会
    return ids(system, kAudioHardwarePropertyDevices)?.contains { dev in
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput,
                                           mElement: kAudioObjectPropertyElementMain)
        var outSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &outSize) == noErr else { return true }
        return outSize == 0 && flag(dev, kAudioDevicePropertyDeviceIsRunningSomewhere)
    } ?? true
}

func pressureLevel() -> Int {   // 1 正常 / 2 紧张 / 4 严重
    var v: Int32 = 0; var s = MemoryLayout<Int32>.size
    sysctlbyname("kern.memorystatus_vm_pressure_level", &v, &s, nil, 0)
    return Int(v)
}

func fmt(_ b: UInt64) -> String {
    b >= GB ? String(format: "%.1f GB", Double(b) / Double(GB)) : "\(b >> 20) MB"
}

/// 可用内存以系统空闲页和非活跃页估算，包含系统中其他进程的同期变化。
func availableMemory() -> Int64? {
    var vm = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
    let capacity = Int(count)
    let result = withUnsafeMutablePointer(to: &vm) {
        $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return nil }
    return (Int64(vm.free_count) + Int64(vm.inactive_count)) * Int64(vm_kernel_page_size)
}

func onMain<T>(_ work: () -> T) -> T {
    Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
}

// MARK: - 清单与连续观测

enum Action: String, Encodable { case none, terminate, restartApp, restartService }
enum Mode { case manual, automatic, explicitChrome }

struct Item: Encodable {
    let id: String, category: String, name: String, classification: String
    let action: Action, tier: String, targets: [Target], footprintBytes: UInt64
    let defaultSelected: Bool, autoEligible: Bool, reasonCodes: [String], skipReason: String?

    enum CodingKeys: String, CodingKey {
        case id, category, name, classification, action, tier, targets, footprintBytes
        case defaultSelected, autoEligible, reasonCodes, skipReason
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(category, forKey: .category)
        try c.encode(name, forKey: .name)
        try c.encode(classification, forKey: .classification)
        try c.encode(action, forKey: .action)
        try c.encode(tier, forKey: .tier)
        try c.encode(targets, forKey: .targets)
        try c.encode(footprintBytes, forKey: .footprintBytes)
        try c.encode(defaultSelected, forKey: .defaultSelected)
        try c.encode(autoEligible, forKey: .autoEligible)
        try c.encode(reasonCodes, forKey: .reasonCodes)
        try c.encode(skipReason, forKey: .skipReason)
    }

    var displayName: String {
        guard ["devServer", "orphan", "aiSession"].contains(category), let root = targets.first else { return name }
        return "\(name) PID \(root.pid)"
    }

    var description: String {
        let state: String
        switch classification {
        case "protected": state = "受保护"
        case "abandoned": state = "已确认废弃"
        case "idle": state = "疑似闲置"
        case _ where !defaultSelected: state = "跳过"
        default: state = action == .terminate ? "结束" : "重启"
        }
        return "\(displayName) · \(state) · 约 \(fmt(footprintBytes))" + (skipReason.map { " · " + $0 } ?? "")
    }

    func allowed(in mode: Mode) -> Bool {
        guard action != .none else { return false }
        switch mode {
        case .manual: return defaultSelected
        case .automatic:
            return autoEligible && action == .terminate &&
                (category == "orphan" || (category == "devServer" && classification == "abandoned"))
        case .explicitChrome: return category == "chrome" && action == .restartApp
        }
    }
}

struct Plan: Encodable {
    let schemaVersion = 1
    let generatedAt = Date()
    let pressureLevel: Int
    let items: [Item]
    let warnings: [String]
    let processes: [pid_t: Proc]  // 仅留在内存，执行前比对路径、父子关系和用户
    enum CodingKeys: String, CodingKey { case schemaVersion, generatedAt, pressureLevel, items, warnings }
    func selected(_ mode: Mode) -> Set<String> { Set(items.filter { $0.allowed(in: mode) }.map(\.id)) }
}

struct Outcome: Encodable {
    let id: String, status: String, detail: String
}

struct Report: Encodable {
    let plan: Plan, results: [Outcome], availableDeltaBytes: Int64?
    var summary: String {
        guard let delta = availableDeltaBytes else { return "可用内存变化未知" }
        return "可用内存 " + (delta < 0 ? "−" : "+") + fmt(delta.magnitude)
    }
}

struct Snapshot {
    let procs: [Proc], byPID: [pid_t: Proc], children: [pid_t: [Proc]]
    let checks: Checks?
    let protected: [pid_t: String]
    let chromePID: pid_t?, chromeFront: Bool

    init(_ list: [Proc], checks: Checks?, frontmost: String? = nil) {
        procs = list
        self.checks = checks
        byPID = Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        children = Dictionary(grouping: list, by: \.ppid)
        let matches = Whitelist.items.compactMap { $0["match"] }.filter { !$0.isEmpty }
        let apps = onMain {
            NSWorkspace.shared.runningApplications.compactMap { app -> (pid_t, String, String)? in
                guard let url = app.bundleURL else { return nil }
                return (app.processIdentifier, app.bundleIdentifier ?? "", url.path + "/")
            }
        }
        chromePID = apps.first { $0.1 == chromeID }?.0
        let foreground = frontmost ?? onMain { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
        chromeFront = foreground == nil || foreground == chromeID
        let whitePaths = apps.filter { matches.contains($0.1) }.map { $0.2 }
        var groups: [pid_t: String] = [:]
        let security = ["/AirWatch/", "/DLP3.0/", "/sangfor/", "/aTrust.app/", "/Microsoft Defender.app/",
                        "/Microsoft/Defender/", "/com.microsoft.wdav.", "/iDesk.app/"]
        for p in list {
            if p.path.contains("/VibeBoss.app/") || p.path.contains("/VibeBoss (dev).app/") { groups[p.pid] = "VibeBoss" }
            else if p.path.contains("/LarkShell/") || p.path.contains("/McpService.xpc/") { groups[p.pid] = "飞书 MCP" }
            else if p.path.contains("/Lark.app/") || p.path.contains("/Feishu.app/") { groups[p.pid] = "飞书" }
            else if p.name == "WindowServer" { groups[p.pid] = p.name }
            else if p.name == "awcmd" || security.contains(where: p.path.contains) { groups[p.pid] = p.name == "awcmd" ? "公司管理服务 · awcmd" : "公司管理服务" }
            else if matches.contains(where: { $0 == p.name || p.path.contains($0) }) ||
                        whitePaths.contains(where: p.path.hasPrefix) ||
                        (matches.contains("com.tencent.xinWeChat") && p.path.contains("/WeChat.app/")) {
                groups[p.pid] = "白名单 · \(p.name)"
            }
        }
        // 独立的 XPC 宿主也从自己的路径开始保护，外部 node、Agent、MCP 继承祖先的保护。
        var work = Array(groups.keys)
        while let parent = work.popLast() {
            for child in children[parent] ?? [] where groups[child.pid] == nil {
                groups[child.pid] = groups[parent]; work.append(child.pid)
            }
        }
        var caller = getpid()
        while caller > 1, let p = byPID[caller] {
            if groups[caller] == nil { groups[caller] = "当前调用链" }
            guard p.ppid != caller else { break }
            caller = p.ppid
        }
        protected = groups
    }

    func tree(_ root: Proc) -> [Proc] {
        var result = [root], visited: Set<pid_t> = [root.pid], i = 0
        while i < result.count {
            for child in children[result[i].pid] ?? [] where visited.insert(child.pid).inserted {
                result.append(child)
            }
            i += 1
        }
        return result
    }
}

// 仅在引擎的串行队列上更新。进程替换、子树变化、连接、漏采或任意一次超标都从头计时。
struct IdleTracker {
    struct Sample {
        let cpu: [Target: UInt64], at: TimeInterval, since: TimeInterval
    }
    private var seen: [Target: Sample] = [:]
    private static let timebase: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1e9
    }()
    static func isSession(_ p: Proc) -> Bool {
        (p.name == "claude" && p.path.contains("/Application Support/Claude/claude-code/")) ||
        (p.name == "codex" && !p.tty && !p.path.contains("Codex.app"))
    }

    mutating func sample(_ snapshot: Snapshot, now: TimeInterval = Date.timeIntervalSinceReferenceDate) {
        guard let checks = snapshot.checks else { seen.removeAll(); return }
        var next = [Target: Sample]()
        for p in snapshot.procs where p.uid == getuid() && snapshot.protected[p.pid] == nil {
            let server = p.ppid == 1 && orphanNames.contains(p.name) && checks.listening.contains(p.pid)
            guard server || Self.isSession(p) else { continue }
            let tree = snapshot.tree(p)
            guard tree.allSatisfy({ $0.identified && $0.cpu != nil && snapshot.protected[$0.pid] == nil &&
                !checks.connected.contains($0.pid) && !checks.managed.contains($0.pid) }) else { continue }
            let cpu = Dictionary(uniqueKeysWithValues: tree.map { ($0.target, $0.cpu!) })
            var since = now
            if let old = seen[p.target], old.cpu.keys == cpu.keys, now >= old.at, now - old.at <= sampleInterval * 1.5 {
                var delta = 0.0
                for (id, value) in cpu {
                    guard let prior = old.cpu[id], value >= prior else { delta = .infinity; break }
                    delta += Double(value - prior) * Self.timebase
                }
                // Vite 的心跳与文件监视有少量开销。按经过时间折算，30 秒窗口限 100 ms CPU。
                if server ? delta < max(1, now - old.at) * devServerCPUPerSecond : delta == 0 { since = old.since }
            }
            next[p.target] = Sample(cpu: cpu, at: now, since: since)
        }
        seen = next
    }

    func duration(_ p: Proc) -> TimeInterval {
        guard let entry = seen[p.target] else { return 0 }
        return entry.at - entry.since
    }
}

// MARK: - 生成清单

final class Cleaner {
    private var tracker = IdleTracker()
    private let readChecks: () -> Checks?
    init(readChecks: @escaping () -> Checks? = { Checks.read() }) { self.readChecks = readChecks }

    func sample() {
        guard let list = allProcs() else { tracker = IdleTracker(); return }
        // 没有需要持续观察的对象时不用启动 lsof。
        guard list.contains(where: { ($0.ppid == 1 && orphanNames.contains($0.name)) || IdleTracker.isSession($0) }) else {
            tracker = IdleTracker(); return
        }
        let snapshot = Snapshot(list, checks: readChecks())
        tracker.sample(snapshot)
    }

    func plan() -> Plan {
        guard var list = allProcs() else {
            tracker = IdleTracker()
            return Plan(pressureLevel: pressureLevel(), items: [], warnings: ["无法读取进程，全部保护"], processes: [:])
        }
        let top = topFootprints()
        for i in list.indices where list[i].footprint == 0 { list[i].footprint = top[list[i].pid] ?? 0 }
        return makePlan(Snapshot(list, checks: readChecks()))
    }

    func makePlan(_ s: Snapshot, now: TimeInterval = Date.timeIntervalSinceReferenceDate) -> Plan {
        tracker.sample(s, now: now)
        let checks = s.checks ?? Checks()
        var items: [Item] = [], accounted = Set<pid_t>()

        func add(_ category: String, _ name: String, _ group: [Proc], _ reason: String,
                 _ skip: String? = nil, action: Action = .none, kind: String = "candidate", auto: Bool = false,
                 select: Bool = true, bytes: UInt64? = nil) {
            guard let root = group.first else { return }
            let unavailable = s.checks == nil && action != .none
            let effective: Action = unavailable ? .none : action
            let target = root.target
            let size = bytes ?? group.reduce(UInt64(0)) { $0 + $1.footprint }
            items.append(Item(id: "\(category):\(target.pid):\(target.startedAt)", category: category, name: name,
                              classification: effective == .none ? "protected" : kind, action: effective,
                              tier: effective == .none ? "none" : (auto ? "light" : "heavy"),
                              targets: group.map(\.target), footprintBytes: size,
                              defaultSelected: effective != .none && select, autoEligible: effective != .none && auto,
                              reasonCodes: unavailable ? ["queryFailed"] : [reason],
                              skipReason: unavailable ? "查询失败，已保护" : skip))
            accounted.formUnion(group.map(\.pid))
        }

        let protected = Dictionary(grouping: s.procs.filter { s.protected[$0.pid] != nil }) { s.protected[$0.pid]! }
        for (label, members) in protected {
            let code: String, reason: String
            switch label {
            case "VibeBoss": code = "vibeBoss"; reason = "会话和工具由 VibeBoss 自行回收"
            case "飞书", "飞书 MCP": code = "lark"; reason = "飞书及其工具服务"
            case "WindowServer": code = "windowServer"; reason = "系统窗口服务"
            case "当前调用链": code = "caller"; reason = "清理工具及其调用者"
            case let name where name.hasPrefix("公司管理服务"): code = "managedSoftware"; reason = "公司管理服务"
            default: code = "whitelist"; reason = "白名单"
            }
            add("protected", label, members.sorted { $0.pid < $1.pid }, code, reason)
        }

        if let pid = s.chromePID, let main = s.byPID[pid], s.protected[pid] == nil {
            let group = s.tree(main)
            let size = group.reduce(UInt64(0)) { $0 + $1.footprint }
            if group.contains(where: { s.protected[$0.pid] != nil || !$0.identified || $0.uid != getuid() || $0.cpu == nil }) {
                add("chrome", "Chrome", [main], "protectedChild", "含受保护或身份不明的进程", bytes: size)
            } else if ProcessInfo.processInfo.environment["MC_NO_APPS"] != nil || size < chromeLimit {
                add("chrome", "Chrome", [main], "disabledOrSmall", "已禁用 App 重启或未达阈值", bytes: size)
            } else {
                // App 的动作目标是主进程，标签进程仅用于占用统计。
                add("chrome", "Chrome", [main], s.chromeFront ? "foreground" : "aboveLimit",
                    s.chromeFront ? "前台使用中，需单独选择重启" : nil,
                    action: .restartApp, select: !s.chromeFront, bytes: size)
            }
            accounted.formUnion(group.map(\.pid))
        }

        for p in s.procs where p.uid == getuid() && orphanNames.contains(p.name) && !accounted.contains(p.pid) {
            let listener = checks.listening.contains(p.pid)
            guard p.ppid == 1 || listener else { continue }
            let group = s.tree(p)
            let type = listener ? "devServer" : "orphan"
            let name = listener ? "\(p.name) 开发服务" : "\(p.name) 残留进程"
            func protect(_ code: String, _ reason: String) {
                add(type, name, [p], code, reason)
            }
            if s.checks == nil { protect("queryFailed", "查询失败"); continue }
            if p.ppid != 1 { protect("parentAlive", "父进程仍在运行"); continue }
            if p.tty { protect("terminal", "仍连接终端"); continue }
            if group.contains(where: { !$0.identified || $0.cpu == nil || $0.uid != getuid() || s.protected[$0.pid] != nil }) {
                protect("protectedTree", "子树含受保护或无法识别的进程"); continue
            }
            if group.contains(where: { checks.managed.contains($0.pid) }) {
                protect("launchd", "由系统托管"); continue
            }
            if group.contains(where: { checks.connected.contains($0.pid) }) {
                protect("connected", "进程树有网络连接"); continue
            }
            // 不跨越其他服务或未知工作进程。VibeBoss 测试后端的资源采样器随宿主退出。
            if group.dropFirst().contains(where: {
                checks.listening.contains($0.pid) || $0.tty || $0.name != "t3-resource-monitor"
            }) || !completeTree(group) {
                protect("unknownChild", "还有其他服务或未知子进程"); continue
            }
            guard p.age > (listener ? devServerMinAge : orphanMinAge) else {
                protect("tooYoung", "运行时间不足"); continue
            }
            if !listener {
                add(type, name, group, "orphanNoConnections", action: .terminate, auto: p.age > devServerMinAge)
                continue
            }
            switch directoryState(p.pid) {
            case .missing:
                add(type, name, group, "workspaceRemoved", action: .terminate, kind: "abandoned", auto: true)
            case .present where tracker.duration(p) >= devServerIdleAfter:
                add(type, name, group, "observedIdle", action: .terminate, kind: "idle")
            case .present: protect("insufficientObservation", "观测不足，需连续闲置 1 小时")
            case .unknown: protect("unknownDirectory", "工作目录状态未知")
            }
        }

        // 保留原来独立 Claude / Codex 的两小时规则，不穿透宿主和子进程的保护。
        for p in s.procs where p.uid == getuid() && IdleTracker.isSession(p) && !accounted.contains(p.pid) &&
            tracker.duration(p) >= idleSessionAfter {
            let root = s.byPID[p.ppid].flatMap { $0.name == "disclaimer" ? $0 : nil } ?? p
            let group = s.tree(root)
            guard group.allSatisfy({ $0.identified && $0.uid == getuid() && !accounted.contains($0.pid) &&
                !checks.listening.contains($0.pid) && !checks.connected.contains($0.pid) && !checks.managed.contains($0.pid) }) else { continue }
            add("aiSession", "\(p.name) 闲置会话", group, "idleSession", action: .terminate)
        }

        for p in s.procs where !accounted.contains(p.pid) && p.identified &&
            (p.path.hasPrefix("/System/") || p.path.hasPrefix("/usr/")) {
            if p.uid == getuid(), userServices.contains(p.name), p.footprint > GB / 2 {
                guard s.children[p.pid] == nil, !checks.listening.contains(p.pid) else { continue }
                add("userService", p.name, [p], "largeUserService", action: .terminate)
            } else if p.uid != getuid(), rootServices.contains(p.name), p.footprint > GB {
                if s.procs.filter({ $0.name == p.name }).count != 1 {
                    add("rootService", p.name, [p], "ambiguous", "存在多个同名进程")
                } else if !FileManager.default.isExecutableFile(atPath: helperPath) {
                    add("rootService", p.name, [p], "noHelper", "需装管理员助手")
                } else if audioServices.contains(p.name) && micInUse() {
                    add("rootService", p.name, [p], "recording", "麦克风占用或状态未知")
                } else {
                    add("rootService", p.name, [p], "largeRootService", action: .restartService)
                }
            }
        }
        for p in s.procs where p.footprint > GB && !accounted.contains(p.pid) {
            add("other", p.name.isEmpty ? "未知进程" : p.name, [p], "noRule", "不在清理范围")
        }
        items.sort { $0.footprintBytes == $1.footprintBytes ? $0.id < $1.id : $0.footprintBytes > $1.footprintBytes }
        return Plan(pressureLevel: pressureLevel(), items: items,
                    warnings: s.checks == nil ? ["端口或系统托管查询失败，全部保护"] : [], processes: s.byPID)
    }

    func execute(_ input: Plan, selectedIDs: Set<String>, mode: Mode) -> Report {
        let before = availableMemory()
        let chosen = input.items.filter { selectedIDs.contains($0.id) }
        var queryFailed = !input.warnings.isEmpty
        let results = chosen.map { item -> Outcome in
            func result(_ status: String, _ detail: String) -> Outcome {
                Outcome(id: item.id, status: status, detail: detail)
            }
            guard item.allowed(in: mode) else { return result("skipped", "当前模式不允许") }
            // 不信任旧清单。重新检查连接、托管、子进程、白名单、前台状态及分类。
            func stillEligible() -> Bool {
                guard !queryFailed else { return false }
                let fresh = plan()
                if !fresh.warnings.isEmpty { queryFailed = true; return false }
                guard let current = fresh.items.first(where: { $0.id == item.id }),
                      current.allowed(in: mode), current.action == item.action,
                      current.classification == item.classification, Set(current.targets) == Set(item.targets) else { return false }
                return item.targets.allSatisfy { target in
                    guard let prior = input.processes[target.pid], let live = fresh.processes[target.pid] else { return false }
                    return prior.target == target && live.target == target && prior.uid == live.uid &&
                        prior.ppid == live.ppid && prior.path == live.path
                }
            }
            func matches(_ target: Target) -> Bool {
                guard let prior = input.processes[target.pid], let p = readProc(target.pid) else { return false }
                return p.identified && p.target == target && p.uid == prior.uid && p.path == prior.path && p.ppid == prior.ppid
            }
            guard let root = item.targets.first, stillEligible(), matches(root) else {
                return result("skipped", "进程身份、状态或保护条件已变化")
            }
            switch item.action {
            case .none: return result("skipped", "受保护")
            case .restartApp:
                let status = restartChrome(root, explicit: mode == .explicitChrome)
                return result(status.0, status.1)
            case .restartService:
                guard let name = input.processes[root.pid]?.name, rootServices.contains(name),
                      !audioServices.contains(name) || !micInUse(), matches(root) else { return result("skipped", "系统服务状态已变") }
                guard let out = shell("/usr/bin/sudo", ["-n", helperPath, name]), out.hasPrefix("ok ") else {
                    return result("failed", "管理员助手未能重启服务")
                }
                return result("restarted", "已请求系统重启服务")
            case .terminate:
                let group = item.targets.compactMap { input.processes[$0.pid] }
                guard group.count == item.targets.count, completeTree(group) else {
                    return result("skipped", "子进程状态已变化")
                }
                for target in item.targets.reversed() {
                    guard matches(target) else { return result("skipped", "进程身份已变") }
                    guard Darwin.kill(target.pid, SIGTERM) == 0 else { return result("failed", "结束请求未送达") }
                }
                func waiting() -> Bool {
                    item.targets.contains { readProc($0.pid)?.target == $0 }
                }
                for _ in 0..<20 {
                    if !waiting() { break }
                    Thread.sleep(forTimeInterval: 0.1)
                }
                if waiting() && mode == .manual {
                    guard stillEligible(), completeTree(group) else { return result("skipped", "补杀前状态已变") }
                    for target in item.targets.reversed() {
                        guard matches(target) else { return result("skipped", "补杀前身份已变") }
                        guard Darwin.kill(target.pid, SIGKILL) == 0 else { return result("failed", "进程未退出") }
                    }
                    Thread.sleep(forTimeInterval: 0.15)
                }
                return waiting() ? result("failed", "进程尚未退出") : result("terminated", "已结束")
            }
        }
        let after = availableMemory()
        let delta = before.flatMap { start in after.map { $0 - start } }
        return Report(plan: input, results: results, availableDeltaBytes: delta)
    }

    /// 菜单使用串行队列，另用可执行文件上的非阻塞锁防止独立 CLI 和菜单同时动手。
    func run(_ mode: Mode, chromePlan: Plan? = nil) -> Report {
        let fd = open(Bundle.main.executablePath ?? "", O_RDONLY | O_CLOEXEC)
        defer { if fd >= 0 { close(fd) } }
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let empty = Plan(pressureLevel: pressureLevel(), items: [], warnings: ["已有清理任务或无法取得执行锁"], processes: [:])
            return Report(plan: empty, results: [], availableDeltaBytes: nil)
        }
        let input = chromePlan ?? plan()
        return execute(input, selectedIDs: input.selected(mode), mode: mode)
    }
}

// MARK: - Chrome

enum ChromePreference {
    enum Result: String { case updated, unchanged, running, unavailable }

    static func maximize(at url: URL, isRunning: () -> Bool) -> Result {
        guard !isRunning() else { return .running }
        do {
            let fm = FileManager.default
            let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard metadata.isRegularFile == true, metadata.isSymbolicLink == false else { return .unavailable }
            let original = try Data(contentsOf: url)
            guard var json = try JSONSerialization.jsonObject(with: original) as? [String: Any],
                  var tuning = (json["performance_tuning"] ?? [String: Any]()) as? [String: Any],
                  var mode = (tuning["high_efficiency_mode"] ?? [String: Any]()) as? [String: Any] else { return .unavailable }
            if let value = mode["aggressiveness"] {
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let level = value as? Int, (0...2).contains(level) else { return .unavailable }
                if level == 2 { return .unchanged }
            }
            mode["aggressiveness"] = 2
            tuning["high_efficiency_mode"] = mode
            json["performance_tuning"] = tuning
            let data = try JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes])
            guard !isRunning() else { return .running }
            let backup = url.appendingPathExtension("maccleaner-\(UUID().uuidString).bak")
            try fm.copyItem(at: url, to: backup)
            guard try Data(contentsOf: backup) == original, try Data(contentsOf: url) == original else { return .unavailable }
            guard !isRunning() else { return .running }
            try data.write(to: url, options: .atomic)
            return .updated
        } catch { return .unavailable }
    }
}

func waitBriefly() {
    if Thread.isMainThread { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    else { Thread.sleep(forTimeInterval: 0.1) }
}

func restartChrome(_ target: Target, explicit: Bool) -> (String, String) {
    guard let url = onMain({ () -> URL? in
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: chromeID)
        let foreground = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard instances.count == 1, let app = instances.first, app.processIdentifier == target.pid,
              let url = app.bundleURL, readProc(target.pid)?.target == target,
              explicit || (!app.isActive && foreground != nil && foreground != chromeID),
              app.terminate() else { return nil }
        return url
    }) else { return ("skipped", "Chrome 已在前台、状态改变或取消退出") }

    func running() -> Bool {
        onMain { !NSRunningApplication.runningApplications(withBundleIdentifier: chromeID).isEmpty }
    }
    for _ in 0..<150 {
        if !running() && readProc(target.pid)?.target != target { break }
        waitBriefly()
    }
    guard !running(), readProc(target.pid)?.target != target else { return ("failed", "Chrome 尚未完全退出") }
    func chromeStillPresent() -> Bool {
        guard !running(), let list = allProcs() else { return true }
        return list.contains { $0.uid == getuid() && ($0.path.hasPrefix(url.path + "/") || $0.name == "Google Chrome") }
    }
    // 主进程消失后辅助进程可能仍在退出，等它们收尾。超时只跳过调档。
    for _ in 0..<20 {
        if running() || !chromeStillPresent() { break }
        waitBriefly()
    }
    let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Google/Chrome/Local State")
    let preference = ChromePreference.maximize(at: file, isRunning: chromeStillPresent)
    guard !running() else { return ("skipped", "Chrome 已自行启动") }
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = false; cfg.arguments = ["--restore-last-session"]
    onMain { NSWorkspace.shared.openApplication(at: url, configuration: cfg) }
    for _ in 0..<150 {
        if running() {
            switch preference {
            case .updated: return ("restarted", "已重启，已备份并调到最大节省档")
            case .unchanged: return ("restarted", "已重启，已是最大节省档")
            default: return ("restarted", "已重启，未改动内存节省设置")
            }
        }
        waitBriefly()
    }
    return ("failed", "已退出，未确认 Chrome 重新启动")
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


// MARK: - 自动清理与菜单

struct PressureGate {
    private var since: TimeInterval?, lastSample: TimeInterval?, lastAuto: TimeInterval?
    private(set) var busy = false

    mutating func beginManual() -> Bool {
        guard !busy else { return false }
        busy = true
        return true
    }

    mutating func observe(_ level: Int, at now: TimeInterval, enabled: Bool) -> Bool {
        defer { lastSample = now }
        guard enabled, level >= 2 else { since = nil; return false }
        if let prior = lastSample, now < prior || now - prior > sampleInterval * 1.5 { since = nil }
        if since == nil { since = now }
        guard !busy, let start = since, now - start >= 60,
              lastAuto.map({ now - $0 >= 600 }) ?? true else { return false }
        lastAuto = now; busy = true
        return true
    }

    mutating func finish() { busy = false }
}

func chromeChoice(_ report: Report) -> Item? {
    report.plan.items.first { item in
        item.allowed(in: .explicitChrome) && !report.results.contains(where: { $0.id == item.id && $0.status == "restarted" })
    }
}

func detailLines(_ report: Report, compact: Bool) -> [String] {
    var lines = report.plan.warnings
    for entry in report.plan.items {
        if let result = report.results.first(where: { $0.id == entry.id }) {
            lines.append("\(entry.displayName) · \(result.detail) · 原占用 \(fmt(entry.footprintBytes))")
        } else if entry.action != .none {
            let reason = entry.skipReason ?? (entry.classification == "idle" ? "疑似闲置，仅手动清理" : "仅手动清理")
            lines.append("\(entry.displayName) · 未执行 · 约 \(fmt(entry.footprintBytes)) · \(reason)")
        } else if !compact ||
                    entry.footprintBytes > GB || ["vibeBoss", "lark", "windowServer", "recording", "noHelper"].contains(entry.reasonCodes.first) {
            lines.append(entry.description)
        }
    }
    return lines
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let cleaner = Cleaner()
    let queue = DispatchQueue(label: "io.github.maccleaner.engine", qos: .utility)
    let whitelist = WhitelistWindow()
    var gate = PressureGate()
    var last: Report?, lastTime: Date?
    var clearHint: Timer?
    var chromeHint = false

    var autoEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "autoClean") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoClean") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.action = #selector(click)
        item.button?.target = self
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        tick()
        Timer.scheduledTimer(withTimeInterval: sampleInterval, repeats: true) { [weak self] _ in self?.tick() }
        if CommandLine.arguments.contains("--whitelist") { whitelist.show() }
    }

    func tick() {
        refreshIcon()
        if gate.observe(pressureLevel(), at: Date.timeIntervalSinceReferenceDate, enabled: autoEnabled) {
            clean(.automatic)
        } else if !gate.busy {
            queue.async { self.cleaner.sample() }
        }
    }

    func refreshIcon() {
        guard let b = item.button else { return }
        let symbol = gate.busy ? "arrow.triangle.2.circlepath" : "memorychip"
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Mac Cleaner")
        let level = pressureLevel()
        img?.isTemplate = level <= 1
        b.image = level <= 1 ? img
            : img?.withSymbolConfiguration(.init(paletteColors: [level >= 4 ? .systemRed : .systemOrange]))
    }

    @objc func click() {
        if NSApp.currentEvent?.type == .rightMouseUp || chromeHint { showMenu() } else { clean(.manual) }
    }

    func clean(_ mode: Mode) {
        guard mode == .automatic || gate.beginManual() else { return }
        let original = mode == .explicitChrome ? last?.plan : nil
        clearHint?.invalidate(); chromeHint = false; item.button?.title = ""
        refreshIcon()
        queue.async {
            let report = self.cleaner.run(mode, chromePlan: original)
            DispatchQueue.main.async {
                self.gate.finish()
                self.last = report; self.lastTime = Date()
                self.refreshIcon()
                if mode == .automatic {
                    self.displayHint(report)
                } else {
                    self.showMenu()
                }
            }
        }
    }

    func displayHint(_ report: Report) {
        item.button?.title = report.availableDeltaBytes.map { ($0 < 0 ? " −" : " +") + fmt($0.magnitude) } ?? ""
        clearHint = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.item.button?.title = ""
            if pressureLevel() >= 2, let chrome = chromeChoice(report) {
                self.chromeHint = true
                self.item.button?.title = " Chrome " + fmt(chrome.footprintBytes)
                self.clearHint = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
                    self?.item.button?.title = ""; self?.chromeHint = false
                }
            }
        }
    }

    func makeMenu(helperInstalled: Bool = FileManager.default.isExecutableFile(atPath: helperPath)) -> NSMenu {
        let m = NSMenu()
        if let t = lastTime, let last {
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            m.addItem(withTitle: "\(f.string(from: t))  \(last.summary)", action: nil, keyEquivalent: "")
            if let chrome = chromeChoice(last) {
                m.addItem(withTitle: "重启 Chrome（约 \(fmt(chrome.footprintBytes))）",
                          action: #selector(menuChrome), keyEquivalent: "").target = self
            }
            for line in detailLines(last, compact: true) {
                m.addItem(withTitle: "    " + line, action: nil, keyEquivalent: "")
            }
            if last.results.isEmpty { m.addItem(withTitle: "    本次没有执行清理", action: nil, keyEquivalent: "") }
            m.addItem(.separator())
        }
        m.addItem(withTitle: "清理", action: #selector(menuClean), keyEquivalent: "").target = self
        let auto = m.addItem(withTitle: "内存紧张时自动清理", action: #selector(toggleAuto), keyEquivalent: "")
        auto.target = self; auto.state = autoEnabled ? .on : .off
        m.addItem(withTitle: "白名单…", action: #selector(openWhitelist), keyEquivalent: "").target = self
        if !helperInstalled {
            m.addItem(withTitle: "安装管理员助手…", action: #selector(installHelper), keyEquivalent: "").target = self
        }
        m.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return m
    }

    func showMenu() {
        item.menu = makeMenu()
        item.button?.performClick(nil)
        item.menu = nil
    }
    @objc func menuClean() { clean(.manual) }
    @objc func menuChrome() { clean(.explicitChrome) }
    @objc func toggleAuto() {
        autoEnabled.toggle()
        _ = gate.observe(1, at: Date.timeIntervalSinceReferenceDate, enabled: false)
    }
    @objc func openWhitelist() { whitelist.show() }

    /// 弹系统的密码框，由用户自己输密码；装的是 App 自带的 install-helper.sh
    @objc func installHelper() {
        guard let script = Bundle.main.path(forResource: "install-helper", ofType: "sh") else { return }
        let source = "do shell script quoted form of \"\(script)\" & \" \" & quoted form of \"\(NSUserName())\" with administrator privileges"
        DispatchQueue.global(qos: .userInitiated).async { _ = shell("/usr/bin/osascript", ["-e", source]) }
    }
}


// MARK: - 入口

func printJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    do {
        let data = try encoder.encode(value)
        FileHandle.standardOutput.write(data)
        print()
    } catch {
        FileHandle.standardError.write(Data("无法生成 JSON\n".utf8))
        exit(1)
    }
}

let arguments = CommandLine.arguments
if arguments.contains("--dry-run") || arguments.contains("--clean") || arguments.contains("--json") {
    let cleaner = Cleaner()
    if arguments.contains("--dry-run") || !arguments.contains("--clean") {
        let plan = cleaner.plan()
        if arguments.contains("--json") { printJSON(plan) }
        else {
            print("内存压力: \(plan.pressureLevel)  仅预览，不执行")
            for warning in plan.warnings { print(warning) }
            for item in plan.items { print(item.description) }
            if plan.selected(.manual).isEmpty { print("没有可清理的") }
        }
    } else {
        let report = cleaner.run(.manual)
        if arguments.contains("--json") { printJSON(report) }
        else {
            print(report.summary)
            for line in detailLines(report, compact: false) { print(line) }
        }
    }
    exit(0)
}

// 已经有一个在跑就不再开第二个
func alreadyRunning(_ executable: String) -> Bool {
    guard let list = allProcs() else { return true }
    return list.contains { $0.path == executable && $0.pid != getpid() && $0.uid == getuid() }
}

/// 装在「应用程序」里时，自己登记开机自启（登录时由系统拉起）
func ensureLoginItem(exe: String = Bundle.main.executablePath ?? "", home: String = NSHomeDirectory()) {
    guard exe.hasPrefix("/Applications/") || exe.hasPrefix(home + "/Applications/") else { return }
    let plist = home + "/Library/LaunchAgents/io.github.maccleaner.plist"
    let want: NSDictionary = ["Label": "io.github.maccleaner", "ProgramArguments": [exe], "RunAtLoad": true, "ProcessType": "Interactive"]
    if let have = NSDictionary(contentsOfFile: plist), have["ProgramArguments"] as? [String] == [exe] { return }
    try? FileManager.default.createDirectory(atPath: (plist as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    want.write(toFile: plist, atomically: true)
}
if let exe = Bundle.main.executablePath, alreadyRunning(exe) { exit(0) }
ensureLoginItem()

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
