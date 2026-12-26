import SwiftUI
import UIKit

/// iPad 顶部标签栏额外占高：iPad 横竖屏标签栏都在
/// 顶部，悬浮顶栏/内容留白按 iPhone 算会压住首行；
/// iPad 各根页顶部统一多留 48，iPhone 一像素不动。
var noirIsPad: Bool {
    UIDevice.current.userInterfaceIdiom == .pad
}

var noirIPadTopExtra: CGFloat {
    noirIsPad ? 48 : 0
}

/// 媒体库首页：大标题 + 右上圆钮（搜索/排序/刷新），
/// 最近观看大卡横滑、识别影片横滑海报（评分角标 + 番号标题）、
/// 类型分类胶囊。女优分类在底部「女优」标签，只按主演女优。
/// 「识别影片」只放已识别（刮削成功且非文件名兜底）且未被
/// 移动进未归类文件夹的条目；未识别的在底部「未归类」标签。
struct LibraryView: View {
    @EnvironmentObject private var store: LibraryStore
    @State private var playbackRequest: PlaybackRequest?
    /// 上次随机播放抽中的条目 id：再点随机时避开
    /// 同一部（池里大于 1 部时），退出再点重新抽。
    @State private var lastRandomEntryID: String?
    /// 首页识别影片预览行与完整识别影片页共用同一
    /// 排序，就在首页控制：内页不设排序菜单，只跟随
    /// 这里的选择。canonical 键 library-home，旧内页
    /// recognized 键不再使用，首页当前选择优先。
    @State private var sortOrder: LibrarySortOrder =
        LibrarySortOrder.persisted(key: "library-home")
    /// 类型分类展开状态：默认收起只显示前 6 排
    /// （iPad 全部 277 个胶囊下滑卡顿，用户手动
    /// 展开才显示全部）；仅本次会话，重启回默认。
    @State private var genreExpanded = false

    private var visible: [LibraryEntry] { store.visibleEntries }

    var body: some View {
        // 可见条目/最近观看/类型分组每次渲染只算一次并向下传：
        // 此前各区块反复访问计算属性，全量过滤+分组+排序在
        // 一次 body 里跑很多遍，库越大越卡。
        let visibleEntries = visible
        let identifiedEntries = store.identifiedEntries
        let watching = store.continueWatching
        let groups = store.genreGroups
        return NavigationStack {
            Group {
                if visibleEntries.isEmpty && identifiedEntries.isEmpty {
                    emptyState
                } else {
                    GeometryReader { geometry in
                        ScrollView {
                            // 间距 10：类型胶囊行拍平进本
                            // LazyVStack 只画可见行（嵌套
                            // LazyVGrid 会把 277 个胶囊全
                            // 实例化，下滑卡顿）；区块间原
                            // 30 间距由各区块底部 20 补齐，
                            // 视觉间距不变。
                            LazyVStack(alignment: .leading, spacing: 10) {
                                progressBanner
                                if !watching.isEmpty {
                                    continueWatchingSection(
                                        watching,
                                        screenWidth: geometry.size.width)
                                        .padding(.bottom, 20)
                                }
                                identifiedSection(
                                    identifiedEntries,
                                    screenWidth: geometry.size.width)
                                    .padding(.bottom, 20)
                                genreSection(groups, screenWidth: geometry.size.width)
                            }
                            .padding(.top, 120 + noirIPadTopExtra)
                            .padding(.bottom, 120)
                        }
                        .fullBleedScroll()
                    }
                }
            }
            .overlay(alignment: .top) { header }
            .background(AppTheme.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .playerCover(item: $playbackRequest, store: store)
        }
        .immersiveStatusBar()
        .onChange(of: sortOrder) { order in
            order.persist(key: "library-home")
        }
    }

    // MARK: 头部

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            // 无标题无磨砂底板：左小电视圆钮点按随机
            // 播放（只在识别影片里抽），右搜索/排序/
            // 刷新三个等大等距圆钮，左右边距与内容
            // 对齐。图标外观/尺寸/位置不变，只加功能。
            Button {
                playRandomIdentified()
            } label: {
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(AppTheme.accent)
                    .frame(width: 44, height: 44)
                    .liquidGlass(in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(PressScaleButtonStyle())
            .disabled(store.identifiedEntries.isEmpty)
            .accessibilityLabel("随机播放")
            Spacer()
            NavigationLink {
                // 搜索结果跟随首页排序（与识别影片行/内页
                // 同一绑定），搜索页不设自己的排序。
                SearchView(embedded: true,
                           sharedSortOrder: $sortOrder)
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .liquidGlass(in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(PressScaleButtonStyle())
            .accessibilityLabel("搜索")
            Menu {
                ForEach(LibrarySortOrder.allCases) { order in
                    Button {
                        withAnimation(AppAnimation.standard) {
                            sortOrder = order
                        }
                        order.persist(key: "library-home")
                    } label: {
                        Label(
                            order.title,
                            systemImage: sortOrder == order
                                ? "checkmark" : order.systemImage)
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .liquidGlass(in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel("排序")
            GlassCircleButton(systemImage: "arrow.clockwise") {
                store.retryScraping()
            }
            .disabled(store.isScanning || store.isScraping)
            .opacity(store.isScanning || store.isScraping ? 0.45 : 1)
            .accessibilityLabel("刷新刮削")
        }
        .padding(.horizontal, AppTheme.pagePadding)
        .padding(.top, 8)
    }

    @ViewBuilder
    private var progressBanner: some View {
        if store.isScanning || store.isScraping {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(store.progressText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Button("取消", role: .destructive) { store.cancelWork() }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .destructive, compact: true))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .surfaceCard()
            .padding(.horizontal, AppTheme.pagePadding)
            .transition(.opacity.combined(with: .move(edge: .top)))
            .padding(.bottom, 20)
        } else if !store.progressText.isEmpty {
            Text(store.progressText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, AppTheme.pagePadding)
                .padding(.bottom, 20)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 24) {
            Color.clear.frame(height: 64)
            progressBanner
            Spacer()
            EmptyStateView(
                systemImage: "film.stack",
                title: store.entries.isEmpty
                    ? "媒体库是空的" : "暂无刮削成功的影片",
                message: store.entries.isEmpty
                    ? "去「网盘」页勾选文件夹或视频，点「导入」即可增量导入并自动刮削。"
                    : "只有封面、番号、信息全部一致且刮削成功的影片才显示在这里；未达标的影片可在「未归类」里查看处理。",
                buttonTitle: "去选择目录",
                buttonAction: { store.selectedTab = 2 })
            Spacer()
        }
    }

    // MARK: 最近观看

    private func continueWatchingSection(
        _ watching: [(entry: LibraryEntry, progress: PlaybackProgress)],
        screenWidth: CGFloat
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderLink(title: "最近观看",
                              count: watching.count) {
                EntryGridView(title: "最近观看",
                              entries: watching.map { $0.entry },
                              sortStorageKey: "recent")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                // LazyHStack：只创建可见卡片。此前普通 HStack
                // 一次性创建全部条目视图并触发全部封面加载。
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(watching, id: \.entry.id) { item in
                        Button {
                            play(item.entry, progress: item.progress)
                        } label: {
                            continueWatchingCard(
                                item.entry, item.progress,
                                width: recentCardWidth(screenWidth))
                        }
                        .buttonStyle(PressScaleButtonStyle(scale: 0.98))
                        .contextMenu {
                            NavigationLink {
                                DetailView(entry: item.entry)
                            } label: {
                                Label("查看详情", systemImage: "info.circle")
                            }
                            Button(role: .destructive) {
                                store.clearProgress(code: item.entry.id)
                            } label: {
                                Label("清除播放进度", systemImage: "trash")
                            }
                        }
                    }
                }
                .padding(.horizontal, AppTheme.pagePadding)
            }
        }
    }

    private func play(_ entry: LibraryEntry, progress: PlaybackProgress?) {
        let file = progress.flatMap { saved in
            entry.files.first(where: { $0.id == saved.fileID })
        } ?? entry.preferredPlayableFile
        if let file {
            playbackRequest = PlaybackRequest(code: entry.id, file: file)
        }
    }

    /// 小电视随机播放：只从识别影片（JavDB 刮削过、
    /// identifiedEntries）里抽，未归类不参与；只抽
    /// 有可播放文件的，池为空直接无操作不崩溃。
    /// 大于 1 部时避开上次抽中的，退出播放后再点
    /// 重新随机。播放走现有 play() 路径（有进度
    /// 续播、无进度播首选文件），不新写播放器。
    private func playRandomIdentified() {
        let pool = store.identifiedEntries.filter {
            $0.preferredPlayableFile != nil
        }
        guard !pool.isEmpty else { return }
        var candidates = pool
        if pool.count > 1, let lastRandomEntryID {
            let filtered = pool.filter { $0.id != lastRandomEntryID }
            if !filtered.isEmpty { candidates = filtered }
        }
        guard let entry = candidates.randomElement() else { return }
        lastRandomEntryID = entry.id
        play(entry, progress: store.progress(for: entry.id))
    }

    private func recentCardWidth(_ screenWidth: CGFloat) -> CGFloat {
        // iPad 宽屏继续观看大卡上限放宽到 640，
        // 不再是手机尺寸贴在左上角。
        if screenWidth >= 700 {
            return min(screenWidth * 0.55, 640, screenWidth - 48)
        }
        let fraction: CGFloat = screenWidth < 600 ? 0.84 : 0.60
        return min(screenWidth * fraction, 480, screenWidth - 32)
    }

    /// 大卡按发售封面原生比例完整显示不裁切；中央播放钮、
    /// 右下已看/总时长、底部进度条，下方标题 + 番号。
    private func continueWatchingCard(_ entry: LibraryEntry,
                                      _ progress: PlaybackProgress,
                                      width: CGFloat) -> some View {
        let playSize = max(48, min(60, width * 0.15))
        return VStack(alignment: .leading, spacing: 8) {
            CachedImageView(code: entry.code, urlString: entry.coverURL,
                            cacheKey: entry.mainCoverCacheKey,
                            mode: .fit, backdrop: AppTheme.background,
                            maxPixelDimension: 1000,
                            revision: store.coverRevision)
                .frame(width: width,
                       height: width / CoverLayout.releaseAspect)
                .clipped()
                .cornerRadius(max(10, min(14, width * 0.035)))
                .overlay {
                    Circle()
                        .fill(Color.black.opacity(0.45))
                        .frame(width: playSize, height: playSize)
                        .overlay {
                            Image(systemName: "play.fill")
                                .font(.title3)
                                .foregroundStyle(.white)
                        }
                }
                .overlay(alignment: .bottomTrailing) {
                    Text(progress.duration > 0
                            ? "\(progress.positionText)/\(progress.durationText)"
                            : progress.positionText)
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.55),
                                    in: RoundedRectangle(cornerRadius: 6))
                        .padding(8)
                }
                .overlay(alignment: .bottom) {
                    if let fraction = progress.fraction {
                        PlaybackProgressBar(fraction: fraction)
                    }
                }
            Text(entry.displayTitle)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(entry.code)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: width, alignment: .leading)
        .hitRect()
    }

    // MARK: 识别影片

    private func identifiedSection(_ identifiedEntries: [LibraryEntry],
                                   screenWidth: CGFloat) -> some View {
        posterRowSection(title: "识别影片",
                         entries: sortOrder.sorted(identifiedEntries),
                         screenWidth: screenWidth) {
            EntryGridView(title: "识别影片",
                          entries: identifiedEntries,
                          moveMode: .toFolder,
                          sortStorageKey: "library-home",
                          sharedSortOrder: $sortOrder,
                          showsSortMenu: false)
        }
    }

    private func posterRowSection<Destination: View>(
        title: String,
        entries: [LibraryEntry],
        screenWidth: CGFloat,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        // iPad 宽屏横滑海报放大到 150–185，手机保持原样。
        let cardWidth = screenWidth >= 700
            ? min(max(screenWidth / 7.5, 150), 185)
            : min(max(screenWidth / 4.3, 76), 130)
        return VStack(alignment: .leading, spacing: 12) {
            SectionHeaderLink(title: title, count: entries.count,
                              destination: destination)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(entries) { entry in
                        NavigationLink {
                            DetailView(entry: entry)
                        } label: {
                            PosterCell(
                                entry: entry,
                                progress: store.progress(for: entry.id),
                                coverRevision: store.coverRevision)
                                .equatable()
                                .frame(width: cardWidth)
                        }
                        .buttonStyle(PressScaleButtonStyle(scale: 0.97))
                        .contextMenu { posterContextMenu(entry) }
                    }
                }
                .padding(.horizontal, AppTheme.pagePadding)
            }
        }
    }

    @ViewBuilder
    private func posterContextMenu(_ entry: LibraryEntry) -> some View {
        if let file = entry.preferredPlayableFile {
            Button {
                playbackRequest = PlaybackRequest(code: entry.id, file: file)
            } label: {
                Label("播放", systemImage: "play.fill")
            }
        }
        if store.progress(for: entry.id) != nil {
            Button(role: .destructive) {
                store.clearProgress(code: entry.id)
            } label: {
                Label("清除播放进度", systemImage: "trash")
            }
        }
    }

    // MARK: 类型分类

    /// 类型区拍平进首页 LazyVStack：标题 + 胶囊行
    /// 都是 LazyVStack 直接子项，只画可见行。原先
    /// VStack 里嵌 LazyVGrid，网格高度等于全部内容，
    /// 277 个胶囊全实例化，下滑卡顿。行距 10 与
    /// 原网格一致，标题下间距 12（行距 10 + 2）。
    @ViewBuilder
    private func genreSection(
        _ groups: [(value: String, entries: [LibraryEntry])],
        screenWidth: CGFloat
    ) -> some View {
        // 标题行无箭头；右侧「展开/收起」手动切换：
        // 默认收起只画前 6 排（iPad 全显下滑卡），
        // 展开显示全部下滑到底，收起回 6 排。
        SectionHeader(title: "类型分类", count: groups.count)
            .padding(.vertical, 4)
            .padding(.bottom, 2)
            .overlay(alignment: .trailing) {
                Button(genreExpanded ? "收起" : "展开") {
                    withAnimation(AppAnimation.standard) {
                        genreExpanded.toggle()
                    }
                }
                .buttonStyle(GlassCapsuleButtonStyle(
                    kind: .selected, compact: true))
                .padding(.trailing, AppTheme.pagePadding)
            }
        if groups.isEmpty && store.formatGroups.allSatisfy(
            { $0.entries.isEmpty }) {
            Text("暂无类型数据，重新刮削后会按影片类型自动分类。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, AppTheme.pagePadding)
        } else {
            // 标签大胶囊：MKV/ISO/合并条目置顶 +
            // 类型标签，名字数量全显示。收起时只
            // 渲染前 6 排，展开才全部下滑到底。
            let allRows = TagCapsuleGrid.rows(
                formatGroups: store.formatGroups,
                genreGroups: groups,
                screenWidth: screenWidth)
            ForEach(genreExpanded
                    ? allRows
                    : Array(allRows.prefix(6))) { row in
                HStack(spacing: 10) {
                    ForEach(row.items) { item in
                        NavigationLink {
                            EntryGridView(
                                title: item.value,
                                entries: item.entries,
                                moveMode: item.moveMode,
                                sortStorageKey: item.sortKey)
                        } label: {
                            TagCapsuleView(
                                text: item.value,
                                count: item.entries.count,
                                kind: item.kind)
                        }
                        .buttonStyle(PressScaleButtonStyle())
                    }
                    // 末行不满列时补空位，胶囊宽度与
                    // 上面各行一致，不被拉宽。
                    if row.items.count < row.columnCount {
                        ForEach(0..<(row.columnCount
                                     - row.items.count),
                                id: \.self) { _ in
                            Color.clear.frame(height: 52)
                        }
                    }
                }
                .padding(.horizontal, AppTheme.pagePadding)
            }
        }
    }

}

// MARK: - 海报卡

/// 海报卡：竖版 2:3 格、圆角、右下评分角标、底部进度条；
/// 竖版正面封面填满格子（无竖版图裁发售封面右半正面），
/// 不留大黑边。下方番号粗体 + 标题次色两行。横滑与网格共用。
struct PosterCell: View, Equatable {
    let entry: LibraryEntry
    var progress: PlaybackProgress?
    /// 封面版本：进 Equatable 与图片 memoryKey，
    /// 主封面换图后格子不被 equatable 跳过、旧图不残留。
    var coverRevision: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .overlay {
                    CachedImageView(
                        code: entry.code, urlString: entry.posterURL,
                        cacheKey: entry.posterCacheKey, mode: .fill,
                        cropRightHalf: entry.posterNeedsRightHalfCrop,
                        maxPixelDimension: 420,
                        revision: coverRevision)
                }
                .clipped()
                .cornerRadius(10)
                // 不加逐格阴影：网格滚动时每格一次离屏渲染，
                // 是海报墙掉帧的常见来源；圆角+底色已足够分层。
                .overlay(alignment: .bottomTrailing) {
                    if let rating = ratingText {
                        RatingBadge(text: rating).padding(6)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if entry.files.count > 1 {
                        Text("\(entry.files.count) 文件")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(
                                Color.orange.opacity(0.9)))
                            .padding(6)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if entry.hasSubtitles {
                        Text("字幕")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(
                                Color.black.opacity(0.55)))
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let fraction = progress?.fraction {
                        PlaybackProgressBar(fraction: fraction)
                    }
                }
            Text(entry.code)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(entry.displayTitle)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 点击热区严格等于格子本身：封面图 fill 溢出格子
        // 左右时，溢出部分会抢相邻格子的触摸、让本格
        // 热区看起来整体偏移（竖屏点第一张要点到最左边
        // 才触发）。contentShape 锁定矩形热区，图片本身
        // 在 CachedImageView 里关触摸，只作展示。
        .contentShape(Rectangle())
    }

    private var ratingText: String? {
        guard let rating = entry.metadata?.rating, !rating.isEmpty
        else { return nil }
        if let value = Double(rating) {
            return String(format: "%.1f", value)
        }
        return rating
    }
}

// MARK: - 分类列表 / 网格

/// 全部标签页：
/// MKV/ISO 置顶 + 全部类型标签，胶囊等大网格，名字
/// 数量全显示。底板纯色跟随系统深浅色（深色纯黑、
/// 浅色纯白），标签纯色实底与底板拉开对比，全页
/// 无毛玻璃材质。
struct TagListView: View {
    @EnvironmentObject private var store: LibraryStore
    let groups: [(value: String, entries: [LibraryEntry])]

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                TagCapsuleGrid(
                    formatGroups: store.formatGroups,
                    genreGroups: groups,
                    screenWidth: geometry.size.width)
                    .padding(.horizontal,
                             AppTheme.pagePadding)
                    .padding(.top, 132)
                    .padding(.bottom, 120)
            }
            .fullBleedScroll()
        }
        .overlay(alignment: .top) {
            PageTopBar(title: "类型分类",
                       subtitle: "\(groups.count) 个类型")
        }
        // 底板用纯白/纯黑（systemBackground），不用分组灰：
        // 浅色类型胶囊是 systemGray6 浅灰，压在分组灰底上
        // 会同色隐形。白底 +
        // 浅灰胶囊、黑底 + 深灰胶囊，两处边界都清楚。
        .background(AppTheme.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .immersiveStatusBar()
    }
}

/// 标签胶囊网格（媒体库首页类型区与全部标签页共用）：
/// 手机竖屏 3 列、横屏 5 列、iPad 6 列，胶囊等宽等高
/// （高 52、圆角 26），名字+数量居中一行全显示，
/// 长名先缩字号（下限 0.75）不截断，数量永不截断。
/// MKV 蓝、ISO 紫纯色区分；类型胶囊浅色 systemGray6
/// 浅灰、深色 #2C2C2E，与白/黑底板拉开对比；全部
/// 颜色按系统深浅色切换，无毛玻璃。
struct TagCapsuleGrid: View {
    let formatGroups: [(value: String, entries: [LibraryEntry])]
    let genreGroups: [(value: String, entries: [LibraryEntry])]
    let screenWidth: CGFloat

    private var columnCount: Int {
        if UIDevice.current.userInterfaceIdiom == .pad,
           screenWidth >= 700 {
            return 6
        }
        return screenWidth >= 600 ? 5 : 3
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 10),
              count: columnCount)
    }

    /// 全部胶囊项（格式置顶 + 类型），首页拍平行与
    /// 全部标签页网格共用同一份顺序/去向/样式。
    static func items(
        formatGroups: [(value: String, entries: [LibraryEntry])],
        genreGroups: [(value: String, entries: [LibraryEntry])]
    ) -> [TagCapsuleItem] {
        formatGroups.map { group in
            TagCapsuleItem(
                value: group.value, entries: group.entries,
                kind: group.value == "MKV" ? .mkv
                    : group.value == "合并条目" ? .merged : .iso,
                moveMode: group.value == "合并条目"
                    ? .multiFileOnly : .none,
                sortKey: "format:\(group.value)")
        } + genreGroups.map { group in
            TagCapsuleItem(
                value: group.value, entries: group.entries,
                kind: .genre, moveMode: .none,
                sortKey: "genre:\(group.value)")
        }
    }

    struct Row: Identifiable {
        let id: Int
        let items: [TagCapsuleItem]
        let columnCount: Int
    }

    /// 按列数切行，供首页 LazyVStack 拍平只画可见行。
    static func rows(
        formatGroups: [(value: String, entries: [LibraryEntry])],
        genreGroups: [(value: String, entries: [LibraryEntry])],
        screenWidth: CGFloat
    ) -> [Row] {
        let columnCount: Int
        if UIDevice.current.userInterfaceIdiom == .pad,
           screenWidth >= 700 {
            columnCount = 6
        } else {
            columnCount = screenWidth >= 600 ? 5 : 3
        }
        let all = items(formatGroups: formatGroups,
                        genreGroups: genreGroups)
        return stride(from: 0, to: all.count,
                      by: columnCount).enumerated().map {
            offset, start in
            Row(id: offset,
                items: Array(all[start..<min(
                    start + columnCount, all.count)]),
                columnCount: columnCount)
        }
    }

    var body: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(Self.items(formatGroups: formatGroups,
                               genreGroups: genreGroups)) { item in
                NavigationLink {
                    EntryGridView(
                        title: item.value,
                        entries: item.entries,
                        moveMode: item.moveMode,
                        sortStorageKey: item.sortKey)
                } label: {
                    TagCapsuleView(
                        text: item.value,
                        count: item.entries.count,
                        kind: item.kind)
                }
                .buttonStyle(PressScaleButtonStyle())
            }
        }
    }
}

/// 单个标签胶囊项：名字/条目/样式/去向。
struct TagCapsuleItem: Identifiable {
    let value: String
    let entries: [LibraryEntry]
    let kind: TagCapsuleView.Kind
    let moveMode: EntryGridMoveMode
    let sortKey: String
    var id: String { sortKey }
}

/// 标签胶囊外观（等宽等高 52、圆角 26）：与改前
/// TagCapsuleGrid.capsule 完全一致，只抽成独立
/// 视图供首页拍平行复用。
struct TagCapsuleView: View {
    @Environment(\.colorScheme) private var colorScheme
    let text: String
    let count: Int
    let kind: Kind

    enum Kind { case mkv, iso, merged, genre }

    var body: some View {
        let dark = colorScheme == .dark
        let background: Color
        let foreground: Color
        switch kind {
        case .mkv:
            background = dark
                ? Color(red: 0.07, green: 0.23, blue: 0.36)
                : Color(red: 0.86, green: 0.93, blue: 1.0)
            foreground = dark
                ? Color(red: 0.39, green: 0.71, blue: 1.0)
                : Color(red: 0, green: 0.44, blue: 0.89)
        case .iso:
            background = dark
                ? Color(red: 0.24, green: 0.12, blue: 0.32)
                : Color(red: 0.94, green: 0.89, blue: 1.0)
            foreground = dark
                ? Color(red: 0.82, green: 0.55, blue: 1.0)
                : Color(red: 0.54, green: 0.27, blue: 0.67)
        case .merged:
            background = dark
                ? Color(red: 0.36, green: 0.20, blue: 0.04)
                : Color(red: 1.0, green: 0.93, blue: 0.82)
            foreground = dark
                ? Color(red: 1.0, green: 0.65, blue: 0.25)
                : Color(red: 0.85, green: 0.45, blue: 0)
        case .genre:
            // 浅色浅灰实底：首页与标签页底板都是纯白，
            // 白胶囊会隐形只剩文字飘着。
            background = dark
                ? Color(red: 0.17, green: 0.17, blue: 0.18)
                : Color(uiColor: .systemGray6)
            foreground = .primary
        }
        return HStack(spacing: 5) {
            Text(text)
                .font(.system(size: 15,
                              weight: kind == .genre
                                  ? .medium : .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text("\(count)")
                .font(.system(size: 13))
                .foregroundStyle(foreground.opacity(0.72))
                .lineLimit(1)
                .fixedSize()
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        // 玻璃胶囊底 + 极淡的原色染色：MKV/ISO/类型
        // 靠文字色与淡染色区分，等宽等高不变。
        .background(background.opacity(0.45), in: Capsule())
        .liquidGlass(in: Capsule())
        .contentShape(Capsule())
    }
}

/// 网格页批量移动模式：none 不提供移动（类型/女优/最近观看）；
/// toFolder 从识别影片/未归类未分组批量移动进未归类文件夹；
/// inFolder 在文件夹内可移出回未分组或移动到其他文件夹。
enum EntryGridMoveMode: Equatable {
    case none
    case toFolder
    case inFolder(String)
    /// 合并条目分类：移出到只剩一个文件后立即消失。
    case multiFileOnly
}

/// 完整网格页（区块「>」点进来）：三列小卡，可排序、长按播放/
/// 删除；「选择」进入多选模式，可勾选多部已导入影片批量删除
/// （只删媒体库导入记录，不删 115 网盘源文件），moveMode
/// 非 none 时还可批量移动到未归类文件夹/移出文件夹。
struct EntryGridView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    let title: String
    let entries: [LibraryEntry]
    var moveMode: EntryGridMoveMode = .none
    /// 本页排序记忆键。完整识别影片页传 library-home
    /// 并绑定首页状态、隐藏自己的排序菜单，只跟随
    /// 首页控制；其余完整网格页（最近/类型/演员/
    /// 文件夹/未归类/格式/标签）各记各的，返回
    /// 重进/重开 App 仍是上次在本页选的排序。
    let sortStorageKey: String
    /// 与首页共用的排序绑定（仅完整识别影片页传入）。
    var sharedSortOrder: Binding<LibrarySortOrder>?
    /// 是否显示本页排序菜单。完整识别影片页为 false，
    /// 顶栏只留「选择」，排序回首页改。
    var showsSortMenu: Bool
    @State private var sortOrder: LibrarySortOrder

    init(title: String,
         entries: [LibraryEntry],
         moveMode: EntryGridMoveMode = .none,
         sortStorageKey: String? = nil,
         sharedSortOrder: Binding<LibrarySortOrder>? = nil,
         showsSortMenu: Bool = true) {
        self.title = title
        self.entries = entries
        self.moveMode = moveMode
        let key = sortStorageKey ?? "grid:\(title)"
        self.sortStorageKey = key
        self.sharedSortOrder = sharedSortOrder
        self.showsSortMenu = showsSortMenu
        _sortOrder = State(
            initialValue: sharedSortOrder?.wrappedValue
                ?? LibrarySortOrder.persisted(key: key))
    }

    /// 当前生效排序：共用绑定优先（识别影片内页
    /// 跟随首页），否则本页自己的记忆。
    private var currentSortOrder: LibrarySortOrder {
        sharedSortOrder?.wrappedValue ?? sortOrder
    }

    private func setSortOrder(_ order: LibrarySortOrder) {
        if let sharedSortOrder {
            sharedSortOrder.wrappedValue = order
        } else {
            sortOrder = order
        }
        order.persist(key: sortStorageKey)
    }
    @State private var playbackRequest: PlaybackRequest?
    @State private var isSelecting = false
    @State private var selectedCodes: Set<String> = []
    @State private var showDeleteConfirm = false
    @State private var singleDeleteCode: String?
    @State private var showMovePicker = false
    /// 演员归类来源令牌：完成通知凭它认领本页。
    @State private var classifyToken = UUID()
    @State private var showCreateFolder = false
    @State private var newFolderName = ""
    @State private var moveMessage: String?
    // 子文件夹新建/重命名/删除（文件夹页内）。
    @State private var showCreateSubfolder = false
    @State private var subfolderName = ""
    @State private var renameSubfolderTarget: UncategorizedFolder?
    @State private var renameSubfolderText = ""
    @State private var deleteSubfolderTarget: UncategorizedFolder?

    // 自适应列数：compact 约 3–6 列，iPad regular
    // 封面更大、列数更多；封面 2:3 比例不变。
    private var columns: [GridItem] {
        AppTheme.posterGridColumns(
            regularWidth: horizontalSizeClass == .regular)
    }

    /// 传入的是进入页面时的快照；按番号映射到 store 最新条目：
    /// 删除后立即从网格消失，详情里改的主封面等更新返回即
    /// 生效，不用退出重进。
    private var displayedEntries: [LibraryEntry] {
        // 移动后立即从当前网格消失：toFolder 只留未分组的，
        // inFolder 只留还在该文件夹的。
        currentSortOrder.sorted(entries.compactMap {
            store.entry(code: $0.id)
        }.filter { entry in
            switch moveMode {
            case .none:
                return true
            case .toFolder:
                return entry.uncategorizedFolderID == nil
            case .inFolder(let folderID):
                return entry.uncategorizedFolderID == folderID
            case .multiFileOnly:
                return entry.files.count > 1
            }
        })
    }

    private var canDelete: Bool {
        !store.isScanning && !store.isScraping
    }

    /// 顶部留白（都显示全、别覆盖）：文件夹页 190 =
    /// 状态栏~54 + 顶栏 60 + 批量钮 52 + 顶栏下间距
    /// 12 + 空隙 12，初始子文件夹行/第一排封面完整
    /// 露在批量按钮下面；批量进度行展开时再 +52，
    /// 进度文字不压第一排。普通网格页 126。
    /// 底部普通 132（最后一排完整在 Dock 上方）、
    /// 多选 260（再让出多选栏，多选时同样不覆盖）。
    private var folderTopPadding: CGFloat {
        guard case .inFolder = moveMode else {
            return 126 + noirIPadTopExtra
        }
        return (store.batchFrameCoverProgressText == nil
            ? 190 : 242) + noirIPadTopExtra
    }

    var body: some View {
        let displayed = displayedEntries
        return ZStack(alignment: .top) {
            ScrollView {
            // 整页位置复位：全屏穿透滚动内容从屏幕顶算，
            // 顶部留白必须盖住状态栏+浮动顶栏(+批量截帧
            // 钮)再留空隙。此前靠 safeAreaInset 透明间隔，
            // 与 ignoresSafeArea 叠加后失效，整页上窜进
            // 状态栏底下。改内容自身显式 padding：文件夹
            // 页 190（状态栏~54+顶栏60+批量钮52+空隙，
            // 批量进度展开 242），普通网格页 126；底部
            // 132 保证滚到底最后一排完整露在 Dock 上面，
            // 多选时 260 再让出多选栏。往上滚时封面仍可
            // 从液态玻璃按键/Dock 底下透过。
            VStack(alignment: .leading, spacing: 0) {
            if case .inFolder(let folderID) = moveMode {
                subfoldersSection(parentID: folderID)
            }
            if displayed.isEmpty {
                EmptyStateView(systemImage: "film.stack", title: "暂无影片")
            } else {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(displayed) { entry in
                        if isSelecting {
                            Button {
                                toggleSelection(entry.id)
                            } label: {
                                selectableCell(entry)
                            }
                            .buttonStyle(PressScaleButtonStyle(scale: 0.97))
                        } else {
                            NavigationLink {
                                DetailView(entry: entry)
                            } label: {
                                PosterCell(
                                    entry: entry,
                                    progress: store.progress(
                                        for: entry.id),
                                    coverRevision: store.coverRevision)
                                    .equatable()
                            }
                            .buttonStyle(PressScaleButtonStyle(scale: 0.97))
                            .contextMenu {
                                if let file = entry.preferredPlayableFile {
                                    Button {
                                        playbackRequest = PlaybackRequest(
                                            code: entry.id, file: file)
                                    } label: {
                                        Label("播放",
                                              systemImage: "play.fill")
                                    }
                                }
                                Button(role: .destructive) {
                                    singleDeleteCode = entry.id
                                } label: {
                                    Label("删除此影片",
                                          systemImage: "trash")
                                }
                                .disabled(!canDelete)
                            }
                        }
                    }
                }
                .padding(.horizontal, AppTheme.pagePadding)
                .padding(.top, 16)
            }
            }
            .padding(.top, folderTopPadding)
            .padding(.bottom, isSelecting ? 260 : 132)
            }
            .fullBleedScroll()
        }
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
            PageTopBar(
                title: isSelecting
                    ? "已选 \(selectedCodes.count) 部" : title,
                subtitle: isSelecting
                    ? nil : "\(displayed.count) 部") {
                if isSelecting {
                    Button("取消") {
                        withAnimation(AppAnimation.standard) {
                            exitSelection()
                        }
                    }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .normal, compact: false))
                    // 胶囊定死自然尺寸，不被顶栏挤压
                    // （与「选择」同一修法）。
                    .fixedSize(horizontal: true, vertical: false)
                } else {
                    HStack(spacing: 8) {
                        // 新建文件夹只留小图标圆钮，排在
                        // 选择左边、与选择/排序同一排；
                        // 下方大条已去掉，封面整体上移。
                        if case .inFolder = moveMode {
                            GlassCircleButton(
                                systemImage:
                                    "folder.badge.plus",
                                tint: AppTheme.accent) {
                                subfolderName = ""
                                showCreateSubfolder = true
                            }
                            .accessibilityLabel("新建文件夹")
                        }
                        Button("选择") {
                            withAnimation(AppAnimation.standard) {
                                isSelecting = true
                                selectedCodes = []
                            }
                        }
                        .buttonStyle(GlassCapsuleButtonStyle(
                            kind: .normal, compact: false))
                        // 胶囊定死自然尺寸：曾被标题/部数
                        // 挤成竖空胶囊、字消失，标题过长
                        // 只截标题。
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(displayed.isEmpty || !canDelete)
                        if showsSortMenu {
                            Menu {
                                ForEach(
                                    LibrarySortOrder.allCases
                                ) { order in
                                    Button {
                                        withAnimation(
                                            AppAnimation.standard) {
                                            setSortOrder(order)
                                        }
                                    } label: {
                                        Label(
                                            order.title,
                                            systemImage:
                                                currentSortOrder
                                                    == order
                                                ? "checkmark"
                                                : order.systemImage)
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(
                                        systemName:
                                            "arrow.up.arrow.down")
                                        .font(.system(
                                            size: 15,
                                            weight: .semibold))
                                    Image(systemName: "chevron.down")
                                        .font(.system(
                                            size: 11,
                                            weight: .semibold))
                                }
                                .glassCapsuleLabel(
                                    kind: .normal, compact: false)
                            }
                            .accessibilityLabel("排序")
                        }
                    }
                }
            }
            if case .inFolder(let folderID) = moveMode {
                BatchFrameCoverBar(folderID: folderID)
                    .padding(.horizontal, AppTheme.pagePadding)
                    .padding(.top, 12)
            }
            }
        }
        .overlay(alignment: .bottom) {
            if isSelecting {
                selectionBar(displayed)
            }
        }
        .background(AppTheme.background.ignoresSafeArea())
        // 与根页统一隐藏系统导航栏、自绘等高顶栏：
        // push 进来内容不再被导航栏顶下移。
        .toolbar(.hidden, for: .navigationBar)
        .animation(AppAnimation.standard, value: isSelecting)
        .animation(AppAnimation.standard,
                   value: displayed.map { $0.id })
        .animation(AppAnimation.standard,
                   value: currentSortOrder)
        .confirmationDialog(
            "删除所选 \(selectedCodes.count) 部影片？",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("删除所选影片", role: .destructive) {
                store.deleteEntries(codes: selectedCodes)
                exitSelection()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除媒体库里的导入记录、播放进度与本地封面，"
                 + "不会删除 115 网盘里的源文件；之后重新导入"
                 + "同一文件还会再进来。")
        }
        .confirmationDialog(
            "删除这部影片？",
            isPresented: Binding(
                get: { singleDeleteCode != nil },
                set: { if !$0 { singleDeleteCode = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除此影片", role: .destructive) {
                if let code = singleDeleteCode {
                    store.deleteEntries(codes: [code])
                }
                singleDeleteCode = nil
            }
            Button("取消", role: .cancel) { singleDeleteCode = nil }
        } message: {
            Text("只删除媒体库导入记录，不会删除 115 网盘源文件。")
        }
        // 全页排序只在用户点选时写入。此前靠 @State
        // 初值 + onChange 回写：NavigationLink 目的地
        // 视图身份被复用/重建时，旧初值会在返回再进
        // 时盖掉已保存的选择，甚至被 onChange 写回。
        // 现在每次出现都按本页键重读持久化值；完整
        // 识别影片页键即 library-home 且绑定首页状态，
        // 内页无菜单、只跟随首页，返回/重开都一致。
        // 其余网格页重读各自的键，互不串。
        .onAppear {
            let persisted = LibrarySortOrder.persisted(
                key: sortStorageKey)
            if let sharedSortOrder {
                sharedSortOrder.wrappedValue = persisted
            } else {
                sortOrder = persisted
            }
        }
        .onChange(of: sortStorageKey) { key in
            if sharedSortOrder == nil {
                sortOrder = LibrarySortOrder.persisted(
                    key: key)
            }
        }
        .onChange(of: store.classificationCompletion) { completion in
            // 本页发起的归类完成：清勾选退多选并提示；
            // 其他网格页不认领。取消归类不走这里，勾选保留。
            guard let completion,
                  completion.token == classifyToken else { return }
            exitSelection()
            moveMessage = completion.message
            store.classificationCompletion = nil
        }
        .background(movePickerDialog)
        .playerCover(item: $playbackRequest, store: store)
        .immersiveStatusBar()
    }

    /// 文件夹页子文件夹区：新建/进入/重命名/删除子
    /// 文件夹（可多级），计数含更深层级。
    @ViewBuilder
    private func subfoldersSection(parentID: String) -> some View {
        let children = store.childUncategorizedFolders(of: parentID)
        VStack(alignment: .leading, spacing: 12) {
            // 新建文件夹大条已去掉（小图标在顶栏选择
            // 左边）；这里只列子文件夹行，在批量按钮
            // 下、封面网格上，可进入/长按重命名删除。
            if !children.isEmpty {
                VStack(spacing: 8) {
                    ForEach(children) { folder in
                        NavigationLink {
                            EntryGridView(
                                title: folder.name,
                                entries: store
                                    .entriesInUncategorizedFolder(
                                        folder.id),
                                moveMode: .inFolder(folder.id),
                                sortStorageKey:
                                    "folder:\(folder.id)")
                        } label: {
                            HStack(spacing: 12) {
                                GlassFileIcon(kind: .folder,
                                              size: 40)
                                Text(folder.name)
                                    .font(.system(
                                        size: 17, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(store.uncategorizedFolderEntryCount(folder.id)) 部")
                                    .font(.system(size: 14))
                                    .foregroundStyle(.secondary)
                                Image(systemName: "chevron.right")
                                    .font(.caption.bold())
                                    .foregroundStyle(.secondary)
                            }
                            .glassRowLabel()
                        }
                        .buttonStyle(PressScaleButtonStyle(
                            scale: 0.99))
                        .contextMenu {
                            Button {
                                renameSubfolderText = folder.name
                                renameSubfolderTarget = folder
                            } label: {
                                Label("重命名",
                                      systemImage: "pencil")
                            }
                            Button(role: .destructive) {
                                deleteSubfolderTarget = folder
                            } label: {
                                Label("删除文件夹",
                                      systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, AppTheme.pagePadding)
        .alert("新建文件夹", isPresented: $showCreateSubfolder) {
            TextField("文件夹名字", text: $subfolderName)
            Button("新建") {
                if store.createUncategorizedFolder(
                    name: subfolderName,
                    parentID: parentID) == nil {
                    moveMessage = "名字为空或同级已有同名文件夹。"
                }
            }
            Button("取消", role: .cancel) {}
        }
        .alert("重命名文件夹", isPresented: Binding(
            get: { renameSubfolderTarget != nil },
            set: { if !$0 { renameSubfolderTarget = nil } })
        ) {
            TextField("文件夹名字", text: $renameSubfolderText)
            Button("保存") {
                if let target = renameSubfolderTarget,
                   !store.renameUncategorizedFolder(
                       id: target.id,
                       name: renameSubfolderText) {
                    moveMessage = "名字为空或同级已有同名文件夹，"
                        + "未改名。"
                }
                renameSubfolderTarget = nil
            }
            Button("取消", role: .cancel) {
                renameSubfolderTarget = nil
            }
        }
        .confirmationDialog(
            "删除文件夹「\(deleteSubfolderTarget?.name ?? "")」？",
            isPresented: Binding(
                get: { deleteSubfolderTarget != nil },
                set: { if !$0 { deleteSubfolderTarget = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除文件夹", role: .destructive) {
                if let target = deleteSubfolderTarget {
                    store.deleteUncategorizedFolder(id: target.id)
                }
                deleteSubfolderTarget = nil
            }
            Button("取消", role: .cancel) {
                deleteSubfolderTarget = nil
            }
        } message: {
            Text("里面影片与子文件夹只上移一级，"
                 + "不删影片，不动 115 源文件。")
        }
    }

    private func selectableCell(_ entry: LibraryEntry) -> some View {
        let selected = selectedCodes.contains(entry.id)
        return PosterCell(entry: entry,
                          progress: store.progress(for: entry.id),
                          coverRevision: store.coverRevision)
            .equatable()
            .overlay(alignment: .topTrailing) {
                GlassCheckbox(isOn: selected, size: 26)
                    .padding(6)
                    .allowsHitTesting(false)
            }
            .opacity(selected ? 1 : 0.72)
            .hitRect()
    }

    /// 多选底部栏：形状与底部
    /// 标签栏一致的悬浮大圆角面板（圆角 30、材质底、
    /// 细描边、阴影、左右边距），浮在标签栏上方；
    /// 上行全选/已选数量/取消，下行三个等宽胶囊按钮
    /// 移动/演员归类/删除（图标+文字，无数量徽标，
    /// 不切边不换行）。所有网格页（含文件夹内）共用，
    /// 浮动 overlay 承载，网格从面板底下穿过；
    /// iPad 宽屏面板限 760 居中。跟随系统深浅色。
    private func selectionBar(_ displayed: [LibraryEntry]) -> some View {
        let allSelected = !displayed.isEmpty
            && selectedCodes.count == displayed.count
        let panelShape = RoundedRectangle(
            cornerRadius: 30, style: .continuous)
        return VStack(spacing: 10) {
            HStack(spacing: 8) {
                Button(allSelected ? "取消全选" : "全选") {
                    selectedCodes = allSelected
                        ? [] : Set(displayed.map { $0.id })
                }
                .buttonStyle(GlassCapsuleButtonStyle(
                    kind: allSelected ? .selected : .normal,
                    compact: true))
                .disabled(displayed.isEmpty)

                Spacer(minLength: 0)

                Text("已选 \(selectedCodes.count) 部")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()

                Spacer(minLength: 0)

                Button("取消") {
                    withAnimation(AppAnimation.standard) {
                        exitSelection()
                    }
                }
                .buttonStyle(GlassCapsuleButtonStyle(
                    kind: .normal, compact: true))
            }
            .padding(.horizontal, 2)

            HStack(spacing: 8) {
                selectionPillButton(
                    title: "移动", systemImage: "folder",
                    disabled: selectedCodes.isEmpty) {
                    showMovePicker = true
                }
                selectionPillButton(
                    title: "演员归类",
                    systemImage: "person.crop.circle",
                    disabled: selectedCodes.isEmpty) {
                    // 切女优页选演员；本页勾选与多选状态
                    // 保留，取消回来原样，成功凭令牌清勾选。
                    store.beginClassification(
                        codes: selectedCodes,
                        sourceToken: classifyToken)
                }
                selectionPillButton(
                    title: "删除", systemImage: "trash",
                    disabled: selectedCodes.isEmpty || !canDelete,
                    destructive: true) {
                    showDeleteConfirm = true
                }
            }
        }
        .padding(12)
        .frame(maxWidth: 760)
        .liquidGlass(in: panelShape)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
    }

    /// 多选栏胶囊按钮：等宽玻璃胶囊，图标+文字居中；
    /// 删除为 destructive（红字玻璃），其余普通玻璃。
    private func selectionPillButton(
        title: String, systemImage: String,
        disabled: Bool, destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: destructive ? .destructive : nil,
                      action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                Text(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 28)
        }
        .buttonStyle(GlassCapsuleButtonStyle(
            kind: destructive ? .destructive : .normal,
            compact: false))
        .disabled(disabled)
    }

    /// 批量移动目标选择：未归类各文件夹 + 新建文件夹；
    /// 在文件夹内时另有「移出文件夹」。
    @ViewBuilder
    private var movePickerDialog: some View {
        EmptyView()
            .confirmationDialog(
                "移动所选 \(selectedCodes.count) 部到",
                isPresented: $showMovePicker,
                titleVisibility: .visible
            ) {
                ForEach(store.uncategorizedFolders) { folder in
                    if moveMode != .inFolder(folder.id) {
                        // 带完整路径，区分不同父级下的同名
                        // 子文件夹，可直接移动进子文件夹。
                        Button(store.uncategorizedFolderPathName(
                            folder.id)) {
                            performMove(
                                to: folder.id,
                                folderName: store
                                    .uncategorizedFolderPathName(
                                        folder.id))
                        }
                    }
                }
                Button("新建文件夹…") {
                    newFolderName = ""
                    showCreateFolder = true
                }
                if case .inFolder = moveMode {
                    Button("移出文件夹") {
                        performMove(to: nil, folderName: nil)
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只是本地归类，不动 115 源文件与刮削数据。")
            }
            .alert("新建文件夹", isPresented: $showCreateFolder) {
                TextField("文件夹名字", text: $newFolderName)
                Button("新建并移动") {
                    // 在文件夹内新建时建为当前文件夹的子
                    // 文件夹；其余情况建顶层文件夹。
                    var parentID: String? = nil
                    if case .inFolder(let folderID) = moveMode {
                        parentID = folderID
                    }
                    if let folder = store.createUncategorizedFolder(
                        name: newFolderName, parentID: parentID) {
                        performMove(
                            to: folder.id,
                            folderName: store
                                .uncategorizedFolderPathName(
                                    folder.id))
                    } else {
                        moveMessage = "名字为空或同级已有同名"
                            + "文件夹，未移动。"
                    }
                }
                Button("取消", role: .cancel) {}
            }
            .alert("提示", isPresented: Binding(
                get: { moveMessage != nil },
                set: { if !$0 { moveMessage = nil } })
            ) {
                Button("好", role: .cancel) { moveMessage = nil }
            } message: {
                Text(moveMessage ?? "")
            }
    }

    private func performMove(to folderID: String?,
                             folderName: String?) {
        let moved = store.moveEntries(
            codes: selectedCodes, toUncategorizedFolder: folderID)
        exitSelection()
        moveMessage = folderName.map {
            "已移动 \(moved) 部到文件夹「\($0)」。"
        } ?? "已移出文件夹 \(moved) 部。"
    }

    private func toggleSelection(_ code: String) {
        withAnimation(AppAnimation.quick) {
            if selectedCodes.contains(code) {
                selectedCodes.remove(code)
            } else {
                selectedCodes.insert(code)
            }
        }
    }

    private func exitSelection() {
        isSelecting = false
        selectedCodes = []
    }
}

// MARK: - 未归类

/// 「批量截高清帧封面」按钮+进度：未归类主页截全部
/// 未归类（含文件夹内），文件夹页只截该文件夹；点击
/// 即执行当前范围全部影片，有封面也重截覆盖。
/// 手动触发，不自动跑；运行中显示第几部/共几部与取消。
struct BatchFrameCoverBar: View {
    @EnvironmentObject private var store: LibraryStore
    var folderID: String? = nil
    /// 设置页入口只借进度/取消/汇总行，按钮本体在
    /// 设置行 + 二次提醒里，不重复出大蓝按钮。
    var showsButton: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsButton {
            Button {
                store.startBatchFrameCovers(folderID: folderID)
            } label: {
                Label(store.isBatchFrameCoverRunning
                      ? "正在批量截高清帧…"
                      : "批量截高清帧封面",
                      systemImage: "photo.on.rectangle.angled")
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 28)
            }
            .buttonStyle(GlassCapsuleButtonStyle(
                kind: .primary, compact: false))
            .disabled(store.isBatchFrameCoverRunning)
            }
            if let text = store.batchFrameCoverProgressText {
                HStack(spacing: 8) {
                    if store.isBatchFrameCoverRunning {
                        ProgressView().controlSize(.small)
                    }
                    Text(text)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                    Spacer()
                    if store.isBatchFrameCoverRunning {
                        Button("取消", role: .destructive) {
                            store.cancelBatchFrameCovers()
                        }
                        .buttonStyle(GlassCapsuleButtonStyle(
                            kind: .destructive, compact: true))
                    }
                }
            }
        }
    }
}

/// 批量截高清帧手动选择页（设置入口跳未归类后弹出）：
/// 行依次全部未归类 / 未分组（不在文件夹里）/ 各顶层
/// 文件夹（含子文件夹影片）；勾选框整组勾/取消，点
/// 行尾 › 进里面逐部勾选，返回保留已选。选择存条目
/// id 集合天然去重（全部+分组+逐部重叠只算一次）。
/// 底下开始按钮显示已选部数，点开始二次提醒确认
/// 才跑；取消退出回未归类正常页。
struct BatchFrameSelectionView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedIDs: Set<String> = []
    @State private var showConfirm = false

    struct Group: Identifiable {
        let id: String
        let title: String
        let entries: [LibraryEntry]
    }

    /// 全部未归类 = 未分组 + 各文件夹内全部条目
    /// （与未归类计数/原全量批量范围同一口径）。
    private var allEntries: [LibraryEntry] {
        store.entries.filter {
            !$0.isIdentified || $0.uncategorizedFolderID != nil
        }
    }

    private var groups: [Group] {
        var result = [
            Group(id: "all", title: "全部未归类",
                  entries: allEntries),
            Group(id: "ungrouped",
                  title: "未分组（不在文件夹里）",
                  entries: store.uncategorizedUngroupedEntries)
        ]
        for folder in store.rootUncategorizedFolders {
            let subtree = store
                .uncategorizedFolderSubtreeIDs(folder.id)
            result.append(Group(
                id: folder.id, title: folder.name,
                entries: store.entries.filter {
                    guard let id = $0.uncategorizedFolderID
                    else { return false }
                    return subtree.contains(id)
                }))
        }
        return result
    }

    private var allSelected: Bool {
        !allEntries.isEmpty
            && selectedIDs.count >= allEntries.count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(groups) { group in
                        groupRow(group)
                    }
                }
                .padding(.horizontal, AppTheme.pagePadding)
                .padding(.top, 16)
                .padding(.bottom, 24)
            }
            .background(AppTheme.background.ignoresSafeArea())
            .navigationTitle("选择要批量截取的")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(allSelected ? "取消全选" : "全选") {
                        selectedIDs = allSelected
                            ? []
                            : Set(allEntries.map { $0.id })
                    }
                    .disabled(allEntries.isEmpty)
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    showConfirm = true
                } label: {
                    Text("开始截取（已选 \(selectedIDs.count) 部）")
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 28)
                }
                .buttonStyle(GlassCapsuleButtonStyle(
                    kind: .primary, compact: false))
                .disabled(selectedIDs.isEmpty
                          || store.isBatchFrameCoverRunning)
                .opacity(selectedIDs.isEmpty ? 0.5 : 1)
                .padding(.horizontal, AppTheme.pagePadding)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
            .confirmationDialog(
                "批量截高清帧封面？",
                isPresented: $showConfirm,
                titleVisibility: .visible
            ) {
                Button("开始截取") {
                    let ids = selectedIDs
                    dismiss()
                    store.startBatchFrameCovers(entryIDs: ids)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将处理已选 \(selectedIDs.count) 部，"
                     + "已有封面也会重新截并覆盖，失败保留"
                     + "旧封面。可能耗时较长。")
            }
        }
        .immersiveStatusBar()
    }

    private func groupRow(_ group: Group) -> some View {
        let ids = Set(group.entries.map { $0.id })
        let selectedCount = ids.intersection(selectedIDs).count
        let fullySelected = !ids.isEmpty
            && selectedCount == ids.count
        let isEmpty = group.entries.isEmpty
        return HStack(spacing: 12) {
            Button {
                if fullySelected {
                    selectedIDs.subtract(ids)
                } else {
                    selectedIDs.formUnion(ids)
                }
            } label: {
                // 全选实心勾、部分选半选标记、未选空框。
                ZStack {
                    Circle()
                        .fill(fullySelected || selectedCount > 0
                              ? AppTheme.accent
                              : Color.clear)
                        .overlay {
                            Circle().stroke(
                                fullySelected || selectedCount > 0
                                    ? AppTheme.accent
                                    : Color.secondary.opacity(0.6),
                                lineWidth: 2)
                        }
                        .frame(width: 28, height: 28)
                    if fullySelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 14,
                                          weight: .bold))
                            .foregroundStyle(.white)
                    } else if selectedCount > 0 {
                        Image(systemName: "minus")
                            .font(.system(size: 14,
                                          weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleButtonStyle())
            .disabled(isEmpty)
            .accessibilityLabel(
                fullySelected
                    ? "取消勾选\(group.title)"
                    : "勾选\(group.title)全部")
            NavigationLink {
                BatchFrameEntryPickerView(
                    title: group.title,
                    entries: group.entries,
                    selectedIDs: $selectedIDs)
            } label: {
                HStack(spacing: 8) {
                    Text(group.title)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(selectedCount > 0
                         ? "已选 \(selectedCount)/\(group.entries.count) 部"
                         : "\(group.entries.count) 部")
                        .font(.system(size: 14))
                        .foregroundStyle(
                            selectedCount > 0
                                ? AppTheme.accent : .secondary)
                        .lineLimit(1)
                        .fixedSize()
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleButtonStyle(scale: 0.99))
            .disabled(isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(AppTheme.cardBackground,
                    in: RoundedRectangle(
                        cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20,
                             style: .continuous)
                .stroke(fullySelected || selectedCount > 0
                        ? AppTheme.accent.opacity(0.7)
                        : AppTheme.separator.opacity(0.4),
                        lineWidth: fullySelected
                            || selectedCount > 0 ? 1.5 : 0.5)
        }
        // 未分组 0 部（或空文件夹）整行灰色不可选。
        .opacity(isEmpty ? 0.45 : 1)
    }
}

/// 逐部勾选页：封面缩略 + 番号/标题 + 勾选框，
/// 与选择页共用同一 id 集合，返回保留已选。
private struct BatchFrameEntryPickerView: View {
    @EnvironmentObject private var store: LibraryStore
    let title: String
    let entries: [LibraryEntry]
    @Binding var selectedIDs: Set<String>

    private var groupIDs: Set<String> {
        Set(entries.map { $0.id })
    }
    private var allSelected: Bool {
        !entries.isEmpty
            && groupIDs.isSubset(of: selectedIDs)
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(entries) { entry in
                    entryRow(entry)
                    Divider()
                        .padding(.leading, 76)
                }
            }
            .padding(.vertical, 8)
        }
        .background(AppTheme.background.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(allSelected ? "取消全选" : "全选本组") {
                    if allSelected {
                        selectedIDs.subtract(groupIDs)
                    } else {
                        selectedIDs.formUnion(groupIDs)
                    }
                }
                .disabled(entries.isEmpty)
            }
        }
        .safeAreaInset(edge: .bottom) {
            Text("本组已选 "
                 + "\(groupIDs.intersection(selectedIDs).count)"
                 + "/\(entries.count) 部，返回后点开始截取")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial)
        }
    }

    private func entryRow(_ entry: LibraryEntry) -> some View {
        let selected = selectedIDs.contains(entry.id)
        return Button {
            if selected {
                selectedIDs.remove(entry.id)
            } else {
                selectedIDs.insert(entry.id)
            }
        } label: {
            HStack(spacing: 12) {
                CachedImageView(
                    code: entry.code,
                    urlString: entry.posterURL,
                    cacheKey: entry.posterCacheKey,
                    mode: .fill,
                    cropRightHalf:
                        entry.posterNeedsRightHalfCrop,
                    maxPixelDimension: 160,
                    revision: store.coverRevision)
                    .frame(width: 44, height: 66)
                    .clipped()
                    .cornerRadius(6)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.code)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(entry.displayTitle)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                GlassCheckbox(isOn: selected, size: 26)
            }
            .padding(.horizontal, AppTheme.pagePadding)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleButtonStyle(scale: 0.99))
        .accessibilityLabel(
            selected ? "取消勾选\(entry.code)"
                     : "勾选\(entry.code)")
    }
}

/// 未归类页（底部第二标签）：未识别影片（文件名兜底/
/// 未刮削/刮削失败）批量导入后自动都在这里；可新建
/// 本地文件夹把影片批量移动进去归类（识别影片列表里
/// 也能批量移动过来），点「批量截高清帧封面」手动
/// 批量截帧作封面。
struct UncategorizedView: View {
    @EnvironmentObject private var store: LibraryStore
    @State private var showCreateFolder = false
    @State private var newFolderName = ""
    @State private var renameTarget: UncategorizedFolder?
    @State private var renameText = ""
    @State private var deleteTarget: UncategorizedFolder?
    @State private var folderMessage: String?
    @State private var subfolderParent: UncategorizedFolder?
    @State private var subfolderName = ""
    /// 设置入口跳来的批量截帧手动选择页呈现开关。
    @State private var showBatchSelection = false

    var body: some View {
        let ungrouped = store.uncategorizedUngroupedEntries
        // 主页只列顶层文件夹，子文件夹进文件夹页里看。
        let folders = store.rootUncategorizedFolders
        return NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    // 上边只留新建文件夹满宽一条；批量截
                    // 高清帧入口在设置，点后跳本页手动
                    // 勾选再二次提醒跑；文件夹内页的批量
                    // 按钮留原地全文件夹跑不变。
                    Button {
                        newFolderName = ""
                        showCreateFolder = true
                    } label: {
                        Label("新建文件夹", systemImage: "plus")
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 28)
                    }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .normal, compact: false))
                    .padding(.horizontal, AppTheme.pagePadding)
                    // 手动选择批量截帧的进度/取消/汇总
                    // 显示在本页顶部（设置页同一行也显示）。
                    if store.batchFrameCoverProgressText != nil {
                        BatchFrameCoverBar(showsButton: false)
                            .padding(.horizontal,
                                     AppTheme.pagePadding)
                    }
                    if folders.isEmpty && ungrouped.isEmpty {
                        EmptyStateView(
                            systemImage: "tray",
                            title: "没有未归类的影片",
                            message: "未识别的影片会出现在这里，"
                                + "可新建文件夹把它们归类。")
                            .padding(.top, 40)
                    }
                    if !folders.isEmpty {
                        foldersSection(folders)
                    }
                    if !ungrouped.isEmpty {
                        ungroupedSection(ungrouped)
                    }
                }
                .padding(.top, 72 + noirIPadTopExtra)
                .padding(.bottom, 120)
            }
            .fullBleedScroll()
            .background(AppTheme.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
        }
        .immersiveStatusBar()
        // 设置点批量截帧：切到本页后弹出手动选择页；
        // 呈现即清请求标记，切标签回来不重复弹。
        .onChange(of: store.batchFrameSelectionPending) {
            pending in
            if pending { presentBatchSelection() }
        }
        .onAppear {
            if store.batchFrameSelectionPending {
                presentBatchSelection()
            }
        }
        .fullScreenCover(isPresented: $showBatchSelection) {
            BatchFrameSelectionView()
                .environmentObject(store)
        }
        .alert("新建文件夹", isPresented: $showCreateFolder) {
            TextField("文件夹名字", text: $newFolderName)
            Button("新建") {
                if store.createUncategorizedFolder(
                    name: newFolderName) == nil {
                    folderMessage = "名字为空或已有同名文件夹。"
                }
            }
            Button("取消", role: .cancel) {}
        }
        .alert("重命名文件夹", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })
        ) {
            TextField("文件夹名字", text: $renameText)
            Button("保存") {
                if let target = renameTarget,
                   !store.renameUncategorizedFolder(
                       id: target.id, name: renameText) {
                    folderMessage = "名字为空或已有同名文件夹，"
                        + "未改名。"
                }
                renameTarget = nil
            }
            Button("取消", role: .cancel) { renameTarget = nil }
        }
        .confirmationDialog(
            "删除文件夹「\(deleteTarget?.name ?? "")」？",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除文件夹", role: .destructive) {
                if let target = deleteTarget {
                    store.deleteUncategorizedFolder(id: target.id)
                }
                deleteTarget = nil
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("里面影片只移回未分组，子文件夹上移为"
                 + "顶层，不删影片，不动 115 源文件。")
        }
        .alert("新建文件夹", isPresented: Binding(
            get: { subfolderParent != nil },
            set: { if !$0 { subfolderParent = nil } })
        ) {
            TextField("文件夹名字", text: $subfolderName)
            Button("新建") {
                if let parent = subfolderParent,
                   store.createUncategorizedFolder(
                       name: subfolderName,
                       parentID: parent.id) == nil {
                    folderMessage = "名字为空或同级已有同名文件夹。"
                }
                subfolderParent = nil
            }
            Button("取消", role: .cancel) {
                subfolderParent = nil
            }
        }
        .alert("提示", isPresented: Binding(
            get: { folderMessage != nil },
            set: { if !$0 { folderMessage = nil } })
        ) {
            Button("好", role: .cancel) { folderMessage = nil }
        } message: {
            Text(folderMessage ?? "")
        }
    }

    private func presentBatchSelection() {
        store.batchFrameSelectionPending = false
        // 等切标签动画过去再全屏呈现，避免呈现冲突被吞。
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.35) {
            showBatchSelection = true
        }
    }

    private func foldersSection(
        _ folders: [UncategorizedFolder]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // D 无卡纯列表：去掉大长玻璃卡，纯行 +
            // 行间细分割线，图标/名字/部数/箭头。
            VStack(spacing: 0) {
                ForEach(Array(folders.enumerated()),
                        id: \.element.id) { index, folder in
                    NavigationLink {
                        EntryGridView(
                            title: folder.name,
                            entries: store
                                .entriesInUncategorizedFolder(folder.id),
                            moveMode: .inFolder(folder.id),
                            sortStorageKey:
                                "folder:\(folder.id)")
                    } label: {
                        HStack(spacing: 12) {
                            GlassFileIcon(kind: .folder, size: 40)
                            Text(folder.name)
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                            Text("\(store.uncategorizedFolderEntryCount(folder.id)) 部")
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal,
                                 AppTheme.pagePadding)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleButtonStyle(scale: 0.99))
                    .contextMenu {
                        Button {
                            subfolderName = ""
                            subfolderParent = folder
                        } label: {
                            Label("新建文件夹",
                                  systemImage: "folder.badge.plus")
                        }
                        Button {
                            renameText = folder.name
                            renameTarget = folder
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            deleteTarget = folder
                        } label: {
                            Label("删除文件夹", systemImage: "trash")
                        }
                    }
                    if index < folders.count - 1 {
                        Divider()
                            .padding(.leading,
                                     AppTheme.pagePadding + 52)
                            .padding(.trailing,
                                     AppTheme.pagePadding)
                    }
                }
            }
        }
    }

    private func ungroupedSection(
        _ ungrouped: [LibraryEntry]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderLink(title: "未分组",
                              count: ungrouped.count) {
                EntryGridView(title: "未归类",
                              entries: ungrouped,
                              moveMode: .toFolder,
                              sortStorageKey: "uncategorized")
            }
            Text("点右上角进入列表，「选择」后可批量移动到文件夹。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, AppTheme.pagePadding)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(ungrouped) { entry in
                        NavigationLink {
                            DetailView(entry: entry)
                        } label: {
                            PosterCell(
                                entry: entry,
                                progress: store.progress(
                                    for: entry.id),
                                coverRevision: store.coverRevision)
                                .equatable()
                                .frame(width: 110)
                        }
                        .buttonStyle(PressScaleButtonStyle(scale: 0.97))
                    }
                }
                .padding(.horizontal, AppTheme.pagePadding)
            }
        }
    }
}

// MARK: - 搜索

/// 搜索页（媒体库右上角搜索钮打开）：搜番号、标题、主演女优、类型。
/// embedded=true 时由外层导航栈承载（媒体库内 push）。
struct SearchView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    var embedded: Bool = false
    /// 与媒体库首页共用的排序绑定（首页搜索入口传入）：
    /// 搜索结果跟随首页排序立即重排，本页不设排序菜单。
    /// 为 nil 时（独立打开）读持久化的 library-home。
    var sharedSortOrder: Binding<LibrarySortOrder>? = nil
    @State private var searchText = ""
    @State private var fallbackSortOrder: LibrarySortOrder =
        LibrarySortOrder.persisted(key: "library-home")
    /// 搜索结果缓存：打字时不再每敲一个字就全库
    /// 筛选+排序+动画重排（库大时明显卡顿）。
    /// 输入停顿 250ms 后才算一次，结果与改前一致。
    @State private var results: [LibraryEntry] = []
    // 搜索索引在 store 里按版本缓存、进 App 预缓冲
    // 备好，本页直接取用（字段范围不变）。

    private var currentSortOrder: LibrarySortOrder {
        sharedSortOrder?.wrappedValue ?? fallbackSortOrder
    }

    // 自适应列数同 EntryGridView，iPad regular 更大封面。
    private var columns: [GridItem] {
        AppTheme.posterGridColumns(
            regularWidth: horizontalSizeClass == .regular)
    }

    /// 按当前关键词算一次结果：范围与改前一致
    /// （番号/标题/主演/归类女优/类型），只是走
    /// 预建小写索引，不再逐条逐字段做本地化匹配。
    private func computeResults() {
        let keyword = searchText
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        let visibleEntries = store.visibleEntries
        guard !keyword.isEmpty else {
            results = currentSortOrder.sorted(visibleEntries)
            return
        }
        let index = store.searchIndex()
        results = currentSortOrder.sorted(visibleEntries.filter {
            index[$0.id]?.contains(keyword) ?? false
        })
    }

    var body: some View {
        Group {
            if embedded {
                content
            } else {
                NavigationStack { content }
            }
        }
        .immersiveStatusBar()
    }

    private var content: some View {
        ZStack(alignment: .top) {
            ScrollView {
                if results.isEmpty {
                    EmptyStateView(
                        systemImage: "magnifyingglass",
                        title: "没有符合条件的影片",
                        message: "试试番号、标题或女优名字的一部分。")
                        .padding(.top, 190 + noirIPadTopExtra)
                } else {
                    LazyVGrid(columns: columns, spacing: 18) {
                        ForEach(results) { entry in
                            NavigationLink {
                                DetailView(entry: entry)
                            } label: {
                                PosterCell(
                                    entry: entry,
                                    progress: store.progress(for: entry.id),
                                coverRevision: store.coverRevision)
                                    .equatable()
                            }
                            .buttonStyle(PressScaleButtonStyle(scale: 0.97))
                        }
                    }
                    .padding(.horizontal, AppTheme.pagePadding)
                    .padding(.top, 182 + noirIPadTopExtra)
                    .padding(.bottom, 132)
                }
            }
            .fullBleedScroll()
            // iPad 不给结果网格加动画：每次搜索都动画
            // 重排几千格是卡顿/重影来源，结果直接换；
            // iPhone 保持原动画不变。
            .animation(noirIsPad ? nil : AppAnimation.standard,
                       value: results.map { $0.id })
            VStack(spacing: 0) {
            PageTopBar(title: "搜索",
                       subtitle: "\(results.count) 部")
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索番号、标题、女优", text: $searchText)
                    .foregroundStyle(.primary)
                    .autocorrectionDisabled()
                if !searchText.isEmpty {
                    GlassCircleButton(systemImage: "xmark",
                                      size: 32) {
                        withAnimation(AppAnimation.fade) {
                            searchText = ""
                        }
                    }
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .liquidGlass(in: Capsule())
            .padding(.horizontal, AppTheme.pagePadding)
            .padding(.bottom, 6)
            .frame(maxWidth: AppTheme.pageMaxWidth)
            .frame(maxWidth: .infinity)
            }
        }
        .background(AppTheme.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            // 独立打开（无首页绑定）时按持久化的首页
            // 排序；有绑定时直接跟随首页当前选择。
            if sharedSortOrder == nil {
                fallbackSortOrder = LibrarySortOrder.persisted(
                    key: "library-home")
            }
            computeResults()
        }
        // 打字防抖：停顿 250ms 才搜一次，连续输入
        // 不反复全库筛选；清空立即恢复全部。
        .task(id: searchText) {
            // iPhone 现在不卡，保持打字即搜；iPad 才防抖。
            if searchText.isEmpty || !noirIsPad {
                computeResults()
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            computeResults()
        }
        .onChange(of: currentSortOrder) { _ in
            computeResults()
        }
        .onChange(of: store.entriesVersion) { _ in
            computeResults()
        }
    }
}

// MARK: - 失败列表

/// 刮削失败 + 未识别番号文件（媒体库首页已无入口，
/// 本页保留备用）。可重试全部、逐条修改匹配；
/// embedded 时由外层导航栈承载。
struct FailedListView: View {
    @EnvironmentObject private var store: LibraryStore
    var embedded: Bool = false
    @State private var matchTarget: MatchEditTarget?
    @State private var showClearConfirm = false

    var body: some View {
        Group {
            if embedded {
                content
            } else {
                NavigationStack { content }
            }
        }
        .immersiveStatusBar()
    }

    private var content: some View {
        let failed = store.failedEntries
        return ZStack(alignment: .top) {
            ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if failed.isEmpty
                    && store.unrecognizedFiles.isEmpty {
                    EmptyStateView(
                        systemImage: "checkmark.circle",
                        title: "没有失败项",
                        message: "全部影片都已刮削达标并进入媒体库。")
                }
                if !failed.isEmpty {
                    retryCard
                    failedSection
                }
                if !store.unrecognizedFiles.isEmpty {
                    unrecognizedSection
                }
                if !failed.isEmpty
                    || !store.unrecognizedFiles.isEmpty {
                    clearCard
                }
            }
            .padding(.horizontal, AppTheme.pagePadding)
            .padding(.top, 132)
            .padding(.bottom, 120)
            }
            .fullBleedScroll()
            PageTopBar(
                title: "失败与未识别",
                subtitle: "\(failed.count + store.unrecognizedFiles.count) 项待处理")
        }
        .background(AppTheme.groupedBackground.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .sheet(item: $matchTarget) { target in
            MatchEditView(target: target)
                .environmentObject(store)
                .liquidGlassSheet()
                .statusBarHidden(false)
                .persistentSystemOverlays(.automatic)
        }
        .confirmationDialog(
            "清除失败列表？",
            isPresented: $showClearConfirm,
            titleVisibility: .visible
        ) {
            Button("清除全部失败项", role: .destructive) {
                store.clearFailedList()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除全部未达标条目与未识别文件，媒体库里已达标的影片不受影响，网盘原文件也不会删。")
        }
    }

    private var clearCard: some View {
        Button(role: .destructive) {
            showClearConfirm = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "trash")
                    .font(.system(size: 16, weight: .semibold))
                Text("清除失败列表")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Text("\(store.failedEntries.count + store.unrecognizedFiles.count) 项")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.red)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(GlassRowButtonStyle())
        .disabled(store.isScraping || store.isScanning)
    }

    private var retryCard: some View {
        Button {
            store.retryScraping()
        } label: {
            HStack(spacing: 10) {
                if store.isScraping || store.isScanning {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 16, weight: .semibold))
                }
                Text(store.isScraping ? "正在重试…" : "重试全部未达标项")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Text("\(store.failedEntries.count) 部")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(GlassRowButtonStyle())
        .disabled(store.isScraping || store.isScanning)
    }

    private var failedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("未达标（\(store.failedEntries.count)）")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
            VStack(spacing: 0) {
                ForEach(Array(store.failedEntries.enumerated()),
                        id: \.element.id) { index, entry in
                    if index > 0 { Divider().padding(.leading, 16) }
                    failedRow(entry)
                }
            }
            .groupedCard()
        }
    }

    private func failedRow(_ entry: LibraryEntry) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(entry.code)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.primary)
                if entry.manuallyMatched {
                    Text("手动匹配")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14),
                                    in: Capsule())
                }
                Spacer()
                NavigationLink {
                    DetailView(entry: entry)
                } label: {
                    HStack(spacing: 2) {
                        Text("详情")
                            .font(.system(size: 14,
                                          weight: .semibold))
                        Image(systemName: "chevron.right")
                            .font(.caption2.bold())
                    }
                    .glassCapsuleLabel(kind: .normal,
                                       compact: true)
                }
                .buttonStyle(PressScaleButtonStyle())
            }
            Text(failureReason(entry))
                .font(.footnote)
                .foregroundStyle(.red)
            if let name = entry.files.first?.name {
                Text(name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Button("修改匹配") { matchTarget = .entry(entry) }
                .buttonStyle(GlassCapsuleButtonStyle(
                    kind: .normal, compact: true))
                .padding(.top, 2)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func failureReason(_ entry: LibraryEntry) -> String {
        if case .failed(let message) = entry.state {
            return message
        }
        if entry.metadata == nil {
            return "尚未刮削成功"
        }
        return "封面缺失或番号不一致，未进入影片库"
    }

    private var unrecognizedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("未识别番号的文件（\(store.unrecognizedFiles.count)）")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
            VStack(spacing: 0) {
                ForEach(Array(store.unrecognizedFiles.enumerated()),
                        id: \.element.id) { index, file in
                    if index > 0 { Divider().padding(.leading, 16) }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(file.name)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Text("文件名里没找到番号，可手动填番号刮削，或改名成 ABC-123.mp4 这类格式后重新扫描。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("修改匹配") {
                            matchTarget = .unrecognized(file)
                        }
                        .buttonStyle(GlassCapsuleButtonStyle(
                            kind: .normal, compact: true))
                        .padding(.top, 2)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .groupedCard()
        }
    }
}

// MARK: - 排序

enum LibrarySortOrder: String, CaseIterable, Identifiable {
    case recentlyAdded
    case releaseDate
    case rating
    case code

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recentlyAdded: return "添加时间"
        case .releaseDate: return "发行日期"
        case .rating: return "评分"
        case .code: return "番号"
        }
    }

    var systemImage: String {
        switch self {
        case .recentlyAdded: return "clock"
        case .releaseDate: return "calendar"
        case .rating: return "star"
        case .code: return "textformat.abc"
        }
    }

    /// 每页排序记忆：UserDefaults 按页键存 rawValue，
    /// 没选过/存的值无效时默认添加时间。
    static func persisted(key: String) -> LibrarySortOrder {
        let raw = UserDefaults.standard.string(
            forKey: "sortOrder." + key)
        return raw.flatMap(LibrarySortOrder.init(rawValue:))
            ?? .recentlyAdded
    }

    func persist(key: String) {
        UserDefaults.standard.set(
            rawValue,
            forKey: "sortOrder." + key)
    }

    func sorted(_ entries: [LibraryEntry]) -> [LibraryEntry] {
        // 主键相等时按番号/身份定序：切换排序后顺序
        // 确定变化，不依赖原数组顺序看起来像没生效。
        func tieBreak(_ left: LibraryEntry,
                      _ right: LibraryEntry) -> Bool {
            left.code != right.code
                ? left.code < right.code : left.id < right.id
        }
        switch self {
        case .recentlyAdded:
            return entries.sorted {
                let left = $0.metadata?.scrapedAt
                    ?? Date.distantPast
                let right = $1.metadata?.scrapedAt
                    ?? Date.distantPast
                return left != right ? left > right
                    : tieBreak($0, $1)
            }
        case .releaseDate:
            return entries.sorted {
                let left = $0.metadata?.releaseDate ?? ""
                let right = $1.metadata?.releaseDate ?? ""
                return left != right ? left > right
                    : tieBreak($0, $1)
            }
        case .rating:
            // 评分只解析一次：此前每次比较都 Double(String)。
            return entries
                .map { (entry: $0,
                        rating: Double($0.metadata?.rating ?? "") ?? 0) }
                .sorted {
                    $0.rating != $1.rating
                        ? $0.rating > $1.rating
                        : tieBreak($0.entry, $1.entry)
                }
                .map { $0.entry }
        case .code:
            return entries.sorted { tieBreak($0, $1) }
        }
    }
}

// MARK: - 女优

/// 分类维度：只按主演女优（每部第一位），男优/导演/配角不进分类。
enum CategoryDimension: String, CaseIterable, Identifiable {
    case actress

    var id: String { rawValue }
    var title: String { "演员" }
    var systemImage: String { "person.crop.rectangle" }

    func values(for entry: LibraryEntry) -> [String] {
        entry.effectiveCategoryActress.map { [$0] } ?? []
    }

    /// 主演女优 -> 影片，按数量降序。
    func groups(from entries: [LibraryEntry])
        -> [(value: String, entries: [LibraryEntry])] {
        var grouped: [String: [LibraryEntry]] = [:]
        for entry in entries {
            for value in values(for: entry) where !value.isEmpty {
                grouped[value, default: []].append(entry)
            }
        }
        return grouped.map { (value: $0.key, entries: $0.value) }
            .sorted {
                $0.entries.count != $1.entries.count
                    ? $0.entries.count > $1.entries.count
                    : $0.value < $1.value
            }
    }
}

/// 女优页：大标题 + 右侧搜索圆钮；自适应列真大头照 + 名字 + 部数。
/// 只显示主演女优，点头像进该女优影片页。
struct ActressGridView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showSearch = false
    @State private var searchText = ""
    /// 归类模式点选的目标演员（待弹窗确认改名与否）。
    @State private var classifyTarget: String?
    /// 当前分类页签：女优 / 女演员。归类选目标时
    /// 同样可切换，从任一分类里选目标。
    @State private var selectedCategory:
        ActressProfileCategory = .actress
    /// 长按编辑头像的目标。
    @State private var editorTarget: ActressAvatarEditTarget?
    /// 长按批量补封面的待确认计划（按封面缓存判定）。
    @State private var batchCoverPlan: ActressBatchCoverPlan?
    /// 长按「核对影片」双屏页目标。用 overlay 呈现
    /// （不用 sheet：sheet 定不住、会被拖走）；收起时
    /// 只剩悬浮胶囊，底层演员页照常操作，核对页的
    /// 路径/勾选/排序/滚动都保留。
    @State private var checkTarget: ActressCheckTarget?
    @State private var checkCollapsed = false

    /// 预计算好的演员格子数据：切换女优/女演员时
    /// 直接换现成名单，不再每次 body 现 filter 分组、
    /// 每格现扫 entries 找头像（2.5.3 切换延迟来源）。
    /// entries 引用保留给长按菜单/编辑头像/归类用。
    private struct PreparedActress: Identifiable {
        let name: String
        let entries: [LibraryEntry]
        let avatarURL: String?
        let customAvatarKey: String?
        let revision: Int
        var id: String { name }
    }

    /// 两类各自的预计算名单 + 对应的 entriesVersion。
    /// 失效：entriesVersion 变（导入/刮削/归类等改
    /// entries）或 actressProfiles 变（改分类/编辑或
    /// 删除自定义头像）时重算，见 body 上的 onChange；
    /// 页签切换本身不触发重算。
    @State private var preparedByCategory:
        [ActressProfileCategory: [PreparedActress]] = [:]
    @State private var preparedEntriesVersion = -1

    private func rebuildPrepared() {
        var byCategory:
            [ActressProfileCategory: [PreparedActress]] = [:]
        for group in store.actressGroups {
            let profile = store.actressProfile(for: group.value)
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
            let item = PreparedActress(
                name: group.value,
                entries: group.entries,
                avatarURL: avatarURL,
                customAvatarKey: profile?.customAvatarKey,
                revision: Int(
                    profile?.updatedAt
                        .timeIntervalSince1970 ?? 0))
            byCategory[profile?.category ?? .actress,
                       default: []].append(item)
        }
        preparedByCategory = byCategory
        preparedEntriesVersion = store.entriesVersion
    }

    // 自适应列数：iPad regular 头像更大，头像保持 1:1。
    private var columns: [GridItem] {
        AppTheme.actressGridColumns(
            regularWidth: horizontalSizeClass == .regular)
    }

    private var groups: [PreparedActress] {
        // 名单已按分类预计算好（内部保持影片数降序，
        // 与原 actressGroups 顺序一致）；切换页签只是
        // 换一份现成名单。缓存还没建好（首帧 onAppear
        // 前）或版本已变时现算一份兜底，保证不显示
        // 旧名单，onAppear/onChange 随后把缓存补上。
        let inCategory: [PreparedActress]
        if preparedEntriesVersion == store.entriesVersion {
            inCategory = preparedByCategory[selectedCategory]
                ?? []
        } else {
            inCategory = store.actressGroups
                .filter {
                    store.actressCategory(for: $0.value)
                        == selectedCategory
                }
                .map { group in
                    let profile = store.actressProfile(
                        for: group.value)
                    return PreparedActress(
                        name: group.value,
                        entries: group.entries,
                        avatarURL: group.entries
                            .first {
                                $0.effectiveLeadActress
                                    == group.value
                                    && !($0.metadata?
                                        .leadActressAvatarURL
                                        ?? "").isEmpty
                            }?.metadata?.leadActressAvatarURL
                            ?? group.entries
                                .compactMap {
                                    $0.metadata?
                                        .leadActressAvatarURL
                                }
                                .first { !$0.isEmpty },
                        customAvatarKey:
                            profile?.customAvatarKey,
                        revision: Int(
                            profile?.updatedAt
                                .timeIntervalSince1970 ?? 0))
                }
        }
        let keyword = searchText.trimmingCharacters(in: .whitespaces)
        guard showSearch, !keyword.isEmpty else { return inCategory }
        return inCategory.filter {
            $0.name.localizedCaseInsensitiveContains(keyword)
        }
    }

    /// 浮动顶栏（标题+分段+可选横幅/搜索）占高，
    /// 网格首行据此留白，滚动时从液态玻璃下穿过。
    private var actressTopInset: CGFloat {
        // 无标题：浮层占高（从屏幕顶算）状态栏~54 +
        // 顶边距 8 + Dock 式切换条 64 = 126；留白
        // 142 给切换条下面留 16 空隙，第一排头像
        // 完整露在切换条下面不被压。
        var inset: CGFloat = 142 + noirIPadTopExtra
        if store.pendingClassification != nil { inset += 68 }
        if store.isRefreshingActressInfo { inset += 42 }
        if store.isScraping, !store.progressText.isEmpty {
            inset += 56
        }
        // 搜索不再占第二行：双击后切换条原地变搜索框，
        // 网格只轻微下移 14 让位，不被搜索胶囊压住。
        if showSearch { inset += 14 }
        return inset
    }

    /// 女优 | 女演员照 Dock 栏满宽轨道（无搜索圆钮）：
    /// 单击切换，双击任一格切换条原地动画变成搜索框
    /// （搜双击的那一类），再双击搜索胶囊缩回。
    private var categoryPicker: some View {
        ActressCategorySearchBar(
            selection: $selectedCategory,
            isSearching: $showSearch,
            searchText: $searchText)
        .padding(.horizontal, AppTheme.pagePadding)
        .padding(.top, 8)
    }

    var body: some View {
        let actressGroups = groups
        return ZStack(alignment: .top) {
            if actressGroups.isEmpty {
                VStack {
                Spacer()
                EmptyStateView(
                    systemImage: "person.crop.rectangle",
                    title: searchText.isEmpty
                        ? "暂无\(selectedCategory.title)"
                        : "没有符合条件的\(selectedCategory.title)",
                    message: selectedCategory == .actress
                        ? "刮削成功后会自动按主演聚合到这里，长按卡片可编辑头像或改分类。"
                        : "在女优页长按卡片选「改为女演员」，或编辑头像保存后选女演员，她会出现在这里。")
                Spacer()
                }
                .padding(.top, actressTopInset)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 22) {
                        ForEach(actressGroups) { group in
                            if store.pendingClassification != nil {
                                // 归类模式：点演员是选归类目标，
                                // 不进该女优影片页。
                                Button {
                                    classifyTarget = group.name
                                } label: {
                                    actressCell(group)
                                }
                                .buttonStyle(
                                    PressScaleButtonStyle(scale: 0.97))
                                .contextMenu {
                                    actressMenu(group)
                                }
                            } else {
                                NavigationLink {
                                    CategoryEntriesView(
                                        dimension: .actress,
                                        value: group.name)
                                } label: {
                                    actressCell(group)
                                }
                                .buttonStyle(
                                    PressScaleButtonStyle(scale: 0.97))
                                .contextMenu {
                                    actressMenu(group)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, AppTheme.pagePadding)
                    .padding(.top, actressTopInset)
                    .padding(.bottom, 132)
                }
                .fullBleedScroll()
                // 网格换内容不做动画：此前按演员名单
                // 变化给整个 LazyVGrid 加动画，切换
                // 女优/女演员时几百格一起动画重排，
                // 就是卡顿延迟来源。内容直接换，气泡
                // 动画在切换条内部，不受影响。
            }
        }
        .overlay(alignment: .top) {
            VStack(alignment: .leading, spacing: 0) {
            categoryPicker
            if let pending = store.pendingClassification {
                classificationBanner(count: pending.codes.count)
            }
            if store.isRefreshingActressInfo {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在补齐演员头像…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, AppTheme.pagePadding)
                .padding(.top, 10)
            }
            if store.isScraping, !store.progressText.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(store.progressText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                    Spacer(minLength: 8)
                    Button("取消", role: .destructive) {
                        store.cancelWork()
                    }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .destructive, compact: true))
                }
                .padding(.horizontal, AppTheme.pagePadding)
                .padding(.top, 10)
            }
            }
        }
        .background(AppTheme.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .animation(AppAnimation.standard, value: showSearch)
        // selectedCategory 不加页面级动画：会把整个
        // 演员网格换内容动画化造成切换卡顿；气泡
        // 移动动画在切换条内部自带，保持原样。
        // 核对影片 overlay：展开时盖住本页；收起时只剩
        // 悬浮胶囊可点（核对页内部保证无全屏热区），
        // 本页滚动/点按/搜索/分类照常。id 按演员名，
        // 换演员重新打开是全新路径与勾选，不串上一位。
        .overlay {
            if let target = checkTarget {
                ActressCheckView(
                    actressName: target.name,
                    isCollapsed: $checkCollapsed,
                    onExit: {
                        checkTarget = nil
                        checkCollapsed = false
                    })
                .environmentObject(store)
                .id(target.name)
                .transition(.opacity.combined(
                    with: .move(edge: .bottom)))
            }
        }
        .animation(AppAnimation.standard,
                   value: checkTarget?.id)
        .sheet(item: $editorTarget) { target in
            ActressAvatarEditorView(target: target)
                .environmentObject(store)
                .liquidGlassSheet()
                .presentationDetents([.large])
        }
        .confirmationDialog(
            batchCoverPlan.map {
                "\($0.action.title)：「\($0.actress)」"
            } ?? "",
            isPresented: Binding(
                get: { batchCoverPlan != nil },
                set: { if !$0 { batchCoverPlan = nil } }),
            titleVisibility: .visible
        ) {
            if let plan = batchCoverPlan {
                if plan.eligibleCount > 0 {
                    Button("开始处理 \(plan.eligibleCount) 部") {
                        store.startActressBatchCover(
                            actress: plan.actress,
                            action: plan.action)
                        batchCoverPlan = nil
                    }
                }
                Button("取消", role: .cancel) {
                    batchCoverPlan = nil
                }
            }
        } message: {
            if let plan = batchCoverPlan {
                Text(batchCoverMessage(plan))
            }
        }
        .onAppear {
            if preparedEntriesVersion != store.entriesVersion {
                rebuildPrepared()
            }
        }
        // entries 变（导入/刮削新增/归类完成等）重算
        // 两类名单；actressProfiles 变（改分类立刻去
        // 对面、编辑/删除自定义头像立刻刷新）也重算。
        // 页签切换不改这两样，不触发重算。
        .onChange(of: store.entriesVersion) { _ in
            rebuildPrepared()
        }
        .onChange(of: store.actressProfiles) { _ in
            rebuildPrepared()
        }
        .immersiveStatusBar()
    }

    private func batchCoverMessage(
        _ plan: ActressBatchCoverPlan) -> String {
        var text = "「\(plan.actress)」归类共 \(plan.total) 部。"
            + "没有封面缓存 \(plan.eligibleCount) 部将"
            + (plan.action == .scrape ? "刮削" : "截高清帧")
            + "；已有封面缓存跳过 \(plan.skippedCoverCache) 部"
        if plan.skippedNoCode > 0 {
            text += "；没有封面缓存但无番号跳过 "
                + "\(plan.skippedNoCode) 部"
        }
        text += "。已有封面缓存的绝不重刮/重截。"
        if plan.eligibleCount == 0 {
            text += "没有需要处理的，不会请求 JavDB。"
        }
        return text
    }

    /// 长按卡片菜单：核对影片 / 编辑头像 / 批量补封面
    /// （只处理没有封面缓存的）/ 改分类 / 删自定义头像。
    /// 普通点按与归类点选不受影响（长按才出菜单）。
    @ViewBuilder
    private func actressMenu(
        _ group: PreparedActress
    ) -> some View {
        Button {
            checkCollapsed = false
            checkTarget = ActressCheckTarget(name: group.name)
        } label: {
            Label("核对影片", systemImage: "rectangle.split.1x2")
        }
        .disabled(store.isActressBatchCoverBusy)
        Button {
            editorTarget = ActressAvatarEditTarget(
                name: group.name, entries: group.entries)
        } label: {
            Label("编辑头像", systemImage: "person.crop.square")
        }
        .disabled(store.isActressBatchCoverBusy)
        Button {
            batchCoverPlan = store.actressBatchCoverPlan(
                actress: group.name, action: .scrape)
        } label: {
            Label("刮削归类影片（没封面缓存）",
                  systemImage: "wand.and.stars")
        }
        .disabled(store.isActressBatchCoverBusy)
        Button {
            batchCoverPlan = store.actressBatchCoverPlan(
                actress: group.name, action: .frame)
        } label: {
            Label("截高清帧归类影片（没封面缓存）",
                  systemImage: "photo.on.rectangle")
        }
        .disabled(store.isActressBatchCoverBusy)
        if store.actressCategory(for: group.name) == .actress {
            Button {
                store.setActressCategory(
                    group.name, category: .performer)
            } label: {
                Label("改为女演员", systemImage: "person.2")
            }
        } else {
            Button {
                store.setActressCategory(
                    group.name, category: .actress)
            } label: {
                Label("改为女优", systemImage: "person")
            }
        }
        if store.customAvatarKey(for: group.name) != nil {
            Button(role: .destructive) {
                store.deleteCustomAvatar(name: group.name)
            } label: {
                Label("删除自定义头像", systemImage: "trash")
            }
        }
    }

    /// 归类模式顶部横幅：已选数量 + 取消（回来源页，
    /// 勾选保留）。搜索照常可用，点演员弹改名确认。
    private func classificationBanner(count: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "person.crop.circle.badge.checkmark")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text("已选 \(count) 部，点一个演员归类到她名下")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 8)
            Button("取消") {
                classifyTarget = nil
                store.cancelClassification()
            }
            .buttonStyle(GlassCapsuleButtonStyle(
                kind: .normal, compact: true))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .liquidGlass(in: RoundedRectangle(
            cornerRadius: 16, style: .continuous))
        .padding(.horizontal, AppTheme.pagePadding)
        .padding(.top, 12)
        .confirmationDialog(
            "归类到「\(classifyTarget ?? "")」？",
            isPresented: Binding(
                get: { classifyTarget != nil },
                set: { if !$0 { classifyTarget = nil } }),
            titleVisibility: .visible
        ) {
            Button("归类并改名为「\(classifyTarget ?? "")」") {
                if let target = classifyTarget {
                    classifyTarget = nil
                    store.completeClassification(
                        actress: target, renameLead: true)
                }
            }
            Button("只归类不改名") {
                if let target = classifyTarget {
                    classifyTarget = nil
                    store.completeClassification(
                        actress: target, renameLead: false)
                }
            }
            Button("取消", role: .cancel) {
                // 只关弹窗，留在选演员模式。
                classifyTarget = nil
            }
        } message: {
            Text("所选 \(store.pendingClassification?.codes.count ?? 0) 部将归到该演员名下，并从原来的未归类/文件夹移出；115 源文件不动。改名会把详情主演名也改成该演员，只归类则保留原主演名。")
        }
    }

    private func actressCell(
        _ group: PreparedActress
    ) -> some View {
        VStack(spacing: 8) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    // 头像地址/自定义头像/revision 都是
                    // 预计算好的，格子 body 不再扫 entries。
                    ActressAvatarView(
                        name: group.name,
                        avatarURL: group.avatarURL,
                        customAvatarKey: group.customAvatarKey,
                        revision: group.revision)
                }
                .clipped()
                .cornerRadius(12)
            Text(group.name)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
            Text("\(group.entries.count) 部")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        // 头像图关了触摸（防溢出抢相邻格），整格加矩形
        // 热区：点头像/名字/部数任意处都进该女优页。
        .hitRect()
    }

}

/// 女优/女演员 Dock 式满宽切换条 + 双击原地变搜索：
/// 常态无搜索钮、选中气泡无描边只深色内嵌；手指
/// 按下立即切换（DragGesture minimumDistance 0，
/// 不等抬手、不等系统双击判定——2.5.3 单击+双击
/// 两套手势要等判定，就是切换延迟），双击判定改
/// 手动记时间：同格 0.35 秒内第二次按下开搜索。
/// 双击任一格切到该类并把同一条
/// 胶囊动画变成搜索框（同位置同高 64，图标文字淡出
/// 上移，放大镜+占位滑入并自动聚焦，右侧清除 ×）；
/// 再双击搜索胶囊（放大镜/空白区）动画缩回切换条
/// 并清搜索。过滤仍走 ActressGridView.groups 原逻辑。
private struct ActressCategorySearchBar: View {
    @Binding var selection: ActressProfileCategory
    @Binding var isSearching: Bool
    @Binding var searchText: String
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var searchFocused: Bool
    /// 本次触摸已触发的分类：DragGesture onChanged
    /// 会连续回调，靠它保证一次按下只切换一次，
    /// 手指滑到另一格不重复切换；抬手复位。
    @State private var pressedCategory:
        ActressProfileCategory?
    @State private var pressedAt = Date.distantPast
    /// 手动双击判定：上次按下时间+分类，同格
    /// 0.35 秒内第二次按下 = 双击开搜索。
    @State private var lastPressCategory:
        ActressProfileCategory?
    @State private var lastPressTime = Date.distantPast

    /// 手指按下即调用：立即切换（气泡动画由本条
    /// .animation(value: selection) 驱动，原样保留）；
    /// 同格快速第二次按下则按原样动画打开搜索。
    private func handlePress(
        _ category: ActressProfileCategory) {
        let now = Date()
        // 同一次触摸只触发一次；但若手势被系统取消
        // 没走 onEnded，标记超过 2 秒视为残留放行，
        // 不能把后续点按永久堵死。
        if pressedCategory != nil,
           now.timeIntervalSince(pressedAt) < 2 {
            return
        }
        pressedCategory = category
        pressedAt = now
        selection = category
        if lastPressCategory == category,
           now.timeIntervalSince(lastPressTime) < 0.35 {
            lastPressCategory = nil
            lastPressTime = .distantPast
            withAnimation(.spring(
                response: 0.38,
                dampingFraction: 0.86)) {
                isSearching = true
            }
        } else {
            lastPressCategory = category
            lastPressTime = now
        }
    }

    private var categories: [ActressProfileCategory] {
        ActressProfileCategory.allCases
    }
    private var selectedIndex: Int {
        categories.firstIndex(of: selection) ?? 0
    }
    private var bubbleFill: Color {
        colorScheme == .dark
            ? Color.black.opacity(0.42)
            : Color.white.opacity(0.55)
    }

    var body: some View {
        GeometryReader { geometry in
            let segmentWidth = geometry.size.width
                / CGFloat(max(categories.count, 1))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.clear)
                    .frame(height: 64)
                    .liquidGlass(in: Capsule())
                // 选中气泡：无描边（白边已去掉），搜索态
                // 淡出缩没，胶囊本体原地变成搜索框。
                RoundedRectangle(cornerRadius: 28,
                                 style: .continuous)
                    .fill(bubbleFill)
                    .shadow(color: .black.opacity(
                        colorScheme == .dark ? 0.35 : 0.12),
                        radius: 5, y: 2)
                    .frame(width: max(segmentWidth - 8, 0),
                           height: 56)
                    .offset(x: segmentWidth
                            * CGFloat(selectedIndex) + 4)
                    .opacity(isSearching ? 0 : 1)
                    .scaleEffect(isSearching ? 0.92 : 1)
                if isSearching {
                    searchContent
                        .transition(.opacity.combined(
                            with: .offset(x: -18)))
                } else {
                    segmentContent(segmentWidth: segmentWidth)
                        .transition(.opacity.combined(
                            with: .offset(y: -12)))
                }
            }
            .animation(.spring(response: 0.38,
                               dampingFraction: 0.86),
                       value: isSearching)
            .animation(.spring(response: 0.35,
                               dampingFraction: 0.8),
                       value: selection)
        }
        .frame(height: 64)
        .onChange(of: isSearching) { searching in
            if searching {
                // 等变形动画起步再聚焦，键盘与胶囊同步升起。
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.12) {
                    searchFocused = true
                }
            } else {
                searchFocused = false
            }
        }
    }

    private func segmentContent(
        segmentWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(categories.indices, id: \.self) { index in
                let category = categories[index]
                let isSelected = index == selectedIndex
                VStack(spacing: 3) {
                    Image(systemName: index == 0
                          ? "person.fill" : "person.2.fill")
                        .font(.system(size: 20,
                                      weight: .semibold))
                    Text(category.title)
                        .font(.system(size: 13,
                                      weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(isSelected
                                 ? AppTheme.accent
                                 : Color.primary.opacity(0.85))
                .frame(width: segmentWidth, height: 64)
                .contentShape(Rectangle())
                // 手指碰到就切换：DragGesture 0 距离
                // onChanged 在按下瞬间触发，不等抬手、
                // 不等系统区分单击/双击（2.5.3 延迟
                // 来源）。双击开搜索靠 handlePress
                // 手动记时间判定，功能与原来一致：
                // 第一下已切好类，第二下开搜索正好
                // 搜这一类。赋值不包 withAnimation：
                // 气泡/字色动画由本条
                // .animation(value: selection) 驱动。
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            handlePress(category)
                        }
                        .onEnded { _ in
                            pressedCategory = nil
                        })
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(category.title)
                .accessibilityAddTraits(
                    isSelected
                        ? [.isSelected, .isButton]
                        : [.isButton])
                .accessibilityHint("点按切换，双击搜索\(category.title)")
                .accessibilityAction {
                    // VoiceOver 点按走这里（拖动手势
                    // 对辅助功能不触发），只切换不开
                    // 搜索，与单击行为一致。
                    selection = category
                }
            }
        }
    }

    private var searchContent: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.secondary)
            TextField("搜索\(selection.title)",
                      text: $searchText)
                .frame(maxWidth: .infinity)
                .font(.system(size: 17))
                .foregroundStyle(.primary)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13,
                                      weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .liquidGlass(in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(PressScaleButtonStyle())
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 64)
        .contentShape(Capsule())
        // 双击搜索胶囊（放大镜/空白区）缩回切换条并
        // 清搜索；simultaneous 不挡单击聚焦/移光标。
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                withAnimation(.spring(
                    response: 0.38,
                    dampingFraction: 0.86)) {
                    isSearching = false
                    searchText = ""
                }
            })
    }
}

/// 某位主演女优的影片网格：复用完整网格页（排序/长按播放/
/// 多选删除一致），条目按主演女优过滤后传入。
struct CategoryEntriesView: View {
    @EnvironmentObject private var store: LibraryStore
    let dimension: CategoryDimension
    let value: String

    var body: some View {
        EntryGridView(
            title: value,
            entries: store.actressGroups
                .first(where: { $0.value == value })?.entries ?? [],
            sortStorageKey: "actress:\(value)")
            .immersiveStatusBar()
    }
}
