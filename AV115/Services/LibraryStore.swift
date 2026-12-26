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

/// 长按演员批量补封面动作：刮削 / 截高清帧，二选一。
enum ActressBatchCoverAction {
    case scrape
    case frame
    var title: String {
        switch self {
        case .scrape: return "刮削归类影片"
        case .frame: return "截高清帧归类影片"
        }
    }
}

/// 长按演员批量补封面计划：只处理没有封面缓存的条目。
/// 元数据里有封面 URL、或有帧封面记录，但本地缓存文件
/// 不存在，仍算没有封面缓存；任一可用本地封面缓存存在
/// 就跳过。115 缩略图只有被用户选作主封面且本地缓存
/// 存在才算有封面缓存。
struct ActressBatchCoverPlan: Identifiable {
    let actress: String
    let action: ActressBatchCoverAction
    let total: Int
    let eligibleIDs: [String]
    let skippedCoverCache: Int
    let skippedNoCode: Int
    var eligibleCount: Int { eligibleIDs.count }
    var id: String { actress + "|" + action.title }
}

/// 全局状态：登录、扫描、刮削、缓存。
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
    /// 只读放开：演员页预计算名单靠它判断缓存失效
    /// （entries 变化时 didSet 自增，视图 body 重算时
    /// onChange 能比对到新旧值）。
    private(set) var entriesVersion = 0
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
    private var cachedSearchIndex:
        (version: Int, value: [String: String])?
    private var cachedUncategorizedUngrouped:
        (version: Int, value: [LibraryEntry])?
    /// 启动预加载（设置开关，默认开）的封面预载任务；
    /// 关开关时取消。只在 App 打开时跑，无后台模式。
    private var coverPreloadTask: Task<Void, Never>?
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

    /// 按条目身份取条目（entryID 或旧条目番号，缓存字典
    /// O(1)；同番号拆分条目各取各的）。真番号作兜底键，
    /// 兼容仍按番号调用的旧路径，身份键优先不被覆盖。
    func entry(code: String) -> LibraryEntry? {
        if let cached = cachedEntryByCode,
           cached.version == entriesVersion {
            return cached.value[code]
        }
        var byCode: [String: LibraryEntry] = [:]
        for entry in entries where byCode[entry.id] == nil {
            byCode[entry.id] = entry
        }
        for entry in entries where byCode[entry.code] == nil {
            byCode[entry.code] = entry
        }
        cachedEntryByCode = (entriesVersion, byCode)
        return byCode[code]
    }

    /// 搜索小写索引（条目 id -> 番号/标题/女优/类型
    /// 拼串），按 entriesVersion 缓存：进 App 预缓冲
    /// 时备好，搜索页直接用，不再打开搜索才现建。
    /// 字段范围与此前 SearchView 内建索引完全一致。
    func searchIndex() -> [String: String] {
        if let cached = cachedSearchIndex,
           cached.version == entriesVersion {
            return cached.value
        }
        let visible = visibleEntries
        var index: [String: String] = [:]
        index.reserveCapacity(visible.count)
        for entry in visible {
            index[entry.id] = [
                entry.code,
                entry.displayTitle,
                entry.effectiveLeadActress ?? "",
                entry.effectiveCategoryActress ?? "",
                entry.metadata?.tags.joined(separator: "\n") ?? ""
            ].joined(separator: "\n").lowercased()
        }
        cachedSearchIndex = (entriesVersion, index)
        return index
    }

    /// 进 App 预缓冲：启动后分步把各页重活（分组/
    /// 列表/搜索索引）提前算好存进版本缓存，首屏
    /// 滚动、切页、搜索直接拿现成的。无界面提示，
    /// 不挡首帧（每步让出主线程），App 关闭不运行
    /// （无后台模式）。缓存都按 entriesVersion 失效，
    /// 数据一变自动重算，不会用到旧数；预热中途
    /// 数据变化也无妨，后续访问按新版本重算。
    /// 启动预加载开关（设置页同名开关，默认开）：
    /// 开时每次启动预缓冲派生数据 + 封面，关时
    /// 滑到哪加载哪。UserDefaults 持久化。
    static let startupPreloadKey = "startupPreloadEnabled"

    var startupPreloadEnabled: Bool {
        UserDefaults.standard
            .object(forKey: Self.startupPreloadKey) as? Bool ?? true
    }

    /// 设置页拨开关即时生效：开则立刻开始预加载，
    /// 关则取消进行中的预载、清内存图缓存并恢复
    /// 原缓存上限，方便开关各测一次对比。
    func setStartupPreloadEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(
            enabled, forKey: Self.startupPreloadKey)
        CoverImageLoader.setPreloadEnabled(enabled)
        if enabled {
            prewarmDerivedData()
        } else {
            coverPreloadTask?.cancel()
            coverPreloadTask = nil
            CoverImageLoader.clearMemoryCache()
        }
    }

    func prewarmDerivedData() {
        guard startupPreloadEnabled else { return }
        CoverImageLoader.setPreloadEnabled(true)
        Task { @MainActor [weak self] in
            guard let self, self.startupPreloadEnabled
            else { return }
            await Task.yield()
            _ = self.visibleEntries
            await Task.yield()
            _ = self.identifiedEntries
            await Task.yield()
            _ = self.continueWatching
            await Task.yield()
            _ = self.genreGroups
            await Task.yield()
            _ = self.formatGroups
            await Task.yield()
            _ = self.actressGroups
            await Task.yield()
            _ = self.uncategorizedUngroupedEntries
            await Task.yield()
            _ = self.searchIndex()
            await Task.yield()
            _ = self.entry(code: "")
            guard self.startupPreloadEnabled else { return }
            self.startCoverPreload()
        }
    }

    /// 封面预载：只解码本地已有缓存文件进内存缓存
    /// （格子读的同一份 CoverImageLoader 缓存），
    /// 本地缺失的跳过、绝不为预载去联网下载。
    /// 顺序：继续观看大卡 → 识别影片前排（首屏）
    /// → 演员头像 → 识别影片其余 → 全库其余条目。
    /// 分批 utility 优先级、批间让出，不挡首帧与
    /// 操作；内存缓存有上限（160MB/1600 张），
    /// 超出自动回收最旧的，不爆内存。关开关取消。
    private func startCoverPreload() {
        coverPreloadTask?.cancel()
        struct Item {
            let memoryKey: String
            let cacheKey: String
            let urlString: String?
            let maxPixel: CGFloat
            let crop: Bool
        }
        var items: [Item] = []
        var seen: Set<String> = []
        func add(_ item: Item) {
            guard seen.insert(item.memoryKey).inserted
            else { return }
            items.append(item)
        }
        func posterItem(_ entry: LibraryEntry) -> Item {
            Item(memoryKey: CoverImageLoader.coverMemoryKey(
                    cacheKey: entry.posterCacheKey,
                    urlString: entry.posterURL,
                    maxPixelDimension: 420,
                    revision: coverRevision,
                    cropRightHalf:
                        entry.posterNeedsRightHalfCrop),
                 cacheKey: entry.posterCacheKey,
                 urlString: entry.posterURL,
                 maxPixel: 420,
                 crop: entry.posterNeedsRightHalfCrop)
        }
        for item in continueWatching.prefix(12) {
            let entry = item.entry
            add(Item(memoryKey: CoverImageLoader.coverMemoryKey(
                        cacheKey: entry.mainCoverCacheKey,
                        urlString: entry.coverURL,
                        maxPixelDimension: 1000,
                        revision: coverRevision,
                        cropRightHalf: false),
                     cacheKey: entry.mainCoverCacheKey,
                     urlString: entry.coverURL,
                     maxPixel: 1000, crop: false))
        }
        let identified = identifiedEntries
        for entry in identified.prefix(60) {
            add(posterItem(entry))
        }
        for group in actressGroups {
            let profile = actressProfile(for: group.value)
            let avatarURL = group.entries
                .first {
                    $0.effectiveLeadActress == group.value
                        && !($0.metadata?
                            .leadActressAvatarURL ?? "")
                            .isEmpty
                }?.metadata?.leadActressAvatarURL
                ?? group.entries
                    .compactMap {
                        $0.metadata?.leadActressAvatarURL
                    }
                    .first { !$0.isEmpty }
            let customKey = profile?.customAvatarKey
            let revision = Int(
                profile?.updatedAt.timeIntervalSince1970 ?? 0)
            let memoryKey = CoverImageLoader.avatarMemoryKey(
                name: group.value, customAvatarKey: customKey,
                avatarURL: avatarURL, revision: revision)
            // 与头像格子一致：自定义头像优先（720px），
            // 文件缺失才回退 JavDB 头像（360px）。
            if let customKey,
               CoverCache.shared.hasCachedFile(for: customKey) {
                add(Item(memoryKey: memoryKey,
                         cacheKey: customKey, urlString: nil,
                         maxPixel: 720, crop: false))
            } else {
                add(Item(memoryKey: memoryKey,
                         cacheKey: CoverCache.avatarCacheKey(
                            for: group.value),
                         urlString: avatarURL,
                         maxPixel: 360, crop: false))
            }
        }
        for entry in identified.dropFirst(60) {
            add(posterItem(entry))
        }
        for entry in entries {
            add(posterItem(entry))
        }
        let queue = items
        coverPreloadTask = Task(priority: .utility) {
            var index = 0
            while index < queue.count {
                if Task.isCancelled { return }
                let batch = Array(
                    queue[index..<min(index + 8, queue.count)])
                index += batch.count
                await withTaskGroup(of: Void.self) { group in
                    for item in batch {
                        group.addTask {
                            // 本地没有缓存文件就跳过，
                            // 预载不联网、不下载。
                            guard CoverCache.shared
                                .hasCachedFile(for: item.cacheKey)
                            else { return }
                            _ = await CoverImageLoader.load(
                                memoryKey: item.memoryKey,
                                cacheKey: item.cacheKey,
                                urlString: item.urlString,
                                maxPixelDimension: item.maxPixel,
                                cropRightHalf: item.crop)
                        }
                    }
                }
                // 批间歇一下，把 CPU 让给滑动与操作。
                try? await Task.sleep(
                    nanoseconds: 30_000_000)
            }
        }
    }

    /// 按身份键定位条目下标；找不到再按真番号兜底
    /// （兼容刮削队列等仍传番号的旧路径）。
    func entryIndex(identityOrCode key: String) -> Int? {
        entries.firstIndex { $0.matchesIdentity(key) }
            ?? entries.firstIndex { $0.code == key }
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
            if let count = folderImportCounts[item.cid],
               count.total > 0 {
                if count.imported == count.total {
                    return ("已导入", false)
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

    /// 保存自定义头像（已截好的方图 JPEG）。返回是否
    /// 需要在保存后弹分类选择（分类尚未选过时为 true）。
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

    /// 头像编辑用高清帧：优先已有高清帧封面原图（够大
    /// 才用）；没有或太小则现截一帧（不改主封面）。失败
    /// 抛错，绝不退回低清封面缩略图冒充编辑底图。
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

    // MARK: - 长按演员批量补封面（只处理没封面缓存的）

    /// 条目是否有可用本地封面缓存：主封面/竖版海报/
    /// 高清帧任一缓存文件存在且是有效图片即算有。
    /// 身份键与真番号键都查（兼容 2.4.x 拆分条目按
    /// entryID 存的缓存与 2.3.9 按番号存的缓存）。
    /// 元数据封面 URL 或帧封面记录本身不算；用户选定
    /// 的 115 主封面缓存存在才算，未选的 115 缩略图不算。
    func hasLocalCoverCache(_ entry: LibraryEntry) -> Bool {
        var keys = [entry.id, entry.code,
                    CoverCache.thumbCacheKey(for: entry.id),
                    CoverCache.thumbCacheKey(for: entry.code),
                    CoverCache.frameCacheKey(for: entry.id),
                    CoverCache.frameCacheKey(for: entry.code)]
        if entry.usesPan115Cover {
            keys.append(CoverCache.pan115CacheKey(for: entry.id))
            keys.append(CoverCache.pan115CacheKey(for: entry.code))
        }
        return keys.contains {
            CoverCache.shared.hasUsableCachedFile(for: $0)
        }
    }

    /// 刮削可用的代表番号：手动匹配元数据番号优先，
    /// 其次文件名番号。都没有返回 nil（刮削跳过计数）。
    private func batchScrapeCode(
        for entry: LibraryEntry) -> String? {
        if entry.manuallyMatched,
           let metadata = entry.metadata,
           !metadata.isFilenameFallback,
           !metadata.code.isEmpty {
            return metadata.code
        }
        if let match = entry.files.compactMap({ $0.code })
            .first(where: {
                CodeExtractor.normalizeKey($0)
                    == CodeExtractor.normalizeKey(entry.code)
            }) {
            return match
        }
        return entry.files.compactMap { $0.code }.first
    }

    /// 批量计划：范围是演员页该演员名下显示的全部条目
    /// （手动归类优先、其次主演，与分组口径一致，含
    /// 手动归类的没封面条目）。只收没有封面缓存的；
    /// 刮削再剔除无番号的并计数。
    func actressBatchCoverPlan(
        actress: String,
        action: ActressBatchCoverAction) -> ActressBatchCoverPlan {
        let scoped = actressGroups.first {
            $0.value == actress
        }?.entries ?? entries.filter {
            $0.effectiveCategoryActress == actress
        }
        var eligible: [String] = []
        var skippedCover = 0
        var skippedNoCode = 0
        for entry in scoped {
            if hasLocalCoverCache(entry) {
                skippedCover += 1
            } else if action == .scrape,
                      batchScrapeCode(for: entry) == nil {
                skippedNoCode += 1
            } else {
                eligible.append(entry.id)
            }
        }
        return ActressBatchCoverPlan(
            actress: actress, action: action,
            total: scoped.count, eligibleIDs: eligible,
            skippedCoverCache: skippedCover,
            skippedNoCode: skippedNoCode)
    }

    var isActressBatchCoverBusy: Bool {
        isScanning || isScraping || isBatchFrameCoverRunning
            || isBackupWorking
    }

    /// 开始长按演员批量补封面。忙时不启动第二个任务；
    /// 没有可处理的只报一句，不发任何刮削请求。
    func startActressBatchCover(
        actress: String, action: ActressBatchCoverAction) {
        guard !isActressBatchCoverBusy else {
            progressText = "正在导入/刮削/截帧，等完成后再批量处理「\(actress)」的影片。"
            return
        }
        let plan = actressBatchCoverPlan(
            actress: actress, action: action)
        guard plan.eligibleCount > 0 else {
            progressText = "「\(actress)」归类的 \(plan.total) 部影片都有封面缓存"
                + (plan.skippedNoCode > 0
                    ? "，另有 \(plan.skippedNoCode) 部没有封面缓存但无番号可刮削"
                    : "")
                + "，无需处理，未请求 JavDB。"
            return
        }
        workTask?.cancel()
        workTask = Task { [weak self] in
            await self?.runActressBatchCover(plan: plan)
        }
    }

    private func runActressBatchCover(
        plan: ActressBatchCoverPlan) async {
        isScraping = true
        defer {
            isScraping = false
            pan115CoverReadStage = nil
        }
        var succeeded = 0
        var failed = 0
        var skippedCover = plan.skippedCoverCache
        var skippedNoCode = plan.skippedNoCode
        var loginStopped = false
        let total = plan.eligibleIDs.count
        for (offset, entryID) in plan.eligibleIDs.enumerated() {
            if Task.isCancelled { break }
            guard let index = entryIndex(identityOrCode: entryID)
            else { failed += 1; continue }
            let entry = entries[index]
            // 执行前复查：期间已有封面缓存就跳过，绝不重刮/重截。
            if hasLocalCoverCache(entry) {
                skippedCover += 1
                continue
            }
            switch plan.action {
            case .scrape:
                guard let scrapeCode = batchScrapeCode(for: entry)
                else { skippedNoCode += 1; continue }
                progressText = "正在为「\(plan.actress)」刮削没有封面缓存的影片"
                    + "（\(offset + 1)/\(total)）：\(scrapeCode)…"
                if await batchScrapeOne(entryID: entryID,
                                        scrapeCode: scrapeCode) {
                    succeeded += 1
                } else {
                    failed += 1
                }
                // 串行限速，降低触发 JavDB 风控的概率。
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            case .frame:
                progressText = "正在为「\(plan.actress)」截高清帧"
                    + "（没有封面缓存，\(offset + 1)/\(total)）：\(entry.code)…"
                do {
                    _ = try await captureFrameCover(
                        code: entry.id, files: entry.files)
                    succeeded += 1
                } catch let error as Pan115Error {
                    if case .loginExpired = error {
                        loginStopped = true
                    } else if case .notLoggedIn = error {
                        loginStopped = true
                    } else {
                        failed += 1
                    }
                } catch {
                    failed += 1
                }
                if loginStopped { break }
            }
            if (offset + 1) % 5 == 0 { saveCache() }
        }
        saveCache()
        bumpCoverRevision()
        let verb = plan.action == .scrape ? "刮削" : "截高清帧"
        var summary = "「\(plan.actress)」批量\(verb)完成："
            + "成功 \(succeeded) 部"
        if failed > 0 { summary += "，失败 \(failed) 部" }
        summary += "，已有封面缓存跳过 \(skippedCover) 部"
        if skippedNoCode > 0 {
            summary += "，没有封面缓存但无番号跳过 \(skippedNoCode) 部"
        }
        if loginStopped {
            summary += "。115 登录已失效，已停下，重新登录后可再试"
        } else if Task.isCancelled {
            summary += "（已取消，未处理的保持原样）"
        }
        summary += "。"
        progressText = summary
    }

    /// 批量刮削单部：已有真实元数据封面 URL 时先只补下
    /// 封面缓存（不请求 JavDB 刮削）；补不下来再走现有
    /// 刮削链。成功保留手动归类/手动主演/文件夹；失败
    /// 原条目原样保留。返回是否成功拿到封面缓存。
    private func batchScrapeOne(entryID: String,
                                scrapeCode: String) async -> Bool {
        guard let index = entryIndex(identityOrCode: entryID)
        else { return false }
        let before = entries[index]
        // 先补缓存：元数据有封面地址、只是本地文件没了。
        if let metadata = before.metadata,
           !metadata.isFilenameFallback {
            var repaired = false
            if let coverURL = metadata.coverURL, !coverURL.isEmpty,
               await CoverCache.shared.download(
                   urlString: coverURL, code: before.id,
                   referer: metadata.coverReferer) != nil {
                repaired = true
            }
            if let thumbURL = metadata.thumbURL, !thumbURL.isEmpty,
               await CoverCache.shared.download(
                   urlString: thumbURL,
                   code: CoverCache.thumbCacheKey(for: before.id),
                   referer: metadata.coverReferer) != nil {
                repaired = true
            }
            if repaired {
                if let current = entryIndex(
                    identityOrCode: entryID) {
                    entries[current].state = .success
                }
                clearMissingCoverPreferences(entryID: entryID)
                return true
            }
            // 手动匹配不自动重刮覆盖用户匹配；封面补不
            // 下来就报失败，留给用户手动换封面。
            if before.manuallyMatched { return false }
        }
        do {
            let metadata = try await scrapeOne(code: scrapeCode)
            // scrapeOne 封面落在真番号键，复制到身份键，
            // 拆分条目显示/下次判定都认自己的缓存。
            if before.id != scrapeCode {
                CoverCache.shared.copy(from: scrapeCode,
                                       to: before.id)
                CoverCache.shared.copy(
                    from: CoverCache.thumbCacheKey(for: scrapeCode),
                    to: CoverCache.thumbCacheKey(for: before.id))
            }
            guard let current = entryIndex(identityOrCode: entryID)
            else { return false }
            var merged = metadata
            if let manual = entries[current].manualLeadActress,
               !manual.isEmpty {
                var actresses = merged.actresses.filter {
                    $0.trimmingCharacters(
                        in: .whitespacesAndNewlines) != manual
                }
                actresses.insert(manual, at: 0)
                merged.actresses = actresses
            }
            // 文件名条目刮到真番号：番号更新为元数据番号，
            // 身份键保留原样（无 entryID 时先固定旧身份），
            // 封面缓存/进度/归类不串到同番号兄弟条目。
            if CodeExtractor.normalizeKey(entries[current].code)
                != CodeExtractor.normalizeKey(merged.code) {
                if entries[current].entryID == nil {
                    entries[current].entryID = entries[current].id
                }
                entries[current].code = merged.code
            }
            entries[current].metadata = merged
            entries[current].state = .success
            // 手动归类/文件夹不动；没缓存的帧/115 封面
            // 偏好清掉，让新刮到的封面能显示。
            clearMissingCoverPreferences(entryID: entryID)
            return hasLocalCoverCache(entries[current])
        } catch {
            return false
        }
    }

    /// 清掉指向缺失缓存的帧/115 主封面偏好，避免新封面
    /// 被一个没图的偏好挡住显示。
    private func clearMissingCoverPreferences(entryID: String) {
        guard let index = entryIndex(identityOrCode: entryID)
        else { return }
        let entry = entries[index]
        if entry.usesFrameCover,
           !CoverCache.shared.hasUsableCachedFile(
               for: CoverCache.frameCacheKey(for: entry.id)),
           !CoverCache.shared.hasUsableCachedFile(
               for: CoverCache.frameCacheKey(for: entry.code)) {
            entries[index].frameCoverFileID = nil
        }
        if entry.usesPan115Cover,
           !CoverCache.shared.hasUsableCachedFile(
               for: CoverCache.pan115CacheKey(for: entry.id)),
           !CoverCache.shared.hasUsableCachedFile(
               for: CoverCache.pan115CacheKey(for: entry.code)) {
            entries[index].preferredPan115CoverFileID = nil
        }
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
              let index = entryIndex(identityOrCode: code)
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
        var merged: [LibraryEntry] = []
        for entry in visibleEntries {
            let exts = Set(entry.files.map { $0.fileExtension })
            if exts.contains("mkv") { mkv.append(entry) }
            if exts.contains("iso") { iso.append(entry) }
            // 合并条目：一条含多个网盘文件，移出到只剩
            // 一个自动离开本分类，数量随 entriesVersion 同步。
            if entry.files.count > 1 { merged.append(entry) }
        }
        let value = [(value: "MKV", entries: mkv),
                     (value: "ISO", entries: iso),
                     (value: "合并条目", entries: merged)]
        cachedFormatGroups = (entriesVersion, value)
        return value
    }

    /// 刮削到双/多女主时排队等用户选主演员；
    /// 已手动定过主演或已确认过的的不再弹窗。
    func enqueueLeadChoiceIfNeeded(code: String) {
        guard let entryIndex = entryIndex(identityOrCode: code),
              entries[entryIndex].manualLeadActress == nil,
              entries[entryIndex].leadActressConfirmed != true,
              let metadata = entries[entryIndex].metadata,
              !metadata.isFilenameFallback
        else { return }
        var seen = Set<String>()
        let actresses = metadata.actresses
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard actresses.count > 1,
              !pendingLeadChoices.contains(
                  where: { $0.matchesIdentity(entries[entryIndex].id) })
        else { return }
        pendingLeadChoices.append(LeadActressChoice(
            code: entries[entryIndex].id, title: metadata.title,
            actresses: actresses,
            displayCode: entries[entryIndex].code))
    }

    /// 用户选定主演员（name 非 nil）或跳过（nil：暂用
    /// 第一位并标记已确认，不再重复弹窗）。出队下一部。
    func resolveLeadChoice(code: String, name: String?) {
        pendingLeadChoices.removeAll { $0.matchesIdentity(code) }
        if let name {
            if setLeadActress(code: code, name: name) {
                saveCache()
            }
        } else if let index = entryIndex(identityOrCode: code) {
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
        guard let index = entryIndex(identityOrCode: code),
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
            // 同一条目同一标签只计一次：刮削标签里若有
            // 重复项，不去重会把同一部数两遍、网格里
            // 同一身份出现两次，格子变空、全选数量对不上。
            var seenTags = Set<String>()
            for tag in entry.metadata?.tags ?? [] {
                let name = tag.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty,
                      seenTags.insert(name).inserted else { continue }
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
        guard let index = entryIndex(identityOrCode: code)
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
        guard let current = entryIndex(identityOrCode: code) else {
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
    /// 设置点「批量截高清帧封面」的跳转请求：切到
    /// 未归类页并弹出手动选择页（不再直接全量跑）。
    /// 未归类页呈现选择页后清掉，避免切回来重复弹。
    @Published var batchFrameSelectionPending = false

    func requestBatchFrameSelection() {
        batchFrameSelectionPending = true
        selectedTab = 4
    }

    /// 手动批量截高清帧作主封面：用户点按钮就执行，
    /// 当前范围全部影片串行逐个截，不管已有高清封面/
    /// 帧封面，截成功才覆盖旧封面，失败保留旧封面并
    /// 汇总，可取消。只改这个未归类按钮的范围，演员
    /// 长按批量（没封面缓存才处理）与导入截帧不变。
    /// - Parameter folderID: nil 截全部未归类（含文件夹内），
    ///   非 nil 只截该文件夹（含子文件夹）内的全部影片。
    func startBatchFrameCovers(folderID: String? = nil) {
        guard batchFrameCoverPreflight() else { return }
        // 文件夹页批量截帧含全部子文件夹里的影片。
        let subtree = folderID.map {
            uncategorizedFolderSubtreeIDs($0)
        }
        // 范围只按所在位置定，不再按有没有封面筛：
        // 文件夹页 = 该文件夹子树全部影片；未归类主页 =
        // 全部未归类（未识别散片 + 各文件夹内影片）。
        // 无 pickcode 的文件取不到直链，计入跳过不入队。
        let scoped = entries.filter { entry in
            if let subtree {
                guard let id = entry.uncategorizedFolderID,
                      subtree.contains(id) else { return false }
            } else {
                guard !entry.isIdentified
                    || entry.uncategorizedFolderID != nil
                else { return false }
            }
            return true
        }
        beginBatchFrameCovers(codes: scoped.filter {
            $0.files.contains { !$0.pickcode.isEmpty }
        }.map { $0.id })
    }

    /// 手动选择批量截帧（设置入口跳未归类勾选后调用）：
    /// 只处理已选条目集合（按条目 id 去重，库内顺序
    /// 入队），语义与全量一致：已有封面也重截、成功
    /// 才覆盖、失败留旧、可取消、进度/汇总同一套。
    func startBatchFrameCovers(entryIDs: Set<String>) {
        guard batchFrameCoverPreflight() else { return }
        let codes = entries.filter {
            entryIDs.contains($0.id)
                && $0.files.contains { !$0.pickcode.isEmpty }
        }.map { $0.id }
        beginBatchFrameCovers(codes: codes)
    }

    /// 批量截帧前置检查（运行中/未登录/导入刮削中
    /// 不跑并给出提示），全量与手动选择共用。
    private func batchFrameCoverPreflight() -> Bool {
        guard batchFrameCoverTask == nil else { return false }
        guard isLoggedIn else {
            batchFrameCoverProgressText = "请先登录 115，再批量截高清帧。"
            return false
        }
        guard !isScanning, !isScraping else {
            batchFrameCoverProgressText =
                "正在导入/刮削，等完成后再批量截高清帧。"
            return false
        }
        return true
    }

    private func beginBatchFrameCovers(codes: [String]) {
        guard !codes.isEmpty else {
            batchFrameCoverProgressText =
                "当前范围没有可截帧的影片。"
            return
        }
        batchFrameCoverCancelled = false
        isBatchFrameCoverRunning = true
        batchFrameCoverProgressText =
            "准备批量截高清帧封面，共 \(codes.count) 部"
            + "（已有封面也会重新截、成功才覆盖）…"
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
            // 队列里不再按封面复筛：入队即执行，只有条目
            // 已被删/文件没了 pickcode/正被手动读取占用
            // 才跳过。截帧失败 captureFrameCover 不写
            // 封面，旧封面原样保留。
            guard let entry = entry(code: code),
                  entry.files.contains(
                      where: { !$0.pickcode.isEmpty }),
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
        guard let entry = entry(code: code)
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
                if newEntries[entryIndex].id == entry.id {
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
        guard let refreshed = self.entry(code: code)
        else { throw manualError("条目不存在，请重新扫描") }
        let preferredFileID = refreshed.preferredPan115CoverFileID
        let preferredTarget: VideoFile? = refreshed.files.first { file in
            file.id == preferredFileID
                && !(file.thumbURL ?? "").isEmpty
        }
        let fallbackTarget: VideoFile? = refreshed.files.first { file in
            !(file.thumbURL ?? "").isEmpty
        }
        let target: VideoFile? = preferredTarget ?? fallbackTarget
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
                guard let entryIndex = entryIndex(
                    identityOrCode: code) else {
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
        prewarmDerivedData()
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
    /// - 同一文件按 pickcode/file id 去重，重复导入不重复入库；
    /// - 导入过的文件夹（含子文件夹）记录持久化，网盘页显示「已导入」；
    /// - 重复扫描同一目录按最近一次扫描同步：本次扫描范围内
    ///   115 里已不存在的旧记录一并消失，数量与实际统一；
    ///   扫描范围外的旧导入保留，扫描失败/登录失效不误删；
    /// - mode=.scrape 只刮本次涉及且未达标/缺封面的番号；
    ///   mode=.frameCover 不刮削，逐个截高清帧作封面进未归类；
    /// - 文件夹内字幕递归收集、按同名匹配到视频一并导入。
    func importSelections(_ selections: [DriveItem],
                          mode: ImportMode = .scrape) {
        guard !isScanning, !isScraping, !selections.isEmpty else { return }
        workTask?.cancel()
        workTask = Task { [weak self] in
            guard let self else { return }
            await self.performImport(selections: selections,
                                     mode: mode)
        }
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
        workTask?.cancel()
        isScanning = false
        isScraping = false
        progressText = ""
    }

    private func performImport(selections: [DriveItem],
                               mode: ImportMode) async {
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
        var scannedDirectories: [(cid: String, name: String)] = []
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
                    $0.cid == folder.cid ? (cid: $0.cid, name: folder.name) : $0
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

        // 字幕同名匹配到本次视频并挂到文件上（播放自动
        // 加载）；没匹配上的保留记录，播放页可手动对应。
        // 本次扫描范围内旧的未匹配字幕先清掉再合并，避免
        // 115 里已删的字幕还留着（同步口径同视频）。
        let subtitleMatch = Self.matchSubtitles(
            subtitles: subtitles, videos: videos)
        videos = subtitleMatch.videos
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

        // 核对页摘出的文件不参与本次分组：正常导入/重扫
        // 只刷新它在未归类条目里的文件信息与字幕，绝不
        // 按番号自动并回原归类条目（以最后一次查重为准）。
        // importedKeys 仍包含它们，扫描同步清理不会误删。
        let allScannedVideos = videos
        var protectedEntryIDByKey: [String: String] = [:]
        for entry in entries where entry.checkExtracted {
            for file in entry.files {
                for key in Self.checkFileKeys(for: file) {
                    protectedEntryIDByKey[key] = entry.id
                }
            }
        }
        if !protectedEntryIDByKey.isEmpty {
            var unprotected: [VideoFile] = []
            for video in videos {
                let keys = Self.checkFileKeys(for: video)
                guard let protectedID = keys.lazy
                    .compactMap({ protectedEntryIDByKey[$0] })
                    .first,
                      let entryIndex = entries.firstIndex(
                          where: { $0.id == protectedID }),
                      let fileIndex = entries[entryIndex].files
                          .firstIndex(where: {
                              !Self.checkFileKeys(for: $0)
                                  .isDisjoint(with: keys)
                          })
                else {
                    unprotected.append(video)
                    continue
                }
                var refreshed = video
                if refreshed.lastScanRootCID == nil {
                    // 直接勾选单个文件没扫字幕：保留已挂字幕
                    // 与扫描根归属，只刷新文件信息。
                    if (refreshed.subtitles ?? []).isEmpty {
                        refreshed.subtitles =
                            entries[entryIndex].files[fileIndex]
                                .subtitles
                    }
                    refreshed.lastScanRootCID =
                        entries[entryIndex].files[fileIndex]
                            .lastScanRootCID
                }
                entries[entryIndex].files[fileIndex] = refreshed
            }
            videos = unprotected
        }

        var uncategorizedAddedFiles = 0
        // 导入至未归类：不刮削、不截帧/封面。新文件逐个
        // 独立条目以文件名进未归类（同番号也不合并，等
        // 用户自己修改匹配）；已经在任何条目里的文件
        // （已识别/已归类/已在未归类）绝不拽出降级、
        // 不覆盖信息封面分类，只把本次匹配到的字幕
        // 并集补挂上去。核对摘出文件已在上面单独刷新。
        var uncategorizedSkippedExisting = 0
        if mode == .uncategorized {
            var existingLocationByKey: [String: (entry: Int,
                                                  file: Int)] = [:]
            for (entryIndex, entry) in entries.enumerated() {
                for (fileIndex, file) in entry.files.enumerated() {
                    for key in Self.checkFileKeys(for: file)
                    where existingLocationByKey[key] == nil {
                        existingLocationByKey[key] =
                            (entryIndex, fileIndex)
                    }
                }
            }
            for video in videos {
                let keys = Self.checkFileKeys(for: video)
                if let location = keys.lazy
                    .compactMap({ existingLocationByKey[$0] })
                    .first {
                    uncategorizedSkippedExisting += 1
                    // 只补字幕挂载（并集），其余一律不动。
                    let newSubtitles = video.subtitles ?? []
                    if !newSubtitles.isEmpty {
                        var merged = entries[location.entry]
                            .files[location.file].subtitles ?? []
                        var known = Set(merged.map { $0.dedupeKey })
                        for subtitle in newSubtitles
                        where known.insert(
                            subtitle.dedupeKey).inserted {
                            merged.append(subtitle)
                        }
                        entries[location.entry]
                            .files[location.file].subtitles = merged
                    }
                    continue
                }
                var entry = LibraryEntry(
                    entryID: UUID().uuidString,
                    code: video.code
                        ?? Self.filenameTitle(for: video),
                    files: [video], metadata: nil,
                    state: .pending)
                // 文件名兜底元数据但不带任何封面 URL：
                // 不下载 115 图、不截帧，海报走占位，
                // 用户之后在修改匹配里自己处理。
                entry.metadata = filenameFallbackMetadata(
                    for: entry, includeCover: false)
                entry.state = .success
                entries.append(entry)
                uncategorizedAddedFiles += 1
            }
            videos = []
        }

        // 手动匹配条目按文件找回：文件名提取的番号可能与用户改的
        // 番号不同（甚至提取不到），增量导入不能把手动结果冲掉。
        var manualEntryByFileKey: [String: LibraryEntry] = [:]
        for entry in entries where entry.manuallyMatched {
            for file in entry.files where manualEntryByFileKey[file.dedupeKey] == nil {
                manualEntryByFileKey[file.dedupeKey] = entry
            }
        }

        var grouped: [String: [VideoFile]] = [:]
        // 提取不到番号的文件不进失败列表：以文件名（去扩展名）
        // 为条目键直接入库，标题=文件名、封面用 115 生成图，
        // 正常进媒体库可播放（见 applyFilenameFallback）。
        var filenameFallbackCodes: Set<String> = []
        for video in videos {
            if let manual = manualEntryByFileKey[video.dedupeKey] {
                grouped[manual.code, default: []].append(video)
            } else if let code = video.code {
                grouped[code, default: []].append(video)
            } else {
                let fallbackCode = Self.filenameTitle(for: video)
                grouped[fallbackCode, default: []].append(video)
                filenameFallbackCodes.insert(fallbackCode)
            }
        }

        // 增量合并：已有条目原样保留，只把新文件并进去（去重）；
        // 新番号建待刮削条目。旧元数据番号不一致的历史错刮丢弃重刮。
        var addedFiles = uncategorizedAddedFiles
        var touchedCodes: Set<String> = []
        for (code, files) in grouped {
            touchedCodes.insert(code)
            if let index = entries.firstIndex(where: { $0.code == code }) {
                var existingKeys = Set(entries[index].files.map { $0.dedupeKey })
                for file in files {
                    if existingKeys.insert(file.dedupeKey).inserted {
                        entries[index].files.append(file)
                        addedFiles += 1
                    } else if let fileIndex = entries[index].files
                        .firstIndex(where: { $0.dedupeKey == file.dedupeKey }) {
                        // 同一文件重复导入：刷新文件信息，不重复入库。
                        // 文件夹扫描以本次字幕匹配为准（字幕删了
                        // 就清）；直接勾选单个文件没扫字幕，保留
                        // 之前匹配好的字幕与扫描根归属。
                        var refreshed = file
                        if refreshed.lastScanRootCID == nil {
                            refreshed.subtitles =
                                entries[index].files[fileIndex]
                                    .subtitles
                            refreshed.lastScanRootCID =
                                entries[index].files[fileIndex]
                                    .lastScanRootCID
                        }
                        entries[index].files[fileIndex] = refreshed
                    }
                }
                if !entries[index].manuallyMatched,
                   let metadata = entries[index].metadata,
                   CodeExtractor.normalizeKey(metadata.code)
                       != CodeExtractor.normalizeKey(code) {
                    entries[index].metadata = nil
                    entries[index].state = .pending
                }
            } else {
                entries.append(LibraryEntry(
                    code: code, files: files, metadata: nil, state: .pending))
                addedFiles += files.count
            }
        }
        entries.sort { $0.code < $1.code }

        // 无番号文件已按文件名入库（见上），不再进未识别列表；
        // 若旧缓存里同文件还在未识别列表，移出避免重复出现。
        // 含核对摘出受保护文件：扫描同步清理与未识别
        // 移出都按全部扫到文件算，摘出条目不会被误删。
        var importedKeys = Set(allScannedVideos.flatMap {
            Self.checkFileKeys(for: $0) + [$0.dedupeKey]
        })
        for entry in entries where entry.checkExtracted {
            for file in entry.files {
                importedKeys.insert(file.dedupeKey)
            }
        }
        unrecognizedFiles.removeAll { importedKeys.contains($0.dedupeKey) }

        // 按最近一次扫描同步：本次扫描范围内（扫描根目录
        // 归属或父目录在本次扫描目录集合内）、本次没扫到
        // 的旧文件，说明 115 里已不存在，一并从媒体库消失，
        // 数量与实际导入统一。扫描范围外的旧导入不动；
        // 能走到这里说明每个目录列表都成功（失败/登录失效
        // 上面已抛错返回），不会误删。直接勾选文件（无
        // 文件夹扫描）不做同步清理。
        var removedStaleFiles = 0
        if !scannedRootCIDs.isEmpty {
            var removedEntryCodes: [String] = []
            for index in entries.indices {
                let before = entries[index].files.count
                entries[index].files.removeAll { file in
                    !importedKeys.contains(file.dedupeKey)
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
                    removedEntryCodes.append(entries[index].code)
                }
            }
            if !removedEntryCodes.isEmpty {
                let removedSet = Set(removedEntryCodes)
                entries.removeAll { removedSet.contains($0.code) }
                touchedCodes.subtract(removedSet)
                filenameFallbackCodes.subtract(removedSet)
                for code in removedEntryCodes {
                    playbackProgressByCode.removeValue(forKey: code)
                    CoverCache.shared.remove(code: code)
                    CoverCache.shared.remove(
                        code: CoverCache.thumbCacheKey(for: code))
                    CoverCache.shared.remove(
                        code: CoverCache.pan115CacheKey(for: code))
                    CoverCache.shared.remove(
                        code: CoverCache.frameCacheKey(for: code))
                }
                CoverImageLoader.clearMemoryCache()
            }
            unrecognizedFiles.removeAll { file in
                !importedKeys.contains(file.dedupeKey)
                    && Self.isInScanScope(
                        parentCID: file.parentCID,
                        lastScanRootCID: file.lastScanRootCID,
                        scannedRootCIDs: scannedRootCIDs,
                        scannedDirectoryCIDs: scannedDirectoryCIDs)
            }
        }

        // 截帧模式不刮削：本次涉及且无真实元数据的条目
        // 全部落文件名兜底进未归类（已有真实刮削/手动
        // 结果的不降级覆盖），随后逐个截高清帧作封面。
        if mode == .frameCover {
            filenameFallbackCodes.formUnion(touchedCodes)
        }

        // 无番号条目立即落文件名兜底（已有真实刮削/手动结果的不覆盖），
        // 并把 115 生成封面下载落盘，离线可看。
        for code in filenameFallbackCodes {
            guard let entry = entries.first(where: { $0.code == code }),
                  !entry.manuallyMatched,
                  entry.metadata == nil
                      || entry.metadata?.isFilenameFallback == true
            else { continue }
            await applyFilenameFallback(code: code)
            touchedCodes.remove(code)
        }

        // 记录已导入文件夹（含子文件夹），持久化显示「已导入」。
        for directory in scannedDirectories {
            if let index = importedFolders.firstIndex(where: { $0.cid == directory.cid }) {
                importedFolders[index].importedAt = Date()
                if importedFolders[index].name.isEmpty {
                    importedFolders[index].name = directory.name
                }
            } else {
                importedFolders.append(ImportedFolderRecord(
                    cid: directory.cid, name: directory.name, importedAt: Date()))
            }
        }

        importSelection = [:]
        lastScanRootName = folders.first?.name ?? selections.first?.name
        lastScanDate = Date()
        saveCache()
        let syncNote = removedStaleFiles > 0
            ? "，同步移除已不存在的 \(removedStaleFiles) 个文件" : ""
        progressText = addedFiles > 0
            ? "导入完成：新增 \(addedFiles) 个文件\(syncNote)，媒体库共 \(entries.count) 部影片"
            : "导入完成：没有新文件\(syncNote)，媒体库共 \(entries.count) 部影片"

        switch mode {
        case .scrape:
            // 只刮本次导入涉及的未达标/缺封面番号，
            // 已刮削的保留缓存。
            await scrapePending(onlyCodes: touchedCodes)
        case .uncategorized:
            // 不刮削不截帧：新文件已逐个进未归类，
            // 已在库的跳过只补字幕，文案不提刮削封面。
            progressText = "导入完成：新增 \(uncategorizedAddedFiles) "
                + "个文件到未归类"
                + (uncategorizedSkippedExisting > 0
                   ? "，已在库跳过 "
                       + "\(uncategorizedSkippedExisting) 个"
                   : "")
                + syncNote
                + "，未归类共 \(uncategorizedCount) 部，"
                + "自己去修改匹配即可"
        case .frameCover:
            // 不刮削：本次导入的未识别条目逐个截高清帧
            // 作封面（已有高清/帧封面的跳过），进未归类。
            await captureFrameCoversForImport(
                codes: filenameFallbackCodes)
        }
    }

    /// 截帧模式导入收尾：串行逐个截高清帧作主封面，
    /// 进度写 progressText，失败跳过汇总，登录失效整队停。
    private func captureFrameCoversForImport(
        codes: Set<String>) async {
        let targets = entries.filter {
            codes.contains($0.code) && needsBatchFrameCover($0)
        }.map { $0.id }
        guard !targets.isEmpty else {
            progressText = "导入完成：影片已进未归类，封面无需截帧"
                + "（已有高清封面），媒体库共 \(entries.count) 部影片"
            return
        }
        var succeeded = 0
        var failed = 0
        var loginStopped = false
        for (index, code) in targets.enumerated() {
            if Task.isCancelled { break }
            guard let entry = entry(code: code) else { continue }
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
        if loginStopped {
            progressText = "115 登录已失效，截帧已停下"
                + "（成功 \(succeeded) 部），影片已进未归类，"
                + "重新登录后可在未归类页批量截帧。"
        } else if Task.isCancelled {
            progressText = "截帧已取消：成功 \(succeeded) 部，"
                + "失败 \(failed) 部，影片已进未归类。"
        } else {
            progressText = "导入完成：截高清帧成功 \(succeeded) 部"
                + (failed > 0 ? "，失败 \(failed) 部" : "")
                + "，影片在未归类，媒体库共 \(entries.count) 部影片"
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

    /// - Parameter onlyCodes: 非 nil 时只处理这些番号（增量导入用），
    ///   nil 时处理全部未达标（失败页重试用）。
    private func scrapePending(onlyCodes: Set<String>? = nil) async {
        // 待处理 = 未达标条目 + 元数据已成功但封面文件缺失的条目
        // （如用户清过封面缓存）：后者只补下封面，不重刮元数据。
        // 手动匹配条目不自动重刮（避免覆盖用户修改），仅在已达标但
        // 封面文件缺失时补下封面。
        let pendingCodes = entries
            .filter { entry in
                if let onlyCodes, !onlyCodes.contains(entry.code),
                   !onlyCodes.contains(entry.id) { return false }
                if entry.manuallyMatched {
                    return entry.isLibraryVisible
                        && !CoverCache.shared.hasCachedFile(for: entry.posterCacheKey)
                }
                // 文件名兜底条目每次重试/重新导入都再试刮削，
                // 成功后覆盖文件名标题与 115 封面。
                if entry.metadata?.isFilenameFallback == true {
                    // 无番号文件没有可刮的番号，不自动重试，
                    // 用户可在详情「修改匹配」手动填番号刮削。
                    return entry.files.contains { $0.code != nil }
                }
                return !entry.isLibraryVisible
                    || !CoverCache.shared.hasCachedFile(for: entry.posterCacheKey)
            }
            .map { $0.id }
        guard !pendingCodes.isEmpty else {
            progressText = "全部影片已刮削完成"
            // 手动刮削触发：顺带同步女优大头照（只补头像）。
            await syncLeadActressAvatars()
            return
        }

        isScraping = true
        defer { isScraping = false }
        var done = 0

        for code in pendingCodes {
            if Task.isCancelled {
                progressText = "刮削已取消（已完成 \(done)/\(pendingCodes.count)）"
                saveCache()
                return
            }
            let displayCode = entry(code: code)?.code ?? code
            progressText = "正在刮削 \(displayCode)（\(done + 1)/\(pendingCodes.count)）…"
            do {
                // 已有成功元数据、只是封面文件缺失：按已存封面地址补下即可。
                if let entry = entry(code: code),
                   entry.isLibraryVisible, let metadata = entry.metadata,
                   !metadata.isFilenameFallback {
                    var repaired = false
                    // 发售封面与竖版海报图分开缓存，缺哪张补哪张。
                    if let coverURL = metadata.coverURL, !coverURL.isEmpty,
                       await CoverCache.shared.download(
                           urlString: coverURL, code: entry.id,
                           referer: metadata.coverReferer) != nil {
                        repaired = true
                    }
                    if let thumbURL = metadata.thumbURL, !thumbURL.isEmpty,
                       await CoverCache.shared.download(
                           urlString: thumbURL,
                           code: CoverCache.thumbCacheKey(for: entry.id),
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
                let wasFilenameFallback = entry(code: code)?
                    .metadata?.isFilenameFallback == true
                let metadata = try await scrapeOne(
                    code: displayCode,
                    forceCoverDownload: wasFilenameFallback)
                if displayCode != code {
                    CoverCache.shared.copy(from: displayCode, to: code)
                    CoverCache.shared.copy(
                        from: CoverCache.thumbCacheKey(for: displayCode),
                        to: CoverCache.thumbCacheKey(for: code))
                }
                if let index = entryIndex(identityOrCode: code) {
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
                }
                // 双/多女主：排队弹窗选主演员（跳过用第一位）。
                enqueueLeadChoiceIfNeeded(code: code)
                if displayCode != code {
                    CoverCache.shared.copy(from: displayCode, to: code)
                    CoverCache.shared.copy(
                        from: CoverCache.thumbCacheKey(for: displayCode),
                        to: CoverCache.thumbCacheKey(for: code))
                }
            } catch is CancellationError {
                saveCache()
                return
            } catch {
                // 刮削不到不进失败列表：标题用视频文件名、封面用
                // 115 生成图（无则占位），条目进媒体库可播放；
                // 之后手动/自动重刮成功可覆盖。
                await applyFilenameFallback(code: code)
            }
            done += 1
            // 每 5 部落盘一次：此前每部都全量编码整个媒体库写盘，
            // 刮削期间磁盘/CPU 持续被占、全局按键发涩。
            if done % 5 == 0 { saveCache() }
            // 限速：串行 + 间隔，降低触发 JavDB 风控的概率。
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }

        saveCache()
        let failed = failedEntries.count
        progressText = failed == 0
            ? "刮削完成，共 \(entries.count) 部影片（未刮到的已按文件名入库）"
            : "刮削完成，\(failed) 部未达标，可点媒体库右上角失败入口重试"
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
    private func filenameFallbackMetadata(
        for entry: LibraryEntry,
        includeCover: Bool = true) -> MovieMetadata {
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
            coverURL: includeCover
                ? (existingCover ?? panThumb) : nil,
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
    /// 落盘到现有封面缓存（番号键），离线可看。手动匹配条目不覆盖。
    private func applyFilenameFallback(code: String) async {
        guard let index = entryIndex(identityOrCode: code),
              !entries[index].manuallyMatched else { return }
        let metadata = filenameFallbackMetadata(for: entries[index])
        entries[index].metadata = metadata
        entries[index].state = .success
        let identity = entries[index].id
        if let coverURL = metadata.coverURL, !coverURL.isEmpty,
           !CoverCache.shared.hasCachedFile(for: identity) {
            await CoverCache.shared.download(
                urlString: coverURL, code: identity,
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
            let code = Self.filenameTitle(for: file)
            if let index = entries.firstIndex(where: { $0.code == code }) {
                if !entries[index].files.contains(
                    where: { $0.dedupeKey == file.dedupeKey }) {
                    entries[index].files.append(file)
                    changed = true
                }
            } else {
                var entry = LibraryEntry(
                    code: code, files: [file], metadata: nil,
                    state: .pending)
                entry.metadata = filenameFallbackMetadata(for: entry)
                entry.state = .success
                entries.append(entry)
                changed = true
            }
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
                   coverCacheKey: String? = nil) async throws -> MovieMetadata {
        // 同番号单独保留时封面下到条目独立身份键，
        // 不覆盖同番号兄弟条目的封面缓存。
        let coverKey = coverCacheKey ?? code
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
                       urlString: coverURL, code: coverKey,
                       referer: metadata.coverReferer,
                       force: forceCoverDownload) != nil {
                    coverOK = true
                }
                if downloadCovers,
                   let thumbURL = metadata.thumbURL, !thumbURL.isEmpty,
                   await CoverCache.shared.download(
                       urlString: thumbURL,
                       code: CoverCache.thumbCacheKey(for: coverKey),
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
        var apiCandidates: [(identity: String, code: String, lead: String)] = []
        for entry in entries {
            if let onlyCodes, !onlyCodes.contains(entry.code),
               !onlyCodes.contains(entry.id) { continue }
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
                apiCandidates.append((entry.id, entry.code, lead))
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
            var codesByCandidateLead:
                [String: [(identity: String, code: String)]] = [:]
            for candidate in apiCandidates {
                codesByCandidateLead[candidate.lead, default: []]
                    .append((candidate.identity, candidate.code))
            }
            var firstRequest = true
            var stopAPI = false
            for (lead, candidates) in codesByCandidateLead {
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
                    let fresh = try await JavDBAPIClient.shared
                        .scrape(code: candidates[0].code)
                    if fresh.leadActress == lead,
                       let avatarURL = fresh.leadActressAvatarURL,
                       !avatarURL.isEmpty {
                        for candidate in candidates {
                            queueUpdate(code: candidate.identity,
                                        lead: lead,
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
                        for candidate in candidates {
                            queueUpdate(code: candidate.identity,
                                        lead: lead,
                                        markVersion: true)
                        }
                    }
                } catch let error as JavDBAPIError {
                    switch error {
                    case .notFound, .mismatch:
                        for candidate in candidates {
                            queueUpdate(code: candidate.identity,
                                        lead: lead,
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
                    where: { $0.matchesIdentity(code) })
                    ?? updated.firstIndex(where: { $0.code == code }),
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
    func rematchEntry(code: String, newCode rawCode: String,
                      mergePolicy: ManualMergePolicy = .merge) async throws -> String {
        try ensureNotBusyForManualMatch()
        let newCode = Self.formattedManualCode(rawCode)
        guard !newCode.isEmpty else { throw manualError("番号不能为空") }
        guard entryIndex(identityOrCode: code) != nil else {
            throw manualError("条目不存在，请重新扫描")
        }
        isScraping = true
        progressText = "正在按 \(newCode) 重新刮削…"
        defer { isScraping = false }
        // 单独保留同番号：封面下到本条目独立身份键，
        // 本条目还没 entryID 时先生成一个落盘时写入。
        let sourceEntry = entry(code: code)
        let forcedEntryID = mergePolicy == .separate
            && sourceEntry?.entryID == nil
            ? "entry-\(UUID().uuidString)" : nil
        let coverKey = mergePolicy == .separate
            ? (forcedEntryID ?? sourceEntry?.id ?? newCode)
            : newCode
        let metadata = try await scrapeOne(
            code: newCode, forceCoverDownload: true,
            coverCacheKey: coverKey)
        let finalCode = finalizeManualMatch(
            sourceCode: code, unrecognizedFile: nil,
            newCode: newCode, metadata: metadata, reuseOldCover: false,
            mergePolicy: mergePolicy, forcedEntryID: forcedEntryID,
            coverCacheKey: coverKey)
        await syncLeadActressAvatars(onlyCodes: [finalCode])
        progressText = "已手动匹配为 \(newCode)"
        return finalCode
    }

    /// 未识别文件手动填番号刮削：成功后成为手动匹配条目进影片库。
    @discardableResult
    func matchUnrecognizedFile(_ file: VideoFile,
                               newCode rawCode: String,
                               mergePolicy: ManualMergePolicy = .merge) async throws -> String {
        try ensureNotBusyForManualMatch()
        let newCode = Self.formattedManualCode(rawCode)
        guard !newCode.isEmpty else { throw manualError("番号不能为空") }
        isScraping = true
        progressText = "正在按 \(newCode) 刮削…"
        defer { isScraping = false }
        let forcedEntryID = mergePolicy == .separate
            ? "entry-\(UUID().uuidString)" : nil
        let coverKey = forcedEntryID ?? newCode
        let metadata = try await scrapeOne(
            code: newCode, forceCoverDownload: true,
            coverCacheKey: coverKey)
        let finalCode = finalizeManualMatch(
            sourceCode: nil, unrecognizedFile: file,
            newCode: newCode, metadata: metadata, reuseOldCover: false,
            mergePolicy: mergePolicy, forcedEntryID: forcedEntryID,
            coverCacheKey: coverKey)
        await syncLeadActressAvatars(onlyCodes: [finalCode])
        progressText = "已手动匹配为 \(finalCode)"
        return finalCode
    }

    /// 手动编辑保存（条目）：标题/女优/封面 URL 由用户填写确认。
    /// 封面 URL 非空时强制下载校验，下载失败不保存；为空则沿用原封面。
    @discardableResult
    func saveManualEntry(code: String, newCode rawCode: String, title: String,
                         actresses: [String],
                         coverURLString: String,
                         mergePolicy: ManualMergePolicy = .merge) async throws -> String {
        try ensureNotBusyForManualMatch()
        guard let entry = entry(code: code) else {
            throw manualError("条目不存在，请重新扫描")
        }
        let forcedEntryID = mergePolicy == .separate
            && entry.entryID == nil
            ? "entry-\(UUID().uuidString)" : nil
        let coverKey = mergePolicy == .separate
            ? (forcedEntryID ?? entry.id)
            : Self.formattedManualCode(rawCode)
        let metadata = try await buildManualMetadata(
            rawCode: rawCode, title: title, actresses: actresses,
            coverURLString: coverURLString, existing: entry.metadata,
            coverCacheKey: coverKey)
        let finalCode = finalizeManualMatch(
            sourceCode: code, unrecognizedFile: nil,
            newCode: metadata.code, metadata: metadata,
            reuseOldCover: coverURLString.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty,
            mergePolicy: mergePolicy, forcedEntryID: forcedEntryID,
            coverCacheKey: coverKey)
        applyManualLeadFromEdit(code: finalCode, actresses: actresses)
        progressText = "已保存手动匹配 \(metadata.code)"
        return finalCode
    }

    /// 手动匹配页填写的第一位女优即手动主演：
    /// 同步/核对刮削不覆盖；清空则解除手动主演。
    private func applyManualLeadFromEdit(code: String,
                                         actresses: [String]) {
        let lead = actresses.first?.trimmingCharacters(
            in: .whitespacesAndNewlines) ?? ""
        if lead.isEmpty {
            if let index = entryIndex(identityOrCode: code) {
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
                                    coverURLString: String,
                                    mergePolicy: ManualMergePolicy = .merge) async throws -> String {
        try ensureNotBusyForManualMatch()
        let forcedEntryID = mergePolicy == .separate
            ? "entry-\(UUID().uuidString)" : nil
        let coverKey = forcedEntryID
            ?? Self.formattedManualCode(rawCode)
        let metadata = try await buildManualMetadata(
            rawCode: rawCode, title: title, actresses: actresses,
            coverURLString: coverURLString, existing: nil,
            coverCacheKey: coverKey)
        let finalCode = finalizeManualMatch(
            sourceCode: nil, unrecognizedFile: file,
            newCode: metadata.code, metadata: metadata, reuseOldCover: false,
            mergePolicy: mergePolicy, forcedEntryID: forcedEntryID,
            coverCacheKey: coverKey)
        progressText = "已保存手动匹配 \(finalCode)"
        return finalCode
    }

    /// 组装手动元数据：保留原有发行日期/片商等字段，只覆盖用户改的项；
    /// 封面 URL 非空时先强制下载校验（按新番号缓存），失败抛错不保存。
    private func buildManualMetadata(rawCode: String, title: String,
                                     actresses: [String], coverURLString: String,
                                     existing: MovieMetadata?,
                                     coverCacheKey: String? = nil) async throws -> MovieMetadata {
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
            let coverKey = coverCacheKey ?? newCode
            guard CoverCache.normalizedURL(cover) != nil,
                  await CoverCache.shared.download(
                      urlString: cover, code: coverKey, force: true) != nil else {
                throw manualError("封面下载失败，请检查图片 URL 和 VPN 后重试")
            }
            metadata.coverURL = cover
            // 手动封面即发售封面，海报墙不再优先旧竖版图。
            metadata.thumbURL = nil
            CoverCache.shared.remove(
                code: CoverCache.thumbCacheKey(for: coverKey))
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
                                     reuseOldCover: Bool,
                                     mergePolicy: ManualMergePolicy = .merge,
                                     forcedEntryID: String? = nil,
                                     coverCacheKey: String? = nil) -> String {
        var metadata = metadata
        let sourceEntry = sourceCode.flatMap { code in
            entry(code: code)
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

        // 返回值是最终条目身份键（entryID 或番号），
        // 详情页据此定位；展示番号用 metadata.code。
        let finalCode: String
        if mergePolicy == .merge,
           let existingIndex = entries.firstIndex(where: {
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
            entries[existingIndex].isCheckExtracted = nil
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
                  let index = entryIndex(identityOrCode: sourceCode) {
            // 单独保留同番号：先写入独立 entryID，
            // 列表/进度/封面缓存与同番号兄弟条目分开。
            if let forcedEntryID, entries[index].entryID == nil {
                entries[index].entryID = forcedEntryID
            }
            entries[index].code = newCode
            finalCode = entries[index].id
            entries[index].metadata = metadata
            entries[index].state = state
            entries[index].isManuallyMatched = true
            entries[index].isCheckExtracted = nil
        } else {
            finalCode = forcedEntryID ?? newCode
            entries.append(LibraryEntry(
                entryID: forcedEntryID,
                code: newCode, files: files, metadata: metadata,
                state: state, isManuallyMatched: true))
        }
        if let unrecognizedFile {
            unrecognizedFiles.removeAll { $0.id == unrecognizedFile.id }
        }
        entries.sort { $0.code < $1.code }

        // 封面缓存迁移：刮削/手动下载的封面按 newCode 缓存，
        // 复制到最终条目身份键；沿用原封面时从来源身份复制。
        let downloadedCoverKey = coverCacheKey ?? newCode
        if downloadedCoverKey != finalCode {
            CoverCache.shared.copy(from: downloadedCoverKey,
                                    to: finalCode)
            CoverCache.shared.copy(
                from: CoverCache.thumbCacheKey(
                    for: downloadedCoverKey),
                to: CoverCache.thumbCacheKey(for: finalCode))
        }
        if reuseOldCover, let sourceCode, sourceCode != finalCode,
                  CoverCache.shared.cachedData(for: finalCode) == nil {
            CoverCache.shared.copy(from: sourceCode, to: finalCode)
            CoverCache.shared.copy(
                from: CoverCache.thumbCacheKey(for: sourceCode),
                to: CoverCache.thumbCacheKey(for: finalCode))
        }
        if let sourceCode, sourceCode != finalCode {
            // 115/视频帧主封面缓存跟随条目迁移到最终身份。
            CoverCache.shared.copy(
                from: CoverCache.pan115CacheKey(for: sourceCode),
                to: CoverCache.pan115CacheKey(for: finalCode))
            CoverCache.shared.copy(
                from: CoverCache.frameCacheKey(for: sourceCode),
                to: CoverCache.frameCacheKey(for: finalCode))
            // 来源身份已无条目使用时才清理旧缓存，避免误删
            // 同番号兄弟条目共用的真番号缓存。
            let sourceStillUsed = entries.contains {
                $0.id == sourceCode || $0.code == sourceCode
            }
            if !sourceStillUsed {
                CoverCache.shared.remove(code: sourceCode)
                CoverCache.shared.remove(
                    code: CoverCache.thumbCacheKey(for: sourceCode))
                CoverCache.shared.remove(
                    code: CoverCache.pan115CacheKey(for: sourceCode))
                CoverCache.shared.remove(
                    code: CoverCache.frameCacheKey(for: sourceCode))
            }
            // 播放进度跟随条目迁移到最终身份，已有不覆盖。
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
        normalizeDuplicateEntryIDs()
    }

    /// 旧拆分条目撞身份补号：同番号拆开的条目若
    /// entryID 为 nil 或重复，id（entryID ?? code）会
    /// 撞在一起，网格把两部认成一部——格子变空、
    /// 全选数量少于总数。启动时用与备份完全相同的
    /// 确定性派生给撞号的后续条目补唯一 entryID，
    /// 本地身份与备份身份对齐，恢复不重复建。
    /// 只动 id 真的变化的条目：封面缓存（原图/竖版/
    /// 115 主封面/高清帧）与播放进度复制到新身份
    /// 名下（目标已有则不覆盖，旧的留给保留原身份
    /// 的那部）；条目总数、文件、元数据、文件夹、
    /// 归类一概不动，不删不合并。
    private func normalizeDuplicateEntryIDs() {
        var seen = Set<String>()
        var hasDuplicate = false
        for entry in entries {
            if !seen.insert(entry.id).inserted {
                hasDuplicate = true
                break
            }
        }
        guard hasDuplicate else { return }
        let normalized = Self.entriesWithUniqueBackupIDs(entries)
        var updated = entries
        var changed = false
        for index in entries.indices {
            let oldID = entries[index].id
            let newID = normalized[index].id
            guard newID != oldID else { continue }
            updated[index].entryID = normalized[index].entryID
            changed = true
            // 封面缓存跟身份走：四种键都复制一份到新
            // 身份名下，目标已有文件不覆盖（那是另一部
            // 自己的封面）。高清帧只有本地一份，必须搬。
            let keyPairs = [
                (oldID, newID),
                (CoverCache.thumbCacheKey(for: oldID),
                 CoverCache.thumbCacheKey(for: newID)),
                (CoverCache.pan115CacheKey(for: oldID),
                 CoverCache.pan115CacheKey(for: newID)),
                (CoverCache.frameCacheKey(for: oldID),
                 CoverCache.frameCacheKey(for: newID)),
            ]
            for (sourceKey, targetKey) in keyPairs
            where !CoverCache.shared.hasCachedFile(for: targetKey) {
                CoverCache.shared.copy(from: sourceKey, to: targetKey)
            }
            // 播放进度复制一份到新身份（旧的保留，
            // 保留原身份的那部进度不变）。
            if playbackProgressByCode[newID] == nil,
               let progress = playbackProgressByCode[oldID] {
                playbackProgressByCode[newID] = progress
            }
        }
        guard changed else { return }
        entries = updated
        saveCache()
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

    /// 本地封面缓存是否可用：文件存在且文件头是有效图片
    /// （含旧 XOR 包装）。批量补封面资格判定用，只读头。
    func hasUsableCachedFile(for code: String) -> Bool {
        let url = code.hasPrefix("custom-avatar-")
            ? customAvatarFileURL(for: code) : fileURL(for: code)
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? handle.close() }
        guard let head = (try? handle.read(upToCount: 16)) ?? nil,
              !head.isEmpty else { return false }
        return Self.isImageData(head)
            || Self.decodeImagePayload(head) != nil
    }

    // MARK: 自定义演员头像（独立目录，清封面缓存不误删）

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

    /// 复制一份封面缓存到另一键（真番号键 -> 身份键）。
    func copy(from sourceCode: String, to targetCode: String) {
        guard sourceCode != targetCode else { return }
        let fm = FileManager.default
        let source = fileURL(for: sourceCode)
        let target = fileURL(for: targetCode)
        guard fm.fileExists(atPath: source.path) else { return }
        try? fm.removeItem(at: target)
        try? fm.copyItem(at: source, to: target)
    }

    func cachedData(for code: String) -> Data? {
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
