import Foundation

/// Noir 备份包（.kinobackup）格式。
///
/// 本质是「只存储、不压缩」的 ZIP 包：
/// - `manifest.json`：全部条目/未识别文件/本地归类/已导入
///   记录/未匹配字幕/播放进度/演员档案/每页排序 +
///   封面与自定义头像索引；
/// - `Covers/<缓存键>.jpg`：封面缓存目录里的全部图片
///   （刮削封面、竖版海报、115 封面、截帧封面、女优头像）；
/// - `Avatars/<头像键>.jpg`：自定义演员头像。
///
/// 导入是整库精确恢复（不是合并）：校验整包后，本地
/// 片库状态与图片目录整体换成备份的样子，备份里没有
/// 的本地记录/封面/自定义头像会被移除。账号凭据、
/// 登录状态与隐私/App 上锁开关不在备份内，恢复不动。
///
/// 为什么不用 JSON+base64：用户封面可达近 1GB，base64
/// 全量进内存会爆。ZIP 存储格式可流式逐文件拷贝，
/// 导出/导入都只占小块内存；包也能被系统「文件」App
/// 识别，另一台装同软件的设备可直接导入，数据包互通。
/// 只实现 stored（method=0）读写：本 App 导出的包只用
/// stored，导入也只认自己导出的包（manifest 带 magic 校验）。
struct KinoBackupManifest: Codable {
    static let magicValue = "KINO-BACKUP"
    static let currentFormatVersion = 1

    var magic: String
    var formatVersion: Int
    var exportedAt: Date
    var appVersion: String
    var entries: [LibraryEntry]
    var unrecognizedFiles: [VideoFile]
    var uncategorizedFolders: [UncategorizedFolder]
    var importedFolders: [ImportedFolderRecord]
    var unmatchedSubtitles: [SubtitleFile]
    var playbackProgress: [String: PlaybackProgress]
    var covers: [CoverInfo]
    /// 演员档案（分类 + 自定义头像键）。2.4.0 起导出
    /// 恒带此字段（可为空数组）。整库精确恢复时以
    /// 备份为准；旧备份无此字段（nil）按空档案恢复
    /// （备份时还没有这个状态），不保留本地档案。
    /// Optional 只为兼容旧包解码。
    var actressProfiles: [ActressProfile]? = nil
    /// 自定义头像图片索引（包内 Avatars/ 下）。
    /// 旧备份无此字段按无自定义头像恢复。
    var customAvatars: [CoverInfo]? = nil
    /// 每页排序偏好（页键 -> LibrarySortOrder rawValue）。
    /// 2.4.0 起导出恒带（可为空字典）；旧备份无此
    /// 字段按无排序偏好恢复，全部页面回默认排序。
    var sortPreferences: [String: String]? = nil
    /// 上次扫描根目录名/时间（本地片库状态的一部分）。
    /// 与 exactStateVersion 一起判断：新包即使为 nil
    /// 也表示备份时就是空，恢复后清空；旧包无
    /// exactStateVersion 时同样按空恢复。
    var lastScanRootName: String? = nil
    var lastScanDate: Date? = nil
    /// 精确恢复状态版本。2.4.0 起导出为 1，表示
    /// manifest 含完整片库状态字段（档案/排序/
    /// 上次扫描）；旧包为 nil，缺失字段按空/默认恢复。
    var exactStateVersion: Int? = nil

    struct CoverInfo: Codable {
        /// CoverCache 缓存键（番号 / 番号-thumb / 番号-115 /
        /// 番号-frame / avatar-名字）。
        var key: String
        /// 包内文件名（Covers/ 下）。
        var fileName: String
        var size: Int64
        var modifiedAt: Date?
    }
}

enum KinoBackupError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

// MARK: - CRC32（ZIP 校验）

enum ZipCRC32 {
    private static let table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func update(_ crc: UInt32, bytes: UnsafeRawBufferPointer) -> UInt32 {
        var c = crc ^ 0xFFFF_FFFF
        for byte in bytes {
            c = table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8)
        }
        return c ^ 0xFFFF_FFFF
    }

    static func update(_ crc: UInt32, data: Data) -> UInt32 {
        data.withUnsafeBytes { update(crc, bytes: $0) }
    }
}

// MARK: - ZIP stored 写入（流式）

struct ZipStoredWriter {
    private struct CentralEntry {
        var name: String
        var crc: UInt32
        var size: UInt32
        var localOffset: UInt32
        var dosTime: UInt16
        var dosDate: UInt16
    }

    private let handle: FileHandle
    private var offset: UInt64 = 0
    private var central: [CentralEntry] = []

    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    private mutating func write(_ data: Data) throws {
        try handle.write(contentsOf: data)
        offset += UInt64(data.count)
        if offset > UInt64(UInt32.max) {
            throw KinoBackupError.message(
                "备份包超过 4GB，暂不支持，请先清理封面缓存再导出")
        }
    }

    private static func dosDateTime(_ date: Date) -> (UInt16, UInt16) {
        let c = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date)
        let year: Int = max(1980, min(2107, c.year ?? 1980))
        let month: Int = c.month ?? 1
        let day: Int = c.day ?? 1
        let hour: Int = c.hour ?? 0
        let minute: Int = c.minute ?? 0
        let second: Int = c.second ?? 0
        let dosDateValue: Int = ((year - 1980) << 9) | (month << 5) | day
        let dosTimeValue: Int = (hour << 11) | (minute << 5) | (second / 2)
        let dosDate = UInt16(dosDateValue)
        let dosTime = UInt16(dosTimeValue)
        return (dosTime, dosDate)
    }

    private mutating func writeLocalHeader(
        name: String, crc: UInt32, size: UInt32,
        dosTime: UInt16, dosDate: UInt16) throws {
        let nameData = Data(name.utf8)
        var header = Data()
        header.appendUInt32(0x0403_4B50)
        header.appendUInt16(20)          // version needed
        header.appendUInt16(0x0800)      // UTF-8 文件名
        header.appendUInt16(0)           // stored
        header.appendUInt16(dosTime)
        header.appendUInt16(dosDate)
        header.appendUInt32(crc)
        header.appendUInt32(size)
        header.appendUInt32(size)
        header.appendUInt16(UInt16(nameData.count))
        header.appendUInt16(0)           // extra
        try write(header)
        try write(nameData)
    }

    /// 写入内存数据（manifest.json 用）。
    mutating func add(name: String, data: Data, modifiedAt: Date) throws {
        guard data.count <= Int(UInt32.max) else {
            throw KinoBackupError.message("备份清单过大，无法导出")
        }
        let crc = ZipCRC32.update(0, data: data)
        let (dosTime, dosDate) = Self.dosDateTime(modifiedAt)
        let localOffset = UInt32(offset)
        try writeLocalHeader(name: name, crc: crc,
                             size: UInt32(data.count),
                             dosTime: dosTime, dosDate: dosDate)
        try write(data)
        central.append(CentralEntry(
            name: name, crc: crc, size: UInt32(data.count),
            localOffset: localOffset, dosTime: dosTime, dosDate: dosDate))
    }

    /// 流式写入磁盘文件（封面用）：先算 CRC+大小再写头，
    /// 分块拷贝，不把整张封面读进内存。
    mutating func addFile(name: String, url: URL,
                          modifiedAt: Date) throws {
        let attrs = try FileManager.default.attributesOfItem(
            atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size >= 0, size <= Int64(UInt32.max) else {
            throw KinoBackupError.message("单个封面文件过大，无法导出")
        }
        var crc: UInt32 = 0
        let readHandle = try FileHandle(forReadingFrom: url)
        defer { try? readHandle.close() }
        while let chunk = try readHandle.read(upToCount: 1 << 20),
              !chunk.isEmpty {
            crc = ZipCRC32.update(crc, data: chunk)
        }
        let (dosTime, dosDate) = Self.dosDateTime(modifiedAt)
        let localOffset = UInt32(offset)
        try writeLocalHeader(name: name, crc: crc,
                             size: UInt32(size),
                             dosTime: dosTime, dosDate: dosDate)
        try readHandle.seek(toOffset: 0)
        var written: Int64 = 0
        while let chunk = try readHandle.read(upToCount: 1 << 20),
              !chunk.isEmpty {
            try write(chunk)
            written += Int64(chunk.count)
        }
        guard written == size else {
            throw KinoBackupError.message(
                "导出时封面文件发生变化，请重试")
        }
        central.append(CentralEntry(
            name: name, crc: crc, size: UInt32(size),
            localOffset: localOffset, dosTime: dosTime, dosDate: dosDate))
    }

    mutating func finish() throws {
        guard central.count <= 65_000 else {
            throw KinoBackupError.message(
                "封面数量过多（超过 65000 张），暂不支持打包")
        }
        let centralStart = offset
        for entry in central {
            let nameData = Data(entry.name.utf8)
            var record = Data()
            record.appendUInt32(0x0201_4B50)
            record.appendUInt16(20)      // version made by
            record.appendUInt16(20)      // version needed
            record.appendUInt16(0x0800)
            record.appendUInt16(0)
            record.appendUInt16(entry.dosTime)
            record.appendUInt16(entry.dosDate)
            record.appendUInt32(entry.crc)
            record.appendUInt32(entry.size)
            record.appendUInt32(entry.size)
            record.appendUInt16(UInt16(nameData.count))
            record.appendUInt16(0)       // extra
            record.appendUInt16(0)       // comment
            record.appendUInt16(0)       // disk number
            record.appendUInt16(0)       // internal attrs
            record.appendUInt32(0)       // external attrs
            record.appendUInt32(entry.localOffset)
            try write(record)
            try write(nameData)
        }
        let centralSize = offset - centralStart
        var end = Data()
        end.appendUInt32(0x0605_4B50)
        end.appendUInt16(0)
        end.appendUInt16(0)
        end.appendUInt16(UInt16(min(central.count, Int(UInt16.max))))
        end.appendUInt16(UInt16(min(central.count, Int(UInt16.max))))
        end.appendUInt32(UInt32(centralSize))
        end.appendUInt32(UInt32(centralStart))
        end.appendUInt16(0)
        try write(end)
        try handle.close()
    }
}

// MARK: - ZIP stored 读取

struct ZipStoredReader {
    struct Entry {
        var name: String
        var method: UInt16
        var crc: UInt32
        var size: UInt32
        var localOffset: UInt32
    }

    let url: URL
    let entries: [Entry]

    init(url: URL) throws {
        self.url = url
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize >= 22 else {
            throw KinoBackupError.message(
                "这不是 Noir 备份包（文件太小）")
        }
        // 尾部找 End Of Central Directory（注释最长 64KB）。
        let tailLength = min(fileSize, 65_557)
        try handle.seek(toOffset: fileSize - tailLength)
        guard let tail = try handle.read(upToCount: Int(tailLength)),
              tail.count == Int(tailLength) else {
            throw KinoBackupError.message("备份包读取失败")
        }
        var eocdIndex: Int?
        if tail.count >= 22 {
            for i in stride(from: tail.count - 22, through: 0, by: -1) {
                if tail.uint32LE(at: i) == 0x0605_4B50 {
                    eocdIndex = i
                    break
                }
            }
        }
        guard let eocd = eocdIndex else {
            throw KinoBackupError.message(
                "这不是 Noir 备份包（找不到包目录）")
        }
        let count = Int(tail.uint16LE(at: eocd + 10))
        let centralSize = Int(tail.uint32LE(at: eocd + 12))
        let centralOffset = UInt64(tail.uint32LE(at: eocd + 16))
        guard centralOffset + UInt64(centralSize) <= fileSize else {
            throw KinoBackupError.message("备份包已损坏（目录越界）")
        }
        try handle.seek(toOffset: centralOffset)
        guard let central = try handle.read(upToCount: centralSize),
              central.count == centralSize else {
            throw KinoBackupError.message("备份包目录读取失败")
        }
        var parsed: [Entry] = []
        var pos = 0
        for _ in 0..<count {
            guard pos + 46 <= central.count,
                  central.uint32LE(at: pos) == 0x0201_4B50 else {
                throw KinoBackupError.message("备份包已损坏（目录条目异常）")
            }
            let method = central.uint16LE(at: pos + 10)
            let crc = central.uint32LE(at: pos + 16)
            let size = central.uint32LE(at: pos + 24)
            let nameLength = Int(central.uint16LE(at: pos + 28))
            let extraLength = Int(central.uint16LE(at: pos + 30))
            let commentLength = Int(central.uint16LE(at: pos + 32))
            let localOffset = central.uint32LE(at: pos + 42)
            let nameStart = pos + 46
            guard nameStart + nameLength <= central.count else {
                throw KinoBackupError.message("备份包已损坏（文件名越界）")
            }
            let name = String(
                decoding: central[nameStart..<(nameStart + nameLength)],
                as: UTF8.self)
            parsed.append(Entry(name: name, method: method, crc: crc,
                                size: size, localOffset: localOffset))
            pos = nameStart + nameLength + extraLength + commentLength
        }
        entries = parsed
    }

    func entry(named name: String) -> Entry? {
        entries.first { $0.name == name }
    }

    /// 定位条目数据区起点（跳过 local header）。
    private func dataOffset(of entry: Entry,
                            handle: FileHandle) throws -> UInt64 {
        try handle.seek(toOffset: UInt64(entry.localOffset))
        guard let header = try handle.read(upToCount: 30),
              header.count == 30,
              header.uint32LE(at: 0) == 0x0403_4B50 else {
            throw KinoBackupError.message("备份包已损坏（文件头异常）")
        }
        let nameLength = UInt64(header.uint16LE(at: 26))
        let extraLength = UInt64(header.uint16LE(at: 28))
        return UInt64(entry.localOffset) + 30 + nameLength + extraLength
    }

    /// 读小文件进内存（manifest.json），带 CRC 校验。
    func data(for entry: Entry) throws -> Data {
        guard entry.method == 0 else {
            throw KinoBackupError.message(
                "备份包用了不支持的压缩方式，请用 Noir 重新导出")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: try dataOffset(of: entry, handle: handle))
        var result = Data()
        var remaining = Int(entry.size)
        var crc: UInt32 = 0
        while remaining > 0 {
            let chunkSize = min(remaining, 1 << 20)
            guard let chunk = try handle.read(upToCount: chunkSize),
                  !chunk.isEmpty else {
                throw KinoBackupError.message("备份包已损坏（数据不完整）")
            }
            crc = ZipCRC32.update(crc, data: chunk)
            result.append(chunk)
            remaining -= chunk.count
        }
        guard crc == entry.crc else {
            throw KinoBackupError.message("备份包校验失败，文件可能已损坏")
        }
        return result
    }

    /// 流式解出到目标文件（封面用），带 CRC 校验。
    func extract(_ entry: Entry, to destination: URL) throws {
        guard entry.method == 0 else {
            throw KinoBackupError.message(
                "备份包用了不支持的压缩方式，请用 Noir 重新导出")
        }
        let readHandle = try FileHandle(forReadingFrom: url)
        defer { try? readHandle.close() }
        try readHandle.seek(
            toOffset: try dataOffset(of: entry, handle: readHandle))
        FileManager.default.createFile(
            atPath: destination.path, contents: nil)
        let writeHandle = try FileHandle(forWritingTo: destination)
        var remaining = Int(entry.size)
        var crc: UInt32 = 0
        do {
            while remaining > 0 {
                let chunkSize = min(remaining, 1 << 20)
                guard let chunk = try readHandle.read(
                        upToCount: chunkSize), !chunk.isEmpty else {
                    throw KinoBackupError.message(
                        "备份包已损坏（数据不完整）")
                }
                crc = ZipCRC32.update(crc, data: chunk)
                try writeHandle.write(contentsOf: chunk)
                remaining -= chunk.count
            }
            try writeHandle.close()
        } catch {
            try? writeHandle.close()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        guard crc == entry.crc else {
            try? FileManager.default.removeItem(at: destination)
            throw KinoBackupError.message(
                "备份包校验失败，文件可能已损坏")
        }
    }
}

// MARK: - 小端读写辅助

extension Data {
    mutating func appendUInt16(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendUInt32(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }

    func uint16LE(at index: Int) -> UInt16 {
        UInt16(self[index]) | (UInt16(self[index + 1]) << 8)
    }

    func uint32LE(at index: Int) -> UInt32 {
        UInt32(self[index])
            | (UInt32(self[index + 1]) << 8)
            | (UInt32(self[index + 2]) << 16)
            | (UInt32(self[index + 3]) << 24)
    }
}
