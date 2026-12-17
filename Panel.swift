// 菜单栏面板：SwiftUI 写在 NSPopover 里。打开时创建，关闭后内容控制器、视图和清单快照一起释放。
import AppKit
import SwiftUI

// MARK: - 清理任务（AppDelegate 持有，关闭面板不取消）

final class CleaningTask {
    let automatic: Bool
    private(set) var plan: Plan?
    private(set) var order: [String] = []
    private(set) var current: String?
    private(set) var outcomes: [String: Outcome] = [:]
    var report: Report?
    var finished: Bool { report != nil }

    init(automatic: Bool) { self.automatic = automatic }

    /// 开始时按 ID 记下显示名和图标，清理中和结果页都用这份，不再按已结束的进程重新推断。
    private(set) var labels: [String: (name: String, icon: IconArt)] = [:]

    func planned(_ plan: Plan, _ ids: Set<String>) {
        self.plan = plan
        let chosen = plan.items.filter { ids.contains($0.id) }
        order = chosen.map(\.id)
        for item in chosen { labels[item.id] = (Classifier.displayName(item, plan: plan), Classifier.icon(item, plan: plan)) }
    }

    /// 锁冲突等情况下本次根本没有开始，没有逐项结果。
    var didNotStart: Bool { report?.didNotStart == true }

    func apply(_ event: CleaningProgress) {
        switch event {
        case .started(let id): current = id
        case .finished(let outcome): outcomes[outcome.id] = outcome; current = nil
        }
    }
}

/// 面板只通过这几个入口和常驻 App 打交道，验收入口可以换成固定数据。
protocol PanelHost: AnyObject {
    var task: CleaningTask? { get }
    var updateController: UpdateController? { get }
    var autoEnabled: Bool { get }
    func setAuto(_ on: Bool)
    func requestPreview(_ done: @escaping (Plan, ChromeSaving) -> Void)
    func startClean(_ plan: Plan, _ ids: Set<String>) -> Bool
    func requestQuit(_ request: QuitRequest, preview: Plan, onProgress: @escaping (CleaningProgress) -> Void,
                     completion: @escaping (Report) -> Void) -> Bool
    func requestAutoLoad(_ enabled: Bool, tool: ResidentTool, completion: @escaping (Outcome) -> Void) -> Bool
    func dismissTask()
}

extension PanelHost {
    var updateController: UpdateController? { nil }
}

extension AppDelegate: PanelHost {
    var updateController: UpdateController? { updates }
    func setAuto(_ on: Bool) { if autoEnabled != on { toggleAuto() } }
    func requestPreview(_ done: @escaping (Plan, ChromeSaving) -> Void) { preview(done) }
    func startClean(_ plan: Plan, _ ids: Set<String>) -> Bool {
        !ids.isEmpty && plan.warnings.isEmpty && clean(.manual, preview: plan, selectedIDs: ids)
    }
    func dismissTask() { if task?.finished == true { task = nil } }
}

// MARK: - 弹出面板

final class PanelController: NSObject, NSPopoverDelegate {
    private unowned let host: PanelHost
    private let activity = PanelActivity()
    private(set) var popover: NSPopover?
    private(set) weak var model: PanelModel?
    weak var lastContent: NSViewController?
    weak var lastPopover: NSPopover?

    init(host: PanelHost) { self.host = host }

    var isOpen: Bool { popover?.isShown == true }

    func toggle(from button: NSView) {
        if isOpen { close() } else { open(from: button) }
    }

    func open(from button: NSView) {
        guard popover == nil else { return }
        let model = PanelModel(host: host, activity: activity)
        let content = NSHostingController(rootView: PanelRoot(model: model))
        content.sizingOptions = .preferredContentSize
        let p = NSPopover()
        p.behavior = .transient
        p.animates = true
        p.delegate = self
        p.contentViewController = content
        self.model = model
        lastContent = content
        lastPopover = p
        popover = p
        NSApp.activate(ignoringOtherApps: true)
        p.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func close() { popover?.performClose(nil) }

    /// 引擎事件和任务状态变化后调用，面板没开时什么都不做。
    func refresh() { model?.taskChanged() }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover else { return }
        closed.contentViewController = nil
        closed.delegate = nil
        if closed === popover {
            popover = nil
            activity.model = nil
            activity.message = nil
            host.updateController?.restore()
        }
        // 视图拆掉后把空出来的堆内存还给系统，常驻占用才能回落。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { malloc_zone_pressure_relief(nil, 0) }
        // 已经看过的结果不再保留；自动清完的 4 秒提示期间除外。
        if let delegate = host as? AppDelegate, delegate.clearHint == nil { delegate.dismissTask() }
    }
}

// MARK: - 文案（Demo 的 reasons.json 原样移植，另补全部原因码）

struct Reason { let summary: String; let detail: String }

enum Copy {
    static let reasons: [String: Reason] = [
        // reasons.json
        "windowServer": Reason(summary: "结束会让桌面重启，应用退出",
                               detail: "它负责显示桌面和所有窗口。结束它会让桌面重启、所有应用退出，没保存的内容可能丢失。"),
        "managedSoftware": Reason(summary: "公司电脑管理软件",
                                  detail: "公司用它管理这台电脑，结束它可能影响办公和公司网络连接。"),
        "lark": Reason(summary: "保留消息和通话", detail: "飞书和它的配套服务要保持运行，避免漏掉消息或中断通话。"),
        "vibeBoss": Reason(summary: "任务可能还在运行", detail: "结束它可能中断正在执行的任务。用完的工具由 VibeBoss 自己关闭。"),
        "insufficientObservation": Reason(summary: "还不能确认已闲置 1 小时",
                                          detail: "还没看到它连续闲置满 1 小时，先保留，避免打断正在用的预览。"),
        "whitelist": Reason(summary: "白名单", detail: "你选择了始终保留它。移出白名单后，仍会检查它是否能安全结束。"),
        // 定稿 4：删掉「这个预览服务也已闲置」
        "workspaceRemoved": Reason(summary: "原工作目录已删除", detail: "这个服务原来使用的文件夹已不存在。结束会关闭服务，项目文件会保留。"),
        "idle": Reason(summary: "已闲置 1 小时以上",
                       detail: "它已经连续闲置至少 1 小时。结束会关闭本地预览，项目文件会保留，需要时可以重新启动。"),
        "chrome": Reason(summary: "内存节省已开到最大",
                         detail: "Chrome 会自动减少闲置标签页的内存占用，清理时会保留所有浏览器窗口。"),
        // 补充：可执行项
        "orphanNoConnections": Reason(summary: "启动它的程序已关闭", detail: "启动它的程序已关闭，暂时没看到网络连接。结束会停止这项后台任务。"),
        "idleSession": Reason(summary: "AI 会话已闲置 2 小时以上", detail: "这个 AI 会话已闲置至少 2 小时。结束也会停止和它一起运行的后台任务。"),
        "largeUserService": Reason(summary: "后台服务占用偏高", detail: "这是照片分析、文件同步这类系统后台服务，占用超过 512 MB。结束可能暂时中断同步或照片处理，系统可能稍后重新启动它。"),
        // 补充：保护项
        "launchd": Reason(summary: "由系统管理", detail: "由系统管理，留给系统处理。"),
        "rootService": Reason(summary: "系统服务", detail: "它由系统运行，清理时会保留。"),
        "caller": Reason(summary: "清理工具本身", detail: "这是 Mac Cleaner 自己和启动它的程序，清理时会保留。"),
        "queryFailed": Reason(summary: "暂时读不到状态", detail: "这次没能完整读取它的状态，为了安全先保留。"),
        "parentAlive": Reason(summary: "启动它的程序还在运行", detail: "它还归启动它的程序管理，可能正在被使用，先保留。"),
        "terminal": Reason(summary: "可能还连着终端", detail: "它可能还在终端窗口里运行，先保留。"),
        "protectedTree": Reason(summary: "关联的程序需要保留", detail: "和它关联的程序需要保留，一起结束可能影响别的程序，先保留。"),
        "systemSession": Reason(summary: "可能由系统管理", detail: "它可能由系统管理，先保留。"),
        "connected": Reason(summary: "仍有连接", detail: "它或和它关联的程序仍有连接，可能正在被使用，先保留。"),
        "unknownChild": Reason(summary: "可能还有其他程序依赖它", detail: "可能还有其他程序依赖它，先保留，避免误伤。"),
        "tooYoung": Reason(summary: "刚启动不久", detail: "它运行的时间还不长，可能正在被使用，先保留。"),
        "unknownDirectory": Reason(summary: "工作文件夹状态不明", detail: "没法确认它使用的工作文件夹还在不在，先保留。"),
        "unknownParent": Reason(summary: "认不出是谁启动的", detail: "没法确认是哪个程序启动了它，先保留。"),
        "sessionProtected": Reason(summary: "可能还在使用", detail: "还不能确认这个 AI 会话已经独立运行并闲置满 2 小时，先保留。"),
        "noRule": Reason(summary: "不在清理范围", detail: "这个应用不在清理范围内，由你决定是否退出。"),
    ]

    /// model.js 的 explanation：白名单优先，其次 Chrome，再按闲置分类（observedIdle → idle），最后按原因码；找不到回退 skipReason。
    static func explanation(_ item: Item, saving: ChromeSaving) -> Reason {
        let code = item.reasonCodes.first ?? ""
        if code != "whitelist" && item.category == "chrome" { return chrome(saving) }
        let key = code == "whitelist" ? code : (item.classification == "idle" || code == "observedIdle") ? "idle" : code
        if let reason = reasons[key] { return reason }
        let fallback = item.skipReason ?? ""
        return Reason(summary: fallback, detail: fallback)
    }

    /// Chrome 行只说已确认的事：见 PRD 的 Chrome 行表。
    static func chrome(_ saving: ChromeSaving) -> Reason {
        let keep = "Mac Cleaner 不会结束或重启 Chrome，清理时会保留所有浏览器窗口。"
        switch saving {
        case .maximum:   // 这是 Mac Cleaner 启动时确认的设置，之后在 Chrome 里改了不会即时反映
            return Reason(summary: reasons["chrome"]!.summary,
                          detail: reasons["chrome"]!.detail + "这是 Mac Cleaner 启动时确认的设置。")
        case .disabled: return Reason(summary: "内存节省未开启", detail: "可在 Chrome 设置里打开内存节省。" + keep)
        case .unknown: return Reason(summary: "", detail: keep)
        }
    }
}

// MARK: - 数字格式（照 model.js）

enum Format {
    static let mb = 1024.0 * 1024, gb = mb * 1024
    static func inGB(_ n: Double) -> String { String(format: "%.1f", n / gb) }
    static func bytes(_ n: UInt64) -> String {
        if n > 0 && n < 1 << 20 { return "<1 MB" }
        return Double(n) >= gb ? inGB(Double(n)) + " GB" : "\(Int((Double(n) / mb).rounded())) MB"
    }
    static func reading(_ n: UInt64?) -> String { n.map(bytes) ?? "未知" }

    static func share(_ n: Double, _ total: Double) -> String {
        guard total > 0 else { return "未知" }
        let p = n * 100 / total
        if p > 0 && p < 0.1 { return "<0.1%" }
        return String(format: p > 0 && p < 1 ? "%.1f%%" : "%.0f%%", p)
    }
    static func totalGB(_ total: UInt64) -> String {
        let value = Double(total) / gb
        return value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }
}

// MARK: - 行数据

enum IconArt: Equatable {
    case app(String)            // 应用包或系统应用路径
    case image(NSImage)         // 运行中应用自带的图标
    case language(String)       // node、vite、python：打包的彩色图
    case generic                // 认不出的服务：统一彩色通用图标
    case cleaner
}

struct Row: Identifiable {
    let id: String
    let item: Item
    let name: String
    let reason: Reason
    let icon: IconArt
}

// MARK: - 手动退出（与清理清单的勾选、自动清理完全分开）

struct Footprint {
    let bytes: UInt64
    let missing: Int
    let count: Int

    init(_ rows: [AppSummary]) {
        bytes = rows.reduce(0) { $0 + $1.footprintBytes }
        missing = rows.reduce(0) { $0 + $1.unknownCount }
        count = rows.reduce(0) { $0 + $1.targets.count }
    }

    var unknown: Bool { missing > 0 && missing == count }
    var text: String { unknown ? "未知" : (missing > 0 ? "至少 " : "") + Format.bytes(bytes) }
}

struct QuitChoice: Identifiable {
    let id: String
    let name: String
    let size: String
    let whitelisted: Bool
    let effect: String
    let app: AppSummary?
    let tool: ResidentTool?
    let services: [ResidentTool]

    init(_ row: AppSummary, tools: [ResidentTool] = []) {
        id = row.id
        name = row.name
        size = Footprint([row]).text
        whitelisted = row.isWhitelisted
        effect = row.quitEffect
        app = row
        tool = nil
        services = row.inputServices(in: tools)
    }

    init(_ tool: ResidentTool, name: String, app: AppSummary?) {
        id = tool.id
        self.name = name
        size = tool.footprintBytes.map(Format.bytes) ?? "—"
        whitelisted = tool.isWhitelisted
        effect = tool.quitEffect
        self.tool = tool
        self.app = app
        services = []
    }

    // 原进程确实退出后，只有同一服务或同一应用出现不同的运行实例才算重新运行。
    func restarted(in plan: Plan) -> Bool {
        if let tool, let prior = tool.target,
           let current = plan.tools.first(where: { $0.id == tool.id && $0.file == tool.file })?.target,
           current != prior { return true }
        guard let app, let prior = app.main, let bundle = app.bundleID, let path = app.bundlePath else { return false }
        return plan.applications.all.contains {
            guard $0.bundleID == bundle, $0.bundlePath == path, let main = $0.main, main != prior else { return false }
            return plan.processes[main.pid]?.uid == getuid()
        }
    }

    func serviceNotice(in plan: Plan) -> String {
        guard !services.isEmpty else { return "" }
        if services.contains(where: { old in
            plan.tools.contains { $0.file == old.file && $0.target != nil && $0.target != old.target }
        }) { return "后台服务又启动了。可在「其他小程序」里关闭下次自动加载。" }
        if services.contains(where: { service in
            guard let prior = service.target else { return false }
            return plan.processes[prior.pid]?.target == prior
        }) { return "仍有后台服务在运行。" }
        return ""
    }
}

struct QuitPrompt {
    let request: QuitRequest
    let choices: [QuitChoice]

    init(application: AppSummary, tools: [ResidentTool]) {
        request = .application(application.id)
        choices = [QuitChoice(application, tools: tools)]
    }

    init(idle: [AppSummary]) {
        request = .idle(Set(idle.map(\.id)))
        choices = idle.map { QuitChoice($0) }
    }

    init(tool: ResidentTool, name: String, app: AppSummary?) {
        request = .tool(tool.id)
        choices = [QuitChoice(tool, name: name, app: app)]
    }

    func result(_ outcomes: [Outcome], delta: Int64?, refreshed: Plan) -> String {
        let lines = choices.map { choice -> String in
            guard let outcome = outcomes.first(where: { $0.id == choice.id }) else { return choice.name + " · 结果未知" }
            if outcome.status == "terminated" {
                let detail = choice.restarted(in: refreshed) ? "重新运行了" : outcome.detail
                let notice = choice.serviceNotice(in: refreshed)
                return choice.name + " · " + detail + (notice.isEmpty || detail.hasSuffix("。") ? "" : "。") + notice
            }
            return choice.name + " · " + outcome.detail
        }
        let change: String
        if let delta {
            let amount = delta.magnitude < 1 << 20 ? "不足 1 MB" : Format.bytes(delta.magnitude)
            change = delta == 0 ? "可用内存没有变化" : "可用内存" + (delta > 0 ? "增加 " : "减少 ") + amount
        } else {
            change = "可用内存变化未知"
        }
        return (lines + [change]).joined(separator: "\n")
    }
}

/// 保存提示可能让弹出面板关闭。控制器只保留操作进度和回执，重新打开后用新预览核实结果。
final class PanelActivity {
    weak var model: PanelModel?
    private(set) var changingLoad = false
    private(set) var runningID: String?
    private(set) var finished: [String: Outcome] = [:]
    private var pendingResult: ((Plan) -> String)?
    var message: String? { didSet { model?.objectWillChange.send() } }
    var busy: Bool { runningID != nil || pendingResult != nil }

    func quit(_ prompt: QuitPrompt, plan: Plan, host: PanelHost) {
        guard !busy, let first = prompt.choices.first else { return }
        runningID = first.id
        message = nil
        let accepted = host.requestQuit(prompt.request, preview: plan, onProgress: { [weak self] event in
            guard let self else { return }
            switch event {
            case .started(let id): self.runningID = id
            case .finished(let outcome): self.finished[outcome.id] = outcome
            }
            self.model?.objectWillChange.send()
        }, completion: { [weak self] report in
            self?.complete { [outcomes = report.results, delta = report.availableDeltaBytes,
                             warnings = report.plan.warnings, didNotStart = report.didNotStart] fresh in
                if didNotStart { return warnings.joined(separator: "\n") }
                return prompt.result(outcomes, delta: delta, refreshed: fresh)
            }
        })
        if !accepted { refused() }
    }

    func changeLoad(_ tool: ResidentTool, name: String, host: PanelHost) {
        guard !busy, tool.canToggle else { return }
        changingLoad = true
        runningID = tool.id
        message = nil
        let accepted = host.requestAutoLoad(tool.loadState != .enabled, tool: tool) { [weak self] outcome in
            self?.complete { _ in name + " · " + outcome.detail }
        }
        if !accepted { refused() }
    }

    private func refused() {
        changingLoad = false
        runningID = nil
        message = "其他操作正在进行，请稍后重试。"
    }

    private func complete(_ result: @escaping (Plan) -> String) {
        pendingResult = result
        runningID = nil
        model?.load()
    }

    func received(_ plan: Plan) {
        guard let result = pendingResult else { return }
        pendingResult = nil
        changingLoad = false
        finished = [:]
        message = result(plan)
    }
}

/// 显示名、图标都从清单和进程快照推出来；清单只读，不改引擎判定。
enum Classifier {
    static func isSystem(_ item: Item) -> Bool {
        item.reasonCodes.contains { ["windowServer", "managedSoftware", "launchd", "rootService"].contains($0) }
    }

    static func displayName(_ item: Item, plan: Plan) -> String {
        var name = item.name
        if name.hasPrefix("白名单 · ") { name = String(name.dropFirst("白名单 · ".count)) }
        if name == "当前调用链" { return "Mac Cleaner" }
        if let kind = item.serviceKind {
            let suffix = item.category == "devServer" ? " 开发服务" : item.category == "orphan" ? " 残留进程" : ""
            if !suffix.isEmpty { return kind.displayName + suffix }
        }
        return name
    }

    static let knownApps: [String: String] = [
        "Chrome": "/Applications/Google Chrome.app", "Google Chrome": "/Applications/Google Chrome.app",
        "飞书": "/Applications/Lark.app", "飞书 MCP": "/Applications/Lark.app", "微信": "/Applications/WeChat.app",
        "VibeBoss": "/Applications/VibeBoss.app", "Claude": "/Applications/Claude.app",
        "访达": "/System/Library/CoreServices/Finder.app", "终端": "/System/Applications/Utilities/Terminal.app",
    ]
    static let monitor = "/System/Applications/Utilities/Activity Monitor.app"
    static let settings = "/System/Applications/System Settings.app"

    static func icon(_ item: Item, plan: Plan) -> IconArt {
        let codes = item.reasonCodes
        if codes.contains("windowServer") { return .app(monitor) }
        if isSystem(item) { return .app(settings) }
        if codes.first == "caller" { return .cleaner }
        if let kind = item.serviceKind { return .language(kind.rawValue) }
        if item.category == "aiSession" {
            return item.name.hasPrefix("claude") && exists(knownApps["Claude"]!) ? .app(knownApps["Claude"]!) : .generic
        }
        // 主进程排在 targets 首位；取路径里最外层的 .app 作为应用包。
        for target in item.targets.prefix(4) {
            if let path = plan.processes[target.pid]?.path, let range = path.range(of: ".app/") {
                return .app(String(path[..<range.lowerBound]) + ".app")
            }
        }
        let name = displayName(item, plan: plan)
        if let path = knownApps[name] ?? knownApps[item.name], exists(path) { return .app(path) }
        return .generic
    }

    static func entryIcon(_ entry: [String: String], running: [NSRunningApplication]) -> IconArt {
        let match = entry["match"] ?? "", name = entry["name"] ?? ""
        if match.contains("."), !match.contains("/"),
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: match) { return .app(url.path) }
        if match.hasPrefix("/"), match.hasSuffix(".app/") {
            let bundle = String(match.dropFirst().dropLast())
            if let app = running.first(where: { $0.bundleURL?.lastPathComponent == bundle }), let url = app.bundleURL {
                return .app(url.path)
            }
            for dir in ["/Applications/", NSHomeDirectory() + "/Applications/"] where exists(dir + bundle) {
                return .app(dir + bundle)
            }
        }
        if let kind = ServiceKind(name: name) { return .language(kind.rawValue) }
        if let path = knownApps[name], exists(path) { return .app(path) }
        return .generic
    }

    static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    /// 同名服务的区分信息：当前用户进程的工作文件夹，只取最后一级名称。
    /// 只在展开时读一次内核记录，身份对不上或读不到就不显示，不让引擎多查。
    static func folder(_ item: Item, plan: Plan) -> String? {
        guard ["devServer", "orphan", "aiSession"].contains(item.category) || item.serviceKind != nil,
              let root = item.targets.first, let prior = plan.processes[root.pid], prior.target == root,
              prior.uid == getuid(), readProc(root.pid)?.target == root else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(root.pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let bytes = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { Array($0.prefix { $0 != 0 }) }
        guard let path = String(bytes: bytes, encoding: .utf8), path.hasPrefix("/"), path != "/" else { return nil }
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? nil : last
    }

}

// MARK: - 面板状态（只活在面板打开期间）

final class PanelModel: ObservableObject {
    enum Page { case main, other, whitelist, adding }

    let host: PanelHost
    let activity: PanelActivity
    @Published var confirmation: QuitPrompt?
    @Published var openApp: String?
    @Published var page = Page.main
    @Published private(set) var plan: Plan?
    @Published private(set) var saving = ChromeSaving.unknown
    @Published private(set) var loading = false
    @Published var selected = Set<String>()
    @Published var expanded = Set<String>()
    @Published var showRule = false
    @Published var auto: Bool
    @Published var whitelist: [[String: String]]
    @Published var query = ""
    @Published private(set) var revision = 0
    private(set) var candidates: [Row] = []
    private var toolNames: [String: String] = [:]
    private var whitelistChanged = false
    /// 这次打开面板后见过的可清理项；nil 表示还没拿到第一份清单。
    private var seenCandidates: Set<String>?
    private var shownTask: ObjectIdentifier?
    private var icons: [String: NSImage] = [:]

    init(host: PanelHost, activity: PanelActivity = PanelActivity()) {
        self.host = host
        self.activity = activity
        auto = host.autoEnabled
        whitelist = Whitelist.items
        shownTask = host.task.map(ObjectIdentifier.init)
        activity.model = self
        if host.task == nil { load() }
    }

    var task: CleaningTask? { host.task }

    /// 所有重读清单都走这里（打开面板、改白名单返回、点完成、未能开始后、任务结束后）。
    /// 每次发起编号递增，只有最新一次的结果会被采用并解除禁用，过期的结果直接丢掉。
    private(set) var loadSerial = 0

    func load() {
        loadSerial += 1
        let serial = loadSerial
        loading = true
        host.requestPreview { [weak self] plan, saving in
            guard let self, serial == self.loadSerial else { return }
            // 清单到达时不播数字滚动：每次打开都按动画中间的缩放重画数字，会让系统字形缓存一直涨。
            var quiet = Transaction()
            quiet.disablesAnimations = true
            withTransaction(quiet) {
                self.loading = false
                self.saving = saving
                self.apply(plan)
            }
        }
    }

    func apply(_ plan: Plan) {
        self.plan = plan
        confirmation = nil
        activity.received(plan)
        toolNames.removeAll(keepingCapacity: true)
        candidates = plan.items.filter { $0.action == .terminate }.map { item in
            Row(id: item.id, item: item, name: Classifier.displayName(item, plan: plan),
                reason: Copy.explanation(item, saving: saving), icon: Classifier.icon(item, plan: plan))
        }
        // 勾选规则：本次打开面板的第一份清单用引擎的默认选择；之后每次重读，
        // 仍在清单里的项保持用户上次的选择，新冒出来的项默认不勾，让用户自己决定。
        let executable = Set(candidates.map(\.id))
        if seenCandidates == nil {
            selected = plan.selected(.manual).intersection(executable)
        } else {
            selected = selected.intersection(executable)
        }
        seenCandidates = (seenCandidates ?? []).union(executable)
        revision += 1
    }

    /// 顶部读数：结果页用执行后重读的数，清理中用清理前清单的数，没有清单时现读。
    var reading: (memory: MemoryReading, pressure: Int) {
        if let task {
            if let report = task.report { return (report.memory, report.pressureLevel) }
            if let plan = task.plan { return (plan.memory, plan.pressureLevel) }
        }
        if let plan { return (plan.memory, plan.pressureLevel) }
        return (MemoryReading(), currentPressure())
    }

    var canAct: Bool { !loading && !activity.busy && task == nil && plan != nil }

    func confirmQuit() {
        guard let prompt = confirmation, let plan, canAct else { return }
        confirmation = nil
        activity.quit(prompt, plan: plan, host: host)
    }

    // 首次查看常驻工具时才解析，每份清单只读一次。确认框和操作回执沿用同一个名字。
    func toolName(_ tool: ResidentTool) -> String {
        if let cached = toolNames[tool.id] { return cached }
        let name = tool.panelName
        toolNames[tool.id] = name
        return name
    }

    func changeLoad(_ tool: ResidentTool) {
        guard canAct else { return }
        activity.changeLoad(tool, name: toolName(tool), host: host)
    }

    var chosen: Int { selected.count }
    /// 重读清单期间不能用旧清单、旧选择提交，勾选也一起锁住。
    var canClean: Bool { canAct && chosen > 0 && plan?.warnings.isEmpty == true }

    func toggle(_ id: String) {
        guard !loading else { return }
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    func toggleAll() {
        guard !loading else { return }
        selected = selected.count == candidates.count ? [] : Set(candidates.map(\.id))
    }

    func toggleExpanded(_ id: String) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }

    func clean() {
        guard let plan, canClean else { return }
        if host.startClean(plan, selected) { taskChanged() }
    }

    func finish() {
        host.dismissTask()
        shownTask = nil
        expanded = []
        load()
        revision += 1
    }

    /// 本次没能开始（锁冲突）：回到预览，清单和勾选保持原样。
    func returnToPreview() {
        host.dismissTask()
        shownTask = nil
        if plan == nil { load() }
        revision += 1
    }

    func setAuto(_ on: Bool) {
        host.setAuto(on)
        auto = host.autoEnabled
    }

    func taskChanged() {
        let current = host.task.map(ObjectIdentifier.init)
        if current != shownTask {
            shownTask = current
            if current != nil { confirmation = nil; page = .main; expanded = [] }   // 自动清理开始时面板跟着切到清理中
            else if plan == nil { load() }
        }
        revision += 1
    }

    // 白名单：存储沿用 Whitelist.items，回到清单时按引擎重新判定。
    func addToWhitelist(_ entry: [String: String]) {
        guard let name = entry["name"], !name.isEmpty, !inWhitelist(name) else { return }
        guard entry["match"].map({ $0.hasPrefix("/") && $0.hasSuffix(".app/") }) == true || Whitelist.validatedName(name) != nil else { return }
        Whitelist.items = Whitelist.items + [entry]
        whitelist = Whitelist.items
        whitelistChanged = true
        query = ""
        page = .whitelist
    }

    func removeFromWhitelist(_ entry: [String: String]) {
        var items = Whitelist.items
        guard let index = items.firstIndex(of: entry) else { return }
        items.remove(at: index)
        Whitelist.items = items
        whitelist = Whitelist.items
        whitelistChanged = true
    }

    /// 去重只认名称完全相同（忽略大小写和首尾空白），不推断「某条已经覆盖另一条」。是否真的被保护，以引擎重读的清单为准。
    func inWhitelist(_ input: String) -> Bool {
        whitelist.contains { Whitelist.sameName(input, $0["name"] ?? "") }
    }

    /// 手输名称不合格（少于 2 个字、带 /、只有空白）时不能添加。
    func invalidQuery(_ input: String) -> Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && Whitelist.validatedName(input) == nil
    }

    /// 输入框提交：名字和正在运行的应用完全相同时保存应用路径规则，否则按引擎校验后的名称保存。
    func submitQuery() {
        guard let name = Whitelist.validatedName(query), !inWhitelist(name) else { return }
        if let app = runningChoices().first(where: { Whitelist.sameName(name, $0.name) }) {
            addToWhitelist(["name": app.name, "match": app.match])
        } else if let entry = Whitelist.nameEntry(name, existing: whitelist) {
            addToWhitelist(entry)
        }
    }

    func back() {
        if page == .adding { page = .whitelist; query = ""; return }
        openApp = nil
        page = .main
        if whitelistChanged && task == nil {
            whitelistChanged = false
            load()
        }
    }

    lazy var running: [NSRunningApplication] = NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular && $0.bundleURL != nil && $0.processIdentifier != getpid() }
        .sorted { ($0.localizedName ?? "").localizedStandardCompare($1.localizedName ?? "") == .orderedAscending }

    func runningChoices() -> [(name: String, match: String, app: NSRunningApplication)] {
        let key = query.trimmingCharacters(in: .whitespaces).lowercased()
        var seen = Set<String>()
        return running.compactMap { app in
            guard let name = app.localizedName, let url = app.bundleURL, !inWhitelist(name),
                  seen.insert(name).inserted, key.isEmpty || name.lowercased().contains(key) else { return nil }
            return (name, "/" + url.lastPathComponent + "/", app)
        }
    }

    func image(_ art: IconArt) -> NSImage? {
        switch art {
        case .app(let path):
            if let cached = icons[path] { return cached }
            let image = NSWorkspace.shared.icon(forFile: path)
            icons[path] = image
            return image
        case .image(let image): return image
        case .language(let name):
            if let cached = icons[name] { return cached }
            let image = PanelResources.image(name)
            icons[name] = image
            return image
        case .generic: return nil
        case .cleaner:
            if let cached = icons["@cleaner"] { return cached }
            let image = PanelResources.image("AppIcon", ext: "icns") ?? NSApp.applicationIconImage
            icons["@cleaner"] = image
            return image
        }
    }
}

/// 打包时 build.sh 把彩色图标拷进 Contents/Resources/；直接编译的验收产物从可执行文件旁边找。
enum PanelResources {
    static func image(_ name: String, ext: String = "png") -> NSImage? {
        if let url = Bundle.main.url(forResource: name, withExtension: ext), let image = NSImage(contentsOf: url) { return image }
        guard let exe = Bundle.main.executableURL?.deletingLastPathComponent() else { return nil }
        let up = exe.deletingLastPathComponent()
        for dir in [exe, up.appendingPathComponent("Resources"), up.appendingPathComponent("assets"),
                    up.deletingLastPathComponent().appendingPathComponent("assets")] {
            if let image = NSImage(contentsOf: dir.appendingPathComponent(name + "." + ext)) { return image }
        }
        return nil
    }
}

// MARK: - 颜色和尺寸（取自 Demo 的 styles.css）

extension Color {
    static func dynamic(_ light: UInt32, _ dark: UInt32, _ la: CGFloat = 1, _ da: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let v = isDark ? dark : light, a = isDark ? da : la
            return NSColor(srgbRed: CGFloat(v >> 16 & 0xff) / 255, green: CGFloat(v >> 8 & 0xff) / 255,
                           blue: CGFloat(v & 0xff) / 255, alpha: a)
        })
    }
}

enum Tone {
    static let ink = Color.dynamic(0x19202c, 0xf4f6fb)
    static let sub = Color.dynamic(0x425067, 0xbfc7d4)
    static let muted = Color.dynamic(0x435167, 0xb0bacb)
    static let soft = Color.dynamic(0x3c4d69, 0xe2eaff, 0.085, 0.095)
    static let card = Color.dynamic(0xffffff, 0xffffff, 0.66, 0.081)
    static let highlight = Color.dynamic(0xffffff, 0xffffff, 0.93, 0.125)
    static let track = Color.dynamic(0x384a60, 0xb2bbd1, 0.22, 0.35)
    static let line = Color.dynamic(0x273549, 0xdfe6f5, 0.105, 0.13)
    static let accent = Color.dynamic(0x006bdc, 0x0076ed)
    static let link = Color.dynamic(0x0054ab, 0x79b9ff)
    static let warn = Color.dynamic(0x8c4100, 0xffb660)
    static let red = Color.dynamic(0xb83036, 0xff8688)
    static let good = Color.dynamic(0x086747, 0x72dfb1)
    static let box = Color.dynamic(0xffffff, 0x383c45)

    static func signal(_ pressure: Int) -> Color {
        switch pressure {
        case 1: return .dynamic(0x15916c, 0x54dca9)
        case 2: return .dynamic(0xe28112, 0xffb94b)
        case 4: return .dynamic(0xd53a38, 0xff817c)
        default: return sub
        }
    }
}

let pad: CGFloat = 17
let springy = Animation.spring(response: 0.3, dampingFraction: 0.82)

// MARK: - 视图

struct PanelRoot: View {
    @ObservedObject var model: PanelModel
    @State private var highlighted: MemoryPart?
    var maxHeight: CGFloat = min(685, (NSScreen.main?.visibleFrame.height ?? 800) - 24)

    var body: some View {
        VStack(spacing: 0) {
            switch model.page {
            case .other:
                if let plan = model.plan {
                    OtherProgramsPage(model: model, plan: plan)
                        .transition(.opacity.combined(with: .offset(x: 10)))
                }
            case .whitelist, .adding:
                WhitelistPage(model: model, maxHeight: maxHeight)
                    .transition(.opacity.combined(with: .offset(x: 10)))
            case .main:
                VStack(spacing: 0) {
                    Header(reading: model.reading, highlighted: $highlighted)
                    if let task = model.task {
                        ResultsPage(model: model, task: task, maxHeight: maxHeight - (highlighted == nil ? 130 : 166))
                    } else {
                        Checklist(model: model, maxHeight: maxHeight - (highlighted == nil ? 130 : 166))
                    }
                }
                .transition(.opacity)
            }
            if model.task == nil && (model.page == .main || model.page == .other) { ActivityNotice(model: model) }
        }
        .frame(width: 366, height: (model.page == .main || model.page == .other) && model.task == nil ? maxHeight : nil)
        .disabled(model.confirmation != nil)
        .accessibilityHidden(model.confirmation != nil)
        .overlay {
            if let prompt = model.confirmation {
                QuitConfirmation(model: model, prompt: prompt, maxHeight: maxHeight)
            }
        }
        .animation(.easeOut(duration: 0.17), value: model.confirmation != nil)
        .foregroundColor(Tone.ink)
        .font(.system(size: 13))
        .animation(.easeOut(duration: 0.17), value: model.page)
    }
}

enum MemoryPart: String, CaseIterable {
    case wired = "系统占用", compressed = "压缩", apps = "应用"

    var color: Color {
        switch self {
        case .wired: return Tone.muted
        case .compressed: return Tone.accent
        case .apps: return Tone.signal(1)
        }
    }

    func bytes(in memory: MemoryReading) -> UInt64? {
        switch self {
        case .wired: return memory.wiredBytes
        case .compressed: return memory.compressedBytes
        case .apps: return memory.appBytes
        }
    }

    func explanation(_ memory: MemoryReading) -> String {
        switch self {
        case .wired: return "系统和驱动锁定的内存，无法清理。"
        case .compressed:
            return "压缩前 " + Format.reading(memory.uncompressedBytes) +
                "，交换空间已用 " + Format.reading(memory.swapUsedBytes) + "。"
        case .apps: return "已用内存扣除系统占用和压缩区后的估算值。"
        }
    }
}

struct MemoryBar: View {
    let memory: MemoryReading
    @Binding var highlighted: MemoryPart?

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { g in
                HStack(spacing: 0) {
                    ForEach(MemoryPart.allCases, id: \.self) { part in
                        let amount = Double(part.bytes(in: memory) ?? 0)
                        let ratio = min(1, amount / Double(max(1, memory.totalBytes)))
                        part.color
                            .overlay {
                                if part == .compressed {
                                    Canvas { context, size in
                                        var stripes = Path()
                                        for x in stride(from: CGFloat(0), to: size.width, by: 8) {
                                            stripes.move(to: CGPoint(x: x, y: 0))
                                            stripes.addLine(to: CGPoint(x: x - size.height, y: size.height))
                                        }
                                        context.stroke(stripes, with: .color(Tone.box.opacity(0.5)), lineWidth: 3)
                                    }
                                }
                            }
                            .overlay(alignment: .trailing) { Tone.box.frame(width: 1) }
                            .frame(width: g.size.width * ratio)
                            .clipped()
                            .opacity(highlighted == nil || highlighted == part ? 1 : 0.28)
                    }
                }
                .frame(width: g.size.width, alignment: .leading)
                .background(Tone.track)
                .clipShape(Capsule())
            }
            .frame(height: 9)
            HStack(spacing: 0) {
                ForEach(MemoryPart.allCases, id: \.self) { part in
                    if part != .wired { Spacer(minLength: 0) }
                    Button {
                        withAnimation(.easeOut(duration: 0.17)) { highlighted = highlighted == part ? nil : part }
                    } label: {
                        HoverRow(radius: 6) {
                            HStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 2).fill(part.color).frame(width: 7, height: 7)
                                Text(part.rawValue).foregroundColor(Tone.sub)
                                Text(Format.reading(part.bytes(in: memory))).fontWeight(.semibold).monospacedDigit()
                            }
                            .padding(4)
                            .background(RoundedRectangle(cornerRadius: 6).fill(highlighted == part ? Tone.soft : .clear))
                            .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain).focusable(false)
                }
            }
            .font(.system(size: 11.5)).lineLimit(1).minimumScaleFactor(0.9)
            .padding(.horizontal, -4)
            if let highlighted {
                Text(highlighted.explanation(memory))
                    .font(.system(size: 11.5)).foregroundColor(Tone.sub)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 9).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Tone.card))
                    .transition(.opacity)
            }
        }
    }
}

struct Header: View {
    let reading: (memory: MemoryReading, pressure: Int)
    @Binding var highlighted: MemoryPart?

    var body: some View {
        let total = Double(reading.memory.totalBytes)
        let available = reading.memory.availableBytes.map { Double($0) }
        let used = reading.memory.usedBytes.map { Double($0) }
        let ratio = used.map { total > 0 ? min(1, $0 / total) : 0 } ?? 0
        let signal = Tone.signal(available == nil ? 0 : reading.pressure)
        let label = [1: "正常", 2: "紧张", 4: "严重"][reading.pressure] ?? "未知"
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                CleanerIcon().frame(width: 26, height: 26).padding(.leading, -3)
                Text("Mac Cleaner").font(.system(size: 14, weight: .semibold)).tracking(-0.25)
                Spacer()
                HStack(spacing: 7) {
                    ZStack {
                        Circle().stroke(Tone.line, lineWidth: 2.85)
                        Circle().trim(from: 0, to: ratio).stroke(signal, style: StrokeStyle(lineWidth: 2.85))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 19.7, height: 19.7)
                    .frame(width: 24, height: 24)
                    Text(used.map { Format.share($0, total) } ?? "未知")
                        .font(.system(size: available == nil ? 15 : 19, weight: .semibold)).tracking(-0.6)
                        .monospacedDigit()
                        .contentTransition(.numericText(countsDown: false))
                }
                .help("内存压力" + label)
            }
            HStack(alignment: .firstTextBaseline) {
                (Text("已用 ").font(.system(size: 13)).foregroundColor(Tone.sub)
                 + Text(used.map { Format.inGB($0) } ?? "未知")
                    .font(.system(size: available == nil ? 17 : 23, weight: .semibold)).foregroundColor(Tone.ink)
                 + Text(" / \(Format.totalGB(reading.memory.totalBytes)) GB").font(.system(size: 13)).foregroundColor(Tone.sub))
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: false))
                Spacer()
                Text("可用 " + (available.map { Format.inGB($0) + " GB" } ?? "未知"))
                    .font(.system(size: 12)).foregroundColor(Tone.sub).monospacedDigit()
                    .contentTransition(.numericText(countsDown: false))
            }
            .padding(.vertical, 7)
            MemoryBar(memory: reading.memory, highlighted: $highlighted)
        }
        .padding(.horizontal, pad)
        .padding(.top, 13)
        .padding(.bottom, 9)
        .animation(.easeOut(duration: 0.38), value: ratio)
        .overlay(alignment: .bottom) { Rectangle().fill(Tone.line).frame(height: 1) }
    }
}

struct CleanerIcon: View {
    var body: some View {
        if let image = PanelResources.image("AppIcon", ext: "icns") ?? NSApp?.applicationIconImage {
            Image(nsImage: image).resizable().interpolation(.high)
        } else { GenericIcon() }
    }
}

/// 每一行的彩色图标：应用真实图标、开发服务的语言图标、认不出时的统一彩色图标。
struct RowIcon: View {
    let art: IconArt
    let image: NSImage?
    var size: CGFloat = 32

    var body: some View {
        Group {
            switch art {
            case .language:
                ZStack {
                    RoundedRectangle(cornerRadius: size * 7 / 32, style: .continuous).fill(Color.white)
                        .frame(width: size * 26 / 32, height: size * 26 / 32)
                        .shadow(color: Color(.sRGB, red: 0.055, green: 0.153, blue: 0.263, opacity: 0.11), radius: 0.5)
                    if let image { Image(nsImage: image).resizable().interpolation(.high).frame(width: size * 20 / 32, height: size * 20 / 32) }
                }
            case .generic:
                GenericIcon().padding(size * 3 / 32)
            default:
                if let image { Image(nsImage: image).resizable().interpolation(.high) } else { GenericIcon().padding(size * 3 / 32) }
            }
        }
        .frame(width: size, height: size)
    }
}

struct GenericIcon: View {
    var body: some View {
        GeometryReader { g in
            ZStack {
                RoundedRectangle(cornerRadius: g.size.width * 0.24, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.18, green: 0.80, blue: 0.72), Color(red: 0.16, green: 0.45, blue: 0.95)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "terminal.fill")
                    .font(.system(size: g.size.width * 0.46, weight: .semibold))
                    .foregroundColor(.white)
            }
        }
    }
}

struct Usage: View {
    let value: UInt64
    let total: UInt64
    var bar = true
    var lowerBound = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            (Text((lowerBound ? "≥ " : "") + Format.bytes(value)).foregroundColor(Tone.ink).fontWeight(.medium)
             + Text(" · " + Format.share(Double(value), Double(total))).foregroundColor(Tone.sub))
                .font(.system(size: bar ? 12 : 11.5)).monospacedDigit().lineLimit(1)
            if bar {
                ZStack(alignment: .leading) {
                    Capsule().fill(Tone.line)
                    Capsule().fill(Tone.sub.opacity(0.76))
                        .frame(width: max(1, 84 * min(1, Double(value) / Double(max(total, 1)))))
                }
                .frame(width: 84, height: 2.5)
            }
        }
        .fixedSize()
        .help((lowerBound ? "至少占整机内存的 " : "占整机内存的 ") + Format.share(Double(value), Double(total)))
    }
}

struct Chevron: View {
    let open: Bool
    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: 10.5, weight: .semibold))
            .foregroundColor(Tone.muted)
            .rotationEffect(.degrees(open ? 90 : 0))
    }
}

struct SectionHeading<Trailing: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    let count: Int
    var titleColor: Color = Tone.ink
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium)).foregroundColor(tint).frame(width: 16)
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(titleColor)
            Text("\(count)").font(.system(size: 12)).foregroundColor(Tone.muted).monospacedDigit()
            Spacer(minLength: 4)
            trailing
        }
        .frame(minHeight: 29)
    }
}

struct Tick: View {
    let on: Bool
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(on ? Tone.accent : Tone.box)
            RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(on ? Tone.accent : Tone.track, lineWidth: 1)
            Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)).foregroundColor(.white)
                .scaleEffect(on ? 1 : 0.4).opacity(on ? 1 : 0)
        }
        .frame(width: 16, height: 16)
    }
}

struct Switch: View {
    let on: Bool
    var body: some View {
        ZStack(alignment: on ? .trailing : .leading) {
            Capsule().fill(on ? Tone.accent : Tone.track)
            Circle().fill(Color.white).frame(width: 14, height: 14)
                .shadow(color: Color(.sRGB, red: 0.08, green: 0.17, blue: 0.26, opacity: 0.19), radius: 1.5, y: 1)
                .padding(2)
        }
        .frame(width: 30, height: 18)
    }
}

struct PrimaryButton: View {
    let title: String
    var symbol: String?
    var enabled = true
    var small = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if let symbol { Image(systemName: symbol).font(.system(size: small ? 12 : 14, weight: .semibold)) }
                Text(title).font(.system(size: small ? 12.5 : 13.5, weight: .semibold))
            }
            .frame(maxWidth: small ? nil : .infinity, minHeight: small ? 31 : 36)
            .padding(.horizontal, 12)
            .foregroundColor(enabled ? .white : Tone.muted)
            .background(RoundedRectangle(cornerRadius: small ? 8 : 10, style: .continuous).fill(enabled ? Tone.accent : Tone.soft))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle()).focusable(false)
        .disabled(!enabled)
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.987 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

struct HoverRow<Content: View>: View {
    var radius: CGFloat = 9
    var color = Tone.soft
    @ViewBuilder var content: Content
    @State private var hover = false
    var body: some View {
        content
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(hover ? color : .clear))
            .onHover { hover = $0 }
    }
}

/// 内容高度跟着行数走，超过面板可用高度时才滚动。
struct FitScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder var content: Content
    @State private var height: CGFloat = 0

    var body: some View {
        ScrollView(.vertical) {
            content.background(GeometryReader { g in
                Color.clear.preference(key: HeightKey.self, value: g.size.height)
            })
        }
        .scrollIndicators(.automatic)
        .frame(height: min(max(height, 1), max(maxHeight, 120)))
        .onPreferenceChange(HeightKey.self) { height = $0 }
    }
}

struct HeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: 预览页

struct Checklist: View {
    @ObservedObject var model: PanelModel
    let maxHeight: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let plan = model.plan {
                        ForEach(plan.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.system(size: 12)).foregroundColor(Tone.warn).padding(.vertical, 6)
                        }
                        let apps = plan.applications
                        if !apps.idle.isEmpty {
                            SectionHeading(symbol: "sparkles", tint: Tone.good, title: "可以腾出", count: apps.idle.count) {
                                PrimaryButton(title: "全部退出 " + Footprint(apps.idle).text, symbol: "power",
                                              enabled: model.canAct, small: true) {
                                    model.confirmation = QuitPrompt(idle: apps.idle)
                                }
                            }
                            .padding(.vertical, 5)
                            ForEach(apps.idle) { app in
                                ApplicationRow(model: model, app: app, plan: plan, idle: true)
                            }
                        }
                        if !model.candidates.isEmpty {
                            Candidates(model: model, total: plan.memory.totalBytes)
                                .disabled(!model.canAct).padding(.vertical, 6)
                        }
                        if !apps.all.isEmpty || !plan.tools.isEmpty {
                            SectionHeading(symbol: "square.grid.2x2", tint: Tone.sub, title: "按应用", count: apps.rows.count + 1) {
                                Text("占用 · 占比").font(.system(size: 12)).foregroundColor(Tone.muted)
                            }
                            .padding(.top, 4)
                            ForEach(apps.rows) { app in
                                ApplicationRow(model: model, app: app, plan: plan)
                            }
                            OtherProgramsLink(model: model, plan: plan)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("进程合计 " + Footprint(apps.all).text).monospacedDigit()
                                Text("进程占用包含压缩和换出的内存，合计可能超过实际内存。")
                            }
                            .font(.system(size: 11.5)).foregroundColor(Tone.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 9)
                            .overlay(alignment: .top) { Tone.line.frame(height: 1) }
                            .padding(.top, 6)
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在读取清单").font(.system(size: 12)).foregroundColor(Tone.sub)
                        }
                        .frame(maxWidth: .infinity, minHeight: 64)
                    }
                }
                .padding(.horizontal, pad).padding(.top, 5)
            }
            Preferences(model: model)
                .padding(.horizontal, pad).padding(.top, 4).padding(.bottom, 13)
        }
        .frame(maxHeight: maxHeight)
    }
}

struct ApplicationRow: View {
    @ObservedObject var model: PanelModel
    let app: AppSummary
    let plan: Plan
    var idle = false

    private var summary: String {
        var facts = ["\(app.targets.count) 个进程"]
        if idle, let time = app.idleSeconds { facts.insert("后台闲置 \(Int(time / 3600)) 小时", at: 0) }
        if app.category != .user { facts.append(app.category.title) }
        if app.isWhitelisted { facts.append("白名单") }
        return facts.joined(separator: " · ")
    }

    var body: some View {
        let open = model.openApp == app.id
        let art = app.bundlePath.map(IconArt.app) ?? (app.name == "WindowServer" ? .app(Classifier.monitor) : .generic)
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(springy) { model.openApp = open ? nil : app.id } } label: {
                HoverRow {
                    HStack(spacing: 9) {
                        RowIcon(art: art, image: model.image(art))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: app.name).font(.system(size: 13, weight: .medium))
                                .lineLimit(open ? nil : 1).fixedSize(horizontal: false, vertical: true)
                            if let outcome = model.activity.finished[app.id] {
                                Text(outcome.status == "terminated" ? "已退出" : "没退出").foregroundColor(Tone.sub)
                            } else if model.activity.runningID == app.id {
                                HStack(spacing: 5) { Spinner(); Text("退出中…") }.foregroundColor(Tone.link)
                            } else {
                                Text(summary).foregroundColor(idle ? Tone.warn : Tone.sub).lineLimit(1)
                            }
                        }
                        .font(.system(size: 11.5))
                        Spacer(minLength: 0)
                        if app.unknownCount == app.targets.count {
                            Text("未知").foregroundColor(Tone.muted)
                        } else {
                            Usage(value: app.footprintBytes, total: plan.memory.totalBytes, lowerBound: app.unknownCount > 0)
                        }
                        Chevron(open: open)
                    }
                    .padding(.vertical, 6).padding(.horizontal, 5)
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain).focusable(false)
            .padding(.horizontal, -5)
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    if app.targets.count > 1, let main = app.main, let process = plan.processes[main.pid] {
                        let others = app.targets.filter { $0 != main }.compactMap { plan.processes[$0.pid] }
                        let known = others.filter(\.hasFootprint)
                        let amount = known.reduce(UInt64(0)) { $0 + $1.footprint }
                        let size = known.isEmpty ? "未知" : (known.count < app.targets.count - 1 ? "至少 " : "") + Format.bytes(amount)
                        HStack { Text("主程序"); Spacer(); Text(process.hasFootprint ? Format.bytes(process.footprint) : "未知") }
                        HStack { Text("其他 \(app.targets.count - 1) 个进程"); Spacer(); Text(size) }
                    }
                    if app.bundleID == chromeID, model.saving != .unknown {
                        Text(Copy.chrome(model.saving).summary + "（启动时）")
                    }
                    if app.canQuit {
                        Text(app.quitEffect).fixedSize(horizontal: false, vertical: true)
                        Button {
                            model.confirmation = idle ? QuitPrompt(idle: [app]) : QuitPrompt(application: app, tools: plan.tools)
                        } label: {
                            Label("退出 " + app.name, systemImage: "power")
                                .font(.system(size: 12, weight: .semibold)).foregroundColor(Tone.red)
                                .padding(.horizontal, 10).frame(minHeight: 26)
                                .background(RoundedRectangle(cornerRadius: 7).fill(Tone.soft))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PressStyle()).focusable(false).disabled(!model.canAct)
                    } else {
                        Label(app.lockReason ?? "身份读不全，为安全先保留", systemImage: "lock")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.system(size: 11.5)).foregroundColor(Tone.sub).monospacedDigit()
                .padding(.leading, 41).padding(.trailing, 5).padding(.bottom, 8)
                .transition(.opacity)
            }
        }
    }
}

struct QuitConfirmation: View {
    @ObservedObject var model: PanelModel
    let prompt: QuitPrompt
    let maxHeight: CGFloat

    var body: some View {
        let single = prompt.choices.count == 1
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.28).onTapGesture { model.confirmation = nil }
            VStack(alignment: .leading, spacing: 10) {
                Text(single ? "退出 " + prompt.choices[0].name + "？" : "退出 \(prompt.choices.count) 个闲置应用？")
                    .font(.system(size: 15, weight: .semibold)).lineLimit(2)
                FitScroll(maxHeight: maxHeight - 128) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(prompt.choices) { choice in
                            if !single { Text(choice.name).fontWeight(.semibold).padding(.top, 4) }
                            detail("当前占用", choice.size)
                            detail("白名单", choice.whitelisted ? "在白名单中，仅本次退出" : "不在白名单中")
                            detail("关了会怎样", choice.effect, color: Tone.warn)
                        }
                        if case .idle = prompt.request {
                            Text("请先保存工作。恢复活动的应用会跳过。")
                                .foregroundColor(Tone.sub).padding(.top, 4)
                        }
                    }
                    .font(.system(size: 12))
                }
                HStack(spacing: 8) {
                    Spacer()
                    Button { model.confirmation = nil } label: {
                        Text("取消").padding(.horizontal, 14).frame(height: 30)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Tone.soft))
                    }
                    .buttonStyle(PressStyle()).focusable(false).keyboardShortcut(.cancelAction)
                    Button { model.confirmQuit() } label: {
                        Text(single ? "退出" : "全部退出").foregroundColor(Tone.box)
                            .padding(.horizontal, 14).frame(height: 30)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Tone.red))
                    }
                    .buttonStyle(PressStyle()).focusable(false).disabled(!model.canAct)
                }
                .font(.system(size: 12.5, weight: .semibold))
            }
            .padding(pad)
            .background(RoundedRectangle(cornerRadius: 14).fill(Tone.box))
            .transition(.move(edge: .bottom))
        }
    }

    private func detail(_ key: String, _ value: String, color: Color = Tone.ink) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(key).foregroundColor(Tone.sub).fixedSize()
            Spacer(minLength: 0)
            Text(value).foregroundColor(color).multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .overlay(alignment: .bottom) { Tone.line.frame(height: 1) }
    }
}

struct ActivityNotice: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        if let message = model.activity.message {
            HStack(alignment: .top, spacing: 8) {
                FitScroll(maxHeight: 144) {
                    Text(message).frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true).lineSpacing(3)
                }
                Button { model.activity.message = nil } label: {
                    Image(systemName: "xmark").frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain).focusable(false).accessibilityLabel("关闭提示")
            }
            .font(.system(size: 12, weight: .medium))
            .padding(10).foregroundColor(Tone.box)
            .background(RoundedRectangle(cornerRadius: 9).fill(Tone.ink))
            .padding(.horizontal, pad).padding(.vertical, 4)
        }
    }
}

struct Candidates: View {
    @ObservedObject var model: PanelModel
    let total: UInt64

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeading(symbol: "checkmark.circle", tint: Tone.good, title: "可清理", count: model.candidates.count) {
                if model.loading {
                    ProgressView().controlSize(.small).scaleEffect(0.7).frame(height: 16)   // 重读清单中，勾选和提交暂停
                } else if model.candidates.count > 1 {
                    Button(model.chosen == model.candidates.count ? "取消全选" : "全选") {
                        withAnimation(springy) { model.toggleAll() }
                    }
                    .buttonStyle(.plain).focusable(false).font(.system(size: 12)).foregroundColor(Tone.link)
                } else {
                    Text("当前占用").font(.system(size: 12)).foregroundColor(Tone.muted)
                }
            }
            .padding(.bottom, 4)
            VStack(spacing: 0) {
                ForEach(Array(model.candidates.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { Rectangle().fill(Tone.line).frame(height: 1) }
                    ActionRow(model: model, row: row, total: total)
                }
            }
            .padding(.horizontal, -4)
            HStack {
                Spacer()
                PrimaryButton(title: model.chosen > 0 ? "结束所选 \(model.chosen) 项" : "请选择清理项",
                              symbol: "checklist", enabled: model.canClean, small: true) { model.clean() }
            }
            .padding(.top, 4)
            // 只有全是开发服务（含开发工具残留）时才说不影响项目文件；混有 AI 会话、系统后台服务时说得保守些。
            Text(model.candidates.allSatisfy { ["devServer", "orphan"].contains($0.item.category) }
                 ? "结束后不影响项目文件，需要时可重新启动。"
                 : "只结束选中的程序，正在运行的任务可能中断。展开每项可以看影响。")
                .font(.system(size: 11.5)).foregroundColor(Tone.sub).padding(.top, 6)
        }
    }
}

struct ActionRow: View {
    @ObservedObject var model: PanelModel
    let row: Row
    let total: UInt64

    var body: some View {
        let open = model.expanded.contains(row.id)
        VStack(alignment: .leading, spacing: 0) {
            HoverRow(radius: 0, color: Tone.highlight) {
                HStack(spacing: 0) {
                    Button { withAnimation(springy) { model.toggle(row.id) } } label: {
                        HStack(spacing: 6) {
                            Tick(on: model.selected.contains(row.id))
                            RowIcon(art: row.icon, image: model.image(row.icon), size: 29)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                if !row.reason.summary.isEmpty {
                                    Text(row.reason.summary).font(.system(size: 11.5)).foregroundColor(Tone.sub).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 6)
                            Usage(value: row.item.footprintBytes, total: total)
                        }
                        .padding(.leading, 10)
                        .padding(.vertical, 5)
                        .frame(minHeight: 45)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).focusable(false)
                    .disabled(model.loading)
                    .opacity(model.loading ? 0.55 : 1)
                    .accessibilityLabel(row.name)
                    Button { withAnimation(springy) { model.toggleExpanded(row.id) } } label: {
                        Chevron(open: open).frame(width: 25).frame(maxHeight: .infinity).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).focusable(false)
                    .accessibilityLabel(row.name + "的清理影响")
                }
            }
            if open {
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.reason.detail).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    if let plan = model.plan, let folder = Classifier.folder(row.item, plan: plan) {
                        Text("工作文件夹：" + folder).foregroundColor(Tone.muted).lineLimit(1).truncationMode(.middle)
                    }
                }
                .font(.system(size: 11.5)).foregroundColor(Tone.sub)
                .padding(EdgeInsets(top: 4, leading: 12, bottom: 8, trailing: 8))
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .clipped()
    }
}

// MARK: 其他小程序

struct OtherProgramsLink: View {
    @ObservedObject var model: PanelModel
    let plan: Plan

    var body: some View {
        let apps = plan.applications
        let size = Footprint(apps.other)
        Button {
            model.openApp = nil
            model.page = .other
        } label: {
            HoverRow {
                HStack(spacing: 9) {
                    Image(systemName: "square.3.layers.3d")
                        .font(.system(size: 20, weight: .medium)).foregroundColor(Tone.sub)
                        .frame(width: 32, height: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("其他 \(apps.otherCount) 个小程序").fontWeight(.medium)
                        Text("系统服务、菜单栏和后台工具").font(.system(size: 11.5)).foregroundColor(Tone.sub)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    if size.unknown {
                        Text("未知").foregroundColor(Tone.muted)
                    } else {
                        Usage(value: apps.otherBytes, total: plan.memory.totalBytes, lowerBound: size.missing > 0)
                    }
                    Chevron(open: false)
                }
                .padding(.vertical, 6).padding(.horizontal, 5)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain).focusable(false).padding(.horizontal, -5)
    }
}

extension ResidentTool {
    // 名称只用于展示。脚本借用的解释器可能在另一个应用包里，不能把它当作任务来源。
    var panelName: String {
        let parts = label.split(separator: ".").map(String.init)
        let task = (parts.last ?? "后台工具").replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        let origin = parts.count >= 3 ? parts[parts.count - 2] : nil
        let executable = (file.program as NSString).lastPathComponent.lowercased()
        let interpreter = ["node", "nodejs", "bun", "deno", "sh", "bash", "zsh", "ruby", "perl", "env", "osascript"]
            .contains(executable) || executable.hasPrefix("python")
        if interpreter {
            return Self.title(source: scriptProject ?? origin, task: task, command: !task.contains(" "))
        }
        if !name.isEmpty && name != label { return name }
        if let end = file.program.range(of: ".app/") {
            // 应用附带的命令行程序也可以被外部项目单独调用。
            if file.program[end.upperBound...].hasPrefix("Contents/Resources/"), let origin {
                return Self.title(source: origin, task: task)
            }
            let app = (String(file.program[..<end.lowerBound]) as NSString).lastPathComponent
                .replacingOccurrences(of: "_", with: " ")
            return Self.title(source: app, task: task)
        }
        return Self.title(source: Self.projectFolder((file.program as NSString).deletingLastPathComponent), task: task)
    }

    private static func title(source: String?, task: String, command: Bool = false) -> String {
        guard let source, !source.isEmpty else { return task }
        func key(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        if key(source) == key(task) { return source }
        if task.lowercased().hasPrefix(source.lowercased() + " ") { return task }
        return source + (command ? " " : " · ") + task
    }

    // 引擎只保留可执行文件路径。只为解释器补读脚本路径，不运行命令，也不在面板中展示参数。
    private var scriptProject: String? {
        guard let data = try? Data(contentsOf: file.url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["Label"] as? String == label,
              let args = plist["ProgramArguments"] as? [String],
              (plist["Program"] as? String ?? args.first) == file.program else { return nil }
        let directory = plist["WorkingDirectory"] as? String
        if let script = args.dropFirst().first(where: { !$0.hasPrefix("-") }),
           ["js", "mjs", "cjs", "ts", "py", "sh", "zsh", "rb", "pl", "scpt"].contains((script as NSString).pathExtension) {
            let path = script.hasPrefix("/") ? script : directory.map { ($0 as NSString).appendingPathComponent(script) }
            if let path, let project = Self.projectFolder((path as NSString).deletingLastPathComponent) { return project }
        }
        return directory.flatMap(Self.projectFolder)
    }

    private static func projectFolder(_ directory: String) -> String? {
        guard directory.hasPrefix("/") else { return nil }
        let folders = (directory as NSString).pathComponents
        let skip = ["bin", "lib", "dist", "src", "build", "scripts", "script", "sbin", "libexec"]
        guard let dir = folders.last(where: { !skip.contains($0.lowercased()) }),
              !dir.hasPrefix("."), !dir.hasSuffix(".app"),
              !["/", "tmp", "local", "opt", "usr", "Library", "Documents", "Desktop", "Downloads",
                "Application Support", "PrivilegedHelperTools", "Resources", "MacOS", NSUserName()].contains(dir)
        else { return nil }
        return dir
    }
}

struct OtherProgramsPage: View {
    @ObservedObject var model: PanelModel
    let plan: Plan
    @State private var showSystem = false
    @State private var showOthers = false

    var body: some View {
        let apps = plan.applications
        let services = plan.tools.filter { $0.source == .daemon }
        let tools = plan.tools.filter { $0.source != .daemon }
        let system = apps.other.filter { $0.category == .system }
        let others = apps.other.filter { $0.category != .system }
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { model.back() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 15, weight: .medium))
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain).focusable(false).foregroundColor(Tone.link)
                .accessibilityLabel("返回").padding(.leading, -5)
                Text("其他小程序").font(.system(size: 14, weight: .semibold))
                Spacer()
                Text("\(apps.otherCount) 个 · " + Footprint(apps.other).text)
                    .font(.system(size: 12)).foregroundColor(Tone.sub).monospacedDigit()
            }
            .padding(.horizontal, pad).frame(height: 50)
            .overlay(alignment: .bottom) { Tone.line.frame(height: 1) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    SectionHeading(symbol: "macwindow", tint: Tone.link, title: "常驻工具", count: tools.count) {
                        Text("下次是否自动加载").font(.system(size: 12)).foregroundColor(Tone.muted)
                    }
                    if tools.isEmpty {
                        Text("暂无常驻工具").foregroundColor(Tone.sub).padding(.vertical, 8)
                    } else if tools.contains(where: { $0.loadState == .unknown }) {
                        Text("状态未知时，请到系统设置 → 通用 → 登录项与扩展查看。")
                            .font(.system(size: 11.5)).foregroundColor(Tone.sub)
                            .fixedSize(horizontal: false, vertical: true).padding(.bottom, 6)
                    }
                    ForEach(tools) { tool in
                        ResidentToolRow(model: model, tool: tool)
                    }
                    if !system.isEmpty || !services.isEmpty {
                        disclosure("系统必需", symbol: "lock", rows: system, open: $showSystem)
                        if showSystem {
                            ForEach(services) { tool in
                                readOnlyRow(model.toolName(tool), value: "系统服务", reason: tool.loadHint, label: tool.label)
                            }
                            ForEach(system) { app in
                                readOnlyRow(app.name, value: Footprint([app]).text, reason: app.lockReason ?? "系统必需")
                            }
                        }
                    }
                    // 还有未登记为启动项的普通小应用、工作台与未知进程，不把它们归入「系统必需」。
                    if !others.isEmpty {
                        disclosure("其他应用与进程", symbol: "square.grid.2x2", rows: others, open: $showOthers)
                        if showOthers {
                            ForEach(others) { app in
                                ApplicationRow(model: model, app: app, plan: plan)
                            }
                        }
                    }
                }
                .padding(.horizontal, pad).padding(.top, 7).padding(.bottom, 12)
            }
        }
    }

    private func disclosure(_ title: String, symbol: String, rows: [AppSummary], open: Binding<Bool>) -> some View {
        let footprint = Footprint(rows)
        return Button { withAnimation(.easeOut(duration: 0.17)) { open.wrappedValue.toggle() } } label: {
            SectionHeading(symbol: symbol, tint: Tone.sub, title: title, count: footprint.count) {
                Text(footprint.text).font(.system(size: 12)).foregroundColor(Tone.sub).monospacedDigit()
                Chevron(open: open.wrappedValue)
            }
            .padding(.vertical, 5).contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusable(false)
    }

    private func readOnlyRow(_ name: String, value: String, reason: String, label: String? = nil) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name).font(.system(size: 12.5))
                if let label { Text(verbatim: label).foregroundColor(Tone.sub) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
            Spacer()
            Text(value).monospacedDigit().foregroundColor(Tone.sub).fixedSize()
            Image(systemName: "lock").foregroundColor(Tone.muted)
        }
        .font(.system(size: 12)).frame(minHeight: 32)
        .help(reason)
    }
}

struct ResidentToolRow: View {
    @ObservedObject var model: PanelModel
    let tool: ResidentTool

    var body: some View {
        let name = model.toolName(tool)
        let open = model.expanded.contains(tool.id)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button { withAnimation(springy) { model.toggleExpanded(tool.id) } } label: {
                    HoverRow(radius: 6) {
                        HStack(spacing: 6) {
                            Chevron(open: open)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: name).font(.system(size: 12.5, weight: .medium))
                                    .lineLimit(open ? nil : 1).truncationMode(.middle)
                                    .fixedSize(horizontal: false, vertical: true)
                                if model.activity.runningID == tool.id {
                                    HStack(spacing: 5) {
                                        Spinner()
                                        Text(model.activity.changingLoad ? "正在更新…" : "退出中…")
                                    }
                                    .foregroundColor(Tone.link)
                                } else if tool.processCount > 0 {
                                    Text("\(tool.processCount) 个进程").lineLimit(1).foregroundColor(Tone.sub)
                                }
                            }
                            .font(.system(size: 11.5))
                            Spacer(minLength: 0)
                            Text(tool.footprintBytes.map(Format.bytes) ?? "—")
                                .font(.system(size: 12)).foregroundColor(Tone.sub).monospacedDigit().fixedSize()
                        }
                        .frame(minHeight: 26).contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain).focusable(false).help(name)
                Group {
                    if tool.canToggle {
                        Button { model.changeLoad(tool) } label: {
                            Switch(on: tool.loadState == .enabled).frame(width: 42, height: 26)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).focusable(false).disabled(!model.canAct)
                        .accessibilityLabel(name + " 下次是否自动加载")
                        .accessibilityValue(tool.loadState.title)
                    } else {
                        Text(tool.loadState.title).font(.system(size: 11.5)).foregroundColor(Tone.muted)
                    }
                }
                .frame(width: 52)
                .help(tool.loadHint)
                Group {
                    if tool.canQuit {
                        Button {
                            let app = model.plan?.applications.all.first { $0.id == tool.applicationID }
                            model.confirmation = QuitPrompt(tool: tool, name: name, app: app)
                        } label: {
                            HoverRow(radius: 6) {
                                Image(systemName: "power").foregroundColor(Tone.sub)
                                    .frame(width: 24, height: 24).contentShape(Rectangle())
                            }
                        }
                        .buttonStyle(.plain).focusable(false).disabled(!model.canAct)
                        .help("退出 " + name).accessibilityLabel("退出 " + name)
                    } else if tool.target != nil {
                        Image(systemName: "lock").foregroundColor(Tone.muted)
                            .help("此服务不可退出")
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 24, height: 24)
            }
            if open {
                Text(verbatim: tool.label)
                    .font(.system(size: 11.5)).foregroundColor(Tone.sub)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 14).padding(.bottom, 3)
                    .textSelection(.enabled)
                    .transition(.opacity)
            }
        }
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) { Tone.line.frame(height: 1) }
    }
}

struct UpdateRow: View {
    @ObservedObject var updates: UpdateController
    @State private var expandedTag: String?

    var body: some View {
        if case .available(let release) = updates.display {
            let expanded = expandedTag == release.tag
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(springy) { expandedTag = expanded ? nil : release.tag }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.down.circle")
                        Text("新版本 \(release.version)").fontWeight(.semibold).lineLimit(1)
                        Spacer()
                        Chevron(open: expanded)
                    }
                    .foregroundColor(Tone.link)
                    .frame(minHeight: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).focusable(false)
                if expanded {
                    if !release.notes.isEmpty {
                        Text(verbatim: release.notes).font(.system(size: 12)).foregroundColor(Tone.sub)
                            .lineLimit(4).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 12) {
                        Button("跳过此版本") { updates.skip(release) }
                            .buttonStyle(.plain).focusable(false).foregroundColor(Tone.sub)
                        Spacer()
                        PrimaryButton(title: "下载新版", symbol: "arrow.down", small: true) {
                            updates.download(release)
                        }
                    }
                    .disabled(updates.checking)
                }
            }
            .padding(.bottom, 8)
        } else if let message = updates.display.message {
            HStack(spacing: 7) {
                if updates.busy {
                    ProgressView().controlSize(.small)
                } else if case .failed = updates.display {
                    Image(systemName: "exclamationmark.triangle").foregroundColor(Tone.warn)
                } else {
                    Image(systemName: "checkmark.circle").foregroundColor(Tone.good)
                }
                Text(verbatim: message).foregroundColor(Tone.sub)
                Spacer()
                if !updates.busy {
                    Button { updates.restore() } label: {
                        Image(systemName: "xmark").frame(width: 23, height: 23).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).focusable(false).accessibilityLabel("关闭提示")
                }
            }
            .frame(minHeight: 24).padding(.bottom, 8)
        }
    }
}

struct Preferences: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(Tone.line).frame(height: 1).padding(.bottom, 8)
            if let updates = model.host.updateController {
                UpdateRow(updates: updates)
            }
            HStack(spacing: 7) {
                Button { withAnimation(springy) { model.setAuto(!model.auto) } } label: {
                    HStack(spacing: 7) {
                        Switch(on: model.auto)
                        Text("自动清理").font(.system(size: 12.5))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).focusable(false)
                .accessibilityLabel("自动清理")
                .accessibilityValue(model.auto ? "开" : "关")
                Button { withAnimation(springy) { model.showRule.toggle() } } label: {
                    Image(systemName: "info.circle").font(.system(size: 12.5)).foregroundColor(Tone.sub)
                        .frame(width: 23, height: 23).contentShape(Rectangle())
                }
                .buttonStyle(.plain).focusable(false)
                .help("内存持续紧张 60 秒后，只会结束已确认长时间没在用的程序")
                .accessibilityLabel("自动清理规则")
                Spacer()
                Button { model.page = .whitelist } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "shield").font(.system(size: 12)).foregroundColor(Tone.sub)
                        Text("白名单").font(.system(size: 12.5))
                        Text("\(model.whitelist.count)").font(.system(size: 12)).foregroundColor(Tone.muted).monospacedDigit()
                        Image(systemName: "chevron.right").font(.system(size: 10.5, weight: .semibold)).foregroundColor(Tone.muted)
                    }
                    .padding(.vertical, 5).padding(.leading, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).focusable(false).disabled(model.activity.busy)
            }
            if model.showRule {
                Text("内存持续紧张 60 秒后，只会结束已确认长时间没在用的程序。")
                    .font(.system(size: 12)).foregroundColor(Tone.sub).lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(EdgeInsets(top: 8, leading: 1, bottom: 2, trailing: 1))
                    .transition(.opacity)
            }
        }
        .padding(.bottom, -4)
    }
}

// MARK: 清理中 / 结果页

struct ResultsPage: View {
    @ObservedObject var model: PanelModel
    let task: CleaningTask
    let maxHeight: CGFloat

    var body: some View {
        if task.didNotStart { notStarted } else { progress }
    }

    /// 锁冲突等情况：没有逐项结果，不列任何「等待中」的行，给一个回到清单的出口。
    var notStarted: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle").font(.system(size: 22, weight: .regular)).foregroundColor(Tone.warn)
                Text(task.report?.plan.warnings.first ?? "这次未能开始清理，请稍后重试")
                    .font(.system(size: 13, weight: .medium)).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 26)
            .padding(.horizontal, pad)
            PrimaryButton(title: "返回清单") { model.returnToPreview() }
                .padding(.horizontal, pad).padding(.top, 5).padding(.bottom, 15)
        }
    }

    @ViewBuilder var progress: some View {
        let order = task.order
        let done = order.filter { task.outcomes[$0] != nil }.count
        let items = Dictionary((task.plan?.items ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let total = task.plan?.memory.totalBytes ?? model.reading.memory.totalBytes
        let succeeded = order.filter { task.outcomes[$0]?.status == "terminated" }.count
        let warnings = task.report?.plan.warnings ?? []
        VStack(spacing: 0) {
            FitScroll(maxHeight: maxHeight - (task.finished ? 64 : 0)) {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(spacing: 3) {
                        if task.finished {
                            Text("可用内存变化").font(.system(size: 12)).foregroundColor(Tone.sub)
                            Delta(value: task.report?.availableDeltaBytes)
                        } else {
                            HStack {
                                Text(task.automatic ? "正在自动清理" : "正在清理").font(.system(size: 13, weight: .medium))
                                Spacer()
                                if !order.isEmpty { Text("\(done) / \(order.count)").font(.system(size: 13)).monospacedDigit() }
                            }
                            .padding(.bottom, 9)
                            GeometryReader { g in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Tone.soft)
                                    Capsule().fill(Tone.accent)
                                        .frame(width: order.isEmpty ? 0 : g.size.width * CGFloat(done) / CGFloat(order.count))
                                }
                            }
                            .frame(height: 6)
                            .animation(.easeOut(duration: 0.3), value: done)
                            .padding(.vertical, 5)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .overlay(alignment: .bottom) { Rectangle().fill(Tone.line).frame(height: 1) }
                    .padding(.bottom, 9)
                    if task.finished {
                        HStack {
                            Text(task.automatic ? "自动清理结果" : "清理结果").font(.system(size: 13, weight: .semibold))
                            Spacer()
                            Text("成功 \(succeeded) 项" + (order.count > succeeded ? " · 未处理 \(order.count - succeeded) 项" : ""))
                                .font(.system(size: 12)).foregroundColor(Tone.muted).monospacedDigit()
                        }
                        .frame(minHeight: 29).padding(.bottom, 4)
                    }
                    ForEach(warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.system(size: 12)).foregroundColor(Tone.warn).padding(.vertical, 4)
                    }
                    if order.isEmpty && task.plan != nil && warnings.isEmpty {
                        Text("没有符合条件的服务。").font(.system(size: 12)).foregroundColor(Tone.sub).padding(.vertical, 6)
                    }
                    ForEach(order, id: \.self) { id in
                        if let item = items[id], let plan = task.plan {
                            OutcomeRow(model: model, item: item, plan: plan, label: task.labels[id], outcome: task.outcomes[id],
                                       current: task.current == id, total: total)
                        }
                    }
                }
                .padding(.horizontal, pad)
                .padding(.bottom, 10)
            }
            if task.finished {
                PrimaryButton(title: "完成") { model.finish() }
                    .padding(.horizontal, pad).padding(.top, 5).padding(.bottom, 15)
            }
        }
    }
}

struct Delta: View {
    let value: Int64?
    @State private var shown: Double = 0

    var body: some View {
        if let value {
            let gb = (Double(value.magnitude) / Format.gb * 10).rounded() / 10
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(value == 0 || gb == 0 ? "" : value > 0 ? "+" : "−")
                Text(String(format: "%.1f", shown)).contentTransition(.numericText(countsDown: false))
                Text("GB").font(.system(size: 17, weight: .semibold)).padding(.leading, 5)
            }
            .font(.system(size: 33, weight: .semibold)).tracking(-1.3).monospacedDigit()
            .foregroundColor(value > 0 && gb > 0 ? Tone.good : Tone.ink)
            .onAppear { withAnimation(.easeOut(duration: 0.38)) { shown = gb } }
        } else {
            Text("未知").font(.system(size: 24, weight: .semibold))
        }
    }
}

struct OutcomeRow: View {
    @ObservedObject var model: PanelModel
    let item: Item
    let plan: Plan
    let label: (name: String, icon: IconArt)?
    let outcome: Outcome?
    let current: Bool
    let total: UInt64

    var body: some View {
        let status = outcome?.status ?? (current ? "current" : "waiting")
        let (text, symbol, color): (String, String, Color) = {
            switch status {
            case "terminated": return ("已结束", "checkmark.circle", Tone.good)
            case "failed": return ("未完成", "xmark.circle", Tone.red)
            case "skipped": return ("已跳过", "minus.circle", Tone.warn)
            case "current": return ("处理中", "", Tone.link)
            default: return ("等待中", "clock", Tone.muted)
            }
        }()
        let art = label?.icon ?? Classifier.icon(item, plan: plan)
        HStack(spacing: 7) {
            RowIcon(art: art, image: model.image(art))
            VStack(alignment: .leading, spacing: 1) {
                Text(label?.name ?? Classifier.displayName(item, plan: plan)).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Usage(value: item.footprintBytes, total: total, bar: false)
                if let detail = outcome?.detail, detail != text {
                    Text(detail).font(.system(size: 11.5)).foregroundColor(Tone.warn).lineLimit(2)
                }
            }
            Spacer(minLength: 6)
            HStack(spacing: 4) {
                if status == "current" { Spinner() } else { Image(systemName: symbol).font(.system(size: 12, weight: .medium)) }
                Text(text).font(.system(size: 12))
            }
            .foregroundColor(color)
        }
        .padding(.vertical, 7)
        .frame(minHeight: 49)
        .animation(springy, value: status)
    }
}

struct Spinner: View {
    @State private var turning = false
    var body: some View {
        Circle().trim(from: 0, to: 0.72).stroke(style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            .frame(width: 11, height: 11)
            .rotationEffect(.degrees(turning ? 360 : 0))
            .animation(.linear(duration: 1.15).repeatForever(autoreverses: false), value: turning)
            .onAppear { turning = true }
            .padding(1.5)
    }
}

// MARK: 白名单

struct WhitelistPage: View {
    @ObservedObject var model: PanelModel
    let maxHeight: CGFloat
    @FocusState private var focused: Bool

    var body: some View {
        let adding = model.page == .adding
        VStack(spacing: 0) {
            ZStack {
                Text(adding ? "添加到白名单" : "白名单").font(.system(size: 14, weight: .semibold))
                HStack {
                    Button { withAnimation(.easeOut(duration: 0.17)) { model.back() } } label: {
                        Image(systemName: "chevron.left").font(.system(size: 15, weight: .medium))
                            .frame(width: 26, height: 26).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).focusable(false)
                    .accessibilityLabel("返回")
                    .padding(.leading, -5)
                    Spacer()
                }
            }
            .frame(height: 50)
            .padding(.horizontal, pad)
            .overlay(alignment: .bottom) { Rectangle().fill(Tone.line).frame(height: 1) }
            if adding { addingBody } else { listBody }
        }
    }

    var listBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.shield").foregroundColor(Tone.good)
                Text("清理时始终保护这些应用和进程")
            }
            .font(.system(size: 12)).foregroundColor(Tone.sub)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(EdgeInsets(top: 14, leading: pad, bottom: 7, trailing: pad))
            FitScroll(maxHeight: maxHeight - 190) {
                VStack(spacing: 0) {
                    if model.whitelist.isEmpty {
                        Text("白名单为空").font(.system(size: 12)).foregroundColor(Tone.sub).frame(maxWidth: .infinity, minHeight: 80)
                    }
                    ForEach(Array(model.whitelist.enumerated()), id: \.offset) { index, entry in
                        let art = Classifier.entryIcon(entry, running: model.running)
                        HStack(spacing: 7) {
                            RowIcon(art: art, image: model.image(art))
                            Text(entry["name"] ?? "").lineLimit(1).truncationMode(.tail)
                            Spacer()
                            Button { withAnimation(springy) { model.removeFromWhitelist(entry) } } label: {
                                Image(systemName: "minus.circle").font(.system(size: 14)).foregroundColor(Tone.muted)
                                    .frame(width: 26, height: 26).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).focusable(false)
                            .help("移除 " + (entry["name"] ?? ""))
                            .accessibilityLabel("移除 " + (entry["name"] ?? ""))
                        }
                        .frame(minHeight: 46)
                        .overlay(alignment: .top) {
                            if index > 0 { Rectangle().fill(Tone.line).frame(height: 1).padding(.leading, 39).padding(.trailing, 2) }
                        }
                        .transition(.opacity.combined(with: .offset(y: 4)))
                    }
                }
                .padding(.horizontal, pad).padding(.bottom, 6)
            }
            PrimaryButton(title: "添加白名单", symbol: "plus") { model.page = .adding }
                .padding(EdgeInsets(top: 14, leading: pad, bottom: 15, trailing: pad))
        }
    }

    var addingBody: some View {
        let input = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let choices = model.runningChoices()
        let exact = choices.first { Whitelist.sameName(input, $0.name) }
        let invalid = model.invalidQuery(model.query)
        let exists = !invalid && !input.isEmpty && model.inWhitelist(input)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12.5)).foregroundColor(Tone.muted)
                    TextField("查找应用或输入进程名", text: $model.query)
                        .textFieldStyle(.plain).font(.system(size: 13)).focused($focused)
                        .onSubmit { model.submitQuery() }
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(focused ? Tone.highlight : Tone.card))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Tone.line, lineWidth: 1))
                PrimaryButton(title: "添加", enabled: !input.isEmpty && !exists && !invalid, small: true) { model.submitQuery() }
            }
            .padding(EdgeInsets(top: 15, leading: pad, bottom: 12, trailing: pad))
            if invalid {
                Label("至少输入 2 个字，不要带 /", systemImage: "exclamationmark.circle")
                    .font(.system(size: 12)).foregroundColor(Tone.warn)
                    .padding(.horizontal, pad + 6).padding(.bottom, 10)
            }
            if !input.isEmpty && exact == nil && !exists && !invalid {
                Button { model.submitQuery() } label: {
                    HoverRow(radius: 7) {
                        HStack(spacing: 6) {
                            Image(systemName: "command").font(.system(size: 13))
                            Text("添加进程 “\(input)”").lineLimit(1)
                            Spacer()
                            Image(systemName: "plus").font(.system(size: 13))
                        }
                        .foregroundColor(Tone.link).padding(.horizontal, 6).padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain).focusable(false)
                .padding(.horizontal, pad).padding(.bottom, 10)
            }
            if exists {
                Label("已在白名单中", systemImage: "checkmark").font(.system(size: 12)).foregroundColor(Tone.sub)
                    .padding(.horizontal, pad + 6).padding(.bottom, 10)
            }
            FitScroll(maxHeight: maxHeight - 160) {
                VStack(alignment: .leading, spacing: 0) {
                    if !choices.isEmpty {
                        Text("正在运行的应用").font(.system(size: 13, weight: .semibold)).frame(minHeight: 29)
                    }
                    ForEach(choices, id: \.name) { choice in
                        Button { model.addToWhitelist(["name": choice.name, "match": choice.match]) } label: {
                            HoverRow {
                                HStack(spacing: 7) {
                                    RowIcon(art: .image(choice.app.icon ?? NSImage()), image: choice.app.icon)
                                    Text(choice.name).lineLimit(1)
                                    Spacer()
                                    Image(systemName: "plus").font(.system(size: 13)).foregroundColor(Tone.link)
                                }
                                .padding(EdgeInsets(top: 5, leading: 5, bottom: 5, trailing: 8))
                                .frame(minHeight: 46)
                                .contentShape(Rectangle())
                            }
                        }
                        .buttonStyle(.plain).focusable(false)
                        .padding(.horizontal, -5)
                        .accessibilityLabel("添加 " + choice.name)
                    }
                }
                .padding(.horizontal, pad).padding(.bottom, 6)
            }
        }
        .onAppear { DispatchQueue.main.async { focused = true } }
    }

}
