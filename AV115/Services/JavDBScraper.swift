import Foundation

enum JavDBError: LocalizedError {
    case notFound(String)
    case blocked(String)
    case network(String)
    case parseFailed(String)

    var errorDescription: String? {
        switch self {
        case .notFound(let code):
            return "JavDB 未找到番号 \(code)"
        case .blocked(let detail):
            return "JavDB 访问受限（可能需要登录/VIP 或地区限制）：\(detail)"
        case .network(let msg):
            return "网络错误：\(msg)"
        case .parseFailed(let detail):
            return "页面解析失败，JavDB 可能已改版：\(detail)"
        }
    }
}

/// JavDB 刮削器：纯 URLSession + 正则解析 HTML，不引入第三方库。
///
/// 注意：JavDB 对未登录/部分地区/IP 有访问限制（跳转登录页、403、
/// Cloudflare 验证等），且部分内容需要 VIP。本刮削器只做公开页面解析，
/// 失败时抛出明确错误，由上层记录并提供重试，不做绕过限制的处理。
struct JavDBScraper {
    private static let baseURL = "https://javdb.com"
    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) " +
        "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    /// 按番号刮削。内部串行发两次请求（搜索+详情），调用方负责条目间限速。
    func scrape(code: String) async throws -> MovieMetadata {
        let searchHTML = try await fetchHTML(path: "/search?q=\(code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? code)&f=all")
        guard let detailPath = Self.findDetailPath(in: searchHTML, code: code) else {
            throw JavDBError.notFound(code)
        }
        let detailHTML = try await fetchHTML(path: detailPath)
        return try Self.parseDetail(html: detailHTML, code: code, detailPath: detailPath)
    }

    // MARK: - 请求

    private func fetchHTML(path: String) async throws -> String {
        guard let url = URL(string: Self.baseURL + path) else {
            throw JavDBError.parseFailed("URL 无效：\(path)")
        }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw JavDBError.network(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse {
            if http.statusCode == 403 || http.statusCode == 429 {
                throw JavDBError.blocked("HTTP \(http.statusCode)")
            }
            if let finalURL = http.url?.absoluteString,
               finalURL.contains("/login") || finalURL.contains("sign_in") {
                throw JavDBError.blocked("被跳转到登录页")
            }
        }
        guard let html = String(data: data, encoding: .utf8) else {
            throw JavDBError.parseFailed("响应不是 UTF-8 文本")
        }
        if html.contains("Just a moment") || html.contains("cf-challenge") {
            throw JavDBError.blocked("触发 Cloudflare 验证")
        }
        return html
    }

    // MARK: - 搜索结果解析

    /// 在搜索结果里找番号精确匹配的详情链接。
    /// 结果项结构大致为 <a class="box" href="/v/xxxx">…<div class="video-title">番号 标题</div>…</a>
    static func findDetailPath(in html: String, code: String) -> String? {
        let pattern = #"<a[^>]+class="[^"]*box[^"]*"[^>]+href="(/v/[^"]+)"[^>]*>(.*?)</a>"#
        let matches = regexMatches(pattern: pattern, in: html, options: [.dotMatchesLineSeparators])
        // 严格匹配：结果文本归一化后必须包含目标番号归一化键，
        // 绝不拿第一个/唯一搜索结果凑数，避免挂错封面。
        let normalizedCode = CodeExtractor.normalizeKey(code)
        for groups in matches where groups.count >= 3 {
            let href = groups[1]
            let innerKey = CodeExtractor.normalizeKey(stripTags(groups[2]))
            if innerKey.contains(normalizedCode) {
                return href
            }
        }
        return nil
    }

    // MARK: - 详情页解析

    static func parseDetail(html: String, code: String, detailPath: String) throws -> MovieMetadata {
        // 标题：<h2 class="title is-4">…</h2> 或 <title>… | JavDB</title>
        var title = firstCapture(pattern: #"<h2[^>]*class="[^"]*title[^"]*"[^>]*>(.*?)</h2>"#, in: html)
            .map { stripTags($0) }
        if title == nil || title?.isEmpty == true {
            title = firstCapture(pattern: #"<title>(.*?)</title>"#, in: html)
                .map { stripTags($0).replacingOccurrences(of: "| JavDB", with: "").trimmingCharacters(in: .whitespaces) }
        }
        guard let finalTitle = title, !finalTitle.isEmpty else {
            throw JavDBError.parseFailed("未找到标题")
        }

        // 封面：优先 og:image，其次详情图 <img class="video-cover" src=…>
        var cover = firstCapture(pattern: #"<meta[^>]+property="og:image"[^>]+content="([^"]+)""#, in: html)
        if cover == nil {
            cover = firstCapture(pattern: #"<img[^>]+class="[^"]*video-cover[^"]*"[^>]+src="([^"]+)""#, in: html)
        }
        if let coverValue = cover, coverValue.hasPrefix("//") {
            cover = "https:" + coverValue
        }

        // 信息面板：<div class="panel-block"><strong>日期:</strong><span class="value">…</span></div>
        func panelValue(_ labels: [String]) -> String? {
            for label in labels {
                let pattern = "<strong>\\s*\(label)[:：]?\\s*</strong>\\s*<span[^>]*class=\"[^\"]*value[^\"]*\"[^>]*>(.*?)</span>"
                if let raw = firstCapture(pattern: pattern, in: html, options: [.dotMatchesLineSeparators]) {
                    let text = stripTags(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { return text }
                }
            }
            return nil
        }

        func panelLinks(_ labels: [String]) -> [String] {
            for label in labels {
                let pattern = "<strong>\\s*\(label)[:：]?\\s*</strong>\\s*<span[^>]*class=\"[^\"]*value[^\"]*\"[^>]*>(.*?)</span>"
                if let raw = firstCapture(pattern: pattern, in: html, options: [.dotMatchesLineSeparators]) {
                    let links = regexMatches(pattern: #"<a[^>]*>(.*?)</a>"#, in: raw, options: [.dotMatchesLineSeparators])
                        .compactMap { $0.count > 1 ? stripTags($0[1]).trimmingCharacters(in: .whitespaces) : nil }
                        .filter { !$0.isEmpty }
                    if !links.isEmpty { return links }
                    let text = stripTags(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        return text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    }
                }
            }
            return []
        }

        /// 取信息面板中某标签之后、面板结束（首个 </div>）之前的原始 HTML。
        /// 不能用 panelLinks 的非贪婪 </span> 截取：每位演员可能各包一个
        /// <span>，会在第一人处截断，性别 symbol 也会丢。
        func panelSegment(_ label: String) -> String? {
            let pattern = "<strong>\\s*\(label)[:：]?\\s*</strong>"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(
                    in: html, range: NSRange(html.startIndex..., in: html)),
                  let matchRange = Range(match.range, in: html) else { return nil }
            let rest = html[matchRange.upperBound...]
            if let end = rest.range(of: "</div>") {
                return String(rest[..<end.lowerBound])
            }
            return String(rest.prefix(4000))
        }

        // 女优：演員面板混有男优，须按性别标记过滤（见 actressNames）。
        // 优先「女優」面板（纯女性区），其次「演員」面板再过滤。
        func actressNames() -> [String] {
            for label in ["女優", "女优", "演員", "演员"] {
                guard let segment = panelSegment(label) else { continue }
                if segment.contains("<a") {
                    // 有链接就只认链接+性别标记的结果，哪怕全被过滤掉
                    // 也不回退到无过滤文本，避免男优被重新加回来。
                    let names = Self.femaleNames(fromAnchorSegment: segment)
                    if !names.isEmpty { return names }
                    continue
                }
                // 无链接的纯文本：按 ♀/♂ 符号过滤。
                let text = stripTags(segment)
                let chunks = text
                    .split(whereSeparator: { ",，、/".contains($0) })
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                let femaleChunks = chunks.filter { $0.contains("♀") }
                let kept = femaleChunks.isEmpty
                    ? chunks.filter { !$0.contains("♂") }
                    : femaleChunks
                let names = kept.map {
                    $0.replacingOccurrences(of: "♀", with: "")
                        .replacingOccurrences(of: "♂", with: "")
                        .trimmingCharacters(in: .whitespaces)
                }.filter { !$0.isEmpty }
                if !names.isEmpty { return names }
            }
            return []
        }

        // 评分：<span class="score-stars">…</span> 附近的数字，或 panel 中的「評分/评分」
        var rating = panelValue(["評分", "评分"])
        if rating == nil {
            rating = firstCapture(pattern: #"class="[^"]*score[^"]*"[^>]*>\s*([0-9]+(?:\.[0-9]+)?)"#, in: html)
        }

        return MovieMetadata(
            code: code,
            title: finalTitle,
            coverURL: cover,
            actresses: actressNames(),
            releaseDate: panelValue(["日期", "發行日期", "发行日期"]),
            duration: panelValue(["時長", "时长"]),
            maker: panelValue(["片商", "製作商", "制作商"]),
            series: panelValue(["系列"]),
            tags: panelLinks(["類別", "类别", "標籤", "标签"]),
            rating: rating,
            detailURL: baseURL + detailPath,
            scrapedAt: Date()
        )
    }

    /// 从一段含演员链接的 HTML 中只提取女性演员名。
    ///
    /// JavDB 详情页性别标记（开源刮削器 javinizer-go / mdcx 的实测结论）：
    /// - 女优链接带 class="actor-female"（或 gender-female），男优无标记；
    /// - 旧版/镜像在链接后跟 <strong class="symbol female">♀</strong> /
    ///   <strong class="symbol male">♂</strong>。
    /// 逐个链接判定：标记只归属它前面的那个链接（取到下一个链接之前）。
    /// 面板出现任一女性标记时，未标记的一律按男优丢弃（绝不混入分类）；
    /// 只有男性标记时丢弃男性、保留未标记；完全无标记（镜像省略性别）
    /// 时原样保留，避免把真女优丢光。
    static func femaleNames(fromAnchorSegment segment: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<a\b[^>]*>(.*?)</a>"#,
            options: [.dotMatchesLineSeparators, .caseInsensitive]) else { return [] }
        let nsSegment = segment as NSString
        let matches = regex.matches(
            in: segment, range: NSRange(location: 0, length: nsSegment.length))
        struct Entry { let name: String; let gender: Int } // 1 女 / -1 男 / 0 未知
        var entries: [Entry] = []
        for (index, match) in matches.enumerated() {
            let anchorHTML = nsSegment.substring(with: match.range)
            let inner = match.numberOfRanges > 1
                ? nsSegment.substring(with: match.range(at: 1)) : ""
            let rawName = stripTags(inner)
            let name = rawName
                .replacingOccurrences(of: "♀", with: "")
                .replacingOccurrences(of: "♂", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { continue }
            // 链接后、下一个链接前的片段：symbol 元素所在处。
            let afterStart = match.range.location + match.range.length
            let afterEnd = index + 1 < matches.count
                ? matches[index + 1].range.location : nsSegment.length
            let following = afterEnd > afterStart
                ? nsSegment.substring(
                    with: NSRange(location: afterStart,
                                  length: min(afterEnd - afterStart, 300)))
                : ""
            let anchorLower = anchorHTML.lowercased()
            let followingLower = following.lowercased()
            // 注意 "female" 含 "male"：先判女性，再判男性。
            let isFemale = rawName.contains("♀") || following.contains("♀")
                || anchorLower.contains("female") || followingLower.contains("female")
            let isMale = !isFemale && (rawName.contains("♂") || following.contains("♂")
                || anchorLower.contains("male") || followingLower.contains("male"))
            entries.append(Entry(name: name, gender: isFemale ? 1 : (isMale ? -1 : 0)))
        }
        let kept: [Entry]
        if entries.contains(where: { $0.gender == 1 }) {
            kept = entries.filter { $0.gender == 1 }
        } else if entries.contains(where: { $0.gender == -1 }) {
            kept = entries.filter { $0.gender != -1 }
        } else {
            kept = entries
        }
        var seen = Set<String>()
        return kept.map(\.name).filter { seen.insert($0).inserted }
    }

    // MARK: - HTML 工具

    private static func normalize(_ code: String) -> String {
        code.uppercased().replacingOccurrences(of: "-", with: "")
    }

    static func stripTags(_ html: String) -> String {
        var text = html.replacingOccurrences(
            of: #"<[^>]+>"#, with: " ", options: .regularExpression
        )
        let entities: [String: String] = [
            "&amp;": "&", "&lt;": "<", "&gt;": ">",
            "&quot;": "\"", "&#39;": "'", "&nbsp;": " "
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func firstCapture(
        pattern: String,
        in text: String,
        options: NSRegularExpression.Options = []
    ) -> String? {
        let matches = regexMatches(pattern: pattern, in: text, options: options)
        guard let first = matches.first, first.count > 1 else { return nil }
        return first[1]
    }

    static func regexMatches(
        pattern: String,
        in text: String,
        options: NSRegularExpression.Options = []
    ) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return []
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map { match in
            (0..<match.numberOfRanges).map { i in
                if let r = Range(match.range(at: i), in: text) {
                    return String(text[r])
                }
                return ""
            }
        }
    }
}
