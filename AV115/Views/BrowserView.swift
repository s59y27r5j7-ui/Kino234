import SwiftUI
import UIKit

/// 115 网盘导入页：蓝色文件夹图标 + 名称 + 日期，右侧方形勾选框，
/// 已导入文件夹带徽标。点文件夹进子目录，勾选跨目录累计；
/// 底部导入栏「导入至：媒体库/未归类」二选一 + 导入钮。
/// 导入为增量合并（不清旧），导入后留在本页可连续勾选再导入。
struct BrowserView: View {
    @EnvironmentObject private var store: LibraryStore
    let cid: String
    let title: String

    @State private var items: [DriveItem] = []
    // 初始即 loading：首帧不闪「此目录为空」/错误页。
    @State private var isLoading = true
    @State private var loadError: String?
    /// 加载代次：旧任务被取消/晚返回时不许写状态，
    /// 避免取消错误盖掉新任务的正常加载（进文件夹先
    /// 报错 CancellationError、几秒后才正常显示的根因）。
    @State private var loadGeneration = 0
    /// 最近一次列表请求的调试信息（不含 Cookie / 文件名）。
    @State private var debugInfo = ""
    @State private var debugCopied = false
    /// 点文件夹行进入子目录（不用 NavigationLink，避免系统箭头挤占勾选框）。
    @State private var navigateItem: DriveItem?
    /// 本次导入已触发（进度/完成提示，连续导入时可再勾选）。
    @State private var didStartImport = false
    /// 导入前模式选择弹窗（整批选一次：刮削/截帧）。
    @State private var showImportModePicker = false
    /// TabView 会预创建各标签页：没真正显示前不加载目录，
    /// 避免启动就发 115 列表请求抢资源拖慢首屏按键。
    @State private var hasAppeared = false
    @State private var showLogin = false
    /// 导入目的地二选一（记住选择，默认媒体库保持
    /// 旧习惯）：media=媒体库（点导入弹刮削/截帧），
    /// uncategorized=未归类（点导入直接进未归类，
    /// 不弹提示、不刮削不截封面）。
    @AppStorage("importDestination")
    private var importDestinationRaw = "media"
    private var importToUncategorized: Bool {
        importDestinationRaw == "uncategorized"
    }

    /// 列表异常：有条目但名字全是 "-"，接口返回结构与预期不符。
    private var listAbnormal: Bool {
        !items.isEmpty && items.allSatisfy { $0.name == "-" || $0.name.isEmpty }
    }

    private var selectionCount: Int { store.importSelection.count }
    private var isBusy: Bool { store.isScanning || store.isScraping }
    private var selectableItems: [DriveItem] {
        items.filter { $0.isDirectory || $0.isVideo || $0.isSubtitle }
    }
    private var allSelectableSelected: Bool {
        !selectableItems.isEmpty
            && selectableItems.allSatisfy {
                store.importSelection[$0.id] != nil
            }
    }

    /// 标题副文案：本目录直属视频/字幕已导入计数
    /// （零纰漏标记：成功进媒体库/未识别才计数）。
    private var browserSubtitle: String? {
        guard !items.isEmpty else { return nil }
        let targets = items.filter { $0.isVideo || $0.isSubtitle }
        guard !targets.isEmpty else { return "\(items.count) 项" }
        let imported = targets.filter {
            store.isDriveItemImported($0)
        }.count
        return "\(items.count) 项 · 已导入 \(imported)/\(targets.count)"
    }

    var body: some View {
        ZStack(alignment: .top) {
            Group {
            if !store.isLoggedIn {
                glassEmptyState(
                    systemImage: "cloud.slash",
                    title: "未登录 115",
                    message: "登录后才能浏览网盘、导入和播放。本地媒体库与封面不受影响，可先去媒体库看已导入的影片。",
                    buttonTitle: "登录 115",
                    buttonAction: { showLogin = true })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoading && items.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在加载目录…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError, items.isEmpty {
                glassEmptyState(
                    systemImage: "exclamationmark.triangle",
                    title: "加载失败",
                    message: loadError,
                    buttonTitle: "重试",
                    buttonAction: { Task { await load() } })
                    .frame(maxHeight: .infinity)
            } else {
                listContent
            }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .top) {
            // 根页无标题无顶栏按键，圆角列表上移；
            // 三个点菜单已移到导入栏里。子目录内页
            // 保留返回 + 当前文件夹名便导航，三个点
            // 只在导入栏出现、不在顶栏重复。
            if cid != "0" {
                PageTopBar(title: title,
                           subtitle: browserSubtitle,
                           showBack: true) {
                    EmptyView()
                }
            }
        }
        .overlay(alignment: .bottom) {
            if store.isLoggedIn { importBar }
        }
        .background(AppTheme.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .animation(AppAnimation.standard, value: isLoading)
        .animation(AppAnimation.standard,
                   value: items.map { $0.id })
        .background(
            // iOS 16 兼容：navigationDestination(item:) 需 iOS 17，
            // 用隐藏 NavigationLink(isActive:) 代替。
            NavigationLink(
                isActive: Binding(
                    get: { navigateItem != nil },
                    set: { if !$0 { navigateItem = nil } }
                )
            ) {
                if let item = navigateItem {
                    BrowserView(cid: item.cid, title: item.name)
                }
            } label: {
                EmptyView()
            }
            .hidden()
        )
        .sheet(isPresented: $showLogin) {
            LoginView()
                .environmentObject(store)
                .statusBarHidden(false)
                .persistentSystemOverlays(.automatic)
        }
        .onChange(of: store.isLoggedIn) { loggedIn in
            if loggedIn { Task { await load() } }
        }
        .refreshable { await load() }
        .onChange(of: store.entries.count) { _ in
            store.updateFolderImportCount(cid: cid, items: items)
        }
        .onChange(of: store.unrecognizedFiles.count) { _ in
            store.updateFolderImportCount(cid: cid, items: items)
        }
        .onAppear { hasAppeared = true }
        .task(id: hasAppeared) {
            if hasAppeared { await load() }
        }
        .immersiveStatusBar()
        // 本页唯一的 confirmationDialog（多个叠同一视图会
        // 互相顶掉不弹）：导入前整批选模式。
        .confirmationDialog(
            "导入方式",
            isPresented: $showImportModePicker,
            titleVisibility: .visible
        ) {
            Button("JavDB 刮削") { startImport(mode: .scrape) }
            Button("截取高清帧") { startImport(mode: .frameCover) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("刮削：识别番号刮封面信息进识别影片；"
                 + "截取高清帧：不刮削，逐个截高清帧作封面"
                 + "进未归类。文件夹内字幕会一并导入并"
                 + "自动对应同名视频。")
        }
    }

    /// 空状态（未登录/加载失败）：版式同 EmptyStateView，
    /// 按钮改主玻璃胶囊（EmptyStateView 的按钮样式在
    /// GlassStyle.swift，不在本页改动范围）。
    private func glassEmptyState(systemImage: String,
                                 title: String,
                                 message: String,
                                 buttonTitle: String,
                                 buttonAction: @escaping () -> Void)
        -> some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(buttonTitle, action: buttonAction)
                .buttonStyle(GlassCapsuleButtonStyle(
                    kind: .primary, compact: false))
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 36)
        .padding(.vertical, 48)
        .transition(.opacity)
    }

    private func startImport(mode: ImportMode) {
        let selections = Array(store.importSelection.values)
        didStartImport = true
        // 留在本页：导入进度在底部栏显示，完成后可
        // 继续勾选连续导入。
        store.importSelections(selections, mode: mode)
    }

    // MARK: 列表

    private var listContent: some View {
        // 文件列表外框四角圆角：此前 insetGrouped List
        // 的分组底是满宽直角矩形，下边两个角方角。
        // 改 ScrollView + 圆角容器（半径 32，与导入栏
        // 28/Dock 协调），左右边距 12 与导入栏对齐，
        // 行与分割线在圆角内裁齐。顶部留白：根页无
        // 顶栏 72（状态栏~54 + 空隙，列表上移）；
        // 子目录 126（状态栏 + 返回顶栏 + 空隙）；
        // 底部 360 让出渐变磨砂导入区（含顶部 56
        // 淡入带）+Dock，滚到底最后一行完整露在
        // 磨砂淡入带上方、不被覆盖。往上滚时列表
        // 仍从液态玻璃顶栏/磨砂导入区/Dock 下透过。
        ScrollView {
            VStack(spacing: 0) {
                if listAbnormal {
                    abnormalSection
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    if !items.isEmpty { rowDivider }
                }
                if items.isEmpty {
                    Text("此目录为空")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 16)
                }
                ForEach(Array(items.enumerated()),
                        id: \.element.id) { index, item in
                    row(for: item)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    if index < items.count - 1 {
                        rowDivider
                    }
                }
            }
            .background(AppTheme.cardBackground)
            .clipShape(RoundedRectangle(
                cornerRadius: 32, style: .continuous))
            .overlay {
                RoundedRectangle(
                    cornerRadius: 32, style: .continuous)
                    .stroke(AppTheme.separator.opacity(0.4),
                            lineWidth: 0.5)
            }
            .padding(.horizontal, 12)
            .padding(.top, (cid == "0" ? 72 : 126) + noirIPadTopExtra)
            .padding(.bottom, 360)
        }
        .fullBleedScroll()
        // 全设备全宽（含 iPad 横屏/分屏），背景满幅。
        .frame(maxWidth: AppTheme.pageMaxWidth)
        .frame(maxWidth: .infinity)
    }

    /// 列表行间细分割线（左缩进对齐文件名）。
    private var rowDivider: some View {
        Divider()
            .padding(.leading, 74)
            .padding(.trailing, 16)
    }

    @ViewBuilder
    private func row(for item: DriveItem) -> some View {
        HStack(spacing: 12) {
            if item.isDirectory {
                Button {
                    navigateItem = item
                } label: {
                    rowContent(for: item)
                }
                .buttonStyle(PressScaleButtonStyle(scale: 0.99))
            } else {
                rowContent(for: item)
            }
            Spacer(minLength: 8)
            if item.isDirectory || item.isVideo || item.isSubtitle {
                checkbox(for: item)
            }
        }
    }

    private func rowContent(for item: DriveItem) -> some View {
        HStack(spacing: 14) {
            GlassFileIcon(kind: item.isDirectory
                          ? .folder
                          : (item.isVideo ? .video
                             : (item.isSubtitle
                                ? .subtitle : .document)),
                          size: 44)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(item.name)
                        .font(.system(size: 17))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    // 已导入标记：视频/字幕成功进
                    // 媒体库或未识别才标；文件夹全导入标
                    // 已导入、部分标部分导入 x/y，未成功不标。
                    if let badge = store.importBadge(for: item) {
                        Text(badge.text)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(badge.isPartial
                                             ? Color.orange
                                             : Color.green)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                (badge.isPartial
                                 ? Color.orange : Color.green)
                                    .opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 5))
                    }
                }
                if let modified = item.modifiedText {
                    Text(modified)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                if !item.isDirectory, item.size > 0 {
                    Text(item.sizeText)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .hitRect()
    }

    /// 右侧方形勾选框（截图式）。
    private func checkbox(for item: DriveItem) -> some View {
        let selected = store.importSelection[item.id] != nil
        return Button {
            store.toggleImportSelection(item)
        } label: {
            GlassCheckbox(isOn: selected, size: 26)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleButtonStyle())
        .accessibilityLabel(selected ? "取消勾选\(item.name)"
                            : "勾选\(item.name)")
    }

    private var abnormalSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("文件列表异常：文件名未能识别",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("115 接口返回结构可能已变化，导入会找不到文件。请复制调试信息（只有字段名，不含账号和文件名）发给开发者排查。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button {
                copyDebugInfo()
            } label: {
                Label(debugCopied ? "已复制" : "复制调试信息",
                      systemImage: debugCopied ? "checkmark" : "doc.on.doc")
                    .frame(minHeight: 28)
            }
            .buttonStyle(GlassCapsuleButtonStyle(
                kind: .normal, compact: true))
        }
    }

    private func toggleSelectAll() {
        // 本地改完一次性赋值：逐个改 @Published 字典会逐个
        // 发布、整页反复重渲染，目录文件多时点全选就卡。
        var selection = store.importSelection
        if allSelectableSelected {
            for item in selectableItems {
                selection.removeValue(forKey: item.id)
            }
        } else {
            for item in selectableItems {
                selection[item.id] = item
            }
        }
        store.importSelection = selection
    }

    /// 三个点菜单（全选/清除勾选/复制调试信息）：
    /// 位置在导入栏一行最左，功能与原右上角一致。
    private var moreMenu: some View {
        Menu {
            if !selectableItems.isEmpty {
                Button {
                    toggleSelectAll()
                } label: {
                    Label(allSelectableSelected
                          ? "取消全选本页" : "全选本页",
                          systemImage: allSelectableSelected
                          ? "square" : "checkmark.square")
                }
            }
            if selectionCount > 0 {
                Button("清除勾选（\(selectionCount)）",
                       role: .destructive) {
                    store.importSelection = [:]
                }
            }
            Button {
                copyDebugInfo()
            } label: {
                Label(debugCopied ? "已复制调试信息" : "复制调试信息",
                      systemImage: debugCopied
                      ? "checkmark" : "doc.on.doc")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 52, height: 52)
                .liquidGlass(in: Circle())
                .contentShape(Circle())
        }
        .accessibilityLabel("更多")
    }

    // MARK: 底部导入栏

    private var importBar: some View {
        VStack(spacing: 0) {
            if isBusy {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(store.progressText.isEmpty
                         ? "正在导入…" : store.progressText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button(role: .destructive) {
                        store.cancelWork()
                    } label: {
                        Text("取消").frame(minHeight: 28)
                    }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .destructive, compact: true))
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
            } else if didStartImport, !store.progressText.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(store.progressText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        store.selectedTab =
                            importToUncategorized ? 4 : 0
                    } label: {
                        Text(importToUncategorized
                             ? "查看未归类" : "查看媒体库")
                            .frame(minHeight: 28)
                    }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .normal, compact: true))
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
            }
            Text("导入后可在 App 内展示和播放，但不会下载这些资源；可连续勾选导入。重复扫描同一文件夹会按最新数据同步，115 里已删除的记录一并消失。")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 10)
            HStack(spacing: 12) {
                // 三个点菜单从右上角移到导入栏最左，
                // 与导入至胶囊/导入按钮同行等高（52）。
                moreMenu
                // 目的地二选一菜单；框形与右侧导入按钮
                // 统一胶囊、同高（52），只改框形。
                Menu {
                    Button {
                        importDestinationRaw = "media"
                    } label: {
                        Label("媒体库",
                              systemImage: importToUncategorized
                                  ? "circle" : "checkmark.circle.fill")
                    }
                    Button {
                        importDestinationRaw = "uncategorized"
                    } label: {
                        Label("未归类",
                              systemImage: importToUncategorized
                                  ? "checkmark.circle.fill" : "circle")
                    }
                } label: {
                    // 「导入至：媒体库」整串在胶囊内居中，
                    // 下拉箭头单独靠右，不把文字挤偏。
                    ZStack {
                        HStack(spacing: 0) {
                            Text("导入至：")
                                .foregroundStyle(.primary)
                            Text(importToUncategorized
                                 ? "未归类" : "媒体库")
                                .foregroundStyle(Color.accentColor)
                        }
                        .font(.system(size: 16,
                                      weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        HStack {
                            Spacer()
                            Image(systemName:
                                    "chevron.up.chevron.down")
                                .font(.system(size: 12,
                                              weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 52)
                    .liquidGlass(in: Capsule())
                    .contentShape(Capsule())
                }
                .accessibilityLabel(
                    "导入目的地，当前"
                    + (importToUncategorized
                       ? "未归类" : "媒体库"))

                Button {
                    if importToUncategorized {
                        // 未归类：直接导入，不弹刮削/截帧。
                        startImport(mode: .uncategorized)
                    } else {
                        // 媒体库：导入前整批选刮削还是截帧。
                        showImportModePicker = true
                    }
                } label: {
                    Text(selectionCount > 0
                         ? "导入（\(selectionCount)）" : "导入")
                        .frame(minWidth: 64, minHeight: 28)
                }
                .buttonStyle(GlassCapsuleButtonStyle(
                    kind: .primary, compact: false))
                .disabled(selectionCount == 0 || isBusy)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 8)
        // 底板不做液态玻璃卡片：渐变磨砂玻璃与下边
        // 通上适配成一整片——满宽、顶部 56 淡入带
        // （上淡下实）、向下延伸 114 到屏幕最底
        // （Dock 背后），无卡片边框、无黑缝；导入
        // 说明/三点/导入至/导入都在这片磨砂区内，
        // Dock 浮其上（Dock 本身不改）。背景不挡
        // 列表点按（淡入带压住的行仍可点/可滚出）。
        .background {
            GeometryReader { geometry in
                importFrostedBackdrop
                    .frame(width: geometry.size.width,
                           height: geometry.size.height + 170)
                    .offset(y: -56)
            }
            .allowsHitTesting(false)
        }
    }

    /// 导入区渐变磨砂：ultraThinMaterial 磨砂模糊 +
    /// 页面底色染色渐变（透明→0.45→0.88，上淡下实，
    /// 深浅色自动：浅色为浅色磨砂），再用渐变遮罩
    /// 把顶边淡没（0 全透→0.14 半→0.30 全实），
    /// 与列表融成一片而不是贴一层卡片。
    private var importFrostedBackdrop: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            Rectangle().fill(
                LinearGradient(
                    stops: [
                        .init(color: AppTheme.background
                                .opacity(0), location: 0),
                        .init(color: AppTheme.background
                                .opacity(0.45), location: 0.35),
                        .init(color: AppTheme.background
                                .opacity(0.88), location: 1)],
                    startPoint: .top, endPoint: .bottom))
        }
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black.opacity(0.55),
                          location: 0.14),
                    .init(color: .black, location: 0.30),
                    .init(color: .black, location: 1)],
                startPoint: .top, endPoint: .bottom)
        }
    }

    // MARK: 加载

    private func copyDebugInfo() {
        if !debugInfo.isEmpty {
            UIPasteboard.general.string = debugInfo
        } else {
            UIPasteboard.general.string = """
            AV115 网盘页调试信息
            cid: \(cid)
            title: \(title)
            items 数量: \(items.count)
            正在加载: \(isLoading ? "是" : "否")
            loadError: \(loadError ?? "无")
            （接口调试信息为空，列表请求可能尚未完成或在返回前就已报错）
            """
        }
        debugCopied = true
    }

    /// 是否取消类错误：.task 被 SwiftUI 取消重跑（进
    /// 文件夹/切标签/视图重建）时请求抛 CancellationError
    /// 或 URLError.cancelled，这不是加载失败，不许展示。
    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError,
           urlError.code == .cancelled { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
            && nsError.code == NSURLErrorCancelled
    }

    private func load(retryOnCancel: Bool = true) async {
        // 未登录不发 115 请求，空状态引导登录。
        guard store.isLoggedIn else {
            isLoading = false
            return
        }
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        loadError = nil
        debugCopied = false
        do {
            let (loaded, debug) = try await store.client()
                .listAllWithDebug(cid: cid)
            // 已有更新的加载接管：旧结果不写状态。
            guard generation == loadGeneration else { return }
            debugInfo = debug
            debugCopied = false
            items = loaded.sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name)
                    == .orderedAscending
            }
            isLoading = false
        } catch {
            guard generation == loadGeneration else { return }
            if isCancellation(error) {
                // 被取消不当错误：保持 loading，用独立任务
                // 重跑一次（当前任务已取消，在里面重试会
                // 立刻再被取消）。页面已离开时 hasAppeared
                // 仍为 true 的情况重跑无害，结果照常回填。
                if retryOnCancel {
                    Task { await load(retryOnCancel: false) }
                } else {
                    isLoading = false
                }
                return
            }
            isLoading = false
            loadError = error.localizedDescription
            if let panError = error as? Pan115Error,
               case .loginExpired = panError {
                store.logout()
            }
        }
    }
}
