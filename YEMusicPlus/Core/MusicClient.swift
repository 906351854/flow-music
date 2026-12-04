import Foundation
import os.log

enum MusicAPIError: LocalizedError {
    case http(Int)
    case business(code: Int, message: String?)
    /// 服务端风控（-460）：不是「这首歌不能放」，而是「你这段时间请求太多」。
    /// 单独成一个 case，是因为它的处置方式和业务错误完全不同 ——
    /// 不能重试、不能降档、不能弹窗，只能等冷却。
    case rateLimited(retryAfter: TimeInterval)
    case needLogin
    case decoding(String)
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .http(let code):
            return "网络错误（HTTP \(code)）"
        case .business(let code, let message):
            if let message, !message.isEmpty { return message }
            switch code {
            case -110: return "该曲目暂无可用播放地址（可能需要登录或会员）"
            case -460: return "被风控拦截（-460），请更换网络后重试"
            case 301: return "需要登录"
            default: return "接口错误（\(code)）"
            }
        case .rateLimited(let retryAfter):
            return "服务端限流，约 \(max(1, Int(retryAfter.rounded(.up)))) 秒后自动重试"
        case .needLogin:
            return "请先在「资料库」里扫码登录"
        case .decoding(let detail):
            return "数据解析失败：\(detail)"
        case .transport(let detail):
            return "请求失败：\(detail)"
        }
    }
}

/// 传输层：自己管 Cookie jar，负责 eapi 加密请求。
///
/// 刻意关掉 URLSession 的自动 Cookie 处理 —— 需要把 `MUSIC_U` 手动塞进
/// Cookie 头、并从 `Set-Cookie` 里手动吸收，否则扫码登录后的会话拿不到。
final class MusicClient {

    static let shared = MusicClient()

    private static let log = Logger(subsystem: "com.zed.yemusicplus", category: "api")

    let config: AppConfig

    private let session: URLSession
    private let lock = NSLock()
    private var cookies: [String: String] = [:]

    private(set) var deviceID: String
    private let deviceIDFileURL: URL?
    private let cookieFileURL: URL?

    init() {
        let cfg = AppConfig.shared
        config = cfg

        let conf = URLSessionConfiguration.default
        conf.httpShouldSetCookies = false
        conf.httpCookieAcceptPolicy = .never
        conf.timeoutIntervalForRequest = 20
        conf.timeoutIntervalForResource = 40
        session = URLSession(configuration: conf)

        // deviceId 必须稳定且唯一：全装共用一个常量会被判定成「根本不是设备」。
        // 它不是密钥，所以存普通文件、不进钥匙串。
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                              in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)

        let deviceURL = support.appendingPathComponent("device-id")
        deviceIDFileURL = deviceURL
        if let data = try? Data(contentsOf: deviceURL),
           let stored = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           stored.count == 52, stored.allSatisfy(\.isHexDigit) {
            deviceID = stored
        } else {
            let hex = Array("0123456789ABCDEF")
            let generated = String((0..<52).map { _ in hex.randomElement()! })
            try? Data(generated.utf8).write(to: deviceURL, options: .atomic)
            deviceID = generated
        }

        let cookeURL = support.appendingPathComponent("cookies.json")
        cookieFileURL = cookeURL
        if let data = try? Data(contentsOf: cookeURL),
           let stored = try? JSONDecoder().decode([String: String].self, from: data) {
            cookies = stored
        }
    }

    // MARK: - 设备标识

    /// 被 -460 风控后换一个设备标识。
    /// 风控按 deviceId 累积，换标识比反复重试同一个 ID 有效 ——
    /// 但**不能每次都换**：同一登录态下不断跳设备本身就是异常特征，
    /// 所以只由 `noteRateLimit` 在冷却第二次命中时调用，频率另有上限。
    func rotateDeviceID() {
        let hex = Array("0123456789ABCDEF")
        let generated = String((0..<52).map { _ in hex.randomElement()! })
        lock.lock()
        deviceID = generated
        lock.unlock()
        if let url = deviceIDFileURL {
            try? Data(generated.utf8).write(to: url, options: .atomic)
        }
        Self.log.notice("deviceId 已轮换（风控恢复）")
    }

    // MARK: - 风控冷却

    /// 冷却截止时间。命中 -460 之后的一段时间里，所有请求直接短路 ——
    /// 风控是按请求量累积的，继续打只会把计数顶得更高，
    /// 用户等再久也不会恢复（这是「稍等片刻再试」永远无效的原因）。
    private var blockedUntil: Date?
    private var rateLimitHits = 0
    private var lastRateLimitAt: Date?
    private var lastDeviceRotateAt: Date?
    /// 本次冷却是否属于「网络环境风险」。
    /// 这类是 IP 级封禁：同一个网络里换 deviceId、重试多少次都没用，
    /// 只能换网络或等它自己过去。
    private var networkRiskBlock = false

    /// 距冷却结束还有多少秒；0 表示当前没被限流。
    var rateLimitCooldown: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        guard let blockedUntil else { return 0 }
        return max(0, blockedUntil.timeIntervalSinceNow)
    }

    /// 当前这次限制是不是网络环境级别的（决定要不要自动重试）。
    var rateLimitIsNetworkRisk: Bool {
        lock.lock(); defer { lock.unlock() }
        return networkRiskBlock
    }

    /// 记一次 -460：冷却按 15 / 30 / 45 / 60 秒递增，5 分钟没再犯就清零。
    /// 网络环境风险的封禁时长明显更长，按 2 分钟起步、最长 10 分钟退避。
    private func noteRateLimit(message: String?) {
        let now = Date()
        let isNetworkRisk = message?.contains("网络环境") == true
        lock.lock()
        if let lastRateLimitAt, now.timeIntervalSince(lastRateLimitAt) > 300 {
            rateLimitHits = 0
        }
        rateLimitHits += 1
        let backoff: TimeInterval = isNetworkRisk
            ? min(120 * Double(rateLimitHits), 600)
            : min(15 * Double(rateLimitHits), 60)
        blockedUntil = now.addingTimeInterval(backoff)
        lastRateLimitAt = now
        networkRiskBlock = isNetworkRisk
        // 只有「操作频繁」这类才值得换设备号；网络环境风险换标识毫无意义，
        // 反而把「同一账号频繁跳设备」这个特征喂给风控。
        let shouldRotate = !isNetworkRisk && rateLimitHits >= 2
            && (lastDeviceRotateAt.map { now.timeIntervalSince($0) > 180 } ?? true)
        if shouldRotate { lastDeviceRotateAt = now }
        lock.unlock()

        Self.log.notice("触发风控 -460，冷却 \(Int(backoff))s（第 \(self.rateLimitHits) 次，网络风险=\(isNetworkRisk)）")
        if shouldRotate { rotateDeviceID() }
    }

    /// 冷却期内一个请求都不发。抛出携带剩余秒数的错误，
    /// 上层据此安排「冷却结束再自动接上」。
    private func checkRateLimit() throws {
        let wait = rateLimitCooldown
        if wait > 0 { throw MusicAPIError.rateLimited(retryAfter: wait) }
    }

    // MARK: - Cookies

    var isLoggedIn: Bool { cookie("MUSIC_U") != nil }

    func cookie(_ name: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return cookies[name]
    }

    private func mergeCookies(_ new: [String: String]) {
        lock.lock()
        for (k, v) in new where !v.isEmpty { cookies[k] = v }
        let snapshot = cookies
        lock.unlock()

        if let cookieFileURL, let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: cookieFileURL, options: .atomic)
        }
    }

    func clearAuth() {
        lock.lock()
        cookies.removeValue(forKey: "MUSIC_U")
        cookies.removeValue(forKey: "__csrf")
        let snapshot = cookies
        lock.unlock()

        if let cookieFileURL, let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: cookieFileURL, options: .atomic)
        }
    }

    /// 扫码登录返回的是一串 `;;` 分隔的原始 cookie，不是标准 Set-Cookie。
    func ingestRawCookieString(_ raw: String) {
        var parsed: [String: String] = [:]
        for chunk in raw.components(separatedBy: ";;") {
            guard let first = chunk.components(separatedBy: ";").first,
                  let eq = first.firstIndex(of: "=") else { continue }
            let name = first[..<eq].trimmingCharacters(in: .whitespaces)
            let value = first[first.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !value.isEmpty, value != "\"\"" { parsed[name] = value }
        }
        mergeCookies(parsed)
    }

    private func cookieHeaderValue(extra: [String: Any] = [:]) -> String {
        lock.lock()
        var all = cookies
        lock.unlock()
        for (k, v) in extra {
            if all[k] == nil, let s = v as? String, !s.isEmpty { all[k] = s }
        }
        return all.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    private func absorb(response: HTTPURLResponse, url: URL) {
        guard let fields = response.allHeaderFields as? [String: String] else { return }
        let parsed = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !parsed.isEmpty else { return }
        var new: [String: String] = [:]
        for c in parsed where !c.value.isEmpty && c.value != "\"\"" { new[c.name] = c.value }
        mergeCookies(new)
    }

    // MARK: - Requests

    /// POST 到 `https://<interfaceHost>/eapi<path>`，body 为加密后的 `params`。
    func eapi(path: String, payload: [String: Any] = [:]) async throws -> Data {
        // 冷却期内直接失败，不碰网络。风控计数是按请求量走的，
        // 多发一个请求就等于把恢复时间往后推一格。
        try checkRateLimit()

        let apiPath = "/api" + path
        guard let url = URL(string: "https://\(config.upstream.interfaceHost)/eapi\(path)") else {
            throw MusicAPIError.transport("接口地址非法")
        }

        var body = payload
        body["header"] = makeHeader()
        body["e_r"] = false

        guard JSONSerialization.isValidJSONObject(body),
              let json = try? JSONSerialization.data(withJSONObject: body, options: []),
              let jsonText = String(data: json, encoding: .utf8) else {
            throw MusicAPIError.transport("参数序列化失败")
        }

        let form = RequestCrypto.eapi(apiPath: apiPath, payloadJSON: jsonText)
        guard let params = form["params"] else {
            throw MusicAPIError.transport("加密失败")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(config.client.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(config.upstream.referer, forHTTPHeaderField: "Referer")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let header = makeHeader()
        request.setValue(cookieHeaderValue(extra: header), forHTTPHeaderField: "Cookie")
        request.httpBody = Data("params=\(params)".utf8)

        return try await perform(request)
    }

    /// 明文 GET 接口（不加密、不签名）。
    ///
    /// 刻意**不调用** `checkRateLimit()`：-460 风控是按加密接口的调用量累加的，
    /// 明文接口既不会被它计数，也不该被它拦住。取流走这条就是为了绕开那个死锁。
    func plain(path: String, query: [String: String] = [:]) async throws -> Data {
        var components = URLComponents()
        components.scheme = "https"
        components.host = config.upstream.interfaceHost
        components.path = path
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else {
            throw MusicAPIError.transport("接口地址非法")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(config.client.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(config.upstream.referer, forHTTPHeaderField: "Referer")
        request.setValue(cookieHeaderValue(extra: makeHeader()), forHTTPHeaderField: "Cookie")
        return try await perform(request)
    }

    /// 明文表单 POST。红心这类「写」操作还留在 web 站的老接口上，
    /// 不加密、不签名（`/api/song/like`、`/api/playlist/manipulate/tracks`）。
    ///
    /// 和 eapi 一样带完整 cookie + header，但**不调用** `checkRateLimit()`：
    /// 这两个端点不属于加密接口的计数范围，被 -460 拦住只会让「收藏」永远失败。
    func plainForm(path: String, form: [String: String], host: String? = nil) async throws -> Data {
        guard let url = URL(string: "https://\(host ?? config.upstream.webHost)\(path)") else {
            throw MusicAPIError.transport("接口地址非法")
        }

        var components = URLComponents()
        components.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let body = components.percentEncodedQuery.map({ Data($0.utf8) }) else {
            throw MusicAPIError.transport("参数序列化失败")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(config.client.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(config.upstream.referer, forHTTPHeaderField: "Referer")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(cookieHeaderValue(extra: makeHeader()), forHTTPHeaderField: "Cookie")
        request.httpBody = body
        return try await perform(request)
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw MusicAPIError.transport(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw MusicAPIError.transport("响应非法")
        }
        if let url = request.url { absorb(response: http, url: url) }

        guard (200..<300).contains(http.statusCode) else {
            Self.log.error("HTTP \(http.statusCode) \(request.url?.path ?? "?", privacy: .public)")
            throw MusicAPIError.http(http.statusCode)
        }
        return data
    }

    /// 解出业务错误码，再交给 Decodable。
    ///
    /// `allowing` 用来放行「非 200 但属于正常流程」的码 —— 扫码登录就是典型：
    /// 800 过期 / 801 等待扫码 / 802 已扫码待确认 / 803 成功，这几个都得当成
    /// 正常结果交给上层判断，否则第一次轮询就会抛错。
    func decoded<T: Decodable>(_ type: T.Type,
                               from data: Data,
                               allowing allowedCodes: Set<Int> = []) throws -> T {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = obj["code"] as? Int, code != 200, !allowedCodes.contains(code) {
            let message = (obj["message"] as? String) ?? (obj["msg"] as? String)
            // 风控排查用：把服务端原话打出来，-460 的原因（频率 / 环境 / 账号）
            // 全在这句话里，只看错误码分不清。
            Self.log.notice("业务错误 \(code)：\(message ?? "-", privacy: .public)")
            if code == 301 { throw MusicAPIError.needLogin }
            // -460 是风控，不是业务错误：登记冷却并抛专用错误，
            // 让上层停止重试/降档，等窗口过去再取。
            if code == -460 {
                noteRateLimit(message: message)
                throw MusicAPIError.rateLimited(retryAfter: rateLimitCooldown)
            }
            throw MusicAPIError.business(code: code, message: message)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            Self.log.error("解码 \(String(describing: T.self)) 失败: \(error.localizedDescription, privacy: .public)")
            throw MusicAPIError.decoding(String(describing: error))
        }
    }

    /// eapi 的 `header`：把自己描述成桌面客户端的一台具体设备。
    private func makeHeader() -> [String: Any] {
        let now = Date().timeIntervalSince1970
        // deviceID 可能被风控恢复流程改写，读的时候也要过锁。
        lock.lock()
        let currentDeviceID = deviceID
        lock.unlock()
        var header: [String: Any] = [
            "osver": config.client.osVersion,
            "deviceId": currentDeviceID,
            "os": "pc",
            "appver": config.client.appVersion,
            "versioncode": config.client.versionCode,
            "mobilename": "",
            "buildver": String(Int(now)),
            "resolution": config.client.resolution,
            "channel": config.client.channel,
            "requestId": String(format: "%lld_%04d", Int64(now * 1000), Int(now * 1_000_000) % 1000),
            "__csrf": cookie("__csrf") ?? "",
        ]
        if let token = cookie("MUSIC_U") { header["MUSIC_U"] = token }
        if let nmtid = cookie("NMTID") { header["NMTID"] = nmtid }
        return header
    }
}
