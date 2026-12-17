// Mac Cleaner — 常驻菜单栏。--dry-run [--json] 只读，--clean [--json] 手动执行。
import AppKit
import Darwin
import ServiceManagement
import Combine
import CryptoKit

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

    static func identify(_ p: Proc) -> ServiceKind? {
        guard let kind = ServiceKind(name: p.name) else { return nil }
        guard kind == .node else { return kind }
        let vite = LaunchArguments.contains(p) { arg in
            arg.split(separator: "/").contains { $0.lowercased() == "vite" }
        }
        return vite.map { $0 ? .vite : .node }
    }
}

// 只检查当前用户的 argv，跳过可执行文件名，按 argc 截止。不保存或输出参数和环境。
private enum LaunchArguments {
    static func contains(_ p: Proc, matching: (String) -> Bool) -> Bool? {
        guard p.uid == getuid() else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, p.pid]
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
            if arg > 0, matching(String(decoding: buffer[start..<index], as: UTF8.self)) { return true }
            index += 1
        }
        return false
    }
}

enum AppHelper {
    case script, native, bundledMCP

    static func classify(_ argument: String, bundle: String) -> AppHelper? {
        guard !argument.hasPrefix("-"),
              ["js", "cjs", "mjs", "ts", "py", "rb", "sh", "zsh", "pl", "scpt"]
                .contains((argument as NSString).pathExtension.lowercased()) else { return nil }
        // 宿主已消失时不能把打开脚本文档的普通应用当孤儿，须能确认包内的 MCP 入口。
        let resources = bundle + "Contents/Resources/"
        let parts = argument.dropFirst(resources.count).split(separator: "/")
        if argument.hasPrefix(resources), !parts.contains(".."),
           parts.contains("mcp") || parts.last?.hasPrefix("mcp-server.") == true { return .bundledMCP }
        return .script
    }

    static func detect(_ p: Proc) -> AppHelper? {
        guard let bundle = p.outerBundle else { return nil }
        // 有些应用另带一个原生工具程序。只用包声明的主程序作区分，不凭辅助程序名增加清理资格。
        if p.ppid > 1, let primary = Bundle(path: bundle)?.executableURL, primary.lastPathComponent != p.name {
            return .native
        }
        var role: AppHelper?
        _ = LaunchArguments.contains(p) { arg in
            role = classify(arg, bundle: bundle)
            return role != nil
        }
        return role
    }
}

enum Whitelist {
    static func validatedName(_ input: String) -> String? {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.count >= 2 && !name.contains("/") ? name : nil
    }

    // 仅去重，不从运行环境或服务种类推断两个条目是否相互覆盖。
    static func sameName(_ lhs: String, _ rhs: String) -> Bool {
        lhs.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ==
            rhs.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func nameEntry(_ input: String, existing: [[String: String]]) -> [String: String]? {
        guard let name = validatedName(input),
              !existing.contains(where: { sameName(name, $0["name"] ?? "") }) else { return nil }
        return ["name": name, "match": name]
    }

    // 选取应用时既有格式为显示名 + /名称.app/，手输时两个字段相同。旧的无效输入只忽略，不改偏好。
    static func matchKey(_ entry: [String: String]) -> String? {
        guard let match = entry["match"] else { return nil }
        if let name = entry["name"], name != match, match.hasPrefix("/"), match.hasSuffix(".app/"),
           !match.dropFirst().dropLast().contains("/") { return match }
        return validatedName(match)
    }

    static func matches(_ input: String, name: String, appName: String? = nil, serviceKind: ServiceKind? = nil) -> Bool {
        guard let key = validatedName(input)?.lowercased() else { return false }
        return key == name.lowercased() || key == appName?.lowercased() || key == serviceKind?.rawValue
    }

    static let key = "whitelist"
    static let defaults = [["name": "飞书", "match": "com.electron.lark"], ["name": "飞书（新版）", "match": "com.bytedance.macos.feishu"], ["name": "微信", "match": "com.tencent.xinWeChat"]]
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
    var hasFootprint = true
    var pid: pid_t { target.pid }
    var name: String {
        path.withCString { c in
            if let slash = strrchr(c, Int32(UInt8(ascii: "/"))) { return String(cString: slash + 1) }
            return path
        }
    }
    var age: TimeInterval { Date().timeIntervalSince1970 - Double(target.startedAt) / 1e6 }
    var identified: Bool { target.startedAt > 0 && !path.isEmpty }

    func matches(_ live: Proc?) -> Bool {
        guard let live else { return false }
        return identified && live.target == target && live.uid == uid && live.path == path && live.ppid == ppid
    }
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
                disk: ok ? DiskUsage(read: ri.ri_diskio_bytesread, written: ri.ri_diskio_byteswritten) : nil,
                hasFootprint: ok)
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
    var loadedLabels = Set<String>()
    var jobPIDs = [String: pid_t]()
    var unverified = Set<pid_t>()

    func failed(in group: [Proc]) -> Bool {
        group.contains { unverified.contains($0.pid) }
    }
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
            let label = String(fields[2])
            guard result.loadedLabels.insert(label).inserted else { return nil }
            if fields[0] == "-" { continue }
            guard let pid = pid_t(fields[0]), pid > 0 else { return nil }
            result.managed.insert(pid)
            result.jobPIDs[label] = pid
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

private func vmStatistics() -> vm_statistics64? {
    var vm = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
    let capacity = Int(count)
    let result = withUnsafeMutablePointer(to: &vm) {
        $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
        }
    }
    // 较新 SDK 可能在末尾追加字段，旧系统只需返回到压缩前页数为止。
    guard result == KERN_SUCCESS,
          let offset = MemoryLayout<vm_statistics64>.offset(of: \.total_uncompressed_pages_in_compressor),
          Int(count) * MemoryLayout<integer_t>.stride >= offset + MemoryLayout<UInt64>.size else { return nil }
    return vm
}

/// 可用内存以系统空闲页和非活跃页估算，包含系统中其他进程的同期变化。
func availableMemory() -> Int64? {
    vmStatistics().map { (Int64($0.free_count) + Int64($0.inactive_count)) * Int64(vm_kernel_page_size) }
}

private func swapUsed() -> UInt64? {
    var swap = xsw_usage(), size = MemoryLayout<xsw_usage>.size
    guard sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0, size == MemoryLayout<xsw_usage>.size else { return nil }
    return swap.xsu_used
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
        guard action != .none, category != "userService" else { return false }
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
    let usedBytes, wiredBytes, compressedBytes, appBytes, uncompressedBytes, swapUsedBytes: UInt64?

    init() {
        self.init(totalBytes: ProcessInfo.processInfo.physicalMemory, vm: vmStatistics(),
                  pageSize: UInt64(vm_kernel_page_size), swap: swapUsed())
    }

    init(totalBytes: UInt64, vm: vm_statistics64?, pageSize: UInt64, swap: UInt64?) {
        self.init(totalBytes: totalBytes, availableBytes: vm.map {
            (Int64($0.free_count) + Int64($0.inactive_count)) * Int64(pageSize)
        }, wired: vm.map { UInt64($0.wire_count) * pageSize },
           compressed: vm.map { UInt64($0.compressor_page_count) * pageSize },
           uncompressed: vm.map { $0.total_uncompressed_pages_in_compressor * pageSize }, swap: swap)
    }

    init(totalBytes: UInt64 = ProcessInfo.processInfo.physicalMemory, availableBytes: Int64?,
         wired: UInt64? = nil, compressed: UInt64? = nil, uncompressed: UInt64? = nil, swap: UInt64? = nil) {
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        usedBytes = availableBytes.map { totalBytes - min(totalBytes, UInt64(clamping: $0)) }
        wiredBytes = wired
        compressedBytes = compressed
        uncompressedBytes = uncompressed
        swapUsedBytes = swap
        if let usedBytes, let wired, let compressed {
            let rest = usedBytes - min(usedBytes, wired)
            appBytes = rest - min(rest, compressed)
        } else { appBytes = nil }
    }

    var description: String {
        func show(_ n: UInt64?) -> String { n.map(fmt) ?? "未知" }
        return "内存分项  已用 \(show(usedBytes)) / \(fmt(totalBytes))  系统(wired) \(show(wiredBytes))  压缩 \(show(compressedBytes))  应用 \(show(appBytes))" +
            "\n  压缩前 \(show(uncompressedBytes))  交换空间已用 \(show(swapUsedBytes))"
    }

    enum CodingKeys: String, CodingKey {
        case totalBytes, availableBytes, usedBytes, wiredBytes, compressedBytes, appBytes, uncompressedBytes, swapUsedBytes
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(totalBytes, forKey: .totalBytes)
        try c.encode(availableBytes, forKey: .availableBytes) // 读不到时保留 null
        try c.encode(usedBytes, forKey: .usedBytes)
        try c.encode(wiredBytes, forKey: .wiredBytes)
        try c.encode(compressedBytes, forKey: .compressedBytes)
        try c.encode(appBytes, forKey: .appBytes)
        try c.encode(uncompressedBytes, forKey: .uncompressedBytes)
        try c.encode(swapUsedBytes, forKey: .swapUsedBytes)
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
    var applications = ApplicationList()
    var tools = [ResidentTool]()
    enum CodingKeys: String, CodingKey { case schemaVersion, generatedAt, memory, pressureLevel, items, warnings, applications, tools }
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

    init(plan: Plan, results: [Outcome], before: Int64?, after: MemoryReading = MemoryReading()) {
        self.plan = plan
        self.results = results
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

struct RunningApp: Equatable {
    let pid: pid_t, id: String, path: String, name: String, executable: String
    let policy: NSApplication.ActivationPolicy
    let backgroundInputMethod: Bool

    init(pid: pid_t, id: String, path: String, name: String, executable: String,
         policy: NSApplication.ActivationPolicy,
         readInfo: (String) -> [String: Any]? = { NSDictionary(contentsOfFile: $0) as? [String: Any] }) {
        self.pid = pid; self.id = id; self.path = path; self.name = name
        self.executable = executable; self.policy = policy
        // 仅这两个目录的直属、第三方纯后台输入法可以按外层应用登记。每次复查都重读包声明。
        if policy == .prohibited, !id.isEmpty, !id.hasPrefix("com.apple."),
           path.hasSuffix(".app/"), !path.dropLast().contains(".app/"),
           ["/Library/Input Methods", NSHomeDirectory() + "/Library/Input Methods"].contains(
               URL(fileURLWithPath: path).deletingLastPathComponent().path),
           let info = readInfo(path + "Contents/Info.plist"), info["CFBundleIdentifier"] as? String == id,
           let binary = info["CFBundleExecutable"] as? String, !binary.isEmpty, !binary.contains("/"),
           executable == path + "Contents/MacOS/" + binary,
           let connection = info["InputMethodConnectionName"] as? String, !connection.isEmpty {
            backgroundInputMethod = true
        } else { backgroundInputMethod = false }
    }

    init?(_ app: NSRunningApplication) {
        guard let url = app.bundleURL else { return nil }
        self.init(pid: app.processIdentifier, id: app.bundleIdentifier ?? "", path: url.path + "/",
                  name: app.localizedName ?? "", executable: app.executableURL?.path ?? "", policy: app.activationPolicy)
    }

    // Safari 的登记路径和内核路径可能分别指向应用程序目录中的链接和系统签名副本。
    private func isSafari(_ p: Proc) -> Bool {
        guard id == "com.apple.Safari", policy == .regular, executable == path + "Contents/MacOS/Safari" else { return false }
        let paths = ["/Applications/Safari.app/", "/System/Applications/Safari.app/",
                     "/System/Cryptexes/App/System/Applications/Safari.app/",
                     "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/"]
        return paths.contains(path) && paths.contains { p.path == $0 + "Contents/MacOS/Safari" }
    }

    // 更新后的应用可能继续从系统的签名副本运行。只认工作区登记的同一 PID 和完整包内路径。
    func owns(_ p: Proc) -> Bool {
        guard p.pid == pid, p.identified, !id.isEmpty, path.hasSuffix(".app/"),
              !path.dropLast().contains(".app/"), executable.hasPrefix(path) else { return false }
        if policy == .prohibited { return backgroundInputMethod && p.path == executable }
        guard policy == .regular || policy == .accessory else { return false }
        if p.path == executable || isSafari(p) { return true }
        let bundle = URL(fileURLWithPath: path).lastPathComponent
        return p.path.contains("/\(id).code_sign_clone/") &&
            p.path.hasSuffix("/\(bundle).bundle/" + executable.dropFirst(path.count))
    }

    func allowsManualQuit(_ p: Proc) -> Bool {
        guard p.uid == getuid(), p.uid != 0, p.pid > 1, p.pid != getpid(), p.name != "WindowServer",
              owns(p) else { return false }
        guard id.hasPrefix("com.apple.") else { return !p.systemProcess }
        guard policy == .regular else { return false }
        if id == "com.apple.Safari" { return isSafari(p) }
        if path.hasPrefix("/System/Applications/") { return p.path == executable }
        return !p.systemProcess && (path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/"))
    }

    static func current() -> [RunningApp] {
        onMain { NSWorkspace.shared.runningApplications.compactMap(RunningApp.init) }
    }
}

struct Snapshot {
    let procs: [Proc], byPID: [pid_t: Proc], children: [pid_t: [Proc]]
    var checks: Checks?
    var protected: [pid_t: String]
    let chromeMainPID: pid_t?
    let serviceKinds: [pid_t: ServiceKind]
    let running: [RunningApp]
    let callers: Set<pid_t>
    let workspace: Set<pid_t>
    let whitelisted: Set<pid_t>
    let helpers: [pid_t: AppHelper]

    init(_ list: [Proc], checks: Checks?, sampling: Bool = false, apps: [RunningApp] = RunningApp.current(),
         whitelist: [[String: String]] = Whitelist.items, detectHelper: (Proc) -> AppHelper? = AppHelper.detect) {
        running = apps
        procs = list
        self.checks = checks
        byPID = Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        children = Dictionary(grouping: list.filter { $0.ppid > 1 }, by: \.ppid)
        let matches = whitelist.compactMap(Whitelist.matchKey)
        let custom = matches.filter { $0 != "com.electron.lark" && $0 != "com.tencent.xinWeChat" }
        let paths = custom.filter { $0.contains("/") }
        let names = custom.filter { !$0.contains("/") }
        let protectVite = names.contains { $0.lowercased() == "vite" }
        var white = Set<pid_t>()
        let browser = apps.first { $0.id == chromeID }
        var mainPID = browser?.pid
        var chromePIDs = Set<pid_t>()
        let whitePaths = apps.filter { app in
            matches.contains(app.id) || names.contains { Whitelist.matches($0, name: app.name) }
        }.map(\.path)
        var kinds = [pid_t: ServiceKind]()
        var helperRoles = [pid_t: AppHelper]()
        let registered = Set(apps.filter { $0.policy != .prohibited }.map(\.pid))
        var groups: [pid_t: String] = [:]
        let security = ["/AirWatch/", "/DLP3.0/", "/sangfor/", "/aTrust.app/", "/Microsoft Defender.app/",
                        "/Microsoft/Defender/", "/com.microsoft.wdav.", "/iDesk.app/"]
        let protectWeChat = matches.contains("com.tencent.xinWeChat")
        let uid = getuid()
        for p in list {
            let name = p.name
            if p.uid == uid, p.identified, !registered.contains(p.pid), p.isAppExecutable, !p.systemProcess,
               !p.sessionExecutable, let role = detectHelper(p) {
                helperRoles[p.pid] = role
            }
            if p.uid == uid {
                if name == "Google Chrome" { mainPID = p.pid }
                if p.pid == mainPID || p.isChrome || browser.map({ p.path.hasPrefix($0.path) }) == true {
                    chromePIDs.insert(p.pid)
                }
            }
            var kind: ServiceKind?
            if p.uid == uid, !sampling || !names.isEmpty, orphanNames.contains(name) || name == "vite" {
                // 没有自定义名称的常规采样不需要读启动参数。
                kind = ServiceKind.identify(p)
                kinds[p.pid] = kind
            }
            // 固定路径片段均为 ASCII。一次取出 UTF-8 路径，避免在每个进程上重复桥接和分词。
            p.path.withCString { path in
                func has(_ part: String) -> Bool { strstr(path, part) != nil }
                let appName = names.isEmpty || !has(".app/") ? nil : p.path.split(separator: "/").first { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }
                if names.contains(where: { Whitelist.matches($0, name: name, appName: appName, serviceKind: kind) }) ||
                    paths.contains(where: p.path.contains) || whitePaths.contains(where: p.path.hasPrefix) ||
                    (protectWeChat && (has("/WeChat.app/") || has("com.tencent.xinWeChat"))) {
                    white.insert(p.pid)
                }
                if has("/VibeBoss.app/") || has("/VibeBoss (dev).app/") { groups[p.pid] = "VibeBoss" }
                else if has("/LarkShell/") || has("/McpService.xpc/") { groups[p.pid] = "飞书 MCP" }
                else if has("/Lark.app/") || has("/Feishu.app/") || has("com.electron.lark") { groups[p.pid] = "飞书" }
                else if name == "WindowServer" { groups[p.pid] = name }
                else if name == "awcmd" || security.contains(where: has) {
                    groups[p.pid] = name == "awcmd" ? "公司管理服务 · awcmd" : "公司管理服务"
                } else {
                    if white.contains(p.pid) {
                        groups[p.pid] = "白名单 · \(kind?.displayName ?? name)"
                    } else if protectVite && kind == nil && p.uid == uid && ServiceKind(name: name) == .node {
                        groups[p.pid] = "无法确认服务类型"
                    }
                }
            }
        }
        serviceKinds = kinds
        helpers = helperRoles
        whitelisted = white
        // 独立的 XPC 宿主也从自己的路径开始保护，外部 node、Agent、MCP 继承祖先的保护。
        var work = Array(groups.keys)
        while let parent = work.popLast() {
            for child in children[parent] ?? [] where groups[child.pid] == nil {
                groups[child.pid] = groups[parent]; work.append(child.pid)
            }
        }
        var caller = getpid()
        var chain = Set<pid_t>()
        while caller > 1, let p = byPID[caller], chain.insert(caller).inserted {
            if groups[caller] == nil { groups[caller] = "当前调用链" }
            guard p.ppid != caller else { break }
            caller = p.ppid
        }
        callers = chain
        // 白名单和专用服务标签可能比宿主保护更早命中，退出权限还要独立检查工作台归属。
        var workspacePIDs = Set(list.filter {
            $0.pid == getpid() || groups[$0.pid] == "VibeBoss" || $0.path.contains("/Mac Cleaner.app/") ||
            $0.path == Bundle.main.executablePath
        }.map(\.pid))
        for app in apps where app.id == "io.github.maccleaner" || app.path.contains("/VibeBoss.app/") ||
                              app.path.contains("/VibeBoss (dev).app/") {
            workspacePIDs.insert(app.pid)
        }
        var descendants = Array(workspacePIDs)
        while let parent = descendants.popLast() {
            for child in children[parent] ?? [] where workspacePIDs.insert(child.pid).inserted {
                descendants.append(child.pid)
            }
        }
        workspace = workspacePIDs
        // 已命中白名单等保护的成员保留原分组。其余 Chrome 进程和后代均不进入候选。
        chromeMainPID = mainPID
        let whiteChrome = mainPID.flatMap { groups[$0] }.flatMap { $0.hasPrefix("白名单") ? $0 : nil }
        var pending = Array(chromePIDs)
        while let pid = pending.popLast() {
            let label = groups[pid]
            if let whiteChrome, label == nil || label?.hasPrefix("白名单") == true {
                groups[pid] = whiteChrome
            } else if label == nil {
                groups[pid] = "Chrome"
            }
            for child in children[pid] ?? [] where chromePIDs.insert(child.pid).inserted {
                pending.append(child.pid)
            }
        }
        protected = groups
    }

    // 这里只决定哪些进程进入孤儿检查。能够结束的运行程序仍限于原来的 orphanNames。
    func needsOrphanCheck(_ p: Proc) -> Bool {
        orphanNames.contains(p.name) || (p.ppid == 1 && helpers[p.pid] == .bundledMCP)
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

// MARK: - 内存去向。应用归属只负责展示，退出只认当前用户的明确主程序。

enum AppCategory: String, Encodable {
    case user, system, workspace, unknown
    var title: String {
        switch self {
        case .user: return "用户"
        case .system: return "系统"
        case .workspace: return "工作台"
        case .unknown: return "未知"
        }
    }
}

struct AppSummary: Encodable, Identifiable {
    let id: String, name: String, category: AppCategory, isWhitelisted: Bool
    let targets: [Target], footprintBytes: UInt64, unknownCount: Int
    let main: Target?, registration: RunningApp?, bundlePath: String?, idleEligible: Bool
    let lockReason: String?
    var idleSeconds: TimeInterval?
    var stopsService = false
    var bundleID: String? { registration?.id }
    var canQuit: Bool { category == .user && main != nil && registration != nil && lockReason == nil }
    var canRecommend: Bool { canQuit && idleEligible && !isWhitelisted }
    static let restartHint = "后台服务可能再次启动。可在「其他小程序」里关闭下次自动加载。"
    static let stopEffect = "这个后台服务可能自动重启。本次退出将停止服务，它提供的功能（如鼠标自定义按键和手势）会暂时失效。"
    var serviceEffect: String {
        registration?.backgroundInputMethod == true ? "请先切换输入法。" + Self.stopEffect : Self.stopEffect
    }
    func inputServices(in tools: [ResidentTool]) -> [ResidentTool] {
        guard let app = registration, app.backgroundInputMethod else { return [] }
        return tools.filter { tool in
            guard tool.verifiedHelper, let target = tool.target, target != main else { return false }
            return targets.contains(target) && tool.file.program.hasPrefix(app.path + "Contents/")
        }
    }

    var quitEffect: String {
        if stopsService { return serviceEffect }
        switch bundleID {
        case chromeID: return "所有 Chrome 窗口会关闭，未保存的网页内容可能丢失。"
        case "com.openai.chat", "com.openai.codex": return "正在进行的对话或 Codex 任务可能中断。"
        case "com.tencent.xinWeChat": return "重新打开微信前可能收不到新消息。"
        case "com.electron.lark", "com.bytedance.macos.feishu": return "飞书消息和通话可能中断。"
        default:
            if registration?.backgroundInputMethod == true {
                return "请先切换输入法。若仍在运行，会尝试结束输入法及其专属后台服务。" + Self.restartHint
            }
            if name.contains("输入法") || bundlePath?.contains("/Input Methods/") == true {
                return "输入法会暂停，切换输入法时系统可能重新启动它。"
            }
            if name == "Deck" { return "剪贴板历史将暂停记录。" }
            if registration?.policy == .accessory { return "它提供的后台功能会暂停，正在进行的任务可能中断。" }
            return "窗口会关闭，正在进行的任务可能中断。请先保存工作。"
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, name, category, isWhitelisted, targets, footprintBytes, unknownCount, main, bundleID, canQuit, lockReason, quitEffect, idleSeconds
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(category, forKey: .category)
        try c.encode(isWhitelisted, forKey: .isWhitelisted)
        try c.encode(targets, forKey: .targets)
        try c.encode(footprintBytes, forKey: .footprintBytes)
        try c.encode(unknownCount, forKey: .unknownCount)
        try c.encode(main, forKey: .main)
        try c.encode(bundleID, forKey: .bundleID)
        try c.encode(canQuit, forKey: .canQuit)
        try c.encode(lockReason, forKey: .lockReason)
        try c.encode(canQuit ? quitEffect : nil, forKey: .quitEffect)
        try c.encodeIfPresent(idleSeconds, forKey: .idleSeconds)
    }

    var description: String {
        let state = canQuit ? "可退出" : "不可退出 · \(lockReason ?? "身份未知")"
        let size = unknownCount == targets.count ? "未知" : (unknownCount > 0 ? "至少 " : "") + fmt(footprintBytes)
        return "\(name) · \(targets.count) 个进程 · \(size) · \(category.title)\(isWhitelisted ? " · 白名单" : "") · \(state)"
    }
}

struct ApplicationList: Encodable {
    var rows = [AppSummary]()
    var other = [AppSummary]()
    var idle = [AppSummary]()
    var all: [AppSummary] { idle + rows + other }
    // 常驻工具只有核实了主程序才能关联应用。输入法另有单独确认过的包内服务。
    mutating func addServiceHints(_ tools: [ResidentTool]) {
        let mains = Set(tools.filter(\.stopsService).compactMap(\.applicationID))
        func stops(_ app: AppSummary) -> Bool {
            mains.contains(app.id) || app.inputServices(in: tools).contains { $0.file.keepAlive }
        }
        for i in rows.indices where stops(rows[i]) { rows[i].stopsService = true }
        for i in other.indices where stops(other[i]) { other[i].stopsService = true }
    }
    var otherCount: Int { other.reduce(0) { $0 + $1.targets.count } }
    var otherBytes: UInt64 { other.reduce(0) { $0 + $1.footprintBytes } }
    var description: String {
        let unknown = other.reduce(0) { $0 + $1.unknownCount }
        let note = unknown == 0 ? "" : "（另有 \(unknown) 个占用未知）"
        let recommended = ["可以腾出 · \(idle.count) 个闲置应用"] + idle.map(\.description)
        return (recommended + ["按应用汇总"] + rows.map(\.description) +
                ["其他 \(otherCount) 个小程序 · \(fmt(otherBytes))\(note)"]).joined(separator: "\n")
    }
}

extension Proc {
    var outerBundle: String? {
        guard let end = path.range(of: ".app/")?.upperBound else { return nil }
        return String(path[..<end])
    }

    var isAppExecutable: Bool {
        guard let bundle = outerBundle else { return false }
        return path == bundle + "Contents/MacOS/" + name
    }

    // 部分命令行工具保留 .exe 后缀。仅用于展示归属，原有 AI 清理规则不变。
    var sessionExecutable: Bool {
        IdleTracker.isSession(self) || name == "claude.exe" || name == "codex.exe"
    }

    // 工作台的后台宿主不一定单独登记在 NSWorkspace 中。
    var workspaceBundle: String? {
        guard let bundle = outerBundle, bundle.hasSuffix("/VibeBoss.app/") ||
            bundle.hasSuffix("/VibeBoss (dev).app/") || bundle.hasSuffix("/Mac Cleaner.app/") else { return nil }
        return bundle
    }

    var systemProcess: Bool {
        uid == 0 || uid != getuid() || pid <= 1 || name == "WindowServer" ||
        ["/System/", "/bin/", "/sbin/", "/Library/Apple/"].contains(where: path.hasPrefix) ||
        (path.hasPrefix("/usr/") && !path.hasPrefix("/usr/local/"))
    }
}

extension Snapshot {
    // 归属不能作为授权依据。硬保护优先于显示名、白名单和普通手动退出。
    func category(of p: Proc, bundleID: String? = nil) -> AppCategory {
        let label = protected[p.pid] ?? ""
        if callers.contains(p.pid) || workspace.contains(p.pid) || label == "VibeBoss" ||
            bundleID == "io.github.maccleaner" { return .workspace }
        if p.systemProcess || label.hasPrefix("公司管理服务") || bundleID?.hasPrefix("com.apple.") == true { return .system }
        if !p.identified || label == "无法确认服务类型" { return .unknown }
        return .user
    }

    func applicationList() -> ApplicationList {
        struct Owner: Hashable {
            let uid: uid_t, path: String?, standalone: pid_t?
        }
        let mains = running.filter { app in byPID[app.pid].map(app.owns) == true }
        let mainPaths = Dictionary(mains.map { ($0.pid, $0.path) }, uniquingKeysWith: { first, _ in first })
        let weChat = mains.filter { $0.id == "com.tencent.xinWeChat" }
        let sessionBundles = Set(procs.compactMap { p in
            p.uid == getuid() && p.sessionExecutable && mainPaths[p.pid] == nil ? p.outerBundle : nil
        })

        // 会话可借用另一个应用包里的运行时。沿父链找真正的宿主，登记的主程序是边界。
        // 包名仅作普通进程的回退，不据此把外部会话或它的调用链挂到出借方。
        func owner(_ p: Proc) -> Owner {
            func bundle(_ path: String) -> Owner { Owner(uid: p.uid, path: path, standalone: nil) }
            func separate(_ pid: pid_t) -> Owner { Owner(uid: p.uid, path: nil, standalone: pid) }
            var current = p, seen = Set<pid_t>()
            var nearestBundle: String?, session: pid_t?, auxiliary: pid_t?
            while current.identified {
                guard seen.insert(current.pid).inserted else { return separate(p.pid) }
                if p.uid == getuid(), weChat.count == 1,
                   current.path.contains("/Library/Caches/com.tencent.xinWeChat/org.sparkle-project.Sparkle/Launcher/") {
                    return bundle(weChat[0].path)
                }
                let path = current.outerBundle
                if let anchor = mainPaths[current.pid] ?? current.workspaceBundle {
                    if session != nil { return bundle(anchor) }
                    if let auxiliary, let role = helpers[auxiliary],
                       role != .script || workspace.contains(current.pid) || callers.contains(current.pid) {
                        return bundle(anchor)
                    }
                    if let path = nearestBundle, path != anchor, sessionBundles.contains(path) {
                        return separate(p.pid)
                    }
                    return bundle(nearestBundle ?? anchor)
                }
                if current.uid == getuid(), current.sessionExecutable {
                    session = current.pid
                } else if helpers[current.pid] != nil {
                    auxiliary = current.pid
                } else if session == nil, auxiliary == nil, let path, current.isAppExecutable, !sessionBundles.contains(path) {
                    // 未确认是辅助实例时，即使由会话启动也保留独立应用行。
                    return bundle(nearestBundle ?? path)
                }
                if nearestBundle == nil { nearestBundle = path }
                guard current.ppid > 1, let parent = byPID[current.ppid], parent.uid == p.uid,
                      parent.target.startedAt <= current.target.startedAt else { break }
                current = parent
            }
            if let session { return separate(session) }
            if let auxiliary, helpers[auxiliary] == .bundledMCP { return separate(auxiliary) }
            // 共享运行时所在的包要求实际父链，不能用路径兜底收走 tmux 会话或已脱离的辅助进程。
            if let path = nearestBundle, !sessionBundles.contains(path) { return bundle(path) }
            return separate(p.pid)
        }

        let apps = Dictionary(grouping: mains, by: \.path)
        let groups = Dictionary(grouping: byPID.values, by: owner)
        let summaries: [AppSummary] = groups.map { key, members in
            let registered = (key.path.flatMap { apps[$0] } ?? []).filter { app in
                members.contains { $0.pid == app.pid }
            }
            let app = registered.count == 1 ? registered.first : nil
            let sorted = members.sorted { $0.pid < $1.pid }
            let root = app.flatMap { byPID[$0.pid] } ?? key.standalone.flatMap { byPID[$0] } ?? sorted[0]
            let original: AppCategory = members.contains { callers.contains($0.pid) } ? .workspace :
                self.category(of: root, bundleID: app?.id)
            let label = protected[root.pid]
            let managed = label?.hasPrefix("公司管理服务") == true
            let category: AppCategory = original == .system && !managed && app?.allowsManualQuit(root) == true
                ? .user : original
            let locked: String?
            switch category {
            case .workspace: locked = "正在使用的工作台，不能退出"
            case .system:
                if managed { locked = "公司管理软件，不能退出" }
                else if root.uid != 0 && root.uid != getuid() && root.name != "WindowServer" && !root.path.hasPrefix("/System/") {
                    locked = "其他用户的进程，不能退出"
                } else { locked = "系统核心进程，不能退出" }
            case .unknown: locked = "身份读不全，为安全先保留"
            case .user:
                if app == nil { locked = "认不出主程序，为安全先保留" }
                else if checks?.failed(in: members) != false { locked = "身份读不全，为安全先保留" }
                else if let label, label != "Chrome", !label.hasPrefix("白名单"),
                        !(label == "飞书" && ["com.electron.lark", "com.bytedance.macos.feishu"].contains(app?.id ?? "")) {
                    locked = "受保护的服务 · \(label)"
                } else { locked = nil }
            }
            let standalone = helpers[root.pid] == .bundledMCP ? "MCP 工具 PID \(root.pid)" : root.name
            let fallback = key.path.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
                ?? (standalone.isEmpty ? "未知进程 \(root.pid)" : standalone)
            let name = app.flatMap { $0.name.isEmpty ? nil : $0.name } ?? fallback
            let white = members.contains { whitelisted.contains($0.pid) || protected[$0.pid]?.hasPrefix("白名单") == true }
            return AppSummary(id: "app:\(root.pid):\(root.target.startedAt)", name: name, category: category,
                              isWhitelisted: white, targets: sorted.map(\.target),
                              footprintBytes: members.reduce(0) { $0 + $1.footprint },
                              unknownCount: members.filter { !$0.hasFootprint }.count,
                              main: app == nil ? nil : root.target, registration: app,
                              bundlePath: key.path.map { String($0.dropLast()) },
                              idleEligible: original == .user && app?.policy == .regular,
                              lockReason: locked)
        }
        let ordered = summaries.sorted {
            $0.footprintBytes == $1.footprintBytes ? $0.id < $1.id : $0.footprintBytes > $1.footprintBytes
        }
        let threshold = UInt64(150) << 20
        return ApplicationList(rows: ordered.filter { $0.footprintBytes >= threshold },
                               other: ordered.filter { $0.footprintBytes < threshold })
    }
}

// 仅在引擎的串行队列上更新。进程替换、子树变化、连接、漏采或任意一次超标都从头计时。
struct IdleTracker {
    struct Counters: Equatable {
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

    mutating func sample(_ snapshot: Snapshot, now: TimeInterval = Date.timeIntervalSinceReferenceDate,
                         complete: ([Proc]) -> Bool = completeTree) {
        guard let checks = snapshot.checks else { seen.removeAll(); return }
        var next = [Target: Sample]()
        for p in snapshot.procs where p.uid == getuid() && snapshot.protected[p.pid] == nil {
            let session = Self.isSession(p)
            guard session || (p.ppid == 1 && orphanNames.contains(p.name)) else { continue }
            guard let root = session ? snapshot.sessionRoot(p) : p, next[root.target] == nil else { continue }
            let tree = snapshot.tree(root)
            let listener = !session && checks.listening.contains(root.pid)
            guard !checks.failed(in: tree), tree.allSatisfy({ $0.identified && $0.uid == getuid() && !$0.tty &&
                $0.cpu != nil && $0.disk != nil && snapshot.protected[$0.pid] == nil &&
                !checks.connected.contains($0.pid) && !checks.managed.contains($0.pid) &&
                ($0.pid == root.pid && !session || !checks.listening.contains($0.pid)) }),
                complete(tree) else { continue }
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

// 只查询窗口元数据。无图形会话或字段缺失时，不用“空窗口”推断闲置。
func visibleWindowOwners() -> Set<pid_t>? {
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]], !windows.isEmpty else { return nil }
    var owners = Set<pid_t>()
    for window in windows {
        guard let layer = window[kCGWindowLayer as String] as? Int else { return nil }
        guard layer == 0 else { continue }
        guard let pid = window[kCGWindowOwnerPID as String] as? pid_t else { return nil }
        if window[kCGWindowIsOnscreen as String] as? Bool != false { owners.insert(pid) }
    }
    return owners
}

// 与自动清理分开记录，只为用户点选的「全部退出」提供候选。
struct GUIIdleTracker {
    static let minimum: TimeInterval = 7200
    private struct Observation {
        let counters: [Target: IdleTracker.Counters], since: TimeInterval, at: TimeInterval
    }
    private var seen = [Target: Observation]()

    mutating func sample(_ s: Snapshot, apps: ApplicationList, now: TimeInterval,
                         complete: ([Proc]) -> Bool = completeTree) {
        var next = [Target: Observation]()
        for app in apps.all where app.canRecommend {
            guard let main = app.main else { continue }
            let members = app.targets.compactMap { s.byPID[$0.pid] }
            // 包外子进程另有归属或漏读时，completeTree 会拒绝这一轮。
            guard members.count == app.targets.count, members.allSatisfy({
                $0.identified && $0.uid == getuid() && $0.cpu != nil && $0.disk != nil
            }), complete(members) else { continue }
            let values = Dictionary(uniqueKeysWithValues: members.map {
                ($0.target, IdleTracker.Counters(cpu: $0.cpu!, disk: $0.disk!, parent: $0.ppid, path: $0.path))
            })
            var since = now
            if let old = seen[main], now >= old.at, now - old.at <= sampleInterval * 1.5,
               values == old.counters { since = old.since }
            next[main] = Observation(counters: values, since: since, at: now)
        }
        seen = next
    }

    func recommend(in list: inout ApplicationList, windows: () -> Set<pid_t>? = visibleWindowOwners) {
        guard seen.values.contains(where: { $0.at - $0.since >= Self.minimum }),
              let owners = windows() else { return }
        for var app in list.rows + list.other {
            guard app.canRecommend, let main = app.main, let record = seen[main],
                  record.at - record.since >= Self.minimum,
                  !app.targets.contains(where: { owners.contains($0.pid) }) else { continue }
            app.idleSeconds = record.at - record.since
            list.idle.append(app)
        }
        let ids = Set(list.idle.map(\.id))
        list.rows.removeAll { ids.contains($0.id) }
        list.other.removeAll { ids.contains($0.id) }
    }

    func stillQuiet(_ app: AppSummary, in plan: Plan, read: (pid_t) -> Proc? = { readProc($0) },
                    complete: ([Proc]) -> Bool = completeTree) -> Bool {
        let members = app.targets.compactMap { plan.processes[$0.pid] }
        return members.count == app.targets.count && complete(members) && members.allSatisfy {
            guard let live = read($0.pid) else { return false }
            return $0.matches(live) && live.cpu != nil && live.cpu == $0.cpu &&
                live.disk != nil && live.disk == $0.disk
        }
    }

    mutating func reset(_ target: Target) { seen.removeValue(forKey: target) }
}

// MARK: - 生成清单

final class Cleaner {
    private var tracker = IdleTracker()
    private var guiTracker = GUIIdleTracker()
    private var hosts = [Target: String]()  // 仅本次运行，PID 复用时不会继承旧归属
    private let readChecks: (Bool) -> Checks?
    private let inspectSockets: (inout Checks, Proc) -> Bool
    init(readChecks: (() -> Checks?)? = nil,
         inspectSockets: @escaping (inout Checks, Proc) -> Bool = { $0.checkSockets($1) }) {
        self.inspectSockets = inspectSockets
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
            if let label = s.protected[p.pid], label != "当前调用链", label != "Chrome" {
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
                } else if (p.ppid == 1 && s.needsOrphanCheck(p)) || (!sampling && userServices.contains(p.name) && p.footprint > GB / 2) {
                    root = p
                } else { continue }
                if checks.managed.contains(root.pid) && !userServices.contains(root.name) { continue }
                let tree = s.tree(root)
                if tree.contains(where: { s.protected[$0.pid] != nil || $0.uid != getuid() }) { continue }
                // 记录失败成员，所有包含它的候选树都要保留。下一轮重新检查。
                for member in tree where inspected.insert(member.pid).inserted {
                    if !inspectSockets(&checks, member) { checks.unverified.insert(member.pid) }
                }
            }
            s.checks = checks
        }
        tracker.sample(s, now: now)
        return s
    }

    func sample() {
        guard let ids = processIDs() else {
            tracker = IdleTracker()
            guiTracker = GUIIdleTracker()
            return
        }
        // 仅移除内核确认已消失的 PID。读不到属性的存活进程不能丢失已有保护。
        let live = Set(ids)
        hosts = hosts.filter { live.contains($0.key.pid) }
        let list = ids.compactMap { readProc($0, sampling: true) }
        let snapshot = Snapshot(list, checks: Checks(), sampling: true)
        let now = Date.timeIntervalSinceReferenceDate
        let observed = observe(snapshot, now: now, sampling: true)
        guiTracker.sample(observed, apps: observed.applicationList(), now: now)
    }

    func plan(rechecking: Bool = false, includeTools: Bool? = nil,
              footprints: () -> [pid_t: UInt64]? = topFootprints) -> Plan {
        guard var list = allProcs() else {
            tracker = IdleTracker()
            guiTracker = GUIIdleTracker()
            return Plan(pressureLevel: currentPressure(), items: [], warnings: ["没能读取正在运行的程序，这次全部保留"], processes: [:])
        }
        // top 只补充其他用户进程的展示数字，发信号前无需再查询。
        if !rechecking, let top = footprints() {
            for i in list.indices where !list[i].hasFootprint {
                guard let value = top[list[i].pid] else { continue }
                list[i].footprint = value
                list[i].hasFootprint = true
            }
        }
        return makePlan(Snapshot(list, checks: readChecks(rechecking)), includeTools: includeTools ?? !rechecking)
    }

    func makePlan(_ snapshot: Snapshot, now: TimeInterval = Date.timeIntervalSinceReferenceDate,
                  includeTools: Bool = false) -> Plan {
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
                func order(_ p: Proc) -> pid_t { p.pid == s.chromeMainPID ? 0 : p.pid }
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

        for p in s.procs where p.uid == getuid() && s.needsOrphanCheck(p) && !accounted.contains(p.pid) {
            let listener = checks.listening.contains(p.pid)
            guard p.ppid == 1 || listener else { continue }
            let group = s.tree(p)
            let type = listener ? "devServer" : "orphan"
            let runtime = s.helpers[p.pid] == .bundledMCP ? "MCP 工具" : p.name
            let name = listener ? "\(runtime) 开发服务" : "\(runtime) 残留进程"
            func protect(_ code: String, _ reason: String) {
                add(type, name, [p], code, reason)
            }
            if s.checks == nil { protect("queryFailed", "查询失败"); continue }
            if checks.failed(in: group) { protect("queryFailed", "无法确认，已保留"); continue }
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
            guard orphanNames.contains(p.name) else {
                protect("noRule", "不在可清理的运行程序范围内，已保留"); continue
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
            if checks.failed(in: group) {
                add("aiSession", name, [p], "queryFailed", "无法确认，已保留"); continue
            }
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
            if checks.unverified.contains(p.pid) {
                add("userService", p.name, [p], "queryFailed", "无法确认，已保留"); continue
            }
            guard s.children[p.pid] == nil, !checks.listening.contains(p.pid) else { continue }
            add("userService", p.name, [p], "launchd", "系统后台服务，只读")
        }
        for p in s.procs where p.footprint > GB && !accounted.contains(p.pid) {
            add("other", p.name.isEmpty ? "未知进程" : p.name, [p],
                p.uid == 0 ? "rootService" : "noRule", p.uid == 0 ? "系统服务" : "不在清理范围")
        }
        items.sort { $0.footprintBytes == $1.footprintBytes ? $0.id < $1.id : $0.footprintBytes > $1.footprintBytes }
        var apps = s.applicationList()
        guiTracker.sample(s, apps: apps, now: now)
        guiTracker.recommend(in: &apps)
        let tools = includeTools ? LaunchAgents.read(s, apps: apps) : []
        if !tools.isEmpty { apps.addServiceHints(tools) }
        return Plan(pressureLevel: currentPressure(), items: items,
                    warnings: s.checks == nil ? ["没能确认所有程序的状态，这次全部保留"] : [],
                    processes: s.byPID, applications: apps, tools: tools)
    }

    private func execute(_ input: Plan, selectedIDs: Set<String>, mode: Mode,
                         onProgress: (CleaningProgress) -> Void) -> Report {
        let before = availableMemory()
        let chosen = input.items.filter { selectedIDs.contains($0.id) }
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
                guard input.warnings.isEmpty else { return nil }
                let fresh = plan(rechecking: true)
                guard fresh.warnings.isEmpty else { return nil }
                guard let current = fresh.items.first(where: { $0.id == item.id }),
                      current.allowed(in: mode), current.action == item.action,
                      current.classification == item.classification, Set(current.targets) == Set(item.targets),
                      item.targets.allSatisfy({ target in
                          guard let prior = input.processes[target.pid], let live = fresh.processes[target.pid] else { return false }
                          return prior.target == target && prior.matches(live)
                      }) else { return nil }
                return fresh.processes
            }
            func matches(_ target: Target) -> Bool {
                guard let prior = input.processes[target.pid], prior.target == target else { return false }
                return prior.matches(readProc(target.pid))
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
        withExecutionLock {
            let input = preview ?? plan(includeTools: false)
            let ids = selectedIDs ?? (preview == nil ? input.selected(mode) : [])
            onPlan(input, ids)
            return execute(input, selectedIDs: ids, mode: mode, onProgress: onProgress)
        }
    }

    private func withExecutionLock(_ work: () -> Report) -> Report {
        underLock(work) ?? Report(plan: Plan(pressureLevel: currentPressure(), items: [],
            warnings: ["这次未能开始清理，请稍后重试"], processes: [:]), results: [], before: nil)
    }

    private func underLock<T>(_ work: () -> T) -> T? {
        let fd = open(Bundle.main.executablePath ?? "", O_RDONLY | O_CLOEXEC)
        defer { if fd >= 0 { close(fd) } }
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
        return work()
    }
}

// MARK: - 常驻工具。只读传统 plist，开关只设置当前用户 GUI 域的加载策略。

enum LoadState: String, Encodable {
    case enabled, disabled, unknown
    var title: String {
        switch self {
        case .enabled: return "允许加载"
        case .disabled: return "已禁用"
        case .unknown: return "状态未知"
        }
    }
}

struct AgentFile: Equatable {
    enum Source: String, Encodable { case personal, shared, daemon }
    let source: Source, url: URL, label: String, program: String, disabled: Bool, trusted: Bool
    var keepAlive = false
    var configuration: SHA256.Digest? // 只比较配置是否变化，不保留参数和环境变量。
    var id: String { "\(source.rawValue)/\(url.lastPathComponent)" }

    static func read(_ url: URL, source: Source) -> AgentFile? {
        guard url.pathExtension == "plist", let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let data = try? Data(contentsOf: url) else { return nil }
        return parse(data, url: url, source: source, owner: (attrs[.ownerAccountID] as? NSNumber)?.uint32Value,
                     mode: (attrs[.posixPermissions] as? NSNumber)?.uint32Value ?? .max)
    }

    static func parse(_ data: Data, url: URL, source: Source, owner: uid_t?, mode: UInt32) -> AgentFile? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let label = plist["Label"] as? String, !label.isEmpty, !label.lowercased().hasPrefix("com.apple.") else { return nil }
        let program = plist["Program"] as? String ?? (plist["ProgramArguments"] as? [String])?.first ?? ""
        let shared = source == .shared && url.deletingLastPathComponent().path == "/Library/LaunchAgents"
        let trusted = owner == (source == .personal ? getuid() : 0) && mode & 0o022 == 0 &&
            (shared || url.lastPathComponent == label + ".plist") &&
            label.range(of: #"^[A-Za-z0-9_.-]+\z"#, options: .regularExpression) != nil &&
            program.hasPrefix("/") && (plist["Disabled"] == nil || boolean(plist["Disabled"]) != nil)
        return AgentFile(source: source, url: url, label: label, program: program,
                         disabled: boolean(plist["Disabled"]) ?? false, trusted: trusted,
                         keepAlive: restartsOnExit(plist["KeepAlive"]), configuration: SHA256.hash(data: data))
    }

    // Foundation 会把 plist 的整数 0/1 也桥接成 Bool。只接受真正的布尔值。
    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func restartsOnExit(_ value: Any?) -> Bool {
        guard let conditions = value as? [String: Any] else { return boolean(value) == true }
        return boolean(conditions["SuccessfulExit"]) != nil || boolean(conditions["Crashed"]) == false
    }

    var protectedService: Bool {
        let key = (label + " " + program).lowercased()
        return source == .daemon || label.lowercased().hasPrefix("com.apple.") || label == "io.github.maccleaner" ||
            ["vibeboss", "mac cleaner.app/", "sangfor", "atrust", "airwatch", "awcmd", "dlp3.0", "idesk",
             "microsoft defender", "microsoft/defender", "com.microsoft.wdav", "larkshell", "mcpservice",
             "com.electron.lark", "feishu", "/lark.app/"].contains(where: key.contains)
    }
}

struct ResidentTool: Encodable, Identifiable {
    let id: String, name: String, label: String, source: AgentFile.Source
    let loadState: LoadState, canToggle: Bool, loadHint: String
    let target: Target?, applicationID: String?, footprintBytes: UInt64?, processCount: Int
    let canQuit: Bool, isWhitelisted: Bool, quitEffect: String
    let stopsService: Bool
    let verifiedHelper: Bool  // 仅供输入法核对包内服务，不能据此单独退出或改变自启。
    let file: AgentFile // 仅用于执行前复核，不序列化路径和参数。
    enum CodingKeys: String, CodingKey {
        case id, name, label, source, loadState, canToggle, loadHint, target, applicationID, footprintBytes, processCount
        case canQuit, isWhitelisted, quitEffect
    }

    var description: String {
        let memory = footprintBytes.map(fmt) ?? "—"
        return "\(name) · \(memory) · \(loadState.title) · \(canToggle ? "可切换" : "只读") · \(canQuit ? "可退出" : "不可退出")"
    }
}

enum LaunchAgents {
    static var domain: String { "gui/\(getuid())" }
    static let settings = "请到系统设置 → 通用 → 登录项与扩展查看"

    static func overrides(_ output: String?) -> [String: Bool]? {
        guard let output else { return nil }
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.first == "disabled services = {", lines.last == "}" else { return nil }
        var states = [String: Bool]()
        for line in lines.dropFirst().dropLast() {
            let fields = line.components(separatedBy: "=>").map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count == 2, fields[0].count > 2, fields[0].first == "\"", fields[0].last == "\"" else { return nil }
            let label = String(fields[0].dropFirst().dropLast())
            guard states[label] == nil else { return nil }
            switch fields[1] {
            case "disabled", "true": states[label] = false
            case "enabled", "false": states[label] = true
            default: return nil
            }
        }
        return states
    }

    static func files() -> [AgentFile] {
        let directories: [(AgentFile.Source, String)] = [
            (.personal, NSHomeDirectory() + "/Library/LaunchAgents"),
            (.shared, "/Library/LaunchAgents"), (.daemon, "/Library/LaunchDaemons")
        ]
        return directories.flatMap { source, path -> [AgentFile] in
            let urls = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path),
                includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            return urls.compactMap { AgentFile.read($0, source: source) }
        }
    }

    static func read(_ s: Snapshot, apps: ApplicationList) -> [ResidentTool] {
        let states = overrides(shell("/bin/launchctl", ["print-disabled", domain]))
        return tools(files(), snapshot: s, apps: apps, states: states) {
            SMAppService.statusForLegacyPlist(at: $0)
        }
    }

    static func tools(_ files: [AgentFile], snapshot s: Snapshot, apps: ApplicationList,
                      states: [String: Bool]?, authorization: (URL) -> SMAppService.Status) -> [ResidentTool] {
        let labels = Dictionary(grouping: files.filter { $0.source != .daemon }, by: \.label)
        let jobs = Dictionary(grouping: s.checks?.jobPIDs ?? [:], by: \.value)
        let allApps = apps.all
        return files.map { file in
            let label = file.label
            let unique = file.source != .daemon && labels[label]?.count == 1
            let pid = unique ? s.checks?.jobPIDs[label] : nil
            let process = pid.flatMap { s.byPID[$0] }.flatMap { p -> Proc? in
                guard p.identified, p.uid == getuid(), file.program.hasPrefix("/"),
                      p.path == file.program || URL(fileURLWithPath: file.program).resolvingSymlinksInPath().path == p.path
                else { return nil }
                return p
            }
            let app = process.flatMap { p in allApps.first { $0.main == p.target } }
            let service = process.flatMap { s.protected[$0.pid] }
            let hardLock = file.protectedService || !unique || !file.trusted || s.checks == nil ||
                (pid != nil && process == nil) || pid.map { jobs[$0]?.count != 1 } == true ||
                process.map { s.category(of: $0, bundleID: app?.bundleID) != .user } == true ||
                (app != nil && app?.canQuit != true) ||
                (service != nil && service != "系统托管" && service?.hasPrefix("白名单") != true && app?.canQuit != true)
            let approval = hardLock ? nil : authorization(file.url)
            let state: LoadState
            if unique, let states { state = (states[label] ?? !file.disabled) ? .enabled : .disabled }
            else { state = .unknown }

            let toggle = !hardLock && state != .unknown && approval == .enabled
            let toolMembers = process.map(s.tree) ?? []
            let bytes = toolMembers.isEmpty || toolMembers.contains(where: { !$0.hasFootprint }) ? nil :
                toolMembers.reduce(UInt64(0)) { $0 + $1.footprint }
            let maySignal = process.map { p in
                p.outerBundle == nil && p.ppid == 1 && !p.tty && p.pid > 1 && p.pid != getpid() &&
                !s.running.contains(where: { $0.pid == p.pid }) && s.checks?.failed(in: toolMembers) == false
            } ?? false
            let verifiedHelper = !hardLock && app == nil && process.map { p in
                p.ppid == 1 && !p.tty && p.outerBundle != nil && p.path == file.program &&
                s.checks?.failed(in: toolMembers) == false && !s.running.contains {
                    $0.pid == p.pid && ($0.policy == .regular || $0.id.hasPrefix("com.apple."))
                }
            } == true
            let name = app?.name ?? label
            let canQuit = !hardLock && (app?.canQuit ?? maySignal)
            let stopsService = canQuit && file.keepAlive && app?.registration?.policy != .regular
            let effect = stopsService ? (app?.serviceEffect ?? AppSummary.stopEffect) :
                (app?.quitEffect ?? "后台任务会中断，系统可能重新启动它。")
            return ResidentTool(id: file.id, name: name, label: label, source: file.source, loadState: state,
                canToggle: toggle, loadHint: toggle ? "仅更改下次是否自动加载，不影响当前运行。" :
                    (file.protectedService ? "受保护的服务，只读" : settings),
                target: process?.target, applicationID: app?.id,
                footprintBytes: app.map { $0.unknownCount == 0 ? $0.footprintBytes : nil } ?? bytes,
                processCount: app?.targets.count ?? toolMembers.count,
                canQuit: canQuit,
                isWhitelisted: app?.isWhitelisted ?? (service?.hasPrefix("白名单") == true),
                quitEffect: effect, stopsService: stopsService,
                verifiedHelper: verifiedHelper, file: file)
        }.sorted { ($0.label, $0.id) < ($1.label, $1.id) }
    }
}

extension Cleaner {
    func setAutoLoad(_ enabled: Bool, tool: ResidentTool) -> Outcome {
        underLock {
            let current = plan(rechecking: true, includeTools: true).tools.first { $0.id == tool.id }
            return LaunchAgents.change(enabled, tool: tool, current: current, run: shell)
        } ?? Outcome(id: tool.id, status: "skipped", detail: "其他操作正在进行，请稍后重试")
    }
}

extension LaunchAgents {
    // print 只用于执行前核对。只接受该服务的顶层字段，忽略参数、环境和子对象。
    static func matchesJob(_ output: String?, file: AgentFile, pid: pid_t) -> Bool {
        guard let output else { return false }
        let lines = output.split(separator: "\n")
        guard lines.first == "\(domain)/\(file.label) = {", lines.last == "}" else { return false }
        func field(_ key: String) -> String? {
            let prefix = "\t\(key) = "
            let matches = lines.filter { $0.hasPrefix(prefix) }
            return matches.count == 1 ? String(matches[0].dropFirst(prefix.count)) : nil
        }
        return field("domain")?.split(separator: " ").first == Substring(domain) &&
            field("path") == file.url.path && field("pid") == String(pid) && field("type") == "LaunchAgent"
    }

    static func change(_ enabled: Bool, tool: ResidentTool, current: ResidentTool?,
                       run: (String, [String]) -> String?) -> Outcome {
        func result(_ status: String, _ detail: String) -> Outcome { Outcome(id: tool.id, status: status, detail: detail) }
        guard tool.canToggle, let current, current.canToggle, current.file == tool.file,
              !current.file.protectedService, current.loadState == tool.loadState,
              current.loadState == (enabled ? .disabled : .enabled) else {
            return result("skipped", "启动项已变化或不可修改，请刷新后查看")
        }
        let service = domain + "/" + current.label
        guard run("/bin/launchctl", [enabled ? "enable" : "disable", service]) != nil,
              overrides(run("/bin/launchctl", ["print-disabled", domain]))?[current.label] == enabled else {
            return result("failed", "未能确认修改结果，" + settings)
        }
        return result("updated", enabled ? "下次允许自动加载" : "下次不自动加载")
    }
}

// MARK: - 手动退出。只有单独确认的纯后台输入法可补发信号。

enum QuitRequest {
    case application(String)
    case idle(Set<String>)
    case tool(String)

    func needsTools(in plan: Plan) -> Bool {
        if case .tool = self { return true }
        if case .application(let id) = self, let app = plan.applications.all.first(where: { $0.id == id }) {
            return app.registration?.backgroundInputMethod == true || app.stopsService
        }
        return false
    }

    var ids: [String] {
        switch self {
        case .application(let id), .tool(let id): return [id]
        case .idle(let ids): return ids.sorted()
        }
    }

    func route(_ id: String, in plan: Plan) -> QuitRoute {
        switch self {
        case .tool(let selected):
            guard id == selected, let tool = plan.tools.first(where: { $0.id == id }),
                  tool.canQuit, let target = tool.target else { return .denied("无法确认常驻工具，已保留") }
            if let appID = tool.applicationID {
                return QuitRequest.application(appID).route(appID, in: plan)
            }
            if tool.stopsService { return .bootout(target, tool.file) }
            return .agent(target, tool.label)
        case .application(let selected):
            guard id == selected else { return .denied("未确认此应用") }
        case .idle(let selected):
            guard selected.contains(id), let app = plan.applications.idle.first(where: { $0.id == id }),
                  app.canRecommend, (app.idleSeconds ?? 0) >= GUIIdleTracker.minimum else {
                return .denied("无法确认仍然闲置，已保留")
            }
        }
        guard let app = plan.applications.all.first(where: { $0.id == id }) else {
            return .denied("应用已退出或身份发生变化")
        }
        guard app.canQuit, let target = app.main, let registration = app.registration else {
            return .denied(app.lockReason ?? "此应用不能退出")
        }
        if case .application = self, let tool = plan.tools.first(where: {
            $0.applicationID == app.id && $0.target == target && $0.stopsService
        }) {
            return .bootout(target, tool.file)
        }
        return .application(target, registration)
    }
}

enum QuitDelivery: Equatable {
    case sent, refused, unverified
    case stopped, stopFailed(String)
}

enum QuitRoute: Equatable {
    case denied(String)
    case application(Target, RunningApp)
    case agent(Target, String)
    case bootout(Target, AgentFile)

    var target: Target? {
        switch self {
        case .denied: return nil
        case .application(let target, _), .agent(let target, _), .bootout(let target, _): return target
        }
    }

    func allows(_ prior: Proc) -> Bool {
        guard prior.target == target, prior.identified, prior.pid != getpid() else { return false }
        switch self {
        case .denied: return false
        case .application(_, let app): return app.allowsManualQuit(prior)
        case .agent: return !prior.systemProcess && prior.outerBundle == nil
        case .bootout(_, let file):
            return file.keepAlive && file.trusted && !file.protectedService && !prior.systemProcess &&
                prior.ppid == 1 && !prior.tty && (prior.path == file.program ||
                    URL(fileURLWithPath: file.program).resolvingSymlinksInPath().path == prior.path)
        }
    }

    // 在引擎队列等待，保持主线程可处理保存提示和应用退出通知。
    func send(_ prior: Proc, run: (String, [String]) -> String?, read: (pid_t) -> Proc?,
              remaining: ([Target]) -> [Target]) -> QuitDelivery {
        guard allows(prior) else { return .unverified }
        switch self {
        case .denied: return .unverified
        case .application(_, let registration):
            return onMain {
                guard let app = NSRunningApplication(processIdentifier: prior.pid),
                      RunningApp(app) == registration, !app.isTerminated,
                      prior.matches(readProc(prior.pid)) else { return .unverified }
                return app.terminate() ? .sent : .refused
            }
        case .agent:
            guard prior.matches(read(prior.pid)) else { return .unverified }
            return Darwin.kill(prior.pid, SIGTERM) == 0 ? .sent : .refused
        case .bootout(_, let file):
            let service = LaunchAgents.domain + "/" + file.label
            guard LaunchAgents.matchesJob(run("/bin/launchctl", ["print", service]), file: file, pid: prior.pid),
                  prior.matches(read(prior.pid)) else { return .unverified }
            guard run("/bin/launchctl", ["bootout", service]) != nil else {
                return .stopFailed("未能停止后台服务，未补发退出信号")
            }
            guard remaining([prior.target]).isEmpty else { return .stopFailed("后台服务仍在运行") }
            guard let checks = Checks.read(rechecking: true, using: run) else {
                return .stopFailed("原进程已退出，无法确认服务是否已卸下")
            }
            if checks.jobPIDs[file.label] != nil { return .stopFailed("后台服务又启动了") }
            if checks.loadedLabels.contains(file.label) { return .stopFailed("原进程已退出，后台服务仍处于加载状态") }
            return .stopped
        }
    }
}

extension Cleaner {
    func quit(_ request: QuitRequest, preview: Plan,
              onProgress: (CleaningProgress) -> Void = { _ in }) -> Report {
        withExecutionLock {
            let before = availableMemory()
            let results = request.ids.map { id in
                onProgress(.started(id))
                let outcome = attemptQuit(request, id: id, preview: preview, refresh: {
                    plan(rechecking: true, includeTools: request.needsTools(in: preview))
                }, send: { $0.send($1, run: shell, read: { readProc($0) }, remaining: Self.waitForExit) },
                   remaining: Self.waitForExit, signal: { Darwin.kill($0, SIGTERM) == 0 })
                onProgress(.finished(outcome))
                return outcome
            }
            return Report(plan: preview, results: results, before: before)
        }
    }

    private static func waitForExit(_ targets: [Target]) -> [Target] {
        var waiting = targets
        for _ in 0..<50 {
            waiting.removeAll { target in
                if let live = readProc(target.pid) { return live.identified && live.target != target }
                return Darwin.kill(target.pid, 0) == -1 && errno == ESRCH
            }
            if waiting.isEmpty { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return waiting
    }

    func attemptQuit(_ request: QuitRequest, id: String, preview: Plan, refresh: () -> Plan,
                     send: (QuitRoute, Proc) -> QuitDelivery, remaining: ([Target]) -> [Target],
                     read: (pid_t) -> Proc? = { readProc($0) }, signal: (pid_t) -> Bool) -> Outcome {
        func result(_ status: String, _ detail: String) -> Outcome { Outcome(id: id, status: status, detail: detail) }
        let original = request.route(id, in: preview)
        if case .denied(let reason) = original { return result("skipped", reason) }
        guard preview.warnings.isEmpty, let target = original.target, let prior = preview.processes[target.pid],
              original.allows(prior) else {
            return result("skipped", "无法确认身份，已保留")
        }
        let fresh = refresh()
        let current = request.route(id, in: fresh)
        if case .denied(let reason) = current { return result("skipped", reason) }
        guard fresh.warnings.isEmpty, current == original, prior.matches(fresh.processes[target.pid]) else {
            return result("skipped", "身份或状态发生变化，已保留")
        }
        if case .bootout = current,
           preview.applications.all.first(where: { $0.main == target })?.registration !=
            fresh.applications.all.first(where: { $0.main == target })?.registration {
            return result("skipped", "服务所属应用已变化，已保留")
        }
        if case .idle = request {
            guard let old = preview.applications.idle.first(where: { $0.id == id }),
                  let app = fresh.applications.idle.first(where: { $0.id == id }),
                  old.targets == app.targets, guiTracker.stillQuiet(app, in: fresh) else {
                guiTracker.reset(target)
                return result("skipped", "刚才又在工作，已保留")
            }
        }
        let delivery = send(current, prior)
        guard delivery != .unverified else { return result("skipped", "身份读不全，为安全先保留") }
        if case .stopFailed(let reason) = delivery { return result("failed", reason) }
        if case .bootout = current, delivery != .stopped { return result("failed", "未能确认后台服务已停止") }
        var stopped = delivery == .stopped
        let mainExited = stopped || (delivery == .sent && remaining([target]).isEmpty)
        func success() -> Outcome {
            result("terminated", stopped ? "已停止，本次未修改下次自动加载设置。" : "已退出")
        }
        guard case .application = request, let app = preview.applications.all.first(where: { $0.id == id }),
              let registration = app.registration, registration.backgroundInputMethod else {
            if delivery == .refused { return result("failed", "未能发送退出请求") }
            if mainExited { return success() }
            if case .agent = current { return result("failed", "5 秒后仍未退出，未强制结束") }
            return result("failed", "5 秒后仍未退出，请检查是否有保存提示")
        }

        // 仅补发给用户确认过、复查仍受同一启动项管理的原实例。应用汇总里的其他进程不具备此权限。
        let services = app.inputServices(in: preview.tools)
        if mainExited && services.isEmpty { return success() }
        let latest = refresh()
        guard latest.warnings.isEmpty else { return result("failed", "无法核实输入法状态，未补发退出请求") }
        var waiting = [Target]()
        if !mainExited {
            guard request.route(id, in: latest) == original, prior.matches(latest.processes[target.pid]),
                  prior.matches(read(target.pid)) else { return result("skipped", "身份或状态发生变化，已保留") }
            guard signal(target.pid) else { return result("failed", "输入法仍在运行") }
            waiting.append(target)
        } else if latest.applications.all.contains(where: {
            $0.bundlePath == app.bundlePath && $0.main != nil && $0.main != target
        }) {
            return result("terminated", "已退出") // 面板用新清单核实重启，保留新实例使用的服务。
        }
        var serviceFailure: String?
        for service in services {
            guard let member = service.target, let old = preview.processes[member.pid],
                  old.target == member, !old.systemProcess, old.pid != getpid(), old.outerBundle == registration.path,
                  [fresh, latest].allSatisfy({ plan in
                      old.matches(plan.processes[member.pid]) && plan.tools.contains {
                          $0.verifiedHelper && $0.file == service.file && $0.target == member
                      }
                  }), old.matches(read(member.pid)) else { continue }
            if service.file.keepAlive {
                switch send(.bootout(member, service.file), old) {
                case .stopped: stopped = true
                case .stopFailed(let reason): serviceFailure = reason
                default: serviceFailure = "无法核实输入法后台服务，已保留"
                }
            } else if signal(member.pid) { waiting.append(member) }
        }
        if !waiting.isEmpty && remaining(waiting).contains(target) {
            return result("failed", "输入法仍在运行，未强制结束")
        }
        if let serviceFailure { return result("failed", "输入法主程序已退出，" + serviceFailure) }
        return success()
    }
}

// MARK: - Chrome

// 清单保护和启动检查共用当前进程的判断，不保留跨轮次的浏览器成员。
extension Proc {
    var isChrome: Bool {
        let executable = name
        return executable == "Google Chrome" || executable.hasPrefix("Google Chrome Helper") ||
            path.withCString { strstr($0, "/Google Chrome.app/") != nil ||
                strstr($0, "/Google Chrome Framework.framework/") != nil }
    }
}

enum ChromeSaving { case maximum, disabled, unknown }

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
    // 仅常驻 App 启动时调用。任意一行无法确认，或发现浏览器及其助手，本次启动直接跳过。
    static func canCheck(_ ids: [pid_t]?, read: (pid_t) -> Proc?) -> Bool {
        guard let ids, !ids.isEmpty else { return false }
        for pid in ids {
            guard let p = read(pid), p.identified, !p.isChrome else { return false }
        }
        return true
    }

    static func checkAtLaunch(at url: URL, confirmExit: () -> Bool = {
        canCheck(processIDs()) { readProc($0) }
    }) -> ChromeSaving {
        guard confirmExit() else { return .unknown }
        do {
            let fm = FileManager.default
            let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard metadata.isRegularFile == true, metadata.isSymbolicLink == false else { return .unknown }
            let original = try Data(contentsOf: url)
            let settings = try ChromeSettings(original)
            let offset = settings.levelOffset
            if original[offset] == UInt8(ascii: "2") { return settings.saving }
            var data = original
            data[offset] = UInt8(ascii: "2")
            let backup = url.appendingPathExtension("maccleaner-\(UUID().uuidString).bak")
            let staged = url.appendingPathExtension("maccleaner-\(UUID().uuidString).tmp")
            guard confirmExit(), try Data(contentsOf: url) == original else { return .unknown }
            try fm.copyItem(at: url, to: backup)
            guard try Data(contentsOf: backup) == original else { return .unknown }
            // 先在同一目录写好临时文件，最后一次核对和原子替换间不再序列化或写数据。
            try fm.copyItem(at: backup, to: staged)
            defer { try? fm.removeItem(at: staged) }
            try data.write(to: staged)
            // 读回待替换文件，目标数字必须为 2，其余每个字节都必须与原文件相同。
            guard try Data(contentsOf: staged) == data,
                  confirmExit(), try Data(contentsOf: url) == original,
                  rename(staged.path, url.path) == 0 else { return .unknown }
            return settings.saving
        } catch { return .unknown }
    }
}

// MARK: - 正式版更新。只有常驻入口启动检查，命令行不创建更新会话。

struct ReleaseVersion: Comparable {
    private let parts: [UInt]
    init?(_ value: String) {
        let raw = value.hasPrefix("v") ? value.dropFirst() : value[...]
        let fields = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 3, fields.allSatisfy({ field in
            !field.isEmpty && (field.count == 1 || field.first != "0") &&
                field.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return nil }
        parts = fields.compactMap { UInt($0) }
        guard parts.count == 3 else { return nil }
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
}

struct UpdateRelease: Codable, Equatable {
    let tag: String, notes: String
    let digest: String?
    var version: String { tag.hasPrefix("v") ? String(tag.dropFirst()) : tag }
    var filename: String { "MacCleaner-\(version).dmg" }
}

enum UpdateIssue: Error {
    case invalid, limited(Date), integrity
}

private struct GitHubRelease: Decodable {
    struct Asset: Decodable {
        let name: String, state: String, browser_download_url: String
        let digest: String?
    }
    let tag_name: String, draft: Bool, prerelease: Bool
    let body: String?
    let assets: [Asset]
}

private extension URLRequest {
    // 留空时系统可能自动补上用户的语言列表。检查、下载及附件跳转都不指定语言偏好。
    var withNeutralLanguage: URLRequest {
        var copy = self
        copy.setValue("*", forHTTPHeaderField: "Accept-Language")
        return copy
    }
}

private final class UpdateRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // 元数据接口不跟随重定向。正式附件允许 GitHub 将请求交给它的资源服务器。
        let hosts = ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
        guard task.originalRequest?.url?.host == "github.com", let url = request.url,
              url.scheme == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, hosts.contains(url.host ?? "") else {
            completionHandler(nil)
            return
        }
        completionHandler(request.withNeutralLanguage)
    }
}

struct UpdateClient {
    let current: String
    private(set) var api = URL(string: "https://api.github.com/repos/AKin-lvyifang/mac-cleaner/releases/latest")!
    private(set) var releases = URL(string: "https://github.com/AKin-lvyifang/mac-cleaner/releases/")!
    private let session: URLSession

    init(current: String, configuration: URLSessionConfiguration = .ephemeral) {
        self.current = current
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 180
        session = URLSession(configuration: configuration)
    }

#if ENGINE_TESTS
    var reportTag: ((String) -> Void)?
    init(current: String, loopbackPort: Int) {
        self.init(current: current)
        releases = URL(string: "http://127.0.0.1:\(loopbackPort)/releases/")!
        api = releases.appendingPathComponent("latest")
    }
#endif

    private func request(_ url: URL, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("MacCleaner/\(current)", forHTTPHeaderField: "User-Agent")
        request.setValue(url == api ? "application/vnd.github+json" : "application/octet-stream", forHTTPHeaderField: "Accept")
        return request.withNeutralLanguage
    }

    func check() async throws -> UpdateRelease? {
        guard ReleaseVersion(current) != nil else { throw UpdateIssue.invalid }
        let (data, response) = try await session.data(for: request(api, timeout: 15), delegate: UpdateRedirects())
        return try decode(data, response, now: Date())
    }

    func validate(_ response: URLResponse, now: Date) throws {
        guard let http = response as? HTTPURLResponse else { throw UpdateIssue.invalid }
        if [403, 429].contains(http.statusCode) {
            let retry = http.value(forHTTPHeaderField: "Retry-After") ?? ""
            var until: Date?
            if let seconds = UInt(retry) {
                until = now.addingTimeInterval(Double(seconds))
            } else if !retry.isEmpty {
                let format = DateFormatter()
                format.locale = Locale(identifier: "en_US_POSIX")
                format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                until = format.date(from: retry)
            }
            if let raw = http.value(forHTTPHeaderField: "X-RateLimit-Reset"), let reset = UInt(raw),
               until == nil || http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
                until = max(until ?? now, Date(timeIntervalSince1970: Double(reset)))
            }
            throw UpdateIssue.limited(until.map { $0 > now ? $0 : now.addingTimeInterval(60) } ?? now.addingTimeInterval(60))
        }
        guard http.statusCode == 200 else { throw UpdateIssue.invalid }
    }

    func decode(_ data: Data, _ response: URLResponse, now: Date) throws -> UpdateRelease? {
        try validate(response, now: now)
        guard data.count <= 2_000_000, let info = try? JSONDecoder().decode(GitHubRelease.self, from: data),
              !info.draft, !info.prerelease, let version = ReleaseVersion(info.tag_name),
              let installed = ReleaseVersion(current) else { throw UpdateIssue.invalid }
#if ENGINE_TESTS
        reportTag?(info.tag_name)
#endif
        guard version > installed else { return nil }
        let notes = (info.body ?? "").split(whereSeparator: \.isNewline).prefix(4).joined(separator: "\n")
        let release = UpdateRelease(tag: info.tag_name, notes: String(notes.prefix(300)), digest: nil)
        let matches = info.assets.filter { $0.name == release.filename && $0.state == "uploaded" }
        guard matches.count == 1, let asset = matches.first,
              asset.browser_download_url == downloadURL(release).absoluteString else { return release }
        return UpdateRelease(tag: release.tag, notes: release.notes, digest: asset.digest)
    }

    func downloadURL(_ release: UpdateRelease) -> URL {
        releases.appendingPathComponent("download/\(release.tag)/\(release.filename)")
    }

    func page(_ release: UpdateRelease) -> URL {
        releases.appendingPathComponent("tag/\(release.tag)")
    }

    func download(_ release: UpdateRelease, to directory: URL) async throws -> URL {
        guard let version = ReleaseVersion(release.tag), let installed = ReleaseVersion(current),
              version > installed else { throw UpdateIssue.invalid }
        guard let digest = release.digest, digest.hasPrefix("sha256:"), digest.utf8.count == 71,
              digest.dropFirst(7).allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw UpdateIssue.integrity }
        let (file, response) = try await session.download(for: request(downloadURL(release), timeout: 60),
                                                          delegate: UpdateRedirects())
        defer { try? FileManager.default.removeItem(at: file) }
        try validate(response, now: Date())
        try Self.verify(file, digest: digest)
        // 搬移已校验的原文件，保留系统赋予的属性。重名时另存，绝不覆盖用户的下载。
        let target = directory.appendingPathComponent(release.filename)
        var destination = target
        var index = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = directory.appendingPathComponent("MacCleaner-\(release.version) (\(index)).dmg")
            index += 1
        }
        try FileManager.default.moveItem(at: file, to: destination)
        return destination
    }

    static func verify(_ file: URL, digest: String) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let block = try handle.read(upToCount: 1024 * 1024), !block.isEmpty {
            hash.update(data: block)
        }
        let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest.lowercased() == "sha256:" + actual else { throw UpdateIssue.integrity }
    }
}

enum UpdateDisplay: Equatable {
    case hidden, checking, available(UpdateRelease), latest, failed(String)
    case downloading, downloaded

    var message: String? {
        switch self {
        case .latest: return "已是最新"
        case .checking: return "正在检查更新…"
        case .downloading: return "正在下载并校验安装包…"
        case .downloaded: return "已打开安装包，请将应用拖入「应用程序」"
        case .failed(let reason): return reason
        default: return nil
        }
    }
}

final class UpdateController: ObservableObject {
    @Published private(set) var display: UpdateDisplay = .hidden
    @Published private(set) var checking = false
    private let defaults: UserDefaults
    private let client: UpdateClient
    private let firstCheck: Date
    private var manualPending = false
    private var cached: UpdateRelease?
    private var lastAttempt: Date?
    private var retryAfter: Date?
    private let directory: URL
    private let open: (URL) -> Bool
    var busy: Bool { checking || display == .downloading }

    init(client: UpdateClient, defaults: UserDefaults = .standard, started: Date = Date(),
         directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"),
         open: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.client = client
        self.directory = directory
        self.open = open
        self.defaults = defaults
        firstCheck = started.addingTimeInterval(60)
        lastAttempt = defaults.object(forKey: "update.lastAttempt") as? Date
        retryAfter = defaults.object(forKey: "update.retryAfter") as? Date
        if let data = defaults.data(forKey: "update.release"),
           let release = try? JSONDecoder().decode(UpdateRelease.self, from: data),
           let version = ReleaseVersion(release.tag), let installed = ReleaseVersion(client.current), version > installed {
            cached = release
            restore()
        }
    }

    func restore() {
        guard !busy else { return }
        if let tag = cached?.tag, let version = ReleaseVersion(tag),
           let skipped = defaults.string(forKey: "update.skipped").flatMap(ReleaseVersion.init),
           version <= skipped {
            display = .hidden
            return
        }
        display = cached.map(UpdateDisplay.available) ?? .hidden
    }

    func skip(_ release: UpdateRelease) {
        guard !checking, display == .available(release) else { return }
        defaults.set(release.version, forKey: "update.skipped")
        restore()
    }

    @discardableResult
    func download(_ release: UpdateRelease) -> Task<Void, Never>? {
        guard !busy, display == .available(release) else { return nil }
        if let until = retryAfter, until > Date() {
            display = .failed("下载请求受限，请稍后再试")
            return nil
        }
        display = .downloading
        return Task { @MainActor in
            do {
                let file = try await client.download(release, to: directory)
                display = open(file) ? .downloaded : .failed("请在「下载」文件夹中打开安装包")
            } catch UpdateIssue.integrity {
                let opened = open(client.page(release))
                display = .failed(opened ? "无法验证安装包，已打开发布页" : "无法验证安装包，发布页打开失败")
            } catch {
                rememberLimit(error)
                display = .failed("下载失败，请稍后再试")
            }
        }
    }

    private func rememberLimit(_ error: Error) {
        if case UpdateIssue.limited(let until) = error {
            retryAfter = until
            defaults.set(until, forKey: "update.retryAfter")
        }
    }

    func isDue(_ now: Date) -> Bool {
        now >= firstCheck && now >= (retryAfter ?? .distantPast) &&
            now.timeIntervalSince(lastAttempt ?? .distantPast) >= 86400
    }

    @discardableResult
    func check(manual: Bool, now: Date = Date()) -> Task<Void, Never>? {
        guard display != .downloading, manual || isDue(now) else { return nil }
        if manual, let until = retryAfter, until > now {
            display = .failed("检查更新过于频繁，请稍后再试")
            return nil
        }
        if manual {
            manualPending = true
            display = .checking
        } else if display == .latest {
            // “已是最新”只属于上次成功的主动检查。
            display = .hidden
        }
        guard !checking else { return nil }
        checking = true
        lastAttempt = now
        defaults.set(now, forKey: "update.lastAttempt")
        return Task { @MainActor in
            do {
                complete(.success(try await client.check()))
            } catch {
                complete(.failure(error))
            }
        }
    }

    private func complete(_ result: Result<UpdateRelease?, Error>) {
        checking = false
        defer { manualPending = false }
        switch result {
        case .success(let release):
            cached = release
            defaults.set(release.flatMap { try? JSONEncoder().encode($0) }, forKey: "update.release")
            if manualPending {
                display = release.map(UpdateDisplay.available) ?? .latest
            }
        case .failure(let error):
            rememberLimit(error)
            if manualPending { display = .failed("检查更新失败，请稍后再试") }
        }
        // 自动检查失败时沿用缓存中的新版，仍遵守跳过版本的设置。
        if !manualPending { restore() }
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
    let updates = UpdateController(client: UpdateClient(
        current: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""))
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let cleaner = Cleaner()
    let queue = DispatchQueue(label: "io.github.maccleaner.engine", qos: .utility)
    lazy var panel = PanelController(host: self)
    var gate = PressureGate()
    /// 当前或刚结束的清理。关闭面板不取消，再打开继续显示；看过结果后释放，不长期留着进程快照。
    var task: CleaningTask?
    var clearHint: Timer?
    private(set) var chromeSaving = ChromeSaving.unknown

    var autoEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "autoClean") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoClean") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wokeUp(_:)),
                                                        name: NSWorkspace.didWakeNotification, object: nil)
        item.button?.action = #selector(click)
        item.button?.target = self
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        queue.async {
            let file = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Google/Chrome/Local State")
            self.chromeSaving = ChromePreference.checkAtLaunch(at: file)
        }
        tick()
        Timer.scheduledTimer(withTimeInterval: sampleInterval, repeats: true) { [weak self] _ in self?.tick() }
    }

    @objc private func wokeUp(_ notification: Notification) {
        updates.check(manual: false)
    }

    func tick() {
        updates.check(manual: false)
        refreshIcon()
        if gate.observe(currentPressure(), at: Date.timeIntervalSinceReferenceDate, enabled: autoEnabled) {
            clean(.automatic)
        } else if !gate.busy {
            queue.async { self.cleaner.sample() }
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

    /// 左键开关面板，右键（或按住 Control 点）打开操作菜单。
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
        menu.autoenablesItems = false
        let check = menu.addItem(withTitle: "检查更新", action: #selector(checkForUpdates), keyEquivalent: "")
        check.target = self
        check.isEnabled = !gate.busy && updates.display != .downloading
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return menu
    }

    @objc func checkForUpdates() {
        // 等状态栏菜单收起再显示弹窗，避免菜单关闭事件一并关掉弹窗。
        DispatchQueue.main.async {
            guard let button = self.item.button else { return }
            if self.task?.finished == true { self.task = nil }
            self.updates.check(manual: true)
            self.panel.open(from: button)
        }
    }

    func preview(_ completion: @escaping (Plan, ChromeSaving) -> Void) {
        queue.async {
            let plan = self.cleaner.plan()
            let saving = self.chromeSaving
            DispatchQueue.main.async { completion(plan, saving) }
        }
    }

    // 调用者先确认，再把原始预览和行 ID 交回。关闭弹窗不打断引擎任务。
    @discardableResult
    func requestQuit(_ request: QuitRequest, preview: Plan,
                     onProgress: @escaping (CleaningProgress) -> Void = { _ in },
                     completion: @escaping (Report) -> Void) -> Bool {
        guard gate.beginManual() else { return false }
        refreshIcon()
        queue.async {
            let report = self.cleaner.quit(request, preview: preview) { event in
                DispatchQueue.main.async { onProgress(event) }
            }
            DispatchQueue.main.async {
                self.gate.finish()
                self.refreshIcon()
                completion(report)
            }
        }
        return true
    }

    @discardableResult
    func requestAutoLoad(_ enabled: Bool, tool: ResidentTool, completion: @escaping (Outcome) -> Void) -> Bool {
        guard gate.beginManual() else { return false }
        refreshIcon()
        queue.async {
            let outcome = self.cleaner.setAutoLoad(enabled, tool: tool)
            DispatchQueue.main.async {
                self.gate.finish()
                self.refreshIcon()
                completion(outcome)
            }
        }
        return true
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

// 同一用户、同一安装路径只允许一个菜单栏实例。CLI 在锁之前返回。
// 不复用清理操作的短时执行锁。文件保留，进程退出时内核释放锁。
final class MenuInstance {
    private let fd: Int32
    private init(_ fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    static func acquire(executable: String? = Bundle.main.executablePath,
                        directory: URL = FileManager.default.temporaryDirectory) -> MenuInstance? {
        guard let executable, !executable.isEmpty else { return nil }
        let path = URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
        let key = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent("io.github.maccleaner.\(getuid()).\(key).lock")
        let fd = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        return MenuInstance(fd)
    }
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

#if !ENGINE_TESTS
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
                    print(plan.memory.description)
                    print(plan.applications.description)
                    print("常驻工具 · 下次是否自动加载")
                    if plan.tools.isEmpty { print("  未发现可识别的常驻工具") }
                    for tool in plan.tools { print(tool.description) }
                    print("原清理清单")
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

        guard let instance = MenuInstance.acquire() else { exit(0) }
        ensureLoginItem()

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime((delegate, instance)) { app.run() }
    }
}
#endif
