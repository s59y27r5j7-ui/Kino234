import Foundation

/// 备份导出/导入（.kinobackup）。
///
/// 备份包含全部封面图片与视频信息（番号/标题/女优/
/// 类型/字幕标记/文件 pickcode·fid/本地归类/未识别
/// 条目），存手机本地、跨设备互通，导入能识别备份包
/// （manifest magic 校验）。导入是合并：按文件
/// pickcode/fid、其次番号匹配已有条目补全，不重复建
/// 条目，不覆盖本地手动主演。
enum BackupImportMode {
    /// 导入备份：合并补全，封面缺失或备份较新时写入。
    case merge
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
            appVersion: "2.3.8",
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
        let fileName = "Noir备份-\(formatter.string(from: Date()))"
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

    // MARK: - 导入备份

    /// 导入 .kinobackup 备份包，返回结果说明。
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
        backupStatusText = "正在导入备份…"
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
                    "这不是 Noir 备份包（缺 manifest.json）")
            }
            let manifestData = try reader.data(for: manifestEntry)
            let decoded = try JSONDecoder().decode(
                KinoBackupManifest.self, from: manifestData)
            guard decoded.magic == KinoBackupManifest.magicValue else {
                throw KinoBackupError.message(
                    "这不是 Noir 备份包（标识不匹配）")
            }
            guard decoded.formatVersion
                    <= KinoBackupManifest.currentFormatVersion else {
                throw KinoBackupError.message(
                    "备份包版本太新，请先升级 Noir 再导入")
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
                "这不是 Noir 备份包（标识不匹配）")
        }

        let summary = mergeBackupManifest(manifest)

        // 封面落盘：本地缺失才写；已有且备份较新才覆盖，
        // 不拿旧封面盖掉本地新封面。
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

        let result = "导入完成："
            + "新增 \(summary.added) 部，合并补全 \(summary.merged) 部，"
            + "写入封面 \(restoredCovers) 张，"
            + "媒体库共 \(entries.count) 部。"
        backupStatusText = result
        progressText = result
        return result
    }

    /// 合并清单到当前媒体库，返回新增/合并计数。
    private func mergeBackupManifest(
        _ manifest: KinoBackupManifest
    ) -> (added: Int, merged: Int) {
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
                backup: backupEntry.metadata)
            if let metadata = entries[index].metadata,
               !metadata.isFilenameFallback {
                entries[index].state = .success
            }
            // 手动主演：本地有则保留（导入不覆盖），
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
            // 手动演员归类（2.3.7）：本地有则保留，本地
            // 没有才采用备份的；采用后移出未归类文件夹，
            // 与归类真同步一致。导出走整条目 Codable，
            // 新字段自动进备份包，旧包无此字段兼容解码。
            if entries[index].manualCategoryActress == nil,
               let category = backupEntry.manualCategoryActress {
                entries[index].manualCategoryActress = category
                entries[index].manualCategoryUpdatedAt =
                    backupEntry.manualCategoryUpdatedAt
                entries[index].uncategorizedFolderID = nil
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
        local: MovieMetadata?,
        backup: MovieMetadata?) -> MovieMetadata? {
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
}
