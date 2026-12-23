import Foundation
import CryptoKit

/// JavDB App JSON API 客户端（替代网页刮削，失败时由上层回退网页版）。
///
/// 接口依据开源 MIT 项目 FlanChanXwO/javdb-cli 公开源码：
/// - Host：镜像 https://jdforrepam.com（默认），主站 https://javdb.com 兜底
/// - 签名 X-JD v2：待签串 8 行以单个换行连接（无末尾换行）
///   JD2 / METHOD / path / urlencoded query / sha256hex(body) / ts / nonce / id
///   用 HMAC-SHA256 以 device_secret（登记设备时为公开 AppKey）签名，
///   请求头 x-jd-ts / x-jd-nonce / x-jd-sign，登记设备带 x-jd-key，
///   已登记设备带 x-jd-device。
/// - 设备登记：POST /api/v2/devices（空 body，AppKey 签名），
///   返回 device_id / device_secret，持久化复用；DeviceExpired 时重新登记一次。
/// - 搜索：GET /api/v2/search?q=<番号>&page=1&limit=100（zone=all 不带 movie_type）
/// - 详情：GET /api/v4/movies/<id>
/// - 公共参数：app_channel/app_version/app_version_number/platform/system_version/
///   device_model/device_name/device_uuid，随 query 一起签名（参数按 key 排序编码，
///   与 Go url.Values.Encode 一致）。
/// - 响应信封：{success, action, message, data}。
///
/// 账号登录（javdb-cli auth 实现）：
/// - 验证码：POST /api/v1/auth/captcha（无参数），返回 captcha_type=image、
///   captcha_key、image（base64）、expires_in；验证码与线路/设备绑定，
///   登录必须沿用获取验证码的同一 host，且只提交一次。
/// - 登录：POST /api/v1/sessions，表单 username/password/captcha_key/captcha
///   （含公共参数一起签名），返回 data.token（或 data.user.token）。
/// - 后续请求带 authorization: Bearer <token>；token 存 Keychain，
///   密码只用于登录请求、不落盘。token 被拒时清除并提示重新登录。
actor JavDBAPIClient {
    static let shared = JavDBAPIClient()

    // 公开应用标识（javdb-cli 源码中的 AppKeyID/AppKey，登记匿名设备用）。
    private static let appKeyID = "zgderkluz0"
    private static let appKey = "e1184d85e8e82e466ecc6d6932462eeae0ef6856f15288222234d107b1f812b6"
    private static let hosts = ["https://jdforrepam.com", "https://javdb.com"]
    private static let userAgent = "Dart/3.14 (dart:io)"

    private var deviceID: String?
    private var deviceSecret: String?
    private var deviceUUID: String
    private var currentHost: String
    /// JavDB 账号 token（JWT），存 Keychain；nil 表示未登录。
    private var authToken: String?
    /// 获取验证码时用的 host，登录必须沿用同一线路。
    private var captchaHost: String?

    init() {
        let defaults = UserDefaults.standard
        deviceID = defaults.string(forKey: "javdbDeviceID")
        deviceSecret = defaults.string(forKey: "javdbDeviceSecret")
        if let saved = defaults.string(forKey: "javdbDeviceUUID"), !saved.isEmpty {
            deviceUUID = saved
        } else {
            deviceUUID = UUID().uuidString.lowercased()
            defaults.set(deviceUUID, forKey: "javdbDeviceUUID")
        }
        currentHost = defaults.string(forKey: "javdbAPIHost") ?? Self.hosts[0]
        authToken = KeychainStore.load(account: "javdb-token")
    }

    // MARK: - JavDB 账号登录

    var isLoggedIn: Bool { !(authToken ?? "").isEmpty }
    var loggedInUsername: String? { UserDefaults.standard.string(forKey: "javdbUsername") }

    struct LoginCaptcha {
        let key: String
        let imageData: Data
        let expiresIn: Int
    }

    /// 获取图形验证码。传输失败时可换 host 重试（验证码尚未消费）；
    /// 成功后记住 host，登录时沿用。
    func fetchLoginCaptcha() async throws -> LoginCaptcha {
        var lastError: Error?
        let orderedHosts = [currentHost] + Self.hosts.filter { $0 != currentHost }
        for host in orderedHosts {
            do {
                let data = try await requestOnce(
                    host: host, method: "POST", path: "/api/v1/auth/captcha", params: [:])
                guard Self.stringValue(data["captcha_type"]) == "image",
                      let key = Self.stringValue(data["captcha_key"]), !key.isEmpty,
                      var image = Self.stringValue(data["image"]), !image.isEmpty else {
                    throw JavDBAPIError.server("验证码返回不完整，请刷新重试")
                }
                if let comma = image.firstIndex(of: ","), image.hasPrefix("data:") {
                    image = String(image[image.index(after: comma)...])
                }
                guard let imageData = Data(base64Encoded: image) else {
                    throw JavDBAPIError.server("验证码图片解码失败，请刷新重试")
                }
                captchaHost = host
                if host != currentHost {
                    currentHost = host
                    UserDefaults.standard.set(host, forKey: "javdbAPIHost")
                }
                return LoginCaptcha(
                    key: key, imageData: imageData,
                    expiresIn: Self.intValue(data["expires_in"]) ?? 300)
            } catch let error as JavDBAPIError {
                lastError = error
                switch error {
                case .blocked, .network: continue
                default: throw error
                }
            }
        }
        throw lastError ?? JavDBAPIError.network("所有 JavDB API host 均不可达")
    }

    /// 账号密码 + 验证码登录。沿用验证码 host、只提交一次（验证码一次性消费），
    /// 成功后 token 存 Keychain、用户名存 UserDefaults；密码不落盘。
    func login(username: String, password: String,
               captchaKey: String, captcha: String) async throws {
        let host = captchaHost ?? currentHost
        let data: [String: Any]
        do {
            data = try await requestOnce(
                host: host, method: "POST", path: "/api/v1/sessions",
                params: ["username": username, "password": password,
                         "captcha_key": captchaKey, "captcha": captcha])
        } catch JavDBAPIError.signatureRejected {
            // javdb-cli 以 UpgradeRequired 表示服务端要求验证码登录；
            // 已带验证码仍被拒，多为验证码过期/错误，刷新后重试。
            throw JavDBAPIError.server("验证码可能已过期或输入错误，请刷新验证码后重试")
        }
        var token = Self.stringValue(data["token"]) ?? ""
        if token.isEmpty, let user = data["user"] as? [String: Any] {
            token = Self.stringValue(user["token"]) ?? ""
        }
        if token.isEmpty { token = Self.stringValue(data["jwt"]) ?? "" }
        guard !token.isEmpty else {
            throw JavDBAPIError.server("登录响应没有 token，请重试")
        }
        authToken = token
        KeychainStore.save(token, account: "javdb-token")
        UserDefaults.standard.set(username, forKey: "javdbUsername")
        captchaHost = nil
    }

    func logout() {
        authToken = nil
        captchaHost = nil
        KeychainStore.delete(account: "javdb-token")
        UserDefaults.standard.removeObject(forKey: "javdbUsername")
    }

    // MARK: - 对外：按番号刮削

    /// 按番号搜索并取详情。番号格式容错：大小写不敏感、忽略连字符等分隔符；
    /// 原番号搜不到时再试去连字符/补连字符变体。
    func scrape(code: String) async throws -> MovieMetadata {
        let variants = Self.codeVariants(code)
        var lastNotFound: Error?
        for variant in variants {
            do {
                let movies = try await searchMovies(keyword: variant)
                guard let id = Self.resolveMovieID(in: movies, number: code) else {
                    lastNotFound = JavDBAPIError.notFound(code)
                    continue
                }
                let fields = try await movieDetail(id: id)
                // 详情二次校验：详情 number 归一化后必须与文件番号完全相等，
                // 不相等宁可失败也不挂错封面。
                if let detailNumber = Self.stringValue(fields["number"]),
                   !detailNumber.isEmpty,
                   CodeExtractor.normalizeKey(detailNumber) != CodeExtractor.normalizeKey(code) {
                    throw JavDBAPIError.mismatch(
                        "目标番号 \(code)，详情番号 \(detailNumber)")
                }
                var metadata = Self.parseMetadata(fields: fields, code: code)
                // 详情 actors 里没带头像时，按主演 actor id 再查演员
                // 详情补头像（女优页大头照靠它）；查不到不影响刮削结果。
                if (metadata.leadActressAvatarURL ?? "").isEmpty,
                   let lead = metadata.leadActress,
                   let actorID = Self.leadActorID(in: fields, leadName: lead),
                   let avatar = await fetchActorAvatarURL(actorID: actorID) {
                    metadata.leadActressAvatarURL = avatar
                }
                return metadata
            } catch let error as JavDBAPIError {
                if case .notFound = error {
                    lastNotFound = error
                    continue
                }
                throw error
            }
        }
        throw lastNotFound ?? JavDBAPIError.notFound(code)
    }

    /// 番号变体：原样大写、去分隔符、字母与数字间补连字符。去重保序。
    static func codeVariants(_ code: String) -> [String] {
        let upper = code.uppercased().trimmingCharacters(in: .whitespaces)
        var result: [String] = []
        func add(_ value: String) {
            if !value.isEmpty, !result.contains(value) { result.append(value) }
        }
        add(upper)
        let alnum = upper.filter { $0.isLetter || $0.isNumber }
        add(alnum)
        // ABC123 -> ABC-123；FC2PPV1234567 这类多段番号不强行补。
        if let match = alnum.range(of: #"^([A-Z]+)([0-9]+)$"#, options: .regularExpression) {
            let letters = alnum[match].prefix(while: { $0.isLetter })
            let digits = alnum[match].dropFirst(letters.count)
            add("\(letters)-\(digits)")
        }
        return result
    }

    /// 精确匹配优先，其次忽略分隔符的等价匹配；多义时不乱选。
    static func resolveMovieID(in movies: [[String: Any]], number: String) -> String? {
        let want = number.uppercased()
        let wantKey = CodeExtractor.normalizeKey(number)
        var exact: String?
        var equivalent: String?
        for movie in movies {
            guard let id = stringValue(movie["id"]), !id.isEmpty else { continue }
            let candidate = (stringValue(movie["number"]) ?? "").uppercased()
            if candidate == want {
                if let exact, exact != id { return nil }
                exact = id
            } else if CodeExtractor.normalizeKey(candidate) == wantKey {
                if let equivalent, equivalent != id { return nil }
                equivalent = id
            }
        }
        return exact ?? equivalent
    }

    // MARK: - 接口

    private func searchMovies(keyword: String) async throws -> [[String: Any]] {
        let data = try await request(
            method: "GET", path: "/api/v2/search",
            params: ["q": keyword, "page": "1", "limit": "100"]
        )
        // data.movies 为影片数组（PagePayload 按键读取）。
        if let movies = data["movies"] as? [[String: Any]] { return movies }
        if let nested = data["data"] as? [String: Any],
           let movies = nested["movies"] as? [[String: Any]] { return movies }
        return []
    }

    private func movieDetail(id: String) async throws -> [String: Any] {
        let data = try await request(method: "GET", path: "/api/v4/movies/\(id)", params: [:])
        if let movie = data["movie"] as? [String: Any] { return movie }
        return data
    }

    /// 从详情 actors 里找主演（已过滤后的第一位女性）对应的 actor id。
    static func leadActorID(in fields: [String: Any],
                            leadName: String) -> String? {
        for key in ["actors", "actresses", "actor", "actress",
                    "casts", "cast", "stars", "performers"] {
            guard let array = fields[key] as? [[String: Any]] else { continue }
            for object in array {
                let name = ["name", "actor_name", "title"]
                    .compactMap { stringValue(object[$0]) }.first?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard name == leadName else { continue }
                for idKey in ["id", "actor_id", "uid"] {
                    if let id = stringValue(object[idKey]), !id.isEmpty {
                        return id
                    }
                }
            }
        }
        return nil
    }

    /// 按 actor id 查演员详情补头像 URL。接口形状防御式解析
    /// （data 本体 / data.actor / data.entity），任一路径成功即返回；
    /// 全部失败返回 nil，不影响影片刮削本身。
    private func fetchActorAvatarURL(actorID: String) async -> String? {
        for path in ["/api/v1/actors/\(actorID)",
                     "/api/v4/actors/\(actorID)",
                     "/api/v1/actor/\(actorID)"] {
            guard let data = try? await request(
                method: "GET", path: path, params: [:]) else { continue }
            let containers: [[String: Any]] = [
                data,
                data["actor"] as? [String: Any] ?? [:],
                data["entity"] as? [String: Any] ?? [:],
                data["data"] as? [String: Any] ?? [:],
            ]
            for container in containers where !container.isEmpty {
                for key in ["avatar_url", "avatarUrl", "avatar",
                            "image_url", "image", "thumb_url",
                            "photo_url", "head_url", "cover_url"] {
                    if let value = Self.stringValue(container[key])?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       !value.isEmpty,
                       let normalized = Self.normalizedImageURL(value) {
                        return normalized
                    }
                }
            }
        }
        return nil
    }

    // MARK: - 签名请求

    /// 发起一次签名请求，返回信封 data（对象）。传输失败时换下一个 host 重试；
    /// DeviceExpired 时重新登记设备后重放一次。
    private func request(method: String, path: String,
                         params: [String: String]) async throws -> [String: Any] {
        var lastError: Error?
        // 当前 host 优先，其余 host 兜底（被墙/镜像失效时自动切换）。
        let orderedHosts = [currentHost] + Self.hosts.filter { $0 != currentHost }
        for host in orderedHosts {
            do {
                let data = try await requestOnce(host: host, method: method, path: path, params: params)
                if host != currentHost {
                    currentHost = host
                    UserDefaults.standard.set(host, forKey: "javdbAPIHost")
                }
                return data
            } catch let error as JavDBAPIError {
                lastError = error
                // 业务错误（无结果/需登录/签名被拒）换 host 也没用，直接抛。
                switch error {
                case .loginRequired(let detail):
                    // 已登录却被拒 = token 失效：清除 token，提示重新登录。
                    if isLoggedIn {
                        logout()
                        throw JavDBAPIError.loginRequired(
                            "登录已失效（\(detail)），请到「设置 → JavDB 账号」重新登录")
                    }
                    throw JavDBAPIError.loginRequired(
                        "\(detail)。请先到「设置 → JavDB 账号」登录后再刮削")
                case .notFound, .mismatch, .signatureRejected, .server:
                    throw error
                case .blocked, .network:
                    continue
                }
            }
        }
        throw lastError ?? JavDBAPIError.network("所有 JavDB API host 均不可达")
    }

    private func requestOnce(host: String, method: String, path: String,
                             params: [String: String]) async throws -> [String: Any] {
        do {
            return try await signedRequest(host: host, method: method, path: path, params: params)
        } catch JavDBAPIError.server(let action) where action == "DeviceExpired" {
            // 设备被服务端判定失效：清掉凭据重新登记，再重放一次。
            deviceID = nil
            deviceSecret = nil
            UserDefaults.standard.removeObject(forKey: "javdbDeviceID")
            UserDefaults.standard.removeObject(forKey: "javdbDeviceSecret")
            return try await signedRequest(host: host, method: method, path: path, params: params)
        }
    }

    private func signedRequest(host: String, method: String, path: String,
                               params: [String: String]) async throws -> [String: Any] {
        let creds = try await deviceCredentials(host: host)
        var allParams = publicParams()
        for (key, value) in params where !value.isEmpty { allParams[key] = value }
        let query = Self.encodeQuery(allParams)
        let body = method == "POST" ? Data(query.utf8) : Data()
        let signedQuery = method == "POST" ? "" : query

        var urlString = host + path
        if method != "POST", !query.isEmpty { urlString += "?" + query }
        guard let url = URL(string: urlString) else {
            throw JavDBAPIError.network("URL 无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        if method == "POST" {
            request.httpBody = body
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        applySignature(to: &request, id: creds.id, secret: creds.secret,
                       method: method, path: path, query: signedQuery, body: body)
        request.setValue(creds.id, forHTTPHeaderField: "x-jd-device")
        // 已登录带 Bearer token；验证码/登录请求本身不带旧 token。
        if let authToken, !authToken.isEmpty,
           path != "/api/v1/auth/captcha", path != "/api/v1/sessions" {
            request.setValue("Bearer \(authToken)", forHTTPHeaderField: "authorization")
        }
        return try await perform(request)
    }

    /// 匿名设备登记：POST /api/v2/devices，空 body，公开 AppKey 签名。
    private func deviceCredentials(host: String) async throws -> (id: String, secret: String) {
        if let deviceID, let deviceSecret, !deviceID.isEmpty, !deviceSecret.isEmpty {
            return (deviceID, deviceSecret)
        }
        let path = "/api/v2/devices"
        guard let url = URL(string: host + path) else {
            throw JavDBAPIError.network("URL 无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        applySignature(to: &request, id: Self.appKeyID, secret: Self.appKey,
                       method: "POST", path: path, query: "", body: Data())
        request.setValue(Self.appKeyID, forHTTPHeaderField: "x-jd-key")

        let data = try await perform(request)
        guard let id = Self.stringValue(data["device_id"]),
              let secret = Self.stringValue(data["device_secret"]),
              !id.isEmpty, !secret.isEmpty else {
            throw JavDBAPIError.signatureRejected("设备登记返回不完整凭据")
        }
        deviceID = id
        deviceSecret = secret
        UserDefaults.standard.set(id, forKey: "javdbDeviceID")
        UserDefaults.standard.set(secret, forKey: "javdbDeviceSecret")
        return (id, secret)
    }

    private func applySignature(to request: inout URLRequest, id: String, secret: String,
                                method: String, path: String, query: String, body: Data) {
        let ts = Int64(Date().timeIntervalSince1970)
        let nonce = Self.randomNonce()
        let bodyHash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let message = ["JD2", method, path, query, bodyHash, String(ts), nonce, id]
            .joined(separator: "\n")
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(message.utf8), using: SymmetricKey(data: Data(secret.utf8)))
        let sign = mac.map { String(format: "%02x", $0) }.joined()
        request.setValue(String(ts), forHTTPHeaderField: "x-jd-ts")
        request.setValue(nonce, forHTTPHeaderField: "x-jd-nonce")
        request.setValue(sign, forHTTPHeaderField: "x-jd-sign")
        request.setValue("zh-CN", forHTTPHeaderField: "accept-language")
        request.setValue(Self.userAgent, forHTTPHeaderField: "user-agent")
    }

    private static func randomNonce() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    private func publicParams() -> [String: String] {
        [
            "app_channel": "official",
            "app_version": "1.9.44",
            "app_version_number": "10944",
            "platform": "android",
            "system_version": "13",
            "device_model": "Pixel 6",
            "device_name": "Pixel",
            "device_uuid": deviceUUID
        ]
    }

    /// 与 Go url.Values.Encode 一致：按 key 排序，空格编为 +，其余百分号编码。
    static func encodeQuery(_ params: [String: String]) -> String {
        params.keys.sorted().map { key in
            "\(escape(key))=\(escape(params[key] ?? ""))"
        }.joined(separator: "&")
    }

    private static func escape(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed)?
            .replacingOccurrences(of: "%20", with: "+") ?? value
    }

    // MARK: - 响应信封

    private func perform(_ request: URLRequest) async throws -> [String: Any] {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw JavDBAPIError.network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            if status == 403 || status == 429 {
                throw JavDBAPIError.blocked("HTTP \(status)，可能被墙或触发风控")
            }
            throw JavDBAPIError.network("HTTP \(status)，响应不是 JSON")
        }
        let success: Bool
        switch json["success"] {
        case let value as Bool: success = value
        case let value as NSNumber: success = value.doubleValue != 0
        case let value as String: success = value == "1" || value.lowercased() == "true"
        default: success = json["data"] != nil
        }
        if !success {
            let action = Self.stringValue(json["action"]) ?? ""
            let message = Self.stringValue(json["message"]) ?? ""
            switch action {
            case "JWTVerificationError", "Unauthorized", "LoginRequired",
                 "TokenInvalid", "TokenExpired":
                throw JavDBAPIError.loginRequired(message.isEmpty ? action : message)
            case "UpgradeRequired":
                throw JavDBAPIError.signatureRejected("服务端要求升级 App（签名方案可能已变更）")
            case "DeviceExpired":
                throw JavDBAPIError.server(action)
            default:
                if status == 403 || status == 429 {
                    throw JavDBAPIError.blocked("HTTP \(status) \(message)")
                }
                throw JavDBAPIError.server(message.isEmpty ? (action.isEmpty ? "HTTP \(status)" : action) : message)
            }
        }
        if let object = json["data"] as? [String: Any] { return object }
        return [:]
    }

    // MARK: - 详情字段解析（防御性多键名）

    static func parseMetadata(fields: [String: Any], code: String) -> MovieMetadata {
        func names(_ keys: [String]) -> [String] {
            for key in keys {
                if let array = fields[key] as? [[String: Any]] {
                    let values = array.compactMap { stringValue($0["name"]) }
                        .filter { !$0.isEmpty }
                    if !values.isEmpty { return values }
                }
                if let array = fields[key] as? [String], !array.isEmpty { return array }
                if let single = stringValue(fields[key]), !single.isEmpty { return [single] }
                if let object = fields[key] as? [String: Any],
                   let name = stringValue(object["name"]), !name.isEmpty { return [name] }
            }
            return []
        }
        func firstString(_ keys: [String]) -> String? {
            for key in keys {
                if let value = stringValue(fields[key]), !value.isEmpty { return value }
                if let object = fields[key] as? [String: Any],
                   let name = stringValue(object["name"]), !name.isEmpty { return name }
            }
            return nil
        }

        // 女优：actors 混有男优（如鮫島），必须按性别过滤，只存女性，
        // 主演即过滤后第一个。性别字段依据：JavDB App API 的 actors[]
        // 带 gender 字段（公开 API 文档 ANDonekey/javapi 列明的字段表），
        // 且为数字型 0 = 女性、1 = 男性（开源项目 armgit/peach 的
        // actor_gender 实现与测试明确断言 0→female、1→male，其余未知）。
        // 旧代码只认字符串 female/male，数字 gender 经 stringValue 变成
        // "0"/"1" 后落入未知，过滤整体失效，男优因此混入。
        func genderClass(_ object: [String: Any]) -> Int {
            // 1 = 女性，-1 = 男性，0 = 未知。
            for key in ["is_female", "isFemale", "female"] {
                if let value = object[key] as? Bool { return value ? 1 : -1 }
            }
            for key in ["is_male", "isMale", "male"] {
                if let value = object[key] as? Bool { return value ? -1 : 1 }
            }
            for key in ["gender", "sex", "gender_type", "actor_gender",
                        "symbol", "gender_symbol", "sex_symbol"] {
                guard let raw = object[key] else { continue }
                // 数字型 gender：0 女 / 1 男。布尔值不是性别编码，
                // 须排除 __NSCFBoolean，避免 true/false 被当 1/0。
                if let number = raw as? NSNumber,
                   CFGetTypeID(number) != CFBooleanGetTypeID() {
                    if number.doubleValue == 0 { return 1 }
                    if number.doubleValue == 1 { return -1 }
                    continue
                }
                guard let string = raw as? String else { continue }
                let value = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if ["female", "f", "woman", "women", "女", "女性", "女优", "女優",
                    "♀", "0"].contains(value) { return 1 }
                if ["male", "m", "man", "men", "男", "男性", "男优", "男優",
                    "♂", "1"].contains(value) { return -1 }
            }
            return 0
        }
        /// 主演女优头像：actors 对象里的 avatar_url 等字段，防御式多键名
        /// （含驼峰写法与 avatar 为嵌套对象 {url: ...} 的形状）。
        /// javdb-cli 的 actors 结构以 avatar_url 为准，其余为镜像/旧接口兜底。
        func avatarURL(of object: [String: Any]) -> String? {
            for key in ["avatar_url", "avatarUrl", "avatar", "image_url",
                        "imageUrl", "image", "thumb_url", "thumbnail_url",
                        "photo_url", "photo", "head_url", "headshot_url",
                        "profile_image_url", "small_avatar_url",
                        "large_avatar_url", "cover_url"] {
                if let value = stringValue(object[key])?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !value.isEmpty {
                    return Self.normalizedImageURL(value)
                }
                if let nested = object[key] as? [String: Any] {
                    for nestedKey in ["url", "src", "href", "large", "small"] {
                        if let value = stringValue(nested[nestedKey])?
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                           !value.isEmpty {
                            return Self.normalizedImageURL(value)
                        }
                    }
                }
            }
            return nil
        }
        /// 女优名单 + 主演（名单第一个）头像，头像与主演严格对应，
        /// 不拿其他演员（尤其男优）的头像凑数。
        func actressInfo() -> (names: [String], leadAvatarURL: String?) {
            for key in ["actors", "actresses", "actor", "actress",
                        "casts", "cast", "stars", "performers"] {
                if let array = fields[key] as? [[String: Any]] {
                    let entries: [(name: String, gender: Int, avatar: String?)] =
                        array.compactMap { object in
                            let rawName = ["name", "actor_name", "title"]
                                .compactMap { stringValue(object[$0]) }
                                .first
                            guard let name = rawName?
                                .trimmingCharacters(in: .whitespacesAndNewlines),
                                  !name.isEmpty else { return nil }
                            return (name, genderClass(object),
                                    avatarURL(of: object))
                        }
                    if entries.isEmpty { continue }
                    // 只要该名单带任一性别信息，就只保留明确女性：
                    // 未标注者可能是男优，宁可丢弃也不混入分类。
                    // 头像取过滤后第一个女性（主演）本人的，不错位凑数。
                    if entries.contains(where: { $0.gender != 0 }) {
                        let females = entries.filter { $0.gender == 1 }
                        if !females.isEmpty {
                            return (females.map(\.name), females.first?.avatar)
                        }
                        continue // 全为男性，换下一个键名再找女优名单
                    }
                    // 整份名单无性别信息（镜像/旧接口）：原样保留，
                    // 否则会把真女优也丢光。
                    return (entries.map(\.name), entries.first?.avatar)
                }
                if let array = fields[key] as? [String] {
                    let values = array
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    if !values.isEmpty { return (values, nil) }
                }
                if let single = stringValue(fields[key])?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !single.isEmpty { return ([single], nil) }
                if let object = fields[key] as? [String: Any],
                   let name = stringValue(object["name"])?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !name.isEmpty, genderClass(object) != -1 {
                    return ([name], avatarURL(of: object))
                }
            }
            return ([], nil)
        }

        let number = firstString(["number"]) ?? code
        var title = firstString(["title"]) ?? number
        if !title.uppercased().hasPrefix(number.uppercased()) {
            title = "\(number) \(title)"
        }
        var durationText = firstString(["duration_text", "duration_str"])
        if durationText == nil, let minutes = intValue(fields["duration"]), minutes > 0 {
            durationText = "\(minutes) 分钟"
        }
        var rating = firstString(["score", "rating", "rate"])
        if let ratingValue = rating, let number = Double(ratingValue), number > 0 {
            rating = String(format: "%.2f", number)
        } else if rating != nil, Double(rating!) == nil {
            // 非数字评分原样保留
        } else {
            rating = nil
        }

        let actress = actressInfo()
        return MovieMetadata(
            code: code,
            title: title,
            coverURL: Self.normalizedImageURL(firstString(["cover_url", "cover", "image_url", "thumb_url"])),
            thumbURL: Self.normalizedImageURL(firstString(["thumb_url"])),
            actresses: actress.names,
            releaseDate: firstString(["release_date", "date", "released_at"]),
            duration: durationText,
            maker: firstString(["maker", "studio", "producer", "label"]),
            series: firstString(["series"]),
            tags: names(["tags", "genres", "categories", "tag"]),
            rating: rating,
            detailURL: "https://javdb.com/search?q=\(code)&f=all",
            scrapedAt: Date(),
            leadActressAvatarURL: actress.leadAvatarURL
        )
    }

    /// 封面地址规范化：协议相对 // 补 https，相对路径拼镜像 host。
    static func normalizedImageURL(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        if value.hasPrefix("//") { value = "https:" + value }
        else if value.hasPrefix("/") { value = "https://jdforrepam.com" + value }
        return value
    }

    static func stringValue(_ value: Any?) -> String? {
        switch value {
        case let string as String: return string
        case let number as NSNumber:
            // 整数 id 不带小数点（与 javdb-cli sourceID 一致）。
            if number.doubleValue == Double(number.int64Value) {
                return String(number.int64Value)
            }
            return number.stringValue
        default: return nil
        }
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber: return number.intValue
        case let string as String: return Int(string)
        default: return nil
        }
    }
}

enum JavDBAPIError: LocalizedError {
    case notFound(String)
    case mismatch(String)
    case loginRequired(String)
    case signatureRejected(String)
    case blocked(String)
    case network(String)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .notFound(let code):
            return "API 无结果：JavDB 未找到番号 \(code)"
        case .mismatch(let detail):
            return "番号不匹配，已丢弃刮削结果：\(detail)"
        case .loginRequired(let detail):
            return "API 需要 JavDB 账号登录：\(detail)"
        case .signatureRejected(let detail):
            return "API 签名被拒：\(detail)"
        case .blocked(let detail):
            return "API 访问受限（可能被墙/风控）：\(detail)"
        case .network(let detail):
            return "API 网络错误：\(detail)"
        case .server(let detail):
            return "API 服务端错误：\(detail)"
        }
    }
}
