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
struct ActressCheckView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    let actressName: String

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
        VStack(spacing: 0) {
            PageTopBar(title: "核对影片") {
                Button("完成") { dismiss() }
                    .font(.system(size: 16, weight: .semibold))
                    .disabled(isImporting)
            }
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
        .background(AppTheme.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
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
            HStack(spacing: 10) {
                Text("115 网盘")
                    .font(.system(size: 17, weight: .semibold))
                Text("\(visibleItems.count) 个")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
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

    private func sortLabel(title: String) -> some View {
        HStack(spacing: 4) {
            Text("排序：\(title)")
                .font(.system(size: 14, weight: .semibold))
            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(AppTheme.fillBackground,
                    in: RoundedRectangle(cornerRadius: 10,
                                         style: .continuous))
        .hitRect()
    }

    /// 路径栏：左返回上一级，路径每层可点跳转，
    /// 当前层加粗；路径太长横向滑动并滚到当前层。
    private var pathBar: some View {
        HStack(spacing: 6) {
            Button {
                goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(path.count > 1
                                     ? Color.accentColor
                                     : Color.secondary)
                    .frame(width: 32, height: 32)
                    .hitRect()
            }
            .buttonStyle(PressScaleButtonStyle())
            .disabled(path.count <= 1 || isLoading)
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
                                    .padding(.vertical, 6)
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
        .padding(.horizontal, 6)
        .frame(height: 38)
        .background(AppTheme.fillBackground,
                    in: RoundedRectangle(cornerRadius: 10,
                                         style: .continuous))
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
                    .buttonStyle(.borderedProminent)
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
                .buttonStyle(.bordered)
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
                    Image(systemName: item.isDirectory
                          ? "folder.fill" : "film.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(item.isDirectory
                                         ? AppTheme.folderBlue
                                         : Color.secondary)
                        .frame(width: 34)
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
                Image(systemName: isEffectivelySelected(item)
                      ? "checkmark.square.fill" : "square")
                    .font(.system(size: 25))
                    .foregroundStyle(isEffectivelySelected(item)
                                     ? Color.accentColor
                                     : Color.secondary)
                    .frame(width: 38, height: 38)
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
                    .font(.system(size: 16, weight: .semibold))
                    .frame(minWidth: 118)
                    .frame(height: 46)
            }
            .buttonStyle(.borderedProminent)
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
