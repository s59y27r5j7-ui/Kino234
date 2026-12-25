import SwiftUI

/// 长按演员卡片「核对影片」的目标。
struct ActressCheckTarget: Identifiable {
    let name: String
    var id: String { name }
}

/// 核对页下边网盘排序（与上边番号列表排序完全独立，
/// 各自记忆）。文件夹恒排在视频前面，组内按所选规则。
enum ActressCheckDriveSort: String, CaseIterable, Identifiable {
    case filename
    case modified
    case size

    var id: String { rawValue }
    var title: String {
        switch self {
        case .filename: return "文件名"
        case .modified: return "修改时间"
        case .size: return "文件大小"
        }
    }

    func sorted(_ items: [DriveItem]) -> [DriveItem] {
        items.sorted { left, right in
            if left.isDirectory != right.isDirectory {
                return left.isDirectory
            }
            switch self {
            case .filename:
                return left.name.localizedStandardCompare(right.name)
                    == .orderedAscending
            case .modified:
                let leftDate = left.modifiedAt ?? .distantPast
                let rightDate = right.modifiedAt ?? .distantPast
                if leftDate != rightDate { return leftDate > rightDate }
                return left.name.localizedStandardCompare(right.name)
                    == .orderedAscending
            case .size:
                if left.size != right.size { return left.size > right.size }
                return left.name.localizedStandardCompare(right.name)
                    == .orderedAscending
            }
        }
    }
}

/// 演员核对影片双屏页：上边该演员归类番号列表，
/// 下边 115 网盘当前目录。固定各占一半、中间小间隔，
/// 不可拖动比例；上下各自滑动、各自排序。正常网盘
/// 导入页不变，本页只从长按演员头像进入。
/// 下边选中视频/子文件夹后点「导入到未归类」：
/// 不弹刮削/截帧，选中几个视频未归类就几条单独条目，
/// 原归类条目同步减少（见 LibraryStore 核对导入）。
///
/// 呈现方式是演员页上的 overlay（不用 sheet，定不住）：
/// 展开时盖住演员页；顶栏上滑收起成悬浮胶囊，展开内容
/// 仍留在视图树里（只隐藏+关触摸），路径/勾选/上下
/// 排序/滚动位置全部保留，底层演员页恢复可操作；
/// 点胶囊原样展开。真正退出只有展开态左上返回圆钮
/// （收起态胶囊没有退出钮），退出走 onExit 由父页
/// 清掉目标、整页销毁。
struct ActressCheckView: View {
    @EnvironmentObject private var store: LibraryStore

    let actressName: String
    /// 是否收起成悬浮胶囊（父页持有，退出时一并复位）。
    @Binding var isCollapsed: Bool
    /// 真正退出：父页清 checkTarget 销毁本页。
    let onExit: () -> Void

    /// 收起胶囊的纵向位置：0 = 贴近顶部（安全区下
    /// 8pt），可拖到接近底部标签栏上方。拖动中记录
    /// 起始偏移，松手停在钳制后的位置。
    @State private var pillOffsetY: CGFloat = 0
    @State private var pillDragStartOffset: CGFloat?

    /// 上边排序记忆（独立键，默认番号；不影响首页/
    /// 演员详情/下边网盘的排序）。
    @AppStorage("sortOrder.actress-check-top")
    private var topSortRaw: String = LibrarySortOrder.code.rawValue
    /// 下边排序记忆（独立键，默认文件名）。
    @AppStorage("sortOrder.actress-check-bottom")
    private var bottomSortRaw: String =
        ActressCheckDriveSort.filename.rawValue

    /// 下边目录路径栈：根目录 115 起，点文件夹进一层，
    /// 点路径任意一层跳回去。每次打开从根目录开始，
    /// 不记上次位置（避免进错演员的文件夹对不上）。
    @State private var path: [(cid: String, name: String)] =
        [("0", "115")]
    @State private var items: [DriveItem] = []
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var loadGeneration = 0
    @State private var hasLoadedOnce = false
    /// 显式勾选（跨目录累计）：文件夹整选记文件夹本身，
    /// 导入时递归扫。已选文件夹里取消勾选的子项记在
    /// excludedIDs，导入扫描时跳过，不重复计数。
    @State private var selected: [String: DriveItem] = [:]
    @State private var excludedIDs: Set<String> = []
    @State private var isImporting = false
    @State private var alertMessage: String?
    @State private var showLogin = false

    private var topSort: LibrarySortOrder {
        LibrarySortOrder(rawValue: topSortRaw) ?? .code
    }

    private var bottomSort: ActressCheckDriveSort {
        ActressCheckDriveSort(rawValue: bottomSortRaw) ?? .filename
    }

    /// 上边条目：与演员页同一分组口径（手动归类优先，
    /// 其次主演），只列番号对照查重。
    private var topEntries: [LibraryEntry] {
        let grouped = store.actressGroups.first {
            $0.value == actressName
        }?.entries ?? store.entries.filter {
            $0.effectiveCategoryActress == actressName
                && $0.isLibraryVisible
        }
        return topSort.sorted(grouped)
    }

    /// 下边当前目录行：子文件夹 + 视频，字幕隐藏不计数。
    private var visibleItems: [DriveItem] {
        bottomSort.sorted(items.filter {
            $0.isDirectory || $0.isVideo
        })
    }

    private var isBusy: Bool {
        isImporting || store.isScanning || store.isScraping
            || store.isBackupWorking
    }

    var body: some View {
        // GeometryReader 只为拿到 overlay 容器高度给
        // 胶囊拖动钳制用；它和 ZStack 本身不产生热区，
        // 收起时只有胶囊能点，底层演员页不被挡。
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                if !isCollapsed {
                    // 展开态底色盖住演员页并挡住其触摸；
                    // 收起时整块移除，不留全屏热区。
                    AppTheme.background
                        .ignoresSafeArea()
                }
                expandedContent
                    .opacity(isCollapsed ? 0 : 1)
                    .scaleEffect(isCollapsed ? 0.98 : 1)
                    .allowsHitTesting(!isCollapsed)
                    .accessibilityHidden(isCollapsed)
                if isCollapsed {
                    collapsedPill(containerSize: geometry.size)
                        .transition(.move(edge: .top)
                            .combined(with: .opacity))
                }
            }
            .frame(width: geometry.size.width,
                   height: geometry.size.height,
                   alignment: .top)
        }
        .animation(AppAnimation.standard, value: isCollapsed)
        // 登录 sheet / 导入结果 alert 挂在根部：展开、
        // 收起两种状态下都能正常弹出。
        .sheet(isPresented: $showLogin) {
            LoginView()
                .environmentObject(store)
                .statusBarHidden(false)
                .persistentSystemOverlays(.automatic)
        }
        .alert("核对导入",
               isPresented: Binding(
                   get: { alertMessage != nil },
                   set: { if !$0 { alertMessage = nil } })) {
            Button("好", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
        .onAppear {
            if !hasLoadedOnce {
                hasLoadedOnce = true
                Task { await loadCurrent() }
            }
        }
        .onChange(of: store.isLoggedIn) { loggedIn in
            if loggedIn { Task { await loadCurrent() } }
        }
        .immersiveStatusBar()
    }

    /// 展开态：顶栏（抓手 + 返回 + 标题）+ 上下双卡
    /// + 底部导入栏。收起时整块隐藏但不销毁，
    /// 列表滚动/勾选/路径原样保留。
    private var expandedContent: some View {
        VStack(spacing: 0) {
            expandedHeader
            GeometryReader { geometry in
                // 固定比例：上下卡各占可用高度一半，
                // 中间只留 12 间隔，底部导入栏固定高，
                // 列表填满卡片内部滑动，不留大空白。
                let bottomBarHeight: CGFloat = 64
                let cardHeight = max(
                    160,
                    (geometry.size.height - bottomBarHeight - 24) / 2)
                VStack(spacing: 12) {
                    topCard
                        .frame(height: cardHeight)
                    bottomCard
                        .frame(height: cardHeight)
                    bottomBar
                        .frame(height: bottomBarHeight)
                }
                .padding(.horizontal, AppTheme.pagePadding)
                .padding(.bottom, 12)
            }
        }
    }

    /// 展开态顶栏：顶部抓手胶囊提示可上滑收起；
    /// 左上返回圆钮是唯一真正退出（导入中禁用变淡）。
    /// 上滑手势只挂在顶栏上，上下列表滚动永远不会
    /// 收起或退出本页。
    private var expandedHeader: some View {
        VStack(spacing: 4) {
            Capsule()
                .fill(Color.secondary.opacity(0.45))
                .frame(width: 40, height: 5)
                .padding(.top, 6)
                .accessibilityHidden(true)
            HStack(spacing: 12) {
                GlassCircleButton(systemImage: "chevron.left") {
                    onExit()
                }
                .disabled(isImporting)
                .opacity(isImporting ? 0.45 : 1)
                .accessibilityLabel("退出核对")
                Text("核对影片")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, AppTheme.pagePadding)
            .padding(.bottom, 8)
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 10)
                .onEnded { value in
                    // 明显上滑（纵向为主）才收起；
                    // 横滑/小幅拖动不触发，点按返回钮
                    // 距离不够也不会误收起。
                    if value.translation.height < -50,
                       abs(value.translation.height)
                        > abs(value.translation.width) {
                        withAnimation(AppAnimation.standard) {
                            isCollapsed = true
                        }
                    }
                })
        .accessibilityHint("上滑顶栏可收起为悬浮胶囊")
    }

    /// 收起态悬浮胶囊：显示演员与已选数，点按展开；
    /// 可上下拖动停在任意高度（钳制在顶部与底部
    /// 标签栏上方之间），没有退出钮。拖动手势只在
    /// 胶囊本身，胶囊外触摸全部落到底层演员页。
    private func collapsedPill(containerSize: CGSize)
        -> some View {
        // 胶囊顶部偏移范围 8...(容器高-170)：底部留出
        // 标签栏 + 胶囊自身高度，不会被标签栏盖住。
        let maxOffset = max(0, containerSize.height - 178)
        return HStack(spacing: 8) {
            Text("核对影片 · \(actressName) · 已选 \(selected.count) 项")
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: "chevron.down")
                .font(.system(size: 13, weight: .semibold))
        }
        // 长演员名截断在屏宽内，胶囊不溢出屏幕。
        .frame(maxWidth: max(0, containerSize.width - 64))
        .glassCapsuleLabel(kind: .normal, compact: false)
        .contentShape(Capsule())
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .offset(y: min(max(pillOffsetY, 0), maxOffset))
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if pillDragStartOffset == nil {
                        pillDragStartOffset = pillOffsetY
                    }
                    let start = pillDragStartOffset ?? pillOffsetY
                    pillOffsetY = min(
                        max(start + value.translation.height, 0),
                        maxOffset)
                }
                .onEnded { value in
                    pillDragStartOffset = nil
                    if abs(value.translation.height) < 8,
                       abs(value.translation.width) < 8 {
                        // 几乎没移动 = 点按：展开回原样。
                        withAnimation(AppAnimation.standard) {
                            isCollapsed = false
                        }
                    } else {
                        withAnimation(AppAnimation.standard) {
                            pillOffsetY = min(
                                max(pillOffsetY, 0), maxOffset)
                        }
                    }
                })
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "核对影片，\(actressName)，已选 \(selected.count) 项")
        .accessibilityHint("点按展开，可上下拖动")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            withAnimation(AppAnimation.standard) {
                isCollapsed = false
            }
        }
    }

    // MARK: - 上边：演员番号列表

    private var topCard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(actressName)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                Text("\(topEntries.count) 个")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Menu {
                    ForEach(LibrarySortOrder.allCases) { order in
                        Button {
                            topSortRaw = order.rawValue
                        } label: {
                            Label(order.title,
                                  systemImage: topSort == order
                                  ? "checkmark" : order.systemImage)
                        }
                    }
                } label: {
                    sortLabel(title: topSort.title)
                }
                .accessibilityLabel("上边排序")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            if topEntries.isEmpty {
                Text("暂无归类影片")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity,
                           maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(topEntries) { entry in
                            Text(entry.code)
                                .font(.system(size: 16,
                                              weight: .semibold))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity,
                                       alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 11)
                            Divider()
                                .padding(.leading, 16)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .groupedCard()
    }

    // MARK: - 下边：115 网盘

    private var bottomCard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("115 网盘")
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
                Text("\(visibleItems.count) 个")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 4)
                // 全选/取消全选只作用于当前目录可见项
                // （文件夹+视频，字幕本就隐藏），跨目录
                // 已累计的勾选不受影响。
                Button(allVisibleSelected
                       ? "取消全选" : "全选") {
                    toggleSelectAllVisible()
                }
                .buttonStyle(GlassCapsuleButtonStyle(
                    kind: allVisibleSelected
                        ? .selected : .normal,
                    compact: true))
                .disabled(visibleItems.isEmpty
                          || isLoading || isImporting)
                .accessibilityLabel(allVisibleSelected
                                    ? "取消全选当前目录"
                                    : "全选当前目录")
                Menu {
                    ForEach(ActressCheckDriveSort.allCases) { order in
                        Button {
                            bottomSortRaw = order.rawValue
                        } label: {
                            Label(order.title,
                                  systemImage: bottomSort == order
                                  ? "checkmark" : "arrow.up.arrow.down")
                        }
                    }
                } label: {
                    sortLabel(title: bottomSort.title)
                }
                .accessibilityLabel("下边排序")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            pathBar
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            Divider()
            bottomContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .groupedCard()
    }

    /// 排序菜单胶囊（上下共用）：只显示当前排序名 +
    /// 下拉箭头，紧凑玻璃胶囊；下边还要挤下全选钮，
    /// 不再带「排序：」前缀（无障碍标签仍是排序）。
    private func sortLabel(title: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .semibold))
        }
        .glassCapsuleLabel(kind: .normal, compact: true)
    }

    /// 当前目录可见项是否已全部有效勾选（显式勾选或
    /// 被已选祖先文件夹覆盖都算）。
    private var allVisibleSelected: Bool {
        !visibleItems.isEmpty && visibleItems.allSatisfy {
            isEffectivelySelected($0)
        }
    }

    /// 全选/取消全选当前目录：与逐项勾选同一模型。
    /// 全选：逐项解除排除，无祖先覆盖时记显式勾选；
    /// 取消：逐项删显式勾选，有祖先覆盖时记排除。
    /// 其他目录累计的勾选/排除一律不动。
    private func toggleSelectAllVisible() {
        let ancestor = ancestorSelected
        if allVisibleSelected {
            for item in visibleItems {
                selected.removeValue(forKey: item.id)
                if ancestor {
                    excludedIDs.insert(item.id)
                }
            }
        } else {
            for item in visibleItems {
                excludedIDs.remove(item.id)
                if !ancestor {
                    selected[item.id] = item
                }
            }
        }
    }

    /// 路径栏：左返回上一级，路径每层可点跳转，
    /// 当前层加粗；路径太长横向滑动并滚到当前层。
    private var pathBar: some View {
        HStack(spacing: 6) {
            GlassCircleButton(systemImage: "chevron.left",
                              size: 44) {
                goBack()
            }
            .disabled(path.count <= 1 || isLoading)
            .opacity(path.count <= 1 || isLoading ? 0.45 : 1)
            .accessibilityLabel("返回上一级")

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(path.enumerated()),
                                id: \.offset) { index, crumb in
                            if index > 0 {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10,
                                                  weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            Button {
                                jumpToPath(index: index)
                            } label: {
                                Text(crumb.name)
                                    .font(.system(
                                        size: 14,
                                        weight: index == path.count - 1
                                            ? .semibold : .regular))
                                    .foregroundStyle(
                                        index == path.count - 1
                                        ? Color.primary
                                        : Color.accentColor)
                                    .lineLimit(1)
                                    .padding(.vertical, 10)
                                    .hitRect()
                            }
                            .buttonStyle(.plain)
                            .disabled(index == path.count - 1
                                      || isLoading)
                            .id(index)
                        }
                    }
                    .padding(.trailing, 8)
                }
                .onChange(of: path.count) { count in
                    withAnimation(AppAnimation.quick) {
                        proxy.scrollTo(count - 1, anchor: .trailing)
                    }
                }
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 52)
        .liquidGlass(in: RoundedRectangle(
            cornerRadius: 16, style: .continuous))
    }

    @ViewBuilder
    private var bottomContent: some View {
        if !store.isLoggedIn {
            VStack(spacing: 10) {
                Image(systemName: "cloud.slash")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                Text("未登录 115")
                    .font(.system(size: 16, weight: .semibold))
                Button("登录 115") { showLogin = true }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .primary, compact: false))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isLoading && items.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在加载目录…")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError, items.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 28))
                    .foregroundStyle(.orange)
                Text(loadError)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
                Button("重试") {
                    Task { await loadCurrent() }
                }
                .buttonStyle(GlassCapsuleButtonStyle(
                    kind: .normal, compact: false))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if visibleItems.isEmpty {
            Text("此目录没有子文件夹和视频")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visibleItems) { item in
                        bottomRow(item)
                        Divider()
                            .padding(.leading, 16)
                    }
                }
            }
        }
    }

    private func bottomRow(_ item: DriveItem) -> some View {
        HStack(spacing: 12) {
            Button {
                if item.isDirectory {
                    enter(item)
                } else {
                    toggle(item)
                }
            } label: {
                HStack(spacing: 12) {
                    GlassFileIcon(
                        kind: item.isDirectory ? .folder : .video,
                        size: 40)
                    Text(item.name)
                        .font(.system(size: 16))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                }
                .hitRect()
            }
            .buttonStyle(.plain)
            .disabled(isImporting)
            .accessibilityLabel(item.isDirectory
                                ? "进入文件夹\(item.name)"
                                : item.name)

            Button {
                toggle(item)
            } label: {
                GlassCheckbox(
                    isOn: isEffectivelySelected(item), size: 26)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleButtonStyle())
            .disabled(isImporting)
            .accessibilityLabel(isEffectivelySelected(item)
                                ? "取消勾选\(item.name)"
                                : "勾选\(item.name)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: - 底部导入栏

    private var bottomBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("已选 \(selected.count) 项")
                    .font(.system(size: 15, weight: .semibold))
                Text("字幕自动匹配")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if isImporting {
                ProgressView()
                    .controlSize(.small)
            }
            Button {
                startImport()
            } label: {
                Text("导入到未归类")
                    .frame(minWidth: 118)
            }
            .buttonStyle(GlassCapsuleButtonStyle(
                kind: .primary, compact: false))
            .disabled(selected.isEmpty || isBusy
                      || !store.isLoggedIn)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .groupedCard()
    }

    // MARK: - 选择模型

    /// 当前路径各层文件夹的勾选 id（根目录 115 不可选，
    /// dir-0 永远不在 selected 里，不影响判断）。
    private var pathFolderIDs: [String] {
        path.map { "dir-\($0.cid)" }
    }

    /// 是否被已选的祖先文件夹覆盖（且中间没有被
    /// 取消勾选的层级）。
    private var ancestorSelected: Bool {
        if pathFolderIDs.contains(where: {
            excludedIDs.contains($0)
        }) {
            return false
        }
        return pathFolderIDs.contains {
            selected[$0] != nil
        }
    }

    private func isEffectivelySelected(_ item: DriveItem) -> Bool {
        if excludedIDs.contains(item.id) { return false }
        if selected[item.id] != nil { return true }
        return ancestorSelected
    }

    /// 勾选切换：整选文件夹后进去取消某个子项，记为
    /// 排除，导入扫描跳过它；再勾回来解除排除。
    /// 显式勾选与祖先覆盖不重复计数，导入按文件去重。
    private func toggle(_ item: DriveItem) {
        if isEffectivelySelected(item) {
            selected.removeValue(forKey: item.id)
            if ancestorSelected {
                excludedIDs.insert(item.id)
            }
        } else if excludedIDs.contains(item.id) {
            excludedIDs.remove(item.id)
            if !ancestorSelected {
                selected[item.id] = item
            }
        } else {
            selected[item.id] = item
        }
    }

    // MARK: - 导航与加载

    private func enter(_ item: DriveItem) {
        guard item.isDirectory, !isLoading else { return }
        path.append((item.cid, item.name))
        Task { await loadCurrent() }
    }

    private func goBack() {
        guard path.count > 1, !isLoading else { return }
        path.removeLast()
        Task { await loadCurrent() }
    }

    private func jumpToPath(index: Int) {
        guard index < path.count - 1, !isLoading else { return }
        path = Array(path.prefix(index + 1))
        Task { await loadCurrent() }
    }

    private func loadCurrent() async {
        guard store.isLoggedIn else {
            isLoading = false
            items = []
            return
        }
        loadGeneration += 1
        let generation = loadGeneration
        let cid = path.last?.cid ?? "0"
        isLoading = true
        loadError = nil
        do {
            let loaded = try await store.client().listAll(cid: cid)
            guard generation == loadGeneration else { return }
            items = loaded
            isLoading = false
        } catch {
            guard generation == loadGeneration else { return }
            isLoading = false
            if error is CancellationError { return }
            loadError = error.localizedDescription
            if let panError = error as? Pan115Error,
               case .loginExpired = panError {
                store.logout()
            }
        }
    }

    // MARK: - 导入

    private func startImport() {
        guard !selected.isEmpty, !isBusy else { return }
        isImporting = true
        let selections = Array(selected.values)
        let excluded = excludedIDs
        Task {
            do {
                let summary = try await store
                    .importFromActressCheck(
                        selections: selections,
                        excludedIDs: excluded)
                // 成功后留在本页继续查重：清勾选，
                // 上下个数随 store 数据自动刷新。
                selected = [:]
                excludedIDs = []
                alertMessage = summary.message
                    + "之后在未归类里手动匹配：合并到已有影片，"
                    + "或不合并按番号重新刮削。"
            } catch {
                alertMessage = "核对导入失败，未做任何改动："
                    + error.localizedDescription
            }
            isImporting = false
        }
    }
}
