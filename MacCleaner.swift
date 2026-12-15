// Mac Cleaner — 常驻菜单栏。--dry-run [--json] 只读，--clean [--json] 手动执行。
import AppKit
import Darwin

// MARK: - 规则

let GB: UInt64 = 1 << 30
let orphanNames: Set<String> = ["node", "python", "python3", "Python", "npx", "npm", "uv", "uvx",
                                "bun", "deno", "tsx"]
func ageLimit(_ key: String, _ fallback: TimeInterval) -> TimeInterval {
    guard let value = Double(ProcessInfo.processInfo.environment[key] ?? ""), value.isFinite, value >= 0 else { return fallback }
    return value
}
let orphanMinAge = ageLimit("MC_ORPHAN_MIN_AGE", 600)
let devServerMinAge = ageLimit("MC_DEV_SERVER_MIN_AGE", 3600)
let devServerIdleAfter: TimeInterval = 3600
let abandonedIdleAfter: TimeInterval = 600
let orphanIdleAfter: TimeInterval = 3600
let idleSessionAfter: TimeInterval = 7200
let sampleInterval: TimeInterval = 30
let devServerCPUPerSecond = 0.1 / sampleInterval  // 每 30 秒 100 毫秒，按实际采样间隔折算
let userServices: Set<String> = ["fileproviderd", "exchangesyncd", "cloudd", "bird", "photoanalysisd", "mediaanalysisd",
                                 "photolibraryd", "suggestd", "corespotlightd", "chronod", "NotificationCenter"]
let chromeID = "com.google.Chrome"

enum ServiceKind: String, Encodable {
    case node, vite, python

    var displayName: String {
        switch self {
        case .node: return "node"
        case .vite: return "Vite"
        case .python: return "Python"
        }
    }

    init?(name: String) {
        switch name.lowercased() {
        case "node", "npx", "npm", "tsx": self = .node
        case "python", "python3", "uv", "uvx": self = .python
        case "vite": self = .vite
        default: return nil
        }
    }

    // 只检查当前用户的 node 启动参数，跳过可执行文件名。不保存或输出参数和环境。
    static func identify(_ p: Proc) -> ServiceKind? {
        guard let kind = ServiceKind(name: p.name) else { return nil }
        guard kind == .node else { return kind }
        guard let vite = runsVite(p.pid) else { return nil }
        return vite ? .vite : .node
    }

    private static func runsVite(_ pid: pid_t) -> Bool? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = 4
        while index < size && buffer[index] != 0 { index += 1 }   // 可执行路径
        while index < size && buffer[index] == 0 { index += 1 }
        guard argc > 0 else { return nil }
        for arg in 0..<argc {
            guard index < size else { return nil }
            let start = index
            while index < size && buffer[index] != 0 { index += 1 }
            if arg > 0, String(decoding: buffer[start..<index], as: UTF8.self).lowercased().contains("vite") {
                return true
            }
            index += 1
        }
        return false
    }
}

enum Whitelist {
    static func matches(_ input: String, name: String, appName: String? = nil, serviceKind: ServiceKind? = nil) -> Bool {
        guard !input.isEmpty else { return false }
        let key = input.lowercased()
        return key == name.lowercased() || key == appName?.lowercased() || key == serviceKind?.rawValue
    }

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

struct DiskUsage: Equatable {
    let read: UInt64, written: UInt64
}

struct Proc {
    let target: Target, ppid: pid_t, uid: uid_t, path: String, tty: Bool
    var footprint: UInt64
    let cpu: UInt64?
    var disk: DiskUsage? = nil
    var pid: pid_t { target.pid }
    var name: String {
        path.withCString { c in
            if let slash = strrchr(c, Int32(UInt8(ascii: "/"))) { return String(cString: slash + 1) }
            return path
        }
    }
    var age: TimeInterval { Date().timeIntervalSince1970 - Double(target.startedAt) / 1e6 }
    var identified: Bool { target.startedAt > 0 && !path.isEmpty }
}

func readProc(_ pid: pid_t, sampling: Bool = false) -> Proc? {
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
        if !sampling, sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size {
            start = Int64(info.kp_proc.p_starttime.tv_sec) * 1_000_000 + Int64(info.kp_proc.p_starttime.tv_usec)
        }
    }
    let path = withUnsafeTemporaryAllocation(of: CChar.self, capacity: 4 * Int(MAXPATHLEN)) { buf in
        proc_pidpath(pid, buf.baseAddress, UInt32(buf.count)) > 0 ? String(cString: buf.baseAddress!) : ""
    }
    var ri = rusage_info_v4()
    let ok = (!sampling || bsd.pbi_uid == getuid()) && withUnsafeMutablePointer(to: &ri) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    } == 0
    return Proc(target: Target(pid: pid, startedAt: start), ppid: pid_t(bsd.pbi_ppid), uid: bsd.pbi_uid,
                path: path, tty: bsd.e_tdev != UInt32.max, footprint: ok ? ri.ri_phys_footprint : 0,
                cpu: ok ? ri.ri_user_time + ri.ri_system_time : nil,
                disk: ok ? DiskUsage(read: ri.ri_diskio_bytesread, written: ri.ri_diskio_byteswritten) : nil)
}

func shell(_ cmd: String, _ args: [String]) -> String? {
    shell(cmd, args, timeout: 5)
}

// 同时读取输出与检查期限，避免子进程卡死或后代持着管道时阻塞整个清理队列。
func shell(_ cmd: String, _ args: [String], timeout: TimeInterval) -> String? {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: cmd); p.arguments = args
    p.standardOutput = pipe; p.standardError = pipe
    let fd = pipe.fileHandleForReading.fileDescriptor
    guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1, (try? p.run()) != nil else { return nil }
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    var buffer = [UInt8](repeating: 0, count: 16384), data = Data()
    defer { if p.isRunning { p.terminate() } }
    while ProcessInfo.processInfo.systemUptime < deadline {
        let n = read(fd, &buffer, buffer.count)
        if n > 0 {
            data.append(contentsOf: buffer.prefix(n))
        } else if n == 0 && !p.isRunning {
            guard p.terminationReason == .exit, p.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } else if n < 0 && errno != EAGAIN && errno != EINTR {
            return nil
        } else {
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            _ = poll(&ready, 1, 10)
        }
    }
    return nil
}

/// 别的用户（root 等）的进程读不到占用，借系统的 top 补上；top 的 MEM 含被压缩的部分
func topFootprints() -> [pid_t: UInt64]? {
    var out: [pid_t: UInt64] = [:]
    guard let output = shell("/usr/bin/top", ["-l", "1", "-stats", "pid,mem"]) else { return nil }
    for line in output.split(separator: "\n") {
        let f = line.split(separator: " ")
        guard f.count == 2, let pid = pid_t(f[0]) else { continue }
        let m = f[1].trimmingCharacters(in: CharacterSet(charactersIn: "+-"))
        guard let unit = m.last, let v = Double(m.dropLast()) else { continue }
        let mul: Double = unit == "G" ? 1073741824 : unit == "M" ? 1048576 : unit == "K" ? 1024 : 1
        out[pid] = UInt64(v * mul)
    }
    return out.isEmpty ? nil : out
}

func processIDs() -> [pid_t]? {
    let count = proc_listallpids(nil, 0)
    guard count > 0 else { return nil }
    var ids = [pid_t](repeating: 0, count: Int(count) + 128)
    let got = proc_listallpids(&ids, Int32(ids.count * MemoryLayout<pid_t>.size))
    guard got > 0, got < ids.count else { return nil }
    return ids.prefix(Int(got)).filter { $0 > 0 }
}

func allProcs() -> [Proc]? {
    processIDs()?.compactMap { readProc($0) }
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
    private var tcp = [pid_t: [Int32: String]]()
    private static let states = ["CLOSED", "LISTEN", "SYN_SENT", "SYN_RECEIVED", "ESTABLISHED",
                                 "CLOSE_WAIT", "FIN_WAIT_1", "CLOSING", "LAST_ACK", "FIN_WAIT_2", "TIME_WAIT"]

    static func read(rechecking: Bool = false, using run: (String, [String]) -> String? = shell) -> Checks? {
        guard let output = run("/bin/launchctl", ["list"]), output.hasSuffix("\n") else { return nil }
        let jobs = output.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
        guard jobs.first?.split(separator: "\t") == ["PID", "Status", "Label"], jobs.count > 1 else { return nil }
        var result = Checks()
        for row in jobs.dropFirst() {
            let fields = row.split(separator: "\t", maxSplits: 2)
            guard fields.count == 3 else { return nil }
            if fields[0] == "-" { continue }
            guard let pid = pid_t(fields[0]), pid > 0 else { return nil }
            result.managed.insert(pid)
        }
        // 执行复查时直接向内核读全部候选套接字，不再枚举全机端口。
        if rechecking { return result }
        guard let sockets = run("/usr/sbin/lsof", ["-nP", "-iTCP", "-FpfT"]), sockets.hasSuffix("\n") else { return nil }
        // -FpfT 每个 p 至少一组 f/TST/TQR/TQS。连着出现 p、缺字段、空状态或截断行都拒绝。
        var pid: pid_t?, fd: Int32?, queues = Set<String>()
        func complete() -> Bool {
            guard let id = pid else { return true }
            guard let number = fd else { return false }
            return result.tcp[id]?[number] != nil && queues == ["TQR=", "TQS="]
        }
        for line in sockets.dropLast().split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("p") {
                guard complete(), let id = pid_t(line.dropFirst()), id > 0, result.tcp[id] == nil else { return nil }
                pid = id; fd = nil
            } else if line.hasPrefix("f") {
                guard let id = pid, fd == nil || complete(), let number = Int32(line.dropFirst()), number >= 0,
                      result.tcp[id]?[number] == nil else { return nil }
                fd = number; queues.removeAll()
            } else if line.hasPrefix("TST=") {
                let state = String(line.dropFirst(4))
                guard let id = pid, let number = fd, result.tcp[id]?[number] == nil,
                      states.contains(state) else { return nil }
                result.tcp[id, default: [:]][number] = state
                switch state {
                case "LISTEN": result.listening.insert(id)
                case "CLOSED", "TIME_WAIT": break
                default: result.connected.insert(id)
                }
            } else if line.hasPrefix("TQR=") || line.hasPrefix("TQS=") {
                guard let id = pid, let number = fd, result.tcp[id]?[number] != nil,
                      UInt64(line.dropFirst(4)) != nil, queues.insert(String(line.prefix(4))).inserted else { return nil }
            } else { return nil }
        }
        return pid != nil && complete() ? result : nil
    }

    // lsof 可以成功退出却整条漏报。向内核确认每个候选的全部 TCP 描述符，包括确实没有 TCP 的情况。
    private func socketStates(_ p: Proc) -> [Int32: String]? {
        let bytes = proc_pidinfo(p.pid, PROC_PIDLISTFDS, 0, nil, 0)
        let stride = MemoryLayout<proc_fdinfo>.stride
        guard bytes > 0 else { return nil }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
        let capacity = Int32(fds.count * stride)
        let used = proc_pidinfo(p.pid, PROC_PIDLISTFDS, 0, &fds, capacity)
        guard used > 0, used < capacity, Int(used) % stride == 0 else { return nil }
        var actual = [Int32: String]()
        for fd in fds.prefix(Int(used) / stride) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(p.pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size else { return nil }
            if socket.psi.soi_kind == SOCKINFO_TCP {
                let index = Int(socket.psi.soi_proto.pri_tcp.tcpsi_state)
                guard Self.states.indices.contains(index) else { return nil }
                actual[fd.proc_fd] = Self.states[index]
            } else if socket.psi.soi_protocol == IPPROTO_TCP &&
                        (socket.psi.soi_family == AF_INET || socket.psi.soi_family == AF_INET6) { return nil }
        }
        return actual
    }

    // 采样和发信号前直接读内核。生成清单时另与完整的 lsof 输出交叉核对。
    mutating func checkSockets(_ p: Proc) -> Bool {
        guard let actual = socketStates(p) else { return false }
        if !tcp.isEmpty { return actual == (tcp[p.pid] ?? [:]) }
        if actual.values.contains("LISTEN") { listening.insert(p.pid) }
        if actual.values.contains(where: { !["CLOSED", "TIME_WAIT", "LISTEN"].contains($0) }) { connected.insert(p.pid) }
        return true
    }
}

func currentPressure() -> Int {   // 1 正常 / 2 紧张 / 4 严重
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

enum Action: String, Encodable { case none, terminate }
enum Mode { case manual, automatic }

struct Item: Encodable {
    let id: String, category: String, name: String, classification: String
    let action: Action, tier: String, targets: [Target], footprintBytes: UInt64
    let defaultSelected: Bool, autoEligible: Bool, reasonCodes: [String], skipReason: String?

    var serviceKind: ServiceKind? = nil

    enum CodingKeys: String, CodingKey {
        case id, category, name, classification, action, tier, targets, footprintBytes, serviceKind
        case defaultSelected, autoEligible, reasonCodes, skipReason
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(category, forKey: .category)
        try c.encode(serviceKind, forKey: .serviceKind)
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
        default: state = "结束"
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
        }
    }
}

struct MemoryReading: Encodable {
    let totalBytes: UInt64
    let availableBytes: Int64?

    init(totalBytes: UInt64 = ProcessInfo.processInfo.physicalMemory, availableBytes: Int64? = availableMemory()) {
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
    }

    enum CodingKeys: String, CodingKey { case totalBytes, availableBytes }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(totalBytes, forKey: .totalBytes)
        try c.encode(availableBytes, forKey: .availableBytes) // 读不到时保留 null
    }
}

struct Plan: Encodable {
    let schemaVersion = 1
    let generatedAt = Date()
    var memory = MemoryReading()  // 面板验收可注入读数；生产路径一律现读
    let pressureLevel: Int
    let items: [Item]
    let warnings: [String]
    let processes: [pid_t: Proc]  // 仅留在内存，执行前比对路径、父子关系和用户
    enum CodingKeys: String, CodingKey { case schemaVersion, generatedAt, memory, pressureLevel, items, warnings }
    func selected(_ mode: Mode) -> Set<String> { Set(items.filter { $0.allowed(in: mode) }.map(\.id)) }
}

enum CleaningProgress {
    case started(String)
    case finished(Outcome)
}

struct Outcome: Encodable, Equatable {
    let id: String, status: String, detail: String
}

struct Report: Encodable {
    let plan: Plan, results: [Outcome]
    let memory: MemoryReading, pressureLevel: Int, availableDeltaBytes: Int64?

    init(plan: Plan, results: [Outcome], before: Int64?) {
        self.plan = plan
        self.results = results
        let after = MemoryReading()
        memory = after
        pressureLevel = currentPressure()
        availableDeltaBytes = before.flatMap { start in after.availableBytes.map { $0 - start } }
    }

    // 空选也没有逐项结果。只有清单同时带警告时才表示本次无法开始。
    var didNotStart: Bool { results.isEmpty && !plan.warnings.isEmpty }

    var summary: String {
        guard let delta = availableDeltaBytes else { return "可用内存变化未知" }
        return "可用内存 " + (delta < 0 ? "−" : "+") + fmt(delta.magnitude)
    }
}

struct Snapshot {
    let procs: [Proc], byPID: [pid_t: Proc], children: [pid_t: [Proc]]
    var checks: Checks?
    var protected: [pid_t: String]
    let chrome: ChromeProcesses
    let serviceKinds: [pid_t: ServiceKind]

    init(_ list: [Proc], checks: Checks?, sampling: Bool = false, previousChrome: ChromeProcesses? = nil, complete: Bool = true) {
        procs = list
        self.checks = checks
        byPID = Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        children = Dictionary(grouping: list.filter { $0.ppid > 1 }, by: \.ppid)
        let matches = Whitelist.items.compactMap { $0["match"] }.filter { !$0.isEmpty }
        let custom = matches.filter { $0 != "com.electron.lark" && $0 != "com.tencent.xinWeChat" }
        let paths = custom.filter { $0.contains("/") }
        let names = custom.filter { !$0.contains("/") }
        let protectVite = names.contains { Whitelist.matches($0, name: "Vite") }
        // 平时没有自定义名称时，采样不需要查询应用列表。
        let apps: [(pid: pid_t, id: String, path: String, name: String)] = sampling && names.isEmpty ? [] : onMain {
            NSWorkspace.shared.runningApplications.compactMap { app -> (pid_t, String, String, String)? in
                guard let url = app.bundleURL else { return nil }
                return (app.processIdentifier, app.bundleIdentifier ?? "", url.path + "/", names.isEmpty ? "" : app.localizedName ?? "")
            }
        }
        let browser = apps.first { $0.id == chromeID }
        var chrome = ChromeProcesses(list, previous: previousChrome, complete: complete,
                                     mainPID: browser?.pid, bundlePath: browser?.path)
        let whitePaths = apps.filter { app in
            matches.contains(app.id) || names.contains { Whitelist.matches($0, name: app.name) }
        }.map(\.path)
        var kinds = [pid_t: ServiceKind]()
        var groups: [pid_t: String] = [:]
        let security = ["/AirWatch/", "/DLP3.0/", "/sangfor/", "/aTrust.app/", "/Microsoft Defender.app/",
                        "/Microsoft/Defender/", "/com.microsoft.wdav.", "/iDesk.app/"]
        let protectWeChat = matches.contains("com.tencent.xinWeChat")
        let uid = getuid()
        for p in list {
            let name = p.name
            var kind: ServiceKind?
            if p.uid == uid, !sampling || !names.isEmpty, orphanNames.contains(name) || name == "vite" {
                // 没有自定义名称的常规采样不需要读启动参数。
                kind = ServiceKind.identify(p)
                kinds[p.pid] = kind
            }
            // 固定路径片段均为 ASCII。一次取出 UTF-8 路径，避免在每个进程上重复桥接和分词。
            p.path.withCString { path in
                func has(_ part: String) -> Bool { strstr(path, part) != nil }
                if has("/VibeBoss.app/") || has("/VibeBoss (dev).app/") { groups[p.pid] = "VibeBoss" }
                else if has("/LarkShell/") || has("/McpService.xpc/") { groups[p.pid] = "飞书 MCP" }
                else if has("/Lark.app/") || has("/Feishu.app/") || has("com.electron.lark") { groups[p.pid] = "飞书" }
                else if name == "WindowServer" { groups[p.pid] = name }
                else if name == "awcmd" || security.contains(where: has) {
                    groups[p.pid] = name == "awcmd" ? "公司管理服务 · awcmd" : "公司管理服务"
                } else {
                    // 已保存的路径仍按路径匹配。按名称添加时不拿目录名当服务名。
                    let appName = names.isEmpty || !has(".app/") ? nil : p.path.split(separator: "/").first { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }
                    if names.contains(where: { Whitelist.matches($0, name: name, appName: appName, serviceKind: kind) }) ||
                        paths.contains(where: p.path.contains) || whitePaths.contains(where: p.path.hasPrefix) ||
                        (protectWeChat && (has("/WeChat.app/") || has("com.tencent.xinWeChat"))) {
                        groups[p.pid] = "白名单 · \(kind?.displayName ?? name)"
                    } else if protectVite && kind == nil && p.uid == uid && ServiceKind(name: name) == .node {
                        groups[p.pid] = "无法确认服务类型"
                    }
                }
            }
        }
        serviceKinds = kinds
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
        // 已命中白名单等保护的成员保留原分组。其余 Chrome 进程和后代均不进入候选。
        let whiteChrome = chrome.mainPID.flatMap { groups[$0] }.flatMap { $0.hasPrefix("白名单") ? $0 : nil }
        var pending = Array(chrome.targets)
        while let target = pending.popLast() {
            let label = groups[target.pid]
            if let whiteChrome, label == nil || label?.hasPrefix("白名单") == true {
                groups[target.pid] = whiteChrome
            } else if label == nil {
                groups[target.pid] = "Chrome"
            }
            for child in children[target.pid] ?? [] where chrome.targets.insert(child.target).inserted {
                pending.append(child.target)
            }
        }
        self.chrome = chrome
        protected = groups
    }

    // 外壳和同级进程如果会一起退出，就必须一起接受两小时的观测。父链断开时无法判断宿主。
    func sessionRoot(_ p: Proc) -> Proc? {
        var current = p, visited = Set<pid_t>()
        while current.ppid != 1 {
            guard visited.insert(current.pid).inserted, let parent = byPID[current.ppid],
                  parent.identified, protected[parent.pid] == nil else { return nil }
            current = parent
        }
        if let parent = byPID[p.ppid], parent.name == "disclaimer" { return parent }
        return p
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
    struct Counters {
        let cpu: UInt64, disk: DiskUsage, parent: pid_t, path: String
    }
    struct Sample {
        let counters: [Target: Counters], at: TimeInterval, since: TimeInterval, listener: Bool
    }
    private var seen: [Target: Sample] = [:]
    private static let timebase: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1e9
    }()
    static func isSession(_ p: Proc) -> Bool { p.name == "claude" || p.name == "codex" }

    mutating func sample(_ snapshot: Snapshot, now: TimeInterval = Date.timeIntervalSinceReferenceDate) {
        guard let checks = snapshot.checks else { seen.removeAll(); return }
        var next = [Target: Sample]()
        for p in snapshot.procs where p.uid == getuid() && snapshot.protected[p.pid] == nil {
            let session = Self.isSession(p)
            guard session || (p.ppid == 1 && orphanNames.contains(p.name)) else { continue }
            guard let root = session ? snapshot.sessionRoot(p) : p, next[root.target] == nil else { continue }
            let tree = snapshot.tree(root)
            let listener = !session && checks.listening.contains(root.pid)
            guard tree.allSatisfy({ $0.identified && $0.uid == getuid() && !$0.tty &&
                $0.cpu != nil && $0.disk != nil && snapshot.protected[$0.pid] == nil &&
                !checks.connected.contains($0.pid) && !checks.managed.contains($0.pid) &&
                ($0.pid == root.pid && !session || !checks.listening.contains($0.pid)) }),
                completeTree(tree) else { continue }
            let counters = Dictionary(uniqueKeysWithValues: tree.map {
                ($0.target, Counters(cpu: $0.cpu!, disk: $0.disk!, parent: $0.ppid, path: $0.path))
            })
            var since = now
            if let old = seen[root.target], old.listener == listener, old.counters.keys == counters.keys,
               now >= old.at, now - old.at <= sampleInterval * 1.5 {
                var delta = 0.0
                for (id, value) in counters {
                    guard let prior = old.counters[id], value.cpu >= prior.cpu, value.disk == prior.disk,
                          value.parent == prior.parent, value.path == prior.path else { delta = .infinity; break }
                    delta += Double(value.cpu - prior.cpu) * Self.timebase
                }
                // Vite 心跳有少量开销。非监听任务和 AI 会话则要求 CPU 完全不涨。
                if listener ? delta < max(1, now - old.at) * devServerCPUPerSecond : delta == 0 { since = old.since }
            }
            next[root.target] = Sample(counters: counters, at: now, since: since, listener: listener)
        }
        seen = next
    }

    mutating func reset(_ target: Target) { seen.removeValue(forKey: target) }

    func duration(_ p: Proc) -> TimeInterval {
        guard let entry = seen[p.target] else { return 0 }
        return entry.at - entry.since
    }
}

// MARK: - 生成清单

final class Cleaner {
    private var tracker = IdleTracker()
    private var hosts = [Target: String]()  // 仅本次运行，PID 复用时不会继承旧归属
    private let readChecks: (Bool) -> Checks?
    init(readChecks: (() -> Checks?)? = nil) {
        self.readChecks = { rechecking in
            if let readChecks { return readChecks() }
            return Checks.read(rechecking: rechecking)
        }
    }

    // 菜单采样和每次重查都更新归属。即使中间宿主已退出，脱离的工具及其新后代也继续受保护。
    private func observe(_ input: Snapshot, now: TimeInterval, sampling: Bool = false) -> Snapshot {
        var s = input
        // 已知归属只需 PID 和启动时间。路径可能暂时不可读，执行时仍要求完整身份。
        for p in s.procs where p.pid > 0 && p.target.startedAt > 0 {
            if let label = s.protected[p.pid], label != "当前调用链" {
                if p.ppid != 1 || !label.hasPrefix("白名单") { hosts[p.target] = label }
            } else if let label = hosts[p.target] {
                for member in s.tree(p) where s.protected[member.pid] == nil {
                    s.protected[member.pid] = label
                    if member.target.startedAt > 0 { hosts[member.target] = label }
                }
            }
        }
        if var checks = s.checks {
            var inspected = Set<pid_t>()
            for p in s.procs where p.uid == getuid() && s.protected[p.pid] == nil {
                let root: Proc
                if IdleTracker.isSession(p) {
                    guard let owner = s.sessionRoot(p) else { continue }
                    root = owner
                } else if (p.ppid == 1 && orphanNames.contains(p.name)) || (!sampling && userServices.contains(p.name) && p.footprint > GB / 2) {
                    root = p
                } else { continue }
                if checks.managed.contains(root.pid) && !userServices.contains(root.name) { continue }
                let tree = s.tree(root)
                if tree.contains(where: { s.protected[$0.pid] != nil || $0.uid != getuid() }) { continue }
                if !tree.allSatisfy({ !inspected.insert($0.pid).inserted || checks.checkSockets($0) }) {
                    s.checks = nil
                    break
                }
            }
            if s.checks != nil { s.checks = checks }
        }
        tracker.sample(s, now: now)
        return s
    }

    func sample(chrome: ChromeMonitor? = nil) {
        guard let ids = processIDs() else {
            tracker = IdleTracker()
            chrome?.unavailable()
            return
        }
        // 仅移除内核确认已消失的 PID。读不到属性的存活进程不能丢失已有保护。
        let live = Set(ids)
        hosts = hosts.filter { live.contains($0.key.pid) }
        let list = ids.compactMap { readProc($0, sampling: true) }
        let snapshot = Snapshot(list, checks: Checks(), sampling: true, previousChrome: chrome?.previous,
                                complete: list.count == ids.count)
        _ = observe(snapshot, now: Date.timeIntervalSinceReferenceDate, sampling: true)
        chrome?.observe(snapshot.chrome)
    }

    func plan(rechecking: Bool = false) -> Plan {
        guard var list = allProcs() else {
            tracker = IdleTracker()
            return Plan(pressureLevel: currentPressure(), items: [], warnings: ["没能读取正在运行的程序，这次全部保留"], processes: [:])
        }
        // top 只补充其他用户进程的展示数字，发信号前无需再查询。
        if !rechecking {
            guard let top = topFootprints() else { return makePlan(Snapshot(list, checks: nil)) }
            for i in list.indices where list[i].footprint == 0 { list[i].footprint = top[list[i].pid] ?? 0 }
        }
        return makePlan(Snapshot(list, checks: readChecks(rechecking)))
    }

    func makePlan(_ snapshot: Snapshot, now: TimeInterval = Date.timeIntervalSinceReferenceDate) -> Plan {
        let s = observe(snapshot, now: now)
        let checks = s.checks ?? Checks()
        var items: [Item] = [], accounted = Set<pid_t>()

        func add(_ category: String, _ name: String, _ group: [Proc], _ reason: String,
                 _ skip: String? = nil, action: Action = .none, kind: String = "candidate", auto: Bool = false) {
            guard let root = group.first else { return }
            let unavailable = s.checks == nil && action != .none
            let effective: Action = unavailable ? .none : action
            let target = root.target
            let size = group.reduce(UInt64(0)) { $0 + $1.footprint }
            items.append(Item(id: "\(category):\(target.pid):\(target.startedAt)", category: category, name: name,
                              classification: effective == .none ? "protected" : kind, action: effective,
                              tier: effective == .none ? "none" : (auto ? "light" : "heavy"),
                              targets: group.map(\.target), footprintBytes: size,
                              defaultSelected: effective != .none, autoEligible: effective != .none && auto,
                              reasonCodes: unavailable ? ["queryFailed"] : [reason],
                              skipReason: unavailable ? "查询失败，已保护" : skip,
                              serviceKind: category == "devServer" || category == "orphan" || reason == "whitelist"
                                  ? s.serviceKinds[root.pid] : nil))
            accounted.formUnion(group.map(\.pid))
        }

        let protected = Dictionary(grouping: s.procs.filter { s.protected[$0.pid] != nil }) { s.protected[$0.pid]! }
        for (label, members) in protected {
            let code: String, reason: String
            switch label {
            case "VibeBoss": code = "vibeBoss"; reason = "会话和工具由 VibeBoss 自行回收"
            case "飞书", "飞书 MCP": code = "lark"; reason = "飞书及其工具服务"
            case "Chrome":
                // 主进程排在第一位，面板据此取应用图标。
                func order(_ p: Proc) -> pid_t { p.pid == s.chrome.mainPID ? 0 : p.pid }
                let group = members.sorted { order($0) < order($1) }
                add("chrome", label, group, "chrome", "由 Chrome 管理内存")
                continue
            case "无法确认服务类型": code = "queryFailed"; reason = "无法确认是否在白名单中，已保留"
            case "WindowServer": code = "windowServer"; reason = "系统窗口服务"
            case "系统托管": code = "launchd"; reason = "由系统管理，留给系统处理"
            case "当前调用链": code = "caller"; reason = "清理工具及其调用者"
            case let name where name.hasPrefix("公司管理服务"): code = "managedSoftware"; reason = "公司管理服务"
            default: code = "whitelist"; reason = "白名单"
            }
            add("protected", code == "launchd" ? "系统管理的程序" : label, members.sorted { $0.pid < $1.pid }, code, reason)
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
                protect("protectedTree", "关联的程序需要保留"); continue
            }
            // PID 1 也是系统会话的首进程。即使托管列表漏行，也不清同会话或会话不明的进程。
            if checks.managed.contains(p.pid) {
                hosts[p.target] = "系统托管"
                protect("launchd", "由系统管理，留给系统处理"); continue
            }
            if getsid(p.pid) <= 1 { protect("systemSession", "属于系统会话或会话未知"); continue }
            if group.contains(where: { checks.connected.contains($0.pid) }) {
                protect("connected", "仍有连接，已保留"); continue
            }
            guard group.count == 1, completeTree(group) else {
                protect("unknownChild", "有子进程或无法确认子进程状态"); continue
            }
            guard p.age > (listener ? devServerMinAge : orphanMinAge) else {
                protect("tooYoung", "运行时间不足"); continue
            }
            if !listener {
                add(type, name, group, "orphanNoConnections", action: .terminate,
                    auto: p.age > devServerMinAge && tracker.duration(p) >= orphanIdleAfter)
                continue
            }
            switch directoryState(p.pid) {
            case .missing:
                add(type, name, group, "workspaceRemoved", action: .terminate, kind: "abandoned", auto: tracker.duration(p) >= abandonedIdleAfter)
            case .present where tracker.duration(p) >= devServerIdleAfter:
                add(type, name, group, "observedIdle", action: .terminate, kind: "idle")
            case .present: protect("insufficientObservation", "观测不足，需连续闲置 1 小时")
            case .unknown: protect("unknownDirectory", "工作目录状态未知")
            }
        }

        // AI 会话绝不回落到普通孤儿规则。判定和执行都以同一棵树为准。
        for p in s.procs where p.uid == getuid() && IdleTracker.isSession(p) && !accounted.contains(p.pid) {
            let name = "\(p.name) 会话"
            guard let root = s.sessionRoot(p) else {
                add("aiSession", name, [p], "unknownParent", "无法确认完整宿主链"); continue
            }
            let group = s.tree(root)
            let independent = p.name == "claude" ? p.path.contains("/Application Support/Claude/claude-code/") :
                              !p.path.contains("Codex.app")
            guard independent, tracker.duration(root) >= idleSessionAfter, completeTree(group),
                  group.allSatisfy({ !accounted.contains($0.pid) && !checks.listening.contains($0.pid) &&
                      !checks.connected.contains($0.pid) && !checks.managed.contains($0.pid) }) else {
                add("aiSession", name, [p], "sessionProtected", "还不能确认这个 AI 会话已经独立运行并闲置满 2 小时")
                continue
            }
            add("aiSession", name, group, "idleSession", action: .terminate)
        }

        for p in s.procs where p.uid == getuid() && !accounted.contains(p.pid) && p.identified &&
            userServices.contains(p.name) && p.footprint > GB / 2 &&
            (p.path.hasPrefix("/System/") || p.path.hasPrefix("/usr/")) {
            guard s.children[p.pid] == nil, !checks.listening.contains(p.pid) else { continue }
            add("userService", p.name, [p], "largeUserService", action: .terminate)
        }
        for p in s.procs where p.footprint > GB && !accounted.contains(p.pid) {
            add("other", p.name.isEmpty ? "未知进程" : p.name, [p],
                p.uid == 0 ? "rootService" : "noRule", p.uid == 0 ? "系统服务" : "不在清理范围")
        }
        items.sort { $0.footprintBytes == $1.footprintBytes ? $0.id < $1.id : $0.footprintBytes > $1.footprintBytes }
        return Plan(pressureLevel: currentPressure(), items: items,
                    warnings: s.checks == nil ? ["没能确认所有程序的状态，这次全部保留"] : [], processes: s.byPID)
    }

    private func execute(_ input: Plan, selectedIDs: Set<String>, mode: Mode,
                         onProgress: (CleaningProgress) -> Void) -> Report {
        let before = availableMemory()
        let chosen = input.items.filter { selectedIDs.contains($0.id) }
        var queryFailed = !input.warnings.isEmpty
        let results = chosen.map { item -> Outcome in
            onProgress(.started(item.id))
            func result(_ status: String, _ detail: String) -> Outcome {
                let outcome = Outcome(id: item.id, status: status, detail: detail)
                onProgress(.finished(outcome))
                return outcome
            }
            guard item.allowed(in: mode) else { return result("skipped", "这次清理不包括它，已保留") }
            // 每次都重查资格。只有第一次复查的计数能作为判断等待期间是否活动的基准。
            func revalidate() -> [pid_t: Proc]? {
                guard !queryFailed else { return nil }
                let fresh = plan(rechecking: true)
                if !fresh.warnings.isEmpty { queryFailed = true; return nil }
                guard let current = fresh.items.first(where: { $0.id == item.id }),
                      current.allowed(in: mode), current.action == item.action,
                      current.classification == item.classification, Set(current.targets) == Set(item.targets),
                      item.targets.allSatisfy({ target in
                          guard let prior = input.processes[target.pid], let live = fresh.processes[target.pid] else { return false }
                          return prior.target == target && live.target == target && prior.uid == live.uid &&
                              prior.ppid == live.ppid && prior.path == live.path
                      }) else { return nil }
                return fresh.processes
            }
            func matches(_ target: Target) -> Bool {
                guard let prior = input.processes[target.pid], let p = readProc(target.pid) else { return false }
                return p.identified && p.target == target && p.uid == prior.uid && p.path == prior.path && p.ppid == prior.ppid
            }
            guard let root = item.targets.first, let baseline = revalidate(), matches(root) else {
                return result("skipped", "它的状态变了，已保留")
            }
            let group = item.targets.compactMap { input.processes[$0.pid] }
            // 所有慢查询结束后，再从内核读整棵树。活动恢复或计数缺失时，重新累计闲置时间。
            func stillQuiet() -> Bool {
                guard group.count == item.targets.count, completeTree(group),
                      group.allSatisfy({ prior in
                          guard let start = baseline[prior.pid], let end = readProc(prior.pid) else { return false }
                          return end.target == prior.target && end.uid == prior.uid && end.ppid == prior.ppid &&
                              end.path == prior.path && end.cpu != nil && end.cpu == start.cpu &&
                              end.disk != nil && end.disk == start.disk
                      }) else {
                    tracker.reset(root)
                    return false
                }
                return true
            }
            guard stillQuiet() else { return result("skipped", "刚才又在工作，已跳过") }
            for target in item.targets.reversed() {
                guard matches(target) else { return result("skipped", "已无法确认是同一个程序，已保留") }
                guard Darwin.kill(target.pid, SIGTERM) == 0 else { return result("failed", "没能通知它退出") }
            }
            func waiting() -> Bool {
                item.targets.contains { readProc($0.pid)?.target == $0 }
            }
            for _ in 0..<20 {
                if !waiting() { break }
                Thread.sleep(forTimeInterval: 0.1)
            }
            if waiting() && mode == .manual {
                guard revalidate() != nil, stillQuiet() else {
                    tracker.reset(root)
                    return result("skipped", "它的状态变了，已停止尝试")
                }
                for target in item.targets.reversed() {
                    guard matches(target) else { return result("skipped", "已无法确认是同一个程序，已保留") }
                    guard Darwin.kill(target.pid, SIGKILL) == 0 else { return result("failed", "程序还没退出") }
                }
                Thread.sleep(forTimeInterval: 0.15)
            }
            return waiting() ? result("failed", "程序还没退出") : result("terminated", "已结束")
        }
        return Report(plan: input, results: results, before: before)
    }

    /// 面板传回原始清单和勾选集合。独立命令行与自动清理在拿到执行锁后自行生成清单。
    /// onPlan 在拿到锁、定下本次清单和勾选后、执行前调用一次，面板据此显示逐项进度。
    func run(_ mode: Mode, preview: Plan? = nil, selectedIDs: Set<String>? = nil,
             onProgress: (CleaningProgress) -> Void = { _ in },
             onPlan: (Plan, Set<String>) -> Void = { _, _ in }) -> Report {
        let fd = open(Bundle.main.executablePath ?? "", O_RDONLY | O_CLOEXEC)
        defer { if fd >= 0 { close(fd) } }
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let empty = Plan(pressureLevel: currentPressure(), items: [], warnings: ["这次未能开始清理，请稍后重试"], processes: [:])
            return Report(plan: empty, results: [], before: nil)
        }
        let input = preview ?? plan()
        let ids = selectedIDs ?? (preview == nil ? input.selected(mode) : [])
        onPlan(input, ids)
        return execute(input, selectedIDs: ids, mode: mode, onProgress: onProgress)
    }
}

// MARK: - Chrome

// 采样复用已读的进程表。保留上次的安装路径和精确身份，也能认出改名的 App 和尚未退出的助手。
struct ChromeProcesses {
    enum Presence { case running, exited, unknown }
    private(set) var bundlePath: String
    private(set) var mainPID: pid_t?
    var targets = Set<Target>()
    private(set) var complete: Bool

    var presence: Presence {
        if !targets.isEmpty { return .running }
        return complete ? .exited : .unknown
    }

    init(_ list: [Proc], previous: ChromeProcesses? = nil, complete: Bool = true,
         mainPID: pid_t? = nil, bundlePath: String? = nil) {
        self.complete = complete
        self.mainPID = mainPID
        self.bundlePath = bundlePath ?? previous?.bundlePath ?? "/Applications/Google Chrome.app/"
        let uid = getuid()
        for p in list where p.uid == uid {
            if !p.identified { self.complete = false }
            // 常规采样不查询 NSWorkspace。用路径匹配，避免逐进程创建应用对象。
            let name = p.name
            let main = p.pid == mainPID || name == "Google Chrome"
            if main, let range = p.path.range(of: "/Contents/MacOS/", options: .backwards) {
                self.mainPID = p.pid
                self.bundlePath = String(p.path[...range.lowerBound])
            }
            if main || previous?.targets.contains(p.target) == true ||
                p.path.hasPrefix(self.bundlePath) || p.path.withCString({ strstr($0, "/Google Chrome.app/") != nil }) ||
                name.hasPrefix("Google Chrome Helper") {
                targets.insert(p.target)
            }
        }
    }

    // 进程表即使看似完整也可能漏行。再向内核逐一核对上次见到的身份，查询失败不能算已退出。
    func confirmExit() -> Bool {
        guard let ids = processIDs() else { return false }
        for target in targets {
            var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.size
            var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, target.pid]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return false }
            if size == 0 { continue }
            guard size == MemoryLayout<kinfo_proc>.size else { return false }
            let start = info.kp_proc.p_starttime
            let micros = Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec)
            guard target.startedAt > 0, micros > 0, micros != target.startedAt else { return false }
        }
        let list = ids.compactMap { readProc($0, sampling: true) }
        return ChromeProcesses(list, previous: self, complete: ids.count == list.count).presence == .exited
    }
}

enum ChromeSaving { case maximum, disabled, waitingForExit, unknown }

// 仅由常驻 App 在引擎队列使用。启动和观察到运行后各检查一次，读不清时留到下轮。
final class ChromeMonitor {
    let file: URL
    private(set) var previous: ChromeProcesses?
    private(set) var saving: ChromeSaving = .unknown
    private var lastCheck: ChromeSaving?
    private var pending = true

    init(file: URL) { self.file = file }

    func unavailable() { saving = .unknown }

    func observe(_ processes: ChromeProcesses, confirmExit: (() -> Bool)? = nil) {
        switch processes.presence {
        case .running:
            var remembered = processes
            if !processes.complete, let previous {
                // 不把旧成员混进本轮清单，它们只用于后续采样和退出确认。
                remembered.targets.formUnion(previous.targets)
            }
            previous = remembered
            pending = true
            saving = lastCheck ?? .waitingForExit
        case .unknown:
            unavailable()
        case .exited:
            if pending {
                let result = ChromePreference.maximize(at: file, confirmExit: confirmExit ?? (previous ?? processes).confirmExit)
                pending = result == nil
                lastCheck = result ?? .unknown
                if !pending { previous = processes }
            }
            saving = lastCheck ?? .unknown
        }
    }
}

// Local State 包含大量与节省程度无关的数据。按 JSON 语法走到目标值，记录它的字节位置，
// 不把数字转成浮点数，也不重新序列化。歧义键、非法转义、尾逗号或结构不符都放弃。
private struct ChromeSettings {
    private enum Invalid: Error { case json }
    private let bytes: [UInt8]
    private var cursor = 0
    private(set) var levelOffset = -1
    private(set) var saving: ChromeSaving = .unknown

    init(_ data: Data) throws {
        bytes = Array(data)
        try object(depth: 0, path: [])
        whitespace()
        guard cursor == bytes.count, levelOffset >= 0 else { throw Invalid.json }
    }

    private mutating func whitespace() {
        while cursor < bytes.count {
            switch bytes[cursor] {
            case 9, 10, 13, 32: cursor += 1
            default: return
            }
        }
    }

    private mutating func take(_ char: Unicode.Scalar) -> Bool {
        guard cursor < bytes.count, bytes[cursor] == char.value else { return false }
        cursor += 1
        return true
    }

    private mutating func string() throws -> String {
        let start = cursor
        guard take("\"") else { throw Invalid.json }
        var escaped = false
        while cursor < bytes.count {
            if take("\"") {
                if escaped {
                    return try JSONDecoder().decode(String.self, from: Data(bytes[start..<cursor]))
                }
                guard let text = String(bytes: bytes[(start + 1)..<(cursor - 1)], encoding: .utf8) else { throw Invalid.json }
                return text
            }
            if take("\\") { escaped = true }
            guard cursor < bytes.count, bytes[cursor] >= 32 else { throw Invalid.json }
            cursor += 1
        }
        throw Invalid.json
    }

    private mutating func digits() throws {
        let start = cursor
        while cursor < bytes.count, (48...57).contains(bytes[cursor]) { cursor += 1 }
        guard cursor > start else { throw Invalid.json }
    }

    private mutating func value(depth: Int, path: [String]?) throws {
        guard depth <= 128, cursor < bytes.count else { throw Invalid.json }
        switch bytes[cursor] {
        case 123: try object(depth: depth, path: path)
        case 91:
            cursor += 1
            whitespace()
            if take("]") { return }
            repeat {
                whitespace()
                try value(depth: depth + 1, path: nil)
                whitespace()
            } while take(",")
            guard take("]") else { throw Invalid.json }
        case 34: _ = try string()
        case 116, 102, 110:
            let literal = bytes[cursor] == 116 ? "true" : bytes[cursor] == 102 ? "false" : "null"
            guard bytes[cursor...].starts(with: literal.utf8) else { throw Invalid.json }
            cursor += literal.utf8.count
        default:
            _ = take("-")
            if !take("0") { try digits() }
            if take(".") { try digits() }
            if take("e") || take("E") {
                if !take("-") { _ = take("+") }
                try digits()
            }
        }
    }

    private mutating func object(depth: Int, path: [String]?) throws {
        whitespace()
        guard take("{") else { throw Invalid.json }
        whitespace()
        if take("}") { return }
        var keys = Set<String>()
        repeat {
            whitespace()
            let key = try string()
            whitespace()
            guard keys.insert(key).inserted, take(":") else { throw Invalid.json }
            whitespace()
            let start = cursor
            try value(depth: depth + 1, path: depth < 2 ? path.map { $0 + [key] } : nil)
            if path == ["performance_tuning", "high_efficiency_mode"] {
                if key == "aggressiveness" {
                    guard cursor == start + 1, (48...50).contains(bytes[start]) else { throw Invalid.json }
                    levelOffset = start
                } else if key == "state" {
                    if cursor == start + 1 && bytes[start] == 50 { saving = .maximum }
                    if cursor == start + 1 && bytes[start] == 48 { saving = .disabled }
                }
            }
            whitespace()
        } while take(",")
        guard take("}") else { throw Invalid.json }
    }
}

enum ChromePreference {
    // nil 表示这轮未完成，稍后再试。已确认最大档但开关未知则返回 .unknown，不重复读文件。
    static func maximize(at url: URL, confirmExit: () -> Bool) -> ChromeSaving? {
        guard confirmExit() else { return nil }
        do {
            let fm = FileManager.default
            let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard metadata.isRegularFile == true, metadata.isSymbolicLink == false else { return nil }
            let original = try Data(contentsOf: url)
            let settings = try ChromeSettings(original)
            let offset = settings.levelOffset
            if original[offset] == UInt8(ascii: "2") { return settings.saving }
            var data = original
            data[offset] = UInt8(ascii: "2")
            let backup = url.appendingPathExtension("maccleaner-\(UUID().uuidString).bak")
            let staged = url.appendingPathExtension("maccleaner-\(UUID().uuidString).tmp")
            guard confirmExit(), try Data(contentsOf: url) == original else { return nil }
            try fm.copyItem(at: url, to: backup)
            guard try Data(contentsOf: backup) == original else { return nil }
            // 先在同一目录写好临时文件，最后一次核对和原子替换间不再序列化或写数据。
            try fm.copyItem(at: backup, to: staged)
            defer { try? fm.removeItem(at: staged) }
            try data.write(to: staged)
            // 读回待替换文件，目标数字必须为 2，其余每个字节都必须与原文件相同。
            guard try Data(contentsOf: staged) == data,
                  confirmExit(), try Data(contentsOf: url) == original,
                  rename(staged.path, url.path) == 0 else { return nil }
            return settings.saving
        } catch { return nil }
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

func detailLines(_ report: Report, compact: Bool) -> [String] {
    var lines = report.plan.warnings
    for entry in report.plan.items {
        if let result = report.results.first(where: { $0.id == entry.id }) {
            lines.append("\(entry.displayName) · \(result.detail) · 原占用 \(fmt(entry.footprintBytes))")
        } else if entry.action != .none {
            let reason: String
            if let skip = entry.skipReason { reason = skip }
            else if entry.classification == "idle" { reason = "疑似闲置，仅手动清理" }
            else if entry.classification == "abandoned" { reason = "自动清理需连续闲置 10 分钟" }
            else if entry.category == "orphan" { reason = "自动清理需连续闲置 1 小时" }
            else { reason = "仅手动清理" }
            lines.append("\(entry.displayName) · 未执行 · 约 \(fmt(entry.footprintBytes)) · \(reason)")
        } else if !compact ||
                    entry.footprintBytes > GB || ["vibeBoss", "lark", "windowServer"].contains(entry.reasonCodes.first) {
            lines.append(entry.description)
        }
    }
    return lines
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let cleaner = Cleaner()
    let queue = DispatchQueue(label: "io.github.maccleaner.engine", qos: .utility)
    lazy var panel = PanelController(host: self)
    var gate = PressureGate()
    /// 当前或刚结束的清理。关闭面板不取消，再打开继续显示；看过结果后释放，不长期留着进程快照。
    var task: CleaningTask?
    var clearHint: Timer?
    let chrome = ChromeMonitor(file: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Google/Chrome/Local State"))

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
    }

    func tick() {
        refreshIcon()
        if gate.observe(currentPressure(), at: Date.timeIntervalSinceReferenceDate, enabled: autoEnabled) {
            clean(.automatic)
        } else if !gate.busy {
            queue.async { self.cleaner.sample(chrome: self.chrome) }
        }
    }

    func refreshIcon() {
        guard let b = item.button else { return }
        let symbol = gate.busy ? "arrow.triangle.2.circlepath" : "memorychip"
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Mac Cleaner")
        let level = currentPressure()
        img?.isTemplate = level <= 1
        b.image = level <= 1 ? img
            : img?.withSymbolConfiguration(.init(paletteColors: [level >= 4 ? .systemRed : .systemOrange]))
    }

    /// 左键开关面板，右键（或按住 Control 点）只弹「退出」。
    @objc func click() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            panel.close()
            item.menu = quitMenu()
            item.button?.performClick(nil)
            item.menu = nil
        } else if let button = item.button {
            panel.toggle(from: button)
        }
    }

    func quitMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return menu
    }

    func preview(_ completion: @escaping (Plan, ChromeSaving) -> Void) {
        queue.async {
            let plan = self.cleaner.plan()
            let saving = self.chrome.saving
            DispatchQueue.main.async { completion(plan, saving) }
        }
    }

    // 主线程只管门禁、任务状态和界面。事件和完成通知按引擎发出顺序排入主队列。
    @discardableResult
    func clean(_ mode: Mode, preview: Plan? = nil, selectedIDs: Set<String>? = nil,
               onProgress: ((CleaningProgress) -> Void)? = nil, completion: ((Report) -> Void)? = nil) -> Bool {
        guard mode == .automatic || gate.beginManual() else { return false }
        clearHint?.invalidate()
        clearHint = nil
        item.button?.title = ""
        refreshIcon()
        let current = CleaningTask(automatic: mode == .automatic)
        if let preview { current.planned(preview, selectedIDs ?? []) }
        task = current
        panel.refresh()
        queue.async {
            let report = self.cleaner.run(mode, preview: preview, selectedIDs: selectedIDs, onProgress: { event in
                DispatchQueue.main.async {
                    current.apply(event)
                    self.panel.refresh()
                    onProgress?(event)
                }
            }, onPlan: { plan, ids in
                guard preview == nil else { return }
                DispatchQueue.main.async { current.planned(plan, ids); self.panel.refresh() }
            })
            DispatchQueue.main.async {
                self.gate.finish()
                current.report = report
                self.refreshIcon()
                if mode == .automatic { self.displayHint(report) }
                self.panel.refresh()
                completion?(report)
            }
        }
        return true
    }

    /// 自动清完后图标旁显示 4 秒；这 4 秒内点开看到的是这次结果，过后回到普通预览。
    func displayHint(_ report: Report) {
        item.button?.title = report.availableDeltaBytes.map { ($0 < 0 ? " −" : " +") + fmt($0.magnitude) } ?? ""
        clearHint = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.item.button?.title = ""
            self.clearHint = nil
            if !self.panel.isOpen, self.task?.finished == true { self.task = nil }
        }
    }

    @objc func toggleAuto() {
        autoEnabled.toggle()
        _ = gate.observe(1, at: Date.timeIntervalSinceReferenceDate, enabled: false)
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

@main
enum MacCleaner {
    static func main() {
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

        if let exe = Bundle.main.executablePath, alreadyRunning(exe) { exit(0) }
        ensureLoginItem()

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
