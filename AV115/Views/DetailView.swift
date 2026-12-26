import SwiftUI
import UIKit

/// 影片详情页：全宽高清封面（宽度全部显示、等比不拉伸不裁左右），
/// 返回/更多玻璃圆钮浮在封面顶部；下方番号大字、标题、
/// 评分|日期|时长、类型|原画|大小、白色播放钮、影片信息、
/// 类型胶囊、相关女优、文件列表、手动匹配入口。
struct DetailView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var playbackRequest: PlaybackRequest?
    @State private var showMatchEdit = false
    @State private var showCoverPreview = false
    @State private var showDeleteConfirm = false
    /// 合并条目移出：勾选的网盘文件 id（多选），
    /// 待二次确认移出的文件（单选/多选共用）。
    @State private var selectedFileIDs: Set<String> = []
    @State private var pendingMoveFiles: [VideoFile] = []
    @State private var showMoveConfirm = false
    @State private var moveMessage: String?
    @State private var coverErrorMessage: String?
    @State private var isSettingCover = false
    /// 从 115 读取生成封面中 / 结果反馈（成功或失败原因）。
    @State private var isReadingPan115Cover = false
    @State private var pan115CoverMessage: String?
    /// 高清封面原图真实宽高比，加载后回传算头图高度。
    @State private var coverAspect: CGFloat?
    /// 当前条目番号；「修改匹配」改番号后更新，详情随之刷新。
    @State private var currentCode: String
    let entry: LibraryEntry

    init(entry: LibraryEntry) {
        self.entry = entry
        _currentCode = State(initialValue: entry.id)
    }

    /// 从 store 取最新条目（刮削/改匹配完成后详情自动刷新）。
    private var current: LibraryEntry {
        store.entry(code: currentCode) ?? entry
    }

    var body: some View {
        GeometryReader { geometry in
            // 全设备全宽（无黑边不拉伸）。iPad 横屏宽窗
            // （宽≥900 且宽>高）双栏：左封面+番号标题，
            // 右信息/播放/文件；竖屏、分屏窄窗、手机
            // 横屏保持上下堆叠。旋转/分屏拖动只改布局，
            // 状态与滚动内容不丢。
            ScrollView {
                if geometry.size.width >= 900,
                   geometry.size.width > geometry.size.height {
                    HStack(alignment: .top, spacing: 0) {
                        headerSection(
                            screenWidth: geometry.size.width * 0.54,
                            maxCoverHeight: max(
                                geometry.size.height * 0.86, 240),
                            topInset: geometry.safeAreaInsets.top)
                        contentSection
                            .padding(.top,
                                     geometry.safeAreaInsets.top + 60)
                            .frame(width: geometry.size.width * 0.46)
                    }
                    .frame(width: geometry.size.width)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        headerSection(
                            screenWidth: geometry.size.width,
                            maxCoverHeight: max(
                                geometry.size.height * 0.78, 240),
                            topInset: geometry.safeAreaInsets.top)
                        contentSection
                    }
                    .frame(width: geometry.size.width)
                }
            }
            .fullBleedScroll()
        }
        .overlay(alignment: .top) {
            HStack {
                coverCircleButton(systemImage: "chevron.left") {
                    dismiss()
                }
                .accessibilityLabel("返回")
                Spacer()
                moreMenu
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showMatchEdit) {
            MatchEditView(target: .entry(current)) { finalCode in
                currentCode = finalCode
                coverAspect = nil
            }
            .environmentObject(store)
            .liquidGlassSheet()
            .statusBarHidden(false)
            .persistentSystemOverlays(.automatic)
        }
        .background(AppTheme.background.ignoresSafeArea())
        .confirmationDialog(
            "删除这部影片？",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("删除此影片", role: .destructive) {
                store.deleteEntries(codes: [current.id])
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除媒体库导入记录，不会删除 115 网盘源文件。")
        }
        .confirmationDialog(
            "移出到未识别？",
            isPresented: $showMoveConfirm,
            titleVisibility: .visible
        ) {
            Button("移出") { performMoveOut() }
            Button("取消", role: .cancel) {
                pendingMoveFiles = []
            }
        } message: {
            Text(moveConfirmMessage)
        }
        .alert("提示", isPresented: Binding(
            get: { moveMessage != nil },
            set: { if !$0 { moveMessage = nil } }
        )) {
            Button("好", role: .cancel) { moveMessage = nil }
        } message: {
            Text(moveMessage ?? "")
        }
        .alert("主封面设置失败", isPresented: Binding(
            get: { coverErrorMessage != nil },
            set: { if !$0 { coverErrorMessage = nil } }
        )) {
            Button("好", role: .cancel) { coverErrorMessage = nil }
        } message: {
            Text(coverErrorMessage ?? "")
        }
        .playerCover(item: $playbackRequest, store: store)
        .fullScreenCover(isPresented: $showCoverPreview) {
            CoverPreviewView(
                code: current.id,
                urlString: current.coverURL ?? current.posterURL,
                cacheKey: current.coverURL != nil
                    ? current.mainCoverCacheKey
                    : current.posterCacheKey,
                revision: store.coverRevision)
        }
        .immersiveStatusBar()
    }

    // MARK: 顶部全宽封面

    private func headerSection(screenWidth: CGFloat,
                               maxCoverHeight: CGFloat,
                               topInset: CGFloat) -> some View {
        // 高清原图 cover_url 做头图（thumb 小图放大不高清）。
        // 封面满宽完整显示（aspectFit 不裁切不拉伸，
        // 正面/书脊/背面全露）：高度按原图真实比例
        // 等比换算；竖版截帧封面高度封顶后在满宽框内
        // 居中完整适配、两侧留页面底色，绝不裁边。
        // 封面顶边让出状态栏 + 返回/三个点圆钮一行，
        // 圆钮浮在封面上边两角上方，不压封面内容。
        let aspect = coverAspect ?? CoverLayout.releaseAspect
        let coverHeight = min(screenWidth / max(aspect, 0.1),
                              maxCoverHeight)
        return VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(width: screenWidth, height: topInset + 60)
            ZStack(alignment: .top) {
                CachedImageView(
                    code: current.id,
                    urlString: current.coverURL ?? current.posterURL,
                    cacheKey: current.coverURL != nil
                        ? current.mainCoverCacheKey
                        : current.posterCacheKey,
                    mode: .fit,
                    backdrop: AppTheme.background,
                    // 头图全宽 @3x 约 1200px 宽、横图高更高，
                    // 解码上限给到 2400 避免二次压糊。
                    maxPixelDimension: 2400,
                    revision: store.coverRevision,
                    onAspectRatio: { ratio in
                        // 容差比较：浮点微差也触发动画重排版
                        // 会让详情页按键发涩。
                        if abs((coverAspect ?? 0) - ratio) > 0.01 {
                            coverAspect = ratio
                        }
                    })
                    .frame(width: screenWidth, height: coverHeight)
                    .clipped()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if hasAnyCover { showCoverPreview = true }
                    }
                    .accessibilityLabel(hasAnyCover ? "封面，点按放大预览" : "封面")
                // 无封面（未刮削新导入顶部一片黑）：黑区直接放
                // 手动截帧入口，不用滑到底部「主封面」。
                // 未识别的也可在未归类页批量截，这里保留手动。
                if !hasAnyCover {
                    VStack(spacing: 10) {
                        Spacer()
                        Button {
                            readPan115Cover()
                        } label: {
                            HStack(spacing: 8) {
                                if isReadingPan115Cover {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "camera.viewfinder")
                                }
                                Text(isReadingPan115Cover
                                     ? (store.pan115CoverReadStage
                                        ?? "正在截取高清帧…")
                                     : "截高清帧作封面")
                            }
                        }
                        .buttonStyle(GlassCapsuleButtonStyle(
                            kind: .normal, compact: false))
                        .disabled(isReadingPan115Cover || isSettingCover)
                        if let pan115CoverMessage {
                            Text(pan115CoverMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                        }
                        Spacer()
                    }
                }
            }
            .frame(width: screenWidth, height: coverHeight)

            VStack(alignment: .leading, spacing: 6) {
                Text(current.code)
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(current.displayTitle)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
        }
        .frame(width: screenWidth)
    }

    /// 是否已有任何可用封面（刮削/115/视频帧）。
    private var hasAnyCover: Bool {
        if current.usesFrameCover || current.usesPan115Cover {
            return true
        }
        let cover = current.coverURL ?? ""
        let poster = current.posterURL ?? ""
        return !cover.isEmpty || !poster.isEmpty
    }

    /// 主封面来源文案：未刮削且无封面时不再写「刮削封面」。
    private var currentCoverLabel: String {
        if current.usesPan115Cover { return "当前：115 文件封面" }
        if current.usesFrameCover { return "当前：视频帧封面" }
        if hasAnyCover { return "当前：刮削封面" }
        return "暂无封面"
    }

    private func coverCircleButton(systemImage: String,
                                   action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .playerLiquidGlass(in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleButtonStyle())
    }

    private var moreMenu: some View {
        Menu {
            Button {
                showMatchEdit = true
            } label: {
                Label("修改匹配", systemImage: "pencil")
            }
            if !current.manuallyMatched {
                Button {
                    store.retryScraping()
                } label: {
                    Label("重新刮削", systemImage: "arrow.clockwise")
                }
                .disabled(store.isScraping || store.isScanning)
            }
            if let detailURL = current.metadata?.detailURL,
               let url = URL(string: detailURL) {
                Link(destination: url) {
                    Label("打开来源页面", systemImage: "safari")
                }
            }
            if store.progress(for: current.id) != nil {
                Button(role: .destructive) {
                    store.clearProgress(code: current.id)
                } label: {
                    Label("清除播放进度", systemImage: "trash")
                }
            }
            Button(role: .destructive) {
                showDeleteConfirm = true
            } label: {
                Label("删除此影片", systemImage: "trash")
            }
            .disabled(store.isScanning || store.isScraping)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .playerLiquidGlass(in: Circle())
                .contentShape(Circle())
        }
        .accessibilityLabel("更多")
    }

    // MARK: 内容区

    private var contentSection: some View {
        VStack(alignment: .leading, spacing: 22) {
            metaSection
            playSection
            if let metadata = current.metadata {
                infoSection(metadata)
                relatedActressesSection(metadata)
            } else {
                scrapeStateSection
            }
            filesSection
            coverSourceEntry
            matchEditEntry
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 110)
    }

    /// 评分 | 发行日期 | 时长；类型 | 原画 | 文件大小（两行）。
    @ViewBuilder
    private var metaSection: some View {
        let metadata = current.metadata
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                if let rating = metadata?.rating, !rating.isEmpty {
                    HStack(spacing: 6) {
                        Text("J")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 20, height: 20)
                            .background(Color.green,
                                        in: RoundedRectangle(cornerRadius: 5))
                        Text(ratingText(rating))
                            .font(.system(size: 16, weight: .semibold))
                    }
                    metaDivider
                }
                if let date = metadata?.releaseDate, !date.isEmpty {
                    Label(date, systemImage: "calendar")
                        .font(.system(size: 15))
                    metaDivider
                }
                if let duration = metadata?.duration, !duration.isEmpty {
                    Label(duration, systemImage: "clock")
                        .font(.system(size: 15))
                }
            }
            .foregroundStyle(.primary)

            HStack(spacing: 10) {
                if let tags = metadata?.tags, !tags.isEmpty {
                    Text(tags.prefix(4).joined(separator: " "))
                        .lineLimit(1)
                    metaDivider
                }
                Text("原画")
                if let size = totalSizeText {
                    metaDivider
                    Text(size)
                }
            }
            .font(.system(size: 15))
            .foregroundStyle(.secondary)
        }
    }

    private var metaDivider: some View {
        Text("|").foregroundStyle(.secondary)
    }

    private func ratingText(_ rating: String) -> String {
        if let value = Double(rating) {
            return String(format: "%.1f", value)
        }
        return rating
    }

    private var totalSizeText: String? {
        let total = current.files.reduce(Int64(0)) { $0 + $1.size }
        guard total > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: total,
                                         countStyle: .file)
    }

    // MARK: 播放

    /// 主玻璃胶囊播放钮（全宽）+ 上次进度。
    @ViewBuilder
    private var playSection: some View {
        let progress = store.progress(for: current.id)
        VStack(alignment: .leading, spacing: 10) {
            Button {
                let file = progress.flatMap { saved in
                    current.files.first(where: { $0.id == saved.fileID })
                } ?? current.preferredPlayableFile
                if let file {
                    playbackRequest = PlaybackRequest(
                        code: current.id, file: file)
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "play.fill")
                    Text(progress == nil ? "播放" : "继续播放")
                }
                .frame(maxWidth: .infinity, minHeight: 30)
                .hitRect()
            }
            .buttonStyle(GlassCapsuleButtonStyle(
                kind: .primary, compact: false))
            .disabled(current.files.isEmpty)

            if let progress {
                VStack(alignment: .leading, spacing: 6) {
                    if let fraction = progress.fraction {
                        ProgressView(value: fraction)
                            .tint(Color.accentColor)
                    }
                    HStack {
                        Text("上次看到 \(progress.positionText)"
                             + (progress.duration > 0
                                ? " / \(progress.durationText)" : ""))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            store.clearProgress(code: current.id)
                        } label: {
                            Text("清除进度").frame(minHeight: 28)
                        }
                        .buttonStyle(GlassCapsuleButtonStyle(
                            kind: .normal, compact: true))
                    }
                }
            }
        }
    }

    // MARK: 影片信息 / 类型胶囊

    private func infoRows(_ metadata: MovieMetadata) -> [(String, String)] {
        var rows: [(String, String)] = []
        if let lead = metadata.leadActress {
            rows.append(("主演", lead))
        }
        if let date = metadata.releaseDate, !date.isEmpty {
            rows.append(("发行日期", date))
        }
        if let duration = metadata.duration, !duration.isEmpty {
            rows.append(("时长", duration))
        }
        if let maker = metadata.maker, !maker.isEmpty {
            rows.append(("片商", maker))
        }
        if let series = metadata.series, !series.isEmpty {
            rows.append(("系列", series))
        }
        if let source = metadata.source, !source.isEmpty {
            rows.append(("来源", source))
        }
        return rows
    }

    /// 类型胶囊展示列表：有字幕时「有字幕」置顶，与
    /// 类型分类里的同名标签一致；刮削标签已有同名则去重。
    private var displayTags: [String] {
        let tags = current.metadata?.tags ?? []
        guard current.hasSubtitles else { return tags }
        return [LibraryEntry.subtitleTagName]
            + tags.filter { $0 != LibraryEntry.subtitleTagName }
    }

    /// 类型 -> 影片只算一次：此前每个胶囊渲染时都全量过滤
    /// 可见条目，详情页每次刷新跑 tags × entries 遍。
    private var tagEntriesByTag: [String: [LibraryEntry]] {
        // 只收集当前影片这几个类型：此前把全库每个类型都
        // 分组复制一遍，详情每次刷新都付全量代价。
        let wanted = Set(displayTags)
        guard !wanted.isEmpty else { return [:] }
        var grouped: [String: [LibraryEntry]] = [:]
        for entry in store.visibleEntries {
            for tag in entry.metadata?.tags ?? []
            where wanted.contains(tag) {
                grouped[tag, default: []].append(entry)
            }
        }
        // 「有字幕」与类型分类同口径：全部已导入且带字幕
        // 的条目（含未归类），点胶囊列出谁有字幕。
        if wanted.contains(LibraryEntry.subtitleTagName) {
            grouped[LibraryEntry.subtitleTagName] =
                store.entries.filter { $0.hasSubtitles }
        }
        return grouped
    }

    private func infoSection(_ metadata: MovieMetadata) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("影片信息")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.primary)
            if current.manuallyMatched {
                Label("手动匹配（重新扫描不会被自动刮削覆盖）",
                      systemImage: "person.crop.circle.badge.checkmark")
                    .font(.footnote)
                    .foregroundStyle(Color.accentColor)
            }
            VStack(alignment: .leading, spacing: 0) {
                let rows = infoRows(metadata)
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    infoRow(label: row.0, value: row.1)
                    if index < rows.count - 1 || !displayTags.isEmpty {
                        Divider().opacity(0.55)
                    }
                }
                if !displayTags.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("类型")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                        FlowTags(tags: displayTags,
                                 entriesByTag: tagEntriesByTag)
                    }
                    .padding(.top, 14)
                    .padding(.bottom, 4)
                }
            }
        }
    }

    private func infoRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .leading)
            Spacer(minLength: 0)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 12)
    }

    // MARK: 相关女优

    private func dedupedActresses(_ metadata: MovieMetadata) -> [String] {
        var seen = Set<String>()
        return metadata.actresses
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// 相关女优：圆形头像 + 名字 + 主演标横排；主演用 JavDB
    /// 真大头照且可点进其影片页，其他女优占位不进分类。
    @ViewBuilder
    private func relatedActressesSection(
        _ metadata: MovieMetadata
    ) -> some View {
        let actresses = dedupedActresses(metadata)
        if !actresses.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("相关女优")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.primary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(actresses, id: \.self) { name in
                            if name == metadata.leadActress {
                                NavigationLink {
                                    CategoryEntriesView(dimension: .actress,
                                                        value: name)
                                } label: {
                                    actressCell(name: name,
                                                metadata: metadata)
                                }
                                .buttonStyle(PressScaleButtonStyle(scale: 0.97))
                            } else {
                                actressCell(name: name, metadata: metadata)
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
    }

    private func actressCell(name: String,
                             metadata: MovieMetadata) -> some View {
        let isLead = name == metadata.leadActress
        return VStack(spacing: 8) {
            ActressAvatarView(
                name: name,
                avatarURL: isLead
                    ? metadata.leadActressAvatarURL : nil,
                customAvatarKey: store.customAvatarKey(
                    for: name),
                revision: Int(
                    store.actressProfile(for: name)?
                        .updatedAt.timeIntervalSince1970 ?? 0))
                .frame(width: 72, height: 72)
                .clipShape(Circle())
                .overlay {
                    Circle().stroke(AppTheme.separator, lineWidth: 0.5)
                }
            Text(name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(height: 34, alignment: .top)
            if isLead {
                Text("主演")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14),
                                in: Capsule())
            } else {
                Color.clear.frame(height: 21)
            }
        }
        .frame(width: 88)
        // 头像关触摸，整格热区：点头像与点名字一致响应。
        .hitRect()
    }

    // MARK: 刮削状态 / 文件 / 手动匹配

    @ViewBuilder
    private var scrapeStateSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch current.state {
            case .pending:
                Label("尚未刮削", systemImage: "clock")
                    .foregroundStyle(.primary)
            case .failed(let message):
                Label("刮削失败", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .success:
                EmptyView()
            }
            if !current.manuallyMatched {
                Button("重新刮削") { store.retryScraping() }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .normal, compact: false))
                    .disabled(store.isScraping || store.isScanning)
            }
        }
    }

    private var filesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text("网盘文件（\(current.files.count)）")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.primary)
            VStack(spacing: 10) {
                ForEach(current.files) { file in
                    fileRow(file)
                }
            }
            if current.files.count > 1,
               !selectedFileIDs.isEmpty {
                HStack(spacing: 12) {
                    Text("已选 \(selectedFileIDs.count) 个")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary)
                    Spacer()
                    Button("移出所选到未识别") {
                        requestMoveOut(current.files.filter {
                            selectedFileIDs.contains($0.id)
                        })
                    }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .normal, compact: true))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .surfaceCard()
            }
        }
    }

    private var moveConfirmMessage: String {
        let names = pendingMoveFiles.map { $0.name }
            .joined(separator: "\n")
        return names
            + "\n移出后原影片少 \(pendingMoveFiles.count) 个文件，"
            + "移出的每个文件单独一条进未识别，"
            + "再重新匹配封面和信息。"
    }

    private func requestMoveOut(_ files: [VideoFile]) {
        guard !files.isEmpty else { return }
        guard files.count < current.files.count else {
            moveMessage = "至少留一个文件在原影片里，不能全移出。"
            return
        }
        pendingMoveFiles = files
        showMoveConfirm = true
    }

    private func performMoveOut() {
        let files = pendingMoveFiles
        pendingMoveFiles = []
        do {
            try store.moveFilesToUnrecognized(
                entryID: current.id,
                fileIDs: files.map { $0.id })
            selectedFileIDs.subtract(files.map { $0.id })
        } catch {
            moveMessage = "移出失败：\(error.localizedDescription)"
        }
    }

    private func fileRow(_ file: VideoFile) -> some View {
        HStack(spacing: 10) {
            if current.files.count > 1 {
                Button {
                    if selectedFileIDs.contains(file.id) {
                        selectedFileIDs.remove(file.id)
                    } else {
                        selectedFileIDs.insert(file.id)
                    }
                } label: {
                    Image(systemName: selectedFileIDs
                        .contains(file.id)
                        ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selectedFileIDs
                            .contains(file.id)
                            ? Color.orange : Color.secondary)
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(selectedFileIDs.contains(file.id)
                    ? "取消选择" : "选择此文件")
            }
            Button {
                playbackRequest = PlaybackRequest(
                    code: current.id, file: file)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        Image(systemName: "play.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.name)
                                .font(.footnote)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Text(file.isPlayableByAVPlayer
                                 ? "原画直连播放"
                                 : ".\(file.fileExtension) · VLC 内核原画播放")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Text(file.sizeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    subtitleRows(file)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(GlassRowButtonStyle())
            if current.files.count > 1 {
                Button("移出") {
                    requestMoveOut([file])
                }
                .buttonStyle(GlassCapsuleButtonStyle(
                    kind: .normal, compact: true))
            }
        }
    }

    /// 网盘文件行下显示字幕原文件名：导入时同名匹配到的
    /// 外挂字幕逐个列完整文件名；无外挂但播放探测到内嵌
    /// 字幕轨显示「内嵌字幕」；已扫描确认无字幕显示
    /// 「无字幕」。旧缓存 subtitles 为 nil（尚未重扫、
    /// 状态未知）时不显示字幕行，避免误报无字幕。
    @ViewBuilder
    private func subtitleRows(_ file: VideoFile) -> some View {
        let subtitles = file.subtitles ?? []
        if !subtitles.isEmpty {
            ForEach(subtitles) { subtitle in
                subtitleRow(icon: "captions.bubble",
                            text: subtitle.name)
            }
        } else if current.hasEmbeddedSubtitles == true {
            subtitleRow(icon: "captions.bubble",
                        text: "内嵌字幕")
        } else if file.subtitles != nil {
            subtitleRow(icon: "captions.bubble",
                        text: "无字幕")
        }
    }

    private func subtitleRow(icon: String,
                             text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        // 与上方原文件名左对齐（播放图标 + 间距）。
        .padding(.leading, 34)
    }

    /// 主封面来源选择：刮削封面，或某个文件在 115 生成的封面。
    /// 选择后持久化，列表海报/详情头图/最近观看都优先显示；
    /// 115 封面先下载校验落盘，失败不改原偏好并提示。
    @ViewBuilder
    private var coverSourceEntry: some View {
        let panFiles = current.filesWithPan115Cover
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text("主封面")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.primary)
            Menu {
                Button {
                    setCover(fileID: nil)
                } label: {
                    if current.preferredPan115CoverFileID == nil
                        && !current.usesFrameCover {
                        Label("刮削封面（当前）", systemImage: "checkmark")
                    } else {
                        Text("刮削封面")
                    }
                }
                ForEach(panFiles) { file in
                    Button {
                        setCover(fileID: file.id)
                    } label: {
                        if current.preferredPan115CoverFileID == file.id {
                            Label("115 封面 · \(file.name)（当前）",
                                  systemImage: "checkmark")
                        } else {
                            Text("115 封面 · \(file.name)")
                        }
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    CachedImageView(
                        code: current.id,
                        urlString: current.coverURL ?? current.posterURL,
                        cacheKey: current.coverURL != nil
                            ? current.mainCoverCacheKey
                            : current.posterCacheKey,
                        mode: .fill,
                        cropRightHalf: current.posterNeedsRightHalfCrop,
                        maxPixelDimension: 300,
                        revision: store.coverRevision)
                        .frame(width: 54, height: 40)
                        .clipped()
                        .cornerRadius(6)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(currentCoverLabel)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text(panFiles.isEmpty
                             ? "暂无 115 生成封面，点下方按钮从 115 读取"
                             : "点此选择用 115 文件生成的封面作主封面")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer()
                    if isSettingCover {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .glassRowLabel()
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleButtonStyle(scale: 0.99))
            // 无 115 封面可选时菜单禁用；但已用视频帧/115 主
            // 封面时要能点开切回刮削封面。
            .disabled(isSettingCover
                      || (panFiles.isEmpty && !current.usesFrameCover
                          && !current.usesPan115Cover))
            .opacity(panFiles.isEmpty && !current.usesFrameCover
                     && !current.usesPan115Cover ? 0.55 : 1)

            // 手动入口：用户点了才去 115 拉该影片文件的生成
            // 封面（旧缓存无 thumbURL 时靠它补齐，不用重新导入）；
            // 已有 115 封面时也可点，重新读取最新封面。
            Button {
                readPan115Cover()
            } label: {
                HStack(spacing: 8) {
                    if isReadingPan115Cover {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.down.circle")
                    }
                    Text(isReadingPan115Cover
                         ? (store.pan115CoverReadStage
                            ?? "正在从 115 读取封面…")
                         : "从 115 读取封面")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .glassRowLabel()
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleButtonStyle(scale: 0.99))
            .disabled(isReadingPan115Cover || isSettingCover)
            if let pan115CoverMessage {
                Text(pan115CoverMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// 从 115 读取生成封面：成功后上方菜单即可选为 主封面；
    /// 失败把明确原因显示在按钮下方，不弹窗打断浏览。
    private func readPan115Cover() {
        guard !isReadingPan115Cover else { return }
        isReadingPan115Cover = true
        pan115CoverMessage = nil
        let code = current.id
        Task {
            do {
                let outcome = try await store.backfillPan115Thumbs(
                    code: code)
                pan115CoverMessage = outcome.message
                coverAspect = nil
            } catch {
                pan115CoverMessage =
                    "读取失败：\(error.localizedDescription)"
            }
            isReadingPan115Cover = false
        }
    }

    private func setCover(fileID: String?) {
        guard !isSettingCover else { return }
        isSettingCover = true
        coverAspect = nil
        Task {
            do {
                pan115CoverMessage =
                    try await store.setPreferredPan115Cover(
                        code: current.id, fileID: fileID)
            } catch {
                coverErrorMessage = error.localizedDescription
            }
            isSettingCover = false
        }
    }

    /// 手动匹配显式入口（更多菜单里也有）。
    private var matchEditEntry: some View {
        Button {
            showMatchEdit = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "pencil")
                    .font(.system(size: 16, weight: .semibold))
                VStack(alignment: .leading, spacing: 2) {
                    Text("修改匹配")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("番号不对时改番号重刮，或手动编辑标题/女优/封面")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(Color.accentColor)
            .frame(maxWidth: .infinity)
            .glassRowLabel()
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleButtonStyle(scale: 0.99))
    }
}

// MARK: - 类型胶囊流式排版

/// 类型标签胶囊：流式排版自动换行；提供 entriesByTag 时
/// 点胶囊进该类型影片网格。
struct FlowTags: View {
    let tags: [String]
    var entriesByTag: [String: [LibraryEntry]]?

    var body: some View {
        FlowLayout(spacing: 10, lineSpacing: 10) {
            ForEach(tags, id: \.self) { tag in
                if let entriesByTag {
                    NavigationLink {
                        EntryGridView(
                            title: tag,
                            entries: entriesByTag[tag] ?? [],
                            sortStorageKey: "tag:\(tag)")
                    } label: {
                        MetaCapsule(text: tag)
                    }
                    .buttonStyle(PressScaleButtonStyle())
                } else {
                    MetaCapsule(text: tag)
                }
            }
        }
    }
}

/// 流式布局（iOS 16 Layout 协议）：逐个量宽、放不下换行。
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize,
                      subviews: Subviews,
                      cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                widest = max(widest, x - spacing)
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        widest = max(widest, x > 0 ? x - spacing : 0)
        return CGSize(width: min(widest, maxWidth),
                      height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect,
                       proposal: ProposedViewSize,
                       subviews: Subviews,
                       cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y),
                          proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}


/// 封面全屏预览：黑底
/// aspect-fit，双指缩放 1–5x、放大后拖动平移、双击
/// 1x/2.5x 切换；未放大时点按、下滑或右上 X 关闭，
/// 放大时点按显隐关闭钮。
/// 缩放没反应根因：手势挂在 CachedImageView 上，
/// 而它内部 allowsHitTesting(false)（防封面溢出抢相邻
/// 格触摸），挂在上面的手势永远收不到触摸。现改为
/// 手势挂全屏透明容器层（contentShape 矩形满幅），
/// 图片只展示；捏合与拖动 simultaneous 并行识别，
/// 点按与双击 exclusively 区分。
struct CoverPreviewView: View {
    @Environment(\.dismiss) private var dismiss
    let code: String
    let urlString: String?
    let cacheKey: String?
    let revision: Int

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    /// 下滑关闭的跟随位移（未放大时）。
    @State private var dismissDrag: CGFloat = 0
    @State private var showChrome = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CachedImageView(
                code: code,
                urlString: urlString,
                cacheKey: cacheKey,
                mode: .fit,
                backdrop: .black,
                maxPixelDimension: 3000,
                revision: revision)
                .scaleEffect(scale)
                .offset(x: offset.width,
                        y: offset.height + dismissDrag)
                .allowsHitTesting(false)
            // 全屏手势层：图片关了触摸，靠这层收捏合/
            // 拖动/点按，满幅矩形热区不漏边。
            Color.clear
                .contentShape(Rectangle())
                .ignoresSafeArea()
                .gesture(magnifyGesture)
                .simultaneousGesture(dragGesture)
                .simultaneousGesture(tapGestures)
            if showChrome {
                VStack {
                    HStack {
                        Spacer()
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 16,
                                              weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .playerLiquidGlass(in: Circle())
                                .contentShape(Circle())
                        }
                        .accessibilityLabel("关闭预览")
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .transition(.opacity)
            }
        }
        .statusBarHidden(true)
    }

    private var magnifyGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                scale = min(max(lastScale * value, 1), 5)
            }
            .onEnded { _ in
                lastScale = scale
                if scale <= 1.01 { resetTransform() }
            }
    }

    private var dragGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                if scale > 1.01 {
                    offset = clampedOffset(CGSize(
                        width: lastOffset.width + value.translation.width,
                        height: lastOffset.height
                            + value.translation.height))
                } else if value.translation.height > 0 {
                    dismissDrag = value.translation.height
                }
            }
            .onEnded { value in
                if scale > 1.01 {
                    lastOffset = offset
                } else if value.translation.height > 110
                            || value.predictedEndTranslation.height > 220 {
                    dismiss()
                } else {
                    withAnimation(.easeOut(duration: 0.2)) {
                        dismissDrag = 0
                    }
                }
            }
    }

    private var tapGestures: some Gesture {
        TapGesture(count: 2)
            .exclusively(before: TapGesture(count: 1))
            .onEnded { result in
                switch result {
                case .first:
                    withAnimation(.easeInOut(duration: 0.25)) {
                        if scale > 1.01 {
                            resetTransform()
                            showChrome = true
                        } else {
                            scale = 2.5
                            lastScale = 2.5
                        }
                    }
                case .second:
                    if scale <= 1.01 {
                        dismiss()
                    } else {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showChrome.toggle()
                        }
                    }
                }
            }
    }

    private func resetTransform() {
        scale = 1
        lastScale = 1
        offset = .zero
        lastOffset = .zero
    }

    /// 平移不让图完全拖出屏幕：按缩放粗略限位。
    private func clampedOffset(_ proposed: CGSize) -> CGSize {
        let limitX = 220 * scale
        let limitY = 320 * scale
        return CGSize(
            width: min(max(proposed.width, -limitX), limitX),
            height: min(max(proposed.height, -limitY), limitY))
    }
}
