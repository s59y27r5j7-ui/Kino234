import Foundation

/// 备份导出/导入（.kinobackup）。
///
/// 备份包含全部封面图片与片库状态（条目/番号/标题/
/// 演员/类型/字幕挂载/文件 pickcode·fid/手动归类/
/// 同名合并键/未识别/未归类文件夹/已导入文件夹记录
/// 与数量/未匹配字幕/播放进度/演员分类与自定义头像/
/// 每页排序/上次扫描信息）。
///
/// 导入是整库精确恢复，不是合并：备份时什么样，
/// 恢复后就什么样，永远以导入的备份为准。本地片库
/// 中备份里没有的记录、封面、自定义头像会被移除；
/// 115 源文件不受影响。账号凭据、登录状态、隐私与
/// App 上锁开关不在备份内，恢复时不动。
///
/// 原子性：先完整校验包与全部引用图片并解到暂存
/// 目录，校验通过才整体替换图片目录+片库缓存+排序；
/// 任一步失败回滚到导入前状态，不做部分合并。
enum BackupImportMode {
    /// 整库精确恢复：以备份为准替换当前片库状态。
    case exactRestore
}

extension LibraryStore {

    // MARK: - 导出备份

    /// 导出全部封面+片库状态为 .kinobackup 文件
    /// （临时目录），调用方用分享面板存到「文件」
    /// App 本地或发给另一台设备。导入该包会把目标
    /// 设备片库恢复成导出这一刻的样子。
    func exportBackupPackage() async throws -> URL {
        guard !isBackupWorking else {
            throw KinoBackupError.message("备份正在处理中，请稍等")
        }
        isBackupWorking = true
        backupStatusText = "正在打包备份（全部封面+片库状态）…"
        defer { isBackupWorking = false }

        // 只导出文件头可识别的图片：缓存里若混有零字节/
        // 损坏文件，带进包会让整包恢复校验失败；这类
        // 缓存图本就显示不了，排除后其余片库照常恢复，
        // 缺失封面之后可按需重下。
        let covers = CoverCache.shared.allCoverFiles()
            .filter { Self.hasValidImageHeader(at: $0.url) }
        // 自定义头像只导出档案引用的文件，避免孤儿图进包。
        // 头像文件已丢失的档案导出时清掉头像键，
        // 避免备份包引用不存在的文件导致整包恢复失败；
        // 分类信息照常保留。
        let profiles = actressProfiles.values
            .sorted { $0.name < $1.name }
            .map { profile -> ActressProfile in
                var profile = profile
                if let key = profile.customAvatarKey,
                   !Self.hasValidImageHeader(
                       at: CoverCache.shared
                           .customAvatarFileURL(for: key)) {
                    profile.customAvatarKey = nil
                }
                return profile
            }
        let avatarFileCandidates: [(key: String, url: URL,
                           size: Int64, modifiedAt: Date?)] =
            profiles.compactMap { profile in
                guard let key = profile.customAvatarKey
                else { return nil }
                let url = CoverCache.shared
                    .customAvatarFileURL(for: key)
                guard FileManager.default.fileExists(
                    atPath: url.path) else { return nil }
                let attrs = try? FileManager.default
                    .attributesOfItem(atPath: url.path)
                return (key: key, url: url,
                        size: (attrs?[.size] as? NSNumber)?
                            .int64Value ?? 0,
                        modifiedAt: attrs?[.modificationDate]
                            as? Date)
            }
        // 多个档案万一共用同一头像键，包内只放一份，
        // 避免重复索引/重复 ZIP 条目让自家备份无法恢复。
        var seenAvatarKeys = Set<String>()
        let avatarFiles = avatarFileCandidates.filter {
            seenAvatarKeys.insert($0.key).inserted
        }
        let manifest = KinoBackupManifest(
            magic: KinoBackupManifest.magicValue,
            formatVersion: KinoBackupManifest.currentFormatVersion,
            exportedAt: Date(),
            appVersion: "2.4.0",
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
            },
            actressProfiles: profiles,
            customAvatars: avatarFiles.map {
                KinoBackupManifest.CoverInfo(
                    key: $0.key, fileName: "\($0.key).jpg",
                    size: $0.size, modifiedAt: $0.modifiedAt)
            },
            sortPreferences: LibrarySortPreferenceStore.snapshot(),
            lastScanRootName: lastScanRootName,
            lastScanDate: lastScanDate,
            exactStateVersion: 1)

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
        let customAvatarFiles = avatarFiles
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
            for avatar in customAvatarFiles {
                try writer.addFile(
                    name: "Avatars/\(avatar.key).jpg",
                    url: avatar.url,
                    modifiedAt: avatar.modifiedAt
                        ?? manifest.exportedAt)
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
            + "或发给另一台设备。导入备份会把片库恢复成"
            + "备份时样子，备份里没有的本地记录会被移除，"
            + "115 源文件不受影响。"
        return destination
    }

    /// 导出前图片头校验（含旧版 XOR 包装封面）。
    private nonisolated static func hasValidImageHeader(
        at url: URL
    ) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? handle.close() }
        guard let head = (try? handle.read(upToCount: 16)) ?? nil
        else { return false }
        return CoverCache.isImageData(head)
            || CoverCache.decodeImagePayload(head) != nil
    }

    // MARK: - 导入备份（整库精确恢复）

    /// 导入 .kinobackup 并整库精确恢复，返回结果说明。
    ///
    /// 先在后台完整校验：包目录、manifest、magic/
    /// 版本、全部封面与自定义头像引用是否存在、大小
    /// 与 CRC、图片头。全部通过并解到暂存目录后，
    /// 才在主线程整体替换图片目录、片库缓存与排序。
    /// 校验或替换任一步失败都中止/回滚，当前片库
    /// 保持导入前样子，不做部分合并。
    ///
    /// 旧备份缺失的新字段（演员档案/自定义头像/排序/
    /// 上次扫描）按空/默认恢复：备份时还没有这些
    /// 状态，恢复后就是空，不保留本地现有值。
    /// 纯 JSON 清单只在不引用任何图片时才可恢复；
    /// 引用了封面/头像却没有图片文件视为不完整包，
    /// 中止导入且不改动当前片库。
    func importBackupPackage(from url: URL,
                             mode: BackupImportMode) async throws -> String {
        switch mode {
        case .exactRestore:
            break
        }
        guard !isBackupWorking, !isScanning, !isScraping,
              !isBatchFrameCoverRunning,
              !isRefreshingActressInfo, !isPlayerPresented
        else {
            throw KinoBackupError.message(
                "正在播放/导入/刮削/处理备份，"
                + "请等当前任务完成再试")
        }
        isBackupWorking = true
        backupStatusText = "正在校验备份包…"
        defer { isBackupWorking = false }

        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }

        // 暂存目录放在持久目录内，与正式封面目录同卷，
        // 提交时整体 rename 替换，不逐文件拷贝。
        let staging = Self.persistentDirectory
            .appendingPathComponent(
                ".backup-import-staging-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let stagedCovers = staging.appendingPathComponent(
            "Covers", isDirectory: true)
        let stagedCustomAvatars = staging.appendingPathComponent(
            "CustomAvatars", isDirectory: true)

        let manifest: KinoBackupManifest
        do {
            manifest = try await Task.detached(
                priority: .userInitiated
            ) {
                try Self.stageValidatedBackup(
                    from: url,
                    stagedCovers: stagedCovers,
                    stagedCustomAvatars: stagedCustomAvatars)
            }.value
        } catch let error as KinoBackupError {
            // 校验阶段还没动当前片库，文案说清。
            throw KinoBackupError.message(
                error.localizedDescription
                + "（未导入，当前片库未改动）")
        } catch {
            throw KinoBackupError.message(
                "备份包校验失败：\(error.localizedDescription)"
                + "（未导入，当前片库未改动）")
        }

        backupStatusText = "备份包校验通过，正在恢复成备份时样子…"

        // 以备份为准构造完整片库状态：缺失字段按空/默认，
        // 不掺入任何本地现有记录。
        let profiles = manifest.actressProfiles ?? []
        let restoredCache = LibraryCache(
            entries: manifest.entries,
            unrecognizedFiles: manifest.unrecognizedFiles,
            lastScanRootName: manifest.lastScanRootName,
            lastScanDate: manifest.lastScanDate,
            playbackProgress: manifest.playbackProgress,
            importedFolders: manifest.importedFolders,
            uncategorizedFolders: manifest.uncategorizedFolders,
            unmatchedSubtitles: manifest.unmatchedSubtitles,
            actressProfiles: Dictionary(
                profiles.map { ($0.name, $0) },
                uniquingKeysWith: { _, last in last }))
        let cleanupWarning = try commitExactBackupRestore(
            cache: restoredCache,
            sortPreferences: manifest.sortPreferences ?? [:],
            stagedCovers: stagedCovers,
            stagedCustomAvatars: stagedCustomAvatars)

        var result = "恢复完成：已恢复成备份时样子，"
            + "媒体库共 \(entries.count) 部，"
            + "封面 \(manifest.covers.count) 张，"
            + "自定义头像 \((manifest.customAvatars ?? []).count) 张。"
            + "备份里没有的本地记录已移除，115 源文件不受影响。"
        if let cleanupWarning {
            result += cleanupWarning
        }
        backupStatusText = result
        progressText = result
        return result
    }

    // MARK: - 备份包校验与暂存（后台）

    /// 校验整包并把引用图片解到暂存目录，返回 manifest。
    /// 本函数只写暂存目录，不碰当前片库/封面/排序；
    /// 任一引用缺失、大小/CRC 不符、图片头异常都抛错。
    private nonisolated static func stageValidatedBackup(
        from url: URL,
        stagedCovers: URL,
        stagedCustomAvatars: URL
    ) throws -> KinoBackupManifest {
        let fm = FileManager.default
        try fm.createDirectory(
            at: stagedCovers, withIntermediateDirectories: true)
        try fm.createDirectory(
            at: stagedCustomAvatars,
            withIntermediateDirectories: true)

        let reader: ZipStoredReader
        do {
            reader = try ZipStoredReader(url: url)
        } catch {
            // 兜底：纯 JSON 清单。只认完整 manifest；
            // 引用了图片却没有图片文件的不完整包中止，
            // 绝不拿它清空当前封面/头像。
            guard let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode(
                      KinoBackupManifest.self, from: data)
            else {
                throw error
            }
            try validateManifest(decoded)
            let referencedImages = decoded.covers.count
                + (decoded.customAvatars ?? []).count
            guard referencedImages == 0 else {
                throw KinoBackupError.message(
                    "这份备份只有清单、缺少封面/头像图片文件，"
                    + "为避免清空当前片库已中止导入，"
                    + "请用完整的 .kinobackup 备份包恢复")
            }
            return decoded
        }

        // 包内同名条目视为损坏，避免校验 A、解出 B。
        var entryNames = Set<String>()
        for entry in reader.entries {
            guard entryNames.insert(entry.name).inserted else {
                throw KinoBackupError.message(
                    "备份包已损坏（包内有重复文件：\(entry.name)）")
            }
        }
        guard let manifestEntry = reader.entry(
                named: "manifest.json") else {
            throw KinoBackupError.message(
                "这不是 Noir 备份包（缺 manifest.json）")
        }
        let manifestData = try reader.data(for: manifestEntry)
        let manifest = try JSONDecoder().decode(
            KinoBackupManifest.self, from: manifestData)
        try validateManifest(manifest)

        for cover in manifest.covers {
            try extractValidatedImage(
                reader: reader,
                entryName: "Covers/\(cover.fileName)",
                info: cover,
                destination: stagedCovers.appendingPathComponent(
                    cover.fileName),
                kind: "封面")
        }
        for avatar in manifest.customAvatars ?? [] {
            try extractValidatedImage(
                reader: reader,
                entryName: "Avatars/\(avatar.fileName)",
                info: avatar,
                destination: stagedCustomAvatars
                    .appendingPathComponent(avatar.fileName),
                kind: "自定义头像")
        }
        return manifest
    }

    /// manifest 语义校验：标识/版本、图片索引唯一且
    /// 文件名与键一致、档案引用的头像在索引内、排序值
    /// 合法。旧包缺失字段不在这里拒绝，恢复时按空处理。
    private nonisolated static func validateManifest(
        _ manifest: KinoBackupManifest
    ) throws {
        guard manifest.magic == KinoBackupManifest.magicValue else {
            throw KinoBackupError.message(
                "这不是 Noir 备份包（标识不匹配）")
        }
        guard manifest.formatVersion >= 1,
              manifest.formatVersion
                <= KinoBackupManifest.currentFormatVersion else {
            throw KinoBackupError.message(
                "备份包版本太新，请先升级 Noir 再导入")
        }
        if let exactVersion = manifest.exactStateVersion,
           exactVersion != 1 {
            throw KinoBackupError.message(
                "备份包版本太新，请先升级 Noir 再导入")
        }
        try validateImageIndex(manifest.covers, kind: "封面")
        let avatars = manifest.customAvatars ?? []
        try validateImageIndex(avatars, kind: "自定义头像")

        var profileNames = Set<String>()
        let avatarKeys = Set(avatars.map { $0.key })
        for profile in manifest.actressProfiles ?? [] {
            guard profileNames.insert(profile.name).inserted else {
                throw KinoBackupError.message(
                    "备份包已损坏（演员档案重复：\(profile.name)）")
            }
            if let key = profile.customAvatarKey,
               !avatarKeys.contains(key) {
                throw KinoBackupError.message(
                    "备份包里的自定义头像文件缺失"
                    + "（\(profile.name)），已中止导入")
            }
        }
        for (pageKey, raw) in manifest.sortPreferences ?? [:] {
            guard !pageKey.isEmpty,
                  LibrarySortPreferenceStore.validRawValues
                    .contains(raw) else {
                throw KinoBackupError.message(
                    "备份包已损坏（排序偏好异常），已中止导入")
            }
        }
    }

    private nonisolated static func validateImageIndex(
        _ infos: [KinoBackupManifest.CoverInfo],
        kind: String
    ) throws {
        var keys = Set<String>()
        for info in infos {
            guard !info.key.isEmpty,
                  info.key != ".", info.key != "..",
                  !info.key.contains("/"),
                  !info.key.contains("\\"),
                  !info.key.contains("\0"),
                  info.fileName == "\(info.key).jpg",
                  info.size >= 0,
                  keys.insert(info.key).inserted else {
                throw KinoBackupError.message(
                    "备份包已损坏（\(kind)索引异常：\(info.key)）")
            }
        }
    }

    /// 解出一张引用图片并校验：包内必须存在、大小与
    /// 索引一致、CRC 由 reader 校验、文件头是图片
    /// （含旧版 XOR 包装封面，显示层会自愈解包）。
    private nonisolated static func extractValidatedImage(
        reader: ZipStoredReader,
        entryName: String,
        info: KinoBackupManifest.CoverInfo,
        destination: URL,
        kind: String
    ) throws {
        guard let entry = reader.entry(named: entryName) else {
            throw KinoBackupError.message(
                "备份包里的\(kind)文件缺失（\(info.fileName)），"
                + "已中止导入")
        }
        guard Int64(entry.size) == info.size else {
            throw KinoBackupError.message(
                "备份包已损坏（\(kind)大小不符：\(info.fileName)）")
        }
        try reader.extract(entry, to: destination)
        let attrs = try FileManager.default.attributesOfItem(
            atPath: destination.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        guard size == info.size else {
            throw KinoBackupError.message(
                "备份包已损坏（\(kind)解出大小不符："
                + "\(info.fileName)）")
        }
        let handle = try FileHandle(forReadingFrom: destination)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: 16) ?? Data()
        guard CoverCache.isImageData(head)
                || CoverCache.decodeImagePayload(head) != nil
        else {
            throw KinoBackupError.message(
                "备份包里的\(kind)文件已损坏"
                + "（\(info.fileName)），已中止导入")
        }
    }
}
