import Foundation

/// 多数据源兜底刮削：JavDB（API+网页）失败后依次尝试，
/// 任一成功且番号严格一致才采用。全部为公开网页解析（开 VPN 即可），
/// 不逆向付费服务、不绕过登录/付费墙；被反爬拦下就如实报原因并换下一源。
///
/// 选源依据（2026-12 调研，参考 javsp/metatube/Javinizer 等开源刮削器
/// 公开的站点清单与 URL 规律，解析代码为本项目自写）：
/// 聚合/目录系：
/// - JavBus：番号直达详情页 `javbus.com/{CODE}`，封面/女优/片商齐全；
///   封面需同源 Referer。
/// - JAV321：DMM/FANZA 目录镜像，POST 番号搜索跳详情，品番可严格校验。
/// - R18.dev：FANZA 目录的 JSON 接口（dvd_id 直达），字段最规整。
/// - MissAV：番号即 URL slug 直达，中文信息面板；偶有 Cloudflare。
/// - JavMenu / JavGuru / AVBase：聚合站，站内搜索后进详情页严格校验；
///   AVBase 偶有 Cloudflare，拦下即跳过。
/// 厂商/发售系（官网直达，覆盖自家及合作厂牌）：
/// - FANZA/DMM 官网：content_id（abc00123 形式）直达详情，
///   带年龄确认 cookie；地区锁时如实失败、换下一源。
/// - MGStage：`mgstage.com/product/product_detail/{CODE}/`，
///   带 adc=1 年龄确认 cookie，素人/企画系覆盖好。
/// - Prestige 官网：站内搜索番号进商品页（ABP/ABW 等自家厂牌）。
///   S1/MOODYZ/IdeaPocket 等大厂作品在 FANZA/R18.dev 目录内，
///   由上面两源覆盖，不再逐厂重复接。
/// 无码系官网（仅对应番号格式才尝试，不浪费请求）：
/// - Tokyo-Hot（n/k 编号）、一本道 1pondo、加勒比 Caribbeancom
///   （日期编号）、HEYZO（HEYZO-编号）。
/// - FC2 官方：仅 FC2-PPV 番号，`adult.contents.fc2.com/article/{id}`。
/// 未选：JavLibrary（Cloudflare 强验证）、AVMOO（域名频繁更换）。
enum FallbackSource: String, CaseIterable {
    case javbus
    case jav321
    case r18dev
    case fanza
    case mgstage
    case prestige
    case missav
    case javmenu
    case javguru
    case avbase
    case tokyohot
    case onepondo
    case caribbean
    case heyzo
    case fc2

    var displayName: String {
        switch self {
        case .javbus: return "JavBus"
        case .jav321: return "JAV321"
        case .r18dev: return "R18.dev"
        case .fanza: return "FANZA/DMM 官网"
        case .mgstage: return "MGStage 官网"
        case .prestige: return "Prestige 官网"
        case .missav: return "MissAV"
        case .javmenu: return "JavMenu"
        case .javguru: return "JavGuru"
        case .avbase: return "AVBase"
        case .tokyohot: return "Tokyo-Hot 官网"
        case .onepondo: return "一本道 1pondo"
        case .caribbean: return "加勒比 Caribbeancom"
        case .heyzo: return "HEYZO 官网"
        case .fc2: return "FC2 官方"
        }
    }

    var defaultsKey: String { "source_\(rawValue)_enabled" }

    /// 设置页开关，默认全开。
    var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }

    /// 该源是否适用于此番号：无码系/FC2 只认自家编号格式，
    /// 有码目录/厂商源只认标准番号，避免对每个文件无谓地逐站试错。
    func applies(to code: String) -> Bool {
        switch self {
        case .fc2:
            return FallbackScrapers.fc2ArticleID(from: code) != nil
        case .tokyohot:
            return FallbackScrapers.tokyoHotID(from: code) != nil
        case .onepondo:
            return FallbackScrapers.dateCodeID(from: code, prefixes: ["1PONDO"]) != nil
        case .caribbean:
            return FallbackScrapers.dateCodeID(from: code, prefixes: ["CARIB"]) != nil
        case .heyzo:
            return FallbackScrapers.heyzoID(from: code) != nil
        default:
            return FallbackScrapers.standardParts(from: code) != nil
        }
    }

    func scrape(code: String) async throws -> MovieMetadata {
        switch self {
        case .javbus: return try await FallbackScrapers.scrapeJavBus(code: code)
        case .jav321: return try await FallbackScrapers.scrapeJav321(code: code)
        case .r18dev: return try await FallbackScrapers.scrapeR18Dev(code: code)
        case .fanza: return try await FallbackScrapers.scrapeFanza(code: code)
        case .mgstage: return try await FallbackScrapers.scrapeMGStage(code: code)
        case .prestige: return try await FallbackScrapers.scrapePrestige(code: code)
        case .missav: return try await FallbackScrapers.scrapeMissAV(code: code)
        case .javmenu: return try await FallbackScrapers.scrapeJavMenu(code: code)
        case .javguru: return try await FallbackScrapers.scrapeJavGuru(code: code)
        case .avbase: return try await FallbackScrapers.scrapeAVBase(code: code)
        case .tokyohot: return try await FallbackScrapers.scrapeTokyoHot(code: code)
        case .onepondo: return try await FallbackScrapers.scrapeOnePondo(code: code)
        case .caribbean: return try await FallbackScrapers.scrapeCaribbean(code: code)
        case .heyzo: return try await FallbackScrapers.scrapeHeyzo(code: code)
        case .fc2: return try await FallbackScrapers.scrapeFC2(code: code)
        }
    }
}

struct FallbackScrapeError: LocalizedError {
    let source: String
    let reason: String
    var errorDescription: String? { "\(source)：\(reason)" }
}

enum FallbackScrapers {
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) " +
        "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    // MARK: - JavBus

    static func scrapeJavBus(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.javbus.displayName
        // 番号直达；个别无码番号用下划线写法，依次尝试。
        let variants = [code, code.replacingOccurrences(of: "-", with: "_")]
        var lastError: Error = FallbackScrapeError(source: source, reason: "未找到番号 \(code)")
        for variant in variants {
            let urlString = "https://www.javbus.com/\(variant)"
            do {
                let html = try await fetchHTML(
                    urlString: urlString, source: source,
                    referer: "https://www.javbus.com/",
                    cookie: "existmag=all")
                return try parseJavBus(html: html, code: code, detailURL: urlString)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                // 只有「未找到」才值得换写法重试，被墙/网络错误直接报。
                if let e = error as? FallbackScrapeError,
                   e.reason.hasPrefix("未找到") { continue }
                throw error
            }
        }
        throw lastError
    }

    private static func parseJavBus(html: String, code: String,
                                    detailURL: String) throws -> MovieMetadata {
        let source = FallbackSource.javbus.displayName
        // 严格校验：详情页「識別碼」必须与目标番号归一化完全一致。
        let pageCode = infoValue(html, labels: ["識別碼", "识别码", "識別码"])
        guard let pageCode,
              CodeExtractor.normalizeKey(pageCode) == CodeExtractor.normalizeKey(code)
        else {
            throw FallbackScrapeError(source: source, reason: "未找到番号 \(code) 或番号不一致")
        }
        guard let titleRaw = JavDBScraper.firstCapture(
                pattern: #"<h3[^>]*>(.*?)</h3>"#, in: html,
                options: [.dotMatchesLineSeparators]),
              !JavDBScraper.stripTags(titleRaw).isEmpty else {
            throw FallbackScrapeError(source: source, reason: "页面解析失败（无标题）")
        }
        let title = cleanTitle(JavDBScraper.stripTags(titleRaw), code: code)

        // 封面：a.bigImage 的 href（大图）或 img src；竖版海报由
        // /pics/cover/ 同根派生 /pics/thumb/（跨根派生会串图，不做）。
        var cover = JavDBScraper.firstCapture(
            pattern: #"<a[^>]+class="[^"]*bigImage[^"]*"[^>]+href="([^"]+)""#, in: html)
        if cover == nil {
            cover = JavDBScraper.firstCapture(
                pattern: #"<a[^>]+class="[^"]*bigImage[^"]*"[^>]*>\s*<img[^>]+src="([^"]+)""#,
                in: html, options: [.dotMatchesLineSeparators])
        }
        cover = absoluteURL(cover, base: "https://www.javbus.com")
        var thumb: String?
        if let cover, cover.contains("/pics/cover/") {
            thumb = cover.replacingOccurrences(of: "/pics/cover/", with: "/pics/thumb/")
        }

        // 女优：只取 star-box（JavBus 的女优区，导演/男优不在此区），
        // 区内若带性别标记再按标记过滤，并剔除导演同名条目。
        var actresses: [String] = []
        if let box = JavDBScraper.firstCapture(
            pattern: #"<div[^>]+class="[^"]*star-box[^"]*"[^>]*>(.*?)</div>\s*</div>"#,
            in: html, options: [.dotMatchesLineSeparators]) {
            actresses = JavDBScraper.femaleNames(fromAnchorSegment: box)
        }
        actresses = excludingDirector(cleanFemaleNames(actresses), html: html)

        return MovieMetadata(
            code: code,
            title: title,
            coverURL: cover,
            thumbURL: thumb,
            actresses: actresses,
            releaseDate: infoValue(html, labels: ["發行日期", "发行日期"]),
            duration: infoValue(html, labels: ["長度", "长度"]),
            maker: infoLinkText(html, labels: ["製作商", "制作商"])
                ?? infoValue(html, labels: ["製作商", "制作商"]),
            series: infoLinkText(html, labels: ["系列"]),
            tags: genreLinks(html),
            rating: nil,
            detailURL: detailURL,
            scrapedAt: Date(),
            source: source,
            coverReferer: detailURL)
    }

    // MARK: - JAV321

    static func scrapeJav321(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.jav321.displayName
        // POST 番号搜索，服务端重定向到详情页 /video/{content_id}；
        // 相近番号也会被重定向，必须按详情页「品番」严格确认。
        guard let url = URL(string: "https://www.jav321.com/search") else {
            throw FallbackScrapeError(source: source, reason: "URL 无效")
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("https://www.jav321.com/", forHTTPHeaderField: "Referer")
        let encoded = code.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? code
        request.httpBody = "sn=\(encoded)".data(using: .utf8)

        let (html, finalURL) = try await fetch(request: request, source: source)
        return try parseJav321(html: html, code: code,
                               detailURL: finalURL ?? "https://www.jav321.com/search")
    }

    private static func parseJav321(html: String, code: String,
                                    detailURL: String) throws -> MovieMetadata {
        let source = FallbackSource.jav321.displayName
        // 严格校验：品番字段完全一致；无品番字段时要求标题以番号开头。
        let pageCode = infoValue(html, labels: ["品番", "番号", "番號"])
        let titleRaw = JavDBScraper.firstCapture(
                pattern: #"<h3[^>]*>(.*?)</h3>"#, in: html,
                options: [.dotMatchesLineSeparators])
            ?? metaContent(html, property: "og:title")
        let titleText = titleRaw.map { JavDBScraper.stripTags($0) } ?? ""
        let codeOK: Bool
        if let pageCode {
            codeOK = CodeExtractor.normalizeKey(pageCode)
                == CodeExtractor.normalizeKey(code)
        } else {
            codeOK = CodeExtractor.normalizeKey(titleText)
                .hasPrefix(CodeExtractor.normalizeKey(code))
        }
        guard codeOK else {
            throw FallbackScrapeError(source: source, reason: "未找到番号 \(code) 或番号不一致")
        }
        guard !titleText.isEmpty else {
            throw FallbackScrapeError(source: source, reason: "页面解析失败（无标题）")
        }
        let cover = absoluteURL(metaContent(html, property: "og:image"),
                                base: "https://www.jav321.com")
            ?? absoluteURL(JavDBScraper.firstCapture(
                pattern: #"<img[^>]+src="([^"]*(?:pics\.dmm|/pl\.jpg|cover)[^"]*)""#,
                in: html), base: "https://www.jav321.com")

        return MovieMetadata(
            code: code,
            title: cleanTitle(titleText, code: code),
            coverURL: cover,
            thumbURL: nil,
            // 女性区优先，其次出演者（DMM 系只列女优），通用演员区最后；
            // 区内带性别标记时只保留女性，并剔除导演。
            actresses: excludingDirector(
                cleanFemaleNames(infoActressLinks(html, labels: [
                    "女優", "女优", "出演女優", "出演者", "演员", "演員",
                ])), html: html),
            releaseDate: infoValue(html, labels: ["発売日", "配信開始日", "发行日期", "發行日期"]),
            duration: infoValue(html, labels: ["収録時間", "收录时间", "時長", "时长"]),
            maker: infoLinkText(html, labels: ["メーカー", "制作商", "製作商", "片商"]),
            series: infoLinkText(html, labels: ["シリーズ", "系列"]),
            tags: infoLinks(html, labels: ["ジャンル", "类别", "類別", "标签", "標籤"]),
            rating: nil,
            detailURL: detailURL,
            scrapedAt: Date(),
            source: source,
            coverReferer: detailURL)
    }

    // MARK: - MissAV

    static func scrapeMissAV(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.missav.displayName
        let slug = code.lowercased()
        var lastError: Error = FallbackScrapeError(source: source, reason: "未找到番号 \(code)")
        for host in ["missav.com", "missav.ws"] {
            let urlString = "https://\(host)/cn/\(slug)"
            do {
                let html = try await fetchHTML(
                    urlString: urlString, source: source,
                    referer: "https://\(host)/")
                return try parseMissAV(html: html, code: code, detailURL: urlString)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                continue // 换镜像域名再试
            }
        }
        throw lastError
    }

    private static func parseMissAV(html: String, code: String,
                                    detailURL: String) throws -> MovieMetadata {
        let source = FallbackSource.missav.displayName
        let ogTitle = metaContent(html, property: "og:title")
            .map { JavDBScraper.stripTags($0) } ?? ""
        // 严格校验：信息面板「番号」一致，或 og:title 以番号开头。
        let pageCode = infoValue(html, labels: ["番号", "番號"])
        let codeOK: Bool
        if let pageCode {
            codeOK = CodeExtractor.normalizeKey(pageCode)
                == CodeExtractor.normalizeKey(code)
        } else {
            codeOK = CodeExtractor.normalizeKey(ogTitle)
                .hasPrefix(CodeExtractor.normalizeKey(code))
        }
        guard codeOK, !ogTitle.isEmpty else {
            throw FallbackScrapeError(source: source, reason: "未找到番号 \(code) 或番号不一致")
        }
        let cover = absoluteURL(metaContent(html, property: "og:image"),
                                base: "https://missav.com")
        // 女优：优先信息面板女优区（避免抓到页面推荐区的其他女优），
        // 其次全页 /actresses/ 链接（该路径本身即女性区）。
        var actresses = infoActressLinks(html, labels: ["女优", "女優", "演员", "演員"])
        if actresses.isEmpty {
            actresses = JavDBScraper.regexMatches(
                pattern: #"<a[^>]+href="[^"]*/actresses/[^"]*"[^>]*>(.*?)</a>"#,
                in: html, options: [.dotMatchesLineSeparators])
                .compactMap { $0.count > 1 ? JavDBScraper.stripTags($0[1]) : nil }
                .filter { !$0.isEmpty }
        }
        actresses = excludingDirector(cleanFemaleNames(actresses), html: html)

        return MovieMetadata(
            code: code,
            title: cleanTitle(ogTitle, code: code),
            coverURL: cover,
            thumbURL: nil,
            actresses: actresses,
            releaseDate: infoValue(html, labels: ["发行日期", "發行日期", "発売日"]),
            duration: infoValue(html, labels: ["时长", "時長", "収録時間"]),
            maker: infoLinkText(html, labels: ["制作商", "製作商", "メーカー"]),
            series: infoLinkText(html, labels: ["系列", "シリーズ"]),
            tags: infoLinks(html, labels: ["标签", "標籤", "类型", "類型", "ジャンル"]),
            rating: nil,
            detailURL: detailURL,
            scrapedAt: Date(),
            source: source,
            coverReferer: detailURL)
    }

    // MARK: - FC2 官方

    static func fc2ArticleID(from code: String) -> String? {
        let upper = code.uppercased()
        guard upper.hasPrefix("FC2") else { return nil }
        let digits = upper.filter { $0.isNumber }
        // FC2-PPV-1234567：去掉前缀里的「2」后应为 6~7 位文章 id。
        let id = digits.hasPrefix("2") ? String(digits.dropFirst()) : digits
        return (6...7).contains(id.count) ? id : nil
    }

    static func scrapeFC2(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.fc2.displayName
        guard let id = fc2ArticleID(from: code) else {
            throw FallbackScrapeError(source: source, reason: "非 FC2 番号")
        }
        let urlString = "https://adult.contents.fc2.com/article/\(id)/"
        let html = try await fetchHTML(
            urlString: urlString, source: source,
            referer: "https://adult.contents.fc2.com/",
            cookie: "age_check_done=1")
        // 严格校验：页面须含该文章 id（og:url 或 canonical），防重定向串号。
        let ogURL = metaContent(html, property: "og:url") ?? ""
        guard ogURL.contains("/article/\(id)") || html.contains("article/\(id)/") else {
            throw FallbackScrapeError(source: source, reason: "未找到番号 \(code) 或番号不一致")
        }
        guard let ogTitle = metaContent(html, property: "og:title")
                .map({ JavDBScraper.stripTags($0) }), !ogTitle.isEmpty else {
            throw FallbackScrapeError(source: source, reason: "页面解析失败（可能需年龄确认）")
        }
        let cover = absoluteURL(metaContent(html, property: "og:image"),
                                base: "https://adult.contents.fc2.com")
        // 贩卖者充当分类名（FC2 无官方女优字段，也无性别信息，
        // 按无性别信息源保持原样，只取这一人）。
        let seller = JavDBScraper.firstCapture(
                pattern: #"<a[^>]+href="[^"]*/users/[^"]*"[^>]*>(.*?)</a>"#,
                in: html, options: [.dotMatchesLineSeparators])
            .map { JavDBScraper.stripTags($0) }
            .flatMap { $0.isEmpty ? nil : $0 }

        return MovieMetadata(
            code: code,
            title: cleanTitle(ogTitle, code: code),
            coverURL: cover,
            thumbURL: nil,
            actresses: seller.map { [$0] } ?? [],
            releaseDate: infoValue(html, labels: ["販売日", "贩卖日", "発売日"]),
            duration: nil,
            maker: seller,
            series: nil,
            tags: [],
            rating: nil,
            detailURL: urlString,
            scrapedAt: Date(),
            source: source,
            coverReferer: urlString)
    }

    // MARK: - 番号形态判定

    /// 标准有码番号拆分（ABC-123 → ("ABC", "123")）；
    /// FC2/HEYZO/无码日期编号等返回 nil，有码目录源不尝试。
    static func standardParts(from code: String) -> (prefix: String, digits: String)? {
        let upper = code.uppercased()
        let excluded = ["FC2", "HEYZO", "1PONDO", "CARIB", "TOKYO"]
        guard !excluded.contains(where: { upper.hasPrefix($0) }) else { return nil }
        guard let groups = JavDBScraper.regexMatches(
                pattern: #"^([A-Z]{2,6})[-_ ]?(\d{2,5})$"#, in: upper).first,
              groups.count > 2 else { return nil }
        return (groups[1], groups[2])
    }

    /// FANZA/DMM content_id 形式：MIDV-910 → midv00910（数字补齐 5 位）。
    static func contentID(from code: String) -> String? {
        guard let parts = standardParts(from: code) else { return nil }
        let padded = String(repeating: "0", count: max(0, 5 - parts.digits.count))
            + parts.digits
        return parts.prefix.lowercased() + padded
    }

    /// Tokyo-Hot 编号：TOKYO-HOT-N1234 / N1234 → n1234。
    static func tokyoHotID(from code: String) -> String? {
        let upper = code.uppercased()
        guard let groups = JavDBScraper.regexMatches(
                pattern: #"^(?:TOKYO[-_ ]?HOT[-_ ]?)?([NK])[-_ ]?(\d{3,4})$"#,
                in: upper).first, groups.count > 2 else { return nil }
        return groups[1].lowercased() + groups[2]
    }

    /// 无码日期编号：1PONDO-010101_001 → 010101_001；
    /// CARIB-010101-001 → 010101-001。无前缀的纯日期编号两站都试。
    static func dateCodeID(from code: String, prefixes: [String]) -> String? {
        var upper = code.uppercased()
        for prefix in prefixes where upper.hasPrefix(prefix) {
            upper = String(upper.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "-_ "))
            break
        }
        guard upper.range(of: #"^\d{6}[-_]\d{2,3}$"#,
                          options: .regularExpression) != nil else { return nil }
        return upper
    }

    /// HEYZO-1234 → 1234。
    static func heyzoID(from code: String) -> String? {
        guard let groups = JavDBScraper.regexMatches(
                pattern: #"^HEYZO[-_ ]?(\d{3,5})$"#, in: code.uppercased()).first,
              groups.count > 1 else { return nil }
        return groups[1]
    }

    // MARK: - R18.dev（FANZA 目录 JSON 接口）

    static func scrapeR18Dev(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.r18dev.displayName
        let urlString = "https://r18.dev/videos/vod/movies/detail/-/dvd_id=\(code)/json"
        let html = try await fetchHTML(urlString: urlString, source: source,
                                       referer: "https://r18.dev/")
        guard let data = html.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            throw FallbackScrapeError(source: source, reason: "未找到番号 \(code)")
        }
        // 严格校验：JSON 的 dvd_id 必须与目标番号归一化完全一致。
        guard let dvdID = jsonString(object, keys: ["dvd_id"]),
              CodeExtractor.normalizeKey(dvdID) == CodeExtractor.normalizeKey(code)
        else {
            throw FallbackScrapeError(source: source, reason: "未找到番号 \(code) 或番号不一致")
        }
        guard let title = jsonString(object, keys: ["title_ja", "title_en", "title"]),
              !title.isEmpty else {
            throw FallbackScrapeError(source: source, reason: "页面解析失败（无标题）")
        }
        return MovieMetadata(
            code: code,
            title: cleanTitle(title, code: code),
            coverURL: jsonString(object, keys: ["jacket_full_url", "jacket_url"]),
            thumbURL: jsonString(object, keys: ["jacket_thumb_url"]),
            // 只取 actresses 字段（女性区），不读 actors/directors。
            actresses: cleanFemaleNames(jsonNames(object, keys: ["actresses", "actress"])),
            releaseDate: jsonString(object, keys: ["release_date", "dvd_release_date"]),
            duration: jsonString(object, keys: ["runtime_mins", "runtime"])
                .map { "\($0) 分钟" },
            maker: jsonString(object, keys: ["maker_name_ja", "maker_name_en", "maker_name"]),
            series: jsonString(object, keys: ["series_name_ja", "series_name_en", "series_name"]),
            tags: dedupe(jsonNames(object, keys: ["categories", "category"])),
            rating: nil,
            detailURL: urlString,
            scrapedAt: Date(),
            source: source,
            coverReferer: "https://www.dmm.co.jp/")
    }

    /// 在嵌套 JSON 中按 key 名递归找第一个字符串/数字值。
    private static func jsonString(_ object: Any, keys: [String]) -> String? {
        if let dict = object as? [String: Any] {
            for key in keys {
                if let value = dict[key] as? String, !value.isEmpty { return value }
                if let value = dict[key] as? NSNumber { return value.stringValue }
            }
            for value in dict.values {
                if let found = jsonString(value, keys: keys) { return found }
            }
        } else if let array = object as? [Any] {
            for value in array {
                if let found = jsonString(value, keys: keys) { return found }
            }
        }
        return nil
    }

    /// 在嵌套 JSON 中找指定 key 的对象数组，取每项 name_ja/name_en/name。
    private static func jsonNames(_ object: Any, keys: [String]) -> [String] {
        if let dict = object as? [String: Any] {
            for key in keys {
                if let array = dict[key] as? [Any] {
                    let names = array.compactMap { item -> String? in
                        if let text = item as? String { return text }
                        return jsonString(item, keys: ["name_ja", "name_en", "name"])
                    }.filter { !$0.isEmpty }
                    if !names.isEmpty { return names }
                }
            }
            for value in dict.values {
                let found = jsonNames(value, keys: keys)
                if !found.isEmpty { return found }
            }
        } else if let array = object as? [Any] {
            for value in array {
                let found = jsonNames(value, keys: keys)
                if !found.isEmpty { return found }
            }
        }
        return []
    }

    // MARK: - FANZA/DMM 官网

    static func scrapeFanza(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.fanza.displayName
        guard let cid = contentID(from: code) else {
            throw FallbackScrapeError(source: source, reason: "非标准番号")
        }
        // content_id 常见变体：原样、数字前加 1（如 1midv00910）。
        var lastError: Error = FallbackScrapeError(source: source, reason: "未找到番号 \(code)")
        for variant in [cid, "1" + cid] {
            let urlString = "https://www.dmm.co.jp/digital/videoa/-/detail/=/cid=\(variant)/"
            do {
                let html = try await fetchHTML(
                    urlString: urlString, source: source,
                    referer: "https://www.dmm.co.jp/",
                    cookie: "age_check_done=1; ckcy=1")
                return try parseGeneric(html: html, code: code, source: source,
                                        detailURL: urlString, base: "https://www.dmm.co.jp")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError
    }

    // MARK: - MGStage 官网

    static func scrapeMGStage(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.mgstage.displayName
        let urlString = "https://www.mgstage.com/product/product_detail/\(code)/"
        let html = try await fetchHTML(
            urlString: urlString, source: source,
            referer: "https://www.mgstage.com/", cookie: "adc=1")
        return try parseGeneric(html: html, code: code, source: source,
                                detailURL: urlString, base: "https://www.mgstage.com",
                                makerDefault: "MGStage")
    }

    // MARK: - Prestige 官网（站内搜索 → 商品页）

    static func scrapePrestige(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.prestige.displayName
        let encoded = code.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? code
        let searchURLs = [
            "https://www.prestige-av.com/goods/goods_list.php?mode=search&keyword=\(encoded)",
            "https://www.prestige-av.com/search/?keyword=\(encoded)",
        ]
        return try await scrapeViaSearch(
            searchURLs: searchURLs, code: code, source: source,
            base: "https://www.prestige-av.com", makerDefault: "Prestige")
    }

    // MARK: - 聚合站（JavMenu / JavGuru / AVBase）

    static func scrapeJavMenu(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.javmenu.displayName
        let slug = code.lowercased()
        // 先番号直达，再站内搜索。
        if let metadata = try? await scrapeDirect(
            urlString: "https://javmenu.com/\(slug)", code: code,
            source: source, base: "https://javmenu.com") {
            return metadata
        }
        let encoded = code.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? code
        return try await scrapeViaSearch(
            searchURLs: ["https://javmenu.com/search?q=\(encoded)"],
            code: code, source: source, base: "https://javmenu.com")
    }

    static func scrapeJavGuru(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.javguru.displayName
        let encoded = code.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? code
        return try await scrapeViaSearch(
            searchURLs: ["https://jav.guru/?s=\(encoded)"],
            code: code, source: source, base: "https://jav.guru")
    }

    static func scrapeAVBase(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.avbase.displayName
        if let metadata = try? await scrapeDirect(
            urlString: "https://www.avbase.net/works/\(code)", code: code,
            source: source, base: "https://www.avbase.net") {
            return metadata
        }
        let encoded = code.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? code
        return try await scrapeViaSearch(
            searchURLs: ["https://www.avbase.net/search?q=\(encoded)"],
            code: code, source: source, base: "https://www.avbase.net")
    }

    // MARK: - 无码系官网

    static func scrapeTokyoHot(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.tokyohot.displayName
        guard let id = tokyoHotID(from: code) else {
            throw FallbackScrapeError(source: source, reason: "非 Tokyo-Hot 编号")
        }
        var lastError: Error = FallbackScrapeError(source: source, reason: "未找到番号 \(code)")
        for host in ["www.tokyo-hot.com", "my.tokyo-hot.com"] {
            let urlString = "https://\(host)/product/?id=\(id)"
            do {
                let html = try await fetchHTML(urlString: urlString, source: source,
                                               referer: "https://\(host)/")
                return try parseGeneric(html: html, code: code, source: source,
                                        detailURL: urlString, base: "https://\(host)",
                                        makerDefault: "Tokyo-Hot", idToken: id)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError
    }

    static func scrapeOnePondo(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.onepondo.displayName
        guard let id = dateCodeID(from: code, prefixes: ["1PONDO"]) else {
            throw FallbackScrapeError(source: source, reason: "非一本道编号")
        }
        let urlString = "https://www.1pondo.tv/movies/\(id)/"
        let html = try await fetchHTML(urlString: urlString, source: source,
                                       referer: "https://www.1pondo.tv/")
        return try parseGeneric(html: html, code: code, source: source,
                                detailURL: urlString, base: "https://www.1pondo.tv",
                                makerDefault: "一本道", idToken: id)
    }

    static func scrapeCaribbean(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.caribbean.displayName
        guard let id = dateCodeID(from: code, prefixes: ["CARIB"]) else {
            throw FallbackScrapeError(source: source, reason: "非加勒比编号")
        }
        var lastError: Error = FallbackScrapeError(source: source, reason: "未找到番号 \(code)")
        for host in ["www.caribbeancom.com", "www.caribbeancompr.com"] {
            let urlString = "https://\(host)/moviepages/\(id)/index.html"
            do {
                let html = try await fetchHTML(urlString: urlString, source: source,
                                               referer: "https://\(host)/")
                return try parseGeneric(html: html, code: code, source: source,
                                        detailURL: urlString, base: "https://\(host)",
                                        makerDefault: "Caribbeancom", idToken: id)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError
    }

    static func scrapeHeyzo(code: String) async throws -> MovieMetadata {
        let source = FallbackSource.heyzo.displayName
        guard let id = heyzoID(from: code) else {
            throw FallbackScrapeError(source: source, reason: "非 HEYZO 编号")
        }
        let urlString = "https://www.heyzo.com/moviepages/\(id)/index.html"
        let html = try await fetchHTML(urlString: urlString, source: source,
                                       referer: "https://www.heyzo.com/")
        return try parseGeneric(html: html, code: code, source: source,
                                detailURL: urlString, base: "https://www.heyzo.com",
                                makerDefault: "HEYZO", idToken: "HEYZO-\(id)")
    }

    // MARK: - 通用详情页解析（厂商/聚合/无码系共用）

    private static func scrapeDirect(urlString: String, code: String,
                                     source: String, base: String) async throws -> MovieMetadata {
        let html = try await fetchHTML(urlString: urlString, source: source,
                                       referer: base + "/")
        return try parseGeneric(html: html, code: code, source: source,
                                detailURL: urlString, base: base)
    }

    /// 站内搜索：从搜索页挑链接文本或 href 含目标番号的详情链接，
    /// 进详情页后仍做严格番号校验，绝不拿搜索首项凑数。
    private static func scrapeViaSearch(searchURLs: [String], code: String,
                                        source: String, base: String,
                                        makerDefault: String? = nil) async throws -> MovieMetadata {
        var lastError: Error = FallbackScrapeError(source: source, reason: "未找到番号 \(code)")
        for searchURL in searchURLs {
            do {
                let html = try await fetchHTML(urlString: searchURL, source: source,
                                               referer: base + "/")
                guard let detail = detailLink(in: html, code: code, base: base) else {
                    throw FallbackScrapeError(source: source, reason: "未找到番号 \(code)")
                }
                let detailHTML = try await fetchHTML(urlString: detail, source: source,
                                                     referer: searchURL)
                return try parseGeneric(html: detailHTML, code: code, source: source,
                                        detailURL: detail, base: base,
                                        makerDefault: makerDefault)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError
    }

    private static func detailLink(in html: String, code: String, base: String) -> String? {
        let anchors = JavDBScraper.regexMatches(
            pattern: #"<a[^>]+href="([^"]+)"[^>]*>(.*?)</a>"#,
            in: html, options: [.dotMatchesLineSeparators])
        for anchor in anchors where anchor.count > 2 {
            let href = anchor[1]
            let text = JavDBScraper.stripTags(anchor[2])
            if pageContainsCode(href, code: code) || pageContainsCode(text, code: code),
               let absolute = absoluteURL(href, base: base),
               absolute != base, absolute != base + "/" {
                return absolute
            }
        }
        return nil
    }

    /// 页面是否含目标番号的任一写法（ABC-123/ABC_123/ABC123/content_id），
    /// 前后不能紧贴字母数字，避免相近番号误认。
    private static func pageContainsCode(_ text: String, code: String) -> Bool {
        var variants: [String] = []
        if let parts = standardParts(from: code) {
            variants = [
                "\(parts.prefix)[-_ ]?\(parts.digits)",
            ]
            if let cid = contentID(from: code) {
                variants.append("1?\(cid)")
            }
        } else {
            // 无码/特殊编号：连字符与下划线互通。
            let escaped = NSRegularExpression.escapedPattern(for: code.uppercased())
                .replacingOccurrences(of: "-", with: "[-_ ]?")
                .replacingOccurrences(of: "_", with: "[-_ ]?")
            variants = [escaped]
        }
        for variant in variants {
            let pattern = "(?<![A-Za-z0-9])\(variant)(?![0-9])"
            if text.range(of: pattern,
                          options: [.regularExpression, .caseInsensitive]) != nil {
                return true
            }
        }
        return false
    }

    private static func parseGeneric(html: String, code: String, source: String,
                                     detailURL: String, base: String,
                                     makerDefault: String? = nil,
                                     idToken: String? = nil) throws -> MovieMetadata {
        // 严格校验：品番/番号字段一致，或页面含目标番号写法，
        // 无码系则要求页面含其官方 id。都不满足视为未找到/串号。
        let pageCode = infoValue(html, labels: ["品番", "番号", "番號", "識別碼", "识别码"])
        let codeOK: Bool
        if let pageCode {
            codeOK = CodeExtractor.normalizeKey(pageCode)
                == CodeExtractor.normalizeKey(code)
                || pageContainsCode(html, code: code)
        } else if let idToken {
            codeOK = pageContainsCode(html, code: idToken)
                || html.lowercased().contains(idToken.lowercased())
        } else {
            codeOK = pageContainsCode(html, code: code)
        }
        guard codeOK else {
            throw FallbackScrapeError(source: source, reason: "未找到番号 \(code) 或番号不一致")
        }
        let titleRaw = metaContent(html, property: "og:title")
            ?? JavDBScraper.firstCapture(pattern: #"<h1[^>]*>(.*?)</h1>"#, in: html,
                                         options: [.dotMatchesLineSeparators])
            ?? JavDBScraper.firstCapture(pattern: #"<h3[^>]*>(.*?)</h3>"#, in: html,
                                         options: [.dotMatchesLineSeparators])
            ?? JavDBScraper.firstCapture(pattern: #"<title[^>]*>(.*?)</title>"#, in: html,
                                         options: [.dotMatchesLineSeparators])
        let titleText = titleRaw.map { JavDBScraper.stripTags($0) } ?? ""
        guard !titleText.isEmpty else {
            throw FallbackScrapeError(source: source, reason: "页面解析失败（无标题）")
        }
        var cover = absoluteURL(metaContent(html, property: "og:image"), base: base)
        if cover == nil {
            cover = absoluteURL(JavDBScraper.firstCapture(
                pattern: #"<img[^>]+src="([^"]*(?:pl\.jpg|cover|package|jacket)[^"]*)""#,
                in: html), base: base)
        }
        // 竖版海报：DMM 系 pl.jpg（横）对应 ps.jpg（竖）同根派生。
        var thumb: String?
        if let cover, cover.hasSuffix("pl.jpg") {
            thumb = String(cover.dropLast(6)) + "ps.jpg"
        }
        // 女优：女性区标签优先（女優/出演女優/Actress），其次出演者
        // （FANZA/MGStage/Prestige 等厂商页出演者只列女优，导演另列
        // 監督行），通用演员/演員区最后。区内带 ♀/♂ 或 actor-female
        // 标记时只保留女性；无标记保持原名单。最后剔除导演同名条目。
        var actresses = infoActressLinks(html, labels: [
            "女優", "女优", "出演女優", "Actress", "出演者", "出演", "演员", "演員",
        ])
        if actresses.isEmpty {
            // 只认明确女性路径 actress/actresses，不再抓 /star/
            // （star 在个别聚合站含男优）。
            actresses = JavDBScraper.regexMatches(
                pattern: #"<a[^>]+href="[^"]*/(?:actress|actresses)/[^"]*"[^>]*>(.*?)</a>"#,
                in: html, options: [.dotMatchesLineSeparators])
                .compactMap { $0.count > 1 ? JavDBScraper.stripTags($0[1]) : nil }
                .filter { !$0.isEmpty }
        }
        actresses = excludingDirector(cleanFemaleNames(actresses), html: html)

        return MovieMetadata(
            code: code,
            title: cleanTitle(titleText, code: code),
            coverURL: cover,
            thumbURL: thumb,
            actresses: dedupe(actresses),
            releaseDate: infoValue(html, labels: [
                "発売日", "配信開始日", "配信日", "发行日期", "發行日期", "Release Date",
            ]),
            duration: infoValue(html, labels: ["収録時間", "收录时间", "時長", "时长", "Duration"]),
            maker: infoLinkText(html, labels: ["メーカー", "制作商", "製作商", "片商", "レーベル"])
                ?? makerDefault,
            series: infoLinkText(html, labels: ["シリーズ", "系列"]),
            tags: dedupe(infoLinks(html, labels: ["ジャンル", "类别", "類別", "标签", "標籤"])),
            rating: nil,
            detailURL: detailURL,
            scrapedAt: Date(),
            source: source,
            coverReferer: detailURL)
    }

    // MARK: - HTTP

    private static func fetchHTML(urlString: String, source: String,
                                  referer: String? = nil,
                                  cookie: String? = nil) async throws -> String {
        guard let url = URL(string: urlString) else {
            throw FallbackScrapeError(source: source, reason: "URL 无效")
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("zh-CN,zh;q=0.9,ja;q=0.8,en;q=0.7",
                         forHTTPHeaderField: "Accept-Language")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        if let cookie { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        return try await fetch(request: request, source: source).html
    }

    private static func fetch(request: URLRequest, source: String)
        async throws -> (html: String, finalURL: String?) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw FallbackScrapeError(source: source,
                                      reason: "网络错误：\(error.localizedDescription)")
        }
        var finalURL: String?
        if let http = response as? HTTPURLResponse {
            finalURL = http.url?.absoluteString
            if http.statusCode == 404 {
                throw FallbackScrapeError(source: source, reason: "未找到该番号（HTTP 404）")
            }
            if http.statusCode == 403 || http.statusCode == 429 || http.statusCode == 503 {
                throw FallbackScrapeError(
                    source: source,
                    reason: "访问受限（HTTP \(http.statusCode)，可能触发反爬，请开 VPN 重试）")
            }
        }
        // 各站编码不一（UTF-8 为主，个别日文站 Shift_JIS），逐个尝试。
        let html = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .shiftJIS)
            ?? String(decoding: data, as: UTF8.self)
        if html.contains("Just a moment") || html.contains("cf-challenge")
            || html.contains("challenges.cloudflare.com") {
            throw FallbackScrapeError(source: source,
                                      reason: "触发 Cloudflare 验证")
        }
        return (html, finalURL)
    }

    // MARK: - 解析工具

    /// 信息行取值：兼容 <span class="header">标签:</span> 值、
    /// <th>标签</th><td>值</td>、标签：值 等常见结构。
    private static func infoValue(_ html: String, labels: [String]) -> String? {
        for label in labels {
            let patterns = [
                #"<span[^>]*class="[^"]*header[^"]*"[^>]*>\s*\#(label)[:：]?\s*</span>\s*(?:<span[^>]*>)?([^<]+)"#,
                #"<th[^>]*>\s*\#(label)[:：]?\s*</th>\s*<td[^>]*>(.*?)</td>"#,
                #"\#(label)[:：]\s*(?:<a[^>]*>)?([^<\n]{1,60})"#,
            ]
            for pattern in patterns {
                if let raw = JavDBScraper.firstCapture(
                    pattern: pattern, in: html, options: [.dotMatchesLineSeparators]) {
                    let text = JavDBScraper.stripTags(raw)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { return text }
                }
            }
        }
        return nil
    }

    /// 信息行内第一个链接的文本（片商/系列等）。
    private static func infoLinkText(_ html: String, labels: [String]) -> String? {
        infoLinks(html, labels: labels).first
    }

    /// 信息行内全部链接文本（女优/标签等）。
    private static func infoLinks(_ html: String, labels: [String]) -> [String] {
        for label in labels {
            guard let segment = infoSegment(html, label: label) else { continue }
            let links = JavDBScraper.regexMatches(
                pattern: #"<a[^>]*>(.*?)</a>"#, in: segment,
                options: [.dotMatchesLineSeparators])
                .compactMap { $0.count > 1 ? JavDBScraper.stripTags($0[1]) : nil }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !links.isEmpty { return links }
        }
        return []
    }

    /// 信息行原始 HTML 片段（保留链接后的性别 symbol，供女优过滤用）。
    private static func infoSegment(_ html: String, label: String) -> String? {
        let patterns = [
            #"<span[^>]*class="[^"]*header[^"]*"[^>]*>\s*\#(label)[:：]?\s*</span>(.*?)</p>"#,
            #"<th[^>]*>\s*\#(label)[:：]?\s*</th>\s*<td[^>]*>(.*?)</td>"#,
            #"\#(label)[:：](.*?)(?:</p>|</div>|</li>|<br)"#,
        ]
        for pattern in patterns {
            if let segment = JavDBScraper.firstCapture(
                pattern: pattern, in: html, options: [.dotMatchesLineSeparators]),
               segment.contains("<a") {
                return segment
            }
        }
        return nil
    }

    /// 女优名单：按标签优先级取演员区，只保留女性。
    /// 调用方须把女性区标签（女優/女优/出演女優/Actress）排在
    /// 通用演员区（出演者/出演/演员）之前；区内带 ♀/♂ 或
    /// actor-female 标记时按标记过滤（见 JavDBScraper.femaleNames），
    /// 无性别信息的源保持原名单（DMM 系出演者本就只列女优）。
    private static func infoActressLinks(_ html: String, labels: [String]) -> [String] {
        for label in labels {
            guard let segment = infoSegment(html, label: label) else { continue }
            let names = JavDBScraper.femaleNames(fromAnchorSegment: segment)
            if !names.isEmpty { return names }
            // 该区有链接但全被性别过滤掉：继续试下一个标签（女性区），
            // 不回退到无过滤名单，避免男优重新混入。
        }
        return []
    }

    /// 剔除导演：个别聚合站把导演也列进演员区，或演员区片段过长
    /// 把导演链接一并截入。导演取监督/导演行第一个链接比对剔除。
    private static func excludingDirector(_ actresses: [String], html: String) -> [String] {
        guard let director = infoLinkText(
            html, labels: ["監督", "導演", "导演", "Director"]),
              !director.isEmpty else { return actresses }
        return actresses.filter { $0 != director }
    }

    /// 清洗女优名：带 ♂ 的条目直接丢弃，♀ 符号剥掉，去重保序。
    private static func cleanFemaleNames(_ names: [String]) -> [String] {
        dedupe(names
            .filter { !$0.contains("♂") }
            .map {
                $0.replacingOccurrences(of: "♀", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty })
    }

    /// JavBus 类别：genre 链接。
    private static func genreLinks(_ html: String) -> [String] {
        dedupe(JavDBScraper.regexMatches(
            pattern: #"<a[^>]+href="/genre/[^"]*"[^>]*>(.*?)</a>"#,
            in: html, options: [.dotMatchesLineSeparators])
            .compactMap { $0.count > 1 ? JavDBScraper.stripTags($0[1]) : nil }
            .filter { !$0.isEmpty })
    }

    private static func metaContent(_ html: String, property: String) -> String? {
        JavDBScraper.firstCapture(
            pattern: #"<meta[^>]+property="\#(property)"[^>]+content="([^"]+)""#, in: html)
            ?? JavDBScraper.firstCapture(
                pattern: #"<meta[^>]+content="([^"]+)"[^>]+property="\#(property)""#, in: html)
    }

    private static func absoluteURL(_ raw: String?, base: String) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        value = value.replacingOccurrences(of: "&amp;", with: "&")
        if value.hasPrefix("//") { return "https:" + value }
        if value.hasPrefix("/") { return base + value }
        if value.hasPrefix("http") { return value }
        return base + "/" + value
    }

    /// 标题去掉开头的番号与站名后缀，保持与 JavDB 标题风格一致。
    private static func cleanTitle(_ raw: String, code: String) -> String {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" - MissAV", " | JavBus", " - JAV321", " | FC2",
                       " - JavMenu", " - JavGuru", " | AVBase",
                       " - MGStage", " | FANZA", " - DMM"] {
            if title.hasSuffix(suffix) {
                title = String(title.dropLast(suffix.count))
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        // 去掉标题开头的番号本身（如 "MIDV-910 标题"），番号另行常显。
        let key = CodeExtractor.normalizeKey(code)
        let head = String(title.prefix(code.count + 2))
        if CodeExtractor.normalizeKey(head).hasPrefix(key) {
            // 逐字吃掉与番号对应的字母数字字符。
            var consumed = 0
            var cut = title.startIndex
            for index in title.indices {
                let ch = title[index]
                if ch.isLetter || ch.isNumber { consumed += 1 }
                cut = title.index(after: index)
                if consumed >= key.count { break }
            }
            let rest = String(title[cut...]).trimmingCharacters(
                in: CharacterSet(charactersIn: " -_：:"))
            if !rest.isEmpty { title = rest }
        }
        return title.isEmpty ? code : title
    }

    private static func dedupe(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}
