import Foundation
import Network

// MARK: - ISO 内置播放源（解析 + 本地代理）
//
// 背景：115 原画直链是整个 .iso 文件，VLC 直接打开直链
// 播不了（用户实测失败）；115 官方 App 能播靠的是服务端
// 转码。播放页的策略是 ISO 先走 115 转码最高档，失败后
// 弹窗让用户选「内置播放源」或退出。本文件实现内置源：
//
// 1. 对 115 直链发 HTTP Range 请求，只拉解析需要的扇区
//    （目录/文件表），不下载整个镜像；
// 2. 解析 UDF（蓝光 2.5 / DVD UDF 桥）或 ISO9660/Joliet
//    （DVD），定位主片流：蓝光取 BDMV/STREAM 里最大的
//    .m2ts，DVD 取最大标题集的 VTS_xx_1.VOB…n 虚拟拼接
//    （跳过 _0 菜单 VOB）；文件碎片化（多 extent）用
//    虚拟偏移 → ISO extent 映射表表达；
// 3. 本地 127.0.0.1 HTTP 代理把虚拟主片流喂给现有
//    VLCKit 路径：支持 GET/HEAD + Range，上游按 2MB
//    分块 Range 拉取，不整文件载入内存。原画直通，
//    不重编码；音轨/内嵌字幕/倍速/续播走 VLC 原有逻辑。
//
// 解析对象是不可信输入：所有偏移/长度都做边界检查，
// 递归深度、条目数、名字长度、extent 数都有上限，
// 解析数据不强解包，偏移统一 UInt64。

/// 内置 ISO 播放的错误（文案直接给用户看，说人话）。
enum ISOPlaybackError: LocalizedError {
    /// 直链服务器不支持 Range（返回 200 整文件），
    /// 内置源无法只拉需要的扇区。
    case rangeUnsupported
    case httpStatus(Int)
    case network(String)
    /// 镜像结构不认识/损坏（附具体原因）。
    case invalidImage(String)
    /// 找不到主片流（附 UDF/ISO9660 两路的失败原因）。
    case noMainStream(String)
    case proxyFailed(String)

    var errorDescription: String? {
        switch self {
        case .rangeUnsupported:
            return "115 直链不支持分段读取（Range），内置播放源无法解析 ISO。"
        case .httpStatus(let code):
            return "读取 ISO 数据失败（HTTP \(code)），直链可能已失效。"
        case .network(let message):
            return "读取 ISO 数据失败：\(message)"
        case .invalidImage(let message):
            return "ISO 镜像解析失败：\(message)"
        case .noMainStream(let message):
            return "ISO 里没找到可播放的主片流。\(message)"
        case .proxyFailed(let message):
            return "内置播放源启动失败：\(message)"
        }
    }
}

/// 一段原始 extent：ISO 内偏移（nil = 稀疏零填充区）+ 长度。
struct ISORawExtent {
    var isoOffset: UInt64?
    var length: UInt64
}

/// 虚拟主片流的一段（已拼好虚拟偏移）。
struct ISOStreamExtent {
    /// ISO 内偏移；nil 表示该段是零填充（UDF 稀疏 extent，
    /// 主片流里极少见，代理直接发零字节）。
    var isoOffset: UInt64?
    var virtualOffset: UInt64
    var length: UInt64
}

/// 解析出的虚拟主片流：若干 extent 虚拟拼接成一个
/// .m2ts/.vob 文件，交给本地代理按 Range 供数。
struct ISOVirtualStream {
    let extents: [ISOStreamExtent]
    let totalLength: UInt64
    /// 代理路径用的文件名（movie.m2ts / movie.vob，
    /// 让 VLC 按扩展名选解复用器）。
    let fileName: String
    let contentType: String
    /// 来源说明（日志/报错用，如「蓝光 BDMV/STREAM 最大 m2ts」）。
    let sourceDescription: String

    /// 把虚拟区间 [lower, upper]（闭区间）映射成
    /// (ISO 偏移或 nil 零填充, 长度) 分段列表。
    func segments(lower: UInt64, upper: UInt64)
        -> [(isoOffset: UInt64?, length: UInt64)] {
        guard lower <= upper, lower < totalLength else { return [] }
        let end = min(upper, totalLength - 1)
        // 二分找第一个覆盖 lower 的 extent（碎片多时不线性扫）。
        var lo = 0
        var hi = extents.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let extent = extents[mid]
            if extent.virtualOffset + extent.length <= lower {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        var result: [(isoOffset: UInt64?, length: UInt64)] = []
        var cursor = lower
        var index = lo
        while cursor <= end, index < extents.count {
            let extent = extents[index]
            let extentEnd = extent.virtualOffset + extent.length - 1
            if extentEnd >= cursor {
                let segmentEnd = min(extentEnd, end)
                let skip = cursor - extent.virtualOffset
                result.append((
                    isoOffset: extent.isoOffset.map { $0 + skip },
                    length: segmentEnd - cursor + 1
                ))
                cursor = segmentEnd + 1
            }
            index += 1
        }
        return result
    }

    /// 由若干「文件部分」拼虚拟流：每部分 extents 总长
    /// 须覆盖其文件大小，多余的扇区填充截掉；不够则报错。
    static func make(
        parts: [(extents: [ISORawExtent], size: UInt64)],
        fileName: String, contentType: String,
        sourceDescription: String
    ) throws -> ISOVirtualStream {
        var extents: [ISOStreamExtent] = []
        var virtual: UInt64 = 0
        for part in parts where part.size > 0 {
            var remaining = part.size
            for raw in part.extents {
                if remaining == 0 { break }
                let take = min(raw.length, remaining)
                if take > 0 {
                    extents.append(ISOStreamExtent(
                        isoOffset: raw.isoOffset,
                        virtualOffset: virtual, length: take))
                    virtual += take
                    remaining -= take
                }
            }
            guard remaining == 0 else {
                throw ISOPlaybackError.invalidImage(
                    "主片流 extent 总长小于文件大小，镜像可能损坏或截断。")
            }
        }
        guard virtual > 0, !extents.isEmpty else {
            throw ISOPlaybackError.noMainStream("主片流为空。")
        }
        return ISOVirtualStream(
            extents: extents, totalLength: virtual,
            fileName: fileName, contentType: contentType,
            sourceDescription: sourceDescription)
    }
}

// MARK: - 上游 Range 读取（115 直链）

/// 对 115 直链的随机读：每次读都是一次 Range 请求，
/// 校验 206 与 Content-Range；服务器回 200（不支持
/// Range）立即取消并报错，绝不把整个 ISO 下下来。
/// 直链 401/403/410 时用 refreshURL 重取直链重试一次。
final class ISOUpstreamReader: @unchecked Sendable {
    private let lock = NSLock()
    private var url: URL
    private let userAgent: String
    private var knownSize: UInt64?
    private let refreshURL: (@Sendable () async throws -> URL)?
    /// 小读缓存（目录/描述符反复读同一扇区时省请求）。
    private var cache: [String: Data] = [:]
    private var cacheOrder: [String] = []

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.httpMaximumConnectionsPerHost = 6
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    init(url: URL, userAgent: String, expectedSize: UInt64?,
         refreshURL: (@Sendable () async throws -> URL)?) {
        self.url = url
        self.userAgent = userAgent
        self.knownSize = (expectedSize ?? 0) > 0 ? expectedSize : nil
        self.refreshURL = refreshURL
    }

    /// ISO 总大小：优先直链 Content-Range 的 total，
    /// 其次调用方给的文件大小。
    var totalSize: UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return knownSize
    }

    /// 精确读 length 字节；allowShort 时到文件尾可少读
    /// （探大小/读尾部描述符用）。
    func read(offset: UInt64, length: Int,
              allowShort: Bool = false) async throws -> Data {
        guard length > 0, length <= 16 * 1024 * 1024 else {
            throw ISOPlaybackError.invalidImage("内部读取长度异常。")
        }
        if let size = totalSize {
            if offset >= size {
                if allowShort { return Data() }
                throw ISOPlaybackError.invalidImage(
                    "读取位置超出 ISO 文件大小，镜像可能损坏或截断。")
            }
            if !allowShort, offset + UInt64(length) > size {
                throw ISOPlaybackError.invalidImage(
                    "读取范围超出 ISO 文件大小，镜像可能损坏或截断。")
            }
        }
        let cacheKey = "\(offset)-\(length)"
        if length <= 256 * 1024 {
            lock.lock()
            let cached = cache[cacheKey]
            lock.unlock()
            if let cached { return cached }
        }
        var data: Data
        do {
            data = try await performRead(offset: offset, length: length)
        } catch let error as ISOPlaybackError {
            // 直链过期（401/403/410）：重取直链只重试一次。
            guard case .httpStatus(let code) = error,
                  [401, 403, 410].contains(code),
                  let refreshURL else { throw error }
            let fresh = try await refreshURL()
            lock.lock()
            url = fresh
            lock.unlock()
            data = try await performRead(offset: offset, length: length)
        }
        if data.count != length, !allowShort {
            throw ISOPlaybackError.invalidImage(
                "ISO 数据读取不完整（要 \(length) 字节，只拿到 \(data.count)），镜像可能截断或直链中断。")
        }
        if length <= 256 * 1024, data.count == length {
            lock.lock()
            if cache[cacheKey] == nil {
                cacheOrder.append(cacheKey)
                if cacheOrder.count > 64 {
                    cache.removeValue(forKey: cacheOrder.removeFirst())
                }
            }
            cache[cacheKey] = data
            lock.unlock()
        }
        return data
    }

    private func performRead(offset: UInt64,
                             length: Int) async throws -> Data {
        lock.lock()
        let currentURL = url
        lock.unlock()
        var request = URLRequest(url: currentURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 45
        // 直链绑定获取时的 UA，必须带同一个（见 Pan115Client）。
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(
            "bytes=\(offset)-\(offset + UInt64(length) - 1)",
            forHTTPHeaderField: "Range")
        let download = RangeDownload(
            expectedLength: length, expectedStart: offset)
        let (data, total) = try await download.run(
            request: request, session: Self.session)
        if let total, total > 0 {
            lock.lock()
            knownSize = total
            lock.unlock()
        }
        return data
    }
}

/// 单次 Range 下载：用 task 级 delegate 在响应头阶段
/// 就判定 206/200/错误码，200 立即取消（不下整文件），
/// 数据攒够期望长度立即结束。URLSession 默认跟随重定向，
/// UA 头在重定向时保留。
private final class RangeDownload: NSObject, URLSessionDataDelegate,
    @unchecked Sendable {
    private let expectedLength: Int
    private let expectedStart: UInt64
    private let lock = NSLock()
    private var continuation:
        CheckedContinuation<(Data, UInt64?), Error>?
    private var data = Data()
    private var failure: Error?
    private var totalSize: UInt64?
    private var finished = false

    init(expectedLength: Int, expectedStart: UInt64) {
        self.expectedLength = expectedLength
        self.expectedStart = expectedStart
    }

    private var ownSession: URLSession?

    func run(request: URLRequest,
             session: URLSession) async throws -> (Data, UInt64?) {
        try await withCheckedThrowingContinuation { continuation in
            // 本 SDK 无 dataTask(with:delegate:) 重载，改用
            // 自有 session 挂 delegate，finish 时 invalidate。
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 45
            config.waitsForConnectivity = false
            let own = URLSession(configuration: config,
                                 delegate: self, delegateQueue: nil)
            lock.lock()
            self.continuation = continuation
            self.ownSession = own
            lock.unlock()
            let task = own.dataTask(with: request)
            task.resume()
        }
    }

    private func finish(_ result: Result<(Data, UInt64?), Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let own = ownSession
        ownSession = nil
        lock.unlock()
        own?.finishTasksAndInvalidate()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            lock.lock()
            failure = ISOPlaybackError.network("直链返回了非 HTTP 响应。")
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        switch http.statusCode {
        case 206:
            if let range = http.value(forHTTPHeaderField: "Content-Range") {
                // 形如 bytes 1048576-2097151/7340032000 或 .../*
                let parsed = Self.parseContentRange(range)
                if let start = parsed.start, start != expectedStart {
                    lock.lock()
                    failure = ISOPlaybackError.invalidImage(
                        "直链返回的数据位置对不上（Content-Range 起点 \(start)，期望 \(expectedStart)）。")
                    lock.unlock()
                    completionHandler(.cancel)
                    return
                }
                lock.lock()
                totalSize = parsed.total
                lock.unlock()
            }
            completionHandler(.allow)
        case 200:
            lock.lock()
            failure = ISOPlaybackError.rangeUnsupported
            lock.unlock()
            completionHandler(.cancel)
        default:
            lock.lock()
            failure = ISOPlaybackError.httpStatus(http.statusCode)
            lock.unlock()
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive chunk: Data) {
        lock.lock()
        let room = expectedLength - data.count
        if room > 0 {
            data.append(chunk.prefix(room))
        }
        let complete = data.count >= expectedLength
        let snapshot = data
        let total = totalSize
        lock.unlock()
        if complete {
            finish(.success((snapshot, total)))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        lock.lock()
        let failure = self.failure
        let snapshot = data
        let total = totalSize
        lock.unlock()
        if let failure {
            finish(.failure(failure))
        } else if snapshot.count >= expectedLength {
            finish(.success((snapshot, total)))
        } else if let error {
            // 自己攒够后 cancel 的 -999 已被 finished 挡掉；
            // 走到这里是真中断。已拿到部分数据也算失败，
            // 上层精确读会报错、代理会断开让 VLC 重发 Range。
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain,
               nsError.code == NSURLErrorCancelled,
               !snapshot.isEmpty {
                finish(.success((snapshot, total)))
            } else {
                finish(.failure(ISOPlaybackError.network(
                    error.localizedDescription)))
            }
        } else {
            // 正常结束但字节不够：多半读到文件尾，
            // 交给上层按 allowShort 决定。
            finish(.success((snapshot, total)))
        }
    }

    private static func parseContentRange(_ value: String)
        -> (start: UInt64?, total: UInt64?) {
        // "bytes START-END/TOTAL"
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes ") else {
            return (nil, nil)
        }
        let rest = trimmed.dropFirst(6)
        let slashParts = rest.split(separator: "/")
        guard slashParts.count == 2 else { return (nil, nil) }
        let start = slashParts[0].split(separator: "-").first
            .flatMap { UInt64($0.trimmingCharacters(in: .whitespaces)) }
        let totalText = slashParts[1]
            .trimmingCharacters(in: .whitespaces)
        let total = totalText == "*" ? nil : UInt64(totalText)
        return (start, total)
    }
}

// MARK: - 小端字段安全读取（不可信输入，越界返回 nil）

private func le16(_ bytes: [UInt8], _ offset: Int) -> UInt16? {
    guard offset >= 0, offset + 2 <= bytes.count else { return nil }
    return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
}

private func le32(_ bytes: [UInt8], _ offset: Int) -> UInt32? {
    guard offset >= 0, offset + 4 <= bytes.count else { return nil }
    return UInt32(bytes[offset])
        | UInt32(bytes[offset + 1]) << 8
        | UInt32(bytes[offset + 2]) << 16
        | UInt32(bytes[offset + 3]) << 24
}

private func le64(_ bytes: [UInt8], _ offset: Int) -> UInt64? {
    guard let low = le32(bytes, offset),
          let high = le32(bytes, offset + 4) else { return nil }
    return UInt64(low) | UInt64(high) << 32
}

// MARK: - 主片流候选与选择

/// 一个候选文件（或 DVD 标题集拼好的一组 VOB）。
private struct ISOCandidate {
    /// 路径分量（原样大小写），如 ["BDMV", "STREAM", "00001.m2ts"]。
    var path: [String]
    var size: UInt64
    var parts: [(extents: [ISORawExtent], size: UInt64)]

    var fileName: String { path.last ?? "" }
    var upperPath: [String] { path.map { $0.uppercased() } }
    var fileExtension: String {
        (fileName as NSString).pathExtension.lowercased()
    }
}

/// 从候选里挑主片流：
/// 蓝光 = BDMV/STREAM 最大 .m2ts（无缝分支 seamless
/// branching 的多段主片只取最大一段，是已知局限）；
/// DVD = VIDEO_TS 里总长最大的 VTS 标题集，
/// VTS_xx_1.VOB…n 按序虚拟拼接，跳过 _0 菜单；
/// 结构不标准时退到任意位置最大的 m2ts / vob。
private enum ISOMainStreamSelector {
    static func select(from candidates: [ISOCandidate]) throws
        -> ISOVirtualStream {
        let usable = candidates.filter { $0.size > 0 }
        // 蓝光优先：BDMV/STREAM 下的 m2ts/mts。
        let bdStreams = usable.filter {
            let upper = $0.upperPath
            return upper.count >= 3
                && upper[upper.count - 3] == "BDMV"
                && upper[upper.count - 2] == "STREAM"
                && ["m2ts", "mts"].contains($0.fileExtension)
        }
        if let best = bdStreams.max(by: { $0.size < $1.size }) {
            return try ISOVirtualStream.make(
                parts: best.parts, fileName: "movie.m2ts",
                contentType: "video/mp2t",
                sourceDescription:
                    "蓝光主片流 \(best.path.joined(separator: "/"))")
        }
        // DVD：VIDEO_TS 标题集分组。
        if let stream = try dvdStream(from: usable) {
            return stream
        }
        // 兜底：任意位置最大的 m2ts，再不行最大的 vob。
        if let best = usable
            .filter({ ["m2ts", "mts"].contains($0.fileExtension) })
            .max(by: { $0.size < $1.size }) {
            return try ISOVirtualStream.make(
                parts: best.parts, fileName: "movie.m2ts",
                contentType: "video/mp2t",
                sourceDescription:
                    "主片流 \(best.path.joined(separator: "/"))")
        }
        if let best = usable
            .filter({ $0.fileExtension == "vob" })
            .max(by: { $0.size < $1.size }) {
            return try ISOVirtualStream.make(
                parts: best.parts, fileName: "movie.vob",
                contentType: "video/mpeg",
                sourceDescription:
                    "主片流 \(best.path.joined(separator: "/"))")
        }
        throw ISOPlaybackError.noMainStream(
            "没找到 BDMV/STREAM 的 m2ts，也没找到 VIDEO_TS 的 VOB。")
    }

    private static func dvdStream(from candidates: [ISOCandidate])
        throws -> ISOVirtualStream? {
        let vobs = candidates.filter {
            $0.upperPath.contains("VIDEO_TS")
                && $0.fileExtension == "vob"
        }
        guard !vobs.isEmpty else { return nil }
        // VTS_xx_y.VOB：xx 标题集号，y 分段号（0=菜单跳过）。
        var groups: [Int: [(part: Int, candidate: ISOCandidate)]] = [:]
        for vob in vobs {
            let name = vob.fileName.uppercased()
            let stem = (name as NSString).deletingPathExtension
            let pieces = stem.split(separator: "_")
            guard pieces.count == 3, pieces[0] == "VTS",
                  let title = Int(pieces[1]),
                  let part = Int(pieces[2]), part >= 1
            else { continue }
            groups[title, default: []].append((part, vob))
        }
        if let best = groups.values.max(by: {
            $0.reduce(UInt64(0)) { $0 + $1.candidate.size }
                < $1.reduce(UInt64(0)) { $0 + $1.candidate.size }
        }) {
            let ordered = best.sorted { $0.part < $1.part }
            return try ISOVirtualStream.make(
                parts: ordered.flatMap { $0.candidate.parts },
                fileName: "movie.vob", contentType: "video/mpeg",
                sourceDescription:
                    "DVD 主标题集 \(ordered.count) 段 VOB 拼接")
        }
        // 没有标准 VTS 命名：取最大的非菜单 VOB；
        // 只剩 VIDEO_TS.VOB 也凑合播它。
        let nonMenu = vobs.filter {
            $0.fileName.uppercased() != "VIDEO_TS.VOB"
        }
        if let best = (nonMenu.isEmpty ? vobs : nonMenu)
            .max(by: { $0.size < $1.size }) {
            return try ISOVirtualStream.make(
                parts: best.parts, fileName: "movie.vob",
                contentType: "video/mpeg",
                sourceDescription:
                    "DVD 主片流 \(best.path.joined(separator: "/"))")
        }
        return nil
    }
}

/// 解析入口：先 UDF（蓝光 2.5 只有 UDF；DVD 桥盘
/// UDF 与 ISO9660 并存时 UDF 名字/大文件更可靠），
/// UDF 不通再 ISO9660/Joliet；两路都失败合并报错。
enum ISOPlaybackParser {
    static func parse(reader: ISOUpstreamReader) async throws
        -> ISOVirtualStream {
        // 先探总大小：读首扇区顺带从 Content-Range 拿到
        // total；直链不支持 Range 会在这里直接报错。
        if reader.totalSize == nil {
            _ = try await reader.read(offset: 0, length: 2048,
                                      allowShort: true)
        }
        guard let isoSize = reader.totalSize, isoSize > 0 else {
            throw ISOPlaybackError.invalidImage(
                "无法确认 ISO 文件大小（直链未返回总长度），内置播放源无法解析。")
        }
        var failures: [String] = []
        do {
            let candidates = try await UDFFileSystem(
                reader: reader, isoSize: isoSize).candidates()
            let stream = try ISOMainStreamSelector.select(
                from: candidates)
            try validate(stream, isoSize: isoSize)
            return stream
        } catch {
            failures.append("UDF：\(error.localizedDescription)")
        }
        do {
            let candidates = try await ISO9660FileSystem(
                reader: reader, isoSize: isoSize).candidates()
            let stream = try ISOMainStreamSelector.select(
                from: candidates)
            try validate(stream, isoSize: isoSize)
            return stream
        } catch {
            failures.append("ISO9660：\(error.localizedDescription)")
        }
        throw ISOPlaybackError.noMainStream(
            failures.joined(separator: "；"))
    }

    /// extent 必须落在 ISO 内（防损坏镜像把代理指到
    /// 文件外无限报错）。
    private static func validate(_ stream: ISOVirtualStream,
                                 isoSize: UInt64) throws {
        for extent in stream.extents {
            guard let offset = extent.isoOffset else { continue }
            guard offset < isoSize,
                  extent.length <= isoSize - offset else {
                throw ISOPlaybackError.invalidImage(
                    "主片流 extent 超出 ISO 文件范围，镜像可能损坏。")
            }
        }
    }
}

// MARK: - ISO9660 / Joliet（DVD）

private struct ISO9660Entry {
    var name: String
    var isDirectory: Bool
    var size: UInt64
    var extents: [ISORawExtent]
}

/// ISO9660：卷描述符（扇区 16 起）→ 根目录记录 →
/// 目录 extent 递归。PVD 名字 8.3 大写（VIDEO_TS/
/// VTS_01_1.VOB、BDMV/STREAM/00000.M2TS 都够用）先试，
/// 不通再 Joliet（UTF-16BE 长名）。多 extent 文件
/// （标志 128 的连续同名记录）合并，蓝光桥盘大 m2ts
/// 靠这个。扇区固定 2048（DVD/BD 镜像标准）。
private final class ISO9660FileSystem {
    private let reader: ISOUpstreamReader
    private let isoSize: UInt64
    private static let sectorSize: UInt64 = 2048

    init(reader: ISOUpstreamReader, isoSize: UInt64) {
        self.reader = reader
        self.isoSize = isoSize
    }

    func candidates() async throws -> [ISOCandidate] {
        let roots = try await volumeRoots()
        guard !roots.isEmpty else {
            throw ISOPlaybackError.invalidImage(
                "没有 ISO9660 卷描述符（不是标准 ISO 镜像，或为纯 UDF 盘）。")
        }
        // PVD 在前、Joliet 在后；哪棵树找到片流用哪棵。
        var lastError: Error?
        for root in roots {
            do {
                let found = try await collect(root: root)
                if found.contains(where: {
                    ["m2ts", "mts", "vob"].contains($0.fileExtension)
                }) {
                    return found
                }
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        return []
    }

    private struct VolumeRoot {
        var extentBlock: UInt32
        var size: UInt32
        var joliet: Bool
    }

    private func volumeRoots() async throws -> [VolumeRoot] {
        var primary: VolumeRoot?
        var joliet: VolumeRoot?
        // 描述符从扇区 16 起，正常 2-3 个就到终止符；
        // 上限 64 个扇区防损坏镜像无限读。
        for sector in 16..<80 {
            let offset = UInt64(sector) * Self.sectorSize
            guard offset + Self.sectorSize <= isoSize else { break }
            let data = try await reader.read(
                offset: offset, length: Int(Self.sectorSize))
            let bytes = [UInt8](data)
            guard bytes.count >= 190,
                  bytes[1] == 0x43, bytes[2] == 0x44, // C D
                  bytes[3] == 0x30, bytes[4] == 0x30, // 0 0
                  bytes[5] == 0x31 // 1
            else {
                if sector == 16 {
                    throw ISOPlaybackError.invalidImage(
                        "扇区 16 没有 CD001 标识，不是 ISO9660 镜像。")
                }
                break
            }
            let type = bytes[0]
            if type == 255 { break }
            guard type == 1 || type == 2 else { continue }
            // 根目录记录在描述符偏移 156，extent 在 +2，
            // 大小在 +10（小端）。
            guard let block = le32(bytes, 156 + 2),
                  let size = le32(bytes, 156 + 10),
                  block > 0, size > 0 else { continue }
            if type == 1 {
                if primary == nil {
                    primary = VolumeRoot(extentBlock: block,
                                         size: size, joliet: false)
                }
            } else {
                // Joliet 转义序列 %/@、%/C、%/E 在偏移 88。
                let escape = Array(bytes[88..<min(91, bytes.count)])
                let isJoliet = escape.count == 3
                    && escape[0] == 0x25 && escape[1] == 0x2F
                    && [0x40, 0x43, 0x45].contains(escape[2])
                if isJoliet, joliet == nil {
                    joliet = VolumeRoot(extentBlock: block,
                                        size: size, joliet: true)
                }
            }
        }
        return [primary, joliet].compactMap { $0 }
    }

    private func collect(root: VolumeRoot) async throws
        -> [ISOCandidate] {
        let rootEntries = try await listDirectory(
            block: root.extentBlock, size: root.size,
            joliet: root.joliet)
        var candidates: [ISOCandidate] = []
        var targeted = false
        for entry in rootEntries where entry.isDirectory {
            switch entry.name.uppercased() {
            case "VIDEO_TS":
                targeted = true
                let files = try await listDirectory(
                    entry: entry, joliet: root.joliet)
                candidates += files.filter { !$0.isDirectory }.map {
                    candidate(path: ["VIDEO_TS", $0.name], entry: $0)
                }
            case "BDMV":
                let bdmv = try await listDirectory(
                    entry: entry, joliet: root.joliet)
                if let streamDir = bdmv.first(where: {
                    $0.isDirectory
                        && $0.name.uppercased() == "STREAM"
                }) {
                    targeted = true
                    let files = try await listDirectory(
                        entry: streamDir, joliet: root.joliet)
                    candidates += files
                        .filter { !$0.isDirectory }.map {
                            candidate(
                                path: ["BDMV", "STREAM", $0.name],
                                entry: $0)
                        }
                }
            default:
                break
            }
        }
        if targeted { return candidates }
        // 结构不标准：全盘递归找 m2ts/vob（深度/目录数封顶）。
        var visitedDirs = 0
        func walk(entries: [ISO9660Entry], path: [String],
                  depth: Int) async throws {
            guard depth <= 6, visitedDirs <= 256 else { return }
            for entry in entries {
                if entry.isDirectory {
                    visitedDirs += 1
                    let children = try await self.listDirectory(
                        entry: entry, joliet: root.joliet)
                    try await walk(entries: children,
                                   path: path + [entry.name],
                                   depth: depth + 1)
                } else if ["m2ts", "mts", "vob"].contains(
                    (entry.name as NSString).pathExtension
                        .lowercased()) {
                    candidates.append(candidate(
                        path: path + [entry.name], entry: entry))
                }
                if candidates.count > 4096 { return }
            }
        }
        try await walk(entries: rootEntries, path: [], depth: 0)
        return candidates
    }

    private func candidate(path: [String], entry: ISO9660Entry)
        -> ISOCandidate {
        ISOCandidate(path: path, size: entry.size,
                     parts: [(entry.extents, entry.size)])
    }

    private func listDirectory(entry: ISO9660Entry, joliet: Bool)
        async throws -> [ISO9660Entry] {
        // 目录 extent 只取第一段（目录不会碎片到多 extent
        // 还跨段，标准实现都按首段连续读）。
        guard let first = entry.extents.first,
              let offset = first.isoOffset else {
            throw ISOPlaybackError.invalidImage(
                "目录 \(entry.name) 没有可读 extent。")
        }
        return try await listDirectory(
            offset: offset, size: entry.size, joliet: joliet)
    }

    private func listDirectory(block: UInt32, size: UInt32,
                               joliet: Bool) async throws
        -> [ISO9660Entry] {
        try await listDirectory(
            offset: UInt64(block) * Self.sectorSize,
            size: UInt64(size), joliet: joliet)
    }

    private func listDirectory(offset: UInt64, size: UInt64,
                               joliet: Bool) async throws
        -> [ISO9660Entry] {
        guard size > 0, size <= 8 * 1024 * 1024,
              offset < isoSize, size <= isoSize - offset else {
            throw ISOPlaybackError.invalidImage(
                "目录大小/位置异常（\(size) 字节 @ \(offset)）。")
        }
        let data = try await reader.read(
            offset: offset, length: Int(size))
        let bytes = [UInt8](data)
        var entries: [ISO9660Entry] = []
        var lastWasMultiExtent = false
        var position = 0
        while position < bytes.count {
            let recordLength = Int(bytes[position])
            if recordLength == 0 {
                // 扇区尾填充：跳到下一扇区边界。
                let next = (position / 2048 + 1) * 2048
                if next <= position { break }
                position = next
                continue
            }
            guard recordLength >= 34,
                  position + recordLength <= bytes.count,
                  entries.count <= 8192 else { break }
            let record = Array(
                bytes[position..<(position + recordLength)])
            position += recordLength
            guard let block = le32(record, 2),
                  let fileSize = le32(record, 10) else { continue }
            let flags = record[25]
            let nameLength = Int(record[32])
            guard nameLength >= 1, nameLength <= 255,
                  33 + nameLength <= record.count else { continue }
            let nameBytes = Array(record[33..<(33 + nameLength)])
            // "." / ".." 是单字节 0x00 / 0x01。
            if nameLength == 1,
               nameBytes[0] == 0 || nameBytes[0] == 1 {
                lastWasMultiExtent = false
                continue
            }
            let name = Self.decodeName(nameBytes, joliet: joliet)
            guard !name.isEmpty else {
                lastWasMultiExtent = false
                continue
            }
            let isDirectory = flags & 0x02 != 0
            let isMulti = flags & 0x80 != 0
            let extent = ISORawExtent(
                isoOffset: UInt64(block) * Self.sectorSize,
                length: UInt64(fileSize))
            // 多 extent 文件：连续同名记录合并成一个文件，
            // 总大小为各段之和。
            if lastWasMultiExtent, var last = entries.last,
               last.name == name, !isDirectory {
                last.size += UInt64(fileSize)
                last.extents.append(extent)
                entries[entries.count - 1] = last
            } else {
                entries.append(ISO9660Entry(
                    name: name, isDirectory: isDirectory,
                    size: UInt64(fileSize), extents: [extent]))
            }
            lastWasMultiExtent = isMulti
        }
        return entries
    }

    private static func decodeName(_ bytes: [UInt8],
                                   joliet: Bool) -> String {
        var name: String
        if joliet {
            // UTF-16BE。
            var units: [UInt16] = []
            var index = 0
            while index + 1 < bytes.count {
                units.append(UInt16(bytes[index]) << 8
                    | UInt16(bytes[index + 1]))
                index += 2
            }
            name = String(decoding: units, as: UTF16.self)
        } else {
            name = String(bytes: bytes, encoding: .ascii)
                ?? String(decoding: bytes, as: UTF8.self)
        }
        // 去版本后缀 ;1 与尾随点（"VIDEO_TS." / "FILE.;1"）。
        if let semicolon = name.firstIndex(of: ";") {
            name = String(name[..<semicolon])
        }
        while name.hasSuffix(".") { name.removeLast() }
        return name.trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - UDF（蓝光 2.5 / DVD UDF 桥，ECMA-167）

private struct UDFPartition {
    var number: Int
    var startingSector: UInt64
    var lengthSectors: UInt64
}

private struct UDFPartitionMap {
    var partitionNumber: Int
    /// 类型 2（元数据分区，UDF 2.50 蓝光）：文件系统
    /// 元数据不在分区开头，而在元数据文件里，逻辑块要
    /// 加上这个偏移；镜像位置是备份（主元数据损坏时用）。
    var metadataLocation: UInt64?
    var metadataMirrorLocation: UInt64?
}

private struct UDFEntry {
    var isDirectory: Bool
    var size: UInt64
    var extents: [ISORawExtent]
    /// 分配类型 3（内嵌数据）：小目录直接把内容放在
    /// 文件条目里。
    var embeddedData: Data?
}

private struct UDFDirectoryItem {
    var name: String
    var isDirectoryHint: Bool
    var icbLength: UInt32
    var icbBlock: UInt32
    var icbPartitionRef: Int
}

/// UDF 解析：锚点（扇区 256）→ 主卷描述符序列
/// （分区描述符 + 逻辑卷描述符/分区映射表）→
/// 文件集描述符 → 根目录 ICB → 目录文件标识描述符
/// 递归。文件条目（261）/扩展文件条目（266）的
/// 分配描述符支持 short/long/extended 三种与
/// continuation（碎片化大文件），稀疏 extent 记零填充。
/// 蓝光元数据分区（类型 2 映射）与镜像备份都处理：
/// 主元数据读不通时整路换镜像重试一次。
private final class UDFFileSystem: @unchecked Sendable {
    private let reader: ISOUpstreamReader
    private let isoSize: UInt64
    private var blockSize: UInt64 = 2048
    private var partitions: [Int: UDFPartition] = [:]
    private var maps: [UDFPartitionMap] = []
    private var rootICB: (block: UInt32, partitionRef: Int,
                          length: UInt32)?
    private var useMirror = false
    private var hasMirror = false

    init(reader: ISOUpstreamReader, isoSize: UInt64) {
        self.reader = reader
        self.isoSize = isoSize
    }

    func candidates() async throws -> [ISOCandidate] {
        do {
            useMirror = false
            return try await loadAndCollect()
        } catch {
            // 主元数据文件损坏/读不通时换镜像元数据重试；
            // 没有镜像就把原错误抛给上层走 ISO9660。
            guard hasMirror else { throw error }
            useMirror = true
            partitions = [:]
            maps = []
            rootICB = nil
            return try await loadAndCollect()
        }
    }

    private func loadAndCollect() async throws -> [ISOCandidate] {
        try await loadVolume()
        guard let rootICB else {
            throw ISOPlaybackError.invalidImage("UDF 没有根目录 ICB。")
        }
        let rootEntry = try await readFileEntry(
            block: rootICB.block, partitionRef: rootICB.partitionRef,
            icbLength: rootICB.length)
        let rootItems = try await listDirectory(rootEntry)
        var refs: [(path: [String], item: UDFDirectoryItem)] = []
        var targeted = false
        for item in rootItems {
            switch item.name.uppercased() {
            case "VIDEO_TS":
                targeted = true
                let dir = try await readFileEntry(item)
                for child in try await listDirectory(dir)
                where !child.isDirectoryHint {
                    refs.append((["VIDEO_TS", child.name], child))
                }
            case "BDMV":
                let dir = try await readFileEntry(item)
                let bdmvItems = try await listDirectory(dir)
                if let streamDir = bdmvItems.first(where: {
                    $0.name.uppercased() == "STREAM"
                }) {
                    targeted = true
                    let streamEntry = try await readFileEntry(streamDir)
                    for child in try await listDirectory(streamEntry)
                    where !child.isDirectoryHint {
                        refs.append(
                            (["BDMV", "STREAM", child.name], child))
                    }
                }
            default:
                break
            }
        }
        if !targeted {
            refs = try await genericWalk(rootItems: rootItems)
        }
        // 只为片流文件读文件条目（拿大小+extents），
        // 其余文件不读，省请求。条目读失败的单个跳过，
        // 全失败才报错（尽力而为）。
        let streamRefs = refs.filter {
            ["m2ts", "mts", "vob"].contains(
                (($0.path.last ?? "") as NSString).pathExtension
                    .lowercased())
        }
        guard !streamRefs.isEmpty else { return [] }
        return try await fetchCandidates(streamRefs)
    }

    /// 结构不标准时全盘递归收集片流文件引用
    /// （深度/目录数/条目数封顶，防环用已访 ICB 集合）。
    private func genericWalk(rootItems: [UDFDirectoryItem])
        async throws -> [(path: [String], item: UDFDirectoryItem)] {
        var refs: [(path: [String], item: UDFDirectoryItem)] = []
        var visited = Set<String>()
        var dirCount = 0
        func walk(items: [UDFDirectoryItem], path: [String],
                  depth: Int) async throws {
            guard depth <= 6, dirCount <= 256,
                  refs.count <= 4096 else { return }
            for item in items {
                if item.isDirectoryHint {
                    let key = "\(item.icbPartitionRef)-\(item.icbBlock)"
                    guard visited.insert(key).inserted else { continue }
                    dirCount += 1
                    guard let entry = try? await self.readFileEntry(item),
                          entry.isDirectory,
                          let children = try? await self.listDirectory(entry)
                    else { continue }
                    try await walk(items: children,
                                   path: path + [item.name],
                                   depth: depth + 1)
                } else {
                    refs.append((path + [item.name], item))
                }
            }
        }
        try await walk(items: rootItems, path: [], depth: 0)
        return refs
    }

    /// 并发读候选文件条目（每批 8 个）：STREAM 里
    /// 几百个 m2ts 时逐个串行读会慢到不可用。
    private func fetchCandidates(
        _ refs: [(path: [String], item: UDFDirectoryItem)]
    ) async throws -> [ISOCandidate] {
        var candidates: [ISOCandidate] = []
        var firstError: Error?
        let capped = Array(refs.prefix(1024))
        var index = 0
        while index < capped.count {
            let batch = Array(capped[index..<min(index + 8,
                                                  capped.count)])
            index += batch.count
            let results = await withTaskGroup(
                of: (Int, Result<ISOCandidate, Error>).self
            ) { group in
                for (offset, ref) in batch.enumerated() {
                    group.addTask { [self] in
                        do {
                            let entry = try await readFileEntry(ref.item)
                            return (offset, .success(ISOCandidate(
                                path: ref.path, size: entry.size,
                                parts: [(entry.extents, entry.size)])))
                        } catch {
                            return (offset, .failure(error))
                        }
                    }
                }
                var collected: [(Int, Result<ISOCandidate, Error>)] = []
                for await result in group { collected.append(result) }
                return collected.sorted { $0.0 < $1.0 }
            }
            for (_, result) in results {
                switch result {
                case .success(let candidate):
                    if candidate.size > 0 {
                        candidates.append(candidate)
                    }
                case .failure(let error):
                    if firstError == nil { firstError = error }
                }
            }
        }
        if candidates.isEmpty, let firstError { throw firstError }
        return candidates
    }

    // MARK: 卷结构

    private func loadVolume() async throws {
        // 锚点卷描述符指针固定在扇区 256（2048 字节扇区）。
        let anchorOffset: UInt64 = 256 * 2048
        guard anchorOffset + 2048 <= isoSize else {
            throw ISOPlaybackError.invalidImage(
                "镜像太小，没有 UDF 锚点（扇区 256）。")
        }
        let anchor = [UInt8](try await reader.read(
            offset: anchorOffset, length: 2048))
        guard le16(anchor, 0) == 2 else {
            throw ISOPlaybackError.invalidImage(
                "扇区 256 不是 UDF 锚点描述符（纯 ISO9660 盘）。")
        }
        // 主卷描述符序列 extent：长度 @16、位置 @20。
        guard let vdsLength = le32(anchor, 16),
              let vdsLocation = le32(anchor, 20),
              vdsLength > 0, vdsLength <= 4 * 1024 * 1024,
              vdsLocation > 0 else {
            throw ISOPlaybackError.invalidImage(
                "UDF 主卷描述符序列位置异常。")
        }
        let vdsOffset = UInt64(vdsLocation) * 2048
        guard vdsOffset < isoSize,
              UInt64(vdsLength) <= isoSize - vdsOffset else {
            throw ISOPlaybackError.invalidImage(
                "UDF 卷描述符序列超出镜像范围。")
        }
        let vds = [UInt8](try await reader.read(
            offset: vdsOffset, length: Int(vdsLength)))
        var fsdBlock: UInt32?
        var fsdPartitionRef: Int?
        var position = 0
        while position + 16 <= vds.count {
            guard let tag = le16(vds, position) else { break }
            if tag == 8 { break } // 终止描述符
            let descriptor = Array(
                vds[position..<min(position + 2048, vds.count)])
            switch tag {
            case 5: // 分区描述符
                if let number = le16(descriptor, 22),
                   let start = le32(descriptor, 188),
                   let length = le32(descriptor, 192) {
                    partitions[Int(number)] = UDFPartition(
                        number: Int(number),
                        startingSector: UInt64(start),
                        lengthSectors: UInt64(length))
                }
            case 6: // 逻辑卷描述符
                if let parsed = parseLogicalVolume(descriptor) {
                    fsdBlock = parsed.fsdBlock
                    fsdPartitionRef = parsed.fsdPartitionRef
                }
            default:
                break
            }
            position += 2048
        }
        guard !partitions.isEmpty, !maps.isEmpty,
              let fsdBlock, let fsdPartitionRef else {
            throw ISOPlaybackError.invalidImage(
                "UDF 卷描述符不完整（缺分区/逻辑卷/文件集位置）。")
        }
        // 文件集描述符（tag 256）：根目录 ICB long_ad @400
        // （长度 @400、块 @404、分区引用 @408）。
        let fsd = [UInt8](try await readLogical(
            block: fsdBlock, partitionRef: fsdPartitionRef,
            length: Int(blockSize)))
        guard le16(fsd, 0) == 256,
              let rootLength = le32(fsd, 400),
              let rootBlock = le32(fsd, 404),
              let rootRef = le16(fsd, 408) else {
            throw ISOPlaybackError.invalidImage(
                "UDF 文件集描述符异常（tag 或根目录 ICB 不对）。")
        }
        rootICB = (rootBlock, Int(rootRef), rootLength)
    }

    /// 逻辑卷描述符：块大小 @208、文件集 long_ad 在
    /// contentsUse @244（块 @248、分区引用 @252）、
    /// 分区映射表长度 @276、映射数 @280、映射表 @452。
    private func parseLogicalVolume(_ descriptor: [UInt8])
        -> (fsdBlock: UInt32, fsdPartitionRef: Int)? {
        guard let parsedBlockSize = le32(descriptor, 208),
              [512, 1024, 2048, 4096].contains(parsedBlockSize),
              let fsdBlock = le32(descriptor, 248),
              let fsdRef = le16(descriptor, 252),
              let mapTableLength = le32(descriptor, 276),
              let mapCount = le32(descriptor, 280),
              mapCount >= 1, mapCount <= 16,
              mapTableLength <= 4096 else { return nil }
        blockSize = UInt64(parsedBlockSize)
        var parsedMaps: [UDFPartitionMap] = []
        var offset = 452
        let tableEnd = min(452 + Int(mapTableLength),
                           descriptor.count)
        for _ in 0..<mapCount {
            guard offset + 2 <= tableEnd else { return nil }
            let type = descriptor[offset]
            let length = Int(descriptor[offset + 1])
            guard length >= 2, offset + length <= tableEnd else {
                return nil
            }
            switch type {
            case 1: // 物理分区：分区号 @+4
                guard length >= 6,
                      let number = le16(descriptor, offset + 4)
                else { return nil }
                parsedMaps.append(UDFPartitionMap(
                    partitionNumber: Int(number),
                    metadataLocation: nil,
                    metadataMirrorLocation: nil))
            case 2: // 元数据分区（UDF 2.50）：分区号 @+38，
                    // 元数据文件位置 @+40，镜像位置 @+44
                guard length >= 64,
                      let number = le16(descriptor, offset + 38),
                      let metadata = le32(descriptor, offset + 40),
                      let mirror = le32(descriptor, offset + 44)
                else { return nil }
                parsedMaps.append(UDFPartitionMap(
                    partitionNumber: Int(number),
                    metadataLocation: UInt64(metadata),
                    metadataMirrorLocation: UInt64(mirror)))
                if mirror != metadata { hasMirror = true }
            default:
                // 未知映射类型占位保住下标，引用到它时报错。
                parsedMaps.append(UDFPartitionMap(
                    partitionNumber: -1, metadataLocation: nil,
                    metadataMirrorLocation: nil))
            }
            offset += length
        }
        maps = parsedMaps
        return (fsdBlock, Int(fsdRef))
    }

    /// 逻辑块 → ISO 字节偏移：物理分区起始扇区 +
    /// （元数据分区再加元数据文件偏移）+ 块号，
    /// 乘块大小。全部边界检查。
    private func byteOffset(block: UInt32, partitionRef: Int)
        throws -> UInt64 {
        guard maps.indices.contains(partitionRef) else {
            throw ISOPlaybackError.invalidImage(
                "UDF 分区引用 \(partitionRef) 超出映射表。")
        }
        let map = maps[partitionRef]
        guard let partition = partitions[map.partitionNumber] else {
            throw ISOPlaybackError.invalidImage(
                "UDF 分区 \(map.partitionNumber) 没有分区描述符。")
        }
        var sector = partition.startingSector
        if let metadata = map.metadataLocation {
            sector += (useMirror
                ? (map.metadataMirrorLocation ?? metadata)
                : metadata)
        }
        sector += UInt64(block)
        let (offset, overflow) = sector
            .multipliedReportingOverflow(by: blockSize)
        guard !overflow, offset < isoSize else {
            throw ISOPlaybackError.invalidImage(
                "UDF 逻辑块 \(block)（分区引用 \(partitionRef)）超出镜像范围。")
        }
        return offset
    }

    private func readLogical(block: UInt32, partitionRef: Int,
                             length: Int) async throws -> Data {
        guard length > 0, length <= 16 * 1024 * 1024 else {
            throw ISOPlaybackError.invalidImage("UDF 读取长度异常。")
        }
        let offset = try byteOffset(block: block,
                                    partitionRef: partitionRef)
        guard UInt64(length) <= isoSize - offset else {
            throw ISOPlaybackError.invalidImage(
                "UDF 读取范围超出镜像大小。")
        }
        return try await reader.read(offset: offset, length: length)
    }

    // MARK: 文件条目与目录

    private func readFileEntry(_ item: UDFDirectoryItem)
        async throws -> UDFEntry {
        try await readFileEntry(block: item.icbBlock,
                                partitionRef: item.icbPartitionRef,
                                icbLength: item.icbLength)
    }

    /// 文件条目（261）/扩展文件条目（266）：
    /// icbTag @16（文件类型 @27、标志 @34，低 3 位是
    /// 分配描述符类型）、信息长度 @56；
    /// 261 的 EA/AD 长度 @168/@172、数据 @176 起；
    /// 266 的 @208/@212、数据 @216 起。
    private func readFileEntry(block: UInt32, partitionRef: Int,
                               icbLength: UInt32) async throws
        -> UDFEntry {
        let readLength = min(
            max(Int(blockSize), Int(icbLength)), 512 * 1024)
        let data = try await readLogical(
            block: block, partitionRef: partitionRef,
            length: readLength)
        let bytes = [UInt8](data)
        guard let tag = le16(bytes, 0), tag == 261 || tag == 266,
              bytes.count >= 216,
              let infoLength = le64(bytes, 56),
              let flags = le16(bytes, 34) else {
            throw ISOPlaybackError.invalidImage(
                "UDF 文件条目异常（tag \(le16(bytes, 0) ?? 0)，期望 261/266）。")
        }
        let fileType = bytes[27]
        let isDirectory = fileType == 4
        let allocationType = Int(flags & 0x07)
        let eaLengthOffset = tag == 261 ? 168 : 208
        let adLengthOffset = tag == 261 ? 172 : 212
        let dataStart = tag == 261 ? 176 : 216
        guard let eaLength = le32(bytes, eaLengthOffset),
              let adLength = le32(bytes, adLengthOffset),
              eaLength <= 256 * 1024, adLength <= 1024 * 1024
        else {
            throw ISOPlaybackError.invalidImage(
                "UDF 文件条目的属性/分配描述符长度异常。")
        }
        let adStart = dataStart + Int(eaLength)
        guard adStart <= bytes.count else {
            throw ISOPlaybackError.invalidImage(
                "UDF 文件条目数据区超出条目范围。")
        }
        if allocationType == 3 {
            // 内嵌：数据就在分配描述符区（小目录常见）。
            let available = min(Int(adLength),
                                bytes.count - adStart)
            let take = min(available, Int(min(infoLength,
                                              UInt64(Int.max))))
            return UDFEntry(
                isDirectory: isDirectory, size: infoLength,
                extents: [],
                embeddedData: Data(bytes[adStart..<(adStart + take)]))
        }
        guard [0, 1, 2].contains(allocationType) else {
            throw ISOPlaybackError.invalidImage(
                "UDF 分配描述符类型 \(allocationType) 不支持。")
        }
        let adBytes = Array(bytes[adStart..<min(
            adStart + Int(adLength), bytes.count)])
        let extents = try await parseAllocationDescriptors(
            adBytes, type: allocationType,
            defaultPartitionRef: partitionRef, depth: 0)
        return UDFEntry(isDirectory: isDirectory, size: infoLength,
                        extents: extents, embeddedData: nil)
    }

    /// 分配描述符串：short_ad 8 字节（长 @0、块 @4，
    /// 分区 = 条目所在分区）、long_ad 16 字节（长 @0、
    /// 块 @4、分区引用 @8）、extended_ad 20 字节
    /// （长 @0、位置块 @12、分区引用 @16）。
    /// 长度高 2 位：0 已记录、1/2 未记录（零填充）、
    /// 3 后续分配描述符 extent（碎片多时链下去）。
    private func parseAllocationDescriptors(
        _ bytes: [UInt8], type: Int, defaultPartitionRef: Int,
        depth: Int
    ) async throws -> [ISORawExtent] {
        guard depth <= 64 else {
            throw ISOPlaybackError.invalidImage(
                "UDF 分配描述符链太深，镜像可能损坏。")
        }
        let stride = type == 0 ? 8 : (type == 1 ? 16 : 20)
        var extents: [ISORawExtent] = []
        var totalLength: UInt64 = 0
        var offset = 0
        while offset + stride <= bytes.count {
            guard let rawLength = le32(bytes, offset) else { break }
            if rawLength == 0 { break }
            let kind = rawLength >> 30
            let length = UInt64(rawLength & 0x3FFF_FFFF)
            let block: UInt32?
            let partitionRef: Int
            switch type {
            case 0:
                block = le32(bytes, offset + 4)
                partitionRef = defaultPartitionRef
            case 1:
                block = le32(bytes, offset + 4)
                partitionRef = le16(bytes, offset + 8)
                    .map(Int.init) ?? -1
            default:
                block = le32(bytes, offset + 12)
                partitionRef = le16(bytes, offset + 16)
                    .map(Int.init) ?? -1
            }
            offset += stride
            guard length > 0, let block else { continue }
            if kind == 3 {
                // 后续 AD extent：读那一块继续解析。
                guard length <= 1024 * 1024 else {
                    throw ISOPlaybackError.invalidImage(
                        "UDF 后续分配描述符 extent 太大。")
                }
                let next = try await readLogical(
                    block: block, partitionRef: partitionRef,
                    length: Int(length))
                extents += try await parseAllocationDescriptors(
                    [UInt8](next), type: type,
                    defaultPartitionRef: defaultPartitionRef,
                    depth: depth + 1)
            } else if kind == 1 || kind == 2 {
                extents.append(ISORawExtent(isoOffset: nil,
                                            length: length))
                totalLength += length
            } else {
                let isoOffset = try byteOffset(
                    block: block, partitionRef: partitionRef)
                var extentLength = length
                // 尾 extent 的扇区填充可能越过镜像尾，
                // 钳到镜像内（拼流时还会按文件大小截）。
                if isoOffset + extentLength > isoSize {
                    extentLength = isoSize - isoOffset
                }
                if extentLength > 0 {
                    extents.append(ISORawExtent(
                        isoOffset: isoOffset, length: extentLength))
                    totalLength += extentLength
                }
            }
            guard extents.count <= 200_000,
                  totalLength <= isoSize + 64 * 1024 * 1024 else {
                throw ISOPlaybackError.invalidImage(
                    "UDF extent 数量/总长异常，镜像可能损坏。")
            }
        }
        return extents
    }

    /// 目录内容 = 一串文件标识描述符（tag 257）：
    /// 特征 @18（2=目录、4=已删、8=父目录）、
    /// 名字长 @19、ICB long_ad @20（长 @20、块 @24、
    /// 分区引用 @28）、实现用长度 @36、名字 @38+实现用，
    /// 总长对齐 4。名字 OSTA 压缩 Unicode：
    /// 首字节 8=8 位字符、16=UTF-16BE。
    private func listDirectory(_ entry: UDFEntry) async throws
        -> [UDFDirectoryItem] {
        let data: Data
        if let embedded = entry.embeddedData {
            data = embedded
        } else {
            guard entry.size > 0,
                  entry.size <= 16 * 1024 * 1024 else {
                throw ISOPlaybackError.invalidImage(
                    "UDF 目录大小异常（\(entry.size) 字节）。")
            }
            data = try await readVirtual(
                extents: entry.extents, size: entry.size)
        }
        let bytes = [UInt8](data)
        var items: [UDFDirectoryItem] = []
        var offset = 0
        while offset + 38 <= bytes.count {
            guard let tag = le16(bytes, offset) else { break }
            if tag != 257 {
                // 尾部零填充到扇区尾是正常的；非零垃圾报错。
                if bytes[offset...].allSatisfy({ $0 == 0 }) { break }
                throw ISOPlaybackError.invalidImage(
                    "UDF 目录项 tag 异常（\(tag)，期望 257）。")
            }
            let characteristics = bytes[offset + 18]
            let nameLength = Int(bytes[offset + 19])
            guard let icbLength = le32(bytes, offset + 20),
                  let icbBlock = le32(bytes, offset + 24),
                  let icbRef = le16(bytes, offset + 28),
                  let implementationUseLength = le16(bytes, offset + 36)
            else { break }
            let nameStart = offset + 38 + Int(implementationUseLength)
            let totalLength = (38 + Int(implementationUseLength)
                + nameLength + 3) / 4 * 4
            guard nameLength <= 255, totalLength >= 38,
                  offset + totalLength <= bytes.count,
                  nameStart + nameLength <= bytes.count else {
                throw ISOPlaybackError.invalidImage(
                    "UDF 目录项长度异常，镜像可能损坏。")
            }
            let nameBytes = Array(
                bytes[nameStart..<(nameStart + nameLength)])
            offset += totalLength
            // 跳过父目录项与已删除项。
            if characteristics & 0x08 != 0
                || characteristics & 0x04 != 0 {
                continue
            }
            let name = Self.decodeOSTAName(nameBytes)
            guard !name.isEmpty, name != ".", name != "..",
                  items.count <= 16384 else { continue }
            items.append(UDFDirectoryItem(
                name: name,
                isDirectoryHint: characteristics & 0x02 != 0,
                icbLength: icbLength, icbBlock: icbBlock,
                icbPartitionRef: Int(icbRef)))
        }
        return items
    }

    /// 按 extents 读虚拟文件前 size 字节（目录用；
    /// 主片流不走这里，代理分块直读）。
    private func readVirtual(extents: [ISORawExtent],
                             size: UInt64) async throws -> Data {
        var data = Data()
        data.reserveCapacity(Int(size))
        var remaining = size
        for extent in extents {
            if remaining == 0 { break }
            let take = min(extent.length, remaining)
            if let isoOffset = extent.isoOffset {
                var cursor = isoOffset
                var left = take
                while left > 0 {
                    let chunk = Int(min(left, 4 * 1024 * 1024))
                    data.append(try await reader.read(
                        offset: cursor, length: chunk))
                    cursor += UInt64(chunk)
                    left -= UInt64(chunk)
                }
            } else {
                data.append(Data(count: Int(take)))
            }
            remaining -= take
        }
        guard remaining == 0 else {
            throw ISOPlaybackError.invalidImage(
                "UDF 目录 extent 总长小于目录大小。")
        }
        return data
    }

    private static func decodeOSTAName(_ bytes: [UInt8]) -> String {
        guard let compression = bytes.first else { return "" }
        let payload = Array(bytes.dropFirst())
        switch compression {
        case 8:
            return String(bytes: payload, encoding: .utf8)
                ?? String(decoding: payload, as: UTF8.self)
        case 16:
            var units: [UInt16] = []
            var index = 0
            while index + 1 < payload.count {
                units.append(UInt16(payload[index]) << 8
                    | UInt16(payload[index + 1]))
                index += 2
            }
            return String(decoding: units, as: UTF16.self)
        default:
            // 无压缩标记的野盘：按 UTF-8 尽力解。
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}

// MARK: - 本地 HTTP 代理（虚拟主片流 → VLC）

/// 把虚拟主片流以 http://127.0.0.1:<随机端口>/movie.m2ts
/// 形式喂给 VLCKit。只绑回环地址；支持 GET/HEAD 与
/// 单段 Range（VLC seek/并行探测都靠它），响应带正确
/// Content-Length / Content-Range / Accept-Ranges。
/// 上游按 2MB 分块 Range 拉取、逐块转发（发送完成才
/// 拉下一块，天然背压），不整文件载入内存；每连接一个
/// Task，VLC 并行 Range 请求互不阻塞。播放关闭/切换
/// 时 stop() 取消监听与全部连接。
final class ISOLocalProxyServer: @unchecked Sendable {
    private let stream: ISOVirtualStream
    private let reader: ISOUpstreamReader
    private let queue = DispatchQueue(
        label: "kino.iso-proxy", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var stopped = false

    /// 上游分块大小：2MB 在拉流延迟与请求数之间折中；
    /// 配合 VLC 侧 8 秒 network-caching 做大缓冲。
    private static let chunkSize: UInt64 = 2 * 1024 * 1024

    init(stream: ISOVirtualStream, reader: ISOUpstreamReader) {
        self.stream = stream
        self.reader = reader
    }

    /// 启动监听并返回给 VLC 的本地 URL。
    func start() async throws -> URL {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"), port: .any)
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw ISOPlaybackError.proxyFailed(
                error.localizedDescription)
        }
        lock.lock()
        self.listener = listener
        stopped = false
        lock.unlock()
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        let port: UInt16 = try await withCheckedThrowingContinuation {
            continuation in
            let box = ResumeOnceBox(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue {
                        box.resume(.success(port))
                    } else {
                        box.resume(.failure(
                            ISOPlaybackError.proxyFailed(
                                "本地代理没有拿到端口。")))
                    }
                case .failed(let error):
                    box.resume(.failure(ISOPlaybackError.proxyFailed(
                        error.localizedDescription)))
                case .cancelled:
                    box.resume(.failure(ISOPlaybackError.proxyFailed(
                        "本地代理已取消。")))
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        guard let url = URL(
            string: "http://127.0.0.1:\(port)/\(stream.fileName)")
        else {
            stop()
            throw ISOPlaybackError.proxyFailed("本地代理地址拼装失败。")
        }
        return url
    }

    func stop() {
        lock.lock()
        stopped = true
        let listener = self.listener
        self.listener = nil
        let active = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        listener?.cancel()
        for connection in active { connection.cancel() }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        if stopped {
            lock.unlock()
            connection.cancel()
            return
        }
        connections[ObjectIdentifier(connection)] = connection
        lock.unlock()
        connection.start(queue: queue)
        Task { [weak self] in
            await self?.handle(connection)
            self?.forget(connection)
        }
    }

    private func forget(_ connection: NWConnection) {
        lock.lock()
        connections.removeValue(forKey: ObjectIdentifier(connection))
        lock.unlock()
        connection.cancel()
    }

    private func handle(_ connection: NWConnection) async {
        do {
            let headerData = try await receiveHeader(connection)
            guard let headerText = String(
                data: headerData, encoding: .isoLatin1) else {
                try await send(response(status: 400,
                                        reason: "Bad Request",
                                        bodyLength: 0),
                               on: connection)
                return
            }
            let lines = headerText.components(separatedBy: "\r\n")
            let requestParts = (lines.first ?? "")
                .split(separator: " ").map(String.init)
            guard requestParts.count >= 2 else {
                try await send(response(status: 400,
                                        reason: "Bad Request",
                                        bodyLength: 0),
                               on: connection)
                return
            }
            let method = requestParts[0].uppercased()
            guard method == "GET" || method == "HEAD" else {
                try await send(response(status: 405,
                                        reason: "Method Not Allowed",
                                        bodyLength: 0),
                               on: connection)
                return
            }
            var rangeValue: String?
            for line in lines.dropFirst() {
                let pieces = line.split(separator: ":",
                                        maxSplits: 1)
                guard pieces.count == 2 else { continue }
                if pieces[0].trimmingCharacters(in: .whitespaces)
                    .lowercased() == "range" {
                    rangeValue = pieces[1]
                        .trimmingCharacters(in: .whitespaces)
                }
            }
            let total = stream.totalLength
            var start: UInt64 = 0
            var end: UInt64 = total > 0 ? total - 1 : 0
            var partial = false
            if let rangeValue {
                guard let parsed = Self.parseRange(
                    rangeValue, total: total) else {
                    try await send(
                        response(status: 416,
                                 reason: "Range Not Satisfiable",
                                 bodyLength: 0,
                                 extraHeaders: [
                                    "Content-Range: bytes */\(total)"
                                 ]),
                        on: connection)
                    return
                }
                start = parsed.lower
                end = parsed.upper
                partial = true
            }
            let bodyLength = total == 0 ? 0 : end - start + 1
            var headers = [
                "Content-Type: \(stream.contentType)",
                "Accept-Ranges: bytes"
            ]
            if partial {
                headers.append(
                    "Content-Range: bytes \(start)-\(end)/\(total)")
            }
            try await send(
                response(status: partial ? 206 : 200,
                         reason: partial ? "Partial Content" : "OK",
                         bodyLength: bodyLength,
                         extraHeaders: headers),
                on: connection)
            guard method == "GET", bodyLength > 0 else { return }
            // 逐块拉上游逐块发：VLC 断开/切走时 send 报错
            // 或 isStopped 立即停，不再白拉 115 流量。
            var cursor = start
            while cursor <= end, !isStopped, !Task.isCancelled {
                let chunkEnd = min(end, cursor + Self.chunkSize - 1)
                for segment in stream.segments(lower: cursor,
                                               upper: chunkEnd) {
                    if isStopped || Task.isCancelled { return }
                    let data: Data
                    if let isoOffset = segment.isoOffset {
                        data = try await reader.read(
                            offset: isoOffset,
                            length: Int(segment.length))
                    } else {
                        data = Data(count: Int(segment.length))
                    }
                    try await send(data, on: connection)
                }
                cursor = chunkEnd + 1
            }
        } catch {
            // 上游中断/VLC 主动断开都直接关连接：
            // VLC 会按需重发 Range，不在这里无限重试。
            return
        }
    }

    /// 收请求头到 \r\n\r\n 为止（上限 16KB 防滥用）。
    private func receiveHeader(_ connection: NWConnection)
        async throws -> Data {
        var buffer = Data()
        let terminator = Data([13, 10, 13, 10])
        while buffer.count <= 16 * 1024 {
            let chunk: Data? = try await withCheckedThrowingContinuation {
                continuation in
                connection.receive(
                    minimumIncompleteLength: 1,
                    maximumLength: 64 * 1024
                ) { data, _, isComplete, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(returning: Data())
                    }
                }
            }
            guard let chunk, !chunk.isEmpty else { break }
            buffer.append(chunk)
            if buffer.range(of: terminator) != nil { break }
        }
        return buffer
    }

    private func send(_ data: Data,
                      on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: data,
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                })
        }
    }

    private func response(status: Int, reason: String,
                          bodyLength: UInt64,
                          extraHeaders: [String] = []) -> Data {
        var lines = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Length: \(bodyLength)",
            "Connection: close"
        ]
        lines += extraHeaders
        return Data((lines.joined(separator: "\r\n")
            + "\r\n\r\n").utf8)
    }

    /// 解析单段 Range：bytes=a-b / a- / -suffix。
    /// 多段只取第一段（VLC 不发多段）；越界钳到文件尾，
    /// 起点越过文件尾返回 nil（416）。
    private static func parseRange(_ value: String, total: UInt64)
        -> (lower: UInt64, upper: UInt64)? {
        guard total > 0 else { return nil }
        let lowercased = value.lowercased()
        guard lowercased.hasPrefix("bytes=") else { return nil }
        let spec = lowercased.dropFirst(6)
            .split(separator: ",").first.map(String.init) ?? ""
        let pieces = spec.split(separator: "-",
                                omittingEmptySubsequences: false)
        guard pieces.count == 2 else { return nil }
        let startText = pieces[0]
            .trimmingCharacters(in: .whitespaces)
        let endText = pieces[1]
            .trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            // 后缀段：最后 N 字节。
            guard let suffix = UInt64(endText), suffix > 0 else {
                return nil
            }
            let length = min(suffix, total)
            return (total - length, total - 1)
        }
        guard let start = UInt64(startText), start < total else {
            return nil
        }
        if endText.isEmpty { return (start, total - 1) }
        guard let requestedEnd = UInt64(endText),
              requestedEnd >= start else { return nil }
        return (start, min(requestedEnd, total - 1))
    }
}

/// NWListener 状态回调可能多次触发，continuation 只恢复一次。
private final class ResumeOnceBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<T, Error>) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
