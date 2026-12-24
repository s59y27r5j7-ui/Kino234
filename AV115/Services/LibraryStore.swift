import Foundation
import SwiftUI
import ImageIO

/// 手动「从 115 读取封面」的结果。带封面来源与实际像素
/// 尺寸，成功提示里直接显示，方便用户截图反馈清晰度。
/// 115 生成封面多为小图（实测详情头图全宽拉伸明显糊），
/// 宽度 <1000px 时同一次手动点击内自动改截高清视频帧。
enum Pan115CoverReadOutcome {
    case generatedCover(count: Int, width: Int, height: Int)
    /// 115 封面是小图、截高清帧又失败，退回先应用小图。
    /// 必须带截帧失败原因，否则提示只写「已应用 115
    /// 封面 128×96」会让用户以为根本没截帧。
    case generatedCoverFrameFailed(count: Int, width: Int,
                                   height: Int, reason: String)
    case videoFrame(fileName: String, width: Int, height: Int,
                    pan115Size: String?)

    var message: String {
        switch self {
        case .generatedCover(_, let width, let height):
            return "已应用 115 封面 \(width)×\(height)。"
        case .generatedCoverFrameFailed(_, let width, let height,
                                        let reason):
            return "115 封面只有 \(width)×\(height) 太小，"
                + "截取高清帧失败（\(reason)），"
                + "已先应用 115 封面。"
        case .videoFrame(_, let width, let height, let pan115Size):
            if let pan115Size {
                return "115 封面只有 \(pan115Size) 太小，"
                    + "已截取高清帧封面 \(width)×\(height) 作主封面。"
            }
            return "115 没给生成封面，已截取高清帧封面 "
                + "\(width)×\(height) 作主封面。"
        }
    }
}

/// 截帧封面结果（来源文件名 + 帧图实际像素尺寸）。
struct FrameCoverResult {
    let fileName: String
    let width: Int
    let height: Int
    /// 仅截帧不设主封面时回传的 JPEG（头像编辑用）。
    var jpegData: Data? = nil
}

/// 全局状态：登录、扫描、刮削、缓存。
/// 同名检测一组：文件名前缀键相同的 2+ 个视频文件。
struct DuplicateImportGroup: Identifiable {
    let key: String
    let files: [VideoFile]
    var id: String { key }
}

/// 同名检测待确认：扫描完成但尚未改动媒体库/
/// 文件夹记录/字幕，用户勾选确认后才真正导入，
/// 取消则整批取消、什么都不变。
/// 勾选只决定合并：勾中的同组文件合并为一个条目，
/// 没勾的单独导入，全部文件都导入、不跳过。
struct DuplicateImportReview: Identifiable {
    let id = UUID()
    let mode: ImportMode
    let selections: [DriveItem]
    let allVideos: [VideoFile]
    let subtitles: [SubtitleFile]
    let directories: [(cid: String, name: String,
                       parentCID: String?)]
    let rootCIDs: Set<String>
    let parentNames: [String: String]
    /// 打开勾选页时的查重位数（用户可在页内调节，
    /// 分组按 allVideos 即时重算，不重扫网盘）。
    let prefixLength: Int

    var totalCount: Int { allVideos.count }
}

/// 同名页汇总计数：文件数与条目数分开算，用户可对账。
struct DuplicateImportCounts {
    var totalFiles: Int
    var duplicateFiles: Int
    var duplicateGroups: Int
    var mergeGroups: Int
    var separateFiles: Int
    var resultingEntries: Int
    var alreadyImportedFiles: Int
    /// 已在库且本次会从旧多文件条目拆出的文件数。
    var splitOutFiles: Int = 0
    /// 本次勾选合并涉及的旧条目被并掉的数量
    /// （两个旧条目并成一个记 1）。
    var mergedAwayEntries: Int = 0
    /// 已导入且有自己封面、本次跳过刮削/截帧的
    /// 条目数与其中已导入文件数。
    var repeatCoverSkipEntries: Int = 0
    var repeatCoverSkipFiles: Int = 0
    /// 纯重复导入且没自己封面、进未归类的条目数
    /// 与已导入文件数。
    var repeatNoCoverEntries: Int = 0
    var repeatNoCoverFiles: Int = 0
    /// 含新文件且没自己封面、按所选模式处理一次
    /// 的条目数；其中随新文件一起处理的已导入文件数。
    var newProcessEntries: Int = 0
    var newProcessRepeatFiles: Int = 0
}

/// 一次导入目标的处理路线（2.4.3 起重复导入不整批
/// 重刮/重截，保护 JavDB 账号）：
/// - skipOwnCover：目标有自己的刮削/高清帧封面，
///   只重组、不刮削不截帧；新文件并入这种合并
///   目标也随之跳过。
/// - repeatNoCover：纯已导入文件且没自己封面，
///   只重组并进未归类，等用户手动匹配/刮削/截帧。
/// - processNew：含新文件且没自己封面，按所选
///   模式处理一次（合并目标只处理一次）。
struct ImportTargetRoute {
    enum Kind {
        case skipOwnCover
        case repeatNoCover
        case processNew
    }
    var kind: Kind
    var repeatFiles: Int
    var newFiles: Int
    /// 高清帧封面来源旧条目 id 与其来源文件 id：
    /// 帧图只属于截帧的那个文件，拆分时只有包含
    /// 该文件的目标保留。
    var frameSourceID: String? = nil
    var frameFileID: String? = nil
    /// 刮削封面来源旧条目 id：真实元数据番号与
    /// 目标文件/代表番号一致才算自己的封面。
    var scrapeSourceID: String? = nil
}

@MainActor
final class LibraryStore: ObservableObject {
    @Published var cookie: String?
    @Published var entries: [LibraryEntry] = [] {
        didSet { entriesVersion += 1 }
    }
    @Published var unrecognizedFiles: [VideoFile] = [] {
        didSet { importedMarkVersion += 1 }
    }
    @Published var lastScanRootName: String?
    @Published var lastScanDate: Date?
    /// 按番号保存的播放进度（续播/继续观看）。
    @Published var playbackProgressByCode: [String: PlaybackProgress] = [:] {
        didSet { progressVersion += 1 }
    }
    /// 已导入文件夹记录（网盘页「已导入」标签），持久化在本地缓存。
    @Published var importedFolders: [ImportedFolderRecord] = [] {
        didSet { importedFoldersVersion += 1 }
    }
    /// 未归类本地文件夹（用户新建，持久化在本地缓存）。
    @Published var uncategorizedFolders: [UncategorizedFolder] = []
    /// 导入时收集到但没匹配上视频的字幕（保留记录，
    /// 播放页字幕面板可手动挂载），持久化在本地缓存。
    @Published var unmatchedSubtitles: [SubtitleFile] = [] {
        didSet { importedMarkVersion += 1 }
    }
    /// 演员档案（分类 + 自定义头像），按演员名键控，
    /// 持久化在本地缓存并随备份同步。
    @Published var actressProfiles: [String: ActressProfile] = [:]
    /// 同名检测待用户勾选确认的导入（nil=无待确认）。
    @Published var pendingDuplicateImport: DuplicateImportReview?
    /// 多女主待选主演员队列：刮削到双/多女主时
    /// 逐个排队弹窗，用户选定或跳过后出队。
    @Published var pendingLeadChoices: [LeadActressChoice] = []
    /// 网盘各目录直属视频/字幕的已导入计数（浏览时算出，
    /// 父目录行据此标「已导入/部分导入 x/y」）。不持久化。
    @Published var folderImportCounts: [String: FolderImportCount] = [:]
    /// 备份导出/导入/同步状态文案（设置页显示）。
    @Published var backupStatusText: String = ""
    @Published var isBackupWorking = false
    // 派生数据缓存：ObservableObject 任一 @Published 变化都会让
    // 全部观察视图重算 body；此前每次 body 都全量过滤/分组/
    // 排序整个媒体库（visible/failed/类型/女优/继续观看），
    // 库越大任何按键越卡。按数据版本缓存，版本不变直接复用。
    private var entriesVersion = 0
    private var progressVersion = 0
    private var importedFoldersVersion = 0
    private var cachedVisible: (version: Int, value: [LibraryEntry])?
    private var cachedFailed: (version: Int, value: [LibraryEntry])?
    private var cachedEntryByCode: (version: Int,
                                     value: [String: LibraryEntry])?
    private var cachedContinueWatching:
        (entriesVersion: Int, progressVersion: Int,
         value: [(entry: LibraryEntry, progress: PlaybackProgress)])?
    private var cachedGenreGroups:
        (version: Int, value: [(value: String, entries: [LibraryEntry])])?
    private var cachedFormatGroups:
        (version: Int,
         value: [(value: String, entries: [LibraryEntry])])?
    private var cachedActressGroups:
        (version: Int, value: [(value: String, entries: [LibraryEntry])])?
    private var cachedImportedCIDs: (version: Int, value: Set<String>)?
    private var importedMarkVersion = 0
    private var cachedImportedMarkKeys:
        (entriesVersion: Int, markVersion: Int,
         videoPC: Set<String>, videoFID: Set<String>,
         videoNameSize: Set<String>, subtitlePC: Set<String>,
         subtitleFID: Set<String>, subtitleName: Set<String>)?
    private var cachedIdentified: (version: Int, value: [LibraryEntry])?
    private var cachedUncategorizedUngrouped:
        (version: Int, value: [LibraryEntry])?
    /// 网盘导入页跨目录累计勾选（进子文件夹勾选不丢失，导入后清空）。
    @Published var importSelection: [String: DriveItem] = [:]

    func isFolderImported(cid: String) -> Bool {
        // 网盘每行渲染都查：线性扫已导入记录改为缓存集合 O(1)。
        if let cached = cachedImportedCIDs,
           cached.version == importedFoldersVersion {
            return cached.value.contains(cid)
        }
        let cids = Set(importedFolders.map { $0.cid })
        cachedImportedCIDs = (importedFoldersVersion, cids)
        return cids.contains(cid)
    }

    /// 按条目身份键取条目（entryID 或旧条目番号，
    /// 缓存字典 O(1)；同番号分开的条目各取各的）。
    func entry(code: String) -> LibraryEntry? {
        if let cached = cachedEntryByCode,
           cached.version == entriesVersion {
            return cached.value[code]
        }
        let byCode = Dictionary(entries.map { ($0.id, $0) },
                                uniquingKeysWith: { first, _ in first })
        cachedEntryByCode = (entriesVersion, byCode)
        return byCode[code]
    }

    // MARK: - 网盘「已导入」标记

    /// 已导入文件键集合（缓存）：凡进入媒体库条目（含未识别/
    /// 未归类条目）或未识别文件列表的视频、挂载/未匹配字幕
    /// 都算导入成功。匹配键 pickcode 优先、fid 其次、
    /// 文件名(+大小)兜底，做到成功必标、未成功不标。
    private func importedMarkKeys()
        -> (videoPC: Set<String>, videoFID: Set<String>,
            videoNameSize: Set<String>, subtitlePC: Set<String>,
            subtitleFID: Set<String>, subtitleName: Set<String>) {
        if let cached = cachedImportedMarkKeys,
           cached.entriesVersion == entriesVersion,
           cached.markVersion == importedMarkVersion {
            return (cached.videoPC, cached.videoFID,
                    cached.videoNameSize, cached.subtitlePC,
                    cached.subtitleFID, cached.subtitleName)
        }
        var videoPC: Set<String> = []
        var videoFID: Set<String> = []
        var videoNameSize: Set<String> = []
        var subtitlePC: Set<String> = []
        var subtitleFID: Set<String> = []
        var subtitleName: Set<String> = []
        func addVideo(_ file: VideoFile) {
            if !file.pickcode.isEmpty { videoPC.insert(file.pickcode) }
            if !file.fid.isEmpty { videoFID.insert(file.fid) }
            videoNameSize.insert("\(file.name)|\(file.size)")
            for subtitle in file.subtitles ?? [] {
                addSubtitle(subtitle)
            }
        }
        func addSubtitle(_ subtitle: SubtitleFile) {
            if !subtitle.pickcode.isEmpty {
                subtitlePC.insert(subtitle.pickcode)
            }
            if !subtitle.fid.isEmpty { subtitleFID.insert(subtitle.fid) }
            subtitleName.insert(subtitle.name)
        }
        for entry in entries {
            for file in entry.files { addVideo(file) }
        }
        for file in unrecognizedFiles { addVideo(file) }
        for subtitle in unmatchedSubtitles { addSubtitle(subtitle) }
        cachedImportedMarkKeys = (
            entriesVersion, importedMarkVersion, videoPC, videoFID,
            videoNameSize, subtitlePC, subtitleFID, subtitleName)
        return (videoPC, videoFID, videoNameSize,
                subtitlePC, subtitleFID, subtitleName)
    }

    /// 网盘条目是否已成功导入（视频/字幕）。文件夹返回 false，
    /// 文件夹徽标走 importBadge(for:) 的计数逻辑。
    func isDriveItemImported(_ item: DriveItem) -> Bool {
        guard !item.isDirectory else { return false }
        let keys = importedMarkKeys()
        if item.isVideo {
            if !item.pickcode.isEmpty,
               keys.videoPC.contains(item.pickcode) { return true }
            if !item.fid.isEmpty,
               keys.videoFID.contains(item.fid) { return true }
            return keys.videoNameSize.contains(
                "\(item.name)|\(item.size)")
        }
        if item.isSubtitle {
            if !item.pickcode.isEmpty,
               keys.subtitlePC.contains(item.pickcode) { return true }
            if !item.fid.isEmpty,
               keys.subtitleFID.contains(item.fid) { return true }
            return keys.subtitleName.contains(item.name)
        }
        return false
    }

    /// 浏览某目录后记录其直属视频/字幕导入计数，
    /// 父目录行与本目录标题据此显示已导入/部分导入。
    func updateFolderImportCount(cid: String, items: [DriveItem]) {
        let targets = items.filter { $0.isVideo || $0.isSubtitle }
        guard !targets.isEmpty else {
            if folderImportCounts[cid] != nil {
                folderImportCounts.removeValue(forKey: cid)
            }
            return
        }
        let imported = targets.filter { isDriveItemImported($0) }.count
        let value = FolderImportCount(
            imported: imported, total: targets.count)
        if folderImportCounts[cid] != value {
            folderImportCounts[cid] = value
        }
    }

    /// 网盘行徽标：视频/字幕成功导入标「已导入」；
    /// 文件夹全部导入标「已导入」，部分标「部分导入 x/y」，
    /// 一个没导入不标。计数未知时用已导入文件夹记录兜底。
    func importBadge(for item: DriveItem)
        -> (text: String, isPartial: Bool)? {
        if item.isDirectory {
            // 有递归扫描记录时按总数/当前库动态复算：
            // 主文件夹聚合全部子文件夹，子文件夹算自己
            // 子树；补导最后一个后自动变已导入 n/n。
            if let record = importedFolders.first(
                where: { $0.cid == item.cid }),
               let total = record.totalVideoCount, total > 0 {
                let imported = recursiveImportedVideoCount(
                    rootCID: item.cid, cap: total)
                if imported <= 0 { return nil }
                if imported >= total {
                    return ("已导入 \(total)/\(total)", false)
                }
                return ("部分导入 \(imported)/\(total)", true)
            }
            if let count = folderImportCounts[item.cid],
               count.total > 0 {
                if count.imported == count.total {
                    return ("已导入 \(count.total)/\(count.total)",
                            false)
                }
                if count.imported > 0 {
                    return ("部分导入 \(count.imported)/\(count.total)",
                            true)
                }
                return nil
            }
            return isFolderImported(cid: item.cid)
                ? ("已导入", false) : nil
        }
        return isDriveItemImported(item) ? ("已导入", false) : nil
    }

    /// 某目录递归范围内当前已在库的视频数（去重）：
    /// 文件父目录在该目录子树内，或最近扫描根就是它。
    /// 子树关系来自导入记录的 parentCID；旧记录无父级
    /// 时靠 lastScanRootCID 兜底。
    func recursiveImportedVideoCount(rootCID: String,
                                     cap: Int) -> Int {
        var subtree: Set<String> = [rootCID]
        var grew = true
        while grew {
            grew = false
            for record in importedFolders {
                if let parent = record.parentCID,
                   subtree.contains(parent),
                   !subtree.contains(record.cid) {
                    subtree.insert(record.cid)
                    grew = true
                }
            }
        }
        var keys: Set<String> = []
        for entry in entries {
            for file in entry.files {
                let inTree = file.parentCID.map {
                    subtree.contains($0)
                } ?? false
                if inTree || file.lastScanRootCID == rootCID {
                    keys.insert(file.dedupeKey)
                }
            }
        }
        for file in unrecognizedFiles {
            let inTree = file.parentCID.map {
                subtree.contains($0)
            } ?? false
            if inTree || file.lastScanRootCID == rootCID {
                keys.insert(file.dedupeKey)
            }
        }
        return min(keys.count, cap)
    }

    // MARK: - 演员档案（分类 + 自定义头像）

    func actressProfile(for name: String) -> ActressProfile? {
        actressProfiles[name]
    }

    func actressCategory(
        for name: String) -> ActressProfileCategory {
        actressProfiles[name]?.category ?? .actress
    }

    func customAvatarKey(for name: String) -> String? {
        actressProfiles[name]?.customAvatarKey
    }

    /// 长按改分类 / 首次编辑后选分类：标记已选，
    /// 之后编辑头像不再重复弹窗。
    func setActressCategory(_ name: String,
                            category: ActressProfileCategory) {
        var profile = actressProfiles[name]
            ?? ActressProfile(name: name)
        profile.category = category
        profile.categoryChosen = true
        profile.updatedAt = Date()
        actressProfiles[name] = profile
        saveCache()
    }

    /// 保存自定义头像（已截好的方图 JPEG）。
    /// 返回是否需要在保存后弹分类选择
    /// （该演员分类尚未由用户选过时为 true）。
    @discardableResult
    func saveCustomAvatar(name: String,
                          jpegData: Data) throws -> Bool {
        let key = "custom-avatar-" + UUID().uuidString
        guard CoverCache.shared.storeCustomAvatar(
            data: jpegData, key: key) else {
            throw manualError("头像保存失败，请重试")
        }
        var profile = actressProfiles[name]
            ?? ActressProfile(name: name)
        let oldKey = profile.customAvatarKey
        profile.customAvatarKey = key
        profile.updatedAt = Date()
        actressProfiles[name] = profile
        if let oldKey, oldKey != key {
            CoverCache.shared.removeCustomAvatar(key: oldKey)
        }
        bumpCoverRevision()
        saveCache()
        return !profile.categoryChosen
    }

    /// 删除自定义头像，恢复 JavDB 头像/占位；
    /// 分类选择保留。
    func deleteCustomAvatar(name: String) {
        guard var profile = actressProfiles[name],
              let key = profile.customAvatarKey else { return }
        CoverCache.shared.removeCustomAvatar(key: key)
        profile.customAvatarKey = nil
        profile.updatedAt = Date()
        actressProfiles[name] = profile
        bumpCoverRevision()
        saveCache()
    }

    /// 头像编辑用高清帧：优先该条目已有的高清帧封面
    /// 原图（够大才用）；没有或太小则用现有截帧链
    /// 现截一帧（不改主封面）。失败抛错，绝不退回
    /// 低清封面缩略图冒充编辑底图。
    func hdFrameJPEGForAvatar(entry: LibraryEntry) async throws -> Data {
        if entry.usesFrameCover,
           let data = CoverCache.shared.cachedData(
               for: CoverCache.frameCacheKey(for: entry.id)),
           let size = CoverCache.pixelSize(of: data),
           min(size.width, size.height) >= 720 {
            return data
        }
        let files: [VideoFile]
        if let frameID = entry.frameCoverFileID,
           let file = entry.files.first(
               where: { $0.id == frameID }) {
            files = [file]
        } else {
            files = entry.files
        }
        let result = try await captureFrameCover(
            code: entry.id, files: files,
            applyAsMainCover: false)
        guard let jpeg = result.jpegData,
              let size = CoverCache.pixelSize(of: jpeg),
              min(size.width, size.height) >= 480 else {
            throw manualError(
                "截到的帧分辨率太低，换一部影片再试")
        }
        return jpeg
    }

    // MARK: - 主演女优（手动选定/批量修改）

    /// 把某条目的主演定为 name：写手动主演标记，并把名字
    /// 移到 metadata.actresses 第一位，女优分类/搜索/详情
    /// 立即按新主演归类。未识别条目（文件名兜底）定主演后
    /// 转手动归类（有封面即进识别影片）。
    @discardableResult
    func setLeadActress(code: String, name rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              let index = entries.firstIndex(where: { $0.matchesIdentity(code) })
        else { return false }
        entries[index].manualLeadActress = name
        entries[index].manualLeadActressUpdatedAt = Date()
        entries[index].leadActressConfirmed = true
        if var metadata = entries[index].metadata {
            var actresses = metadata.actresses
                .map { $0.trimmingCharacters(
                    in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0 != name }
            actresses.insert(name, at: 0)
            metadata.actresses = actresses
            if metadata.isFilenameFallback {
                metadata.source = "手动归类"
                entries[index].state = .success
            }
            entries[index].metadata = metadata
        } else {
            let entry = entries[index]
            let cover = entry.files.compactMap { $0.thumbURL }
                .first { !$0.isEmpty }
            entries[index].metadata = MovieMetadata(
                code: entry.code,
                title: entry.files.first.map {
                    Self.filenameTitle(for: $0)
                } ?? entry.code,
                coverURL: cover, thumbURL: nil,
                actresses: [name], releaseDate: nil,
                duration: nil, maker: nil, series: nil,
                tags: [], rating: nil, detailURL: nil,
                scrapedAt: Date(), source: "手动归类",
                coverReferer: nil, leadActressAvatarURL: nil,
                actressInfoVersion: 1)
            entries[index].state = .success
        }
        return true
    }

    // MARK: - 演员归类

    /// 开始演员归类：记下所选与来源，切到女优标签选演员。
    /// 来源页勾选状态保留在该页本地，取消回来原样。
    func beginClassification(codes: Set<String>,
                             sourceToken: UUID) {
        guard !codes.isEmpty else { return }
        pendingClassification = PendingClassification(
            codes: codes, sourceTab: selectedTab,
            sourceToken: sourceToken)
        selectedTab = 1
    }

    /// 取消归类：回来源标签，勾选不动。
    func cancelClassification() {
        guard let pending = pendingClassification else { return }
        pendingClassification = nil
        selectedTab = pending.sourceTab
    }

    /// 女优页点选演员并确认后完成归类：真同步落盘，
    /// 回来源标签并通知来源页清勾选+提示。
    func completeClassification(actress: String,
                                renameLead: Bool) {
        guard let pending = pendingClassification else { return }
        let changed = classifyEntries(
            codes: pending.codes, toActress: actress,
            renameLead: renameLead)
        pendingClassification = nil
        classificationCompletion = ClassificationCompletion(
            token: pending.sourceToken,
            message: changed > 0
                ? "已归类 \(changed) 部到「\(actress)」。"
                : "没有可归类的影片，未做改动。")
        selectedTab = pending.sourceTab
    }

    /// 把所选条目手动归类到目标演员名下（真同步）：
    /// 写 manualCategoryActress、清未归类文件夹标记，
    /// 女优分组/未归类/文件夹计数随派生缓存即时同步；
    /// 条目恒识别恒可见（见 LibraryEntry），重新扫描
    /// 原地合并、重刮只换元数据，都不覆盖归类字段，
    /// 不会弹回未归类。115 源文件不动。
    /// renameLead=true 时主演名一并改（manualLeadActress
    /// 与名单第一位同步）；false 时详情主演名保持原样，
    /// 只有分类归属变。返回实际归类部数。
    @discardableResult
    func classifyEntries(codes: Set<String>,
                         toActress rawName: String,
                         renameLead: Bool) -> Int {
        let name = rawName.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !name.isEmpty, !codes.isEmpty else { return 0 }
        var changed = 0
        for index in entries.indices
        where codes.contains(entries[index].id) {
            entries[index].manualCategoryActress = name
            entries[index].manualCategoryUpdatedAt = Date()
            entries[index].uncategorizedFolderID = nil
            if entries[index].metadata == nil {
                let entry = entries[index]
                let cover = entry.files
                    .compactMap { $0.thumbURL }
                    .first { !$0.isEmpty }
                entries[index].metadata = MovieMetadata(
                    code: entry.code,
                    title: entry.files.first.map {
                        Self.filenameTitle(for: $0)
                    } ?? entry.code,
                    coverURL: cover, thumbURL: nil,
                    actresses: renameLead ? [name] : [],
                    releaseDate: nil, duration: nil,
                    maker: nil, series: nil, tags: [],
                    rating: nil, detailURL: nil,
                    scrapedAt: Date(), source: "手动归类",
                    coverReferer: nil,
                    leadActressAvatarURL: nil,
                    actressInfoVersion: 1)
            }
            entries[index].state = .success
            if renameLead {
                _ = setLeadActress(
                    code: entries[index].id, name: name)
            }
            changed += 1
        }
        if changed > 0 {
            entriesVersion += 1
            objectWillChange.send()
            saveCache()
        }
        return changed
    }

    /// 格式分组（标签页置顶 MKV / ISO）：只认
    /// 这两种扩展名（大小写不敏感），按可见条目任一
    /// 文件命中计数，与类型分组同一口径。恒返回两组
    /// （数量可为 0），顺序 MKV 在前、ISO 在后。
    var formatGroups: [(value: String, entries: [LibraryEntry])] {
        if let cached = cachedFormatGroups,
           cached.version == entriesVersion {
            return cached.value
        }
        var mkv: [LibraryEntry] = []
        var iso: [LibraryEntry] = []
        for entry in visibleEntries {
            let exts = Set(entry.files.map { $0.fileExtension })
            if exts.contains("mkv") { mkv.append(entry) }
            if exts.contains("iso") { iso.append(entry) }
        }
        let value = [(value: "MKV", entries: mkv),
                     (value: "ISO", entries: iso)]
        cachedFormatGroups = (entriesVersion, value)
        return value
    }

    /// 刮削到双/多女主时排队等用户选主演员；
    /// 已手动定过主演或已确认过的的不再弹窗。
    func enqueueLeadChoiceIfNeeded(code: String) {
        guard let entry = entries.first(where: { $0.matchesIdentity(code) }),
              entry.manualLeadActress == nil,
              entry.leadActressConfirmed != true,
              let metadata = entry.metadata,
              !metadata.isFilenameFallback
        else { return }
        var seen = Set<String>()
        let actresses = metadata.actresses
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard actresses.count > 1,
              !pendingLeadChoices.contains(where: { $0.matchesIdentity(code) })
        else { return }
        pendingLeadChoices.append(LeadActressChoice(
            code: code, displayCode: entry.code,
            title: metadata.title, actresses: actresses))
    }

    /// 用户选定主演员（name 非 nil）或跳过（nil：暂用
    /// 第一位并标记已确认，不再重复弹窗）。出队下一部。
    func resolveLeadChoice(code: String, name: String?) {
        pendingLeadChoices.removeAll { $0.matchesIdentity(code) }
        if let name {
            if setLeadActress(code: code, name: name) {
                saveCache()
            }
        } else if let index = entries.firstIndex(
                    where: { $0.matchesIdentity(code) }) {
            entries[index].leadActressConfirmed = true
            saveCache()
        }
    }

    func toggleImportSelection(_ item: DriveItem) {
        if importSelection[item.id] != nil {
            importSelection.removeValue(forKey: item.id)
        } else {
            importSelection[item.id] = item
        }
    }

    /// 播放器呈现中：根 ContentView 据此联动隐藏状态栏
    /// （呈现链决定权可能归根 VC，故根视图同步隐藏）。
    @Published var isPlayerPresented = false
    @Published var isScanning = false
    @Published var isScraping = false
    /// 手动刮削时顺带同步女优大头照进行中，女优页据此提示。
    @Published var isRefreshingActressInfo = false
    @Published var progressText: String = ""
    @Published var errorMessage: String?
    @Published var selectedTab: Int = 0
    /// 演员归类进行中：非 nil 时女优页进入
    /// 选演员模式（横幅+点演员不跳转）。
    @Published var pendingClassification: PendingClassification?
    /// 演员归类完成通知，来源多选页凭令牌认领后清除。
    @Published var classificationCompletion:
        ClassificationCompletion?

    private var workTask: Task<Void, Never>?

    var isLoggedIn: Bool {
        !(cookie ?? "").isEmpty
    }

    /// 影片库可见条目：仅刮削成功且封面/番号一致者（版本缓存）。
    var visibleEntries: [LibraryEntry] {
        if let cached = cachedVisible,
           cached.version == entriesVersion {
            return cached.value
        }
        let value = entries.filter { $0.isLibraryVisible }
        cachedVisible = (entriesVersion, value)
        return value
    }

    /// 未达标条目：失败/待刮削/无封面/番号不一致，只在「失败」页出现。
    var failedEntries: [LibraryEntry] {
        if let cached = cachedFailed,
           cached.version == entriesVersion {
            return cached.value
        }
        let value = entries.filter { !$0.isLibraryVisible }
        cachedFailed = (entriesVersion, value)
        return value
    }

    /// 识别影片：已识别（刮削成功且非文件名兜底）且未被
    /// 用户移动进未归类文件夹的条目。媒体库首页分区与
    /// 列表页共用，版本缓存（510 部量级不全量重算）。
    var identifiedEntries: [LibraryEntry] {
        if let cached = cachedIdentified,
           cached.version == entriesVersion {
            return cached.value
        }
        let value = entries.filter {
            $0.isIdentified && $0.uncategorizedFolderID == nil
        }
        cachedIdentified = (entriesVersion, value)
        return value
    }

    /// 未归类未分组：未识别（文件名兜底/未刮削/刮削失败）
    /// 且还没移动进任何本地文件夹的条目。
    var uncategorizedUngroupedEntries: [LibraryEntry] {
        if let cached = cachedUncategorizedUngrouped,
           cached.version == entriesVersion {
            return cached.value
        }
        let value = entries.filter {
            !$0.isIdentified && $0.uncategorizedFolderID == nil
        }
        cachedUncategorizedUngrouped = (entriesVersion, value)
        return value
    }

    /// 未归类总数（未分组 + 各文件夹内未识别/已识别移入的
    /// 全部条目）：底部标签与页面标题计数用。
    var uncategorizedCount: Int {
        uncategorizedUngroupedEntries.count
            + entries.filter { $0.uncategorizedFolderID != nil }.count
    }

    /// 某本地文件夹直属影片（不含子文件夹，识别/未识别
    /// 移入的都在内）。
    func entriesInUncategorizedFolder(
        _ folderID: String) -> [LibraryEntry] {
        entries.filter { $0.uncategorizedFolderID == folderID }
    }

    func uncategorizedFolderName(_ folderID: String?) -> String? {
        guard let folderID else { return nil }
        return uncategorizedFolders.first { $0.id == folderID }?.name
    }

    // MARK: 未归类本地文件夹（可多级嵌套子文件夹）

    /// 顶层文件夹（parentID 为 nil 或父级已不存在的孤儿
    /// 也按顶层显示，避免删父级后子文件夹找不回来）。
    var rootUncategorizedFolders: [UncategorizedFolder] {
        let ids = Set(uncategorizedFolders.map { $0.id })
        return uncategorizedFolders.filter {
            $0.parentID == nil || !ids.contains($0.parentID!)
        }
    }

    /// 某文件夹的直接子文件夹。
    func childUncategorizedFolders(
        of folderID: String) -> [UncategorizedFolder] {
        uncategorizedFolders.filter { $0.parentID == folderID }
    }

    /// 文件夹及全部后代文件夹 id（含自身），防环。
    func uncategorizedFolderSubtreeIDs(
        _ folderID: String) -> Set<String> {
        var result: Set<String> = [folderID]
        var queue = [folderID]
        while let current = queue.popLast() {
            for child in uncategorizedFolders
            where child.parentID == current
                && !result.contains(child.id) {
                result.insert(child.id)
                queue.append(child.id)
            }
        }
        return result
    }

    /// 文件夹内影片数（含全部子文件夹）。
    func uncategorizedFolderEntryCount(_ folderID: String) -> Int {
        let subtree = uncategorizedFolderSubtreeIDs(folderID)
        return entries.filter {
            guard let id = $0.uncategorizedFolderID else {
                return false
            }
            return subtree.contains(id)
        }.count
    }

    /// 文件夹完整路径名（如「父 / 子 / 孙」），移动选择
    /// 列表里区分同名子文件夹用。防环、深度截断。
    func uncategorizedFolderPathName(_ folderID: String) -> String {
        var names: [String] = []
        var currentID: String? = folderID
        var visited: Set<String> = []
        while let id = currentID, !visited.contains(id),
              names.count < 10,
              let folder = uncategorizedFolders.first(
                  where: { $0.id == id }) {
            visited.insert(id)
            names.append(folder.name)
            currentID = folder.parentID
        }
        return names.reversed().joined(separator: " / ")
    }

    /// 新建文件夹（parentID 非 nil 建子文件夹）：名字去
    /// 空白后为空、或与同级已有重名返回 nil（不同级
    /// 可同名）。
    @discardableResult
    func createUncategorizedFolder(
        name: String,
        parentID: String? = nil) -> UncategorizedFolder? {
        let trimmed = name.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if let parentID,
           !uncategorizedFolders.contains(
               where: { $0.id == parentID }) {
            return nil
        }
        guard !trimmed.isEmpty,
              !uncategorizedFolders.contains(where: {
                  $0.parentID == parentID && $0.name == trimmed
              }) else { return nil }
        let folder = UncategorizedFolder(
            id: UUID().uuidString, name: trimmed,
            createdAt: Date(), parentID: parentID)
        uncategorizedFolders.append(folder)
        saveCache()
        return folder
    }

    /// 重命名文件夹：空名/与同级重名返回 false 不改。
    @discardableResult
    func renameUncategorizedFolder(id: String, name: String) -> Bool {
        let trimmed = name.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = uncategorizedFolders.firstIndex(
                  where: { $0.id == id }),
              !uncategorizedFolders.contains(where: {
                  $0.id != id
                      && $0.parentID
                          == uncategorizedFolders[index].parentID
                      && $0.name == trimmed
              }) else { return false }
        uncategorizedFolders[index].name = trimmed
        saveCache()
        return true
    }

    /// 删除文件夹（只删这一级）：直属影片上移到父文件夹
    /// （顶层则回未分组/识别影片），子文件夹上移一级
    /// 挂到父文件夹下，不删影片、不动 115 源文件与刮削。
    func deleteUncategorizedFolder(id: String) {
        guard let folder = uncategorizedFolders.first(
            where: { $0.id == id }) else { return }
        let parentID = folder.parentID
        var changed = false
        for index in entries.indices
        where entries[index].uncategorizedFolderID == id {
            entries[index].uncategorizedFolderID = parentID
            changed = true
        }
        for index in uncategorizedFolders.indices
        where uncategorizedFolders[index].parentID == id {
            uncategorizedFolders[index].parentID = parentID
        }
        uncategorizedFolders.removeAll { $0.id == id }
        if changed { entriesVersion += 1 }
        saveCache()
    }

    /// 批量移动到未归类文件夹（folderID=nil 移出回未分组/
    /// 识别影片）。只是本地归类标记。返回实际移动部数。
    @discardableResult
    func moveEntries(codes: Set<String>,
                     toUncategorizedFolder folderID: String?) -> Int {
        guard !codes.isEmpty else { return 0 }
        if let folderID,
           !uncategorizedFolders.contains(where: { $0.id == folderID }) {
            return 0
        }
        var moved = 0
        for index in entries.indices
        where codes.contains(entries[index].id)
            && entries[index].uncategorizedFolderID != folderID {
            entries[index].uncategorizedFolderID = folderID
            moved += 1
        }
        if moved > 0 {
            // entries 元素原地改不触发 didSet，手动 bump 版本
            // 让派生缓存（识别/未分组）失效，并通知视图刷新。
            entriesVersion += 1
            objectWillChange.send()
            saveCache()
        }
        return moved
    }

    /// 播放时发现内嵌字幕轨后补标「有字幕」：只写一次，
    /// 已标/已匹配外挂字幕的不重复存盘。
    func markEmbeddedSubtitles(code: String) {
        guard let index = entries.firstIndex(where: { $0.matchesIdentity(code) }),
              entries[index].hasEmbeddedSubtitles != true
        else { return }
        entries[index].hasEmbeddedSubtitles = true
        entriesVersion += 1
        objectWillChange.send()
        saveCache()
    }

    /// 类型分组（媒体库首页）：按版本缓存，避免每次 body 把
    /// 每部影片按每个类型复制一遍再排序。
    var genreGroups: [(value: String, entries: [LibraryEntry])] {
        if let cached = cachedGenreGroups,
           cached.version == entriesVersion {
            return cached.value
        }
        var grouped: [String: [LibraryEntry]] = [:]
        for entry in visibleEntries {
            for tag in entry.metadata?.tags ?? [] {
                let name = tag.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { continue }
                grouped[name, default: []].append(entry)
            }
        }
        var value = grouped.map { (value: $0.key, entries: $0.value) }
            .sorted {
                $0.entries.count != $1.entries.count
                    ? $0.entries.count > $1.entries.count
                    : $0.value < $1.value
            }
        // 「有字幕」标签置顶：所有已导入且带字幕的条目
        // （含未归类里的截帧导入，不只已识别的），点胶囊
        // 即可列出谁有字幕。刮削标签里若已有同名则合并去重。
        let subtitled = entries.filter { $0.hasSubtitles }
        if !subtitled.isEmpty {
            if let index = value.firstIndex(
                where: { $0.value == LibraryEntry.subtitleTagName }) {
                let existing = Set(value[index].entries.map { $0.id })
                value[index].entries += subtitled.filter {
                    !existing.contains($0.id)
                }
                let group = value.remove(at: index)
                value.insert(group, at: 0)
            } else {
                value.insert(
                    (value: LibraryEntry.subtitleTagName,
                     entries: subtitled), at: 0)
            }
        }
        cachedGenreGroups = (entriesVersion, value)
        return value
    }

    /// 主演女优分组（女优页）：按版本缓存。
    var actressGroups: [(value: String, entries: [LibraryEntry])] {
        if let cached = cachedActressGroups,
           cached.version == entriesVersion {
            return cached.value
        }
        var grouped: [String: [LibraryEntry]] = [:]
        for entry in visibleEntries {
            // 按分类归属分组：手动归类的归目标演员
            // （只归类不改名时主演名仍是原名，分类跟目标走）。
            if let lead = entry.effectiveCategoryActress,
               !lead.isEmpty {
                grouped[lead, default: []].append(entry)
            }
        }
        let value = grouped.map { (value: $0.key, entries: $0.value) }
            .sorted {
                $0.entries.count != $1.entries.count
                    ? $0.entries.count > $1.entries.count
                    : $0.value < $1.value
            }
        cachedActressGroups = (entriesVersion, value)
        return value
    }

    /// 清除失败列表：删掉全部未达标条目与未识别文件，
    /// 媒体库里已达标的条目不受影响。网盘原文件不动，
    /// 之后重新导入还会再进来。
    func clearFailedList() {
        entries.removeAll { !$0.isLibraryVisible }
        unrecognizedFiles = []
        saveCache()
    }

    /// 删除已导入影片（单删/多选删除共用）：只删媒体库导入记录、
    /// 播放进度与本地封面缓存，不删除 115 网盘源文件；
    /// 之后重新导入同一文件还会再进来。扫描/刮削进行中不删，
    /// 避免与导入合并互相打架。返回实际删除的部数。
    @discardableResult
    func deleteEntries(codes: Set<String>) -> Int {
        guard !codes.isEmpty, !isScanning, !isScraping else { return 0 }
        let removed = entries.filter { codes.contains($0.id) }
        guard !removed.isEmpty else { return 0 }
        entries.removeAll { codes.contains($0.id) }
        for entry in removed {
            playbackProgressByCode.removeValue(forKey: entry.id)
            CoverCache.shared.remove(code: entry.id)
            CoverCache.shared.remove(
                code: CoverCache.thumbCacheKey(for: entry.id))
            CoverCache.shared.remove(
                code: CoverCache.pan115CacheKey(for: entry.id))
            CoverCache.shared.remove(
                code: CoverCache.frameCacheKey(for: entry.id))
        }
        CoverImageLoader.clearMemoryCache()
        saveCache()
        return removed.count
    }

    /// 设置/取消 115 文件生成封面为主封面：fileID 非 nil 时先把
    /// 该文件的 115 封面下载校验并落盘（独立缓存键）；
    /// 115 生成封面宽度 <1000px（小图拉满详情头图必糊，
    /// 实测）时，同一次手动选择内改截高清视频帧作主封面，
    /// 截帧也失败才退回应用小图。nil 时切回刮削封面。
    /// 返回结果文案（含来源与像素尺寸）供界面提示。
    @discardableResult
    func setPreferredPan115Cover(code: String,
                                 fileID: String?) async throws -> String {
        guard let index = entries.firstIndex(where: { $0.matchesIdentity(code) })
        else { throw manualError("条目不存在，请重新扫描") }
        guard let fileID else {
            // 切回刮削封面：115 与视频帧两种本地主封面都清。
            entries[index].preferredPan115CoverFileID = nil
            entries[index].frameCoverFileID = nil
            bumpCoverRevision()
            saveCache()
            return "已切回刮削封面。"
        }
        guard let file = entries[index].files
            .first(where: { $0.id == fileID }),
              let thumbURL = file.thumbURL, !thumbURL.isEmpty
        else {
            throw manualError("该文件没有 115 生成的封面，"
                              + "点「从 115 读取封面」可补齐")
        }
        let data = await CoverCache.shared.download(
            urlString: thumbURL,
            code: CoverCache.pan115CacheKey(for: code),
            referer: "https://115.com/", force: true)
        let size = data.flatMap { CoverCache.pixelSize(of: $0) }
        if let size, size.width >= 1000 {
            try applyPan115Cover(code: code, fileID: fileID)
            return "已应用 115 封面 \(size.width)×\(size.height)。"
        }
        // 低清小图或下载失败：改截高清帧（仍是用户手动触发）。
        pan115CoverReadStage = size.map {
            "115 封面只有 \($0.width)×\($0.height) 太小，"
                + "正在截取高清视频帧…"
        } ?? "115 封面下载失败，正在截取高清视频帧…"
        defer { pan115CoverReadStage = nil }
        do {
            let result = try await captureFrameCover(
                code: code, files: [file])
            if let size {
                return "115 封面只有 \(size.width)×\(size.height) 太小，"
                    + "已截取高清帧封面 "
                    + "\(result.width)×\(result.height) 作主封面。"
            }
            return "已截取高清帧封面 "
                + "\(result.width)×\(result.height) 作主封面。"
        } catch let error as Pan115Error {
            if case .loginExpired = error { throw error }
            if case .notLoggedIn = error { throw error }
            guard let size else {
                throw manualError("115 封面下载失败，截帧也失败："
                                  + error.localizedDescription)
            }
            try applyPan115Cover(code: code, fileID: fileID)
            return "115 封面只有 \(size.width)×\(size.height) 太小，"
                + "截取高清帧失败（\(error.localizedDescription)），"
                + "已先应用 115 封面。"
        } catch {
            guard let size else { throw error }
            try applyPan115Cover(code: code, fileID: fileID)
            return "115 封面只有 \(size.width)×\(size.height) 太小，"
                + "截取高清帧失败（\(error.localizedDescription)），"
                + "已先应用 115 封面。"
        }
    }

    /// 把某文件的 115 生成封面设为主封面并持久化
    /// （与视频帧封面互斥，选 115 清帧）。
    private func applyPan115Cover(code: String,
                                  fileID: String) throws {
        guard let current = entries.firstIndex(
            where: { $0.matchesIdentity(code) }) else {
            throw manualError("条目不存在，请重新扫描")
        }
        entries[current].preferredPan115CoverFileID = fileID
        entries[current].frameCoverFileID = nil
        bumpCoverRevision()
        saveCache()
    }

    /// 正在补齐 115 封面的番号（防手动按钮重复触发）。
    /// 只由用户点「从 115 读取封面」触发，不自动批量拉取。
    private var pan115ThumbBackfillCodes: Set<String> = []

    /// 手动读取封面的当前阶段文案（按钮上显示，区分正在读
    /// 115 生成封面还是已转入截取视频帧兜底）；nil 为未在读。
    @Published var pan115CoverReadStage: String?

    /// 封面版本：主封面图片被覆盖（重读 115 封面/重截帧）
    /// 时递增。CachedImageView 的 memoryKey 带此版本，
    /// 否则同 cacheKey+同 URL 时 .task(id:) 不变、@State
    /// 旧图不刷新，磁盘换了高清图界面还显示旧糊图。
    @Published private(set) var coverRevision = 0

    func bumpCoverRevision() {
        coverRevision += 1
        CoverImageLoader.clearMemoryCache()
    }

    // MARK: 未归类手动批量截高清帧封面

    /// 批量截帧进度/结果提示（未归类页与文件夹页显示）。
    /// 只由用户点「批量截高清帧封面」触发，不自动跑。
    @Published private(set) var batchFrameCoverProgressText: String?
    @Published private(set) var isBatchFrameCoverRunning = false
    private var batchFrameCoverTask: Task<Void, Never>?
    private var batchFrameCoverCancelled = false
    /// 正在批量截帧的番号（手动读取同条时避让）。
    private(set) var batchFrameCoverCurrentCode: String?

    /// 手动批量截高清帧作主封面：对未识别且无封面/只有
    /// 115 小图、还没帧封面的影片串行逐个截，已有帧封面
    /// 跳过，失败跳过并汇总，可取消。
    /// - Parameter folderID: nil 截全部未归类（含文件夹内），
    ///   非 nil 只截该文件夹内的。
    func startBatchFrameCovers(folderID: String? = nil) {
        guard batchFrameCoverTask == nil else { return }
        guard isLoggedIn else {
            batchFrameCoverProgressText = "请先登录 115，再批量截高清帧。"
            return
        }
        guard !isScanning, !isScraping else {
            batchFrameCoverProgressText =
                "正在导入/刮削，等完成后再批量截高清帧。"
            return
        }
        // 文件夹页批量截帧含全部子文件夹里的影片。
        let subtree = folderID.map {
            uncategorizedFolderSubtreeIDs($0)
        }
        let codes = entries.filter { entry in
            if let subtree {
                guard let id = entry.uncategorizedFolderID,
                      subtree.contains(id) else { return false }
            }
            return needsBatchFrameCover(entry)
        }.map { $0.id }
        guard !codes.isEmpty else {
            batchFrameCoverProgressText =
                "没有需要截帧的影片（已有高清封面或帧封面）。"
            return
        }
        batchFrameCoverCancelled = false
        isBatchFrameCoverRunning = true
        batchFrameCoverProgressText =
            "准备批量截高清帧封面，共 \(codes.count) 部…"
        batchFrameCoverTask = Task { [weak self] in
            await self?.runBatchFrameCoverQueue(codes)
        }
    }

    /// 取消批量截帧：当前这部截完（或失败）后停下，
    /// 已截好的保留。
    func cancelBatchFrameCovers() {
        guard batchFrameCoverTask != nil else { return }
        batchFrameCoverCancelled = true
        batchFrameCoverProgressText = "正在取消批量截帧…"
    }

    private func needsBatchFrameCover(_ entry: LibraryEntry) -> Bool {
        guard !entry.isIdentified, !entry.usesFrameCover,
              entry.files.contains(where: { !$0.pickcode.isEmpty })
        else { return false }
        // 无任何封面 URL：必截。
        if entry.coverURL == nil, entry.posterURL == nil {
            return true
        }
        // 文件名兜底/115 主封面：封面多为 115 小图（实测
        // 128×72）。本地缓存图宽度已达 1000px 的不重复截，
        // 其余（小图或没缓存可查）截高清帧替换。
        if entry.metadata?.isFilenameFallback == true
            || entry.usesPan115Cover {
            let key = entry.usesPan115Cover
                ? CoverCache.pan115CacheKey(for: entry.id)
                : entry.id
            // 只读文件头判尺寸（ImageIO 读头），不把封面
            // 全图读进内存卡主线程。
            if let handle = try? FileHandle(
                forReadingFrom: CoverCache.shared.fileURL(for: key)),
               let data = try? handle.read(upToCount: 65_536),
               let size = CoverCache.pixelSize(of: data),
               size.width >= 1000 {
                try? handle.close()
                return false
            }
            return true
        }
        return false
    }

    private func runBatchFrameCoverQueue(_ codes: [String]) async {
        var succeeded = 0
        var failed = 0
        var skipped = 0
        var loginStopped = false
        for (index, code) in codes.enumerated() {
            if batchFrameCoverCancelled || Task.isCancelled {
                break
            }
            guard let entry = entries.first(where: { $0.matchesIdentity(code) }),
                  needsBatchFrameCover(entry),
                  !pan115ThumbBackfillCodes.contains(code)
            else {
                skipped += 1
                continue
            }
            batchFrameCoverCurrentCode = code
            batchFrameCoverProgressText =
                "正在批量截高清帧封面（第 \(index + 1) 部/"
                + "共 \(codes.count) 部）…"
            do {
                _ = try await captureFrameCover(
                    code: code, files: entry.files)
                succeeded += 1
            } catch let error as Pan115Error {
                // 登录失效整队停下，不逐个轰炸接口。
                if case .loginExpired = error {
                    loginStopped = true
                    break
                }
                if case .notLoggedIn = error {
                    loginStopped = true
                    break
                }
                failed += 1
            } catch {
                // 失败跳过：保留原封面/占位，手动入口还在，
                // 再次点批量按钮可重试失败的。
                failed += 1
            }
            batchFrameCoverCurrentCode = nil
            if pan115ThumbBackfillCodes.isEmpty {
                pan115CoverReadStage = nil
            }
        }
        batchFrameCoverCurrentCode = nil
        batchFrameCoverTask = nil
        isBatchFrameCoverRunning = false
        if loginStopped {
            batchFrameCoverProgressText =
                "115 登录已失效，批量截帧已停下"
                + "（成功 \(succeeded) 部）。重新登录后再点批量截帧。"
        } else if batchFrameCoverCancelled {
            batchFrameCoverProgressText =
                "批量截帧已取消：成功 \(succeeded) 部，"
                + "失败 \(failed) 部。"
        } else {
            batchFrameCoverProgressText =
                "批量截帧完成：成功 \(succeeded) 部，"
                + "失败 \(failed) 部"
                + (skipped > 0 ? "，跳过 \(skipped) 部。" : "。")
        }
        batchFrameCoverCancelled = false
    }

    /// 从 115 读取该条目文件的生成封面并回填持久化（只由用户
    /// 点「从 115 读取封面」触发，不自动批量）：先用 parentCID
    /// 列父目录按 fid/pickcode 匹配；列表没给封面（实测 u 可
    /// 为空）时，再逐个文件用 pickcode 调 get_info 详情接口
    /// 兜底；parentCID 缺失但有 pickcode 也能走详情接口，不再
    /// 要求重新导入。任一文件拿到封面即回填全部副本并
    /// saveCache。两路都拿不到生成封面时，同一次手动点击内
    /// 自动进入最后一路兜底：截视频任意一帧存本地作主封面
    /// （见 captureFrameCover）。仍失败时错误里附接口字段名
    /// 清单与截帧失败原因，方便截图定位。
    @discardableResult
    func backfillPan115Thumbs(
        code: String) async throws -> Pan115CoverReadOutcome {
        guard let entry = entries.first(where: { $0.matchesIdentity(code) })
        else { throw manualError("条目不存在，请重新扫描") }
        // 已有封面时手动点也重新读取最新生成封面并覆盖回填。
        let missing = entry.files
        guard !pan115ThumbBackfillCodes.contains(code) else {
            throw manualError("正在从 115 读取封面，请稍候")
        }
        guard batchFrameCoverCurrentCode != code else {
            throw manualError("正在批量截高清帧封面，请稍候")
        }
        guard isLoggedIn else { throw Pan115Error.notLoggedIn }
        let parentCIDs = Array(Set(missing.compactMap {
            file -> String? in
            guard let cid = file.parentCID, !cid.isEmpty
            else { return nil }
            return cid
        }))
        let pickcodes = Array(Set(missing.map { $0.pickcode }
            .filter { !$0.isEmpty }))
        guard !parentCIDs.isEmpty || !pickcodes.isEmpty else {
            throw manualError("该影片缺少所在文件夹和 pickcode 信息，"
                              + "无法读取 115 封面，请重新导入该文件夹一次")
        }
        pan115ThumbBackfillCodes.insert(code)
        pan115CoverReadStage = "正在从 115 读取封面…"
        defer {
            pan115ThumbBackfillCodes.remove(code)
            pan115CoverReadStage = nil
        }

        var thumbByKey: [String: (thumb: String, cid: String)] = [:]
        var foundFile = false
        var diagnostics: [String] = []

        // 第一路：列父目录（同目录多文件只列一次）。
        for cid in parentCIDs {
            let listed = try await client().listAllWithDebug(cid: cid)
            for item in listed.items where !item.isDirectory {
                let isTarget = missing.contains {
                    (!item.fid.isEmpty && $0.fid == item.fid)
                        || (!item.pickcode.isEmpty
                            && $0.pickcode == item.pickcode)
                }
                guard isTarget else { continue }
                foundFile = true
                guard let thumb = item.thumbURL, !thumb.isEmpty
                else { continue }
                if !item.fid.isEmpty {
                    thumbByKey["fid:\(item.fid)"] = (thumb, cid)
                }
                if !item.pickcode.isEmpty {
                    thumbByKey["pc:\(item.pickcode)"] = (thumb, cid)
                }
            }
            if thumbByKey.isEmpty,
               let line = listed.debug.split(separator: "\n")
                   .first(where: { $0.hasPrefix("第一条记录字段") }) {
                diagnostics.append("列表接口\(line)")
            }
        }

        // 第二路：列表没给封面时，按 pickcode 查文件详情兜底。
        if thumbByKey.isEmpty {
            for file in missing where !file.pickcode.isEmpty {
                do {
                    let info = try await client()
                        .fetchFileInfo(pickcode: file.pickcode)
                    if info.found { foundFile = true }
                    guard let thumb = info.thumbURL, !thumb.isEmpty else {
                        if !info.fieldNames.isEmpty {
                            diagnostics.append(
                                "详情接口字段："
                                + info.fieldNames.joined(separator: ", "))
                        }
                        continue
                    }
                    thumbByKey["pc:\(file.pickcode)"] =
                        (thumb, info.parentCID)
                    if !file.fid.isEmpty {
                        thumbByKey["fid:\(file.fid)"] =
                            (thumb, info.parentCID)
                    }
                    if !info.fid.isEmpty {
                        thumbByKey["fid:\(info.fid)"] =
                            (thumb, info.parentCID)
                    }
                } catch let error as Pan115Error {
                    // 登录问题直接透传，其余记下继续试下一个文件。
                    if case .loginExpired = error { throw error }
                    if case .notLoggedIn = error { throw error }
                    diagnostics.append(
                        "详情接口错误：\(error.localizedDescription)")
                }
            }
        }

        // 第三路（最后一路兜底）：生成封面两路都拿不到时，
        // 同一次手动点击内截视频任意一帧作主封面。文件在
        // 115 里都找不到时截帧同样无从下手，直接报原错误。
        if thumbByKey.isEmpty {
            let detail = diagnostics.isEmpty ? ""
                : "（" + diagnostics.joined(separator: "；") + "）"
            guard foundFile else {
                throw manualError(
                    "在 115 里没找到该文件（可能已移动或删除），"
                    + "无法读取封面" + detail)
            }
            pan115CoverReadStage =
                "115 没给生成封面，正在截取视频帧作封面…"
            do {
                let result = try await captureFrameCover(
                    code: code, files: missing)
                return .videoFrame(
                    fileName: result.fileName,
                    width: result.width, height: result.height,
                    pan115Size: nil)
            } catch let error as Pan115Error {
                if case .loginExpired = error { throw error }
                if case .notLoggedIn = error { throw error }
                throw manualError(
                    "115 没返回生成封面，截取视频帧也失败："
                    + error.localizedDescription + detail)
            } catch {
                throw manualError(
                    "115 没返回生成封面，截取视频帧也失败："
                    + error.localizedDescription + detail)
            }
        }

        // 回填全部副本：本地改完再一次性赋值，避免逐文件发布。
        var updatedCount = 0
        var newEntries = entries
        for entryIndex in newEntries.indices {
            for fileIndex in newEntries[entryIndex].files.indices {
                var file = newEntries[entryIndex].files[fileIndex]
                guard let hit = thumbByKey[file.dedupeKey]
                        ?? thumbByKey["fid:\(file.fid)"]
                else { continue }
                file.thumbURL = hit.thumb
                if (file.parentCID ?? "").isEmpty, !hit.cid.isEmpty {
                    file.parentCID = hit.cid
                }
                newEntries[entryIndex].files[fileIndex] = file
                if newEntries[entryIndex].matchesIdentity(code) {
                    updatedCount += 1
                }
            }
        }
        var newUnrecognized = unrecognizedFiles
        for fileIndex in newUnrecognized.indices {
            var file = newUnrecognized[fileIndex]
            guard let hit = thumbByKey[file.dedupeKey]
                    ?? thumbByKey["fid:\(file.fid)"]
            else { continue }
            file.thumbURL = hit.thumb
            if (file.parentCID ?? "").isEmpty, !hit.cid.isEmpty {
                file.parentCID = hit.cid
            }
            newUnrecognized[fileIndex] = file
        }
        guard updatedCount > 0 else {
            throw manualError("从 115 读到了封面，但没能匹配到该影片"
                              + "的文件记录，请重新扫描后再试")
        }
        entries = newEntries
        unrecognizedFiles = newUnrecognized
        // 读到生成封面后直接应用为主封面（用户手动点的
        // 意图就是用它；此前只回填、还要再去菜单选，
        // 详情头图一直是旧图）。先下载查实际像素：
        // 115 生成封面多为小图，宽度 <1000px 拉满详情
        // 头图必糊（实测），改截高清视频帧作主封面；
        // ≥1000px 才用 115 封面。强制重下覆盖磁盘旧图。
        guard let refreshed = entries.first(where: { $0.matchesIdentity(code) })
        else { throw manualError("条目不存在，请重新扫描") }
        let target = refreshed.files.first {
            $0.id == refreshed.preferredPan115CoverFileID
                && !($0.thumbURL ?? "").isEmpty
        } ?? refreshed.files.first {
            !($0.thumbURL ?? "").isEmpty
        }
        guard let target, let thumb = target.thumbURL else {
            saveCache()
            throw manualError("从 115 读到了封面，但没能匹配到该影片"
                              + "的文件记录，请重新扫描后再试")
        }
        let data = await CoverCache.shared.download(
            urlString: thumb,
            code: CoverCache.pan115CacheKey(for: code),
            referer: "https://115.com/", force: true)
        let size = data.flatMap { CoverCache.pixelSize(of: $0) }
        if let size, size.width >= 1000 {
            try applyPan115Cover(code: code, fileID: target.id)
            return .generatedCover(count: updatedCount,
                                   width: size.width,
                                   height: size.height)
        }
        pan115CoverReadStage = size.map {
            "115 封面只有 \($0.width)×\($0.height) 太小，"
                + "正在截取高清视频帧…"
        } ?? "115 封面下载失败，正在截取高清视频帧…"
        do {
            let result = try await captureFrameCover(
                code: code, files: refreshed.files)
            return .videoFrame(
                fileName: result.fileName,
                width: result.width, height: result.height,
                pan115Size: size.map { "\($0.width)×\($0.height)" })
        } catch let error as Pan115Error {
            if case .loginExpired = error { throw error }
            if case .notLoggedIn = error { throw error }
            guard let size else {
                saveCache()
                throw manualError("115 封面下载失败，截帧也失败："
                                  + error.localizedDescription)
            }
            // 截帧失败退回应用 115 小图，好过没有封面；
            // 提示带截帧失败原因汇总，用户截图即可定位。
            try applyPan115Cover(code: code, fileID: target.id)
            return .generatedCoverFrameFailed(
                count: updatedCount,
                width: size.width, height: size.height,
                reason: error.localizedDescription)
        } catch {
            guard let size else {
                saveCache()
                throw error
            }
            try applyPan115Cover(code: code, fileID: target.id)
            return .generatedCoverFrameFailed(
                count: updatedCount,
                width: size.width, height: size.height,
                reason: error.localizedDescription)
        }
    }

    /// 视频帧封面兜底：逐个文件截一帧存本地并设为主封面。
    /// 多路重试（有的能截有的不能，逐类兜底）：
    /// AVPlayer 容器：原画直链 → 刷新直链重试一次（直链
    /// 过期/403 时新链常能截）→ HLS 最高档 → 次档 → 第三档；
    /// mkv 等不支持容器：HLS 各档优先，最后也试一次直链
    /// （个别文件扩展名与实际容器不符，AVAsset 能嗅探打开）。
    /// AV 路线全失败后走 VLCKit 快照兜底（原画直链新取一条，
    /// 独立播放器实例截帧），救无转码 mkv/iso 与特殊编码。
    /// 直链绑定获取时的 UA，截帧请求带同款
    /// UA + Cookie。全部失败抛错并汇总每条已试路径与原因，
    /// 方便截图。登录类错误直接透传。
    private func captureFrameCover(
        code: String,
        files: [VideoFile],
        applyAsMainCover: Bool = true) async throws -> FrameCoverResult {
        let ordered = files.filter { $0.isPlayableByAVPlayer }
            + files.filter { !$0.isPlayableByAVPlayer }
        let candidates = ordered.filter { !$0.pickcode.isEmpty }
        guard !candidates.isEmpty else {
            throw manualError("该影片文件没有 pickcode，"
                              + "无法取直链截帧，请重新导入该文件夹一次")
        }
        var headers = ["User-Agent": Pan115Client.userAgent]
        if let cookie, !cookie.isEmpty {
            headers["Cookie"] = cookie
        }
        var reasons: [String] = []
        for file in candidates {
            // 组装本文件的截帧路线（标签供阶段提示与失败汇总）。
            var routes: [(label: String, url: URL,
                          timeout: TimeInterval)] = []
            let qualities = await TranscodeQualityFetcher.fetch(
                pickcode: file.pickcode, cookie: cookie)
            // HLS master playlist 路线排在分档前：交给 AVAsset
            // 自己选 variant（分档地址手动解析可能拼错/过期，
            // 真机实测分档 loadTracks 空轨）。接口地址与
            // TranscodeQualityFetcher 同源。
            let masterRoute: [(label: String, url: URL,
                               timeout: TimeInterval)] =
                qualities.isEmpty ? [] : [(
                    "HLS master",
                    URL(string: "https://115.com/api/video/m3u8/"
                        + "\(file.pickcode).m3u8")!,
                    60)]
            // fetch 已按码率降序；取前三档，最高档拉不动时
            // 次档码率低、更容易截到（清晰度略降好过失败）。
            let hlsRoutes: [(label: String, url: URL,
                            timeout: TimeInterval)] =
                qualities.prefix(3).enumerated().compactMap {
                    index, quality in
                    guard let url = quality.hlsURL else { return nil }
                    let tier = ["最高档", "次档", "第三档"][index]
                    return ("HLS\(tier) \(quality.label)", url,
                            index == 0 ? 60 : 45)
                }
            var loginError: Pan115Error?
            func directRoute(label: String) async -> URL? {
                do {
                    return try await client().fetchDownloadURL(
                        pickcode: file.pickcode,
                        userAgent: Pan115Client.userAgent)
                } catch let error as Pan115Error {
                    // 登录问题不在此吞：用哨兵 URL 无法透传，
                    // 改记原因并置标记，调用后统一抛出。
                    if case .loginExpired = error {
                        loginError = error
                    }
                    if case .notLoggedIn = error {
                        loginError = error
                    }
                    reasons.append(
                        "\(file.fileExtension) \(label)获取失败："
                        + error.localizedDescription)
                    return nil
                } catch {
                    reasons.append(
                        "\(file.fileExtension) \(label)获取失败："
                        + error.localizedDescription)
                    return nil
                }
            }
            if file.isPlayableByAVPlayer {
                if let url = await directRoute(label: "原画直链") {
                    routes.append(("原画直链", url, 60))
                }
                if let loginError { throw loginError }
                routes += masterRoute + hlsRoutes
            } else {
                routes += masterRoute + hlsRoutes
                if routes.isEmpty {
                    reasons.append(
                        "\(file.fileExtension) 容器 AVAsset 不支持，"
                        + "且 115 未提供转码流（未转码）")
                }
            }
            if routes.isEmpty, !file.isPlayableByAVPlayer {
                // 无转码的非 AV 容器：最后试直链嗅探一次。
                if let url = await directRoute(label: "直链") {
                    routes.append(("直链试截", url, 45))
                }
                if let loginError { throw loginError }
            }
            // 截到帧后落盘并设为主封面（AV/VLC 两路共用）；
            // 图片校验失败返回 nil，调用方记原因继续下一路。
            func applyFrame(jpeg: Data) throws -> FrameCoverResult? {
                // 头像编辑只要高清帧原图：不落主封面缓存、
                // 不改条目主封面选择，JPEG 直接回传。
                if !applyAsMainCover {
                    guard CoverCache.isImageData(jpeg) else {
                        return nil
                    }
                    let size = CoverCache.pixelSize(of: jpeg)
                    return FrameCoverResult(
                        fileName: file.name,
                        width: size?.width ?? 0,
                        height: size?.height ?? 0,
                        jpegData: jpeg)
                }
                guard CoverCache.shared.store(
                    data: jpeg,
                    code: CoverCache.frameCacheKey(for: code))
                else { return nil }
                // 截帧期间条目可能已被删除/改番号，重新定位。
                guard let entryIndex = entries.firstIndex(
                    where: { $0.matchesIdentity(code) }) else {
                    throw manualError("条目不存在，请重新扫描")
                }
                entries[entryIndex].frameCoverFileID = file.id
                entries[entryIndex].preferredPan115CoverFileID = nil
                bumpCoverRevision()
                saveCache()
                let size = CoverCache.pixelSize(of: jpeg)
                return FrameCoverResult(
                    fileName: file.name,
                    width: size?.width ?? 0,
                    height: size?.height ?? 0)
            }

            var triedDirect = false
            var index = 0
            while index < routes.count {
                let route = routes[index]
                index += 1
                pan115CoverReadStage =
                    "正在截取高清视频帧（\(route.label)）…"
                do {
                    let jpeg = try await VideoFrameCapture.captureJPEG(
                        url: route.url, headers: headers,
                        timeout: route.timeout)
                    if let result = try applyFrame(jpeg: jpeg) {
                        return result
                    }
                    reasons.append(
                        "\(route.label)截到的帧图片校验失败")
                } catch let error as Pan115Error {
                    throw error
                } catch {
                    reasons.append(
                        "\(file.fileExtension) \(route.label)截帧失败："
                        + error.localizedDescription)
                    // 原画直链失败：刷新直链重试一次插到队首
                    // （过期/403/临时拉流失败，新链常能截），
                    // 再不行才降到 HLS 各档。
                    if route.label == "原画直链", !triedDirect {
                        triedDirect = true
                        pan115CoverReadStage =
                            "直链截帧失败，正在刷新直链重试…"
                        if let url = await directRoute(
                            label: "刷新直链") {
                            routes.insert(
                                ("刷新直链", url, 60), at: index)
                        }
                        if let loginError { throw loginError }
                    }
                }
            }
            // 最后一路：VLCKit 快照（AV 全失败才走）。新取一条
            // 原画直链（旧链可能已过期），独立播放器实例截帧，
            // mkv/iso 无转码、特殊编码靠这路救。手动触发，
            // 预算给足 90 秒，阶段提示显示进度。
            pan115CoverReadStage =
                "常规截帧失败，正在用 VLC 内核截取高清帧…"
            if let url = await directRoute(label: "VLC 直链") {
                do {
                    let jpeg = try await VideoFrameCapture
                        .captureJPEGWithVLC(
                            url: url, headers: headers,
                            timeout: 90)
                    if let result = try applyFrame(jpeg: jpeg) {
                        return result
                    }
                    reasons.append("VLC 截到的帧图片校验失败")
                } catch let error as Pan115Error {
                    throw error
                } catch {
                    reasons.append(
                        "\(file.fileExtension) VLC 内核截帧失败："
                        + error.localizedDescription)
                }
            }
            if let loginError { throw loginError }
        }
        throw manualError("已试路径均失败："
            + (reasons.isEmpty ? "截帧失败，原因未知"
               : reasons.joined(separator: "；")))
    }

    init() {
        cookie = KeychainStore.load()
        loadCache()
    }

    // MARK: - 登录

    func saveCookie(_ newCookie: String) {
        let trimmed = newCookie.trimmingCharacters(in: .whitespacesAndNewlines)
        cookie = trimmed
        KeychainStore.save(trimmed)
    }

    /// 校验 Cookie 有效后才保存并进入主界面（账号密码登录/手动粘贴共用）。
    /// 校验失败抛错，由调用方提示用户，不会覆盖钥匙串里原有 Cookie。
    func loginWithCookie(_ newCookie: String) async throws {
        let trimmed = newCookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("UID="), trimmed.contains("SEID=") else {
            throw Pan115Error.server("Cookie 不完整，至少需要 UID 和 SEID")
        }
        // 与已保存登录态完全相同：直接复用，不重复发验证
        // 请求（降频、少触发 115 风控）；失效会在实际浏览/
        // 播放时报登录失效，再由用户重新登录。
        if trimmed == cookie {
            return
        }
        try await Pan115Client(cookie: trimmed).validateCookie()
        saveCookie(trimmed)
    }

    func logout() {
        cookie = nil
        KeychainStore.delete()
    }

    func client() -> Pan115Client {
        Pan115Client(cookie: cookie)
    }

    // MARK: - 播放进度

    func progress(for code: String) -> PlaybackProgress? {
        playbackProgressByCode[code]
    }

    /// 记录播放位置。播到接近结尾视为看完，清除进度（下次从头播）。
    /// force=false 为播放中定时保存：与上次记录位置差不足 12 秒
    /// 时跳过——playbackProgressByCode 是 @Published，每次赋值
    /// 都会让全部观察 store 的页面（媒体库分组/女优/网盘/设置）
    /// 全量重渲染，播放中每 5 秒一次是「运行一会就卡」的主因
    /// 之一。暂停/切集/退出走 force=true 立即落盘，续播不丢。
    func recordProgress(code: String, file: VideoFile, position: Double,
                        duration: Double, force: Bool = true) {
        guard position.isFinite, position > 0 else { return }
        if !force, let existing = playbackProgressByCode[code],
           existing.fileID == file.id,
           abs(existing.position - position) < 12,
           abs(existing.duration - duration) < 1 {
            return
        }
        if duration > 0, position >= duration - 15 {
            clearProgress(code: code)
            return
        }
        playbackProgressByCode[code] = PlaybackProgress(
            code: code,
            fileID: file.id,
            fileName: file.name,
            position: position,
            duration: duration,
            updatedAt: Date()
        )
        saveCache()
    }

    func clearProgress(code: String) {
        guard playbackProgressByCode.removeValue(forKey: code) != nil else { return }
        saveCache()
    }

    /// 继续观看：有进度、未看完的影片，按最近播放排序。
    var continueWatching: [(entry: LibraryEntry, progress: PlaybackProgress)] {
        if let cached = cachedContinueWatching,
           cached.entriesVersion == entriesVersion,
           cached.progressVersion == progressVersion {
            return cached.value
        }
        let value = playbackProgressByCode.values
            .filter { $0.position > 10 }
            .sorted { $0.updatedAt > $1.updatedAt }
            .compactMap { progress in
                entry(code: progress.code).flatMap { entry in
                    entry.isLibraryVisible
                        ? (entry: entry, progress: progress) : nil
                }
            }
        cachedContinueWatching = (entriesVersion, progressVersion, value)
        return value
    }

    // MARK: - 扫描 + 刮削

    /// 导入单个目录（兼容旧入口）：增量合并，不覆盖之前导入的影片。
    func scanAndScrape(rootCID: String, rootName: String) {
        importSelections([DriveItem(
            fid: "", cid: rootCID, name: rootName, size: 0,
            pickcode: "", isDirectory: true)])
    }

    /// 增量导入勾选的文件夹/视频文件（导入前整批选模式）：
    /// - 同一文件按 pickcode/file id 去重不重复建文件记录；
    ///   重复导入只按本次选择重组旧条目，不整批重刮/
    ///   重截：有自己封面跳过，没封面进未归类手动处理；
    /// - 导入过的文件夹（含子文件夹）记录持久化，网盘页显示「已导入」；
    /// - 重复扫描同一目录按最近一次扫描同步：本次扫描范围内
    ///   115 里已不存在的旧记录一并消失，数量与实际统一；
    ///   扫描范围外的旧导入保留，扫描失败/登录失效不误删；
    /// - mode=.scrape 只刮含新文件且没自己封面的目标；
    ///   mode=.frameCover 只给这类目标截高清帧。纯重复
    ///   目标永不自动刮削/截帧，保护 JavDB 账号；
    /// - 文件夹内字幕递归收集、按同名匹配到视频一并导入。
    func importSelections(_ selections: [DriveItem],
                          mode: ImportMode = .scrape,
                          detectDuplicates: Bool = false) {
        guard !isScanning, !isScraping,
              pendingDuplicateImport == nil,
              !selections.isEmpty else { return }
        workTask?.cancel()
        workTask = Task { [weak self] in
            guard let self else { return }
            await self.performImport(
                selections: selections, mode: mode,
                detectDuplicates: detectDuplicates)
        }
    }

    /// 查重位数记忆：默认前 7 位，用户可在同名页
    /// 调节（3...15），记住上次选择。
    static var duplicatePrefixLength: Int {
        get {
            let saved = UserDefaults.standard.integer(
                forKey: "duplicatePrefixLength")
            return saved == 0 ? 7 : min(max(saved, 3), 15)
        }
        set {
            UserDefaults.standard.set(
                min(max(newValue, 3), 15),
                forKey: "duplicatePrefixLength")
        }
    }

    /// 同名键：文件名去扩展名后前 length 个字符
    /// （符号也算，不足用全名），大小写不敏感。
    /// 例：7 位时 IPA-811 与 IPA-811-C 同为 IPA-811，
    /// SBMX-050/053/054 同为 SBMX-05；调到 8 位
    /// SBMX 三个分开，RBD-291-1-C/2-C 调到 9 位分开。
    static func duplicateKey(fileName: String,
                             length: Int = 7) -> String {
        let base = (fileName as NSString).deletingPathExtension
        return String(base.prefix(min(max(length, 3), 15)))
            .uppercased()
    }

    /// 本批视频按同名键分组，只返回 2+ 个的组，
    /// 组内按文件名排序，组间按首文件名排序。
    static func duplicateGroups(
        videos: [VideoFile],
        length: Int = 7) -> [DuplicateImportGroup] {
        var byKey: [String: [VideoFile]] = [:]
        for video in videos {
            byKey[duplicateKey(fileName: video.name,
                               length: length),
                  default: []].append(video)
        }
        return byKey
            .filter { $0.value.count > 1 }
            .map { key, files in
                DuplicateImportGroup(
                    key: key,
                    files: files.sorted {
                        $0.name.localizedStandardCompare($1.name)
                            == .orderedAscending
                    })
            }
            .sorted {
                ($0.files.first?.name ?? $0.key)
                    .localizedStandardCompare(
                        $1.files.first?.name ?? $1.key)
                    == .orderedAscending
            }
    }

    /// 文件是否已在媒体库（同名页行标记用）：
    /// 按 pickcode/fid 精确匹配已入库文件，
    /// 不用文件名兜底，避免同名不同文件误标成功。
    func isFileImported(_ file: VideoFile) -> Bool {
        let keys = importedMarkKeys()
        if !file.pickcode.isEmpty,
           keys.videoPC.contains(file.pickcode) {
            return true
        }
        if !file.fid.isEmpty, keys.videoFID.contains(file.fid) {
            return true
        }
        return false
    }

    /// 判断一个导入目标的路线与“自己的封面”归属。
    /// 封面不复制给别的影片：高清帧只认来源文件，
    /// 且本地帧图缓存必须还在；刮削封面只认真实
    /// 元数据番号与目标文件番号一致的来源（合并
    /// 目标整条吸收旧条目、或单文件旧条目手动匹配
    /// 时，代表番号即该旧条目元数据番号）。115
    /// 缩略图不算自己的刮削/高清帧封面。
    private func importRoute(
        files: [VideoFile], targetCode: String?,
        previousKeys: Set<String>,
        sourceEntries: [LibraryEntry],
        sourceKeysByID: [String: Set<String>]
    ) -> ImportTargetRoute {
        let repeatFiles = files.filter {
            previousKeys.contains($0.dedupeKey)
        }.count
        let newFiles = files.count - repeatFiles
        let targetKeys = Set(files.map { $0.dedupeKey })
        let targetFileIDs = Set(files.map { $0.id })

        // 高清帧：按目标文件顺序找帧图来源文件，
        // 缓存图缺失视为没有可用封面。
        var frameSource: LibraryEntry?
        var frameFileID: String?
        for file in files {
            if let source = sourceEntries.first(where: {
                $0.frameCoverFileID == file.id
                    && targetFileIDs.contains(file.id)
                    && CoverCache.shared.hasCachedFile(
                        for: CoverCache.frameCacheKey(
                            for: $0.id))
            }) {
                frameSource = source
                frameFileID = file.id
                break
            }
        }

        // 刮削封面：真实元数据 + 封面/海报 URL 非空，
        // 且番号对得上目标文件（或整条旧条目被本次
        // 目标吸收/单文件旧条目手动匹配）。
        let targetCodes = Set(files.compactMap { file in
            file.code.map {
                CodeExtractor.normalizeKey($0)
            }
        })
        let normalizedTargetCode = targetCode.map {
            CodeExtractor.normalizeKey($0)
        }
        let scrapeCandidates = sourceEntries.enumerated()
            .filter { item in
                let source = item.element
                guard let metadata = source.metadata,
                      !metadata.isFilenameFallback,
                      !((metadata.coverURL ?? "").isEmpty
                        && (metadata.thumbURL ?? "").isEmpty)
                else { return false }
                let metadataCode = CodeExtractor
                    .normalizeKey(metadata.code)
                if targetCodes.contains(metadataCode)
                    || metadataCode == normalizedTargetCode {
                    return true
                }
                let sourceKeys = sourceKeysByID[source.id]
                    ?? Set(source.files.map { $0.dedupeKey })
                if !sourceKeys.isEmpty,
                   sourceKeys.isSubset(of: targetKeys) {
                    return true
                }
                return source.files.count == 1
                    && source.files.first.map {
                        targetKeys.contains($0.dedupeKey)
                    } == true
            }
            .sorted { left, right in
                func rank(
                    _ item: (offset: Int,
                             element: LibraryEntry)
                ) -> (Int, Int, Int) {
                    let metadataCode = item.element.metadata
                        .map {
                            CodeExtractor.normalizeKey($0.code)
                        }
                    let codeRank =
                        metadataCode == normalizedTargetCode
                        ? 0 : 1
                    let firstFileRank: Int
                    if let first = files.first,
                       item.element.files.contains(where: {
                           $0.dedupeKey == first.dedupeKey
                       }) {
                        firstFileRank = 0
                    } else {
                        firstFileRank = 1
                    }
                    return (codeRank, firstFileRank,
                            item.offset)
                }
                return rank(left) < rank(right)
            }
        let scrapeSource = scrapeCandidates.first?.element

        let kind: ImportTargetRoute.Kind
        if frameSource != nil || scrapeSource != nil {
            kind = .skipOwnCover
        } else if newFiles > 0 {
            kind = .processNew
        } else {
            kind = .repeatNoCover
        }
        return ImportTargetRoute(
            kind: kind, repeatFiles: repeatFiles,
            newFiles: newFiles,
            frameSourceID: frameSource?.id,
            frameFileID: frameFileID,
            scrapeSourceID: scrapeSource?.id)
    }

    /// 同名页汇总：按当前位数分组与勾选模拟本次目标，
    /// 算出合并组数、单独导入文件数、本批条目数、
    /// 已在库文件数、拆分/合并旧条目数，以及重复
    /// 导入分流（有封面跳过/没封面进未归类/新文件
    /// 处理）。重复导入不归回旧分组：未勾文件即使
    /// 已在旧合并条目里，本次也拆成单独条目；勾中
    /// 文件按本次选择合并；不整批重刮/重截。
    func duplicateImportCounts(
        review: DuplicateImportReview,
        groups: [DuplicateImportGroup],
        selectedKeys: Set<String>) -> DuplicateImportCounts {
        var ownerByFileKey: [String: String] = [:]
        var entryByID: [String: LibraryEntry] = [:]
        var sourceKeysByEntryID: [String: Set<String>] = [:]
        var previousKeys = Set(
            unrecognizedFiles.map { $0.dedupeKey })
        for entry in entries {
            if entryByID[entry.id] == nil {
                entryByID[entry.id] = entry
            }
            sourceKeysByEntryID[entry.id] = Set(
                entry.files.map { $0.dedupeKey })
            for file in entry.files {
                previousKeys.insert(file.dedupeKey)
                if ownerByFileKey[file.dedupeKey] == nil {
                    ownerByFileKey[file.dedupeKey] = entry.id
                }
            }
        }
        var mergeTargets: [(key: String,
                            files: [VideoFile])] = []
        var mergedKeys: Set<String> = []
        for group in groups {
            let selected = group.files.filter {
                selectedKeys.contains($0.dedupeKey)
            }
            if selected.count >= 2 {
                mergeTargets.append(
                    (key: group.key, files: selected))
                mergedKeys.formUnion(
                    selected.map { $0.dedupeKey })
            }
        }
        let separateFiles = review.allVideos.filter {
            !mergedKeys.contains($0.dedupeKey)
        }
        var splitOutFiles = 0
        func countSplitOut(targetFiles: [VideoFile]) {
            let targetKeys = Set(
                targetFiles.map { $0.dedupeKey })
            for file in targetFiles {
                guard let owner = ownerByFileKey[
                        file.dedupeKey],
                      let sourceKeys =
                        sourceKeysByEntryID[owner],
                      sourceKeys.count > 1,
                      !targetKeys.isSuperset(of: sourceKeys)
                else { continue }
                splitOutFiles += 1
            }
        }
        var mergedAwayEntries = 0
        for target in mergeTargets {
            countSplitOut(targetFiles: target.files)
            let owners = Set(target.files.compactMap {
                ownerByFileKey[$0.dedupeKey]
            })
            if owners.count > 1 {
                mergedAwayEntries += owners.count - 1
            }
        }
        for file in separateFiles {
            countSplitOut(targetFiles: [file])
        }
        // 与落库共用同一路线判断，汇总数字不另算一套。
        var routes: [ImportTargetRoute] = []
        func route(files: [VideoFile],
                   targetCode: String?) {
            var seen: Set<String> = []
            var sources: [LibraryEntry] = []
            for file in files {
                guard let owner = ownerByFileKey[
                        file.dedupeKey],
                      seen.insert(owner).inserted,
                      let entry = entryByID[owner]
                else { continue }
                sources.append(entry)
            }
            routes.append(importRoute(
                files: files, targetCode: targetCode,
                previousKeys: previousKeys,
                sourceEntries: sources,
                sourceKeysByID: sourceKeysByEntryID))
        }
        for target in mergeTargets {
            let codes = Set(
                target.files.compactMap { $0.code })
            route(files: target.files,
                  targetCode: codes.count == 1
                      ? codes.first : target.key)
        }
        for file in separateFiles {
            route(files: [file],
                  targetCode: file.code
                      ?? Self.filenameTitle(for: file))
        }
        let skipRoutes = routes.filter {
            $0.kind == .skipOwnCover
        }
        let noCoverRoutes = routes.filter {
            $0.kind == .repeatNoCover
        }
        let processRoutes = routes.filter {
            $0.kind == .processNew
        }
        return DuplicateImportCounts(
            totalFiles: review.totalCount,
            duplicateFiles: groups.reduce(0) {
                $0 + $1.files.count
            },
            duplicateGroups: groups.count,
            mergeGroups: mergeTargets.count,
            separateFiles: separateFiles.count,
            // 本批条目只由本次目标决定：每个合并组
            // 一条、每个未勾文件一条，与旧分组无关。
            resultingEntries: mergeTargets.count
                + separateFiles.count,
            alreadyImportedFiles: review.allVideos.filter {
                previousKeys.contains($0.dedupeKey)
            }.count,
            splitOutFiles: splitOutFiles,
            mergedAwayEntries: mergedAwayEntries,
            repeatCoverSkipEntries: skipRoutes.count,
            repeatCoverSkipFiles: skipRoutes.reduce(0) {
                $0 + $1.repeatFiles
            },
            repeatNoCoverEntries: noCoverRoutes.count,
            repeatNoCoverFiles: noCoverRoutes.reduce(0) {
                $0 + $1.repeatFiles
            },
            newProcessEntries: processRoutes.count,
            newProcessRepeatFiles: processRoutes.reduce(0) {
                $0 + $1.repeatFiles
            })
    }

    /// 同名检测确认：全部文件都导入。勾选只决定合并：
    /// 同组勾中 2+ 个合并为一个条目，没勾的每个文件
    /// 单独成条。重复文件只重组：有自己封面跳过
    /// 刮削/截帧，没封面进未归类；新文件才按所选
    /// 模式刮削/截帧。
    func confirmDuplicateImport(selectedKeys: Set<String>,
                                prefixLength: Int) {
        guard let review = pendingDuplicateImport,
              !isScanning, !isScraping else { return }
        pendingDuplicateImport = nil
        Self.duplicatePrefixLength = prefixLength
        let groups = Self.duplicateGroups(
            videos: review.allVideos, length: prefixLength)
        var mergeSets: [[String]] = []
        var mergePrefixByFirstKey: [String: String] = [:]
        for group in groups {
            let selected = group.files.filter {
                selectedKeys.contains($0.dedupeKey)
            }
            if selected.count >= 2 {
                mergeSets.append(selected.map { $0.dedupeKey })
                if let first = selected.first {
                    mergePrefixByFirstKey[first.dedupeKey]
                        = group.key
                }
            }
        }
        workTask?.cancel()
        workTask = Task { [weak self] in
            guard let self else { return }
            self.isScanning = true
            self.errorMessage = nil
            self.progressText = "正在导入…"
            await self.finishImport(
                selections: review.selections,
                mode: review.mode,
                allVideos: review.allVideos,
                subtitles: review.subtitles,
                scannedDirectories: review.directories,
                scannedRootCIDs: review.rootCIDs,
                mergeSets: mergeSets,
                mergePrefixByFirstKey: mergePrefixByFirstKey)
            self.isScanning = false
        }
    }

    /// 同名检测取消：整批取消，媒体库/文件夹记录/
    /// 字幕/勾选全部保持原样。
    func cancelDuplicateImport() {
        guard pendingDuplicateImport != nil else { return }
        pendingDuplicateImport = nil
        progressText = "导入已取消，未做任何更改"
    }

    /// 只重试刮削失败/待刮削的条目。
    func retryScraping() {
        guard !isScanning, !isScraping else { return }
        workTask?.cancel()
        workTask = Task { [weak self] in
            guard let self else { return }
            await self.scrapePending()
        }
    }

    func cancelWork() {
        pendingDuplicateImport = nil
        workTask?.cancel()
        isScanning = false
        isScraping = false
        progressText = ""
    }

    private func performImport(selections: [DriveItem],
                               mode: ImportMode,
                               detectDuplicates: Bool) async {
        isScanning = true
        errorMessage = nil
        progressText = "正在导入…"
        defer { isScanning = false }

        let folders = selections.filter { $0.isDirectory }
        var videos: [VideoFile] = selections
            .filter { !$0.isDirectory && $0.isVideo }
            .map { Pan115Client.videoFile(from: $0, parentCID: $0.cid) }
        // 直接勾选的字幕文件也一并导入匹配（零纰漏）。
        var subtitles: [SubtitleFile] = selections
            .filter { !$0.isDirectory && $0.isSubtitle }
            .map {
                SubtitleFile(fid: $0.fid, name: $0.name,
                             pickcode: $0.pickcode,
                             parentCID: $0.cid,
                             lastScanRootCID: nil)
            }
        var scannedDirectories: [(cid: String, name: String,
                                  parentCID: String?)] = []
        var scannedRootCIDs: Set<String> = []

        do {
            for folder in folders {
                // 进度回调每个目录一次：节流到 0.3 秒，避免
                // progressText 高频发布让全部页面反复重渲染。
                var lastProgressAt = Date.distantPast
                let result = try await client().scanVideosDetailed(
                    rootCID: folder.cid
                ) { [weak self] dirs, found in
                    let now = Date()
                    guard now.timeIntervalSince(lastProgressAt) >= 0.3
                    else { return }
                    lastProgressAt = now
                    Task { @MainActor in
                        self?.progressText =
                            "正在导入「\(folder.name)」：已扫描 \(dirs) 个目录，发现 \(found) 个视频…"
                    }
                }
                videos.append(contentsOf: result.videos)
                subtitles.append(contentsOf: result.subtitles)
                scannedRootCIDs.insert(folder.cid)
                // 根目录名字以勾选时为准（扫描内部不知道根名字）。
                scannedDirectories.append(contentsOf: result.directories.map {
                    $0.cid == folder.cid
                        ? (cid: $0.cid, name: folder.name,
                           parentCID: $0.parentCID)
                        : $0
                })
            }
        } catch is CancellationError {
            progressText = "导入已取消"
            return
        } catch {
            errorMessage = error.localizedDescription
            progressText = ""
            return
        }

        // 本次视频先按去重键去重（勾选父子文件夹重叠时不重复）。
        var seenKeys: Set<String> = []
        videos = videos.filter { seenKeys.insert($0.dedupeKey).inserted }
        var seenSubtitleKeys: Set<String> = []
        subtitles = subtitles.filter {
            seenSubtitleKeys.insert($0.dedupeKey).inserted
        }

        // 同名检测：扫描已完成但尚未改动任何数据。
        // 有同名组先弹勾选页等用户确认；没有同名组
        // 直接按所选模式全部导入。取消=整批取消。
        if detectDuplicates {
            let length = Self.duplicatePrefixLength
            let groups = Self.duplicateGroups(
                videos: videos, length: length)
            if !groups.isEmpty {
                var parentNames: [String: String] = [:]
                for directory in scannedDirectories
                where !directory.name.isEmpty {
                    parentNames[directory.cid] = directory.name
                }
                pendingDuplicateImport = DuplicateImportReview(
                    mode: mode,
                    selections: selections,
                    allVideos: videos,
                    subtitles: subtitles,
                    directories: scannedDirectories,
                    rootCIDs: scannedRootCIDs,
                    parentNames: parentNames,
                    prefixLength: length)
                progressText = "发现 \(groups.count) 组同名文件，"
                    + "勾选要合并的，其余单独导入"
                return
            }
        }
        // 不检测 / 检测无同名：全部文件各自单独导入，
        // 一个文件一个条目，不按前缀、不按番号合并。
        await finishImport(
            selections: selections, mode: mode,
            allVideos: videos, subtitles: subtitles,
            scannedDirectories: scannedDirectories,
            scannedRootCIDs: scannedRootCIDs,
            mergeSets: [], mergePrefixByFirstKey: [:])
    }

    /// 导入落库段（扫描/同名确认之后才走）：
    /// - 全部扫描文件都导入，不跳过；
    /// - 目标分组只由本次选择决定：mergeSets 勾选
    ///   文件合并为一个条目，其余每个文件单独一条；
    /// - 重复导入同样重组：已在旧合并条目里的文件
    ///   本次未勾/不检测就拆出单独成条，勾中就合并，
    ///   不再归回旧分组；未扫文件留在原条目；
    /// - 落库后按路线分流：有自己封面的目标跳过，
    ///   纯重复没封面的进未归类，含新文件且没封面
    ///   的目标才按本次模式刮削/截帧一次。
    private func finishImport(
        selections: [DriveItem],
        mode: ImportMode,
        allVideos: [VideoFile],
        subtitles scannedSubtitles: [SubtitleFile],
        scannedDirectories: [(cid: String, name: String,
                              parentCID: String?)],
        scannedRootCIDs: Set<String>,
        mergeSets: [[String]],
        mergePrefixByFirstKey: [String: String]) async {
        let folders = selections.filter { $0.isDirectory }
        let scannedKeys = Set(allVideos.map { $0.dedupeKey })

        // 字幕同名匹配到本次全部视频并挂到文件上；
        // 没匹配上的保留记录，播放页可手动对应。
        // 本次扫描范围内旧的未匹配字幕先清掉再合并，
        // 避免 115 里已删的字幕还留着。
        let subtitleMatch = Self.matchSubtitles(
            subtitles: scannedSubtitles, videos: allVideos)
        let videos = subtitleMatch.videos
        let scannedDirectoryCIDs = Set(
            scannedDirectories.map { $0.cid })
        unmatchedSubtitles.removeAll { subtitle in
            Self.isInScanScope(
                parentCID: subtitle.parentCID,
                lastScanRootCID: subtitle.lastScanRootCID,
                scannedRootCIDs: scannedRootCIDs,
                scannedDirectoryCIDs: scannedDirectoryCIDs)
        }
        var unmatchedKeys = Set(
            unmatchedSubtitles.map { $0.dedupeKey })
        for subtitle in subtitleMatch.unmatched
        where unmatchedKeys.insert(subtitle.dedupeKey).inserted {
            unmatchedSubtitles.append(subtitle)
        }

        // 重复导入按本次选择只重组：先快照旧归属，
        // 本批文件从旧条目摘出，再按本次目标落库。
        // 未扫到的文件留在原条目；旧条目被本批文件
        // 全部占满时复用其身份/手动字段，拆出的其余
        // 条目新建身份。封面归属与手动归类随后按
        // 路线收口：有自己封面保留，没封面的纯重复
        // 条目清手动归类进未归类，不复制别人的封面。
        let originalEntries = entries
        var sourceByID: [String: LibraryEntry] = [:]
        var ownerIDByFileKey: [String: String] = [:]
        var oldFileByKey: [String: VideoFile] = [:]
        var sourceKeysByID: [String: Set<String>] = [:]
        for entry in originalEntries {
            if sourceByID[entry.id] == nil {
                sourceByID[entry.id] = entry
            }
            sourceKeysByID[entry.id] = Set(
                entry.files.map { $0.dedupeKey })
            for file in entry.files {
                if ownerIDByFileKey[file.dedupeKey] == nil {
                    ownerIDByFileKey[file.dedupeKey] = entry.id
                }
                if oldFileByKey[file.dedupeKey] == nil {
                    oldFileByKey[file.dedupeKey] = file
                }
            }
        }
        // 新/旧以本批开始前的去重键为准：已在条目或
        // 未识别列表里的都算重复导入，其余才是新文件。
        var previousKeys = Set(
            unrecognizedFiles.map { $0.dedupeKey })
        for entry in originalEntries {
            previousKeys.formUnion(
                entry.files.map { $0.dedupeKey })
        }
        let alreadyImportedFiles = videos.filter {
            previousKeys.contains($0.dedupeKey)
        }.count
        let addedFiles = videos.count - alreadyImportedFiles

        // 组装导入目标：勾选合并组 + 其余单文件。
        // 目标只由本次选择决定，与旧分组无关。
        struct ImportTarget {
            var files: [VideoFile]
            var isMerge: Bool
            var prefixKey: String?
        }
        let videoByKey = Dictionary(
            videos.map { ($0.dedupeKey, $0) },
            uniquingKeysWith: { first, _ in first })
        var targets: [ImportTarget] = []
        var mergedFileKeys: Set<String> = []
        for set in mergeSets {
            let files = set.compactMap { videoByKey[$0] }
            guard files.count >= 2 else { continue }
            targets.append(ImportTarget(
                files: files, isMerge: true,
                prefixKey: set.first.flatMap {
                    mergePrefixByFirstKey[$0]
                }))
            mergedFileKeys.formUnion(files.map { $0.dedupeKey })
        }
        for video in videos
        where !mergedFileKeys.contains(video.dedupeKey) {
            targets.append(ImportTarget(
                files: [video], isMerge: false, prefixKey: nil))
        }
        let mergeGroupCount = targets.filter { $0.isMerge }.count
        let separateFileCount = videos.count - mergedFileKeys.count

        func sourceIDs(for target: ImportTarget) -> [String] {
            var counts: [String: Int] = [:]
            var order: [String] = []
            for file in target.files {
                guard let owner = ownerIDByFileKey[
                    file.dedupeKey] else { continue }
                if counts[owner] == nil { order.append(owner) }
                counts[owner, default: 0] += 1
            }
            return order.sorted {
                let left = counts[$0] ?? 0
                let right = counts[$1] ?? 0
                if left != right { return left > right }
                return (order.firstIndex(of: $0) ?? 0)
                    < (order.firstIndex(of: $1) ?? 0)
            }
        }
        var splitOutFiles = 0
        var mergedAwayEntries = 0
        for target in targets {
            let targetKeys = Set(target.files.map { $0.dedupeKey })
            for file in target.files {
                guard let owner = ownerIDByFileKey[
                        file.dedupeKey],
                      let sourceKeys = sourceKeysByID[owner],
                      sourceKeys.count > 1,
                      !targetKeys.isSuperset(of: sourceKeys)
                else { continue }
                splitOutFiles += 1
            }
            if target.isMerge {
                let owners = Set(target.files.compactMap {
                    ownerIDByFileKey[$0.dedupeKey]
                })
                if owners.count > 1 {
                    mergedAwayEntries += owners.count - 1
                }
            }
        }

        // 同一文件重复导入时刷新文件信息：文件夹扫描
        // 以本次字幕匹配为准；直接勾选单个文件没扫
        // 字幕，保留之前匹配的字幕与扫描根归属。
        func refreshedFile(_ file: VideoFile) -> VideoFile {
            guard let old = oldFileByKey[file.dedupeKey]
            else { return file }
            var refreshed = file
            if refreshed.lastScanRootCID == nil {
                refreshed.subtitles = old.subtitles
                refreshed.lastScanRootCID = old.lastScanRootCID
            }
            return refreshed
        }
        // 新条目身份：番号已被别的条目占用时按首文件
        // 去重键派生独立 entryID，同番号多条互不覆盖；
        // 番号唯一时 entryID 为 nil，id 即番号（旧口径）。
        var reservedEntryIDs = Set(originalEntries.map { $0.id })
        func newEntryID(code: String,
                        firstFile: VideoFile) -> String? {
            let codeTaken = entries.contains {
                $0.code == code && $0.id == code
            } || reservedEntryIDs.contains(code)
                && entries.contains { $0.id == code }
            guard codeTaken else {
                reservedEntryIDs.insert(code)
                return nil
            }
            let safe = firstFile.dedupeKey.map { character in
                character.isLetter || character.isNumber
                    ? character : "-"
            }
            var candidate = "entry-" + String(safe)
            var suffix = 2
            while reservedEntryIDs.contains(candidate) {
                candidate = "entry-" + String(safe)
                    + "-\(suffix)"
                suffix += 1
            }
            reservedEntryIDs.insert(candidate)
            return candidate
        }
        func targetCode(
            _ target: ImportTarget
        ) -> (code: String, duplicateGroupKey: String?) {
            let codes = Set(target.files.compactMap { $0.code })
            if target.isMerge {
                if codes.count == 1, let only = codes.first {
                    return (only, nil)
                }
                let code = target.prefixKey
                    ?? Self.filenameTitle(for: target.files[0])
                return (code, code)
            }
            if let fileCode = target.files[0].code {
                return (fileCode, nil)
            }
            return (Self.filenameTitle(for: target.files[0]), nil)
        }

        // 旧条目若被本批文件全部占满（无未扫残留），
        // 可被一个目标复用身份；拆分时第一个目标复用，
        // 其余新建。残留未扫文件的旧条目不复用，
        // 目标全部新建，残留条目原样保留。
        var claimedShellIDs: Set<String> = []
        var shellIDByTargetIndex: [Int: String] = [:]
        for (index, target) in targets.enumerated() {
            let candidates = sourceIDs(for: target).filter {
                sourceID in
                guard !claimedShellIDs.contains(sourceID),
                      let sourceKeys = sourceKeysByID[sourceID]
                else { return false }
                return sourceKeys.isSubset(of: scannedKeys)
            }
            if let shellID = candidates.first {
                claimedShellIDs.insert(shellID)
                shellIDByTargetIndex[index] = shellID
            }
        }

        // 本批文件先从全部旧条目摘出（含历史误入多条
        // 的重复副本），未扫文件留在原条目。
        entries = entries.map { entry in
            var residual = entry
            residual.files.removeAll {
                scannedKeys.contains($0.dedupeKey)
            }
            return residual
        }

        var createdEntries = 0
        var resultingEntryIDs: [String] = []
        var targetSourceIDs: [[String]] = []
        var routeByEntryID: [String: ImportTargetRoute] = [:]

        for (index, target) in targets.enumerated() {
            let sources = sourceIDs(for: target)
            targetSourceIDs.append(sources)
            let sourceEntries = sources.compactMap {
                sourceByID[$0]
            }
            let (code, duplicateGroupKey) = targetCode(target)
            let files = target.files.map { refreshedFile($0) }
            let targetFileIDs = Set(files.map { $0.id })
            let route = importRoute(
                files: target.files, targetCode: code,
                previousKeys: previousKeys,
                sourceEntries: sourceEntries,
                sourceKeysByID: sourceKeysByID)

            var entry: LibraryEntry
            if let shellID = shellIDByTargetIndex[index],
               let shell = sourceByID[shellID] {
                entry = shell
                // 番号要变时先把旧身份固定进 entryID，
                // 封面缓存/播放进度键不丢。
                if entry.entryID == nil, entry.code != code {
                    entry.entryID = entry.id
                }
                entry.code = code
                entry.files = files
                entry.duplicateGroupKey = duplicateGroupKey
                // 旧元数据与新目标番号不一致时不冒充本片：
                // 清掉等本次刮削/兜底重建。手动匹配且
                // 元数据番号与目标一致才保留。
                if let metadata = entry.metadata,
                   !metadata.isFilenameFallback,
                   CodeExtractor.normalizeKey(metadata.code)
                       != CodeExtractor.normalizeKey(code) {
                    entry.metadata = nil
                    entry.state = .pending
                    entry.isManuallyMatched = nil
                }
                if entry.metadata?.isFilenameFallback == true,
                   Set((sourceKeysByID[shellID] ?? []))
                       != Set(files.map { $0.dedupeKey }) {
                    // 拆分/合并后旧文件名兜底标题已不对应
                    // 本目标，清掉按本目标文件重建。
                    entry.metadata = nil
                    entry.state = .pending
                }
            } else {
                entry = LibraryEntry(
                    code: code, files: files,
                    metadata: nil, state: .pending)
                entry.entryID = newEntryID(
                    code: code, firstFile: target.files[0])
                entry.duplicateGroupKey = duplicateGroupKey
                createdEntries += 1
                // 先继承手动字段：主来源优先，其余来源
                // 补空。纯重复没封面的目标随后统一清掉
                // 手动归类进未归类；有自己封面的保留。
                for source in sourceEntries {
                    if entry.manualLeadActress == nil {
                        entry.manualLeadActress =
                            source.manualLeadActress
                        entry.manualLeadActressUpdatedAt =
                            source.manualLeadActressUpdatedAt
                    }
                    if entry.manualCategoryActress == nil {
                        entry.manualCategoryActress =
                            source.manualCategoryActress
                        entry.manualCategoryUpdatedAt =
                            source.manualCategoryUpdatedAt
                    }
                    if entry.uncategorizedFolderID == nil {
                        entry.uncategorizedFolderID =
                            source.uncategorizedFolderID
                    }
                }
                if entry.manualLeadActress != nil {
                    entry.leadActressConfirmed =
                        sourceEntries.first?.leadActressConfirmed
                }
                // 真实元数据只继承番号与目标一致的来源，
                // 不把旧合并条目的影片信息复制给拆出的
                // 其他影片；路线认定的封面来源随后补回。
                if let source = sourceEntries.first(where: {
                    guard let metadata = $0.metadata,
                          !metadata.isFilenameFallback
                    else { return false }
                    return CodeExtractor.normalizeKey(
                        metadata.code)
                        == CodeExtractor.normalizeKey(code)
                }), let metadata = source.metadata {
                    entry.metadata = metadata
                    entry.state = .success
                    if source.manuallyMatched {
                        entry.isManuallyMatched = true
                    }
                    // 同番号自己的封面缓存复制到新身份。
                    CoverCache.shared.copy(
                        from: source.id, to: entry.id)
                    CoverCache.shared.copy(
                        from: CoverCache.thumbCacheKey(
                            for: source.id),
                        to: CoverCache.thumbCacheKey(
                            for: entry.id))
                }
            }

            // 合并吸收的其他旧条目手动字段补空；
            // 封面偏好只保留指向本目标文件的。
            for source in sourceEntries {
                if entry.manualLeadActress == nil {
                    entry.manualLeadActress =
                        source.manualLeadActress
                    entry.manualLeadActressUpdatedAt =
                        source.manualLeadActressUpdatedAt
                }
                if entry.manualCategoryActress == nil {
                    entry.manualCategoryActress =
                        source.manualCategoryActress
                    entry.manualCategoryUpdatedAt =
                        source.manualCategoryUpdatedAt
                }
                if entry.uncategorizedFolderID == nil {
                    entry.uncategorizedFolderID =
                        source.uncategorizedFolderID
                }
                if entry.metadata == nil,
                   let metadata = source.metadata,
                   !metadata.isFilenameFallback,
                   CodeExtractor.normalizeKey(metadata.code)
                       == CodeExtractor.normalizeKey(code) {
                    entry.metadata = metadata
                    entry.state = .success
                    if entry.id != source.id {
                        CoverCache.shared.copy(
                            from: source.id, to: entry.id)
                        CoverCache.shared.copy(
                            from: CoverCache.thumbCacheKey(
                                for: source.id),
                            to: CoverCache.thumbCacheKey(
                                for: entry.id))
                    }
                }
                if entry.preferredPan115CoverFileID == nil,
                   let fileID = source.preferredPan115CoverFileID,
                   targetFileIDs.contains(fileID) {
                    entry.preferredPan115CoverFileID = fileID
                    if entry.id != source.id {
                        CoverCache.shared.copy(
                            from: CoverCache.pan115CacheKey(
                                for: source.id),
                            to: CoverCache.pan115CacheKey(
                                for: entry.id))
                    }
                }
                if entry.frameCoverFileID == nil,
                   let fileID = source.frameCoverFileID,
                   targetFileIDs.contains(fileID) {
                    entry.frameCoverFileID = fileID
                    if entry.id != source.id {
                        CoverCache.shared.copy(
                            from: CoverCache.frameCacheKey(
                                for: source.id),
                            to: CoverCache.frameCacheKey(
                                for: entry.id))
                    }
                }
            }
            if let fileID = entry.preferredPan115CoverFileID,
               !targetFileIDs.contains(fileID) {
                entry.preferredPan115CoverFileID = nil
            }
            if let fileID = entry.frameCoverFileID,
               !targetFileIDs.contains(fileID) {
                entry.frameCoverFileID = nil
            }
            // 自己的刮削封面来源若被上面的通用继承漏掉
            // （如合并不同番号、单文件手动匹配无番号），
            // 把该来源的真实元数据/封面缓存补回本条目；
            // 只补路线认定的来源，不复制别的影片封面。
            if let scrapeSourceID = route.scrapeSourceID,
               let scrapeSource = sourceByID[scrapeSourceID],
               let metadata = scrapeSource.metadata {
                let currentMatches = entry.metadata.map {
                    !$0.isFilenameFallback
                        && CodeExtractor.normalizeKey($0.code)
                            == CodeExtractor.normalizeKey(
                                metadata.code)
                        && !(($0.coverURL ?? "").isEmpty
                             && ($0.thumbURL ?? "").isEmpty)
                } ?? false
                if !currentMatches {
                    entry.metadata = metadata
                    entry.state = .success
                    if scrapeSource.manuallyMatched {
                        entry.isManuallyMatched = true
                    }
                    if entry.id != scrapeSource.id {
                        CoverCache.shared.copy(
                            from: scrapeSource.id, to: entry.id)
                        CoverCache.shared.copy(
                            from: CoverCache.thumbCacheKey(
                                for: scrapeSource.id),
                            to: CoverCache.thumbCacheKey(
                                for: entry.id))
                    }
                }
                // 单文件手动匹配、文件名无番号：番号以
                // 手动匹配的元数据为准，不退回文件名。
                if !target.isMerge,
                   target.files.first?.code == nil,
                   CodeExtractor.normalizeKey(entry.code)
                       != CodeExtractor.normalizeKey(
                           metadata.code) {
                    if entry.entryID == nil {
                        entry.entryID = entry.id
                    }
                    entry.code = metadata.code
                }
            }
            // 自己的高清帧封面：只认来源文件那一帧，
            // 缓存图复制到本条目身份（路线已验缓存存在）。
            if let frameSourceID = route.frameSourceID,
               let frameFileID = route.frameFileID {
                entry.frameCoverFileID = frameFileID
                if entry.id != frameSourceID {
                    CoverCache.shared.copy(
                        from: CoverCache.frameCacheKey(
                            for: frameSourceID),
                        to: CoverCache.frameCacheKey(
                            for: entry.id))
                }
            }
            // 帧封面记录指向本目标文件但本地帧图已不在：
            // 不冒充有封面，清掉记录等手动重截。
            if entry.frameCoverFileID != nil,
               !CoverCache.shared.hasCachedFile(
                   for: CoverCache.frameCacheKey(
                       for: entry.id)) {
                entry.frameCoverFileID = nil
            }
            // 纯重复且没自己封面：自动进底部未归类。
            // 清手动归类/主演与同名合并标记，否则
            // isIdentified 会把它算已识别、进不了未归类；
            // 元数据落回本文件的文件名兜底且不带封面
            // （115 缩略图不算封面），文件/字幕/进度
            // 保留，用户在未归类里手动匹配/刮削/截帧。
            if route.kind == .repeatNoCover {
                entry.manualCategoryActress = nil
                entry.manualCategoryUpdatedAt = nil
                entry.manualLeadActress = nil
                entry.manualLeadActressUpdatedAt = nil
                entry.leadActressConfirmed = nil
                entry.uncategorizedFolderID = nil
                entry.duplicateGroupKey = nil
                entry.preferredPan115CoverFileID = nil
                entry.frameCoverFileID = nil
                entry.isManuallyMatched = nil
                entry.metadata = nil
                var fallback = filenameFallbackMetadata(
                    for: entry)
                fallback.coverURL = nil
                fallback.thumbURL = nil
                entry.metadata = fallback
                entry.state = .success
            }
            routeByEntryID[entry.id] = route

            // 手动匹配标记只在元数据番号与目标一致时
            // 保留；拆出的其他影片不冒充手动匹配。
            if entry.manuallyMatched,
               let metadata = entry.metadata,
               CodeExtractor.normalizeKey(metadata.code)
                   != CodeExtractor.normalizeKey(code) {
                entry.isManuallyMatched = nil
            }

            if let existingIndex = entries.firstIndex(
                where: { $0.id == entry.id }) {
                entries[existingIndex] = entry
            } else {
                entries.append(entry)
            }
            resultingEntryIDs.append(entry.id)
        }

        // 播放进度跟文件走：进度文件落到哪个目标条目，
        // 进度就归哪个身份；未扫残留文件进度留原条目；
        // 同一目标多份进度保留最近播放的一份。
        if !playbackProgressByCode.isEmpty {
            var rebuiltProgress: [String: PlaybackProgress] = [:]
            func keepProgress(_ progress: PlaybackProgress,
                              for entryID: String) {
                var moved = progress
                moved.code = entryID
                if let existing = rebuiltProgress[entryID],
                   existing.updatedAt >= moved.updatedAt {
                    return
                }
                rebuiltProgress[entryID] = moved
            }
            for (oldID, progress) in playbackProgressByCode {
                if let targetIndex = targets.firstIndex(
                    where: { target in
                        target.files.contains {
                            $0.id == progress.fileID
                        }
                    }) {
                    keepProgress(
                        progress,
                        for: resultingEntryIDs[targetIndex])
                } else if entries.contains(where: {
                    $0.id == oldID && !$0.files.isEmpty
                }) {
                    keepProgress(progress, for: oldID)
                } else if let targetIndex = targetSourceIDs
                    .firstIndex(where: { $0.contains(oldID) }) {
                    keepProgress(
                        progress,
                        for: resultingEntryIDs[targetIndex])
                }
            }
            playbackProgressByCode = rebuiltProgress
        }

        // 被本批文件占满且未被复用身份的旧条目已变空，
        // 移除；有未扫残留的旧条目不在此列。
        let resultingIDSet = Set(resultingEntryIDs)
        entries.removeAll { entry in
            entry.files.isEmpty
                && sourceByID[entry.id] != nil
                && !resultingIDSet.contains(entry.id)
        }
        entries.sort {
            $0.code != $1.code ? $0.code < $1.code
                : $0.id < $1.id
        }

        // 无番号文件已按文件名入库，不再进未识别列表；
        // 旧缓存里同文件还在未识别列表的移出防重复。
        let importedKeys = Set(videos.map { $0.dedupeKey })
        unrecognizedFiles.removeAll {
            importedKeys.contains($0.dedupeKey)
        }

        // 按最近一次扫描同步：本次扫描范围内、本次没
        // 扫到的旧文件说明 115 里已不存在，一并消失。
        // 扫描范围外旧导入不动；直接勾选文件不做清理。
        var removedStaleFiles = 0
        if !scannedRootCIDs.isEmpty {
            var removedEntryIDs: [String] = []
            for index in entries.indices {
                let before = entries[index].files.count
                entries[index].files.removeAll { file in
                    !scannedKeys.contains(file.dedupeKey)
                        && Self.isInScanScope(
                            parentCID: file.parentCID,
                            lastScanRootCID: file.lastScanRootCID,
                            scannedRootCIDs: scannedRootCIDs,
                            scannedDirectoryCIDs:
                                scannedDirectoryCIDs)
                }
                removedStaleFiles +=
                    before - entries[index].files.count
                if entries[index].files.isEmpty {
                    removedEntryIDs.append(entries[index].id)
                }
            }
            if !removedEntryIDs.isEmpty {
                let removedSet = Set(removedEntryIDs)
                entries.removeAll { removedSet.contains($0.id) }
                resultingEntryIDs.removeAll {
                    removedSet.contains($0)
                }
                for entryID in removedEntryIDs {
                    playbackProgressByCode.removeValue(
                        forKey: entryID)
                    CoverCache.shared.remove(code: entryID)
                    CoverCache.shared.remove(
                        code: CoverCache.thumbCacheKey(
                            for: entryID))
                    CoverCache.shared.remove(
                        code: CoverCache.pan115CacheKey(
                            for: entryID))
                    CoverCache.shared.remove(
                        code: CoverCache.frameCacheKey(
                            for: entryID))
                }
                CoverImageLoader.clearMemoryCache()
            }
            unrecognizedFiles.removeAll { file in
                !scannedKeys.contains(file.dedupeKey)
                    && Self.isInScanScope(
                        parentCID: file.parentCID,
                        lastScanRootCID: file.lastScanRootCID,
                        scannedRootCIDs: scannedRootCIDs,
                        scannedDirectoryCIDs: scannedDirectoryCIDs)
            }
        }

        // 本批条目数 = 本次目标数（同步清理后仍在的），
        // 与文件数分开报，用户可对账。
        let resultingEntries = resultingEntryIDs.count

        // 本次处理队列只收含新文件且没自己封面的
        // 目标：有封面跳过、纯重复没封面进未归类的
        // 都不进队列，永不自动刮削/截帧。刮削模式
        // 有代表番号的刮一次；无番号/同名强制合并
        // 条目按文件名兜底。截帧模式无真实元数据的
        // 先落文件名兜底，随后逐条截帧，已有真实
        // 元数据不因截帧被清掉。
        var forceScrapeEntryIDs: Set<String> = []
        var filenameFallbackEntryIDs: Set<String> = []
        for entryID in resultingEntryIDs {
            guard routeByEntryID[entryID]?.kind
                    == .processNew,
                  let entry = entries.first(where: {
                      $0.matchesIdentity(entryID)
                  }) else { continue }
            switch mode {
            case .scrape:
                let hasRepresentativeCode =
                    entry.duplicateGroupKey == nil
                    && (entry.manuallyMatched
                        || entry.files.contains { file in
                            guard let fileCode = file.code
                            else { return false }
                            return CodeExtractor.normalizeKey(
                                fileCode)
                                == CodeExtractor.normalizeKey(
                                    entry.code)
                        })
                if hasRepresentativeCode {
                    forceScrapeEntryIDs.insert(entryID)
                } else if !entry.manuallyMatched {
                    filenameFallbackEntryIDs.insert(entryID)
                }
            case .frameCover:
                if !entry.manuallyMatched,
                   entry.metadata == nil
                       || entry.metadata?.isFilenameFallback
                           == true {
                    filenameFallbackEntryIDs.insert(entryID)
                }
            }
        }
        for entryID in filenameFallbackEntryIDs {
            await applyFilenameFallback(code: entryID)
        }

        // 记录已导入文件夹（含子文件夹）+ 递归视频
        // 总数/已导入数：按文件数算，主文件夹聚合
        // 全部子文件夹，徽标已导入 n/n 或部分导入 n/n。
        let directoryParent: [String: String?] = Dictionary(
            scannedDirectories.map { ($0.cid, $0.parentCID) },
            uniquingKeysWith: { _, last in last })
        func descendantCIDs(of root: String) -> Set<String> {
            var result: Set<String> = [root]
            var grew = true
            while grew {
                grew = false
                for (cid, parent) in directoryParent {
                    if let parent, result.contains(parent),
                       !result.contains(cid) {
                        result.insert(cid)
                        grew = true
                    }
                }
            }
            return result
        }
        let libraryFileKeysByParent: [(key: String,
                                       parent: String?,
                                       root: String?)] =
            entries.flatMap { $0.files }.map {
                (key: $0.dedupeKey, parent: $0.parentCID,
                 root: $0.lastScanRootCID)
            } + unrecognizedFiles.map {
                (key: $0.dedupeKey, parent: $0.parentCID,
                 root: $0.lastScanRootCID)
            }
        for directory in scannedDirectories {
            let subtree = descendantCIDs(of: directory.cid)
            let total = Set(allVideos.filter { video in
                (video.parentCID.map { subtree.contains($0) }
                    ?? false)
                    || video.lastScanRootCID == directory.cid
            }.map { $0.dedupeKey }).count
            let imported = min(total, Set(
                libraryFileKeysByParent.filter { file in
                    (file.parent.map { subtree.contains($0) }
                        ?? false)
                        || file.root == directory.cid
                }.map { $0.key }).count)
            if let index = importedFolders.firstIndex(
                where: { $0.cid == directory.cid }) {
                importedFolders[index].importedAt = Date()
                if !directory.name.isEmpty {
                    importedFolders[index].name = directory.name
                }
                importedFolders[index].parentCID =
                    directory.parentCID
                    ?? importedFolders[index].parentCID
                importedFolders[index].totalVideoCount = total
                importedFolders[index].importedVideoCount = imported
            } else {
                importedFolders.append(ImportedFolderRecord(
                    cid: directory.cid, name: directory.name,
                    importedAt: Date(),
                    parentCID: directory.parentCID,
                    totalVideoCount: total,
                    importedVideoCount: imported))
            }
        }

        importSelection = [:]
        lastScanRootName = folders.first?.name ?? selections.first?.name
        lastScanDate = Date()
        saveCache()
        // 对账汇总：文件数、新/重复、拆分/合并旧
        // 条目、本批条目与三路分流分开写清。重复
        // 文件数 = 有封面跳过 + 没封面进未归类 +
        // 随新文件合并处理的已导入文件，可核对。
        let finalRoutes = resultingEntryIDs.compactMap {
            routeByEntryID[$0]
        }
        let skipRoutes = finalRoutes.filter {
            $0.kind == .skipOwnCover
        }
        let noCoverRoutes = finalRoutes.filter {
            $0.kind == .repeatNoCover
        }
        let processRoutes = finalRoutes.filter {
            $0.kind == .processNew
        }
        let skipRepeatFiles = skipRoutes.reduce(0) {
            $0 + $1.repeatFiles
        }
        let skipNewFiles = skipRoutes.reduce(0) {
            $0 + $1.newFiles
        }
        let noCoverFiles = noCoverRoutes.reduce(0) {
            $0 + $1.repeatFiles
        }
        let processRepeatFiles = processRoutes.reduce(0) {
            $0 + $1.repeatFiles
        }
        var summary = "导入完成：文件 \(videos.count) 个"
            + "（新文件 \(addedFiles) 个，"
            + "已导入重复 \(alreadyImportedFiles) 个），"
            + "合并 \(mergeGroupCount) 组，"
            + "其余单独导入 \(separateFileCount) 个"
        if splitOutFiles > 0 {
            summary += "，从旧条目拆出 \(splitOutFiles) 个文件"
        }
        if mergedAwayEntries > 0 {
            summary += "，合并掉旧条目 \(mergedAwayEntries) 个"
        }
        summary += "，本批共 \(resultingEntries) 个条目"
            + "（新建 \(createdEntries) 个），"
            + "媒体库共 \(entries.count) 部"
        summary += "。有封面跳过 \(skipRoutes.count) 条"
            + "（已导入文件 \(skipRepeatFiles) 个"
            + (skipNewFiles > 0
                ? "，新文件 \(skipNewFiles) 个随合并跳过"
                : "")
            + "），没封面进未归类 \(noCoverRoutes.count) 条"
            + "（已导入文件 \(noCoverFiles) 个），"
            + "新文件处理 \(processRoutes.count) 条"
            + (processRepeatFiles > 0
                ? "（含已导入文件 \(processRepeatFiles) 个"
                    + "随新文件合并处理）"
                : "")
        if removedStaleFiles > 0 {
            summary += "，同步移除已不存在的 "
                + "\(removedStaleFiles) 个文件"
        }
        progressText = summary

        switch mode {
        case .scrape:
            if forceScrapeEntryIDs.isEmpty {
                progressText = summary
                    + (filenameFallbackEntryIDs.isEmpty
                        ? "。本次没有新文件需要刮削，"
                            + "未请求 JavDB。"
                        : "。新条目无可刮番号/同名合并，"
                            + "已按文件名入库 "
                            + "\(filenameFallbackEntryIDs.count) 部，"
                            + "未请求 JavDB。")
            } else {
                await scrapePending(
                    onlyEntryIDs: forceScrapeEntryIDs,
                    forceUpdateEntryIDs: forceScrapeEntryIDs,
                    completionSummary: summary,
                    fallbackUpdatedCount:
                        filenameFallbackEntryIDs.count)
            }
        case .frameCover:
            let processEntryIDs = Set(
                resultingEntryIDs.filter {
                    routeByEntryID[$0]?.kind == .processNew
                })
            if processEntryIDs.isEmpty {
                progressText = summary
                    + "。本次没有新文件需要截帧，"
                    + "未重新截取高清帧。"
            } else {
                await captureFrameCoversForImport(
                    entryIDs: processEntryIDs,
                    summary: summary)
            }
        }
    }

    /// 截帧模式导入收尾：只给含新文件且没自己封面
    /// 的目标逐条截高清帧作主封面；纯重复目标不进
    /// 本队列。失败条目留在未归类等手动截帧/匹配，
    /// 登录失效整队停。
    private func captureFrameCoversForImport(
        entryIDs: Set<String>, summary: String) async {
        let targets = entries.filter {
            entryIDs.contains($0.id)
                && $0.files.contains { !$0.pickcode.isEmpty }
        }.map { $0.id }
        let skippedNoPickcode = entryIDs.count - targets.count
        guard !targets.isEmpty else {
            progressText = summary
                + "。截帧失败 \(skippedNoPickcode) 部"
                + "（文件没有 pickcode），"
                + "已进未归类，可手动处理"
            return
        }
        var succeeded = 0
        var failed = skippedNoPickcode
        var loginStopped = false
        for (index, code) in targets.enumerated() {
            if Task.isCancelled { break }
            guard let entry = entries.first(
                where: { $0.matchesIdentity(code) }) else {
                failed += 1
                continue
            }
            progressText = "正在截取高清帧封面（第 \(index + 1) 部"
                + "/共 \(targets.count) 部）…"
            do {
                _ = try await captureFrameCover(
                    code: code, files: entry.files)
                succeeded += 1
            } catch let error as Pan115Error {
                if case .loginExpired = error {
                    loginStopped = true
                    break
                }
                if case .notLoggedIn = error {
                    loginStopped = true
                    break
                }
                failed += 1
            } catch {
                failed += 1
            }
            if pan115ThumbBackfillCodes.isEmpty {
                pan115CoverReadStage = nil
            }
        }
        saveCache()
        let notAttempted = max(
            0, targets.count - succeeded
                - (failed - skippedNoPickcode))
        if loginStopped {
            progressText = summary
                + "。115 登录已失效，截帧已停下"
                + "（成功 \(succeeded) 部，失败 \(failed) 部，"
                + "未截 \(notAttempted) 部），"
                + "未截条目在未归类，重新登录后手动截帧"
        } else if Task.isCancelled {
            progressText = summary
                + "。截帧已取消：成功 \(succeeded) 部，"
                + "失败 \(failed) 部，未截 \(notAttempted) 部，"
                + "未截条目在未归类，可手动截帧"
        } else {
            progressText = summary
                + "。新条目截高清帧成功 \(succeeded) 部"
                + (failed > 0
                    ? "，失败 \(failed) 部"
                        + "（已进未归类，可手动处理）"
                    : "")
        }
    }

    /// 文件是否属于本次扫描范围（同步清理判断）：
    /// 上次扫描根目录是本次根之一，或父目录在本次扫到的
    /// 目录集合内。两者都不是 = 范围外旧导入，不动。
    static func isInScanScope(
        parentCID: String?,
        lastScanRootCID: String?,
        scannedRootCIDs: Set<String>,
        scannedDirectoryCIDs: Set<String>) -> Bool {
        if let lastScanRootCID,
           scannedRootCIDs.contains(lastScanRootCID) {
            return true
        }
        if let parentCID,
           scannedDirectoryCIDs.contains(parentCID) {
            return true
        }
        return false
    }

    // MARK: 字幕同名匹配

    /// 字幕匹配结果：挂好字幕的视频 + 没匹配上的字幕。
    struct SubtitleMatchResult {
        var videos: [VideoFile]
        var unmatched: [SubtitleFile]
    }

    /// 剥掉字幕文件名尾部的语言/版本后缀，得到与视频
    /// 同名的核心名（小写）：.chs/.cht/.zh-cn/_eng/-jpn/
    /// [简体]/(中字)/.forced/.sdh 等可叠加多层。
    static func subtitleCoreStem(_ stem: String) -> String {
        let suffixes: Set<String> = [
            "chs", "cht", "chi", "zho", "zh", "zh-cn", "zh-tw",
            "zh-hans", "zh-hant", "cn", "tc", "sc", "gb", "big5",
            "eng", "en", "jpn", "ja", "jp", "kor", "ko", "kr",
            "chs&eng", "cht&eng", "eng&chs", "简体", "繁体",
            "简中", "繁中", "中文", "中字", "双语", "简英",
            "繁英", "default", "forced", "sdh", "cc", "full",
            "完整版", "修正版"
        ]
        var core = stem.lowercased()
            .trimmingCharacters(in: .whitespaces)
        var changed = true
        while changed {
            changed = false
            // [chs] / (简体) / 【中字】 形式
            for pair in [("[", "]"), ("(", ")"),
                         ("【", "】"), ("（", "）")] {
                if core.hasSuffix(pair.1),
                   let open = core.lastIndex(of: Character(pair.0)) {
                    let inside = String(
                        core[core.index(after: open)
                            ..< core.index(before: core.endIndex)])
                    if suffixes.contains(inside) {
                        core = String(core[..<open])
                            .trimmingCharacters(
                                in: CharacterSet(
                                    charactersIn: " ._-"))
                        changed = true
                    }
                }
            }
            // .chs / _eng / -zh-cn / 空格+简体 形式
            for separator in [".", "_", "-", " "] {
                guard let range = core.range(
                    of: separator, options: .backwards)
                else { continue }
                let tail = String(core[range.upperBound...])
                if suffixes.contains(tail) {
                    core = String(core[..<range.lowerBound])
                        .trimmingCharacters(
                            in: CharacterSet(charactersIn: " ._-"))
                    changed = true
                    break
                }
            }
        }
        return core
    }

    /// 字幕语言优先级（中文优先，播放自动挂第一份）。
    static func subtitleLanguageRank(_ name: String) -> Int {
        let lower = name.lowercased()
        let chinese = ["chs", "cht", "zh", "简", "繁", "中文",
                       "中字", "双语", ".cn", "_cn"]
        if chinese.contains(where: { lower.contains($0) }) {
            return 0
        }
        if lower.contains("eng") || lower.contains(".en") {
            return 2
        }
        return 1
    }

    /// 把字幕按同名匹配到视频（零纰漏分级）：
    /// 1 同目录 + 核心名相等；2 同目录 + 字幕名以视频名
    /// 为前缀（分隔符跟随）；3 跨目录（字幕在 Subs 子
    /// 文件夹等）+ 核心名相等；4 字幕名含视频番号。
    /// 每份字幕只挂到最佳等级的视频（同级多部全挂，
    /// 如同名多分集）；没匹配上的返回 unmatched 保留。
    static func matchSubtitles(
        subtitles: [SubtitleFile],
        videos: [VideoFile]) -> SubtitleMatchResult {
        guard !subtitles.isEmpty else {
            return SubtitleMatchResult(videos: videos,
                                       unmatched: [])
        }
        var result = videos
        var unmatched: [SubtitleFile] = []
        // 预计算视频核心名/番号，避免字幕×视频重复算。
        let videoInfo = videos.map { video -> (
            stem: String, core: String, code: String?) in
            let stem = (video.name as NSString)
                .deletingPathExtension.lowercased()
            return (stem, subtitleCoreStem(stem),
                    video.code?.lowercased())
        }
        for subtitle in subtitles {
            let stem = (subtitle.name as NSString)
                .deletingPathExtension.lowercased()
            let core = subtitleCoreStem(stem)
            var bestRank = Int.max
            var bestIndexes: [Int] = []
            for (index, video) in videos.enumerated() {
                let info = videoInfo[index]
                let sameDirectory =
                    subtitle.parentCID != nil
                    && subtitle.parentCID == video.parentCID
                let rank: Int?
                if core == info.core || stem == info.stem {
                    rank = sameDirectory ? 1 : 3
                } else if sameDirectory,
                          stem.hasPrefix(info.stem),
                          stem.count > info.stem.count,
                          "._- [(".contains(
                              stem[stem.index(
                                  stem.startIndex,
                                  offsetBy: info.stem.count)]) {
                    rank = 2
                } else if let code = info.code, !code.isEmpty,
                          core.contains(code)
                            || stem.contains(code) {
                    rank = 4
                } else {
                    rank = nil
                }
                guard let rank else { continue }
                if rank < bestRank {
                    bestRank = rank
                    bestIndexes = [index]
                } else if rank == bestRank {
                    bestIndexes.append(index)
                }
            }
            if bestIndexes.isEmpty {
                unmatched.append(subtitle)
            } else {
                for index in bestIndexes {
                    var attached = result[index].subtitles ?? []
                    if !attached.contains(where: {
                        $0.dedupeKey == subtitle.dedupeKey
                    }) {
                        attached.append(subtitle)
                    }
                    result[index].subtitles = attached
                }
            }
        }
        // 每部视频字幕中文优先排序，播放自动挂第一份。
        for index in result.indices {
            result[index].subtitles?.sort {
                let left = subtitleLanguageRank($0.name)
                let right = subtitleLanguageRank($1.name)
                return left != right ? left < right
                    : $0.name < $1.name
            }
            if result[index].subtitles?.isEmpty == true {
                result[index].subtitles = nil
            }
        }
        return SubtitleMatchResult(videos: result,
                                   unmatched: unmatched)
    }

    /// - Parameter onlyEntryIDs: 非 nil 时只处理这些
    ///   条目身份（增量导入用，同番号分开的条目各自
    ///   刮削），nil 时处理全部未达标（失败页重试用）。
    /// - Parameter completionSummary: 导入对账汇总，
    ///   刮削结束文案带上它，文件数/条目数可核对。
    /// - Parameter forceUpdateEntryIDs: 导入时含新文件
    ///   且没自己封面的目标，必须真的刮一次（不走
    ///   补封面捷径）；纯重复目标永不进此集合。
    ///   失败保留旧真实元数据，不落文件名兜底覆盖。
    /// - Parameter fallbackUpdatedCount: 本批新条目无
    ///   可刮番号/同名合并、已按文件名入库的数量。
    private func scrapePending(
        onlyEntryIDs: Set<String>? = nil,
        forceUpdateEntryIDs: Set<String> = [],
        completionSummary: String? = nil,
        fallbackUpdatedCount: Int = 0) async {
        // 待处理 = 未达标条目 + 元数据已成功但封面文件缺失的条目
        // （如用户清过封面缓存）：后者只补下封面，不重刮元数据。
        // 手动匹配条目不自动重刮（避免覆盖用户修改），仅在已达标但
        // 封面文件缺失时补下封面。forceUpdate 例外：
        // 含新文件且没自己封面的导入目标必须刮一次。
        let pendingCodes = entries
            .filter { entry in
                if let onlyEntryIDs,
                   !onlyEntryIDs.contains(entry.id) { return false }
                if forceUpdateEntryIDs.contains(entry.id) {
                    return entry.duplicateGroupKey == nil
                }
                if entry.manuallyMatched {
                    return entry.isLibraryVisible
                        && !CoverCache.shared.hasCachedFile(for: entry.posterCacheKey)
                }
                // 文件名兜底条目在用户手动重试时再试刮削，
                // 成功后覆盖文件名标题与 115 封面。重复
                // 导入不走这里（纯重复目标不进刮削队列）。
                if entry.metadata?.isFilenameFallback == true {
                    // 无番号文件没有可刮的番号，不自动重试，
                    // 用户可在详情「修改匹配」手动填番号刮削。
                    // 同名强制条目（如 DLDSS-5）同样不按
                    // 前缀键刮削，避免刮到错片/反复重试。
                    if entry.duplicateGroupKey != nil {
                        return false
                    }
                    return entry.files.contains { $0.code != nil }
                }
                return !entry.isLibraryVisible
                    || !CoverCache.shared.hasCachedFile(for: entry.posterCacheKey)
            }
            .map { $0.id }
        guard !pendingCodes.isEmpty else {
            if let completionSummary {
                progressText = completionSummary
                    + (fallbackUpdatedCount > 0
                        ? "。新条目无可刮番号/同名合并，"
                            + "已按文件名入库 "
                            + "\(fallbackUpdatedCount) 部，"
                            + "未请求 JavDB。"
                        : "。本次没有新文件需要刮削，"
                            + "未请求 JavDB。")
            } else {
                progressText = "全部影片已刮削完成"
            }
            // 手动刮削触发：顺带同步女优大头照（只补头像）。
            await syncLeadActressAvatars()
            return
        }

        isScraping = true
        defer { isScraping = false }
        var done = 0
        var scrapeSucceeded = 0
        var scrapeFailed = 0

        for code in pendingCodes {
            if Task.isCancelled {
                progressText = "刮削已取消（已完成 \(done)/\(pendingCodes.count)）"
                saveCache()
                return
            }
            let displayCode = entries.first(
                where: { $0.matchesIdentity(code) })?.code ?? code
            progressText = "正在刮削 \(displayCode)"
                + "（\(done + 1)/\(pendingCodes.count)）…"
            let isForceUpdate =
                forceUpdateEntryIDs.contains(code)
            do {
                // 已有成功元数据、只是封面文件缺失：按已存封面地址补下即可。
                // 含新文件的导入目标不走补封面捷径，必须刮元数据。
                if !isForceUpdate,
                   let entry = entries.first(where: { $0.matchesIdentity(code) }),
                   entry.isLibraryVisible, let metadata = entry.metadata,
                   !metadata.isFilenameFallback {
                    var repaired = false
                    // 发售封面与竖版海报图分开缓存，缺哪张补哪张。
                    if let coverURL = metadata.coverURL, !coverURL.isEmpty,
                       await CoverCache.shared.download(
                           urlString: coverURL, code: code,
                           referer: metadata.coverReferer) != nil {
                        repaired = true
                    }
                    if let thumbURL = metadata.thumbURL, !thumbURL.isEmpty,
                       await CoverCache.shared.download(
                           urlString: thumbURL,
                           code: CoverCache.thumbCacheKey(for: code),
                           referer: metadata.coverReferer) != nil {
                        repaired = true
                    }
                    if repaired {
                        done += 1
                        if done % 5 == 0 { saveCache() }
                        continue
                    }
                    // 手动条目封面补不下来也不自动重刮，保留用户匹配，
                    // 用户可在「修改匹配」里换封面 URL。
                    if entry.manuallyMatched {
                        done += 1
                        if done % 5 == 0 { saveCache() }
                        continue
                    }
                }
                let wasFilenameFallback = entries
                    .first(where: { $0.matchesIdentity(code) })?
                    .metadata?.isFilenameFallback == true
                let metadata = try await scrapeOne(
                    code: displayCode,
                    forceCoverDownload: isForceUpdate
                        || wasFilenameFallback,
                    cacheCode: code)
                if let index = entries.firstIndex(where: { $0.matchesIdentity(code) }) {
                    // 手动主演不被刮削覆盖：新元数据名单把
                    // 手动主演移回第一位。
                    var merged = metadata
                    if let manual = entries[index].manualLeadActress,
                       !manual.isEmpty {
                        var actresses = merged.actresses.filter {
                            $0.trimmingCharacters(
                                in: .whitespacesAndNewlines) != manual
                        }
                        actresses.insert(manual, at: 0)
                        merged.actresses = actresses
                    }
                    entries[index].metadata = merged
                    entries[index].state = .success
                    if isForceUpdate {
                        // 本次为新文件选刮削且刮成功，刮削
                        // 封面 supersede 旧帧/115 主封面
                        // 偏好；手动归类/主演/文件夹/进度
                        // 不动。纯重复目标不会走到这里。
                        entries[index]
                            .preferredPan115CoverFileID = nil
                        entries[index].frameCoverFileID = nil
                        entries[index].duplicateGroupKey = nil
                    }
                }
                scrapeSucceeded += 1
                // 双/多女主：排队弹窗选主演员（跳过用第一位）。
                enqueueLeadChoiceIfNeeded(code: code)
                if let coverURL = metadata.coverURL, !coverURL.isEmpty {
                    await CoverCache.shared.download(
                        urlString: coverURL, code: code,
                        referer: metadata.coverReferer,
                        force: isForceUpdate)
                }
                if let thumbURL = metadata.thumbURL, !thumbURL.isEmpty {
                    await CoverCache.shared.download(
                        urlString: thumbURL,
                        code: CoverCache.thumbCacheKey(for: code),
                        referer: metadata.coverReferer,
                        force: isForceUpdate)
                }
            } catch is CancellationError {
                saveCache()
                return
            } catch {
                scrapeFailed += 1
                // 含新文件目标刮削失败且已有真实元数据：
                // 原样保留元数据/手动归类，不被文件名
                // 兜底覆盖。无旧真实信息时才落文件名
                // 兜底进未归类，等用户手动处理。
                let hasRealMetadata = entries.first(
                    where: { $0.matchesIdentity(code) })
                    .flatMap { $0.metadata }
                    .map { !$0.isFilenameFallback } ?? false
                if !(isForceUpdate && hasRealMetadata) {
                    await applyFilenameFallback(code: code)
                }
            }
            done += 1
            // 每 5 部落盘一次：此前每部都全量编码整个媒体库写盘，
            // 刮削期间磁盘/CPU 持续被占、全局按键发涩。
            if done % 5 == 0 { saveCache() }
            // 限速：串行 + 间隔，降低触发 JavDB 风控的概率。
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }

        saveCache()
        let scrapeNote: String
        if completionSummary != nil {
            scrapeNote = "新文件刮削成功 \(scrapeSucceeded) 部"
                + (scrapeFailed > 0
                    ? "，失败/无匹配 \(scrapeFailed) 部"
                        + "（有旧信息的已保留，"
                        + "其余已进未归类）"
                    : "")
                + (fallbackUpdatedCount > 0
                    ? "，新条目无可刮番号/同名合并，"
                        + "已按文件名入库 "
                        + "\(fallbackUpdatedCount) 部"
                    : "")
        } else {
            let failed = failedEntries.count
            scrapeNote = failed == 0
                ? "刮削完成（未刮到的已按文件名入库）"
                : "刮削完成，\(failed) 部未达标，可点媒体库右上角失败入口重试"
        }
        progressText = completionSummary.map {
            $0 + "。" + scrapeNote
        } ?? (scrapeNote + "，共 \(entries.count) 部影片")
        // 手动刮削主流程已完成：顺带同步女优大头照（只补头像，
        // 失败静默），同步结束恢复上面的完成文案。
        await syncLeadActressAvatars()
    }

    // MARK: - 文件名兜底（刮削不到时）

    /// 文件名标题：去掉扩展名，其余原样。
    static func filenameTitle(for file: VideoFile) -> String {
        let base = (file.name as NSString).deletingPathExtension
        return base.isEmpty ? file.name : base
    }

    /// 组装文件名兜底元数据：标题=首个视频文件名（去扩展名），
    /// 封面优先已有元数据封面，其次 115 生成图；无 115 封面时
    /// coverURL 为 nil，显示层走占位图。
    private func filenameFallbackMetadata(for entry: LibraryEntry) -> MovieMetadata {
        let title = entry.files.first.map { Self.filenameTitle(for: $0) }
            ?? entry.code
        let existingCover = entry.metadata.flatMap { metadata -> String? in
            if let cover = metadata.coverURL, !cover.isEmpty { return cover }
            if let thumb = metadata.thumbURL, !thumb.isEmpty { return thumb }
            return nil
        }
        let panThumb = entry.files.compactMap { $0.thumbURL }
            .first { !$0.isEmpty }
        return MovieMetadata(
            code: entry.code,
            title: title,
            coverURL: existingCover ?? panThumb,
            thumbURL: nil,
            actresses: [],
            releaseDate: nil,
            duration: nil,
            maker: nil,
            series: nil,
            tags: [],
            rating: nil,
            detailURL: nil,
            scrapedAt: Date(),
            source: MovieMetadata.filenameFallbackSource,
            coverReferer: nil,
            leadActressAvatarURL: nil,
            // 标记已校验，避免大头照同步反复对兜底条目取头像；
            // 重刮走 scrapePending/手动匹配，不受此标记影响。
            actressInfoVersion: 1)
    }

    /// 把条目落为文件名兜底并进媒体库；有 115 生成封面时下载
    /// 落盘到该条目自己的封面缓存键（身份键，同番号
    /// 分开的条目互不覆盖），离线可看。手动匹配不覆盖。
    /// - Parameter code: 条目身份键（entryID 或旧番号）。
    private func applyFilenameFallback(code: String) async {
        guard let index = entries.firstIndex(where: { $0.matchesIdentity(code) }),
              !entries[index].manuallyMatched else { return }
        let metadata = filenameFallbackMetadata(for: entries[index])
        entries[index].metadata = metadata
        entries[index].state = .success
        if let coverURL = metadata.coverURL, !coverURL.isEmpty,
           !CoverCache.shared.hasCachedFile(for: code) {
            await CoverCache.shared.download(
                urlString: coverURL, code: code,
                referer: "https://115.com/")
        }
    }

    /// 旧缓存迁移：此前刮削失败被挡在失败列表的条目、以及未识别
    /// 番号文件，启动时按新规则转文件名兜底进媒体库。待刮削
    /// （pending，未尝试过）与手动匹配条目不动。封面不在此下载，
    /// 显示时 CachedImageView 按 coverURL 下载落盘。
    private func migrateFailedToFilenameFallback() {
        var changed = false
        for index in entries.indices {
            guard !entries[index].manuallyMatched,
                  case .failed = entries[index].state else { continue }
            entries[index].metadata =
                filenameFallbackMetadata(for: entries[index])
            entries[index].state = .success
            changed = true
        }
        for file in unrecognizedFiles {
            // 已在某条目里的不重复；其余一文件一条目，
            // 同名标题已被占用时给独立身份，不合并。
            if entries.contains(where: { entry in
                entry.files.contains {
                    $0.dedupeKey == file.dedupeKey
                }
            }) {
                continue
            }
            let code = Self.filenameTitle(for: file)
            var entry = LibraryEntry(
                code: code, files: [file], metadata: nil,
                state: .pending)
            if entries.contains(where: { $0.code == code }) {
                let safe = file.dedupeKey.map { character in
                    character.isLetter || character.isNumber
                        ? character : "-"
                }
                entry.entryID = "entry-" + String(safe)
            }
            entry.metadata = filenameFallbackMetadata(for: entry)
            entry.state = .success
            entries.append(entry)
            changed = true
        }
        if !unrecognizedFiles.isEmpty {
            unrecognizedFiles = []
            changed = true
        }
        if changed {
            entries.sort { $0.code < $1.code }
            saveCache()
        }
    }

    /// 刮削来源：API 优先（默认，失败回退网页）或仅网页。设置页可切换。
    var scrapeSource: String {
        get { UserDefaults.standard.string(forKey: "scrapeSource") ?? "apiFirst" }
        set { UserDefaults.standard.set(newValue, forKey: "scrapeSource") }
    }

    /// 单部刮削，多数据源兜底链（设置页可开关各兜底源，默认全开）：
    /// JavDB API → JavDB 网页 → JavBus → JAV321 → R18.dev → FANZA/DMM
    /// → MGStage → Prestige → MissAV → JavMenu → JavGuru → AVBase
    /// → Tokyo-Hot/一本道/加勒比/HEYZO（仅对应无码编号）→ FC2 官方。
    /// 任一源成功且番号严格一致、封面可下载才采用；全部失败时汇总
    /// 各源原因记录到失败列表，方便定位（无结果/被墙/需登录/网络）。
    /// 刮削成功后元数据与封面全部落本地持久目录，之后进影片库
    /// 不再联网、不需要 VPN（见缓存一节）。
    /// - Parameter forceCoverDownload: 手动改番号重刮时为 true，
    ///   封面绕过本地缓存强制重下，避免旧错封面缓存冒充校验通过。
    /// - Parameter downloadCovers: false 时只取元数据、不下
    ///   封面（核对刮削用：一致不重下封面，不一致才强制更新）。
    /// - Parameter javDBOnly: true 时只走 JavDB 一条源
    ///   （API 优先模式只走 API、仅网页模式只走网页），
    ///   不连环试兜底源，核对刮削降频防封控用。
    func scrapeOne(code: String,
                   forceCoverDownload: Bool = false,
                   downloadCovers: Bool = true,
                   javDBOnly: Bool = false,
                   cacheCode: String? = nil) async throws -> MovieMetadata {
        // 封面缓存按条目身份存，同番号分开的条目互不
        // 覆盖；刮削查询仍按真番号 code。
        let coverCacheCode = cacheCode ?? code
        var reasons: [String] = []

        // 候选源按顺序尝试；封面下载校验不过也算该源失败，继续下一源，
        // 保证进影片库的条目封面一定能显示（达标展示规则不变）。
        func attempt(_ name: String,
                     _ fetch: () async throws -> MovieMetadata) async throws -> MovieMetadata? {
            do {
                var metadata = try await fetch()
                guard CodeExtractor.normalizeKey(metadata.code)
                        == CodeExtractor.normalizeKey(code) else {
                    reasons.append("\(name)：番号不一致")
                    return nil
                }
                let coverCandidates = [metadata.coverURL, metadata.thumbURL]
                    .compactMap { $0 }.filter { !$0.isEmpty }
                guard !coverCandidates.isEmpty else {
                    reasons.append("\(name)：无封面")
                    return nil
                }
                var coverOK = !downloadCovers
                // 发售封面存番号键、竖版海报图存番号-thumb 键，
                // 海报墙用竖版图填满格子，详情页完整显示发售封面。
                if downloadCovers,
                   let coverURL = metadata.coverURL, !coverURL.isEmpty,
                   await CoverCache.shared.download(
                       urlString: coverURL, code: coverCacheCode,
                       referer: metadata.coverReferer,
                       force: forceCoverDownload) != nil {
                    coverOK = true
                }
                if downloadCovers,
                   let thumbURL = metadata.thumbURL, !thumbURL.isEmpty,
                   await CoverCache.shared.download(
                       urlString: thumbURL,
                       code: CoverCache.thumbCacheKey(
                           for: coverCacheCode),
                       referer: metadata.coverReferer,
                       force: forceCoverDownload) != nil {
                    coverOK = true
                }
                guard coverOK else {
                    reasons.append("\(name)：封面下载失败")
                    return nil
                }
                // 主演女优头像一并落本地缓存，女优页离线也能显示。
                if downloadCovers,
                   let lead = metadata.leadActress,
                   let avatarURL = metadata.leadActressAvatarURL,
                   !avatarURL.isEmpty {
                    await CoverCache.shared.download(
                        urlString: avatarURL,
                        code: CoverCache.avatarCacheKey(for: lead))
                }
                if metadata.source == nil { metadata.source = name }
                // JavDB API 已按性别过滤并带主演头像，标记演员信息
                // 已校验；网页/兜底源不标记，下次手动刮削时只
                // 同步女优大头照（见 syncLeadActressAvatars）。
                if name == "JavDB API" { metadata.actressInfoVersion = 1 }
                return metadata
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                reasons.append("\(name)：\(error.localizedDescription)")
                return nil
            }
        }

        if scrapeSource != "webOnly",
           let metadata = try await attempt("JavDB API", {
               try await JavDBAPIClient.shared.scrape(code: code)
           }) {
            return metadata
        }
        // 核对刮削只走一条 JavDB 源：API 模式失败即停，
        // 不再连环请求网页与兜底源，避免触发封控。
        if javDBOnly, scrapeSource != "webOnly" {
            throw NSError(domain: "AV115Scrape", code: 0, userInfo: [
                NSLocalizedDescriptionKey:
                    "JavDB 核对失败：" + reasons.joined(separator: "；")
            ])
        }
        if let metadata = try await attempt("JavDB 网页", {
            try await JavDBScraper().scrape(code: code)
        }) {
            return metadata
        }
        if javDBOnly {
            throw NSError(domain: "AV115Scrape", code: 0, userInfo: [
                NSLocalizedDescriptionKey:
                    "JavDB 核对失败：" + reasons.joined(separator: "；")
            ])
        }
        for source in FallbackSource.allCases
        where source.isEnabled && source.applies(to: code) {
            // 源间小间隔，降低触发反爬的概率。
            try? await Task.sleep(nanoseconds: 400_000_000)
            if Task.isCancelled { throw CancellationError() }
            if let metadata = try await attempt(source.displayName, {
                try await source.scrape(code: code)
            }) {
                return metadata
            }
        }

        throw NSError(domain: "AV115Scrape", code: 0, userInfo: [
            NSLocalizedDescriptionKey:
                "全部数据源失败：" + reasons.joined(separator: "；")
        ])
    }

    // MARK: - 女优大头照同步（仅手动刮削时）

    /// 女优大头照同步：只在用户手动刮削（导入后刮削 / 重试刮削 /
    /// 手动改番号重刮）的主流程完成后顺带跑，启动、进女优页、
    /// JavDB 登录都不触发（旧 autoRefreshActressInfoIfNeeded 已移除）。
    /// 同步范围只限大头照：已有 leadActressAvatarURL 的只补下头像图片；
    /// URL 缺失且未校验（actressInfoVersion != 1）的非手动条目，
    /// 才用 JavDB API 按番号取一次结果、只读主演头像 URL 回填
    /// 该字段并标记已校验，标题/封面/标签/评分/演员名单一律不动。
    /// 手动匹配条目不改元数据，头像图片缺失时只补下图片。
    /// 批量收集后 entries 只赋值一次、saveCache 只落盘一次；
    /// 失败静默跳过，下次手动刮削再试，不弹窗、不阻塞刮削主流程。
    /// - Parameter onlyCodes: 非 nil 时只同步这些番号（单部手动重刮用）。
    private func syncLeadActressAvatars(onlyCodes: Set<String>? = nil) async {
        guard !isRefreshingActressInfo else { return }

        struct AvatarUpdate {
            var lead: String
            var avatarURL: String?
            var markVersion: Bool
        }
        var updates: [String: AvatarUpdate] = [:]
        func queueUpdate(code: String, lead: String,
                         avatarURL: String? = nil, markVersion: Bool) {
            var update = updates[code]
                ?? AvatarUpdate(lead: lead, avatarURL: nil, markVersion: false)
            if let avatarURL { update.avatarURL = avatarURL }
            update.markVersion = update.markVersion || markVersion
            updates[code] = update
        }

        // 收集待办：补下图片（按女优名去重）与待取头像 URL 的候选。
        var downloads: [(name: String, url: String)] = []
        var downloadNames: Set<String> = []
        // 女优名 -> 关联番号（下载成功后标记已校验；手动条目不标记）。
        var codesByLead: [String: [String]] = [:]
        var apiCandidates: [(code: String, lead: String)] = []
        for entry in entries {
            if let onlyCodes, !onlyCodes.contains(entry.id) { continue }
            guard let metadata = entry.metadata,
                  !metadata.isFilenameFallback,
                  let lead = metadata.leadActress, !lead.isEmpty
            else { continue }
            let avatarURL = metadata.leadActressAvatarURL ?? ""
            if !avatarURL.isEmpty {
                if CoverCache.shared.hasCachedFile(
                    for: CoverCache.avatarCacheKey(for: lead)) {
                    // 头像已齐：只补已校验标记，避免以后重复判定。
                    if !entry.manuallyMatched,
                       metadata.actressInfoVersion != 1 {
                        queueUpdate(code: entry.id, lead: lead,
                                    markVersion: true)
                    }
                } else {
                    if downloadNames.insert(lead).inserted {
                        downloads.append((lead, avatarURL))
                    }
                    if !entry.manuallyMatched {
                        codesByLead[lead, default: []].append(entry.id)
                    }
                }
            } else if !entry.manuallyMatched,
                      metadata.actressInfoVersion != 1 {
                apiCandidates.append((entry.id, lead))
            }
        }
        guard !downloads.isEmpty || !apiCandidates.isEmpty
                || !updates.isEmpty else { return }

        isRefreshingActressInfo = true
        let previousProgress = progressText
        if !downloads.isEmpty || !apiCandidates.isEmpty {
            progressText = "正在同步女优大头照…"
        }
        defer {
            isRefreshingActressInfo = false
            progressText = previousProgress
        }

        // URL 缺失：按女优名分组，每位女优只发一次请求（取其任一
        // 番号），头像 URL 回填到该女优的全部候选条目。未登录
        // JavDB 时静默跳过这一段，已有 URL 的补图照常进行。
        if !apiCandidates.isEmpty,
           await JavDBAPIClient.shared.isLoggedIn {
            var codesByCandidateLead: [String: [String]] = [:]
            for candidate in apiCandidates {
                codesByCandidateLead[candidate.lead, default: []]
                    .append(candidate.code)
            }
            var firstRequest = true
            var stopAPI = false
            for (lead, codes) in codesByCandidateLead {
                if stopAPI { break }
                if Task.isCancelled { break }
                if !firstRequest {
                    // 限速：串行 + 间隔，降低触发 JavDB 风控的概率。
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    if Task.isCancelled { break }
                }
                firstRequest = false
                do {
                    // 只读头像字段，其余元数据全部丢弃、不覆盖。
                    let scrapeCode = entries.first(
                        where: { $0.matchesIdentity(codes[0]) }
                    )?.code ?? codes[0]
                    let fresh = try await JavDBAPIClient.shared
                        .scrape(code: scrapeCode)
                    if fresh.leadActress == lead,
                       let avatarURL = fresh.leadActressAvatarURL,
                       !avatarURL.isEmpty {
                        for code in codes {
                            queueUpdate(code: code, lead: lead,
                                        avatarURL: avatarURL,
                                        markVersion: true)
                        }
                        if !CoverCache.shared.hasCachedFile(
                            for: CoverCache.avatarCacheKey(for: lead)),
                           downloadNames.insert(lead).inserted {
                            downloads.append((lead, avatarURL))
                        }
                    } else {
                        // 无头像或主演不一致：标记已校验，避免每次
                        // 手动刮削都重复发请求；原有数据不动。
                        for code in codes {
                            queueUpdate(code: code, lead: lead,
                                        markVersion: true)
                        }
                    }
                } catch let error as JavDBAPIError {
                    switch error {
                    case .notFound, .mismatch:
                        for code in codes {
                            queueUpdate(code: code, lead: lead,
                                        markVersion: true)
                        }
                    case .loginRequired, .blocked, .network,
                         .signatureRejected, .server:
                        // 未登录/被墙/无网络：静默中止取 URL，
                        // 剩余下次手动刮削再试。
                        stopAPI = true
                    }
                } catch {
                    break
                }
            }
        }

        // 补下头像图片（已有 URL 的与刚取到 URL 的一并处理）。
        var downloadedAny = false
        for download in downloads {
            if Task.isCancelled { break }
            guard !CoverCache.shared.hasCachedFile(
                for: CoverCache.avatarCacheKey(for: download.name))
            else { continue }
            if await CoverCache.shared.download(
                urlString: download.url,
                code: CoverCache.avatarCacheKey(for: download.name)) != nil {
                downloadedAny = true
                for code in codesByLead[download.name] ?? [] {
                    queueUpdate(code: code, lead: download.name,
                                markVersion: true)
                }
            }
        }

        // 统一落地：entries 只赋值一次、只落盘一次。落地前复核
        // 条目仍是非手动且主演未变，防止同步期间数据被改动后错填。
        if !updates.isEmpty {
            var updated = entries
            var changed = false
            for (code, update) in updates {
                guard let index = updated.firstIndex(
                    where: { $0.matchesIdentity(code) }),
                      !updated[index].manuallyMatched,
                      var metadata = updated[index].metadata,
                      metadata.leadActress == update.lead
                else { continue }
                if let avatarURL = update.avatarURL,
                   metadata.leadActressAvatarURL != avatarURL {
                    metadata.leadActressAvatarURL = avatarURL
                    changed = true
                }
                if update.markVersion,
                   metadata.actressInfoVersion != 1 {
                    metadata.actressInfoVersion = 1
                    changed = true
                }
                updated[index].metadata = metadata
            }
            if changed {
                entries = updated
                saveCache()
            }
        }
        if downloadedAny {
            // 头像文件已落盘，通知女优页/详情刷新一次显示。
            objectWillChange.send()
        }
    }

    // MARK: - 手动修改匹配

    /// 用户输入的番号规范化：能提取的统一成 ABC-123 形式，
    /// 提取不到的原样大写去空格（自定义番号也允许手动确认）。
    static func formattedManualCode(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let extracted = CodeExtractor.extract(from: trimmed) {
            return extracted
        }
        return trimmed.uppercased()
            .replacingOccurrences(of: " ", with: "")
    }

    private func manualError(_ message: String) -> NSError {
        NSError(domain: "AV115ManualMatch", code: 0,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func ensureNotBusyForManualMatch() throws {
        guard !isScanning, !isScraping else {
            throw manualError("正在扫描/刮削，请等它结束或取消后再修改匹配")
        }
    }

    /// 改番号重新刮削（详情页/失败页条目）：走现有兜底链，
    /// 严格匹配新番号，成功后标记手动匹配。失败不改动原条目。
    /// 返回最终番号（与已有条目同番号时合并，返回已有条目番号）。
    @discardableResult
    func rematchEntry(code: String, newCode rawCode: String) async throws -> String {
        try ensureNotBusyForManualMatch()
        let newCode = Self.formattedManualCode(rawCode)
        guard !newCode.isEmpty else { throw manualError("番号不能为空") }
        guard entries.contains(where: { $0.matchesIdentity(code) }) else {
            throw manualError("条目不存在，请重新扫描")
        }
        isScraping = true
        progressText = "正在按 \(newCode) 重新刮削…"
        defer { isScraping = false }
        let metadata = try await scrapeOne(code: newCode, forceCoverDownload: true)
        let finalCode = finalizeManualMatch(
            sourceCode: code, unrecognizedFile: nil,
            newCode: newCode, metadata: metadata, reuseOldCover: false)
        await syncLeadActressAvatars(onlyCodes: [finalCode])
        progressText = "已手动匹配为 \(entries.first(where: { $0.matchesIdentity(finalCode) })?.code ?? finalCode)"
        return finalCode
    }

    /// 未识别文件手动填番号刮削：成功后成为手动匹配条目进影片库。
    @discardableResult
    func matchUnrecognizedFile(_ file: VideoFile,
                               newCode rawCode: String) async throws -> String {
        try ensureNotBusyForManualMatch()
        let newCode = Self.formattedManualCode(rawCode)
        guard !newCode.isEmpty else { throw manualError("番号不能为空") }
        isScraping = true
        progressText = "正在按 \(newCode) 刮削…"
        defer { isScraping = false }
        let metadata = try await scrapeOne(code: newCode, forceCoverDownload: true)
        let finalCode = finalizeManualMatch(
            sourceCode: nil, unrecognizedFile: file,
            newCode: newCode, metadata: metadata, reuseOldCover: false)
        await syncLeadActressAvatars(onlyCodes: [finalCode])
        progressText = "已手动匹配为 \(entries.first(where: { $0.matchesIdentity(finalCode) })?.code ?? finalCode)"
        return finalCode
    }

    /// 手动编辑保存（条目）：标题/女优/封面 URL 由用户填写确认。
    /// 封面 URL 非空时强制下载校验，下载失败不保存；为空则沿用原封面。
    @discardableResult
    func saveManualEntry(code: String, newCode rawCode: String, title: String,
                         actresses: [String],
                         coverURLString: String) async throws -> String {
        try ensureNotBusyForManualMatch()
        guard let entry = entries.first(where: { $0.matchesIdentity(code) }) else {
            throw manualError("条目不存在，请重新扫描")
        }
        let metadata = try await buildManualMetadata(
            rawCode: rawCode, title: title, actresses: actresses,
            coverURLString: coverURLString, existing: entry.metadata)
        let finalCode = finalizeManualMatch(
            sourceCode: code, unrecognizedFile: nil,
            newCode: metadata.code, metadata: metadata,
            reuseOldCover: coverURLString.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty)
        applyManualLeadFromEdit(code: finalCode, actresses: actresses)
        progressText = "已保存手动匹配 \(entries.first(where: { $0.matchesIdentity(finalCode) })?.code ?? finalCode)"
        return finalCode
    }

    /// 手动匹配页填写的第一位女优即手动主演：
    /// 同步/核对刮削不覆盖；清空则解除手动主演。
    private func applyManualLeadFromEdit(code: String,
                                         actresses: [String]) {
        let lead = actresses.first?.trimmingCharacters(
            in: .whitespacesAndNewlines) ?? ""
        if lead.isEmpty {
            if let index = entries.firstIndex(
                    where: { $0.matchesIdentity(code) }) {
                entries[index].manualLeadActress = nil
                entries[index].manualLeadActressUpdatedAt = nil
                entries[index].leadActressConfirmed = nil
                saveCache()
            }
        } else {
            setLeadActress(code: code, name: lead)
            saveCache()
        }
    }

    /// 手动编辑保存（未识别文件）：无原元数据，封面 URL 为空则
    /// 条目先留在失败页，补上封面后才进影片库。
    @discardableResult
    func saveManualUnrecognizedFile(_ file: VideoFile, newCode rawCode: String,
                                    title: String, actresses: [String],
                                    coverURLString: String) async throws -> String {
        try ensureNotBusyForManualMatch()
        let metadata = try await buildManualMetadata(
            rawCode: rawCode, title: title, actresses: actresses,
            coverURLString: coverURLString, existing: nil)
        let finalCode = finalizeManualMatch(
            sourceCode: nil, unrecognizedFile: file,
            newCode: metadata.code, metadata: metadata, reuseOldCover: false)
        progressText = "已保存手动匹配 \(entries.first(where: { $0.matchesIdentity(finalCode) })?.code ?? finalCode)"
        return finalCode
    }

    /// 组装手动元数据：保留原有发行日期/片商等字段，只覆盖用户改的项；
    /// 封面 URL 非空时先强制下载校验（按新番号缓存），失败抛错不保存。
    private func buildManualMetadata(rawCode: String, title: String,
                                     actresses: [String], coverURLString: String,
                                     existing: MovieMetadata?) async throws -> MovieMetadata {
        let newCode = Self.formattedManualCode(rawCode)
        guard !newCode.isEmpty else { throw manualError("番号不能为空") }
        let cover = coverURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        var metadata = existing ?? MovieMetadata(
            code: newCode, title: newCode, coverURL: nil, actresses: [],
            releaseDate: nil, duration: nil, maker: nil, series: nil,
            tags: [], rating: nil, detailURL: nil, scrapedAt: Date())
        metadata.code = newCode
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        metadata.title = trimmedTitle.isEmpty ? newCode : trimmedTitle
        metadata.actresses = actresses
        if !cover.isEmpty {
            guard CoverCache.normalizedURL(cover) != nil,
                  await CoverCache.shared.download(
                      urlString: cover, code: newCode, force: true) != nil else {
                throw manualError("封面下载失败，请检查图片 URL 和 VPN 后重试")
            }
            metadata.coverURL = cover
            // 手动封面即发售封面，海报墙不再优先旧竖版图。
            metadata.thumbURL = nil
            CoverCache.shared.remove(code: CoverCache.thumbCacheKey(for: newCode))
            metadata.coverReferer = nil
        }
        metadata.source = "手动匹配"
        metadata.scrapedAt = Date()
        return metadata
    }

    /// 落地手动匹配：更新/新建条目并标记手动；新番号与已有条目
    /// 同番号（归一化相等）时合并文件到已有条目；同步迁移封面缓存
    /// 与播放进度；有封面才算达标进影片库，无封面留在失败页。
    private func finalizeManualMatch(sourceCode: String?,
                                     unrecognizedFile: VideoFile?,
                                     newCode: String,
                                     metadata: MovieMetadata,
                                     reuseOldCover: Bool) -> String {
        var metadata = metadata
        let sourceEntry = sourceCode.flatMap { code in
            entries.first(where: { $0.matchesIdentity(code) })
        }
        let files = sourceEntry?.files
            ?? unrecognizedFile.map { [$0] } ?? []
        // 用户选定的 115 主封面偏好跟随条目保留，改番号/合并
        // 不丢失（文件 id 不变，偏好仍指向同一文件）。
        let panCoverFileID = sourceEntry?.preferredPan115CoverFileID
        let hasPanCover = panCoverFileID != nil && files.contains {
            $0.id == panCoverFileID && !($0.thumbURL ?? "").isEmpty
        }
        // 视频帧主封面偏好同样跟随条目保留（帧图在本地缓存，
        // 改番号时下方迁移缓存文件）。
        let frameCoverFileID = sourceEntry?.frameCoverFileID
        let hasFrameCover = frameCoverFileID != nil && files.contains {
            $0.id == frameCoverFileID
        }
        let hasCover = !(metadata.coverURL ?? "").isEmpty
            || !(metadata.thumbURL ?? "").isEmpty || hasPanCover
            || hasFrameCover
        let state: ScrapeState = hasCover
            ? .success
            : .failed("手动匹配已保存，但缺少封面，未进入影片库。"
                      + "可在「修改匹配」里填写封面图片 URL。")

        // 返回值是最终条目身份键（详情页据此定位；
        // 同番号分开的条目不会定位到兄弟条目）。
        let finalCode: String
        if let existingIndex = entries.firstIndex(where: {
            $0.id != sourceCode
                && CodeExtractor.normalizeKey($0.code)
                    == CodeExtractor.normalizeKey(newCode)
        }) {
            // 与已有条目同番号：文件合并过去，元数据以本次手动结果为准。
            finalCode = entries[existingIndex].id
            metadata.code = entries[existingIndex].code
            let existingIDs = Set(entries[existingIndex].files.map { $0.id })
            entries[existingIndex].files += files.filter {
                !existingIDs.contains($0.id)
            }
            entries[existingIndex].metadata = metadata
            entries[existingIndex].state = state
            entries[existingIndex].isManuallyMatched = true
            if let panCoverFileID {
                entries[existingIndex].preferredPan115CoverFileID =
                    panCoverFileID
            }
            if let frameCoverFileID {
                entries[existingIndex].frameCoverFileID =
                    frameCoverFileID
            }
            // 未归类文件夹标记跟随合并保留（已有条目已归类
            // 时以已有为准）。
            if entries[existingIndex].uncategorizedFolderID == nil {
                entries[existingIndex].uncategorizedFolderID =
                    sourceEntry?.uncategorizedFolderID
            }
            // 手动归类跟随合并保留：已有条目没归类而来源
            // 条目归过类时带过来，并移出未归类文件夹。
            if entries[existingIndex].manualCategoryActress == nil,
               let category = sourceEntry?.manualCategoryActress {
                entries[existingIndex].manualCategoryActress =
                    category
                entries[existingIndex].manualCategoryUpdatedAt =
                    sourceEntry?.manualCategoryUpdatedAt
                entries[existingIndex].uncategorizedFolderID = nil
            }
            if let sourceCode {
                entries.removeAll { $0.matchesIdentity(sourceCode) }
            }
        } else if let sourceCode,
                  let index = entries.firstIndex(where: {
                      $0.matchesIdentity(sourceCode)
                  }) {
            finalCode = entries[index].id
            entries[index].code = newCode
            entries[index].metadata = metadata
            entries[index].state = state
            entries[index].isManuallyMatched = true
        } else {
            finalCode = newCode
            entries.append(LibraryEntry(
                code: newCode, files: files, metadata: metadata,
                state: state, isManuallyMatched: true))
        }
        if let unrecognizedFile {
            unrecognizedFiles.removeAll { $0.id == unrecognizedFile.id }
        }
        entries.sort { $0.code < $1.code }

        // 封面缓存迁移：刮削/手动下载的封面按 newCode 缓存，
        // 合并到已有条目时迁到 finalCode；沿用原封面时从旧番号迁。
        if newCode != finalCode,
           CoverCache.shared.cachedData(for: newCode) != nil {
            CoverCache.shared.move(from: newCode, to: finalCode, replace: true)
            CoverCache.shared.move(
                from: CoverCache.thumbCacheKey(for: newCode),
                to: CoverCache.thumbCacheKey(for: finalCode), replace: true)
        } else if reuseOldCover, let sourceCode, sourceCode != finalCode,
                  CoverCache.shared.cachedData(for: finalCode) == nil {
            CoverCache.shared.move(from: sourceCode, to: finalCode)
            CoverCache.shared.move(
                from: CoverCache.thumbCacheKey(for: sourceCode),
                to: CoverCache.thumbCacheKey(for: finalCode))
        }
        if let sourceCode, sourceCode != finalCode {
            // 115/视频帧主封面缓存跟随番号迁移，再清理旧番号缓存。
            CoverCache.shared.move(
                from: CoverCache.pan115CacheKey(for: sourceCode),
                to: CoverCache.pan115CacheKey(for: finalCode),
                replace: true)
            CoverCache.shared.move(
                from: CoverCache.frameCacheKey(for: sourceCode),
                to: CoverCache.frameCacheKey(for: finalCode),
                replace: true)
            CoverCache.shared.remove(code: sourceCode)
            CoverCache.shared.remove(
                code: CoverCache.thumbCacheKey(for: sourceCode))
            CoverCache.shared.remove(
                code: CoverCache.pan115CacheKey(for: sourceCode))
            CoverCache.shared.remove(
                code: CoverCache.frameCacheKey(for: sourceCode))
            // 播放进度跟随番号迁移，已有进度不覆盖。
            if let progress = playbackProgressByCode.removeValue(forKey: sourceCode),
               playbackProgressByCode[finalCode] == nil {
                var moved = progress
                moved.code = finalCode
                playbackProgressByCode[finalCode] = moved
            }
        }
        saveCache()
        return finalCode
    }

    // MARK: - 缓存（离线持久化）

    /// 持久目录：Application Support/AV115。系统不会像 Caches 那样
    /// 在存储紧张时清理它，刮削一次后断网/不开 VPN 也能完整看库。
    /// 旧版本存在 Documents 的缓存首次访问时自动迁移过来。
    nonisolated static var persistentDirectory: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = support.appendingPathComponent("AV115", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var cacheFileURL: URL {
        Self.persistentDirectory.appendingPathComponent("library-cache.json")
    }

    private var cacheBackupURL: URL {
        Self.persistentDirectory.appendingPathComponent("library-cache.backup.json")
    }

    /// 存盘串行队列：编码与写文件全部离开主线程。此前 saveCache
    /// 在主线程全量 JSON 编码整个媒体库、再读回旧文件全量解码
    /// 校验、写两份文件；播放时每 5 秒记进度就触发一次，库越
    /// 大卡顿越明显（「运行一会就卡」的主因之一）。
    private let saveQueue = DispatchQueue(
        label: "AV115.library-cache-save", qos: .utility)
    /// 待写快照与在途标记（仅主线程访问）：连续 saveCache 只
    /// 保留最新一份快照合并写入，不排队写过期数据。
    private var pendingCacheSnapshot: LibraryCache?
    private var cacheSaveInFlight = false

    func saveCache() {
        pendingCacheSnapshot = LibraryCache(
            entries: entries,
            unrecognizedFiles: unrecognizedFiles,
            lastScanRootName: lastScanRootName,
            lastScanDate: lastScanDate,
            playbackProgress: playbackProgressByCode,
            importedFolders: importedFolders,
            uncategorizedFolders: uncategorizedFolders,
            unmatchedSubtitles: unmatchedSubtitles,
            actressProfiles: actressProfiles
        )
        drainPendingCacheSave()
    }

    private func drainPendingCacheSave() {
        guard !cacheSaveInFlight,
              let cache = pendingCacheSnapshot else { return }
        pendingCacheSnapshot = nil
        cacheSaveInFlight = true
        let mainURL = cacheFileURL
        let backupURL = cacheBackupURL
        saveQueue.async { [weak self] in
            if let data = try? JSONEncoder().encode(cache) {
                // 覆盖前把上一份缓存留作备份（文件级拷贝，不再
                // 全量解码校验），主文件损坏时可回退，避免一次
                // 异常写入丢掉全部刮削结果、被迫开 VPN 重刮。
                let fm = FileManager.default
                // 备份最多每分钟拷一次：此前每次存盘都整文件
                // 拷贝一份缓存 JSON，频繁存盘时纯属磁盘浪费。
                let backupAge = (try? fm.attributesOfItem(
                    atPath: backupURL.path))?[.modificationDate]
                    as? Date
                if fm.fileExists(atPath: mainURL.path),
                   backupAge == nil
                    || Date().timeIntervalSince(backupAge!) > 60 {
                    try? fm.removeItem(at: backupURL)
                    try? fm.copyItem(at: mainURL, to: backupURL)
                }
                try? data.write(to: mainURL, options: .atomic)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cacheSaveInFlight = false
                // 写入期间又有新快照：只补写最新一份。
                self.drainPendingCacheSave()
            }
        }
    }

    private func loadCache() {
        migrateLegacyCacheIfNeeded()
        // 只读本地文件，不发起任何网络请求：启动/进影片库离线可用。
        let decoded = [cacheFileURL, cacheBackupURL].lazy.compactMap { url in
            (try? Data(contentsOf: url)).flatMap {
                try? JSONDecoder().decode(LibraryCache.self, from: $0)
            }
        }.first
        guard let cache = decoded else { return }
        entries = cache.entries
        unrecognizedFiles = cache.unrecognizedFiles
        lastScanRootName = cache.lastScanRootName
        lastScanDate = cache.lastScanDate
        playbackProgressByCode = cache.playbackProgress ?? [:]
        importedFolders = cache.importedFolders ?? []
        uncategorizedFolders = cache.uncategorizedFolders ?? []
        unmatchedSubtitles = cache.unmatchedSubtitles ?? []
        actressProfiles = cache.actressProfiles ?? [:]
        migrateFailedToFilenameFallback()
    }


    /// 旧版本缓存（Documents/library-cache.json）迁移到持久目录。
    private func migrateLegacyCacheIfNeeded() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: cacheFileURL.path) else { return }
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let legacy = documents.appendingPathComponent("library-cache.json")
        if fm.fileExists(atPath: legacy.path) {
            try? fm.moveItem(at: legacy, to: cacheFileURL)
        }
    }

    func clearCache() {
        entries = []
        unrecognizedFiles = []
        lastScanRootName = nil
        lastScanDate = nil
        playbackProgressByCode = [:]
        importedFolders = []
        uncategorizedFolders = []
        unmatchedSubtitles = []
        actressProfiles = [:]
        importSelection = [:]
        // 丢弃待写快照，删除排在存盘队列尾部执行，保证在途
        // 写入不会在清空后把旧缓存写回来。
        pendingCacheSnapshot = nil
        let mainURL = cacheFileURL
        let backupURL = cacheBackupURL
        saveQueue.async {
            try? FileManager.default.removeItem(at: mainURL)
            try? FileManager.default.removeItem(at: backupURL)
        }
        CoverCache.shared.clear()
        CoverCache.shared.clearCustomAvatars()
        CoverImageLoader.clearMemoryCache()
    }

    // MARK: - 缓存管理（设置页）

    /// 封面缓存占用（字节）与文件数。
    var coverCacheUsage: (bytes: Int64, count: Int) {
        CoverCache.shared.usage()
    }

    /// 播放缓存：继续观看/续播记录条数。
    var playbackCacheCount: Int { playbackProgressByCode.count }

    /// 只清封面图片文件，元数据保留；封面下次打开按需重下（需开 VPN），
    /// 或到「失败」页重试批量补下。
    func clearCoverCache() {
        CoverCache.shared.clear()
        CoverImageLoader.clearMemoryCache()
        objectWillChange.send()
    }

    /// 只清播放进度/继续观看记录，不影响影片库与封面。
    func clearPlaybackCache() {
        playbackProgressByCode = [:]
        saveCache()
    }
}

/// 封面图片磁盘缓存（Application Support/AV115/Covers/<番号>.jpg）。
/// 持久目录不会被系统清理，刮削成功后离线/不开 VPN 也能显示封面；
/// 旧版本 Documents/Covers 首次访问时自动迁移。用户可在设置页
/// 「缓存管理」手动清理，清理后下次打开按需重下（需开 VPN）。
final class CoverCache {
    static let shared = CoverCache()
    private init() { migrateLegacyCoversIfNeeded() }

    private var directory: URL {
        let dir = LibraryStore.persistentDirectory
            .appendingPathComponent("Covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func migrateLegacyCoversIfNeeded() {
        let fm = FileManager.default
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let legacy = documents.appendingPathComponent("Covers", isDirectory: true)
        guard fm.fileExists(atPath: legacy.path) else { return }
        let dir = directory
        for name in (try? fm.contentsOfDirectory(atPath: legacy.path)) ?? [] {
            let target = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: target.path) {
                try? fm.moveItem(at: legacy.appendingPathComponent(name), to: target)
            }
        }
        try? fm.removeItem(at: legacy)
    }

    /// 封面缓存占用大小（字节）与文件数，设置页「缓存管理」展示用。
    func usage() -> (bytes: Int64, count: Int) {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        var bytes: Int64 = 0
        for name in names {
            let path = directory.appendingPathComponent(name).path
            if let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber {
                bytes += size.int64Value
            }
        }
        return (bytes, names.count)
    }

    func fileURL(for code: String) -> URL {
        let safe = code.replacingOccurrences(of: "/", with: "_")
        return directory.appendingPathComponent("\(safe).jpg")
    }

    /// 竖版海报图的缓存键（与发售封面分开存，互不冒充）。
    static func thumbCacheKey(for code: String) -> String {
        code + "-thumb"
    }

    /// 主演女优头像的缓存键（与封面同目录，清理封面缓存时一并清掉）。
    static func avatarCacheKey(for name: String) -> String {
        "avatar-" + name.replacingOccurrences(of: "/", with: "_")
    }

    /// 用户选定的 115 文件生成主封面的缓存键（与刮削封面分开存）。
    static func pan115CacheKey(for code: String) -> String {
        code + "-115"
    }

    /// 本地截取的视频帧主封面的缓存键（与刮削/115 封面分开
    /// 存；帧图只有本地文件、无远程 URL，清封面缓存后需重新
    /// 手动读取截帧）。
    static func frameCacheKey(for code: String) -> String {
        code + "-frame"
    }

    /// 图片实际像素尺寸（只读文件头属性，不全解码）：
    /// 判断 115 生成封面是否低清小图、提示封面尺寸用。
    static func pixelSize(
        of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(
                source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth]
                as? NSNumber,
              let height = props[kCGImagePropertyPixelHeight]
                as? NSNumber,
              width.intValue > 0, height.intValue > 0
        else { return nil }
        return (width.intValue, height.intValue)
    }

    /// 把本地生成的图片（视频帧 JPEG）校验后落盘到缓存键。
    @discardableResult
    func store(data: Data, code: String) -> Bool {
        guard let decoded = Self.decodeImagePayload(data) else {
            return false
        }
        do {
            try decoded.write(to: fileURL(for: code), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// 只查文件是否存在（不读内容）：主线程批量判定时用，
    /// 避免 cachedData 把每张封面整文件读进内存。
    func hasCachedFile(for code: String) -> Bool {
        if code.hasPrefix("custom-avatar-") {
            return FileManager.default.fileExists(
                atPath: customAvatarFileURL(for: code).path)
        }
        return FileManager.default.fileExists(atPath: fileURL(for: code).path)
    }

    // MARK: 自定义演员头像（独立目录）

    private var customAvatarDirectory: URL {
        let dir = LibraryStore.persistentDirectory
            .appendingPathComponent("CustomAvatars",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    func customAvatarFileURL(for key: String) -> URL {
        let safe = key.replacingOccurrences(of: "/", with: "_")
        return customAvatarDirectory
            .appendingPathComponent("\(safe).jpg")
    }

    @discardableResult
    func storeCustomAvatar(data: Data, key: String) -> Bool {
        guard let decoded = Self.decodeImagePayload(data)
        else { return false }
        do {
            try decoded.write(
                to: customAvatarFileURL(for: key),
                options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// 把备份包解出的自定义头像落进头像目录
    /// （校验是图片才收，覆盖同键旧图）。
    /// 文件缺失/损坏返回 false，调用方跳过该档案。
    @discardableResult
    func restoreCustomAvatarFile(from source: URL,
                                 key: String) -> Bool {
        guard let data = try? Data(contentsOf: source),
              !data.isEmpty else { return false }
        return storeCustomAvatar(data: data, key: key)
    }

    func removeCustomAvatar(key: String) {
        try? FileManager.default.removeItem(
            at: customAvatarFileURL(for: key))
    }

    func clearCustomAvatars() {
        try? FileManager.default.removeItem(
            at: customAvatarDirectory)
    }


    func cachedData(for code: String) -> Data? {
        // 自定义头像存在独立目录（清封面缓存不误删），
        // 按键前缀路由，显示层无感知。
        if code.hasPrefix("custom-avatar-") {
            guard let raw = try? Data(
                contentsOf: customAvatarFileURL(for: code))
            else { return nil }
            return Self.decodeImagePayload(raw)
        }
        guard let raw = try? Data(contentsOf: fileURL(for: code)) else { return nil }
        // 旧版本把 JavDB CDN 的 XOR 包装字节原样落盘，UIImage 解不出，
        // 且缓存命中后永不重下，封面永远是占位图。这里校验并自愈：
        // 包装数据解包后回写，坏数据删除以便重新下载。
        guard let decoded = Self.decodeImagePayload(raw) else {
            try? FileManager.default.removeItem(at: fileURL(for: code))
            return nil
        }
        if decoded.count != raw.count {
            try? decoded.write(to: fileURL(for: code), options: .atomic)
        }
        return decoded
    }

    @discardableResult
    func download(urlString: String, code: String, referer: String? = nil,
                  force: Bool = false) async -> Data? {
        // force：手动改匹配时绕过缓存强制重下并覆盖，校验新封面可用。
        if !force, let cached = cachedData(for: code) { return cached }
        guard let url = Self.normalizedURL(urlString) else { return nil }
        var request = URLRequest(url: url)
        // JavDB 图片 CDN 对默认 CFNetwork UA 不友好，带 App 同款 UA 与 Referer；
        // JavBus 等站封面有防盗链，按来源传 Referer，缺省按图片域名推断。
        request.setValue("Dart/3.14 (dart:io)", forHTTPHeaderField: "User-Agent")
        request.setValue(referer ?? Self.inferredReferer(for: url),
                         forHTTPHeaderField: "Referer")
        request.setValue("image/avif,image/webp,image/png,image/jpeg,*/*",
                         forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let decoded = Self.decodeImagePayload(data) else {
            return nil
        }
        try? decoded.write(to: fileURL(for: code), options: .atomic)
        return decoded
    }

    /// 按封面域名推断防盗链 Referer（缓存被清后视图层重下封面时用）。
    static func inferredReferer(for url: URL) -> String {
        let host = url.host?.lowercased() ?? ""
        if host.contains("115") { return "https://115.com/" }
        if host.contains("javbus") { return "https://www.javbus.com/" }
        if host.contains("dmm.co.jp") { return "https://www.dmm.co.jp/" }
        if host.contains("fourhoi") || host.contains("missav") {
            return "https://missav.com/"
        }
        if host.contains("fc2.com") { return "https://adult.contents.fc2.com/" }
        if host.contains("jav321") { return "https://www.jav321.com/" }
        if host.contains("mgstage") { return "https://www.mgstage.com/" }
        if host.contains("prestige") { return "https://www.prestige-av.com/" }
        if host.contains("javmenu") { return "https://javmenu.com/" }
        if host.contains("jav.guru") { return "https://jav.guru/" }
        if host.contains("avbase") { return "https://www.avbase.net/" }
        if host.contains("tokyo-hot") { return "https://www.tokyo-hot.com/" }
        if host.contains("1pondo") { return "https://www.1pondo.tv/" }
        if host.contains("caribbeancom") { return "https://www.caribbeancom.com/" }
        if host.contains("heyzo") { return "https://www.heyzo.com/" }
        return "https://jdforrepam.com/"
    }

    static func normalizedURL(_ raw: String) -> URL? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("//") { value = "https:" + value }
        else if value.hasPrefix("/") { value = "https://jdforrepam.com" + value }
        return URL(string: value)
    }

    /// JavDB 图片 CDN 响应是 XOR 包装的：首字节为 key，去掉首字节并
    /// 逐字节异或后才是原始图片（javdb-cli internal/media 同款逻辑）。
    /// 明文图片直接返回；两者都不是已知图片魔数则返回 nil，不落盘。
    static func decodeImagePayload(_ raw: Data) -> Data? {
        if isImageData(raw) { return raw }
        guard raw.count >= 2, let key = raw.first else { return nil }
        let decoded = Data(raw.dropFirst().map { $0 ^ key })
        return isImageData(decoded) ? decoded : nil
    }

    static func isImageData(_ data: Data) -> Bool {
        let head = [UInt8](data.prefix(12))
        if head.count >= 3, head[0] == 0xFF, head[1] == 0xD8, head[2] == 0xFF { return true }
        if head.count >= 8, Array(head[0..<8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] { return true }
        if head.count >= 6, Array(head[0..<6]) == [0x47, 0x49, 0x46, 0x38, 0x37, 0x61]
            || Array(head[0..<6]) == [0x47, 0x49, 0x46, 0x38, 0x39, 0x61] { return true }
        if head.count >= 12,
           Array(head[0..<4]) == [0x52, 0x49, 0x46, 0x46],
           Array(head[8..<12]) == [0x57, 0x45, 0x42, 0x50] { return true }
        if head.count >= 12, Array(head[4..<8]) == [0x66, 0x74, 0x79, 0x70] {
            let brand = Array(head[8..<12])
            let brands: [[UInt8]] = [
                [0x61, 0x76, 0x69, 0x66], [0x61, 0x76, 0x69, 0x73],
                [0x68, 0x65, 0x69, 0x63], [0x68, 0x65, 0x69, 0x78],
                [0x6D, 0x69, 0x66, 0x31],
            ]
            if brands.contains(brand) { return true }
        }
        return false
    }

    /// 全部封面文件清单（备份导出用）：缓存键 + 文件 URL
    /// + 大小 + 修改时间。键即文件名去 .jpg。
    func allCoverFiles()
        -> [(key: String, url: URL, size: Int64, modifiedAt: Date?)] {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(
            atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".jpg") }.sorted().map { name in
            let url = directory.appendingPathComponent(name)
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (key: String(name.dropLast(4)), url: url,
                    size: (attrs?[.size] as? NSNumber)?.int64Value ?? 0,
                    modifiedAt: attrs?[.modificationDate] as? Date)
        }
    }

    /// 某缓存键封面的修改时间（备份导入判断新旧用），
    /// 无文件为 nil。
    func coverModifiedAt(for code: String) -> Date? {
        let attrs = try? FileManager.default.attributesOfItem(
            atPath: fileURL(for: code).path)
        return attrs?[.modificationDate] as? Date
    }

    /// 把备份包解出的封面文件落进缓存（校验是图片才收，
    /// 覆盖同键旧图）。成功返回 true。
    @discardableResult
    func restoreCoverFile(from source: URL, code: String) -> Bool {
        guard let head = try? FileHandle(forReadingFrom: source)
                .read(upToCount: 16),
              Self.isImageData(head) else { return false }
        let target = fileURL(for: code)
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.copyItem(at: source, to: target)
            return true
        } catch {
            return false
        }
    }

    func clear() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// 删除某番号的封面缓存（改番号后清理旧封面）。
    func remove(code: String) {
        try? FileManager.default.removeItem(at: fileURL(for: code))
    }

    /// 复制封面缓存到另一条目身份（只用于路线认定
    /// 的自己的封面：同番号刮削封面或来源文件帧图，
    /// 不把封面复制给别的影片）。
    @discardableResult
    func copy(from oldCode: String, to newCode: String) -> Bool {
        guard oldCode != newCode else { return true }
        let fm = FileManager.default
        let source = fileURL(for: oldCode)
        let target = fileURL(for: newCode)
        guard fm.fileExists(atPath: source.path) else {
            return false
        }
        do {
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.copyItem(at: source, to: target)
            return true
        } catch {
            return false
        }
    }

    /// 把封面缓存从旧番号迁到新番号（手动改番号但沿用原封面时）。
    func move(from oldCode: String, to newCode: String, replace: Bool = false) {
        guard oldCode != newCode else { return }
        let fm = FileManager.default
        let source = fileURL(for: oldCode)
        let target = fileURL(for: newCode)
        guard fm.fileExists(atPath: source.path) else { return }
        if fm.fileExists(atPath: target.path) {
            guard replace else { return }
            try? fm.removeItem(at: target)
        }
        try? fm.moveItem(at: source, to: target)
    }
}
