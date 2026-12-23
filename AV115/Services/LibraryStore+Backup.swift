import Foundation

/// 备份导出/导入/同步 + 核对刮削（2.3.4 新增）。
///
/// 备份包 .kinobackup 含全部封面图片与视频信息（番号/
/// 标题/女优/类型/字幕标记/文件 pickcode·fid/本地归类/
/// 未识别条目），存手机本地、跨设备互通，导入能识别
/// 备份包（manifest magic 校验）。导入与同步都是合并：
/// 按文件 pickcode/fid、其次番号匹配已有条目补全，
/// 不重复建条目，不覆盖本地手动主演。
enum BackupImportMode {
    /// 导入备份：合并补全，封面缺失或备份较新时写入。
    case merge
    /// 同步数据包：同样合并，只补新条目/较新信息，
    /// 本地手动改过的主演等一律保留。
    case sync
}

extension LibraryStore {

    // MARK: - 导出备份

    /// 导出全部封面+信息为 .kinobackup 文件（临时目录），
    /// 调用方用分享面板存到「文件」App 本地或发给另一台设备。
    func exportBackupPackage() async throws -> URL {
        guard !isBackupWorking else {
            throw KinoBackupError.message("备份正在处理中，请稍等")
        }
        isBackupWorking = true
        backupStatusText = "正在打包备份（全部封面+视频信息）…"
        defer { isBackupWorking = false }

        let covers = CoverCache.shared.allCoverFiles()
        let manifest = KinoBackupManifest(
            magic: KinoBackupManifest.magicValue,
            formatVersion: KinoBackupManifest.currentFormatVersion,
            exportedAt: Date(),
            appVersion: "2.3.4",
            entries: entries,
            unrecognizedFiles: unrecognizedFiles,
            uncategorizedFolders: uncategorizedFolders,
            importedFolders: importedFolders,
            unmatchedSubtitles: unmatchedSubtitles,
            playbackProgress: playbackProgressByCode,
            covers: covers.map {
                KinoBackupManifest.CoverInfo(
                    key: $0.key, fileName: "\($0.key).jpg",
                    size: $0.size, modifiedAt: $0.modifiedAt)
            })

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let fileName = "Kino备份-\(formatter.string(from: Date()))"
            + ".kinobackup"
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: destination)

        // 打包（可能近 1GB 封面）放后台流式拷贝，不卡界面。
        let coverFiles = covers
        try await Task.detached(priority: .userInitiated) {
            let manifestData = try JSONEncoder().encode(manifest)
            var writer = try ZipStoredWriter(url: destination)
            try writer.add(name: "manifest.json", data: manifestData,
                           modifiedAt: manifest.exportedAt)
            for cover in coverFiles {
                try writer.addFile(
                    name: "Covers/\(cover.key).jpg", url: cover.url,
                    modifiedAt: cover.modifiedAt ?? manifest.exportedAt)
            }
            try writer.finish()
        }.value

        let size = (try? FileManager.default.attributesOfItem(
            atPath: destination.path))?[.size] as? NSNumber
        let sizeText = ByteCountFormatter.string(
            fromByteCount: size?.int64Value ?? 0, countStyle: .file)
        backupStatusText = "备份包已生成：\(entries.count) 部影片、"
            + "\(covers.count) 张封面，\(sizeText)。"
            + "请在分享面板选「存储到文件」存到手机本地，"
            + "或发给另一台设备导入。"
        return destination
    }

    // MARK: - 导入 / 同步备份

    /// 导入或同步 .kinobackup 数据包，返回结果说明。
    /// 合并规则：已有条目按 pickcode/fid/番号匹配补全
    /// 封面与信息，不重复建条目；新条目直接加入（之后
    /// 重新导入主文件会按 pickcode 对上，不会重复）；
    /// 本地手动主演不被覆盖；封面本地缺失或备份较新才写入。
    func importBackupPackage(from url: URL,
                             mode: BackupImportMode) async throws -> String {
        guard !isBackupWorking, !isScanning, !isScraping else {
            throw KinoBackupError.message(
                "正在导入/刮削/处理备份，请等当前任务完成再试")
        }
        isBackupWorking = true
        backupStatusText = mode == .sync
            ? "正在同步数据包…" : "正在导入备份…"
        defer { isBackupWorking = false }

        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }

        // 解包到临时暂存目录（后台流式），校验 magic 后
        // 再回主线程合并，避免坏包污染媒体库。
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "kino-backup-import-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let manifest: KinoBackupManifest = try await Task.detached(
            priority: .userInitiated
        ) {
            let reader: ZipStoredReader
            do {
                reader = try ZipStoredReader(url: url)
            } catch {
                // 兜底：纯 JSON 清单（无封面）也认，方便排查。
                if let data = try? Data(contentsOf: url),
                   let decoded = try? JSONDecoder().decode(
                       KinoBackupManifest.self, from: data) {
                    return decoded
                }
                throw error
            }
            guard let manifestEntry = reader.entry(
                    named: "manifest.json") else {
                throw KinoBackupError.message(
                    "这不是 Kino 备份包（缺 manifest.json）")
            }
            let manifestData = try reader.data(for: manifestEntry)
            let decoded = try JSONDecoder().decode(
                KinoBackupManifest.self, from: manifestData)
            guard decoded.magic == KinoBackupManifest.magicValue else {
                throw KinoBackupError.message(
                    "这不是 Kino 备份包（标识不匹配）")
            }
            guard decoded.formatVersion
                    <= KinoBackupManifest.currentFormatVersion else {
                throw KinoBackupError.message(
                    "备份包版本太新，请先升级 Kino 再导入")
            }
            try FileManager.default.createDirectory(
                at: staging, withIntermediateDirectories: true)
            for cover in decoded.covers {
                guard let entry = reader.entry(
                        named: "Covers/\(cover.fileName)") else {
                    continue
                }
                // 文件名只取最后一段，防包内路径穿越。
                let safeName = (cover.fileName as NSString)
                    .lastPathComponent
                try reader.extract(
                    entry, to: staging.appendingPathComponent(safeName))
            }
            return decoded
        }.value

        guard manifest.magic == KinoBackupManifest.magicValue else {
            throw KinoBackupError.message(
                "这不是 Kino 备份包（标识不匹配）")
        }

        let summary = mergeBackupManifest(manifest, mode: mode)

        // 封面落盘：本地缺失才写；已有且备份较新才覆盖，
        // 同步/导入都不拿旧封面盖掉本地新封面。
        var restoredCovers = 0
        for cover in manifest.covers {
            let safeName = (cover.fileName as NSString).lastPathComponent
            let staged = staging.appendingPathComponent(safeName)
            guard FileManager.default.fileExists(
                atPath: staged.path) else { continue }
            if let localDate = CoverCache.shared.coverModifiedAt(
                    for: cover.key),
               let backupDate = cover.modifiedAt,
               backupDate <= localDate {
                continue
            }
            if CoverCache.shared.restoreCoverFile(
                from: staged, code: cover.key) {
                restoredCovers += 1
            }
        }
        if restoredCovers > 0 {
            bumpCoverRevision()
            CoverImageLoader.clearMemoryCache()
        }
        saveCache()

        let result = (mode == .sync ? "同步完成：" : "导入完成：")
            + "新增 \(summary.added) 部，合并补全 \(summary.merged) 部，"
            + "写入封面 \(restoredCovers) 张，"
            + "媒体库共 \(entries.count) 部。"
            + "重新导入主文件后可用「核对刮削」与 JavDB 核对，"
            + "一致不更新、不一致才更新。"
        backupStatusText = result
        progressText = result
        return result
    }

    /// 合并清单到当前媒体库，返回新增/合并计数。
    private func mergeBackupManifest(
        _ manifest: KinoBackupManifest,
        mode: BackupImportMode) -> (added: Int, merged: Int) {
        // 本地归类文件夹映射：同 id 优先，其次同名；
        // 新文件夹保留原 id（被占则换新 id 并记录映射）。
        var folderIDMap: [String: String] = [:]
        for folder in manifest.uncategorizedFolders {
            if uncategorizedFolders.contains(where: { $0.id == folder.id }) {
                folderIDMap[folder.id] = folder.id
            } else if let sameName = uncategorizedFolders.first(
                        where: { $0.name == folder.name }) {
                folderIDMap[folder.id] = sameName.id
            } else {
                var copy = folder
                copy.parentID = folder.parentID.flatMap {
                    folderIDMap[$0] ?? $0
                }
                uncategorizedFolders.append(copy)
                folderIDMap[folder.id] = copy.id
            }
        }
        // 父级后补映射（子文件夹先于父级出现时）。
        for index in uncategorizedFolders.indices {
            if let parent = uncategorizedFolders[index].parentID,
               let mapped = folderIDMap[parent],
               mapped != parent {
                uncategorizedFolders[index].parentID = mapped
            }
        }

        // 已有条目索引：文件键 + 番号键。
        var indexByFileKey: [String: Int] = [:]
        var indexByCodeKey: [String: Int] = [:]
        func rebuildIndex() {
            indexByFileKey = [:]
            indexByCodeKey = [:]
            for (index, entry) in entries.enumerated() {
                indexByCodeKey[
                    CodeExtractor.normalizeKey(entry.code)] = index
                for file in entry.files {
                    indexByFileKey[file.dedupeKey] = index
                    if !file.pickcode.isEmpty {
                        indexByFileKey["pc:\(file.pickcode)"] = index
                    }
                    if !file.fid.isEmpty {
                        indexByFileKey["fid:\(file.fid)"] = index
                    }
                }
            }
        }
        rebuildIndex()

        var added = 0
        var merged = 0
        for backupEntry in manifest.entries {
            var matchIndex: Int?
            for file in backupEntry.files {
                if let found = indexByFileKey[file.dedupeKey] {
                    matchIndex = found
                    break
                }
            }
            if matchIndex == nil {
                matchIndex = indexByCodeKey[
                    CodeExtractor.normalizeKey(backupEntry.code)]
            }

            guard let index = matchIndex else {
                var copy = backupEntry
                copy.uncategorizedFolderID =
                    backupEntry.uncategorizedFolderID.flatMap {
                        folderIDMap[$0]
                    }
                entries.append(copy)
                added += 1
                rebuildIndex()
                continue
            }

            merged += 1
            // 文件合并去重，字幕挂载合并。
            var fileIndexByKey: [String: Int] = [:]
            for (fileIndex, file) in entries[index].files.enumerated() {
                fileIndexByKey[file.dedupeKey] = fileIndex
            }
            for file in backupEntry.files {
                if let fileIndex = fileIndexByKey[file.dedupeKey] {
                    var local = entries[index].files[fileIndex]
                    var subtitleKeys = Set(
                        (local.subtitles ?? []).map { $0.dedupeKey })
                    var subtitles = local.subtitles ?? []
                    for subtitle in file.subtitles ?? []
                    where subtitleKeys.insert(
                        subtitle.dedupeKey).inserted {
                        subtitles.append(subtitle)
                    }
                    local.subtitles = subtitles.isEmpty
                        ? local.subtitles : subtitles
                    if (local.thumbURL ?? "").isEmpty {
                        local.thumbURL = file.thumbURL
                    }
                    if local.parentCID == nil {
                        local.parentCID = file.parentCID
                    }
                    entries[index].files[fileIndex] = local
                } else {
                    entries[index].files.append(file)
                }
            }
            // 元数据合并（手动主演最后统一压回第一位）。
            entries[index].metadata = Self.mergedMetadata(
                local: entries[index].metadata,
                backup: backupEntry.metadata, mode: mode)
            if let metadata = entries[index].metadata,
               !metadata.isFilenameFallback {
                entries[index].state = .success
            }
            // 手动主演：本地有则保留（同步不覆盖），
            // 本地没有才采用备份的。
            if entries[index].manualLeadActress == nil,
               let backupLead = backupEntry.manualLeadActress {
                entries[index].manualLeadActress = backupLead
                entries[index].manualLeadActressUpdatedAt =
                    backupEntry.manualLeadActressUpdatedAt
                entries[index].leadActressConfirmed =
                    backupEntry.leadActressConfirmed
            }
            if entries[index].leadActressConfirmed == nil {
                entries[index].leadActressConfirmed =
                    backupEntry.leadActressConfirmed
            }
            if let manual = entries[index].manualLeadActress,
               var metadata = entries[index].metadata {
                var actresses = metadata.actresses.filter {
                    $0.trimmingCharacters(
                        in: .whitespacesAndNewlines) != manual
                }
                actresses.insert(manual, at: 0)
                metadata.actresses = actresses
                entries[index].metadata = metadata
            }
            if entries[index].uncategorizedFolderID == nil,
               let folderID = backupEntry.uncategorizedFolderID {
                entries[index].uncategorizedFolderID =
                    folderIDMap[folderID]
            }
            if entries[index].preferredPan115CoverFileID == nil {
                entries[index].preferredPan115CoverFileID =
                    backupEntry.preferredPan115CoverFileID
            }
            if entries[index].frameCoverFileID == nil {
                entries[index].frameCoverFileID =
                    backupEntry.frameCoverFileID
            }
            if entries[index].hasEmbeddedSubtitles == nil {
                entries[index].hasEmbeddedSubtitles =
                    backupEntry.hasEmbeddedSubtitles
            }
            if entries[index].isManuallyMatched == nil {
                entries[index].isManuallyMatched =
                    backupEntry.isManuallyMatched
            }
        }
        entries.sort { $0.code < $1.code }

        // 未识别文件/未匹配字幕合并去重；
        // 已进入条目的文件从未识别列表移出。
        let entryFileKeys = Set(entries.flatMap {
            $0.files.map { $0.dedupeKey }
        })
        var unrecognizedKeys = Set(
            unrecognizedFiles.map { $0.dedupeKey })
        for file in manifest.unrecognizedFiles
        where !entryFileKeys.contains(file.dedupeKey)
            && unrecognizedKeys.insert(file.dedupeKey).inserted {
            unrecognizedFiles.append(file)
        }
        unrecognizedFiles.removeAll {
            entryFileKeys.contains($0.dedupeKey)
        }
        let attachedSubtitleKeys = Set(entries.flatMap {
            $0.files.flatMap {
                ($0.subtitles ?? []).map { $0.dedupeKey }
            }
        })
        var unmatchedKeys = Set(unmatchedSubtitles.map { $0.dedupeKey })
        for subtitle in manifest.unmatchedSubtitles
        where !attachedSubtitleKeys.contains(subtitle.dedupeKey)
            && unmatchedKeys.insert(subtitle.dedupeKey).inserted {
            unmatchedSubtitles.append(subtitle)
        }
        unmatchedSubtitles.removeAll {
            attachedSubtitleKeys.contains($0.dedupeKey)
        }

        // 已导入文件夹记录合并（同 cid 取较新时间）。
        for record in manifest.importedFolders {
            if let index = importedFolders.firstIndex(
                    where: { $0.cid == record.cid }) {
                if record.importedAt > importedFolders[index].importedAt {
                    importedFolders[index] = record
                }
            } else {
                importedFolders.append(record)
            }
        }
        // 播放进度合并（同番号取较新）。
        for (code, progress) in manifest.playbackProgress {
            if let local = playbackProgressByCode[code],
               local.updatedAt >= progress.updatedAt {
                continue
            }
            playbackProgressByCode[code] = progress
        }
        return (added, merged)
    }

    /// 元数据合并：本地缺失/文件名兜底时采用备份真实信息；
    /// 两边都有真实信息时以较新刮削结果更新标题/类型/封面
    /// 等字段，空字段不覆盖；女优名单本地为空或备份较新
    /// 才换（手动主演由调用方压回第一位，不受影响）。
    private static func mergedMetadata(
        local: MovieMetadata?, backup: MovieMetadata?,
        mode: BackupImportMode) -> MovieMetadata? {
        guard let backup else { return local }
        guard let local else { return backup }
        if local.isFilenameFallback, !backup.isFilenameFallback {
            return backup
        }
        if backup.isFilenameFallback {
            return local
        }
        var result = local
        let backupNewer = backup.scrapedAt > local.scrapedAt
        if backupNewer {
            if !backup.title.isEmpty { result.title = backup.title }
            if let cover = backup.coverURL, !cover.isEmpty {
                result.coverURL = cover
            }
            if let thumb = backup.thumbURL, !thumb.isEmpty {
                result.thumbURL = thumb
            }
            if !backup.tags.isEmpty { result.tags = backup.tags }
            if !backup.actresses.isEmpty {
                result.actresses = backup.actresses
            }
            result.releaseDate = backup.releaseDate ?? result.releaseDate
            result.duration = backup.duration ?? result.duration
            result.maker = backup.maker ?? result.maker
            result.series = backup.series ?? result.series
            result.rating = backup.rating ?? result.rating
            result.detailURL = backup.detailURL ?? result.detailURL
            result.source = backup.source ?? result.source
            result.coverReferer =
                backup.coverReferer ?? result.coverReferer
            result.leadActressAvatarURL =
                backup.leadActressAvatarURL
                ?? result.leadActressAvatarURL
            result.scrapedAt = backup.scrapedAt
        } else {
            // 本地较新：只补本地缺的字段。
            if (result.coverURL ?? "").isEmpty {
                result.coverURL = backup.coverURL
            }
            if (result.thumbURL ?? "").isEmpty {
                result.thumbURL = backup.thumbURL
            }
            if result.tags.isEmpty { result.tags = backup.tags }
            if result.actresses.isEmpty {
                result.actresses = backup.actresses
            }
            result.releaseDate = result.releaseDate ?? backup.releaseDate
            result.duration = result.duration ?? backup.duration
            result.maker = result.maker ?? backup.maker
            result.series = result.series ?? backup.series
            result.rating = result.rating ?? backup.rating
            result.detailURL = result.detailURL ?? backup.detailURL
            result.leadActressAvatarURL =
                result.leadActressAvatarURL
                ?? backup.leadActressAvatarURL
        }
        return result
    }

    // MARK: - 核对刮削（只更新不一致）

    /// 导入备份并重新导入主文件后，逐部与 JavDB 核对：
    /// 番号一致且标题/女优/类型基本一致就不更新、不重下
    /// 封面；不一致才更新封面与信息类型。串行+间隔限速，
    /// 只走一条 JavDB 源，连续失败 3 次即停（疑似封控/
    /// 登录失效时不硬刷），手动主演不被覆盖。
    func verifyScrapeAgainstJavDB() async {
        let targets = entries.filter { entry in
            guard let metadata = entry.metadata,
                  !metadata.isFilenameFallback,
                  CodeExtractor.normalizeKey(metadata.code)
                      == CodeExtractor.normalizeKey(entry.code)
            else { return false }
            return true
        }.map { $0.code }
        guard !targets.isEmpty else {
            progressText = "没有可核对的影片（需先导入备份或刮削出信息）"
            backupStatusText = progressText
            return
        }

        isScraping = true
        defer { isScraping = false }
        var unchanged = 0
        var updated = 0
        var skipped = 0
        var consecutiveFailures = 0
        var stoppedEarly = false

        for (index, code) in targets.enumerated() {
            if Task.isCancelled {
                progressText = "核对刮削已取消（已核对 "
                    + "\(index)/\(targets.count)）"
                backupStatusText = progressText
                saveCache()
                return
            }
            guard let entry = entries.first(where: { $0.code == code }),
                  let local = entry.metadata else { continue }
            progressText = "正在核对刮削 \(code)"
                + "（\(index + 1)/\(targets.count)）…"
            do {
                let scraped = try await scrapeOne(
                    code: code, downloadCovers: false, javDBOnly: true)
                consecutiveFailures = 0
                if scraped.actresses.allSatisfy({
                    $0.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty
                }) {
                    // JavDB 这次没识别到女优：不拿空名单覆盖
                    // 已有信息，跳过（条目维持原识别状态）。
                    skipped += 1
                } else if Self.metadataConsistent(
                            local: local, scraped: scraped,
                            manualLead: entry.manualLeadActress) {
                    unchanged += 1
                    // 一致不更新；仅本地封面文件缺失时补下。
                    if !CoverCache.shared.hasCachedFile(for: code),
                       let cover = scraped.coverURL, !cover.isEmpty {
                        await CoverCache.shared.download(
                            urlString: cover, code: code,
                            referer: scraped.coverReferer)
                    }
                    if !CoverCache.shared.hasCachedFile(
                            for: CoverCache.thumbCacheKey(for: code)),
                       let thumb = scraped.thumbURL, !thumb.isEmpty {
                        await CoverCache.shared.download(
                            urlString: thumb,
                            code: CoverCache.thumbCacheKey(for: code),
                            referer: scraped.coverReferer)
                    }
                    enqueueLeadChoiceIfNeeded(code: code)
                } else {
                    // 不一致才更新封面与信息类型；
                    // 手动主演压回名单第一位不被覆盖。
                    var merged = scraped
                    if let manual = entry.manualLeadActress,
                       !manual.isEmpty {
                        var actresses = merged.actresses.filter {
                            $0.trimmingCharacters(
                                in: .whitespacesAndNewlines) != manual
                        }
                        actresses.insert(manual, at: 0)
                        merged.actresses = actresses
                    }
                    if let entryIndex = entries.firstIndex(
                            where: { $0.code == code }) {
                        entries[entryIndex].metadata = merged
                        entries[entryIndex].state = .success
                    }
                    if let cover = scraped.coverURL, !cover.isEmpty {
                        await CoverCache.shared.download(
                            urlString: cover, code: code,
                            referer: scraped.coverReferer, force: true)
                    }
                    if let thumb = scraped.thumbURL, !thumb.isEmpty {
                        await CoverCache.shared.download(
                            urlString: thumb,
                            code: CoverCache.thumbCacheKey(for: code),
                            referer: scraped.coverReferer, force: true)
                    }
                    bumpCoverRevision()
                    updated += 1
                    enqueueLeadChoiceIfNeeded(code: code)
                }
            } catch is CancellationError {
                saveCache()
                return
            } catch {
                skipped += 1
                consecutiveFailures += 1
                if consecutiveFailures >= 3 {
                    stoppedEarly = true
                    break
                }
                // 失败退避：多等一会儿再继续下一部。
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                continue
            }
            if (index + 1) % 5 == 0 { saveCache() }
            // 串行限速：每部间隔 1.6 秒，降低封控概率。
            try? await Task.sleep(nanoseconds: 1_600_000_000)
        }

        saveCache()
        progressText = "核对刮削完成：一致未更新 \(unchanged) 部，"
            + "不一致已更新 \(updated) 部，跳过 \(skipped) 部"
            + (stoppedEarly
               ? "。连续失败已提前停止，可能 JavDB 登录失效或触发风控，请等一会儿再核对。"
               : "。")
        backupStatusText = progressText
    }

    /// 一致性判断：番号已由 scrapeOne 保证一致；标题
    /// 归一化后相同/互含/高度相似，女优有交集（或手动
    /// 主演在刮削名单里），类型有交集或任一为空，
    /// 三项都满足才算一致不更新。
    private static func metadataConsistent(
        local: MovieMetadata, scraped: MovieMetadata,
        manualLead: String?) -> Bool {
        let localTitle = normalizedText(local.title)
        let scrapedTitle = normalizedText(scraped.title)
        // 本地缺标题/女优/类型而 JavDB 有，算不一致要补全；
        // JavDB 缺而本地有，不拿空信息覆盖，算一致保留。
        let titleOK = scrapedTitle.isEmpty
            || (!localTitle.isEmpty && localTitle == scrapedTitle)
            || localTitle.contains(scrapedTitle)
            || scrapedTitle.contains(localTitle)
            || similarity(localTitle, scrapedTitle) >= 0.8

        let localActresses = Set(local.actresses.map(normalizedText)
            .filter { !$0.isEmpty })
        let scrapedActresses = Set(scraped.actresses.map(normalizedText)
            .filter { !$0.isEmpty })
        var actressOK = scrapedActresses.isEmpty
            || (!localActresses.isEmpty
                && !localActresses.isDisjoint(with: scrapedActresses))
        if let manualLead,
           scrapedActresses.contains(normalizedText(manualLead)) {
            actressOK = true
        }

        let localTags = Set(local.tags.map(normalizedText)
            .filter { !$0.isEmpty })
        let scrapedTags = Set(scraped.tags.map(normalizedText)
            .filter { !$0.isEmpty })
        let tagsOK = scrapedTags.isEmpty
            || (!localTags.isEmpty
                && !localTags.isDisjoint(with: scrapedTags))

        return titleOK && actressOK && tagsOK
    }

    private static func normalizedText(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy:
                CharacterSet.alphanumerics.inverted)
            .joined()
    }

    /// 编辑距离相似度 0~1（标题长度有限，动态规划足够）。
    private static func similarity(_ a: String, _ b: String) -> Double {
        let aChars = Array(a.prefix(120))
        let bChars = Array(b.prefix(120))
        if aChars.isEmpty || bChars.isEmpty { return 0 }
        var previous = Array(0...bChars.count)
        var current = [Int](repeating: 0, count: bChars.count + 1)
        for i in 1...aChars.count {
            current[0] = i
            for j in 1...bChars.count {
                let cost = aChars[i - 1] == bChars[j - 1] ? 0 : 1
                current[j] = min(
                    previous[j] + 1,
                    current[j - 1] + 1,
                    previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        let distance = previous[bChars.count]
        return 1.0 - Double(distance)
            / Double(max(aChars.count, bChars.count))
    }
}
