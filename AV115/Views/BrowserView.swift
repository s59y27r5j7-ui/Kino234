import SwiftUI
import UIKit

/// 115 网盘导入页：蓝色文件夹图标 + 名称 + 日期，右侧方形勾选框，
/// 已导入文件夹带徽标。点文件夹进子目录，勾选跨目录累计；
/// 底部导入栏「导入至：媒体库 & 资源库」+ 导入钮。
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
    /// 导入前选项页：先选模式（刮削/截帧），
    /// 再选是否检测同名，整批选一次。
    @State private var showImportOptions = false
    /// TabView 会预创建各标签页：没真正显示前不加载目录，
    /// 避免启动就发 115 列表请求抢资源拖慢首屏按键。
    @State private var hasAppeared = false
    @State private var showLogin = false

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
        VStack(spacing: 0) {
            // 与其他标签统一自绘顶栏、恒隐藏系统导航栏：
            // 此前网盘栈显示 inline 导航栏、其余栈隐藏，
            // 切标签/push 时安全区高度变化内容下移闪一下。
            PageTopBar(title: title,
                       subtitle: browserSubtitle,
                       showBack: cid != "0") {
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
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 40, height: 40)
                        .liquidGlass(in: Circle())
                        .contentShape(Circle())
                }
                .accessibilityLabel("更多")
            }
            Group {
            if !store.isLoggedIn {
                EmptyStateView(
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
                EmptyStateView(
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
        }
        .background(AppTheme.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .animation(AppAnimation.standard, value: isLoading)
        .animation(AppAnimation.standard,
                   value: items.map { $0.id })
        .safeAreaInset(edge: .bottom) {
            if store.isLoggedIn { importBar }
        }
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
        .sheet(isPresented: $showImportOptions) {
            ImportOptionsSheet { mode, detect in
                startImport(mode: mode, detectDuplicates: detect)
            }
            .environmentObject(store)
            .liquidGlassSheet()
            .presentationDetents([.medium, .large])
        }
        // 同名检测勾选页：下滑关闭=整批取消，
        // 什么都不导入、勾选保留。
        .sheet(item: Binding(
            get: { store.pendingDuplicateImport },
            set: { if $0 == nil { store.cancelDuplicateImport() } }
        )) { review in
            DuplicateImportSheet(review: review)
                .environmentObject(store)
                .liquidGlassSheet()
                .presentationDetents([.large])
        }
    }

    private func startImport(mode: ImportMode,
                             detectDuplicates: Bool) {
        let selections = Array(store.importSelection.values)
        didStartImport = true
        // 留在本页：导入进度在底部栏显示，完成后可
        // 继续勾选连续导入。
        store.importSelections(
            selections, mode: mode,
            detectDuplicates: detectDuplicates)
    }

    // MARK: 列表

    private var listContent: some View {
        List {
            if listAbnormal {
                abnormalSection
                    .listRowBackground(AppTheme.cardBackground)
            }
            if items.isEmpty {
                Text("此目录为空")
                    .foregroundStyle(.secondary)
                    .listRowBackground(AppTheme.cardBackground)
            }
            ForEach(items) { item in
                row(for: item)
                    .listRowBackground(AppTheme.cardBackground)
                    .listRowInsets(EdgeInsets(
                        top: 10, leading: 16, bottom: 10, trailing: 16))
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        // 全设备全宽（含 iPad 横屏/分屏），背景满幅。
        .frame(maxWidth: AppTheme.pageMaxWidth)
        .frame(maxWidth: .infinity)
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
                .buttonStyle(.plain)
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
            Image(systemName: item.isDirectory
                  ? "folder.fill"
                  : (item.isVideo ? "film.fill"
                     : (item.isSubtitle
                        ? "captions.bubble.fill" : "doc.fill")))
                .font(.system(size: 34))
                .foregroundStyle(item.isDirectory
                                 ? AppTheme.folderBlue
                                 : Color.secondary)
                .frame(width: 44)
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
                            .fixedSize(horizontal: true,
                                       vertical: false)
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
            Image(systemName: selected ? "checkmark.square.fill" : "square")
                .font(.system(size: 25))
                .foregroundStyle(selected ? Color.accentColor
                                 : Color.secondary)
                .frame(width: 38, height: 38)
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
            }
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
                    Button("取消", role: .destructive) { store.cancelWork() }
                        .font(.footnote)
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
                    Button("查看媒体库") { store.selectedTab = 0 }
                        .font(.footnote.bold())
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
            Divider()
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Text("导入至：")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("媒体库 & 资源库")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .frame(height: 52)
                .background(AppTheme.cardBackground,
                            in: RoundedRectangle(cornerRadius: 12,
                                                 style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(AppTheme.separator.opacity(0.5),
                                lineWidth: 0.5)
                }

                Button {
                    // 导入前整批选一次模式：刮削还是截帧。
                    showImportOptions = true
                } label: {
                    Text(selectionCount > 0
                         ? "导入（\(selectionCount)）" : "导入")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(minWidth: 76)
                        .frame(height: 52)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectionCount == 0 || isBusy)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        // 导入栏全宽，材质背景满幅（含横屏
        // 侧边安全区下不露边）。
        .frame(maxWidth: AppTheme.pageMaxWidth)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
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


/// 导入选项页（预览图排版）：导入方式胶囊 +
/// 同名检测胶囊 + 蓝色开始导入。先选模式再选
/// 是否检测，整批一次；取消不导入、勾选保留。
/// 手机竖屏全宽胶囊，iPad/横屏限宽居中。
private struct ImportOptionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onStart: (ImportMode, Bool) -> Void
    @State private var mode: ImportMode = .scrape
    @State private var detectDuplicates = true
    /// 查重位数：与同名勾选页共用同一持久化值
    /// （默认前 7 位，3...15）。在扫描前就能调，
    /// 这样当前位数下没有同名组时也能先调小再查；
    /// 扫描分组与勾选页步进器都读这个值，天然同步。
    @State private var prefixLength =
        LibraryStore.duplicatePrefixLength

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("导入选项")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Button("取消") { dismiss() }
                        .font(.system(size: 16, weight: .medium))
                        .frame(minWidth: 52, minHeight: 44)
                        .contentShape(Rectangle())
                }
                optionGroup(
                    title: "导入方式",
                    options: [
                        ("JavDB 刮削", mode == .scrape,
                         { mode = .scrape }),
                        ("截取高清帧", mode == .frameCover,
                         { mode = .frameCover })
                    ],
                    note: mode == .scrape
                        ? "新文件识别番号刮封面信息。重复导入只拆分/合并：已导入有封面跳过，没封面进未归类手动处理，不整批重刮。"
                        : "新文件逐个截高清帧作封面。重复导入只拆分/合并：已导入有封面跳过，没封面进未归类手动处理，不整批重截。")
                optionGroup(
                    title: "同名检测",
                    options: [
                        ("检测同名", detectDuplicates,
                         { detectDuplicates = true }),
                        ("不检测直接导入", !detectDuplicates,
                         { detectDuplicates = false })
                    ],
                    note: detectDuplicates
                        ? "先选查重位数（默认前 7 位，记住选择）；勾中的合并、没勾的单独。已导入文件按本次勾选拆分/合并，有封面不重刮/不重截。"
                        : "全部文件一个文件一个条目。新文件各自刮削/截帧；已导入有封面跳过、没封面进未归类，旧合并条目也会拆开。")
                if detectDuplicates {
                    prefixLengthStepper
                }
                Text("文件夹内字幕会一并导入并自动对应同名视频。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    dismiss()
                    onStart(mode, detectDuplicates)
                } label: {
                    Text("开始导入")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, AppTheme.pagePadding)
            .padding(.top, 20)
            .padding(.bottom, 28)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(AppTheme.background.ignoresSafeArea())
        .onAppear {
            // 同名勾选页改过位数时，重开本页显示最新值。
            prefixLength = LibraryStore.duplicatePrefixLength
        }
    }

    /// 查重位数步进器：样式与同名勾选页顶部一致，
    /// 改动即写回同一持久化值，扫描与勾选页同步。
    private var prefixLengthStepper: some View {
        HStack(spacing: 12) {
            Text("按前几位查重")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
            Spacer()
            stepperButton(
                systemImage: "minus",
                enabled: prefixLength > 3) {
                setPrefixLength(prefixLength - 1)
            }
            Text("\(prefixLength) 位")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.primary)
                .frame(minWidth: 52)
                .multilineTextAlignment(.center)
            stepperButton(
                systemImage: "plus",
                enabled: prefixLength < 15) {
                setPrefixLength(prefixLength + 1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(AppTheme.cardBackground,
                    in: RoundedRectangle(
                        cornerRadius: 14, style: .continuous))
    }

    private func stepperButton(
        systemImage: String, enabled: Bool,
        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(enabled
                                 ? Color.accentColor
                                 : Color.secondary.opacity(0.4))
                .frame(width: 44, height: 44)
                .background(AppTheme.fillBackground,
                            in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleButtonStyle(scale: 0.95))
        .disabled(!enabled)
        .accessibilityLabel(systemImage == "minus"
                            ? "减少查重位数" : "增加查重位数")
    }

    private func setPrefixLength(_ value: Int) {
        prefixLength = min(max(value, 3), 15)
        LibraryStore.duplicatePrefixLength = prefixLength
    }

    private func optionGroup(
        title: String,
        options: [(String, Bool, () -> Void)],
        note: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
            HStack(spacing: 10) {
                ForEach(Array(options.enumerated()),
                        id: \.offset) { _, option in
                    Button(action: option.2) {
                        Text(option.0)
                            .font(.system(size: 15,
                                          weight: .semibold))
                            .foregroundStyle(option.1
                                             ? Color.white
                                             : Color.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(
                                option.1
                                    ? Color.accentColor
                                    : AppTheme.fillBackground,
                                in: Capsule())
                    }
                    .buttonStyle(PressScaleButtonStyle(scale: 0.97))
                    .accessibilityAddTraits(
                        option.1 ? .isSelected : [])
                }
            }
            Text(note)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

/// 同名检测勾选页：勾选只决定合并，不决定导入。
/// 同组勾中的文件合并为一个条目，没勾的每个文件
/// 单独成条，全部文件都导入。重复文件只重组：
/// 有自己封面跳过刮削/截帧，没封面进未归类；
/// 新文件才按所选模式处理。
/// 顶部可调查重位数（默认前 7 位，3...15，记住
/// 选择），调完按已扫描批次即时重新分组，不重扫
/// 网盘；勾选按文件保留，新组默认未勾。
/// 每行显示真实已导入标记；底部汇总文件数/合并组/
/// 单独导入/本批条目数对账，按钮「其余单独导入」。
/// 取消/下滑关闭=整批取消无更改。
private struct DuplicateImportSheet: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let review: DuplicateImportReview
    @State private var selectedKeys: Set<String> = []
    @State private var prefixLength: Int

    init(review: DuplicateImportReview) {
        self.review = review
        _prefixLength = State(initialValue: review.prefixLength)
    }

    private var groups: [DuplicateImportGroup] {
        LibraryStore.duplicateGroups(
            videos: review.allVideos, length: prefixLength)
    }
    private var counts: DuplicateImportCounts {
        store.duplicateImportCounts(
            review: review, groups: groups,
            selectedKeys: selectedKeys)
    }
    private var allDuplicateKeys: Set<String> {
        Set(groups.flatMap { $0.files.map { $0.dedupeKey } })
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            summaryCard
            if groups.isEmpty {
                EmptyStateView(
                    systemImage: "checkmark.circle",
                    title: "按前 \(prefixLength) 位没有同名",
                    message: "调小位数可查得更宽；"
                        + "直接点下方按钮，全部文件单独导入。")
                    .frame(maxHeight: .infinity)
            } else {
                List {
                    ForEach(groups) { group in
                        Section {
                            ForEach(group.files) { file in
                                fileRow(file)
                                    .listRowBackground(
                                        AppTheme.cardBackground)
                                    .listRowInsets(EdgeInsets(
                                        top: 10, leading: 16,
                                        bottom: 10, trailing: 16))
                            }
                        } header: {
                            groupHeader(group)
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .frame(maxWidth: 860)
                .frame(maxWidth: .infinity)
            }
        }
        .background(AppTheme.background.ignoresSafeArea())
        .safeAreaInset(edge: .bottom) { bottomBar }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("同名检测")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(.primary)
                Spacer()
                Button("取消导入") {
                    store.cancelDuplicateImport()
                    dismiss()
                }
                .font(.system(size: 16, weight: .medium))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            Text("勾选只决定合并：同组勾中的合并为一个条目，"
                 + "没勾的单独导入。已导入文件只按本次选择"
                 + "拆分/合并：有封面跳过刮削/截帧，没封面"
                 + "进未归类手动处理；新文件按所选模式处理。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Text("按前几位查重")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                stepperButton(
                    systemImage: "minus",
                    enabled: prefixLength > 3) {
                    setPrefixLength(prefixLength - 1)
                }
                Text("\(prefixLength) 位")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.primary)
                    .frame(minWidth: 52)
                    .multilineTextAlignment(.center)
                stepperButton(
                    systemImage: "plus",
                    enabled: prefixLength < 15) {
                    setPrefixLength(prefixLength + 1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(AppTheme.cardBackground,
                        in: RoundedRectangle(
                            cornerRadius: 14, style: .continuous))
            HStack(spacing: 16) {
                Button("全选合并") {
                    selectedKeys = allDuplicateKeys
                }
                .font(.footnote.bold())
                .disabled(groups.isEmpty)
                Button("清空勾选") { selectedKeys = [] }
                    .font(.footnote.bold())
                    .disabled(selectedKeys.isEmpty)
                Spacer()
                Text("勾中合并 · 未勾单独")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, AppTheme.pagePadding)
        .padding(.top, 18)
        .frame(maxWidth: 860)
        .frame(maxWidth: .infinity)
    }

    private func stepperButton(
        systemImage: String, enabled: Bool,
        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(enabled
                                 ? Color.accentColor
                                 : Color.secondary.opacity(0.4))
                .frame(width: 44, height: 44)
                .background(AppTheme.fillBackground,
                            in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleButtonStyle(scale: 0.95))
        .disabled(!enabled)
        .accessibilityLabel(systemImage == "minus"
                            ? "减少查重位数" : "增加查重位数")
    }

    private func setPrefixLength(_ value: Int) {
        prefixLength = min(max(value, 3), 15)
        LibraryStore.duplicatePrefixLength = prefixLength
        // 勾选按文件保留；调位后不在任何同名组里的
        // 文件自动变单独导入，新组文件默认未勾。
    }

    private var summaryCard: some View {
        let summary = counts
        let nonDuplicateFiles: Int =
            summary.totalFiles - summary.duplicateFiles
        let firstLine: String =
            "共 \(summary.totalFiles) 个文件 · 同名 "
            + "\(summary.duplicateFiles) 个"
            + "（\(summary.duplicateGroups) 组）· "
            + "非同名 \(nonDuplicateFiles) 个"
        let secondLine: String =
            "合并 \(summary.mergeGroups) 组，"
            + "其余单独导入 \(summary.separateFiles) 个，"
            + "本批共 \(summary.resultingEntries) 个条目"
        var updateLine: String =
            "其中已在库 \(summary.alreadyImportedFiles) 个文件："
            + "有封面跳过 \(summary.repeatCoverSkipEntries) 条/"
            + "\(summary.repeatCoverSkipFiles) 个，"
            + "没封面进未归类 \(summary.repeatNoCoverEntries) 条/"
            + "\(summary.repeatNoCoverFiles) 个"
        if summary.newProcessEntries > 0 {
            updateLine += "，新文件处理 "
                + "\(summary.newProcessEntries) 条"
            if summary.newProcessRepeatFiles > 0 {
                updateLine += "（含已导入文件 "
                    + "\(summary.newProcessRepeatFiles) 个"
                    + "随新文件合并处理）"
            }
        }
        if summary.splitOutFiles > 0 {
            updateLine += "，从旧条目拆出 \(summary.splitOutFiles) 个"
        }
        if summary.mergedAwayEntries > 0 {
            updateLine += "，合并掉旧条目 \(summary.mergedAwayEntries) 个"
        }
        updateLine += "，不重复建文件记录"
        return VStack(alignment: .leading, spacing: 4) {
            Text(firstLine)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
            Text(secondLine)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            if summary.alreadyImportedFiles > 0 {
                Text(updateLine)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14),
                    in: RoundedRectangle(cornerRadius: 16,
                                         style: .continuous))
        .padding(.horizontal, AppTheme.pagePadding)
        .padding(.top, 14)
        .frame(maxWidth: 860)
        .frame(maxWidth: .infinity)
    }

    private func groupHeader(
        _ group: DuplicateImportGroup) -> some View {
        let groupKeys = Set(group.files.map { $0.dedupeKey })
        let selectedInGroup = groupKeys
            .intersection(selectedKeys).count
        let allSelected = selectedInGroup == group.files.count
        return HStack {
            Text("\(group.key) · \(group.files.count) 个同名"
                 + (selectedInGroup >= 2
                    ? " · 已勾 \(selectedInGroup) 个合并"
                    : selectedInGroup == 1
                        ? " · 已勾 1 个（再勾 1 个才合并）"
                        : ""))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Button(allSelected ? "取消本组" : "本组全选") {
                if allSelected {
                    selectedKeys.subtract(groupKeys)
                } else {
                    selectedKeys.formUnion(groupKeys)
                }
            }
            .font(.footnote.bold())
            .textCase(nil)
        }
    }

    private func fileRow(_ file: VideoFile) -> some View {
        let selected = selectedKeys.contains(file.dedupeKey)
        let imported = store.isFileImported(file)
        let parentName = file.parentCID.flatMap {
            review.parentNames[$0]
        }
        return Button {
            if selected {
                selectedKeys.remove(file.dedupeKey)
            } else {
                selectedKeys.insert(file.dedupeKey)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected
                      ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 26))
                    .foregroundStyle(selected
                                     ? Color.accentColor
                                     : Color.secondary)
                    .frame(width: 34, height: 44)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(file.name)
                            .font(.system(size: 16))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if imported {
                            Text("已导入")
                                .font(.system(
                                    size: 11, weight: .bold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Color.green.opacity(0.16),
                                    in: Capsule())
                                .fixedSize()
                        }
                    }
                    Text([file.sizeText,
                          parentName.map { "在「\($0)」" },
                          selected ? "勾中：合并" : "未勾：单独导入"]
                        .compactMap { $0 }
                        .joined(separator: " · "))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            "\(selected ? "已勾选合并" : "未勾选单独导入")"
            + "\(imported ? "，已导入" : "") \(file.name)")
    }

    private var bottomBar: some View {
        let summary = counts
        return VStack(spacing: 10) {
            Text("全部 \(summary.totalFiles) 个文件都导入："
                 + "合并 \(summary.mergeGroups) 组，"
                 + "其余单独导入 \(summary.separateFiles) 个，"
                 + "本批共 \(summary.resultingEntries) 个条目")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                let keys = selectedKeys
                let length = prefixLength
                dismiss()
                store.confirmDuplicateImport(
                    selectedKeys: keys, prefixLength: length)
            } label: {
                Text("其余单独导入")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, AppTheme.pagePadding)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .frame(maxWidth: 860)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
    }
}
