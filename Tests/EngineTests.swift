import AppKit
import ServiceManagement

// 与生产入口分开编译。合成 PID 不对应本机进程，测试不调用清理入口。
@main
enum EngineTests {
    static func proc(_ pid: pid_t, _ path: String, parent: pid_t = 1, uid: uid_t = getuid(),
                     bytes: UInt64 = 1 << 20, start: Int64 = 1, cpu: UInt64 = 1) -> Proc {
        Proc(target: Target(pid: pid, startedAt: start), ppid: parent, uid: uid, path: path,
             tty: false, footprint: bytes, cpu: cpu, disk: DiskUsage(read: 1, written: 1))
    }

    static func isolatedFailure() {
        let broken = proc(2_000_000_000, "/opt/bin/node")
        let other = proc(2_000_000_001, "/opt/bin/python")
        var checks = Checks()
        checks.managed.insert(other.pid)
        let cleaner = Cleaner(inspectSockets: { _, p in p.pid != broken.pid })
        let plan = cleaner.makePlan(Snapshot([broken, other], checks: checks))
        guard plan.warnings.isEmpty else { print("FAIL 单项 socket 失败锁住全局"); exit(1) }
        precondition(plan.items.first { $0.name.contains("node") }?.reasonCodes == ["queryFailed"])
        precondition(plan.items.first { $0.name.contains("python") }?.reasonCodes == ["launchd"])
        print("PASS 单项 socket 失败不影响独立托管服务")
        let ai = proc(broken.pid + 2, "/opt/bin/codex", parent: broken.pid)
        let overlapping = Cleaner(inspectSockets: { _, p in p.pid != ai.pid })
            .makePlan(Snapshot([broken, ai], checks: Checks()))
        precondition(overlapping.items.count == 2 && overlapping.items.allSatisfy {
            $0.reasonCodes == ["queryFailed"] && !$0.defaultSelected && !$0.autoEligible
        })
        let missingTop = Cleaner(readChecks: { Checks() }).plan(footprints: { nil })
        precondition(missingTop.warnings.isEmpty)
        let missingChecks = Cleaner().makePlan(Snapshot([broken], checks: nil))
        precondition(!missingChecks.warnings.isEmpty && missingChecks.selected(.manual).isEmpty)
        print("PASS 重叠树都保留，top 缺失可预览，全局查询失败仍阻断")
        var tracker = IdleTracker()
        let clean = Snapshot([broken, other], checks: Checks(), apps: [], whitelist: [])
        for i in 0..<120 { tracker.sample(clean, now: Double(i * 30), complete: { _ in true }) }
        var partial = clean
        partial.checks?.unverified.insert(broken.pid)
        tracker.sample(partial, now: 3600, complete: { _ in true })
        precondition(tracker.duration(broken) == 0 && tracker.duration(other) == 3600)
        print("PASS 局部失败只清除对应闲置记录，独立候选连续满一小时")
    }

    static func memory() {
        var vm = vm_statistics64()
        vm.free_count = 1
        vm.inactive_count = 2
        vm.wire_count = 3
        vm.compressor_page_count = 4
        vm.total_uncompressed_pages_in_compressor = 19
        for page in [UInt64(4096), 16384] {
            let m = MemoryReading(totalBytes: 16 * page, vm: vm, pageSize: page, swap: 9)
            precondition(m.usedBytes == 13 * page && m.appBytes == 6 * page)
            precondition(m.uncompressedBytes == 19 * page && m.swapUsedBytes == 9)
        }
        let plan = Plan(pressureLevel: 1, items: [], warnings: [], processes: [:])
        for end: Int64? in [120, 100, 70, nil] {
            let report = Report(plan: plan, results: [], before: 100, after: MemoryReading(availableBytes: end))
            precondition(report.availableDeltaBytes == end.map { $0 - 100 })
        }
        let missing = MemoryReading(totalBytes: 100, vm: nil, pageSize: 4096, swap: 0)
        precondition(missing.usedBytes == nil && missing.appBytes == nil && missing.swapUsedBytes == 0)
        precondition(MemoryReading(totalBytes: 10, availableBytes: 8, wired: 3, compressed: 2).appBytes == 0)
        print("PASS 两种页大小、分项与缺失读数，可用内存增/平/减/未知")
    }

    static func application(_ p: Proc, _ id: String, _ policy: NSApplication.ActivationPolicy = .regular,
                            path: String? = nil, info: [String: Any]? = nil) -> RunningApp {
        RunningApp(pid: p.pid, id: id, path: path ?? p.outerBundle!, name: p.name, executable: p.path, policy: policy,
                   readInfo: { _ in info })
    }

    static func applications() {
        let wx = proc(101, "/Applications/WeChat.app/Contents/MacOS/WeChat", bytes: 80 << 20)
        let helper = proc(102, "/Applications/WeChat.app/Contents/X.app/Contents/MacOS/X", parent: 101, bytes: 69 << 20)
        let node = proc(103, "/opt/local/node", parent: 102)
        let chrome = proc(104, "/tmp/com.google.Chrome.code_sign_clone/xyz/Google Chrome.app.bundle/Contents/MacOS/Google Chrome")
        let gui = RunningApp(pid: 104, id: chromeID, path: "/Applications/Google Chrome.app/", name: "Chrome",
                             executable: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", policy: .regular)
        let renderer = proc(105, "/Applications/Google Chrome.app/Contents/Helper")
        let lark = proc(106, "/Applications/Lark.app/Contents/MacOS/Lark")
        let mcp = proc(107, "/opt/McpService.xpc/Contents/MacOS/Service")
        let otherUser = proc(108, wx.path, uid: 65534)
        let vb = proc(109, "/Applications/VibeBoss.app/Contents/MacOS/VibeBoss")
        let managed = proc(110, "/Applications/aTrust.app/Contents/MacOS/aTrust")
        var missing = proc(111, "", bytes: 0)
        missing.hasFootprint = false
        let list = [wx, helper, node, chrome, renderer, lark, mcp, otherUser, vb, managed, missing,
                    proc(112, "/opt/local/node"), proc(113, "/opt/local/node")]
        let snapshot = Snapshot(list, checks: Checks(), apps: [
            application(wx, "com.tencent.xinWeChat"), gui, application(lark, "com.electron.lark"),
            application(vb, "dev.vibeboss"), application(managed, "test.managed")], whitelist: Whitelist.defaults)
        let plan = Cleaner().makePlan(snapshot)
        let all = plan.applications.all
        let targets = all.flatMap(\.targets)
        precondition(targets.count == list.count && Set(targets) == Set(list.map(\.target)))
        precondition(plan.applications.rows.count == 1 && plan.applications.rows[0].targets.count == 3)
        precondition(plan.applications.otherCount == list.count - 3)
        func row(_ p: Proc) -> AppSummary { all.first { $0.targets.contains(p.target) }! }
        precondition(row(wx).isWhitelisted && row(wx).canQuit && row(lark).isWhitelisted && row(lark).canQuit)
        precondition(row(chrome).targets.count == 2 && row(chrome).canQuit)
        precondition([otherUser, vb, managed, mcp, missing].allSatisfy { !row($0).canQuit })
        precondition(row(missing).unknownCount == 1 && row(vb).category == .workspace)
        precondition(row(list[11]).id != row(list[12]).id)
        precondition(plan.selected(.manual).isEmpty && plan.selected(.automatic).isEmpty)
        let launched = proc(114, wx.path, parent: vb.pid)
        let child = Snapshot([launched, vb], checks: Checks(), apps: [application(launched, "com.tencent.xinWeChat")],
                             whitelist: Whitelist.defaults).applicationList().all.first { $0.main == launched.target }
        precondition(child?.isWhitelisted == true && child?.canQuit == false)
        print("PASS 微信、飞书、签名副本、150 MB 临界值、未知与同名进程、保护及清理集合")
    }

    static func sharedRuntimeOwnership() {
        let gpt = proc(2_001_000_001, "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT", bytes: GB)
        let workerPath = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
        let local = proc(2_001_000_002, workerPath, parent: gpt.pid)
        let vb = proc(2_001_000_003, "/Applications/VibeBoss.app/Contents/MacOS/VibeBoss")
        let bridge = proc(2_001_000_004, vb.path, parent: vb.pid)
        let agent = proc(2_001_000_005, workerPath, parent: bridge.pid, bytes: 3 * GB)
        let node = proc(2_001_000_006, "/Applications/ChatGPT.app/Contents/Resources/node", parent: agent.pid)
        let nested = proc(2_001_000_007, workerPath, parent: node.pid)
        let caller = proc(getpid(), "/tmp/preview", parent: nested.pid)
        let terminal = proc(2_001_000_008, "/opt/bin/tmux")
        let independent = proc(2_001_000_009, workerPath, parent: terminal.pid)
        let editor = proc(2_001_000_010, "/Applications/Editor.app/Contents/MacOS/Editor")
        let child = proc(2_001_000_011, workerPath, parent: editor.pid)
        let binary = "/Applications/Studio.app/Contents/MacOS/Studio"
        let fromAgent = proc(2_001_000_012, binary, parent: nested.pid)
        let fromGPT = proc(2_001_000_013, binary, parent: local.pid)
        let fromTerminal = proc(2_001_000_014, binary, parent: independent.pid)
        let claude = proc(2_001_000_015, "/opt/bin/claude")
        let fromClaude = proc(2_001_000_016, binary, parent: claude.pid)
        let directly = proc(2_001_000_017, "/Applications/Another.app/Contents/MacOS/Another", parent: bridge.pid)
        let descendant = proc(2_001_000_018, "/opt/bin/worker", parent: fromGPT.pid)
        let orphan = proc(2_001_000_019, binary, bytes: GB)
        let detached = proc(2_001_000_020, "/Applications/ChatGPT.app/Contents/Resources/browser_crashpad_handler")
        let unknownParent = proc(2_001_000_021, workerPath, parent: 2_001_000_022)
        let reused = proc(2_001_000_022, vb.path, start: 2)
        let unrelated = proc(2_001_000_023, workerPath, parent: 2_001_000_024)
        let otherUser = proc(2_001_000_024, vb.path, uid: 65534)
        let ordinary = proc(2_001_000_026, "/Applications/Notes.app/Contents/MacOS/Notes", parent: agent.pid)
        let native = proc(2_001_000_027, "/Applications/Studio.app/Contents/MacOS/tool", parent: agent.pid)
        let cli = proc(2_001_000_028, "/opt/bin/claude.exe")
        let fromCLI = proc(2_001_000_029, binary, parent: cli.pid)
        let scriptPIDs = Set([fromAgent, fromGPT, fromTerminal, fromClaude, fromCLI, orphan].map(\.pid))
        func detect(_ p: Proc) -> AppHelper? {
            if p.pid == native.pid { return .native }
            if p.pid == directly.pid { return AppHelper.classify("/tools/bridge.mjs", bundle: p.outerBundle!) }
            guard scriptPIDs.contains(p.pid) else { return nil }
            return AppHelper.classify("/Applications/Studio.app/Contents/Resources/app.asar/out/main/mcp/server.js",
                                      bundle: p.outerBundle!)
        }
        let apps = [application(gpt, "com.openai.codex"), application(vb, "com.vibeboss.desktop"),
                    application(editor, "test.editor")]
        let list = [gpt, local, vb, bridge, agent, node, nested, caller, terminal, independent, editor, child,
                    fromAgent, fromGPT, fromTerminal, claude, fromClaude, directly, descendant, orphan, detached,
                    unknownParent, reused, unrelated, otherUser, ordinary, native, cli, fromCLI]
        let cleaner = Cleaner(inspectSockets: { _, p in p.pid != orphan.pid })
        let plan = cleaner.makePlan(Snapshot(list.reversed(), checks: Checks(), apps: apps, whitelist: [], detectHelper: detect))
        let rows = plan.applications.all
        func row(_ p: Proc) -> AppSummary { rows.first { $0.targets.contains(p.target) }! }
        let chat = row(gpt), work = row(vb)
        guard Set(chat.targets) == [gpt.target, local.target, fromGPT.target, descendant.target], chat.canQuit else {
            print("FAIL ChatGPT 混入外部会话或被错误锁定", chat.description)
            exit(1)
        }
        precondition(Set(work.targets) == Set([vb, bridge, agent, node, nested, caller, fromAgent, directly, reused, native].map(\.target)))
        precondition(work.main == vb.target && work.category == .workspace && !work.canQuit)
        precondition(row(child).main == editor.target && row(independent).main == nil)
        precondition(row(fromTerminal).id == row(independent).id && row(fromClaude).id == row(claude).id)
        precondition(row(fromCLI).id == row(cli).id)
        precondition([unknownParent, unrelated, detached].allSatisfy { row($0).main == nil && !row($0).canQuit })
        precondition(!rows.contains { $0.name == "Studio" || $0.name == "Another" })
        precondition(row(ordinary).name == "Notes" && !row(ordinary).canQuit)
        precondition(QuitRequest.application(chat.id).route(chat.id, in: plan).target == gpt.target)
        precondition(QuitRequest.application(work.id).route(work.id, in: plan).target == nil)
        let targets = rows.flatMap(\.targets)
        precondition(targets.count == list.count && Set(targets) == Set(list.map(\.target)))
        precondition(rows.reduce(0) { $0 + $1.footprintBytes } == list.reduce(0) { $0 + $1.footprint })
        print("PASS 同一快照中 ChatGPT、工作台、多层 Codex 与独立会话分账，退出只指向主程序")
        let orphanItem = plan.items.first { $0.targets.contains(orphan.target) }
        precondition(orphanItem?.category == "orphan" && orphanItem?.reasonCodes == ["queryFailed"])
        precondition(orphanItem?.defaultSelected == false && orphanItem?.autoEligible == false)
        precondition(!row(orphan).canQuit && row(orphan).bundlePath == nil)
        let quiet = Cleaner(inspectSockets: { _, _ in true }).makePlan(
            Snapshot([orphan], checks: Checks(), apps: [], whitelist: [], detectHelper: detect))
        precondition(quiet.items.first?.category == "orphan" && quiet.items.first?.reasonCodes == ["noRule"])
        precondition(quiet.selected(.manual).isEmpty && quiet.selected(.automatic).isEmpty)
        let gui = proc(2_001_000_025, binary)
        let opened = Snapshot(list + [gui], checks: Checks(), apps: apps + [application(gui, "test.studio")],
                              whitelist: [], detectHelper: detect).applicationList().all.filter { $0.name == "Studio" }
        precondition(opened.count == 1 && opened[0].targets == [gui.target] && opened[0].canQuit)
        let document = Snapshot([gui], checks: Checks(), apps: [], whitelist: [], detectHelper: { p in
            AppHelper.classify("/Users/test/Documents/example.js", bundle: p.outerBundle!)
        })
        precondition(!document.needsOrphanCheck(gui))
        var managedChecks = Checks()
        managedChecks.managed.insert(orphan.pid)
        let managed = Cleaner().makePlan(Snapshot([orphan], checks: managedChecks, apps: [], whitelist: [], detectHelper: detect))
        precondition(managed.items.first?.reasonCodes == ["launchd"] && managed.selected(.manual).isEmpty)
        let white = Cleaner().makePlan(Snapshot([orphan], checks: Checks(), apps: [],
            whitelist: [["name": "Studio", "match": "/Studio.app/"]], detectHelper: detect))
        precondition(white.items.first?.reasonCodes == ["whitelist"] && white.selected(.automatic).isEmpty)
        let detachedAgent = proc(fromAgent.pid, fromAgent.path)
        let reparented = cleaner.makePlan(Snapshot([detachedAgent], checks: Checks(), apps: [],
                                                  whitelist: [], detectHelper: detect))
        precondition(reparented.items.first?.reasonCodes == ["vibeBoss"] && reparented.selected(.manual).isEmpty)
        precondition(reparented.applications.all.first?.bundlePath == nil)
        print("PASS 两款脚本工具归各自宿主，真实 GUI 独立；孤儿复用连接检查，普通文档不触发清理")
    }

    // 使用真实应用包元数据和合成进程，避免用预先注入的辅助类型代替判定。
    static func nativeHelperOwnership() throws {
        let fm = FileManager.default
        let bundle = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
        let bin = bundle.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: bundle) }
        let info = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundlePackageType": "APPL", "CFBundleIdentifier": "test.studio", "CFBundleExecutable": "Studio"
        ], format: .xml, options: 0)
        try info.write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let mainURL = bin.appendingPathComponent("Studio")
        let toolURL = bin.appendingPathComponent("media-bridge")
        try Data().write(to: mainURL)
        try Data().write(to: toolURL)

        let gui = proc(2_002_000_001, mainURL.path)
        let host = proc(2_002_000_002, "/Applications/Desk.app/Contents/MacOS/Desk")
        let session = proc(2_002_000_003, "/opt/bin/codex", parent: host.pid)
        let tool = proc(2_002_000_004, toolURL.path, parent: session.pid, bytes: GB)
        let direct = proc(2_002_000_005, toolURL.path, parent: host.pid)
        let other = proc(2_002_000_006, "/opt/bin/claude")
        let sibling = proc(2_002_000_007, toolURL.path, parent: other.pid)
        let apps = [application(gui, "test.studio"), application(host, "test.desk")]
        let s = Snapshot([gui, host, session, tool, direct, other, sibling], checks: Checks(), apps: apps, whitelist: [])
        let plan = Cleaner(inspectSockets: { _, _ in true }).makePlan(s)
        func row(_ p: Proc) -> AppSummary { plan.applications.all.first { $0.targets.contains(p.target) }! }
        guard Set(row(host).targets) == Set([host, session, tool, direct].map(\.target)),
              row(sibling).id == row(other).id, row(gui).targets == [gui.target] else {
            print("FAIL 共享原生辅助程序未按实际启动方分别归属")
            exit(1)
        }
        precondition(row(gui).main == gui.target && row(gui).canQuit && row(host).main == host.target)
        precondition(plan.selected(.manual).isEmpty && plan.selected(.automatic).isEmpty)
        let orphan = proc(tool.pid, tool.path)
        let detached = Cleaner().makePlan(Snapshot([orphan], checks: Checks(), apps: [], whitelist: []))
        precondition(detached.selected(.manual).isEmpty && detached.selected(.automatic).isEmpty)
        print("PASS 读取包内主程序声明，原生辅助实例分别归属启动方，主应用独立，未增加清理目标")
    }

    static func quit() {
        let gui = proc(201, "/Applications/WeChat.app/Contents/MacOS/WeChat")
        let service = proc(202, "/System/Library/Services/bird", bytes: GB)
        let workspace = proc(203, "/Applications/VibeBoss.app/Contents/MacOS/VibeBoss")
        let cleaner = Cleaner(inspectSockets: { _, _ in true })
        func preview(_ p: Proc) -> Plan {
            cleaner.makePlan(Snapshot([p, service, workspace], checks: Checks(), apps: [
                application(p, "com.tencent.xinWeChat"), application(workspace, "test.vb")], whitelist: Whitelist.defaults))
        }
        let initial = preview(gui)
        var requests = 0
        func simulate(_ p: Proc, _ fresh: Plan, success: Bool = true) -> Outcome {
            let row = initial.applications.all.first { $0.targets.contains(p.target) }!
            return cleaner.attemptQuit(.application(row.id), id: row.id, preview: initial, refresh: { fresh },
                send: { route, prior in requests += 1; return route.target == prior.target ? .sent : .unverified },
                remaining: { success ? [] : $0 }, signal: { _ in fatalError("普通应用不能补发信号") })
        }
        for p in [service, workspace] {
            let result = simulate(p, initial)
            precondition(result.status == "skipped")
            print("PASS 拒绝 \(p.name) · \(result.detail)")
        }
        precondition(initial.selected(.manual).isEmpty && initial.selected(.automatic).isEmpty)
        for changed in [proc(gui.pid, gui.path, start: 2), proc(gui.pid, gui.path, parent: 42),
                        proc(gui.pid, gui.path, uid: 0), proc(gui.pid, "/X.app/Contents/MacOS/Y")] {
            precondition(simulate(gui, preview(changed)).status == "skipped")
        }
        precondition(requests == 0)
        let busy = preview(proc(gui.pid, gui.path, cpu: 9000))
        precondition(simulate(gui, busy, success: false).status == "failed" && requests == 1)
        precondition(simulate(gui, busy).status == "terminated" && requests == 2)
        print("PASS 只读系统服务、身份变化、点名退出允许活动、超时仅请求一次（模拟）")
    }

    static func manualApplications() {
        let notes = proc(601, "/System/Applications/Notes.app/Contents/MacOS/Notes")
        let finder = proc(602, "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder")
        let login = proc(603, "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow")
        let server = proc(604, "/System/Library/PrivateFrameworks/SkyLight.framework/WindowServer", uid: 88)
        let root = proc(605, "/Applications/Root.app/Contents/MacOS/Root", uid: 0)
        let mission = proc(606, "/System/Applications/Mission Control.app/Contents/MacOS/Mission Control")
        let siri = proc(607, "/System/Applications/Siri.app/Contents/MacOS/Siri")
        let safari = proc(608, "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari")
        let agent = proc(609, "/System/Volumes/Preboot/Cryptexes/App/usr/Agent.app/Contents/MacOS/Agent")
        let pages = proc(610, "/Applications/Pages.app/Contents/MacOS/Pages")
        let managed = proc(611, "/Applications/aTrust.app/Contents/MacOS/aTrust")
        let work = proc(612, "/Applications/VibeBoss.app/Contents/MacOS/VibeBoss")
        let unknown = proc(613, "", start: 0)
        let other = proc(614, "/Applications/Other.app/Contents/MacOS/Other", uid: 65534)
        let accessory = proc(615, "/Applications/Helper.app/Contents/MacOS/Helper")
        let editor = proc(616, "/Applications/Editor.app/Contents/MacOS/Editor")
        let apps = [application(notes, "com.apple.Notes"), application(finder, "com.apple.finder"),
                    application(login, "com.apple.loginwindow"), application(root, "test.root"),
                    application(mission, "com.apple.exposelauncher", .accessory),
                    application(siri, "com.apple.siri.launcher", .prohibited),
                    RunningApp(pid: safari.pid, id: "com.apple.Safari", path: "/Applications/Safari.app/",
                               name: "Safari", executable: "/Applications/Safari.app/Contents/MacOS/Safari", policy: .regular),
                    application(agent, "com.apple.Safari"), application(pages, "com.apple.iWork.Pages"),
                    application(managed, "test.managed"), application(work, "test.work"), application(other, "test.other"),
                    application(accessory, "test.helper", .accessory), application(editor, "test.editor")]
        let list = [notes, finder, login, server, root, mission, siri, safari, agent, pages, managed, work, unknown,
                    other, accessory, editor]
        let s = Snapshot(list, checks: Checks(), apps: apps, whitelist: [])
        let plan = Cleaner().makePlan(s)
        func row(_ p: Proc) -> AppSummary { plan.applications.other.first { $0.targets.contains(p.target) }! }
        for p in [notes, safari, pages, accessory] {
            let app = row(p)
            precondition(app.category == .user && app.canQuit && !app.canRecommend)
            let result = Cleaner().attemptQuit(.application(app.id), id: app.id, preview: plan, refresh: { plan },
                send: { route, prior in
                    precondition(route.target == p.target && route.allows(prior))
                    return .sent
                }, remaining: { $0 }, signal: { _ in fatalError("等待保存或取消退出时不能补发信号") })
            precondition(result.status == "failed" && result.detail.contains("保存"))
        }
        for p in [finder, login, server, root, mission, siri, agent] {
            precondition(!row(p).canQuit && row(p).lockReason == "系统核心进程，不能退出")
        }
        precondition(row(managed).lockReason == "公司管理软件，不能退出")
        precondition(row(other).lockReason == "其他用户的进程，不能退出")
        precondition(!row(work).canQuit && !row(unknown).canQuit && row(unknown).category == .unknown)
        var unverified = s
        unverified.checks?.unverified.insert(notes.pid)
        precondition(unverified.applicationList().all.first { $0.main == notes.target }?.canQuit == false)
        var tracker = GUIIdleTracker()
        var candidates = s.applicationList()
        for i in 0...240 { tracker.sample(s, apps: candidates, now: Double(i * 30), complete: { _ in true }) }
        tracker.recommend(in: &candidates, windows: { [] })
        precondition(candidates.idle.map(\.main) == [editor.target])
        // 同一批进程，去掉新放开的应用登记后，比较自动清理的每一项及其资格。
        let control = Cleaner().makePlan(Snapshot(list, checks: Checks(), apps: apps.filter {
            ![notes, pages, safari].map(\.pid).contains($0.pid)
        }, whitelist: []))
        precondition(!plan.items.isEmpty && plan.items.map(\.id) == control.items.map(\.id))
        precondition(plan.items.map(\.autoEligible) == control.items.map(\.autoEligible))
        precondition(plan.selected(.automatic) == control.selected(.automatic) && plan.selected(.automatic).isEmpty)
        print("PASS 苹果普通应用、Safari 链接、后台与核心保护、取消保存、两小时闲置和自动清理范围")
    }

    static func inputMethods() {
        let path = "/Library/Input Methods/Chatterfly.app/"
        let nested = path + "Contents/ChatterflyTaskManager.app/"
        let id = "com.tencent.inputmethod.chatterfly"
        let info = ["CFBundleIdentifier": id, "CFBundleExecutable": "Chatterfly", "InputMethodConnectionName": "test"]
        let main = proc(701, path + "Contents/MacOS/Chatterfly")
        let service = proc(702, path + "Contents/ChatterflyServices")
        let manager = proc(703, nested + "Contents/MacOS/ChatterflyTaskManager")
        let outer = application(main, id, .prohibited, info: info)
        let task = application(manager, "com.tencent.ChatterflyTaskManager", .accessory, path: nested)
        let daemon = application(service, "", .prohibited, path: service.path + "/")
        let group = [main, service, manager]
        func snapshot(_ apps: [RunningApp], _ processes: [Proc] = group) -> ApplicationList {
            Snapshot(processes, checks: Checks(), apps: apps, whitelist: []).applicationList()
        }
        precondition(snapshot([task, daemon]).all.first?.canQuit == false)
        precondition(snapshot([application(main, id), task]).all.first?.main == main.target)
        let duplicate = proc(704, main.path)
        let repeated = snapshot([outer, task, application(duplicate, id, .prohibited, info: info)], group + [duplicate])
        precondition(repeated.all.count == 1 && !repeated.all[0].canQuit)
        precondition(!application(main, id, .prohibited).owns(main))
        precondition(!application(main, "wrong.id", .prohibited, info: info).owns(main))
        for bad in [proc(705, "/Applications/Chatterfly.app/Contents/MacOS/Chatterfly"),
                    proc(706, path + "Contents/MacOS/Other")] {
            precondition(!application(bad, id, .prohibited, info: info).owns(bad))
        }
        let personal = proc(707, NSHomeDirectory() + path + "Contents/MacOS/Chatterfly")
        precondition(application(personal, id, .prohibited, info: info).owns(personal))
        func plan(_ processes: [Proc], protected: pid_t? = nil, keepAlive: Set<pid_t> = []) -> Plan {
            var checks = Checks()
            let files = ([service, manager] + (keepAlive.contains(main.pid) ? [main] : [])).map { p -> AgentFile in
                let label = "com.tencent." + p.name
                checks.jobPIDs[label] = processes.first { $0.path == p.path }?.pid
                return AgentFile(source: .shared, url: URL(fileURLWithPath: "/Library/LaunchAgents/" + label + ".plist"),
                                 label: label, program: p.path, disabled: false, trusted: true, keepAlive: keepAlive.contains(p.pid))
            }
            var s = Snapshot(processes, checks: checks, apps: [outer, task, daemon], whitelist: [])
            if let protected { s.protected[protected] = "公司管理服务" }
            var result = Cleaner().makePlan(s)
            result.tools = LaunchAgents.tools(files, snapshot: s, apps: result.applications, states: [:]) { _ in .enabled }
            result.applications.addServiceHints(result.tools)
            return result
        }
        let initial = plan(group)
        let app = initial.applications.all[0]
        precondition(app.main == main.target && app.canQuit && !app.canRecommend && app.targets.count == 3)
        precondition(app.inputServices(in: initial.tools).count == 2 && initial.tools.allSatisfy { !$0.canQuit })
        let prompt = QuitPrompt(application: app, tools: initial.tools)
        precondition(prompt.request.needsTools(in: initial))
        var signals = [pid_t]()
        func simulate(_ delivery: QuitDelivery, latest: Plan = initial, mainGone: Bool = false,
                      changed: Proc? = nil) -> Outcome {
            signals.removeAll()
            var first = true
            return Cleaner().attemptQuit(prompt.request, id: app.id, preview: initial, refresh: {
                defer { first = false }
                return first ? initial : latest
            }, send: { route, _ in
                precondition(route.target == main.target)
                return delivery
            }, remaining: { signals.isEmpty && !mainGone ? $0 : [] },
               read: { changed?.pid == $0 ? changed : latest.processes[$0] },
               signal: { signals.append($0); return true })
        }
        let result = simulate(.sent)
        precondition(result.status == "terminated" && signals == group.map(\.pid))
        precondition(simulate(.refused).status == "terminated" && signals == group.map(\.pid))
        precondition(simulate(.unverified).status == "skipped" && signals.isEmpty)
        precondition(simulate(.sent, changed: proc(main.pid, main.path, start: 2)).status == "skipped" && signals.isEmpty)
        _ = simulate(.sent, latest: plan(group, protected: manager.pid))
        precondition(signals == [main.pid, service.pid])
        _ = simulate(.sent, changed: proc(service.pid, service.path, start: 2))
        precondition(signals == [main.pid, manager.pid])
        let restarted = proc(708, manager.path, start: 2)
        let after = plan([service, restarted])
        _ = simulate(.sent, latest: after, mainGone: true)
        precondition(signals == [service.pid])
        let message = prompt.result([result], delta: nil, refreshed: after)
        precondition(message.contains("后台服务又启动了") && message.contains("关闭下次自动加载"))
        precondition(prompt.result([result], delta: nil, refreshed: plan([manager])).contains("仍有后台服务"))
        let custom = Outcome(id: app.id, status: "terminated", detail: "主程序已退出")
        precondition(prompt.result([custom], delta: nil, refreshed: plan([])).contains(custom.detail))
        print("PASS 输入法外层身份、三进程退出、核验失败、跳过受保护与新实例、后台重启回执")

        var stops = [pid_t]()
        func mixed(_ keepAlive: Set<pid_t>, delivery: QuitDelivery) -> Outcome {
            let preview = plan(group, keepAlive: keepAlive)
            let row = preview.applications.all[0]
            precondition(row.quitEffect.contains("切换输入法") && row.quitEffect.contains("自动重启"))
            signals.removeAll()
            stops.removeAll()
            return Cleaner().attemptQuit(.application(row.id), id: row.id, preview: preview, refresh: { preview },
                send: { route, p in
                    if case .bootout = route { stops.append(p.pid); return delivery }
                    precondition(p.pid == main.pid)
                    return .sent
                }, remaining: { _ in [] }, read: { preview.processes[$0] },
                signal: { signals.append($0); return true })
        }
        precondition(mixed([service.pid], delivery: .stopped).status == "terminated")
        precondition(stops == [service.pid] && signals == [manager.pid])
        precondition(mixed([service.pid], delivery: .stopFailed("失败")).status == "failed")
        precondition(stops == [service.pid] && signals == [manager.pid])
        precondition(mixed([main.pid, service.pid], delivery: .stopped).status == "terminated")
        precondition(stops == [main.pid, service.pid] && signals == [manager.pid])
        precondition(mixed([main.pid], delivery: .stopFailed("失败")).status == "failed")
        precondition(stops == [main.pid] && signals.isEmpty)
        print("PASS 输入法主程序与专属服务混合退出，卸下失败不向同一服务补发信号")
    }

    static func idle() {
        let gui = proc(401, "/Applications/Editor.app/Contents/MacOS/Editor")
        let helper = proc(402, "/opt/bin/helper", parent: gui.pid)
        let id = "test.editor"
        func snapshot(_ members: [Proc], white: Bool = false) -> Snapshot {
            Snapshot(members, checks: Checks(), apps: [application(gui, id)],
                     whitelist: white ? [["name": "Editor", "match": id]] : [])
        }
        let s = snapshot([gui, helper])
        var tracker = GUIIdleTracker()
        let base = s.applicationList()
        func sample(_ snapshot: Snapshot, at now: TimeInterval) {
            tracker.sample(snapshot, apps: snapshot.applicationList(), now: now, complete: { _ in true })
        }
        func list(_ owners: Set<pid_t>?) -> ApplicationList {
            var result = base
            tracker.recommend(in: &result, windows: { owners })
            return result
        }
        for i in 0..<240 { sample(s, at: Double(i) * 30) }
        precondition(list([]).idle.isEmpty)
        sample(s, at: 7200)
        let recommended = list([])
        precondition(recommended.idle.count == 1 && recommended.otherCount == 0)
        precondition(list([helper.pid]).idle.isEmpty && list(nil).idle.isEmpty)
        var preview = Cleaner().makePlan(s)
        preview.applications = recommended
        let app = recommended.idle[0]
        let request = QuitRequest.idle([app.id])
        precondition(request.route(app.id, in: preview).target == gui.target)
        precondition(preview.selected(.automatic).isEmpty && preview.selected(.manual).isEmpty)
        let changed = proc(helper.pid, helper.path, parent: gui.pid, cpu: 2)
        precondition(!tracker.stillQuiet(app, in: preview, read: { $0 == gui.pid ? gui : changed }, complete: { _ in true }))
        let saved = tracker
        var writing = helper
        writing.disk = DiskUsage(read: 1, written: 2)
        for (next, time) in [(snapshot([gui, changed]), 7230.0), (snapshot([gui, writing]), 7230),
                             (snapshot([gui]), 7230), (snapshot([gui, helper], white: true), 7230), (s, 7250)] {
            tracker = saved
            sample(next, at: time)
            precondition(list([]).idle.isEmpty)
        }
        let skipped = Cleaner().attemptQuit(request, id: app.id, preview: preview, refresh: { Cleaner().makePlan(s) },
            send: { _,_ in fatalError("已恢复活动仍被请求退出") }, remaining: { _ in [] },
            signal: { _ in fatalError("闲置退出不能补发信号") })
        precondition(skipped.status == "skipped")
        print("PASS 模拟两小时、窗口与缺失、CPU/磁盘变化、子树变化、漏采、白名单、批量重查")
    }

    static func tools() {
        let label = "io.github.maccleaner.test.mock"
        func disabled(_ value: String) -> String { "disabled services = {\n \"\(label)\" => \(value)\n}\n" }
        precondition(LaunchAgents.overrides(disabled("enabled"))?[label] == true)
        precondition(LaunchAgents.overrides(disabled("true"))?[label] == false)
        precondition(LaunchAgents.overrides(disabled("invalid")) == nil && LaunchAgents.overrides("truncated") == nil)
        let task = proc(501, "/opt/tools/menubar")
        let listing = "PID\tStatus\tLabel\n501\t0\t\(label)\n-\t0\tanother\n"
        let checks = Checks.read(rechecking: true) { _, _ in listing }!
        precondition(checks.jobPIDs[label] == task.pid && checks.loadedLabels.contains("another"))
        let snapshot = Snapshot([task], checks: checks, apps: [], whitelist: [])
        let file = AgentFile(source: .personal, url: URL(fileURLWithPath: "/tmp/\(label).plist"),
                             label: label, program: task.path, disabled: false, trusted: true)
        func tool(_ files: [AgentFile], _ states: [String: Bool]? = [:], approved: Bool = true) -> ResidentTool {
            LaunchAgents.tools(files, snapshot: snapshot, apps: snapshot.applicationList(), states: states) { _ in
                approved ? .enabled : .requiresApproval
            }[0]
        }
        let active = tool([file])
        precondition(active.canToggle && active.canQuit && active.footprintBytes == task.footprint)
        precondition(!tool([file], nil).canToggle && !tool([file], approved: false).canToggle)
        precondition(!tool([file, file]).canToggle && !tool([file, file]).canQuit)
        let daemon = AgentFile(source: .daemon, url: file.url, label: label, program: task.path, disabled: false, trusted: true)
        precondition(!tool([daemon]).canQuit && !tool([daemon]).canToggle)
        var plan = Cleaner().makePlan(snapshot)
        plan.tools = [active]
        let request = QuitRequest.tool(active.id)
        var sent = 0
        let result = Cleaner().attemptQuit(request, id: active.id, preview: plan, refresh: { plan }, send: { route, _ in
            sent += 1
            return route == .agent(task.target, label) ? .sent : .unverified
        }, remaining: { $0 }, signal: { _ in fatalError("不能重复通知常驻工具") })
        precondition(sent == 1 && result.status == "failed")
        let blocked = LaunchAgents.change(false, tool: active, current: tool([file], [label: false])) { _, _ in
            fatalError("过期的设置不应触发写入")
        }
        precondition(blocked.status == "skipped")
        for value in ["enabled", "disabled"] {
            let response = LaunchAgents.change(false, tool: active, current: active) { _, args in
                args.first == "disable" ? "" : disabled(value)
            }
            precondition(response.status == (value == "disabled" ? "updated" : "failed"))
        }
        print("PASS 托管关联、标签冲突、授权未知、系统服务、状态漂移、回读不符、单次通知（模拟）")
    }

    static func bootout() {
        for value: Any in [true, ["SuccessfulExit": false], ["SuccessfulExit": true], ["Crashed": false],
                           ["Crashed": true, "SuccessfulExit": false], ["AfterInitialDemand": true, "SuccessfulExit": false]] {
            precondition(AgentFile.restartsOnExit(value))
        }
        for value: Any? in [nil, false, [:], ["Crashed": true], ["AfterInitialDemand": true], ["PathState": ["/tmp": true]],
                            ["OtherJobEnabled": ["other": true]], ["NetworkState": false], ["SuccessfulExit": 0], 1, "true"] {
            precondition(!AgentFile.restartsOnExit(value))
        }
        let label = "org.example.driver"
        let driver = proc(801, "/Library/Example/Driver.app/Contents/MacOS/Driver")
        let url = URL(fileURLWithPath: "/Library/LaunchAgents/org.example.options.plist")
        func parse(_ name: String = label, source: AgentFile.Source = .shared, owner: uid_t = 0, mode: UInt32 = 0o755,
                   program: String = driver.path, argument: String = "--agent", disabled: Bool = false) -> AgentFile? {
            let data = try! PropertyListSerialization.data(fromPropertyList: [
                "Label": name, "ProgramArguments": [program, argument], "KeepAlive": ["SuccessfulExit": false],
                "Disabled": disabled
            ], format: .xml, options: 0)
            return AgentFile.parse(data, url: url, source: source, owner: owner, mode: mode)
        }
        let file = parse()!
        precondition(file.trusted && file.keepAlive && parse("com.apple.test") == nil)
        precondition(!parse(source: .personal, owner: getuid())!.trusted)
        precondition(!parse(owner: getuid())!.trusted && !parse(mode: 0o775)!.trusted)
        print("PASS KeepAlive 条件、共享文件名与标签不同、个人文件名、所有者与写入权限")

        func plan(_ files: [AgentFile] = [file], process: Proc = driver, policy: NSApplication.ActivationPolicy? = .accessory,
                  loaded: Bool = true, states: [String: Bool] = [:], otherJob: Bool = false) -> Plan {
            var checks = Checks()
            if loaded {
                checks.jobPIDs[files[0].label] = process.pid
                checks.loadedLabels.insert(files[0].label)
                checks.managed.insert(process.pid)
                if otherJob { checks.jobPIDs["another"] = process.pid }
            }
            let apps = policy.map { [application(process, label, $0)] } ?? []
            let s = Snapshot(loaded ? [process] : [], checks: checks, apps: loaded ? apps : [], whitelist: [])
            var p = Cleaner().makePlan(s)
            p.tools = LaunchAgents.tools(files, snapshot: s, apps: p.applications, states: states) { _ in .enabled }
            p.applications.addServiceHints(p.tools)
            return p
        }
        let preview = plan(), app = preview.applications.all[0], tool = preview.tools[0]
        let fromApp = QuitRequest.application(app.id), fromTool = QuitRequest.tool(tool.id)
        precondition(app.canQuit && tool.canToggle && tool.canQuit && !app.canRecommend)
        precondition(app.quitEffect.contains("自动重启") && tool.quitEffect == app.quitEffect)
        precondition(fromApp.needsTools(in: preview) && fromTool.needsTools(in: preview))
        precondition(preview.selected(.automatic).isEmpty && preview.applications.idle.isEmpty)
        let unloaded = plan(loaded: false)
        let toggle = unloaded.tools[0]
        precondition(toggle.canToggle && toggle.loadState == .enabled && !toggle.canQuit)
        precondition(plan([parse(disabled: true)!], loaded: false).tools[0].loadState == .disabled)
        precondition(plan([parse(disabled: true)!], loaded: false, states: [label: true]).tools[0].loadState == .enabled)
        let target = LaunchAgents.domain + "/" + label
        let change = LaunchAgents.change(false, tool: toggle, current: toggle) { _, args in
            if args == ["disable", target] { return "" }
            precondition(args == ["print-disabled", LaunchAgents.domain])
            return "disabled services = {\n \"\(label)\" => disabled\n}\n"
        }
        precondition(change.status == "updated")
        print("PASS 服务卸下后仍可切换，显式覆盖优先于配置默认值")

        let job = "\(target) = {\n\tpath = \(url.path)\n\ttype = LaunchAgent\n\tdomain = \(LaunchAgents.domain) [100003]\n\tpid = 801\n}\n"
        let list = "PID\tStatus\tLabel\n-\t0\tanother\n"
        var commands = [[String]]()
        func simulate(_ request: QuitRequest = fromApp, fresh: Plan = preview, info: String = job, live: Proc = driver,
                      accepted: Bool = true, exited: Bool = true, after: String? = list) -> Outcome {
            commands.removeAll()
            return Cleaner().attemptQuit(request, id: request.ids[0], preview: preview, refresh: { fresh },
                send: { route, prior in
                    guard case .bootout = route else { fatalError("不能退回普通退出") }
                    return route.send(prior, run: { cmd, args in
                        precondition(cmd == "/bin/launchctl")
                        commands.append(args)
                        switch args {
                        case ["print", target]: return info
                        case ["bootout", target]: return accepted ? "" : nil
                        case ["list"]: return after
                        default: fatalError("错误的服务命令")
                        }
                    }, read: { _ in live }, remaining: { exited ? [] : $0 })
                }, remaining: { _ in fatalError("不能重复等待") }, signal: { _ in fatalError("不能补发信号") })
        }
        for request in [fromApp, fromTool] {
            let result = simulate(request)
            precondition(result.status == "terminated" && result.detail.contains("未修改下次自动加载"))
            precondition(commands == [["print", target], ["bootout", target], ["list"]])
        }
        let standalone = proc(802, "/opt/example/service")
        let standaloneFile = parse(program: standalone.path)!
        let independent = plan([standaloneFile], process: standalone, policy: nil)
        precondition(fromTool.route(tool.id, in: independent) == .bootout(standalone.target, standaloneFile))
        print("PASS 后台应用和常驻工具双入口、独立工具、命令目标与卸下回读（模拟）")

        for unsafe in [plan([file, file]), plan(otherJob: true), plan([parse(source: .daemon)!]),
                       plan([parse("io.github.maccleaner")!]), plan([parse("test.vibeboss")!]),
                       plan([parse("test.airwatch")!]), plan([parse(program: "/opt/other")!]),
                       plan(process: proc(driver.pid, driver.path, uid: 0))] {
            precondition(unsafe.tools.allSatisfy { !$0.canQuit && !$0.canToggle })
            precondition(simulate(fresh: unsafe).status == "skipped" && commands.isEmpty)
        }
        for changed in [plan([parse(argument: "--different")!]), plan(process: proc(driver.pid, driver.path, start: 2)),
                        plan(process: proc(803, driver.path)), plan(policy: .regular), unloaded] {
            precondition(simulate(fresh: changed).status == "skipped" && commands.isEmpty)
        }
        for invalid in ["", job.replacingOccurrences(of: "\tpid = 801", with: "\tpid = 802\n\t\tpid = 801"),
                        job.replacingOccurrences(of: url.path, with: "/tmp/other.plist"),
                        job.replacingOccurrences(of: "domain = gui/", with: "domain = user/")] {
            precondition(simulate(info: invalid).status == "skipped" && commands == [["print", target]])
        }
        precondition(simulate(live: proc(801, driver.path, start: 2)).status == "skipped" && commands.count == 1)
        print("PASS 标签冲突、保护对象、PID 复用、配置与服务域变化均不卸下")
        precondition(simulate(accepted: false).status == "failed" && commands.count == 2)
        precondition(simulate(exited: false).status == "failed")
        precondition(simulate(after: nil).status == "failed")
        precondition(simulate(after: list + "-\t0\t\(label)\n").status == "failed")
        precondition(simulate(after: list + "804\t0\t\(label)\n").detail.contains("又启动") && commands.count == 3)
        print("PASS 拒绝、仍运行、回读失败、仍加载和新实例均不误报成功，不追杀")
        var regular = plan(policy: .regular)
        var row = regular.applications.all[0]
        let normal = QuitRoute.application(driver.target, row.registration!)
        precondition(fromApp.route(app.id, in: regular) == normal && fromTool.route(tool.id, in: regular) == normal)
        row.idleSeconds = GUIIdleTracker.minimum
        regular.applications = ApplicationList(idle: [row])
        let idle = QuitRequest.idle([row.id])
        precondition(!idle.needsTools(in: regular) && idle.route(row.id, in: regular) == normal)
        precondition(regular.selected(.automatic).isEmpty)
        print("PASS 前台应用、单个闲置退出、自动清理均不卸下服务")
    }

    // 仅显式运行。自行生成唯一 label，不接受外部指定的服务，不启动测试进程。
    static func realAgent() throws {
        let label = "io.github.maccleaner.test." + UUID().uuidString.lowercased()
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
        let data = try PropertyListSerialization.data(fromPropertyList: [
            "Label": label, "ProgramArguments": [Bundle.main.executablePath!, "--noop"], "RunAtLoad": false
        ], format: .xml, options: 0)
        let domain = LaunchAgents.domain
        let target = domain + "/" + label
        func launch(_ args: [String]) -> String? { shell("/bin/launchctl", args) }
        func overrideLine() -> String? {
            launch(["print-disabled", domain])?.components(separatedBy: "\n").first { $0.contains("\"\(label)\"") }
        }
        guard overrideLine() == nil else { throw TestFailure.collision }
        try data.write(to: url, options: .withoutOverwriting)
        var loaded = false
        var needsEnable = false
        defer {
            if needsEnable { _ = launch(["enable", target]) }
            if loaded { _ = launch(["bootout", target]) }
            try? FileManager.default.removeItem(at: url)
            let gone = !FileManager.default.fileExists(atPath: url.path) && launch(["list", label]) == nil
            print("测试项清理", gone ? "PASS" : "FAIL", label)
            if !gone { exit(1) }
        }
        guard launch(["bootstrap", domain, url.path]) != nil else { throw TestFailure.bootstrap }
        loaded = true
        // 后台项目登记可能晚于 bootstrap 完成。只等待测试项，未获授权保持只读。
        for _ in 0..<25 {
            if SMAppService.statusForLegacyPlist(at: url) == .enabled { break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        let cleaner = Cleaner()
        for enabled in [false, true] {
            guard let item = cleaner.plan(rechecking: true, includeTools: true).tools.first(where: { $0.label == label }),
                  item.file.url == url, item.file.source == .personal, item.target == nil else { throw TestFailure.lookup }
            print("测试项", item.description, item.loadHint, "可信", item.file.trusted,
                  "授权", SMAppService.statusForLegacyPlist(at: url).rawValue,
                  "已加载", Checks.read(rechecking: true)?.loadedLabels.contains(label) == true)
            guard item.canToggle else { throw TestFailure.permission }
            needsEnable = true
            let result = cleaner.setAutoLoad(enabled, tool: item)
            print(result.status, result.detail, overrideLine() ?? "无覆盖项")
            guard result.status == "updated" else { throw TestFailure.update }
            needsEnable = !enabled
        }
    }

    enum TestFailure: Error { case collision, bootstrap, lookup, permission, update }

    static func menuLock() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let executable = dir.appendingPathComponent("MacCleaner").path
        func acquire() -> MenuInstance? { MenuInstance.acquire(executable: executable, directory: dir) }
        withExtendedLifetime(acquire()!) { _ in
            precondition(acquire() == nil)
            precondition(MenuInstance.acquire(executable: executable + "-dev", directory: dir) != nil)
        }
        precondition(acquire() != nil)
        print("PASS 同路径菜单实例互斥，不同路径独立，退出后可重开")
    }

    static func main() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--noop"]) { return }
        if CommandLine.arguments.dropFirst().elementsEqual(["--test-agent"]) {
            do { try realAgent() } catch { print("FAIL", error); exit(1) }
            return
        }
        isolatedFailure()
        do { try menuLock() } catch { print("FAIL 菜单实例锁", error); exit(1) }
        memory()
        applications()
        do { try nativeHelperOwnership() } catch { print("FAIL 临时应用包", error); exit(1) }
        sharedRuntimeOwnership()
        quit()
        manualApplications()
        inputMethods()
        idle()
        tools()
        bootout()
        print("只读窗口检查 · 可见窗口所属进程数", visibleWindowOwners()?.count as Any)
    }
}
