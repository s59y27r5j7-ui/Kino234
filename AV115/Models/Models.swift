import Foundation

/// 115 网盘中的一个条目（文件或文件夹）。
struct DriveItem: Identifiable, Hashable {
    /// 文件 id；文件夹通常没有 fid，此时用 cid 充当 id。
    var id: String { fid.isEmpty ? "dir-\(cid)" : fid }
    let fid: String
    /// 目录 id：文件夹自身 id，或文件所属目录 id。
    let cid: String
    let name: String
    let size: Int64
    let pickcode: String
    let isDirectory: Bool
    /// 接口单独返回的扩展名（aps 列表的 e/te 字段），名字里没有扩展名时兜底。
    var ext: String = ""
    /// 修改时间（列表接口 t 等时间字段解析，解析不到为 nil，导入页不显示日期）。
    var modifiedAt: Date? = nil
    /// 115 网盘为文件生成的封面/缩略图 URL（列表接口 u/thumb 等字段），
    /// 刮削不到封面时作兜底封面；文件夹/接口未返回时为 nil。
    var thumbURL: String? = nil

    /// 复用格式化器：列表每行渲染都新建 DateFormatter 很贵，
    /// 长列表滚动时会明显掉帧。仅在主线程 UI 渲染时使用。
    private static let modifiedFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    var modifiedText: String? {
        guard let modifiedAt else { return nil }
        return Self.modifiedFormatter.string(from: modifiedAt)
    }

    var fileExtension: String {
        let fromName = (name as NSString).pathExtension.lowercased()
        if !fromName.isEmpty { return fromName }
        return ext.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }

    var isVideo: Bool {
        !isDirectory && VideoFile.videoExtensions.contains(fileExtension)
    }

    var isSubtitle: Bool {
        !isDirectory && SubtitleFile.extensions.contains(fileExtension)
    }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

/// 扫描到的一个视频文件（可能与多个文件共享同一番号）。
struct VideoFile: Identifiable, Codable, Hashable {
    /// 扫描纳入的主流视频格式（含 ISO 光盘镜像）。
    /// 播放路由：mp4/mov/m4v 走 AVPlayer，其余走 VLC 内核（libVLC 全格式）。
    static let videoExtensions: Set<String> = [
        "mp4", "mkv", "avi", "mov", "m4v", "ts", "m2ts", "mts", "wmv",
        "flv", "rmvb", "rm", "webm", "iso", "vob", "mpg", "mpeg",
        "3gp", "asf", "divx", "f4v", "ogv", "m2v", "mxf"
    ]

    var id: String { fid.isEmpty ? pickcode : fid }
    /// 增量导入去重键：同一文件重复导入不重复入库。
    /// pickcode 是 115 文件的稳定提取码，优先用它；缺失时退回 fid。
    var dedupeKey: String { pickcode.isEmpty ? "fid:\(fid)" : "pc:\(pickcode)" }
    let fid: String
    let name: String
    let size: Int64
    let pickcode: String
    /// 从文件名提取的番号（已规范化），提取不到为 nil。
    let code: String?
    /// 文件所在目录 id（扫描时记录，播放页据此找同目录外挂字幕）。
    /// 旧缓存无此字段，Optional 保证兼容解码；重扫后补齐。
    var parentCID: String? = nil
    /// 115 生成的封面/缩略图 URL（导入时从列表接口带入并持久化）。
    /// 旧缓存无此字段，Optional 兼容解码；重扫后补齐。
    var thumbURL: String? = nil
    /// 最近一次扫描到本文件的导入根目录 cid：重复扫描同一
    /// 目录时据此同步清理 115 里已不存在的记录（子文件夹
    /// 被删时其 cid 不再出现在扫描结果里，只能靠根目录
    /// 归属判断）。旧缓存无此字段，Optional 兼容解码，
    /// 重扫后补齐；此前靠 parentCID 是否在本次扫描目录
    /// 集合内兜底判断。
    var lastScanRootCID: String? = nil
    /// 导入时匹配到的同名外挂字幕（同目录/子目录递归收集，
    /// 按同名与语言后缀匹配）。播放时自动加载第一份
    /// （中文优先排序），其余在字幕面板可选。旧缓存无此
    /// 字段，Optional 兼容解码；重扫后补齐。
    var subtitles: [SubtitleFile]? = nil

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    var fileExtension: String {
        (name as NSString).pathExtension.lowercased()
    }

    /// AVPlayer 原生能播的容器（编码还需 H.264/HEVC + AAC 等，见 README）。
    static let avPlayerExtensions: Set<String> = ["mp4", "mov", "m4v"]

    var isPlayableByAVPlayer: Bool {
        Self.avPlayerExtensions.contains(fileExtension)
    }
}

/// 导入时收集到的一份外挂字幕文件（115 网盘文件，
/// 播放时按 pickcode 下载解析，不下载存本地）。
struct SubtitleFile: Identifiable, Codable, Hashable {
    /// 与播放页字幕解析器一致的支持格式。
    static let extensions: Set<String> = [
        "srt", "ass", "ssa", "vtt", "sbv", "sub",
        "ttml", "dfxp", "smi", "sami", "lrc", "mpl2"
    ]

    var id: String { fid.isEmpty ? pickcode : fid }
    var dedupeKey: String { pickcode.isEmpty ? "fid:\(fid)" : "pc:\(pickcode)" }
    let fid: String
    let name: String
    let pickcode: String
    /// 字幕所在目录 id（同步清理/匹配范围判断用）。
    var parentCID: String? = nil
    /// 最近一次扫描到本字幕的导入根目录 cid（同步清理用）。
    var lastScanRootCID: String? = nil

    var fileExtension: String {
        (name as NSString).pathExtension.lowercased()
    }
}

/// 导入模式：导入前整批选一次。
/// - scrape：现有流程，JavDB 刮削（刮不到落文件名兜底）。
/// - frameCover：不刮削，导入后逐个截高清帧作封面，
///   条目以文件名兜底进未归类，之后可手动匹配/重刮。
enum ImportMode {
    case scrape
    case frameCover
}

/// 播放进度（按番号保存，续播用）。
struct PlaybackProgress: Codable, Hashable {
    var code: String
    /// 上次播放的文件 id（VideoFile.id），多分集时据此找文件。
    var fileID: String
    var fileName: String
    /// 已播放秒数。
    var position: Double
    /// 总时长秒数，未知为 0。
    var duration: Double
    var updatedAt: Date

    /// 0~1 的进度比例，时长未知时为 nil。
    var fraction: Double? {
        guard duration > 0 else { return nil }
        return min(max(position / duration, 0), 1)
    }

    var positionText: String { Self.formatTime(position) }
    var durationText: String { Self.formatTime(duration) }

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600, m = (total % 3600) / 60, sec = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, sec)
            : String(format: "%d:%02d", m, sec)
    }
}

/// 从 JavDB 刮削到的影片信息。
struct MovieMetadata: Codable, Hashable {
    var code: String
    var title: String
    var coverURL: String?
    var thumbURL: String? = nil
    var actresses: [String]
    var releaseDate: String?
    var duration: String?
    var maker: String?
    var series: String?
    var tags: [String]
    var rating: String?
    var detailURL: String?
    var scrapedAt: Date
    /// 刮削来源（JavDB / JavBus / R18.dev / FANZA / MGStage 等）。旧缓存无此字段。
    var source: String? = nil
    /// 封面防盗链 Referer（JavBus 等需要同源 Referer 才能下封面）。
    var coverReferer: String? = nil
    /// 主演女优头像 URL（JavDB actors 的 avatar_url）。旧缓存无此字段，
    /// Optional 兼容解码；无头像时女优页显示首字母占位。
    var leadActressAvatarURL: String? = nil
    /// 演员信息校验版本：1 = 主演大头照已同步（或已尝试取过）。
    /// 旧缓存无此字段（nil）；只在用户手动刮削时顺带同步大头照
    /// （见 LibraryStore.syncLeadActressAvatars），启动不偷跑、
    /// 不整部重刮，其余元数据不动。
    var actressInfoVersion: Int? = nil

    /// 文件名兜底条目的来源标记：导入后刮削不到时标题直接用
    /// 视频文件名、封面用 115 生成图（无则占位），条目正常进
    /// 媒体库可播放；之后手动/自动重刮成功会覆盖本标记。
    static let filenameFallbackSource = "文件名（未刮削）"

    var isFilenameFallback: Bool {
        source == Self.filenameFallbackSource
    }

    /// 主演女优：女优列表的第一个非空名字。
    /// 分类、详情、海报与搜索统一只认主演；数据源混入的男优/导演等
    /// 其他演员不进分类。已缓存的旧数据同样按此规则取第一个，
    /// 无需重新刮削。
    var leadActress: String? {
        actresses
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }
}

enum ScrapeState: Codable, Equatable {
    case pending
    case success
    case failed(String)
}

/// 海报墙中的一条：一个番号 + 对应文件 + 刮削结果。
struct LibraryEntry: Identifiable, Codable, Equatable {
    var id: String { code }
    /// 番号（用户可在「修改匹配」里改，故为 var）。
    var code: String
    var files: [VideoFile]
    var metadata: MovieMetadata?
    var state: ScrapeState
    /// 用户手动匹配标记。旧缓存无此字段，Optional 保证兼容解码。
    /// 手动条目重新扫描时按文件 id 找回、不被自动刮削覆盖。
    var isManuallyMatched: Bool? = nil
    /// 用户手动选定的主封面来源文件 id（VideoFile.id）：非 nil 时
    /// 以该文件在 115 生成的封面/缩略图（VideoFile.thumbURL）
    /// 作为主封面，列表海报、详情头图、最近观看都优先显示它；
    /// nil 表示用刮削封面。旧缓存无此字段，Optional 兼容解码。
    var preferredPan115CoverFileID: String? = nil
    /// 视频帧主封面来源文件 id（VideoFile.id）：115 生成封面
    /// 读不到时，用户手动读取会截该文件一帧存本地作主封面
    /// （CoverCache.frameCacheKey，持久目录，重启/覆盖安装
    /// 不丢）。与 preferredPan115CoverFileID 互斥：选任一
    /// 来源都会清掉另一个，切回刮削封面两者都清。旧缓存无
    /// 此字段，Optional 兼容解码。
    var frameCoverFileID: String? = nil
    /// 未归类本地文件夹 id（UncategorizedFolder.id）：用户在
    /// 「未归类」页新建文件夹后批量移动进来时写入；nil 表示
    /// 未分组。只是本地归类标记，不动 115 源文件与刮削数据。
    /// 旧缓存无此字段，Optional 兼容解码。
    var uncategorizedFolderID: String? = nil
    /// 播放时发现带内嵌字幕轨的标记：导入时无法预知内嵌轨，
    /// 首次播放探测到字幕轨后写入补标。旧缓存无此字段，
    /// Optional 兼容解码。
    var hasEmbeddedSubtitles: Bool? = nil
    /// 用户手动选定/批量修改的主演女优。
    /// 非 nil 时分类、搜索、详情主演统一以它为准（保存时
    /// 同时把该名字移到 metadata.actresses 第一位，旧逻辑
    /// 自动生效）；同步数据包与核对刮削不覆盖它。
    /// 旧缓存无此字段，Optional 兼容解码。
    var manualLeadActress: String? = nil
    /// 手动主演最后修改时间（备份合并判断用）。旧缓存无此字段。
    var manualLeadActressUpdatedAt: Date? = nil
    /// 多女主主演员是否已由用户选定/跳过确认：
    /// true 后重新刮削不再重复弹窗。旧缓存无此字段。
    var leadActressConfirmed: Bool? = nil
    /// 用户手动「演员归类」的目标演员：非 nil
    /// 时女优分类以它为准，条目从未归类/未识别与原本地
    /// 文件夹移出（归类时清 uncategorizedFolderID），重新
    /// 扫描/刮削不覆盖。与 manualLeadActress 分开：「只归类
    /// 不改名」时分类归目标演员、详情主演名保持原样；
    /// 「归类并改名」时两者同为目标演员。旧缓存无此字段，
    /// Optional 兼容解码，3900 部旧数据无损迁移。
    var manualCategoryActress: String? = nil
    /// 手动归类最后修改时间（备份合并判断用）。旧缓存无此字段。
    var manualCategoryUpdatedAt: Date? = nil
    /// 同名检测时用户勾选 2+ 个前七位相同文件而强制
    /// 合并成的条目键（如 DLDSS-5）。这类条目不按该键
    /// 刮削，以文件名兜底信息显示，详情里列全部勾选文件。
    /// 旧缓存无此字段，Optional 兼容解码。
    var duplicateGroupKey: String? = nil

    /// 女优分类归属：手动归类优先，其次实际主演。
    var effectiveCategoryActress: String? {
        if let category = manualCategoryActress?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !category.isEmpty {
            return category
        }
        return effectiveLeadActress
    }

    /// 实际主演：手动主演优先，其次刮削名单第一位。
    var effectiveLeadActress: String? {
        if let manual = manualLeadActress?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !manual.isEmpty {
            return manual
        }
        return metadata?.leadActress
    }

    /// 「有字幕」标签名（类型分类胶囊与海报角标共用）。
    static let subtitleTagName = "有字幕"

    /// 是否有字幕：任一文件匹配到外挂字幕（导入时同名匹配
    /// 写入 VideoFile.subtitles），或播放时发现内嵌字幕轨
    /// 已补标。内嵌轨导入时未知、未播放过的不算。
    var hasSubtitles: Bool {
        if hasEmbeddedSubtitles == true { return true }
        return files.contains { !($0.subtitles ?? []).isEmpty }
    }

    var manuallyMatched: Bool { isManuallyMatched == true }

    /// 已识别：刮削成功且有真实元数据（非文件名兜底）。
    /// 手动匹配成功（source=手动匹配、state=.success）也算
    /// 已识别。文件名兜底（未刮削/刮削失败落兜底）、
    /// pending、failed、无 metadata 均为未识别，进「未归类」。
    var isIdentified: Bool {
        if duplicateGroupKey != nil, !files.isEmpty {
            return true
        }
        // 手动演员归类过的视为已识别：从未归类/未识别移出，
        // 即使原是文件名兜底或刮削未达标、之后重刮失败，
        // 归类不弹回。
        if let category = manualCategoryActress?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !category.isEmpty {
            return true
        }
        guard case .success = state, let metadata else { return false }
        if metadata.isFilenameFallback { return false }
        // 刮到信息但女优识别不到的进未识别（未归类），
        // 不算识别成功；用户手动定过主演的算已识别。
        return effectiveLeadActress != nil
    }

    /// 带 115 生成封面的文件（详情/修改匹配里供用户选主封面）。
    var filesWithPan115Cover: [VideoFile] {
        files.filter { !($0.thumbURL ?? "").isEmpty }
    }

    /// 用户选定的 115 主封面 URL；未选、文件已被移除或该文件
    /// 没有 115 封面时为 nil（自动回退刮削封面，偏好保留，
    /// 重新导入同文件补齐封面后自动恢复）。
    var pan115CoverURL: String? {
        guard let fileID = preferredPan115CoverFileID,
              let file = files.first(where: { $0.id == fileID }),
              let thumb = file.thumbURL, !thumb.isEmpty
        else { return nil }
        return thumb
    }

    var usesPan115Cover: Bool { pan115CoverURL != nil }

    /// 是否以本地截取的视频帧为主封面（帧图只在本地缓存，
    /// 没有远程 URL，显示层按 frameCacheKey 读本地文件）。
    var usesFrameCover: Bool {
        guard let fileID = frameCoverFileID else { return false }
        return files.contains { $0.id == fileID }
    }

    var displayTitle: String {
        if let metadata: MovieMetadata = metadata {
            return metadata.title
        }
        if let firstFile: VideoFile = files.first {
            return firstFile.name
        }
        return code
    }

    /// 主封面 URL（详情头图/最近观看用）：用户选了 115 文件
    /// 生成封面时优先用它；视频帧主封面只有本地图、URL 为
    /// nil（显示层按 mainCoverCacheKey 读本地缓存）；否则用
    /// 刮削发售封面。
    var coverURL: String? {
        if let panCover = pan115CoverURL { return panCover }
        if usesFrameCover { return nil }
        guard let metadata: MovieMetadata = metadata else { return nil }
        return metadata.coverURL
    }

    /// 主封面缓存键：115 主封面、视频帧封面与刮削封面分开
    /// 缓存，切换主封面来源时互不冒充、切回刮削封面不用
    /// 重新下载。
    var mainCoverCacheKey: String {
        if usesPan115Cover { return CoverCache.pan115CacheKey(for: code) }
        if usesFrameCover { return CoverCache.frameCacheKey(for: code) }
        return code
    }

    /// 海报墙用图：优先竖版正面封面 thumb_url，裁切填满竖版格子
    /// （横版发售封面在竖格里会上下大黑边、图很小）；无竖版图时
    /// 用发售封面，显示层裁右半正面区域填充。详情页仍完整显示
    /// 发售封面（coverURL）。
    var posterURL: String? {
        if let panCover = pan115CoverURL { return panCover }
        // 视频帧主封面只有本地图，URL 为 nil，靠缓存键显示。
        if usesFrameCover { return nil }
        guard let metadata: MovieMetadata = metadata else { return nil }
        if let thumb = metadata.thumbURL, !thumb.isEmpty { return thumb }
        return metadata.coverURL
    }

    /// 海报图缓存键：115 主封面、视频帧封面、竖版图与发售
    /// 封面分开缓存。
    var posterCacheKey: String {
        if usesPan115Cover { return CoverCache.pan115CacheKey(for: code) }
        if usesFrameCover { return CoverCache.frameCacheKey(for: code) }
        if let thumb = metadata?.thumbURL, !thumb.isEmpty {
            return CoverCache.thumbCacheKey(for: code)
        }
        return code
    }

    /// 海报图是否来自横版发售封面（需裁右半正面填充竖格）。
    /// 115 生成图是视频画面截图，不裁右半。
    var posterNeedsRightHalfCrop: Bool {
        if usesPan115Cover || usesFrameCover { return false }
        if metadata?.isFilenameFallback == true { return false }
        let thumb = metadata?.thumbURL ?? ""
        return thumb.isEmpty
    }

    /// 影片库可见条件：刮削成功、元数据番号与文件番号归一化一致、且有封面。
    /// 失败/待刮削/番号不一致/无封面的条目只出现在「失败」页，不进影片库。
    /// 用户手动匹配确认过的条目视为番号已确认，只要求有封面。
    var isLibraryVisible: Bool {
        if duplicateGroupKey != nil, !files.isEmpty {
            return true
        }
        // 手动归类过的恒可见：保证出现在目标演员名下，
        // 不因无封面/番号不一致/重刮状态被藏回失败页。
        if let category = manualCategoryActress?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !category.isEmpty {
            return true
        }
        guard case .success = state else { return false }
        // 用户已选 115/视频帧主封面：封面条件已满足，只看番号
        // 是否确认。
        if usesPan115Cover || usesFrameCover {
            guard let metadata else { return true }
            if metadata.isFilenameFallback || manuallyMatched { return true }
            return CodeExtractor.normalizeKey(metadata.code)
                == CodeExtractor.normalizeKey(code)
        }
        guard let metadata else { return false }
        if metadata.isFilenameFallback { return true }
        let cover = metadata.coverURL ?? ""
        let thumb = metadata.thumbURL ?? ""
        guard !cover.isEmpty || !thumb.isEmpty else { return false }
        if manuallyMatched { return true }
        return CodeExtractor.normalizeKey(metadata.code)
            == CodeExtractor.normalizeKey(code)
    }

    /// JavDB 详情页 URL 字符串。
    var detailURLString: String? {
        guard let metadata: MovieMetadata = metadata else { return nil }
        return metadata.detailURL
    }

    /// 优先播放的文件：先挑 AVPlayer 能播的格式，再退回第一个文件
    /// （退回时播放页会给出格式不支持的明确提示）。
    var preferredPlayableFile: VideoFile? {
        files.first(where: { $0.isPlayableByAVPlayer }) ?? files.first
    }
}

/// 未归类本地文件夹（用户在「未归类」页新建，持久化保存）。
/// 只做本地归类：删文件夹只把影片移回未分组，不删影片，
/// 更不动 115 网盘源文件。
struct UncategorizedFolder: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var createdAt: Date
    /// 父文件夹 id（UncategorizedFolder.id）：nil 为顶层，
    /// 非 nil 为该文件夹的子文件夹，可多级嵌套。只是
    /// 本地归类层级，不动 115 源文件。旧缓存无此字段，
    /// Optional 兼容解码（全部视为顶层）。
    var parentID: String? = nil
}

/// 已导入文件夹记录（网盘导入页「已导入」标签，持久化保存）。
struct ImportedFolderRecord: Codable, Hashable {
    var cid: String
    var name: String
    var importedAt: Date
    /// 父目录 cid（扫描时记录，递归统计主/子文件夹
    /// 已导入数量用）。旧缓存无此字段。
    var parentCID: String? = nil
    /// 最近一次递归扫描到的视频总数（含全部子文件夹）。
    /// 旧缓存无此字段，徽标退回旧逻辑。
    var totalVideoCount: Int? = nil
    /// 最近一次扫描后该目录递归范围内已在库的视频数。
    /// 显示时还会按当前库动态复算，此字段作兜底。
    var importedVideoCount: Int? = nil
}

/// 演员分类：女优（默认）/ 女演员。用户编辑头像后
/// 首次选择，或长按卡片改分类；未选过的一律在女优页。
enum ActressProfileCategory: String, Codable, CaseIterable,
                             Identifiable {
    case actress = "女优"
    case performer = "女演员"
    var id: String { rawValue }
    var title: String { rawValue }
}

/// 演员档案：按分类演员名（effectiveCategoryActress）
/// 精确键控。保存分类、是否已由用户选过分类、自定义
/// 头像文件键。旧缓存无档案时全部默认女优、无自定义头像。
struct ActressProfile: Codable, Hashable, Identifiable {
    var name: String
    var category: ActressProfileCategory = .actress
    var categoryChosen: Bool = false
    /// 自定义头像文件键（CoverCache 自定义头像目录内
    /// 文件名去 .jpg，形如 custom-avatar-<uuid>）。
    var customAvatarKey: String? = nil
    var updatedAt: Date = Date()
    var id: String { name }
}

/// 本地缓存文件结构。
struct LibraryCache: Codable {
    var entries: [LibraryEntry]
    var unrecognizedFiles: [VideoFile]
    var lastScanRootName: String?
    var lastScanDate: Date?
    /// 按番号保存的播放进度。旧缓存没有此字段，Optional 保证兼容解码。
    var playbackProgress: [String: PlaybackProgress]?
    /// 已导入文件夹记录。旧缓存没有此字段，Optional 保证兼容解码。
    var importedFolders: [ImportedFolderRecord]?
    /// 未归类本地文件夹。旧缓存没有此字段，Optional 保证兼容解码。
    var uncategorizedFolders: [UncategorizedFolder]?
    /// 导入时收集到但没匹配上任何视频的字幕：保留记录，
    /// 播放页字幕面板里可手动挂载对应。旧缓存没有此字段，
    /// Optional 保证兼容解码。
    var unmatchedSubtitles: [SubtitleFile]?
    /// 演员档案（分类 + 自定义头像键），按演员名键控。
    /// 旧缓存没有此字段，Optional 保证兼容解码。
    var actressProfiles: [String: ActressProfile]? = nil
}

/// 双/多女主待选主演员：刮削后排队弹窗，
/// 用户选定后按所选主演归类；跳过暂用第一位。
struct LeadActressChoice: Identifiable, Equatable {
    var id: String { code }
    var code: String
    var title: String
    var actresses: [String]
}

/// 网盘目录直属视频/字幕已导入计数。
struct FolderImportCount: Equatable {
    var imported: Int
    var total: Int
}

/// 演员归类进行中状态：多选页点「演员归类」后
/// 切女优页选演员，勾选与来源页保留在各页本地状态里，
/// 这里只记所选番号、来源标签与来源页令牌。取消回来源
/// 标签勾选 intact；成功回来源页清勾选并弹提示。
struct PendingClassification: Equatable {
    var codes: Set<String>
    var sourceTab: Int
    var sourceToken: UUID
}

/// 演员归类完成通知：来源多选页凭令牌认领，清勾选+提示。
struct ClassificationCompletion: Equatable {
    var token: UUID
    var message: String
}

/// 每页排序偏好的 UserDefaults 存储。键形如
/// `sortOrder.recognized`，值是 LibrarySortOrder 的
/// rawValue。备份导出/整库恢复共用这里的快照与替换，
/// 避免各处硬编码前缀导致恢复时漏清旧排序。
enum LibrarySortPreferenceStore {
    static let defaultsPrefix = "sortOrder."
    static let validRawValues: Set<String> = [
        "recentlyAdded", "releaseDate", "rating", "code"
    ]

    /// 当前全部每页排序（页键 -> rawValue）。
    /// 只收合法值；非法旧值不进备份，恢复后该页
    /// 回到默认添加时间。
    static func snapshot() -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in UserDefaults.standard
            .dictionaryRepresentation() {
            guard key.hasPrefix(defaultsPrefix),
                  let raw = value as? String,
                  validRawValues.contains(raw) else { continue }
            let pageKey = String(key.dropFirst(defaultsPrefix.count))
            if !pageKey.isEmpty {
                result[pageKey] = raw
            }
        }
        return result
    }

    /// 整库恢复时以备份为准替换全部排序偏好：
    /// 先删光现有 sortOrder.*，再写入备份里的。
    /// 备份没有的页面恢复后用默认添加时间。
    /// 只动排序键，不碰账号、隐私开关等其他 defaults。
    static func replace(with preferences: [String: String]) {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(defaultsPrefix) {
            defaults.removeObject(forKey: key)
        }
        for (pageKey, raw) in preferences
        where !pageKey.isEmpty && validRawValues.contains(raw) {
            defaults.set(raw, forKey: defaultsPrefix + pageKey)
        }
    }
}
