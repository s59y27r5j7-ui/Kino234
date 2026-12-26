import Foundation

/// 手动匹配撞上已有同番号条目时的处理方式，由用户在
/// 「修改匹配」页弹窗选择，不再静默自动合并。
enum ManualMergePolicy {
    case merge
    case separate
}

/// 演员核对页导入结果：选中的不同视频最终都在未归类，
/// 一文件一条；分类计数互斥，总和等于 total。
struct ActressCheckImportSummary {
    var total = 0
    /// 从多文件归类条目里摘出的。
    var extracted = 0
    /// 本来单独已识别/已归类，按查重结果降回未归类的。
    var demoted = 0
    /// 本来就在未归类单独一条，保持一条不重复建。
    var alreadyUncategorized = 0
    /// 网盘新文件新建未归类条目的。
    var created = 0

    var message: String {
        var parts: [String] = []
        if extracted > 0 { parts.append("摘出 \(extracted) 个") }
        if demoted > 0 { parts.append("降回未归类 \(demoted) 个") }
        if created > 0 { parts.append("新导入 \(created) 个") }
        if alreadyUncategorized > 0 {
            parts.append("已在未归类 \(alreadyUncategorized) 个")
        }
        let detail = parts.isEmpty ? "" : "（\(parts.joined(separator: "，"))）"
        return "核对导入完成：\(total) 个视频已在未归类\(detail)。"
    }
}

enum ActressCheckError: LocalizedError {
    case busy
    case notLoggedIn
    case noVideos
    case entryMissing
    case fileMissing
    case sameEntry

    var errorDescription: String? {
        switch self {
        case .busy:
            return "正在导入/刮削/备份，等完成后再核对导入。"
        case .notLoggedIn:
            return "未登录 115，请先登录再核对导入。"
        case .noVideos:
            return "选中的文件夹里没有视频文件，未做任何改动。"
        case .entryMissing:
            return "条目不存在，请返回刷新后再试。"
        case .fileMissing:
            return "当前文件已不在这条影片里，请返回刷新后再试。"
        case .sameEntry:
            return "不能合并到它自己。"
        }
    }
}

extension LibraryStore {

    // MARK: - 文件身份

    /// 核对导入的文件身份键：pickcode 优先、fid 其次；
    /// 两者都缺时才退到「父目录+文件名+大小」，绝不只按
    /// 文件名跨文件夹认文件。
    static func checkFileKey(pickcode: String, fid: String,
                             parentCID: String?, name: String,
                             size: Int64) -> String {
        if !pickcode.isEmpty { return "pc:\(pickcode)" }
        if !fid.isEmpty { return "fid:\(fid)" }
        return "loc:\(parentCID ?? "")|\(name)|\(size)"
    }

    static func checkFileKey(for file: VideoFile) -> String {
        checkFileKey(pickcode: file.pickcode, fid: file.fid,
                     parentCID: file.parentCID, name: file.name,
                     size: file.size)
    }

    /// 选中视频可能用 pickcode 认、库里旧记录只有 fid
    /// （或反之）：生成全部可用键，任一命中即同一文件。
    static func checkFileKeys(pickcode: String, fid: String,
                              parentCID: String?, name: String,
                              size: Int64) -> Set<String> {
        var keys: Set<String> = []
        if !pickcode.isEmpty { keys.insert("pc:\(pickcode)") }
        if !fid.isEmpty { keys.insert("fid:\(fid)") }
        if keys.isEmpty {
            keys.insert("loc:\(parentCID ?? "")|\(name)|\(size)")
        }
        return keys
    }

    static func checkFileKeys(for file: VideoFile) -> Set<String> {
        checkFileKeys(pickcode: file.pickcode, fid: file.fid,
                      parentCID: file.parentCID, name: file.name,
                      size: file.size)
    }

    private var isBusyForActressCheck: Bool {
        isScanning || isScraping || isBackupWorking
            || isActressBatchCoverBusy
    }

    // MARK: - 核对页导入到未归类（摘出）

    /// 演员核对页导入：递归扫选中文件夹（排除用户在
    /// 已选文件夹里取消勾选的子文件夹/文件），选中视频
    /// 按文件身份去重后，每个不同视频最终都是未归类里
    /// 一条单独条目：
    /// - 原来挂在多文件归类条目下（如 Sofia 一部 10 个
    ///   文件选 5 个）：5 个从原条目移走进未归类，
    ///   原条目同步剩 5 个，不复制；摘空则原条目消失。
    /// - 本来单独已识别/已归类：按「以查重后为准」
    ///   降回未归类单独一条，不保留识别/归类。
    /// - 本来就在未归类单独一条：保持一条，不重复建。
    /// - 新文件：新建文件名兜底未归类条目。
    /// 不刮削、不截帧、不自动归演员、不自动合并。
    /// 先全部扫描核对、在副本上算完新状态，最后一次性
    /// 赋值并 saveCache；扫描/登录失败不改动媒体库。
    func importFromActressCheck(
        selections: [DriveItem],
        excludedIDs: Set<String>
    ) async throws -> ActressCheckImportSummary {
        guard !isBusyForActressCheck else {
            throw ActressCheckError.busy
        }
        guard isLoggedIn else { throw ActressCheckError.notLoggedIn }
        let activeSelections = selections.filter {
            !excludedIDs.contains($0.id)
        }
        guard !activeSelections.isEmpty else {
            throw ActressCheckError.noVideos
        }

        isScanning = true
        progressText = "正在核对导入…"
        defer { isScanning = false }

        // 1) 扫描：选中文件夹递归（分页由 listAll 兜底），
        //    排除已取消勾选的子文件夹；直接选中的视频
        //    顺带看一眼同目录字幕做自动匹配。
        var videos: [VideoFile] = []
        var scannedSubtitles: [SubtitleFile] = []
        var peekSubtitles: [SubtitleFile] = []
        let panClient = client()

        for folder in activeSelections where folder.isDirectory {
            var queue: [(cid: String, name: String)] =
                [(folder.cid, folder.name)]
            var visited: Set<String> = []
            var queueIndex = 0
            while queueIndex < queue.count {
                try Task.checkCancellation()
                let current = queue[queueIndex]
                queueIndex += 1
                guard visited.insert(current.cid).inserted else {
                    continue
                }
                let items = try await panClient.listAll(cid: current.cid)
                for item in items {
                    if item.isDirectory {
                        if !excludedIDs.contains(item.id) {
                            queue.append((item.cid, item.name))
                        }
                    } else if item.isVideo {
                        if !excludedIDs.contains(item.id) {
                            videos.append(Pan115Client.videoFile(
                                from: item, parentCID: current.cid))
                        }
                    } else if item.isSubtitle {
                        scannedSubtitles.append(SubtitleFile(
                            fid: item.fid, name: item.name,
                            pickcode: item.pickcode,
                            parentCID: current.cid,
                            lastScanRootCID: folder.cid))
                    }
                }
            }
        }

        let directVideos = activeSelections.filter {
            !$0.isDirectory && $0.isVideo
        }
        for item in directVideos {
            videos.append(Pan115Client.videoFile(
                from: item, parentCID: item.cid))
        }
        // 直接选视频时同目录字幕自动匹配：只看字幕，
        // 没匹配上的不进未匹配列表（那是整个目录的，
        // 不是用户选的）。
        let directParentCIDs = Set(directVideos.map { $0.cid })
            .filter { !$0.isEmpty }
        for parentCID in directParentCIDs {
            let items = try await panClient.listAll(cid: parentCID)
            for item in items where item.isSubtitle {
                peekSubtitles.append(SubtitleFile(
                    fid: item.fid, name: item.name,
                    pickcode: item.pickcode,
                    parentCID: parentCID,
                    lastScanRootCID: nil))
            }
        }

        // 2) 按文件身份去重（父子文件夹重叠选、跨目录
        //    重复选都只算一个）。
        // 任一身份键重叠即同一文件（一次扫描只有
        // pickcode、另一次只有 fid 时也不能重复建条目）。
        var seenKeySets: [Set<String>] = []
        videos = videos.filter { video in
            let keys = Self.checkFileKeys(for: video)
            if seenKeySets.contains(where: {
                !$0.isDisjoint(with: keys)
            }) {
                return false
            }
            seenKeySets.append(keys)
            return true
        }
        guard !videos.isEmpty else {
            throw ActressCheckError.noVideos
        }

        // 3) 字幕同名匹配（复用正常导入的匹配规则）。
        var seenSubtitleKeys: Set<String> = []
        let allSubtitles = (scannedSubtitles + peekSubtitles).filter {
            seenSubtitleKeys.insert($0.dedupeKey).inserted
        }
        let matched = Self.matchSubtitles(
            subtitles: allSubtitles, videos: videos)
        videos = matched.videos
        let matchedSubtitleKeys = Set(
            videos.flatMap { ($0.subtitles ?? []).map { $0.dedupeKey } })

        // 4) 在副本上算新状态：先把选中文件从所有原条目
        //    移走（防历史重复挂载），再逐个建成未归类
        //    单独条目。全部算完才赋值，失败不半摘。
        var newEntries = entries
        var newProgress = playbackProgressByCode
        var summary = ActressCheckImportSummary()
        summary.total = videos.count
        var removedEntryIDs: [String] = []
        var pendingUncategorized: [LibraryEntry] = []

        for video in videos {
            let keys = Self.checkFileKeys(for: video)
            // 找全部挂着这个文件的原条目。
            var sourceIndexes: [Int] = []
            var existingFile: VideoFile?
            for (index, entry) in newEntries.enumerated() {
                if let file = entry.files.first(where: {
                    !Self.checkFileKeys(for: $0)
                        .isDisjoint(with: keys)
                }) {
                    sourceIndexes.append(index)
                    if existingFile == nil { existingFile = file }
                }
            }

            // 合并文件信息：以本次网盘扫描为准刷新
            // 名字/大小/封面/目录，字幕取已有挂载与
            // 本次匹配的并集，字幕跟文件走。
            var mergedFile = video
            var subtitleByKey: [String: SubtitleFile] = [:]
            for subtitle in (existingFile?.subtitles ?? [])
                + (video.subtitles ?? []) {
                subtitleByKey[subtitle.dedupeKey] = subtitle
            }
            let mergedSubtitles = subtitleByKey.values.sorted {
                let left = Self.subtitleLanguageRank($0.name)
                let right = Self.subtitleLanguageRank($1.name)
                return left != right ? left < right
                    : $0.name < $1.name
            }
            mergedFile.subtitles = mergedSubtitles.isEmpty
                ? nil : mergedSubtitles
            if (mergedFile.thumbURL ?? "").isEmpty {
                mergedFile.thumbURL = existingFile?.thumbURL
            }
            if mergedFile.parentCID == nil {
                mergedFile.parentCID = existingFile?.parentCID
            }
            mergedFile.lastScanRootCID =
                existingFile?.lastScanRootCID

            // 分类计数（互斥）：多文件条目摘出优先，
            // 其次单独已识别降回 / 已在未归类，最后新建。
            let soleSource = sourceIndexes.count == 1
                ? newEntries[sourceIndexes[0]] : nil
            let fromGrouped = sourceIndexes.contains {
                newEntries[$0].files.count > 1
            } || sourceIndexes.count > 1
            if fromGrouped {
                summary.extracted += 1
            } else if let soleSource {
                if soleSource.isIdentified
                    || soleSource.uncategorizedFolderID != nil {
                    summary.demoted += 1
                } else {
                    summary.alreadyUncategorized += 1
                }
            } else {
                summary.created += 1
            }

            // 播放进度跟文件走：原条目进度正播的是这个
            // 文件时，迁到摘出的未归类条目。
            var movedProgress: PlaybackProgress?
            for index in sourceIndexes {
                let source = newEntries[index]
                for key in [source.id, source.code] {
                    if let progress = newProgress[key],
                       progress.fileID == mergedFile.id
                        || (progress.fileID.isEmpty
                            && progress.fileName == mergedFile.name) {
                        movedProgress = progress
                        // 原条目还剩别的条目共用番号键时
                        // 不删键，避免误清兄弟条目进度。
                        let keyStillUsed = newEntries.contains {
                            $0.id != source.id
                                && ($0.id == key || $0.code == key)
                        }
                        if !keyStillUsed {
                            newProgress.removeValue(forKey: key)
                        }
                    }
                }
            }

            // 从全部原条目移走这个文件；原条目主封面
            // 来源被摘走时清偏好，回退刮削封面。
            for index in sourceIndexes {
                newEntries[index].files.removeAll {
                    !Self.checkFileKeys(for: $0)
                        .isDisjoint(with: keys)
                }
                if let preferred =
                    newEntries[index].preferredPan115CoverFileID,
                   !newEntries[index].files.contains(
                       where: { $0.id == preferred }) {
                    newEntries[index].preferredPan115CoverFileID = nil
                }
                if let frame = newEntries[index].frameCoverFileID,
                   !newEntries[index].files.contains(
                       where: { $0.id == frame }) {
                    newEntries[index].frameCoverFileID = nil
                }
            }

            // 建未归类单独条目：本来单独未归类且身份
            // 不与别的条目撞的，复用原条目身份（封面
            // 缓存/进度键不跳）；其余一律新 entryID，
            // 同番号多条互不串。识别/归类/手动标记
            // 全部清掉，元数据只留文件名兜底 + 本文件
            // 115 生成图，不继承原影片封面信息。
            let code = mergedFile.code
                ?? Self.filenameTitle(for: mergedFile)
            var entry: LibraryEntry
            if let soleSource, !fromGrouped,
               !soleSource.isIdentified,
               soleSource.uncategorizedFolderID == nil {
                entry = soleSource
                if entry.entryID == nil,
                   newEntries.contains(where: {
                       $0.id != soleSource.id
                           && ($0.id == soleSource.code
                               || $0.code == soleSource.code)
                   }) {
                    entry.entryID = "check-\(UUID().uuidString)"
                }
                // 复用的原条目先从副本里拿掉，下面统一
                // 以未归类形态加回，避免同文件两处都在。
                newEntries.removeAll { $0.id == soleSource.id }
            } else {
                entry = LibraryEntry(
                    entryID: "check-\(UUID().uuidString)",
                    code: code, files: [mergedFile],
                    metadata: nil, state: .pending)
            }
            entry.code = code
            entry.files = [mergedFile]
            entry.metadata = MovieMetadata(
                code: code,
                title: Self.filenameTitle(for: mergedFile),
                coverURL: mergedFile.thumbURL,
                thumbURL: nil, actresses: [],
                releaseDate: nil, duration: nil, maker: nil,
                series: nil, tags: [], rating: nil,
                detailURL: nil, scrapedAt: Date(),
                source: MovieMetadata.filenameFallbackSource,
                coverReferer: nil, leadActressAvatarURL: nil,
                actressInfoVersion: 1)
            entry.state = .success
            entry.isManuallyMatched = nil
            entry.preferredPan115CoverFileID = nil
            entry.frameCoverFileID = nil
            entry.uncategorizedFolderID = nil
            entry.manualLeadActress = nil
            entry.manualLeadActressUpdatedAt = nil
            entry.leadActressConfirmed = nil
            entry.manualCategoryActress = nil
            entry.manualCategoryUpdatedAt = nil
            entry.isCheckExtracted = true
            pendingUncategorized.append(entry)

            if var progress = movedProgress {
                progress.code = entry.id
                if newProgress[entry.id] == nil {
                    newProgress[entry.id] = progress
                }
            }
        }

        // 摘空的原条目消失（只动本次摘过的，不清历史
        // 空条目）；摘出的未归类条目统一加回。
        var kept: [LibraryEntry] = []
        for entry in newEntries {
            if entry.files.isEmpty {
                removedEntryIDs.append(entry.id)
            } else {
                kept.append(entry)
            }
        }
        // 上面把历史空条目也算进 removedEntryIDs 只影响
        // 封面缓存清理判断（下面按是否还有条目用该键
        // 决定），不删历史空条目以外的任何数据；但为
        // 不改变既有行为，历史空条目原样保留：
        // 重新加回本次没摘过的空条目。
        let originallyEmptyIDs = Set(
            entries.filter { $0.files.isEmpty }.map { $0.id })
        for entry in newEntries
        where entry.files.isEmpty
            && originallyEmptyIDs.contains(entry.id) {
            kept.append(entry)
        }
        removedEntryIDs.removeAll {
            originallyEmptyIDs.contains($0)
        }
        newEntries = kept + pendingUncategorized
        newEntries.sort {
            $0.code != $1.code ? $0.code < $1.code
                : $0.id < $1.id
        }

        // 未匹配字幕：选中文件夹里扫到、没匹配上选中
        // 视频的保留记录；已匹配上的从未匹配列表移出。
        var newUnmatched = unmatchedSubtitles.filter {
            !matchedSubtitleKeys.contains($0.dedupeKey)
        }
        var unmatchedKeys = Set(newUnmatched.map { $0.dedupeKey })
        for subtitle in scannedSubtitles
        where !matchedSubtitleKeys.contains(subtitle.dedupeKey)
            && unmatchedKeys.insert(subtitle.dedupeKey).inserted {
            newUnmatched.append(subtitle)
        }
        let selectedKeys = Set(
            videos.flatMap { Self.checkFileKeys(for: $0) })
        let newUnrecognized = unrecognizedFiles.filter {
            Self.checkFileKeys(for: $0).isDisjoint(with: selectedKeys)
        }

        // 5) 一次性赋值落盘。
        entries = newEntries
        playbackProgressByCode = newProgress
        unmatchedSubtitles = newUnmatched
        unrecognizedFiles = newUnrecognized
        saveCache()

        // 被摘空消失的原条目封面缓存清理：键还被别的
        // 条目（同番号兄弟）用着就不删，避免误删共用图。
        for removedID in removedEntryIDs
        where !newEntries.contains(where: {
            $0.id == removedID || $0.code == removedID
        }) {
            CoverCache.shared.remove(code: removedID)
            CoverCache.shared.remove(
                code: CoverCache.thumbCacheKey(for: removedID))
            CoverCache.shared.remove(
                code: CoverCache.pan115CacheKey(for: removedID))
            CoverCache.shared.remove(
                code: CoverCache.frameCacheKey(for: removedID))
        }
        if !removedEntryIDs.isEmpty {
            CoverImageLoader.clearMemoryCache()
        }
        progressText = summary.message
        return summary
    }

    // MARK: - 手动匹配：合并到已有影片

    /// 手动匹配目标番号是否撞上别的已有条目（归一化
    /// 相等、身份不同）。撞上时由界面弹窗让用户选
    /// 合并 / 单独保留，不再静默自动合并。
    func existingEntry(forManualCode rawCode: String,
                       excludingEntryID: String?) -> LibraryEntry? {
        let newCode = Self.formattedManualCode(rawCode)
        guard !newCode.isEmpty else { return nil }
        return entries.first {
            $0.id != excludingEntryID
                && CodeExtractor.normalizeKey($0.code)
                    == CodeExtractor.normalizeKey(newCode)
        }
    }

    /// 把合并条目里的所选网盘文件移出到未识别：
    /// 每个文件单独一条未识别条目（文件名兜底元数据，
    /// 不继承原影片封面/信息/归类），字幕随文件、
    /// 播放进度随文件。原条目至少留一个文件，移出
    /// 几个就少几个；副本算完一次性赋值落盘，数量
    /// （合并条目分类/未识别/总数）随之同步。
    @discardableResult
    func moveFilesToUnrecognized(
        entryID: String, fileIDs: [String]
    ) throws -> Int {
        guard !isBusyForActressCheck else {
            throw ActressCheckError.busy
        }
        guard let sourceIndex = entries.firstIndex(
            where: { $0.id == entryID }) else {
            throw ActressCheckError.entryMissing
        }
        let selected = entries[sourceIndex].files.filter {
            fileIDs.contains($0.id)
        }
        guard !selected.isEmpty,
              selected.count < entries[sourceIndex].files.count
        else {
            throw ActressCheckError.fileMissing
        }
        var newEntries = entries
        var newProgress = playbackProgressByCode
        let selectedIDs = Set(selected.map { $0.id })
        newEntries[sourceIndex].files.removeAll {
            selectedIDs.contains($0.id)
        }
        if let preferred =
            newEntries[sourceIndex].preferredPan115CoverFileID,
           !newEntries[sourceIndex].files.contains(
               where: { $0.id == preferred }) {
            newEntries[sourceIndex].preferredPan115CoverFileID = nil
        }
        if let frame = newEntries[sourceIndex].frameCoverFileID,
           !newEntries[sourceIndex].files.contains(
               where: { $0.id == frame }) {
            newEntries[sourceIndex].frameCoverFileID = nil
        }
        for file in selected {
            let code = file.code ?? Self.filenameTitle(for: file)
            var entry = LibraryEntry(
                entryID: "check-\(UUID().uuidString)",
                code: code, files: [file],
                metadata: nil, state: .pending)
            entry.metadata = MovieMetadata(
                code: code,
                title: Self.filenameTitle(for: file),
                coverURL: file.thumbURL,
                thumbURL: nil, actresses: [],
                releaseDate: nil, duration: nil, maker: nil,
                series: nil, tags: [], rating: nil,
                detailURL: nil, scrapedAt: Date(),
                source: MovieMetadata.filenameFallbackSource,
                coverReferer: nil, leadActressAvatarURL: nil,
                actressInfoVersion: 1)
            entry.state = .success
            entry.isCheckExtracted = true
            newEntries.append(entry)
            if let progress = newProgress[entryID],
               progress.fileID == file.id
                || (progress.fileID.isEmpty
                    && progress.fileName == file.name),
               newProgress[entry.id] == nil {
                var moved = progress
                moved.code = entry.id
                newProgress[entry.id] = moved
            }
        }
        newEntries.sort {
            $0.code != $1.code ? $0.code < $1.code
                : $0.id < $1.id
        }
        entries = newEntries
        playbackProgressByCode = newProgress
        saveCache()
        return selected.count
    }

    /// 把当前条目（或未识别文件）里的一个视频文件合并
    /// 到已有影片：文件与字幕移过去，目标影片的元数据/
    /// 封面/归类/文件夹不动；目标已有同一文件则只从
    /// 来源移走不重复挂。来源摘空则消失。副本算完
    /// 一次性赋值落盘，忙时/找不到直接抛错不改动。
    func mergeFileIntoExistingEntry(
        sourceEntryID: String?,
        unrecognizedFile: VideoFile?,
        fileID: String,
        targetEntryID: String
    ) throws {
        guard !isBusyForActressCheck else {
            throw ActressCheckError.busy
        }
        if let sourceEntryID, sourceEntryID == targetEntryID {
            throw ActressCheckError.sameEntry
        }
        guard let targetIndex = entries.firstIndex(
            where: { $0.id == targetEntryID }) else {
            throw ActressCheckError.entryMissing
        }

        var newEntries = entries
        var newProgress = playbackProgressByCode
        var newUnrecognized = unrecognizedFiles
        let movingFile: VideoFile
        var sourceRemovedID: String?

        if let sourceEntryID {
            guard let sourceIndex = newEntries.firstIndex(
                where: { $0.id == sourceEntryID }) else {
                throw ActressCheckError.entryMissing
            }
            guard let file = newEntries[sourceIndex].files
                .first(where: { $0.id == fileID }) else {
                throw ActressCheckError.fileMissing
            }
            movingFile = file
            newEntries[sourceIndex].files.removeAll {
                $0.id == fileID
            }
            if let preferred =
                newEntries[sourceIndex].preferredPan115CoverFileID,
               !newEntries[sourceIndex].files.contains(
                   where: { $0.id == preferred }) {
                newEntries[sourceIndex]
                    .preferredPan115CoverFileID = nil
            }
            if let frame =
                newEntries[sourceIndex].frameCoverFileID,
               !newEntries[sourceIndex].files.contains(
                   where: { $0.id == frame }) {
                newEntries[sourceIndex].frameCoverFileID = nil
            }
            if newEntries[sourceIndex].files.isEmpty {
                sourceRemovedID = newEntries[sourceIndex].id
                newEntries.remove(at: sourceIndex)
            }
        } else if let unrecognizedFile {
            movingFile = unrecognizedFile
            newUnrecognized.removeAll {
                $0.id == unrecognizedFile.id
            }
        } else {
            throw ActressCheckError.fileMissing
        }

        // 目标下标在来源删除后可能移位，按身份重找。
        guard let finalTargetIndex = newEntries.firstIndex(
            where: { $0.id == targetEntryID }) else {
            throw ActressCheckError.entryMissing
        }
        _ = targetIndex
        let movingKeys = Self.checkFileKeys(for: movingFile)
        if let existingIndex = newEntries[finalTargetIndex].files
            .firstIndex(where: {
                !Self.checkFileKeys(for: $0)
                    .isDisjoint(with: movingKeys)
            }) {
            // 目标已有同一文件：只合并字幕挂载，不重复挂。
            var targetFile =
                newEntries[finalTargetIndex].files[existingIndex]
            var subtitleByKey: [String: SubtitleFile] = [:]
            for subtitle in (targetFile.subtitles ?? [])
                + (movingFile.subtitles ?? []) {
                subtitleByKey[subtitle.dedupeKey] = subtitle
            }
            let merged = subtitleByKey.values.sorted {
                $0.name < $1.name
            }
            targetFile.subtitles = merged.isEmpty ? nil : merged
            newEntries[finalTargetIndex].files[existingIndex] =
                targetFile
        } else {
            newEntries[finalTargetIndex].files.append(movingFile)
        }
        // 合并后目标不再是核对摘出状态，正常导入按
        // 既有规则处理；来源摘出标记随来源消失/保留
        // 在来源剩余文件上（来源条目本身没动标记）。
        newEntries[finalTargetIndex].isCheckExtracted = nil

        // 播放进度跟文件走：来源进度正播这个文件且
        // 目标没进度时迁过去。
        if let sourceEntryID {
            for key in [sourceEntryID] {
                if let progress = newProgress[key],
                   progress.fileID == movingFile.id
                    || (progress.fileID.isEmpty
                        && progress.fileName == movingFile.name) {
                    if newProgress[targetEntryID] == nil {
                        var moved = progress
                        moved.code = targetEntryID
                        newProgress[targetEntryID] = moved
                    }
                    if sourceRemovedID != nil {
                        newProgress.removeValue(forKey: key)
                    }
                }
            }
        }

        newEntries.sort {
            $0.code != $1.code ? $0.code < $1.code
                : $0.id < $1.id
        }
        entries = newEntries
        playbackProgressByCode = newProgress
        unrecognizedFiles = newUnrecognized
        saveCache()

        if let sourceRemovedID,
           !newEntries.contains(where: {
               $0.id == sourceRemovedID
                   || $0.code == sourceRemovedID
           }) {
            CoverCache.shared.remove(code: sourceRemovedID)
            CoverCache.shared.remove(
                code: CoverCache.thumbCacheKey(for: sourceRemovedID))
            CoverCache.shared.remove(
                code: CoverCache.pan115CacheKey(for: sourceRemovedID))
            CoverCache.shared.remove(
                code: CoverCache.frameCacheKey(for: sourceRemovedID))
            CoverImageLoader.clearMemoryCache()
        }
        progressText = "已把「\(movingFile.name)」合并到"
            + "「\(newEntries[finalTargetIndex].code)」。"
    }
}
