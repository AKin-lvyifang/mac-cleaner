import AppKit

// 单元测试的所有请求都由内存响应接管，不依赖外网。
final class UpdateFixture: URLProtocol {
    static var tag = "v1.5.0"
    static var code = 200
    static var requests = 0
    static var languages = [String: String]()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.requests += 1
        Self.languages[request.url!.path] = request.value(forHTTPHeaderField: "Accept-Language") ?? "(missing)"
        precondition(request.value(forHTTPHeaderField: "User-Agent") == "MacCleaner/1.4.0")
        precondition(request.value(forHTTPHeaderField: "Cookie") == nil && request.value(forHTTPHeaderField: "Authorization") == nil)
        if Self.code == 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.code, httpVersion: nil,
                                       headerFields: ["Retry-After": "120"])!
        let data = Data("{\"tag_name\":\"\(Self.tag)\",\"draft\":false,\"prerelease\":false,\"assets\":[]}".utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main
enum UpdateTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let client = UpdateClient(current: "1.4.0")

    static func reply(_ tag: String, code: Int = 200, headers: [String: String] = [:],
                      prerelease: Bool = false) throws -> UpdateRelease? {
        let response = HTTPURLResponse(url: client.api, statusCode: code, httpVersion: nil, headerFields: headers)!
        let data = try JSONSerialization.data(withJSONObject: [
            "tag_name": tag, "draft": false, "prerelease": prerelease, "body": String(repeating: "好", count: 600),
            "assets": [] as [Any]
        ])
        return try client.decode(data, response, now: now)
    }

    static func versions() throws {
        for old in ["v1.3.0", "1.4.0", "1.0.999", "v0.10.0"] {
            let result = try reply(old)
            precondition(result == nil)
        }
        for tag in ["v1.4.1", "1.10.0", "2.0.0"] {
            let r = try reply(tag)
            precondition(r?.tag == tag && r!.notes.count <= 300)
        }
        precondition(ReleaseVersion("1.10.0")! > ReleaseVersion("1.9.0")!)
        for bad in ["v", "vv1.5.0", "1.5", "1.5.0.1", "01.5.0", "1..5", " 1.5.0", "v1.5.0-beta", "2.0.0+1", "2.0.-1", "2.0.０"] {
            do { _ = try reply(bad); fatalError(bad) } catch UpdateIssue.invalid {}
        }
        do { _ = try reply("1.6.0", prerelease: true); fatalError() } catch UpdateIssue.invalid {}
        print("PASS 三段数字、v 前缀、非法标签、预发布、相同版本和防降级")
    }

    static func limits() throws {
        for (code, headers, wait) in [
            (403, ["X-RateLimit-Reset": "1800000720"], 720),
            (429, ["Retry-After": "90"], 90),
            (403, ["Retry-After": "Fri, 15 Jan 2027 08:05:00 GMT"], 300),
            (429, [:], 60)
        ] {
            do { _ = try reply("v1.5.0", code: code, headers: headers); fatalError() }
            catch UpdateIssue.limited(let until) { precondition(until == now.addingTimeInterval(Double(wait))) }
        }
        print("PASS 403/429、重试秒数、HTTP 日期、重置时间及无响应头退避")
    }

    @MainActor static func scheduling() async {
        let suite = "io.github.maccleaner.test.updates." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateFixture.self]
        let net = UpdateClient(current: "1.4.0", configuration: config)
        let start = Date(), t = start.addingTimeInterval(60)
        let first = UpdateController(client: net, defaults: defaults, started: start)
        precondition(first.check(manual: false, now: start.addingTimeInterval(59)) == nil)
        let check = first.check(manual: false, now: t)
        precondition(first.check(manual: false, now: t) == nil)
        await check?.value
        guard case .available(let release) = first.display else { fatalError("没有新版提示") }
        precondition(release.version == "1.5.0" && UpdateFixture.requests == 1)
        let again = UpdateController(client: net, defaults: defaults, started: t)
        precondition(again.display == first.display && !again.isDue(t.addingTimeInterval(86399)))
        UpdateFixture.code = 0
        await again.check(manual: false, now: t.addingTimeInterval(86400))?.value
        precondition(again.display == first.display && UpdateFixture.requests == 2)
        await again.check(manual: true)?.value
        guard case .failed = again.display else { fatalError("主动检查不能误报已是最新") }
        again.restore()
        precondition(again.display == first.display)
        UpdateFixture.code = 200
        UpdateFixture.tag = "v1.3.0"
        let manual = again.check(manual: true, now: t)
        again.restore() // 用户在回包前关闭了面板。
        await manual?.value
        precondition(again.display == .latest)
        UpdateFixture.code = 0
        let automatic = again.check(manual: false, now: t.addingTimeInterval(86400))
        precondition(automatic != nil && again.display == .hidden)
        await automatic?.value
        guard again.display == .hidden else { print("FAIL 自动检查断网后仍显示已是最新"); exit(1) }
        print("PASS 关闭面板后收到主动检查成功，次日自动检查断网不沿用已是最新")
        UpdateFixture.code = 200
        await again.check(manual: false, now: t.addingTimeInterval(2 * 86400))?.value
        precondition(again.display == .hidden)
        UpdateFixture.code = 429
        await again.check(manual: true)?.value
        let limited = UpdateController(client: net, defaults: defaults)
        precondition(limited.check(manual: true) == nil)
        guard case .failed = limited.display else { fatalError("限流应提示") }
        print("PASS 启动一分钟、跨重启限频、唤醒去重、自动失败保留、手动反馈、限流持久化")
    }

    @MainActor static func skipping() async {
        let suite = "io.github.maccleaner.test.updates." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateFixture.self]
        let net = UpdateClient(current: "1.4.0", configuration: config)
        UpdateFixture.code = 200
        UpdateFixture.tag = "v1.5.0"
        let first = UpdateController(client: net, defaults: defaults)
        await first.check(manual: true)?.value
        guard case .available(let release) = first.display else { fatalError() }
        first.skip(release)
        let again = UpdateController(client: net, defaults: defaults)
        precondition(first.display == .hidden && again.display == .hidden)
        await again.check(manual: true)?.value
        precondition(again.display == .available(release))
        again.restore()
        precondition(again.display == .hidden)
        await again.check(manual: true)?.value
        precondition(again.display == .available(release))
        UpdateFixture.code = 0
        await again.check(manual: false, now: Date().addingTimeInterval(86401))?.value
        precondition(again.display == .hidden)
        UpdateFixture.code = 200
        UpdateFixture.tag = "v1.5.1"
        await again.check(manual: false, now: Date().addingTimeInterval(2 * 86401))?.value
        guard case .available(let newer) = again.display else { fatalError() }
        precondition(newer.version == "1.5.1")
        print("PASS 跳过版本跨重启生效，主动可找回，更高版本恢复自动提示")
    }

    static func requestLanguages() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateFixture.self]
        let net = UpdateClient(current: "1.4.0", configuration: config)
        let release = UpdateRelease(tag: "v1.5.0", notes: "", digest: "sha256:" + String(repeating: "0", count: 64))
        UpdateFixture.languages.removeAll()
        UpdateFixture.code = 0 // 拦截两个实际构造的请求，不下载或打开文件。
        do { _ = try await net.check(); fatalError() } catch URLError.notConnectedToInternet {}
        do { _ = try await net.download(release, to: FileManager.default.temporaryDirectory); fatalError() }
        catch URLError.notConnectedToInternet {}
        let sent = UpdateFixture.languages
        guard sent[net.api.path] == "*", sent[net.downloadURL(release).path] == "*" else {
            print("FAIL 检查或下载未固定语言偏好", sent)
            exit(1)
        }
        print("PASS 更新检查与安装包下载均使用固定 Accept-Language")
    }

    @MainActor static func integrity() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("fixture")
        try Data("abc".utf8).write(to: file)
        let good = "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        try UpdateClient.verify(file, digest: good)
        try Data("abc!".utf8).write(to: file)
        do { try UpdateClient.verify(file, digest: good); fatalError() } catch UpdateIssue.integrity {}

        let suite = "io.github.maccleaner.test.updates." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateFixture.self]
        let net = UpdateClient(current: "1.4.0", configuration: config)
        var opened = [URL]()
        let ui = UpdateController(client: net, defaults: defaults, directory: dir, open: { opened.append($0); return true })
        UpdateFixture.tag = "v1.5.0"
        UpdateFixture.code = 200
        await ui.check(manual: true)?.value
        guard case .available(let release) = ui.display else { fatalError() }
        let before = UpdateFixture.requests
        await ui.download(release)?.value
        precondition(opened == [net.page(release)] && !opened[0].isFileURL && UpdateFixture.requests == before)
        for value in ["md5:abc", "sha256:x", "sha256:" + String(repeating: "g", count: 64)] {
            let invalid = UpdateRelease(tag: "v1.5.0", notes: "", digest: value)
            do { _ = try await net.download(invalid, to: dir); fatalError() } catch UpdateIssue.integrity {}
        }
        let badAsset = ["tag_name": "v1.5.0", "body": "x", "draft": false, "prerelease": false,
                        "assets": [["name": release.filename, "digest": good, "state": "uploaded",
                                    "browser_download_url": "https://example.org/unexpected.dmg"]]] as [String: Any]
        let bad = try net.decode(JSONSerialization.data(withJSONObject: badAsset),
            HTTPURLResponse(url: net.api, statusCode: 200, httpVersion: nil, headerFields: nil)!, now: now)
        precondition(bad != nil && bad?.digest == nil && UpdateFixture.requests == before)
        print("PASS 正确摘要、内容篡改、错误摘要格式、缺失时只打开发布页、非本仓库地址不下载")
    }

    @MainActor static func integration(port: Int, directory: URL) async throws {
        let suite = "io.github.maccleaner.test.updates." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let net = UpdateClient(current: "1.4.0", loopbackPort: port)
        var opened = [URL]()
        let ui = UpdateController(client: net, defaults: defaults, directory: directory, open: { url in
            opened.append(url)
            if !url.isFileURL { return true }
            return NSWorkspace.shared.open(url)
        })
        for attempt in 1...2 {
            await ui.check(manual: true)?.value
            guard case .available(let release) = ui.display else { throw UpdateIssue.invalid }
            print("发现新版", release.version, "说明", release.notes)
            let task = ui.download(release)
            precondition(ui.display == .downloading && ui.download(release) == nil)
            ui.restore()
            precondition(ui.display == .downloading)
            await task?.value
            guard opened.count == attempt, let url = opened.last else { throw UpdateIssue.invalid }
            if attempt == 1 {
                guard url == net.page(release), !url.isFileURL else { throw UpdateIssue.invalid }
                print("PASS 错误摘要只触发发布页回调，未打开文件")
            } else {
                guard url.isFileURL, ui.display == .downloaded, let digest = release.digest else { throw UpdateIssue.invalid }
                try UpdateClient.verify(url, digest: digest)
                print("PASS 本地 API → 下载 → SHA-256 一致 → 系统打开成功", url.path, digest)
            }
        }
    }

    @MainActor static func live() async throws {
        let config = URLSessionConfiguration.ephemeral
        if let port = ProcessInfo.processInfo.environment["TEST_HTTPS_PROXY_PORT"].flatMap(Int.init) {
            config.connectionProxyDictionary = ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": port]
        }
        var net = UpdateClient(current: "1.4.0", configuration: config)
        net.reportTag = { print("GitHub 最新正式版", $0) }
        let suite = "io.github.maccleaner.test.updates." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = UpdateController(client: net, defaults: defaults)
        await ui.check(manual: true)?.value
        print(net.api.absoluteString, "本机", net.current, "结果", ui.display.message ?? "有新版")
        guard ui.display == .latest else { throw UpdateIssue.invalid }
    }

    static func main() async throws {
        let args = CommandLine.arguments
        if args.count == 2 && args[1] == "--live" { try await live(); return }
        if args.count == 4, args[1] == "--local", let port = Int(args[2]) {
            try await integration(port: port, directory: URL(fileURLWithPath: args[3]))
            return
        }
        try versions()
        try limits()
        await scheduling()
        await skipping()
        try await integrity()
        try await requestLanguages()
    }
}
