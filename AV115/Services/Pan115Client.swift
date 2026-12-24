import Foundation
import CryptoKit

enum Pan115Error: LocalizedError {
    case notLoggedIn
    case loginExpired
    case network(String)
    case server(String)
    /// 原样透传的错误文案（不加前缀），供上层统一组装，避免多层嵌套。
    case message(String)
    /// 115 要求图形/滑块等人工验证：绝不绕过，引导用户去网页登录手动完成。
    case captchaRequired(String)
    case qrExpired
    case qrCancelled

    var errorDescription: String? {
        switch self {
        case .notLoggedIn: return "尚未登录 115"
        case .loginExpired: return "115 登录已失效，请重新登录"
        case .network(let msg): return "网络错误：\(msg)"
        case .server(let msg): return "115 返回错误：\(msg)"
        case .message(let msg): return msg
        case .captchaRequired(let msg):
            return "115 要求人工验证（\(msg)），请改用「网页」登录手动完成验证"
        case .qrExpired: return "二维码已过期，请刷新"
        case .qrCancelled: return "已取消登录"
        }
    }
}

/// 扫码登录状态。
enum QRLoginStatus: Equatable {
    case waitingScan
    case scannedWaitingConfirm
    case confirmed
    case expired
    case cancelled
    case unknown(String)
}

/// 按 pickcode 查到的单个文件详情（封面读取兜底用）。
/// fieldNames 只含字段名、不含任何值，供失败时截图定位接口形态。
struct Pan115FileInfo {
    let fid: String
    let pickcode: String
    let parentCID: String
    let thumbURL: String?
    /// 接口是否返回了文件记录（区分文件不存在与记录无封面）。
    let found: Bool
    let fieldNames: [String]
}

struct QRLoginToken {
    let uid: String
    let time: String
    let sign: String
    /// 接口返回的二维码内容字符串（data.qrcode），本地生成二维码图用；
    /// 这是扫码真正要编码的内容，不要自己拼 URL 猜。个别响应没有此字段。
    let qrcode: String?
}

/// 扫码登录绑定的终端类型。
///
/// 115 会不定期下架某些终端（例如 tv / mac / web 曾提示
/// “登录失败，系统已下架”），所以做成可在登录页切换。
/// 默认 alipaymini（支付宝小程序），与 p115client 当前默认一致。
enum LoginAppType: String, CaseIterable, Identifiable {
    case alipaymini
    case wechatmini
    case qandroid
    case web
    case tv

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .alipaymini: return "支付宝小程序（推荐）"
        case .wechatmini: return "微信小程序"
        case .qandroid: return "管理安卓端"
        case .web: return "网页端"
        case .tv: return "电视端"
        }
    }

    /// UserDefaults 中保存所选终端的键，与 LoginView 的 @AppStorage 共用。
    static let storageKey = "pan115LoginAppType"

    /// 用户上次选择的终端，未选过则默认支付宝小程序。
    static var saved: LoginAppType {
        get {
            let raw = UserDefaults.standard.string(forKey: storageKey) ?? ""
            return LoginAppType(rawValue: raw) ?? .alipaymini
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: storageKey)
        }
    }
}

/// 115 网盘非官方 Web 接口客户端。
///
/// 接口为逆向所得，可能随 115 改版失效。扫码登录默认使用
/// alipaymini（支付宝小程序）终端：tv / mac 等终端已被 115 下架，
/// 扫码会提示“登录失败，系统已下架”。如某个终端扫码失败，
/// 可在登录页切换终端（见 `LoginAppType`），或改用其它登录方式。

/// 115 请求全局闸门：所有 115 接口请求
/// 串行排队、两次请求至少间隔 0.35 秒，避免并发/连发
/// 触发 115 风控。只做稳健降频，不伪造官方客户端、
/// 不绕过任何风控校验；第三方登录本身仍有风险，
/// 不能保证永不触发官方限制。
actor Pan115RequestGate {
    static let shared = Pan115RequestGate()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var lastFinishedAt = Date.distantPast

    func acquire() async {
        if busy {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        } else {
            busy = true
        }
        let elapsed = Date().timeIntervalSince(lastFinishedAt)
        if elapsed < 0.35 {
            try? await Task.sleep(
                nanoseconds: UInt64((0.35 - elapsed) * 1_000_000_000))
        }
    }

    func release() {
        lastFinishedAt = Date()
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

struct Pan115Client {
    /// 请求与播放共用同一 UA：115 直链常绑定获取时的 UA，
    /// 播放请求（AVURLAsset）必须带相同 UA，否则可能 403。
    static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) " +
        "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    var cookie: String?
    /// 扫码绑定的终端（兑换 Cookie 时用；取 token/二维码图固定走 web）。
    /// 放在实例上，登录流程中途不要更换。
    var appType: String = LoginAppType.saved.rawValue

    // MARK: - 扫码登录

    /// 获取扫码登录 token（uid/time/sign/qrcode）。
    /// 取 token 固定走 web 终端（p115client / 115driver / AList 同款），
    /// 绑定哪个终端只在兑换 Cookie 时用 appType 区分；旧版按所选终端
    /// 取 token（如 qandroid）可能直接失败或拿到扫不了的码。
    func fetchQRToken() async throws -> QRLoginToken {
        guard let url = URL(string: "https://qrcodeapi.115.com/api/1.0/web/1.0/token/") else {
            throw Pan115Error.server("二维码接口地址无效")
        }
        let json = try await getJSON(url: url, cookie: nil, handleCookies: false)
        guard let data = json["data"] as? [String: Any],
              let uid = Self.stringValue(data["uid"]), !uid.isEmpty else {
            throw Pan115Error.server(Self.serverMessage(json) ?? "获取二维码失败，请稍后再试")
        }
        return QRLoginToken(
            uid: uid,
            time: Self.stringValue(data["time"]) ?? "",
            sign: Self.stringValue(data["sign"]) ?? "",
            qrcode: Self.stringValue(data["qrcode"])
        )
    }

    /// 二维码图片数据（兜底：token 没带 qrcode 内容时才拉图，
    /// 正常情况本地生成、少一次请求）。固定 web 终端图片接口，
    /// 带 qrfrom/client 参数（公开实现同款）；不要用 mac 等已下架终端。
    /// 拉不到或返回的不是图片时返回 nil，由调用方本地生成兜底。
    func fetchQRImageData(uid: String) async -> Data? {
        var components = URLComponents(
            string: "https://qrcodeapi.115.com/api/1.0/web/1.0/qrcode")
        components?.queryItems = [
            URLQueryItem(name: "qrfrom", value: "1"),
            URLQueryItem(name: "client", value: "0"),
            URLQueryItem(name: "uid", value: uid)
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await perform(request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              Self.looksLikeImage(data) else {
            return nil
        }
        return data
    }

    /// 粗略判断是否为图片（PNG/JPEG/GIF/WebP 文件头），
    /// 避免把接口返回的 JSON 错误信息当图片展示。
    private static func looksLikeImage(_ data: Data) -> Bool {
        guard data.count > 100 else { return false }
        let head = [UInt8](data.prefix(12))
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return true } // PNG
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return true }       // JPEG
        if head.starts(with: [0x47, 0x49, 0x46]) { return true }       // GIF
        // WebP: "RIFF"...."WEBP"
        if head.count >= 12,
           Array(head[0..<4]) == [0x52, 0x49, 0x46, 0x46],
           Array(head[8..<12]) == [0x57, 0x45, 0x42, 0x50] { return true }
        return false
    }

    /// 轮询扫码状态（调用方控制 ≥3 秒一次、单循环）。
    /// status 约定：0 未扫描、1 已扫描待确认、2 已确认、
    /// -1 已取消、-2 已取消/失效。顶层 state=0 表示二维码无效、
    /// 应结束轮询（115 开放平台扫码文档同款约定）。
    func pollQRStatus(token: QRLoginToken) async throws -> QRLoginStatus {
        var components = URLComponents(string: "https://qrcodeapi.115.com/get/status/")
        components?.queryItems = [
            URLQueryItem(name: "uid", value: token.uid),
            URLQueryItem(name: "time", value: token.time),
            URLQueryItem(name: "sign", value: token.sign),
            // 防中间缓存把旧状态一直返回。
            URLQueryItem(name: "_", value: String(Int(Date().timeIntervalSince1970 * 1000)))
        ]
        guard let url = components?.url else {
            throw Pan115Error.server("扫码状态接口地址无效")
        }
        let json = try await getJSON(url: url, cookie: nil, handleCookies: false)
        let data = json["data"] as? [String: Any] ?? [:]
        if let status = Self.intValue(data["status"]) {
            switch status {
            case 0: return .waitingScan
            case 1: return .scannedWaitingConfirm
            case 2: return .confirmed
            case -1: return .cancelled
            case -2: return .expired
            default:
                return .unknown(Self.serverMessage(json) ?? "状态码 \(status)")
            }
        }
        // 没有 status：state=1 继续等，state=0/其它按失效处理并透传文案。
        if Self.intValue(json["state"]) == 1 {
            return .waitingScan
        }
        if let message = Self.serverMessage(json), !message.isEmpty {
            return .unknown(message)
        }
        return .expired
    }

    /// 扫码确认后兑换 Cookie（UID/CID/SEID/KID）。只发一次、永不自动重试。
    /// 表单参数是 account={uid}&app={appType}（p115client/py115/公开实现一致）；
    /// 旧版误写成 uid={uid}，是扫码确认后兑换失败的主因。
    func exchangeCookie(uid: String) async throws -> String {
        guard let url = URL(
            string: "https://passportapi.115.com/app/1.0/\(appType)/1.0/login/qrcode/") else {
            throw Pan115Error.server("扫码兑换接口地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formBody([("account", uid), ("app", appType)])
            .data(using: .utf8)
        let (data, response) = try await perform(request)
        return try Self.cookieString(from: data, response: response, url: url,
                                     failureHint: "扫码兑换失败，请刷新二维码再试，或换终端/改用网页登录")
    }

    // MARK: - 账号密码登录（原生表单）

    /// 账号密码登录，成功返回 Cookie 字符串（UID/CID/SEID/KID）。
    /// 走 115 旧版 passport SSO ajax 接口（公开实现同款）：
    /// POST https://passport.115.com/?ct=login&ac=ajax&is_ssl=1
    /// 密码不发明文：ssopw = SHA1(SHA1(SHA1(密码)+SHA1(账号)) + ssoext大写)，
    /// ssoext 为毫秒时间戳。ssoent 取 A1（网页端，仍在用；旧公开实现用的
    /// B1 是未知旧安卓端，可能已下架）。密码只在内存里算哈希，不保存、不打印。
    /// 未经真实账号验证：若 115 已要求滑块/图形验证码或改了协议，
    /// 这里会抛 captchaRequired/server 错误，UI 引导改用网页登录手动验证。
    func loginWithPassword(account: String, password: String) async throws -> String {
        let account = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty, !password.isEmpty else {
            throw Pan115Error.message("请填写账号和密码")
        }
        guard let url = URL(string: "https://passport.115.com/?ct=login&ac=ajax&is_ssl=1") else {
            throw Pan115Error.server("登录接口地址无效")
        }
        let ssoext = String(Int(Date().timeIntervalSince1970 * 1000))
        let ssopw = Self.sha1Hex(
            Self.sha1Hex(Self.sha1Hex(password) + Self.sha1Hex(account))
            + ssoext.uppercased())
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8",
                         forHTTPHeaderField: "Content-Type")
        request.setValue("https://passport.115.com/", forHTTPHeaderField: "Referer")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        request.httpBody = Self.formBody([
            ("login[ssoent]", "A1"),
            ("login[version]", "2.0"),
            ("login[ssoext]", ssoext),
            ("login[ssoln]", account),
            ("login[ssopw]", ssopw),
            ("login[ssovcode]", ssoext),
            ("login[safe]", "1"),
            ("login[time]", "1"),
            ("login[safe_login]", "1"),
            ("goto", "https://115.com/")
        ]).data(using: .utf8)
        // POST 不自动重试（perform 只重试 GET），失败由用户决定，防风控。
        let (data, response) = try await perform(request)
        return try Self.cookieString(from: data, response: response, url: url,
                                     failureHint: "账号密码登录失败，请核对后稍后再试，或改用网页登录")
    }

    // MARK: - 短信验证码登录

    /// 发送短信验证码。115 未公开此接口、公开客户端也无可靠实现，
    /// 这里按 passportapi 的 app 登录路径规律做 best-effort 单次请求，
    /// 未经真实账号验证；若返回要求滑块/图形验证，抛 captchaRequired
    /// 引导网页登录，绝不绕过。手机号只在内存使用，不保存、不打印。
    func sendSMSCode(phone: String) async throws {
        let phone = Self.normalizedPhone(phone)
        guard Self.isPlausiblePhone(phone) else {
            throw Pan115Error.message("请填写正确的手机号")
        }
        let (data, response, url) = try await smsRequest(
            path: "login/sms/send", fields: [("account", phone), ("mobile", phone),
                                             ("phone", phone), ("app", "web")])
        _ = response; _ = url
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Pan115Error.message("短信接口无明确响应，可能需要人工验证，请改用「网页」登录")
        }
        if let message = Self.serverMessage(json) {
            try Self.throwIfCaptcha(message)
        }
        let stateOK = (json["state"] as? Bool) == true
            || Self.intValue(json["state"]) == 1
            || Self.intValue(json["code"]) == 0
            || Self.intValue(json["errno"]) == 0
        let message = Self.serverMessage(json) ?? ""
        if stateOK || message.contains("成功") || message.contains("已发送") {
            return
        }
        throw Pan115Error.message(
            message.isEmpty ? "验证码发送失败，请稍后再试，或改用「网页」登录" : message)
    }

    /// 短信验证码登录，成功返回 Cookie 字符串。接口同上为 best-effort、
    /// 未经真实账号验证；单次请求不自动重试。验证码只在内存使用。
    func loginWithSMS(phone: String, code: String) async throws -> String {
        let phone = Self.normalizedPhone(phone)
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isPlausiblePhone(phone) else {
            throw Pan115Error.message("请填写正确的手机号")
        }
        guard code.count >= 4, code.allSatisfy({ $0.isNumber }) else {
            throw Pan115Error.message("请填写短信验证码")
        }
        let (data, response, url) = try await smsRequest(
            path: "login/sms", fields: [("account", phone), ("mobile", phone),
                                        ("phone", phone), ("code", code),
                                        ("sms_code", code), ("app", "web")])
        return try Self.cookieString(from: data, response: response, url: url,
                                     failureHint: "短信登录失败，请核对验证码后稍后再试，或改用网页登录")
    }

    private func smsRequest(path: String, fields: [(String, String)])
        async throws -> (Data, URLResponse, URL) {
        guard let url = URL(
            string: "https://passportapi.115.com/app/1.0/web/1.0/\(path)/") else {
            throw Pan115Error.server("短信接口地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        request.httpBody = Self.formBody(fields).data(using: .utf8)
        let (data, response) = try await perform(request)
        return (data, response, url)
    }

    /// 去掉 +86/空格/连字符，只留数字主体。
    static func normalizedPhone(_ raw: String) -> String {
        var digits = raw.filter { $0.isNumber }
        if digits.hasPrefix("86"), digits.count == 13 {
            digits = String(digits.dropFirst(2))
        }
        return digits
    }

    static func isPlausiblePhone(_ phone: String) -> Bool {
        phone.count == 11 && phone.hasPrefix("1") && phone.allSatisfy { $0.isNumber }
    }

    // MARK: - 登录响应共用解析

    /// 从登录响应提取 Cookie：优先 JSON 的 data.cookie / cookie 字典，
    /// 其次 Set-Cookie 头。必须同时有 UID 与 SEID 才算成功
    /// （与 LibraryStore.loginWithCookie 的要求一致），否则按服务端
    /// 文案抛错；文案含验证码/滑块等字样时抛 captchaRequired。
    static func cookieString(from data: Data, response: URLResponse, url: URL,
                             failureHint: String) throws -> String {
        var pairs: [String: String] = [:]
        var json: [String: Any]?
        if let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            json = parsed
            let dicts = [(parsed["data"] as? [String: Any])?["cookie"] as? [String: Any],
                         parsed["cookie"] as? [String: Any]]
            for dict in dicts {
                for (key, value) in dict ?? [:] {
                    if let value = stringValue(value), !value.isEmpty {
                        pairs[key] = value
                    }
                }
            }
        }
        if pairs["UID"] == nil || pairs["SEID"] == nil,
           let http = response as? HTTPURLResponse,
           let headerFields = http.allHeaderFields as? [String: String] {
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: url)
            where pairs[cookie.name] == nil && !cookie.value.isEmpty {
                pairs[cookie.name] = cookie.value
            }
        }
        let wanted = ["UID", "CID", "SEID", "KID"]
        let parts = wanted.compactMap { key -> String? in
            guard let value = pairs[key], !value.isEmpty else { return nil }
            return "\(key)=\(value)"
        }
        if pairs["UID"] != nil, pairs["SEID"] != nil {
            return parts.joined(separator: "; ")
        }
        if let json, let message = serverMessage(json), !message.isEmpty {
            try throwIfCaptcha(message)
            throw Pan115Error.message(message)
        }
        // 非 JSON 响应（如验证页 HTML）多半是要求人工验证。
        if json == nil, let text = String(data: data, encoding: .utf8),
           text.contains("验证码") || text.lowercased().contains("captcha") {
            throw Pan115Error.captchaRequired("需在官方页面完成验证")
        }
        throw Pan115Error.message(failureHint)
    }

    /// 服务端文案：message/msg/error 任一非空字符串。
    static func serverMessage(_ json: [String: Any]) -> String? {
        for key in ["message", "msg", "error"] {
            if let value = stringValue(json[key]),
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        if let data = json["data"] as? [String: Any] {
            for key in ["message", "msg", "error"] {
                if let value = stringValue(data[key]), !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    static func throwIfCaptcha(_ message: String) throws {
        let lower = message.lowercased()
        if message.contains("验证码") || message.contains("滑块")
            || message.contains("人机") || message.contains("安全验证")
            || lower.contains("captcha") || lower.contains("verify") {
            throw Pan115Error.captchaRequired(message)
        }
    }

    static func formBody(_ fields: [(String, String)]) -> String {
        fields.map { "\(formEncode($0.0))=\(formEncode($0.1))" }
            .joined(separator: "&")
    }

    static func sha1Hex(_ string: String) -> String {
        Insecure.SHA1.hash(data: Data(string.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Cookie 校验

    /// 用当前 Cookie 请求根目录第一页（只取 1 条）验证登录是否有效。
    /// 网页登录（WKWebView 提取 Cookie）后先走这里，
    /// 验证通过才保存，避免把过期/不完整的 Cookie 存进钥匙串。
    func validateCookie() async throws {
        guard let cookie, !cookie.isEmpty else { throw Pan115Error.notLoggedIn }
        _ = try await listPage(cid: "0", offset: 0, limit: 1, cookie: cookie)
    }

    // MARK: - 文件列表

    /// 列出某目录下的全部条目（自动分页）。
    /// - Parameter cid: 目录 id，根目录为 "0"。
    func listAll(cid: String) async throws -> [DriveItem] {
        try await listAllWithDebug(cid: cid).items
    }

    /// 同 listAll，另返回一份不含 Cookie / 文件名的调试信息
    /// （接口地址、顶层字段、第一条记录的字段名与类型），
    /// 供列表异常时用户复制反馈。
    func listAllWithDebug(cid: String) async throws -> (items: [DriveItem], debug: String) {
        guard let cookie, !cookie.isEmpty else { throw Pan115Error.notLoggedIn }
        var result: [DriveItem] = []
        var debug = ""
        var offset = 0
        let limit = 200
        while true {
            let page = try await listPage(cid: cid, offset: offset, limit: limit, cookie: cookie)
            if offset == 0 { debug = page.debug }
            result.append(contentsOf: page.items)
            if page.items.count < limit { break }
            offset += page.items.count
            // 防御：异常情况下避免无限分页。
            if offset > 20000 { break }
        }
        return (result, debug)
    }

    /// 按 pickcode 取文件详情：GET webapi.115.com/files/get_info
    /// （115driver 的 ApiFileInfo 同款），返回 data 数组、元素同
    /// 列表 FileInfo 结构（含缩略图字段 u）。列表接口没给封面
    /// 时用它兜底。pick_code 无记录时再试 pickcode 参数名；
    /// 登录失效直接透传，不吞。拿不到封面也正常返回（thumbURL
    /// 为 nil、fieldNames 为接口实际返回的字段名），由上层组装
    /// 可定位的失败提示。
    func fetchFileInfo(pickcode: String) async throws -> Pan115FileInfo {
        guard let cookie, !cookie.isEmpty else { throw Pan115Error.notLoggedIn }
        guard !pickcode.isEmpty else {
            throw Pan115Error.server("该文件没有 pickcode，无法查文件详情")
        }
        var lastFieldNames: [String] = []
        var lastError: Error?
        for param in ["pick_code", "pickcode"] {
            var components = URLComponents(
                string: "https://webapi.115.com/files/get_info")!
            components.queryItems = [URLQueryItem(name: param, value: pickcode)]
            do {
                let json = try await getJSON(url: components.url!, cookie: cookie)
                if let state = json["state"] as? Bool, state == false {
                    let message = Self.stringValue(json["error"])
                        ?? Self.stringValue(json["message"]) ?? "未知错误"
                    if message.contains("登录")
                        || message.lowercased().contains("login") {
                        throw Pan115Error.loginExpired
                    }
                    throw Pan115Error.server(message)
                }
                var records = Self.rawRecordList(from: json)
                // data 是单个记录字典、或顶层本身就是记录的形态。
                if records.isEmpty, let data = json["data"] as? [String: Any],
                   data["pc"] != nil || data["pick_code"] != nil
                    || data["fid"] != nil || data["u"] != nil {
                    records = [data]
                }
                if records.isEmpty,
                   json["pc"] != nil || json["pick_code"] != nil
                    || json["fid"] != nil || json["u"] != nil {
                    records = [json]
                }
                guard !records.isEmpty else {
                    lastFieldNames = json.keys.sorted()
                    continue
                }
                // 优先与目标 pickcode 一致的记录，否则取第一条。
                let record = records.first {
                    let pc = Self.stringValue($0["pc"])
                        ?? Self.stringValue($0["pick_code"])
                        ?? Self.stringValue($0["pickcode"]) ?? ""
                    return pc == pickcode
                } ?? records[0]
                let info = Pan115FileInfo(
                    fid: Self.stringValue(record["fid"])
                        ?? Self.stringValue(record["file_id"]) ?? "",
                    pickcode: Self.stringValue(record["pc"])
                        ?? Self.stringValue(record["pick_code"])
                        ?? Self.stringValue(record["pickcode"]) ?? pickcode,
                    parentCID: Self.stringValue(record["pid"])
                        ?? Self.stringValue(record["cid"]) ?? "",
                    thumbURL: Self.thumbURL(from: record),
                    found: true,
                    fieldNames: record.keys.sorted()
                )
                // 拿到封面立即返回；没封面也先记下，换参数名再试一次。
                if info.thumbURL != nil { return info }
                lastFieldNames = info.fieldNames
                if param == "pickcode" { return info }
            } catch let error as Pan115Error {
                if case .loginExpired = error { throw error }
                if case .notLoggedIn = error { throw error }
                lastError = error
            }
        }
        if let lastError, lastFieldNames.isEmpty { throw lastError }
        return Pan115FileInfo(
            fid: "", pickcode: pickcode, parentCID: "",
            thumbURL: nil, found: false, fieldNames: lastFieldNames)
    }

    /// 从一条文件记录里提取 115 生成封面：列表/详情的 u，
    /// 开放平台形态的 thumb_url/thumb/v_img/uo，及其它候选。
    /// 接受 // 开头的协议相对 URL（补 https:），最终只认 http(s)。
    static func thumbURL(from dict: [String: Any]) -> String? {
        for key in ["u", "thumb_url", "thumb", "v_img", "uo",
                    "thumbnail", "cover", "pic"] {
            guard let raw = stringValue(dict[key])?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty, raw != "-" else { continue }
            let normalized = raw.hasPrefix("//") ? "https:" + raw : raw
            if normalized.hasPrefix("http://")
                || normalized.hasPrefix("https://") {
                return normalized
            }
        }
        return nil
    }

    /// 文件列表接口候选。115 网页端实际请求的是 aps 的 natsort 接口，
    /// 且必须带 aid=1（网盘区）等整套参数；早期版本只带 cid/show_dir
    /// 请求 webapi.115.com/files，返回的条目名字全是 "-"、大小 0。
    /// 这里主接口用 aps，异常时自动切 webapi 备用（参数同样补齐）。
    private static let listEndpoints = [
        "https://aps.115.com/natsort/files.php",
        "https://webapi.115.com/files"
    ]

    private func listPage(
        cid: String, offset: Int, limit: Int, cookie: String
    ) async throws -> (items: [DriveItem], debug: String) {
        var attempts: [String] = []
        var lastError: Error?
        for (index, endpoint) in Self.listEndpoints.enumerated() {
            do {
                let page = try await fetchListPage(
                    endpoint: endpoint, cid: cid, offset: offset, limit: limit, cookie: cookie
                )
                let abnormal = Self.isAbnormal(page.items)
                attempts.append("\(endpoint) -> \(page.items.count) 条\(abnormal ? "（名字异常）" : "")")
                // 主接口结果正常，或已是最后一个候选，直接采用。
                if !abnormal || index == Self.listEndpoints.count - 1 {
                    let debug = (attempts + [page.debug]).joined(separator: "\n")
                    return (page.items, debug)
                }
            } catch let error as Pan115Error {
                // 登录失效换接口也没用，直接抛。
                if case .loginExpired = error { throw error }
                attempts.append("\(endpoint) -> 错误：\(error.localizedDescription)")
                lastError = error
            } catch {
                attempts.append("\(endpoint) -> 错误：\(error.localizedDescription)")
                lastError = error
            }
        }
        throw lastError ?? Pan115Error.server("文件列表接口无可用响应")
    }

    /// 列表是否异常：有条目但名字全是 "-" / 空（参数不对时的典型症状）。
    private static func isAbnormal(_ items: [DriveItem]) -> Bool {
        !items.isEmpty && items.allSatisfy { $0.name == "-" || $0.name.isEmpty }
    }

    private func fetchListPage(
        endpoint: String, cid: String, offset: Int, limit: Int, cookie: String
    ) async throws -> (items: [DriveItem], debug: String) {
        var components = URLComponents(string: endpoint)!
        // 与 115 网页端 / 115driver / Alist 驱动一致的整套参数：
        // aid=1 网盘区、snap=0 非快照、natsort=1 自然排序、fc_mix=0 文件夹不混排等。
        components.queryItems = [
            URLQueryItem(name: "aid", value: "1"),
            URLQueryItem(name: "cid", value: cid),
            URLQueryItem(name: "o", value: "file_name"),
            URLQueryItem(name: "asc", value: "1"),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "show_dir", value: "1"),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "code", value: ""),
            URLQueryItem(name: "scid", value: ""),
            URLQueryItem(name: "snap", value: "0"),
            URLQueryItem(name: "natsort", value: "1"),
            URLQueryItem(name: "record_open_time", value: "1"),
            URLQueryItem(name: "source", value: ""),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "fc_mix", value: "0"),
            URLQueryItem(name: "type", value: ""),
            URLQueryItem(name: "star", value: ""),
            URLQueryItem(name: "is_q", value: ""),
            URLQueryItem(name: "is_share", value: "")
        ]
        let json = try await getJSON(url: components.url!, cookie: cookie)

        // 登录失效时 state=false 且 error 含登录字样，或直接返回 errno。
        if let state = json["state"] as? Bool, state == false {
            let message = Self.stringValue(json["error"])
                ?? Self.stringValue(json["message"])
                ?? "未知错误"
            if message.contains("登录") || message.lowercased().contains("login") {
                throw Pan115Error.loginExpired
            }
            throw Pan115Error.server(message)
        }

        let rawList = Self.rawRecordList(from: json)
        let items = rawList.compactMap { Self.parseItem($0, parentCID: cid) }
        return (items, Self.debugDescription(endpoint: endpoint, json: json, rawList: rawList))
    }

    /// 记录数组位置防御：data 可能是数组，也可能嵌套在 data.data / list / files 里。
    private static func rawRecordList(from json: [String: Any]) -> [[String: Any]] {
        if let list = json["data"] as? [[String: Any]] { return list }
        if let data = json["data"] as? [String: Any] {
            for key in ["data", "list", "files"] {
                if let list = data[key] as? [[String: Any]] { return list }
            }
        }
        for key in ["list", "files"] {
            if let list = json[key] as? [[String: Any]] { return list }
        }
        return []
    }

    /// 调试信息：只含接口、顶层字段名、count、第一条记录的字段名与值类型，
    /// 不含 Cookie，也不含文件名等具体值，可放心复制反馈。
    private static func debugDescription(
        endpoint: String, json: [String: Any], rawList: [[String: Any]]
    ) -> String {
        func typeName(_ value: Any) -> String {
            switch value {
            case is String: return "String"
            case is NSNumber: return "Number"
            case is Bool: return "Bool"
            case is [Any]: return "Array"
            case is [String: Any]: return "Object"
            case is NSNull: return "Null"
            default: return "Other"
            }
        }
        var lines = [
            "接口：\(endpoint)",
            "顶层字段：\(json.keys.sorted().joined(separator: ", "))",
            "count：\(stringValue(json["count"]) ?? "-")，记录数：\(rawList.count)"
        ]
        if let first = rawList.first {
            let fields = first.keys.sorted().map { "\($0): \(typeName(first[$0]!))" }
            lines.append("第一条记录字段：\(fields.joined(separator: ", "))")
            // 关键字段的非敏感摘要：fc 取值、n/ns 长度（不输出内容）、e 扩展名，
            // 用于判断文件夹判定与真实名字到底在哪个字段。
            let fcText = stringValue(first["fc"]) ?? "无"
            let nLength = (stringValue(first["n"]) ?? "").count
            let nsLength = (stringValue(first["ns"]) ?? "").count
            let eText = stringValue(first["e"]) ?? "无"
            let teText = stringValue(first["te"]) ?? "无"
            lines.append("第一条关键字段：fc=\(fcText)，n 长度=\(nLength)，ns 长度=\(nsLength)，e=\(eText)，te=\(teText)")
        } else {
            lines.append("第一条记录字段：（无记录）")
        }
        return lines.joined(separator: "\n")
    }

    /// 防御性解析：115 各接口字段名不完全统一（列表接口为 n/s/pc/fid/cid/ico，
    /// 详情类接口为 file_name/file_size/pick_code/file_id/category_id），
    /// 这里逐个候选尝试；名字为 "-" 视为无效，继续找其他名字字段。
    ///
    /// 用户实测 aps natsort 接口的根目录记录字段为
    /// aid/cc/cid/e/fc/fdes/fl/fvs/hdf/is_top/ispl/issct/m/n/ns/p/pc/pid/
    /// score/sh/t/te/u —— 没有 fid、没有 s、没有 ico，n 返回 "-"。
    /// 据 115driver 的 File.from：fid 为空即文件夹，文件夹 id 用 cid、
    /// 父目录用 pid；fid 非空即文件，cid 是其父目录。fc 不作判据
    /// （旧代码 fc==1 判文件夹，把根目录 9 个文件夹全判成了文件，
    /// 导致无法进入子目录、扫描不到任何视频）。

    /// 修改时间防御解析：aps 列表的 t 为秒级时间戳（115 网页端同款），
    /// 其他接口可能是 utime/update_time/mtime 或日期字符串。
    /// 只接受落在合理年份范围内的值，解析不到返回 nil（导入页不显示日期），
    /// 避免把计数类字段误当时间。
    private static func modifiedDate(from dict: [String: Any]) -> Date? {
        for key in ["t", "utime", "update_time", "mtime", "modified_time", "time"] {
            if let raw = int64Value(dict[key]), raw > 0 {
                // 毫秒时间戳归一到秒。
                let seconds = raw > 10_000_000_000 ? raw / 1000 : raw
                let date = Date(timeIntervalSince1970: TimeInterval(seconds))
                let year = Calendar.current.component(.year, from: date)
                if (2000...2100).contains(year) { return date }
            }
            if let text = stringValue(dict[key]), text.contains("-") {
                for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
                    let f = DateFormatter()
                    f.locale = Locale(identifier: "en_US_POSIX")
                    f.dateFormat = format
                    if let date = f.date(from: text) { return date }
                }
            }
        }
        return nil
    }

    private static func parseItem(_ dict: [String: Any], parentCID: String) -> DriveItem? {
        func firstString(_ keys: [String]) -> String? {
            for key in keys {
                if let value = stringValue(dict[key]), !value.isEmpty, value != "-" {
                    return value
                }
            }
            return nil
        }
        let rawFID = firstString(["fid", "file_id", "id"]) ?? ""
        let pickcode = firstString(["pc", "pick_code", "pickcode"]) ?? ""
        // 名字优先 n（真实文件名）；n 为 "-"/空时退到 ns
        // （natsort 接口的排序名，实测 n 异常时可能是唯一带名字的字段），
        // 再退到详情类接口的 file_name/name/cname。
        let name = firstString(["n", "ns", "file_name", "name", "cname"])
        let ownCID = firstString(["cid", "category_id"])
        // 完全没有名字也没有 id 的记录是垃圾数据，丢弃；
        // 有 id 但名字异常时保留 "-" 占位，以便上层检测异常并提示复制调试信息。
        guard name != nil || !rawFID.isEmpty || !pickcode.isEmpty
                || ownCID != nil else { return nil }

        // 大小只认查证过的 s/file_size/size；aps 文件夹记录没有 s，
        // m/p/fvs 语义未查证（疑似时间/计数类字段），不乱猜，保持 0。
        let size = ["s", "file_size", "size"]
            .compactMap { int64Value(dict[$0]) }
            .first ?? 0
        // 扩展名：e/te 可能是单独返回的扩展名，辅助 isVideo 判定
        // （名字来自 ns 时可能不带扩展名）。
        // 只接受形似扩展名的短字符串（1~5 位字母数字且含字母），
        // 避免 te 若是时间戳之类字段时被误判成文件。
        let extCandidate = (firstString(["e", "te", "ico"]) ?? "")
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let ext = (extCandidate.count <= 5
            && extCandidate.allSatisfy { $0.isLetter || $0.isNumber }
            && extCandidate.contains(where: { $0.isLetter }))
            ? extCandidate : ""
        let ico = (stringValue(dict["ico"]) ?? "").lowercased()
        // 文件夹判定以 fid 为准（115driver 同款）：无 fid 即文件夹。
        // 例外：无 fid 但带明确文件扩展名时按文件处理（个别接口文件
        // 记录可能缺 fid），此时 fid 用 pickcode 兜底（唯一），
        // 再退到 cid，保证去重/播放请求有稳定 id。
        let hasFileExtension = !ext.isEmpty && ext != "folder" && ext != "dir"
        let isDirectory: Bool
        if ico == "folder" || ico == "dir" {
            isDirectory = true
        } else if !rawFID.isEmpty {
            isDirectory = false
        } else {
            isDirectory = !hasFileExtension
        }
        let fid: String
        if !rawFID.isEmpty {
            fid = rawFID
        } else if isDirectory {
            fid = ""
        } else if !pickcode.isEmpty {
            fid = pickcode
        } else {
            fid = ownCID ?? ""
        }
        let parent = firstString(["pid", "parent_id"]) ?? parentCID
        // 115 生成的封面/缩略图：列表接口 u 字段（115driver 同款），
        // 其它接口形态可能是 thumb_url/thumb/v_img/uo 等，
        // 统一走 thumbURL(from:)（含 // 协议相对 URL 补 https:）。
        let thumbURL = isDirectory ? nil : Self.thumbURL(from: dict)
        return DriveItem(
            fid: fid,
            cid: isDirectory ? (ownCID ?? parent) : parent,
            name: name ?? "-",
            size: size,
            pickcode: pickcode,
            isDirectory: isDirectory,
            ext: isDirectory ? "" : ext,
            modifiedAt: Self.modifiedDate(from: dict),
            thumbURL: thumbURL
        )
    }

    /// DriveItem 转 VideoFile（名字可能来自 ns 排序名而不带扩展名，
    /// 补上接口给的扩展名，保证番号提取与播放格式判定正常）。
    static func videoFile(from item: DriveItem, parentCID: String) -> VideoFile {
        let displayName = (item.name as NSString).pathExtension.isEmpty
            && !item.fileExtension.isEmpty
            ? "\(item.name).\(item.fileExtension)"
            : item.name
        return VideoFile(
            fid: item.fid,
            name: displayName,
            size: item.size,
            pickcode: item.pickcode,
            code: CodeExtractor.extract(from: displayName),
            parentCID: parentCID,
            thumbURL: item.thumbURL
        )
    }

    /// 递归扫描目录下全部视频文件。onProgress 回调已扫目录数/已发现视频数。
    func scanVideos(
        rootCID: String,
        onProgress: @escaping (_ directoriesScanned: Int, _ videosFound: Int) -> Void
    ) async throws -> [VideoFile] {
        try await scanVideosDetailed(rootCID: rootCID, onProgress: onProgress).videos
    }

    /// 同 scanVideos，另返回扫过的全部目录（cid+名字）与
    /// 递归收集到的全部字幕文件：增量导入据此记录「已导入」
    /// 文件夹（含子文件夹），并把字幕按同名匹配到视频、
    /// 同步清理扫描不到的旧记录。任一目录列表失败整次
    /// 抛错，调用方据此不做同步清理、不误删。
    func scanVideosDetailed(
        rootCID: String,
        onProgress: @escaping (_ directoriesScanned: Int, _ videosFound: Int) -> Void
    ) async throws -> (videos: [VideoFile],
                       subtitles: [SubtitleFile],
                       directories: [(cid: String, name: String,
                                      parentCID: String?)]) {
        var videos: [VideoFile] = []
        var subtitles: [SubtitleFile] = []
        var directories: [(cid: String, name: String,
                           parentCID: String?)] = []
        var queue: [(cid: String, name: String,
                     parentCID: String?)] = [(rootCID, "", nil)]
        var visited: Set<String> = []
        var scanned = 0
        // 下标推进代替 removeFirst：后者每次搬移整个数组，
        // 目录多时扫描呈平方级变慢。
        var queueIndex = 0

        while queueIndex < queue.count {
            try Task.checkCancellation()
            let current = queue[queueIndex]
            queueIndex += 1
            guard !visited.contains(current.cid) else { continue }
            visited.insert(current.cid)
            directories.append(current)
            let items = try await listAll(cid: current.cid)
            scanned += 1
            for item in items {
                if item.isDirectory {
                    queue.append((item.cid, item.name, current.cid))
                } else if item.isVideo {
                    var video = Self.videoFile(
                        from: item, parentCID: current.cid)
                    video.lastScanRootCID = rootCID
                    videos.append(video)
                } else if item.isSubtitle {
                    subtitles.append(SubtitleFile(
                        fid: item.fid, name: item.name,
                        pickcode: item.pickcode,
                        parentCID: current.cid,
                        lastScanRootCID: rootCID))
                }
            }
            onProgress(scanned, videos.count)
        }
        return (videos, subtitles, directories)
    }

    // MARK: - 播放直链

    /// 按 pickcode 获取文件直链（在线播放用，原画直连不转码）。
    ///
    /// 主路径：POST https://proapi.115.com/app/chrome/downurl?t=<时间戳>，
    /// 表单参数 data = m115 加密({"pickcode": pickcode})，带网页登录
    /// Cookie 与 UA；响应 data 需 m115 解密，解密后为
    /// {<pickcode>: {file_name, file_size, pick_code, url: {url: "https://..."}}}。
    /// 这是 115driver / Alist 的同款做法，网页 Cookie 可用。
    /// 回退：Android 接口 https://proapi.115.com/android/2.0/ufile/download，
    /// 同样 m115 加密（参数名 pick_code），解密后为 {url: "https://..."}；
    /// 该接口不认网页 Cookie，仅作兜底。
    /// - Parameter userAgent: 获取直链用的 UA，播放时必须带同一个（直链绑定 UA）。
    func fetchDownloadURL(pickcode: String, userAgent: String = Pan115Client.userAgent) async throws -> URL {
        guard let cookie, !cookie.isEmpty else { throw Pan115Error.notLoggedIn }
        guard !pickcode.isEmpty else {
            throw Pan115Error.server("该文件没有 pickcode，无法获取播放直链，请重新扫描")
        }
        var errors: [String] = []
        var sawLoginExpired = false
        let attempts: [(endpoint: String, payload: [String: String])] = [
            ("https://proapi.115.com/app/chrome/downurl", ["pickcode": pickcode]),
            ("https://proapi.115.com/android/2.0/ufile/download", ["pick_code": pickcode]),
        ]
        for attempt in attempts {
            do {
                return try await fetchDownloadURL(
                    endpoint: attempt.endpoint, payload: attempt.payload,
                    cookie: cookie, userAgent: userAgent)
            } catch Pan115Error.loginExpired {
                sawLoginExpired = true
                errors.append("登录失效")
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        // 两个接口都明确报登录失效才判定真失效，避免取链失败误导用户。
        if sawLoginExpired && errors.allSatisfy({ $0 == "登录失效" }) {
            throw Pan115Error.loginExpired
        }
        var unique: [String] = []
        for error in errors where !unique.contains(error) { unique.append(error) }
        throw Pan115Error.message("获取播放直链失败：\(unique.joined(separator: "；"))")
    }

    /// 单次取链：m115 加密请求、解密响应、防御性提取直链。
    private func fetchDownloadURL(
        endpoint: String, payload: [String: String],
        cookie: String, userAgent: String
    ) async throws -> URL {
        let key = M115Cipher.generateKey()
        guard let plain = try? JSONSerialization.data(withJSONObject: payload),
              let data = M115Cipher.encode(plain, key: key) else {
            throw Pan115Error.message("直链请求加密失败")
        }
        var components = URLComponents(string: endpoint)!
        components.queryItems = [
            URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))
        ]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        // 必须严格百分号编码：URLComponents.percentEncodedQuery 不编码
        // Base64 里的 '+'，服务端表单解码会把 '+' 变空格，密文损坏后
        // 解不出 pickcode（实测报错「提取码不能为空」）。
        // 115driver 的 resty SetFormData 用 url.Values.Encode，同为严格编码。
        request.httpBody = "data=\(Self.formEncode(data))".data(using: .utf8)

        let (responseData, _) = try await perform(request)
        guard let json = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            throw Pan115Error.message("直链接口响应不是 JSON，接口可能已变更")
        }
        if let state = json["state"] as? Bool, state == false {
            let message = Self.stringValue(json["error"])
                ?? Self.stringValue(json["message"])
                ?? Self.stringValue(json["msg"])
                ?? "未知错误"
            let errno = Self.intValue(json["errno"]) ?? Self.intValue(json["errNo"]) ?? 0
            if errno == 99 || errno == 990001
                || message.contains("登录") || message.lowercased().contains("login") {
                throw Pan115Error.loginExpired
            }
            throw Pan115Error.message(message)
        }
        guard let encoded = Self.stringValue(json["data"]), !encoded.isEmpty,
              let decrypted = M115Cipher.decode(encoded, key: key),
              let decoded = try? JSONSerialization.jsonObject(with: decrypted) as? [String: Any] else {
            throw Pan115Error.message("直链接口响应解密失败，接口可能已变更")
        }
        guard let urlString = Self.extractDownloadURLString(from: decoded),
              let url = URL(string: urlString),
              url.scheme == "https" || url.scheme == "http" else {
            throw Pan115Error.message("直链接口未返回可用地址，可能需要 115 会员或文件已删除")
        }
        return url
    }

    /// 防御性提取直链：兼容 chrome 解密后的
    /// {<pickcode>: {url: {url}}} 与 Android 的 {url} 等结构。
    private static func extractDownloadURLString(from json: [String: Any]) -> String? {
        func urlString(in dict: [String: Any]) -> String? {
            if let nested = dict["url"] as? [String: Any],
               let value = stringValue(nested["url"]), value.hasPrefix("http") {
                return value
            }
            for key in ["url", "download_url", "down_url", "link"] {
                if let value = stringValue(dict[key]), value.hasPrefix("http") {
                    return value
                }
            }
            return nil
        }
        if let value = urlString(in: json) { return value }
        // chrome/downurl 解密后顶层是 pickcode -> 文件信息 的映射。
        for value in json.values {
            if let dict = value as? [String: Any], let found = urlString(in: dict) {
                return found
            }
        }
        return nil
    }

    // MARK: - 基础请求

    private func getJSON(url: URL, cookie: String?, handleCookies: Bool = true) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = handleCookies
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        if let cookie, !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        let (data, _) = try await perform(request)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Pan115Error.server("响应不是 JSON，接口可能已变更")
        }
        return json
    }

    /// 全部 115 请求走全局闸门串行+限速；GET 类请求遇
    /// 网络抖动/429/503 时退避重试（1 秒、2.5 秒，最多
    /// 2 次），POST（登录兑换/取直链）不自动重试，
    /// 避免重复提交。登录态复用见 LibraryStore.loginWithCookie。
    private func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let isGET = (request.httpMethod ?? "GET") == "GET"
        var attempt = 0
        while true {
            await Pan115RequestGate.shared.acquire()
            var gateReleased = false
            do {
                if Task.isCancelled {
                    await Pan115RequestGate.shared.release()
                    gateReleased = true
                    throw CancellationError()
                }
                let result = try await URLSession.shared.data(for: request)
                await Pan115RequestGate.shared.release()
                gateReleased = true
                if isGET, attempt < 2,
                   let http = result.1 as? HTTPURLResponse,
                   http.statusCode == 429 || http.statusCode == 503 {
                    attempt += 1
                    try await Task.sleep(nanoseconds:
                        attempt == 1 ? 1_000_000_000 : 2_500_000_000)
                    continue
                }
                return result
            } catch is CancellationError {
                if !gateReleased {
                    await Pan115RequestGate.shared.release()
                }
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                if !gateReleased {
                    await Pan115RequestGate.shared.release()
                }
                throw CancellationError()
            } catch {
                if !gateReleased {
                    await Pan115RequestGate.shared.release()
                }
                if isGET, attempt < 2,
                   let urlError = error as? URLError,
                   [.timedOut, .networkConnectionLost,
                    .cannotConnectToHost].contains(urlError.code) {
                    attempt += 1
                    try await Task.sleep(nanoseconds:
                        attempt == 1 ? 1_000_000_000 : 2_500_000_000)
                    continue
                }
                throw Pan115Error.network(error.localizedDescription)
            }
        }
    }

    /// application/x-www-form-urlencoded 严格编码（仅保留字母数字与 -_.~）。
    static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    // MARK: - 字段转换

    static func stringValue(_ value: Any?) -> String? {
        switch value {
        case let string as String: return string
        case let number as NSNumber: return number.stringValue
        default: return nil
        }
    }

    static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber: return number.intValue
        case let string as String: return Int(string)
        default: return nil
        }
    }

    static func int64Value(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber: return number.int64Value
        case let string as String: return Int64(string.replacingOccurrences(of: ",", with: ""))
        default: return nil
        }
    }
}
