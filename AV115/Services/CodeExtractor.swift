import Foundation

/// 从文件名中提取番号并规范化。
///
/// 覆盖常见格式：
/// - ABC-123 / ABC_123 / ABC 123 / ABC123
/// - FC2-PPV-1234567 / FC2PPV1234567
/// - HEYZO-1234、1PONDO-010101_001、CARIB-010101-001 等无码系
/// - ABC-123-CD1 / ABC-123A 等分集后缀（提取主体番号）
enum CodeExtractor {

    /// 番号归一化键：去连字符/空格/下划线等分隔符，大小写统一。
    /// 刮削匹配一律用此键完全相等才采用，绝不拿搜索首项凑数。
    static func normalizeKey(_ code: String) -> String {
        code.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    static func extract(from filename: String) -> String? {
        let name = (filename as NSString).deletingPathExtension
        let upper = name.uppercased()

        // 1. FC2 系列优先，避免被通用规则截断。
        if let code = firstMatch(in: upper, pattern: #"FC2[-_ ]?PPV[-_ ]?(\d{6,7})"#) {
            return "FC2-PPV-\(code)"
        }
        if let code = firstMatch(in: upper, pattern: #"FC2[-_ ]?(\d{6,7})"#) {
            return "FC2-PPV-\(code)"
        }

        // 2. 无码系：HEYZO-1234、1PONDO-010101_001、CARIB-010101-001、TOKYO-HOT-N1234
        if let match = firstFullMatch(in: upper, pattern: #"(HEYZO|1PONDO|CARIB|TOKYO[-_ ]?HOT|KIN8|XXX[-_ ]?AV)[-_ ]?([0-9]{4,6}(?:[-_][0-9]{2,3})?)"#) {
            let prefix = match[1].replacingOccurrences(of: " ", with: "-")
            return "\(prefix)-\(match[2])"
        }

        // 3. 通用有码：2~6 位字母 + 分隔符 + 2~5 位数字。
        //    前后不能紧贴字母数字，避免误伤分辨率/编码字样。
        if let match = firstFullMatch(
            in: upper,
            pattern: #"(?<![A-Z0-9])([A-Z]{2,6})[-_ ](\d{2,5})(?![0-9])"#
        ) {
            let prefix = match[1]
            if !ignoredPrefixes.contains(prefix) {
                return "\(prefix)-\(match[2])"
            }
        }

        // 4. 无分隔符：ABC123（字母 3~5 位 + 数字 3~4 位），误判率较高，放最后。
        if let match = firstFullMatch(
            in: upper,
            pattern: #"(?<![A-Z0-9])([A-Z]{3,5})(\d{3,4})(?![0-9A-Z])"#
        ) {
            let prefix = match[1]
            if !ignoredPrefixes.contains(prefix) {
                return "\(prefix)-\(match[2])"
            }
        }

        return nil
    }

    /// 常见非番号前缀（编码、分辨率、字幕组标记等）。
    private static let ignoredPrefixes: Set<String> = [
        "H264", "H265", "X264", "X265", "HEVC", "AVC", "AAC", "MP4",
        "HD", "FHD", "UHD", "SD", "DVD", "BD", "WEB", "DL", "CD", "PART",
        "EP", "VOL", "NO", "S", "E"
    ]

    private static func firstMatch(in text: String, pattern: String) -> String? {
        guard let groups = firstFullMatch(in: text, pattern: pattern), groups.count > 1 else {
            return nil
        }
        return groups[1]
    }

    /// 返回全部捕获组（[0] 为整段匹配）。
    private static func firstFullMatch(in text: String, pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        var groups: [String] = []
        for i in 0..<match.numberOfRanges {
            if let r = Range(match.range(at: i), in: text) {
                groups.append(String(text[r]))
            } else {
                groups.append("")
            }
        }
        return groups
    }
}
