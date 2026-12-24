import SwiftUI
import UIKit
import LocalAuthentication
import UniformTypeIdentifiers

/// 根视图：系统原生 TabView 底部导航——媒体库 / 未归类 /
/// 演员 / 网盘 / 设置，五标签全显示。搜索不在底部占位
/// （此前 iOS 26 search role 圆钮 + 五标签挤出「更多」，
/// 设置被收进更多），改放媒体库页右上角图标钮。
/// 未登录 115 也照常进主界面（本地片库/设置/备份可用），
/// 登录入口在设置账号区与网盘空状态。深浅色跟随系统。
/// 隐私与安全开关的 UserDefaults 键：
/// App 上锁默认关，四个操作验证默认开。
enum PrivacyKeys {
    static let appLock = "privacy.appLockEnabled"
    static let verifyClearCover = "privacy.verifyClearCover"
    static let verifyClearPlayback = "privacy.verifyClearPlayback"
    static let verifyLogout115 = "privacy.verifyLogout115"
    static let verifyClearCache = "privacy.verifyClearCache"
}

struct ContentView: View {
    @EnvironmentObject private var store: LibraryStore
    /// 冷启动上锁状态：只在进程首次创建时按开关初始化。
    /// 有后台活动（切 App/回桌面/锁屏解锁）进程不重建，
    /// 本状态不变、切回不重验；手动上划划掉后台后重开
    /// 是新进程，才重新上锁。后台不遮界面、不监听
    /// scenePhase 重锁（用户明确要求）。
    @State private var isLocked =
        UserDefaults.standard.bool(forKey: PrivacyKeys.appLock)
    /// 从「文件」App 打开 .kinobackup 时先确认再恢复：
    /// 整库精确恢复会移除备份里没有的本地记录，
    /// 不能点开文件就直接覆盖当前片库。
    @State private var pendingBackupImportURL: URL?

    var body: some View {
        Group {
            if isLocked {
                AppLockView { isLocked = false }
            } else {
                tabView
            }
        }
            // 重复点击当前标签只返回上一级、不跳回根页：
            // 系统默认 re-tap 是 popToRoot，装代理拦截。
            .overlay {
                TabReselectInstaller()
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            }
        // 状态栏正常显示（时间/信号/WiFi/电池），
        // Home 指示条自动；仅播放页沉浸隐藏。
        .statusBarHidden(false)
        .persistentSystemOverlays(.automatic)
        // 不做启动自动补刮：此前每次启动后台逐部重刮女优信息，
        // 每完成一部就发布 entries+全量存盘，持续占主线程与
        // 网络，是全局按键发卡的主因之一；识别/补齐由用户手动。
        .alert("出错了", isPresented: Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
        // 双/多女主选主演员：队列逐个弹，选定按所选归类，
        // 跳过暂用第一位且不再重复弹。
        .sheet(item: Binding(
            get: { isLocked ? nil : store.pendingLeadChoices.first },
            set: { _ in }
        )) { choice in
            LeadActressChoiceView(choice: choice)
                .environmentObject(store)
                .interactiveDismissDisabled(true)
        }
        // 文件 App 里点 .kinobackup：先弹确认，说明整库
        // 精确恢复的后果，用户确认后才导入。
        .onOpenURL { url in
            guard url.pathExtension.lowercased() == "kinobackup"
            else { return }
            pendingBackupImportURL = url
        }
        .confirmationDialog(
            "恢复备份？",
            isPresented: Binding(
                // App 上锁时不弹恢复确认，解锁后再弹，
                // 避免绕过上锁直接覆盖片库。
                get: { pendingBackupImportURL != nil && !isLocked },
                set: { if !$0 && !isLocked {
                    pendingBackupImportURL = nil
                } }),
            titleVisibility: .visible
        ) {
            Button("恢复成备份时样子", role: .destructive) {
                guard let url = pendingBackupImportURL
                else { return }
                pendingBackupImportURL = nil
                Task {
                    do {
                        _ = try await store.importBackupPackage(
                            from: url, mode: .exactRestore)
                        store.selectedTab = 3
                    } catch {
                        store.errorMessage =
                            "备份恢复失败：\(error.localizedDescription)"
                    }
                }
            }
            Button("取消", role: .cancel) {
                pendingBackupImportURL = nil
            }
        } message: {
            Text("将导入「\(pendingBackupImportURL?.lastPathComponent ?? "备份包")」。"
                 + "导入备份会恢复成备份时样子，"
                 + "当前片库中备份里没有的记录会被移除，"
                 + "115 源文件不受影响。账号登录与隐私开关不变。")
        }
    }

    @ViewBuilder
    private var tabView: some View {
        if #available(iOS 26.0, *) {
            TabView(selection: $store.selectedTab) {
                Tab("媒体库", systemImage: "play.rectangle.fill", value: 0) {
                    LibraryView()
                }
                // 未归类放第二位；value 用 4 不动已有标签值
                // （网盘=2 等 selectedTab 跳转不受影响）。
                Tab("未归类", systemImage: "tray", value: 4) {
                    UncategorizedView()
                }
                Tab("演员", systemImage: "person.crop.rectangle", value: 1) {
                    NavigationStack { ActressGridView() }
                }
                Tab("网盘", systemImage: "folder", value: 2) {
                    NavigationStack {
                        BrowserView(cid: "0", title: "115 网盘")
                    }
                }
                Tab("设置", systemImage: "gearshape", value: 3) {
                    SettingsView()
                }
            }
        } else {
            TabView(selection: $store.selectedTab) {
                LibraryView()
                    .tabItem {
                        Label("媒体库", systemImage: "play.rectangle.fill")
                    }
                    .tag(0)
                UncategorizedView()
                    .tabItem {
                        Label("未归类", systemImage: "tray")
                    }
                    .tag(4)
                NavigationStack { ActressGridView() }
                    .tabItem {
                        Label("演员", systemImage: "person.crop.rectangle")
                    }
                    .tag(1)
                NavigationStack {
                    BrowserView(cid: "0", title: "115 网盘")
                }
                .tabItem { Label("网盘", systemImage: "folder") }
                .tag(2)
                SettingsView()
                    .tabItem {
                        Label("设置", systemImage: "gearshape")
                    }
                    .tag(3)
            }
        }
    }
}

/// App 上锁页：只在冷启动（划掉后台重开）
/// 出现，内容完全不渲染；面容/锁屏密码验证通过才进。
/// 跟随系统深浅色。出现后自动弹一次验证（等开屏动画
/// 过去），失败停在本页可点「解锁」重试，系统弹窗自带
/// 锁屏密码入口，密码不经过 App。
struct AppLockView: View {
    let onUnlock: () -> Void
    @State private var message: String?
    @State private var isAuthenticating = false
    @State private var noPasscode = false

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image("SplashIcon")
                .resizable()
                .interpolation(.high)
                .frame(width: 88, height: 88)
                .clipShape(RoundedRectangle(cornerRadius: 20,
                                            style: .continuous))
            Text("Noir")
                .font(.system(size: 30, weight: .bold,
                              design: .rounded))
                .foregroundStyle(.primary)
            Label("已上锁", systemImage: "lock.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(message
                 ?? "验证面容或锁屏密码打开")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button {
                authenticate()
            } label: {
                Text(isAuthenticating ? "验证中…" : "解锁")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: 240)
                    .frame(height: 50)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isAuthenticating)
            if noPasscode {
                // 开锁后用户又删了系统锁屏密码时验证无从
                // 进行：给一条明路，避免永久锁死在门外。
                Button("设备未设锁屏密码，直接进入") {
                    onUnlock()
                }
                .font(.footnote)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppTheme.background.ignoresSafeArea())
        .task {
            // 等冷启动开屏动画（约 0.9s）淡出再弹验证，
            // 避免系统弹窗压在开屏层下。
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            authenticate()
        }
    }

    private func authenticate() {
        guard !isAuthenticating else { return }
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        context.localizedFallbackTitle = "输入锁屏密码"
        var error: NSError?
        guard context.canEvaluatePolicy(
            .deviceOwnerAuthentication, error: &error) else {
            noPasscode = true
            message = "这台设备没有设置锁屏密码，无法验证。"
            return
        }
        isAuthenticating = true
        context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: "解锁 Noir") { success, authError in
            DispatchQueue.main.async {
                isAuthenticating = false
                if success {
                    onUnlock()
                } else if let laError = authError as? LAError,
                          laError.code == .userCancel
                            || laError.code == .systemCancel
                            || laError.code == .appCancel {
                    message = "已取消验证，点「解锁」可重试。"
                } else {
                    message = "验证未通过，点「解锁」重试，"
                        + "或在系统弹窗里输入锁屏密码。"
                }
            }
        }
    }
}

// MARK: - 重复点击当前标签只回上一级

/// 系统默认重复点击当前标签会 popToRoot 直接跳回根页；
/// 用户要求只返回上一级、别跳级。SwiftUI 的 selection
/// Binding 对 re-tap 不保证回调，且现有 NavigationLink
/// 都是无值 destination 型、NavigationPath 管不住，
/// 故在 UIKit 层拦截：给 UITabBarController 套一层代理，
/// shouldSelect 发现点的是当前标签时，对该标签的
/// UINavigationController 只 pop 一级并 return false
/// （已在根页则无动作）；切其他标签照常转发原代理。
/// iOS 26 Tab 与旧版 tabItem 两路底层都是
/// UITabBarController，一并生效。
private struct TabReselectInstaller: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> ProbeViewController {
        ProbeViewController()
    }

    func updateUIViewController(_ vc: ProbeViewController,
                                context: Context) {
        vc.scheduleInstall()
    }

    final class ProbeViewController: UIViewController {
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            scheduleInstall()
        }

        func scheduleInstall() {
            DispatchQueue.main.async { [weak self] in
                self?.install()
            }
        }

        private func install() {
            guard let window = view.window,
                  let root = window.rootViewController,
                  let tabBar = Self.findTabBarController(in: root)
            else { return }
            if !(tabBar.delegate is TabDelegateProxy) {
                let proxy = TabDelegateProxy(
                    original: tabBar.delegate)
                // 切到此前未建导航栈的标签后补装滑动返回。
                proxy.onDidSelect = { [weak self] in
                    self?.scheduleInstall()
                }
                // 代理是 weak 引用，用关联对象保活。
                objc_setAssociatedObject(
                    tabBar, &TabDelegateProxy.associationKey, proxy,
                    .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                tabBar.delegate = proxy
            }
            // 全局滑动返回：给每个标签的导航栈装上
            // （含已呈现 sheet 里的导航栈）。
            for nav in Self.findAllNavigationControllers(in: root) {
                SwipeBackInstaller.install(on: nav)
            }
        }

        private static func findAllNavigationControllers(
            in vc: UIViewController) -> [UINavigationController] {
            var result: [UINavigationController] = []
            if let nav = vc as? UINavigationController {
                result.append(nav)
            }
            for child in vc.children {
                result += findAllNavigationControllers(in: child)
            }
            if let presented = vc.presentedViewController {
                result += findAllNavigationControllers(in: presented)
            }
            return result
        }

        private static func findTabBarController(
            in vc: UIViewController) -> UITabBarController? {
            if let tabBar = vc as? UITabBarController {
                return tabBar
            }
            for child in vc.children {
                if let found = findTabBarController(in: child) {
                    return found
                }
            }
            if let presented = vc.presentedViewController {
                return findTabBarController(in: presented)
            }
            return nil
        }
    }
}

private final class TabDelegateProxy: NSObject,
    UITabBarControllerDelegate {
    static var associationKey: UInt8 = 0
    private weak var original: UITabBarControllerDelegate?
    var onDidSelect: (() -> Void)?

    init(original: UITabBarControllerDelegate?) {
        self.original = original
        super.init()
    }

    func tabBarController(
        _ tabBarController: UITabBarController,
        shouldSelect viewController: UIViewController) -> Bool {
        if viewController === tabBarController.selectedViewController {
            // 点当前标签：只 pop 一级，根页无动作；
            // return false 阻止系统 popToRoot 跳级。
            if let nav = Self.findNavigationController(
                in: viewController),
               nav.viewControllers.count > 1 {
                nav.popViewController(animated: true)
            }
            return false
        }
        return original?.tabBarController?(
            tabBarController, shouldSelect: viewController) ?? true
    }

    func tabBarController(
        _ tabBarController: UITabBarController,
        didSelect viewController: UIViewController) {
        original?.tabBarController?(
            tabBarController, didSelect: viewController)
        onDidSelect?()
    }

    // 其余可选代理方法转发给 SwiftUI 原代理，
    // 免得 selection Binding 等行为被吞。
    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector)
            || (original?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let original, original.responds(to: aSelector) {
            return original
        }
        return super.forwardingTarget(for: aSelector)
    }

    private static func findNavigationController(
        in vc: UIViewController) -> UINavigationController? {
        if let nav = vc as? UINavigationController {
            return nav
        }
        for child in vc.children {
            if let found = findNavigationController(in: child) {
                return found
            }
        }
        return nil
    }
}

// MARK: - 全局滑动返回上一级

/// 全局左滑返回上一级（用户确认：手指往左滑回到上一级，
/// 不是系统左边缘右滑）：给每个导航栈的 view 加一个
/// UIPanGestureRecognizer，水平位移为主且左移达到阈值
/// （80pt，或松手时左移 50pt 以上/快速左甩）即 pop 一级。
/// 系统左边缘 interactivePopGesture 一并保留（多页隐藏
/// 导航栏时 SwiftUI 会禁用它，这里每次 willShow 重申启用），
/// 两种手势方向相反、互不冲突。
/// 冲突处理：触摸落在横向可滚的 ScrollView（海报行等）
/// 内时左滑优先滚海报、不接收触摸；只有海报行已滚到
/// 尽头（再左滑也滚不动）时才放行左滑返回。竖向列表
/// 不拦截，左滑照常返回。滑块/分段控件/文本输入不拦截。
/// 播放页是全屏模态、不在导航栈内，其亮度/音量/进度
/// 拖动手势不受影响。根页（栈深 1）不触发。
private enum SwipeBackInstaller {
    static func install(on nav: UINavigationController) {
        if let proxy = nav.delegate as? NavDelegateProxy {
            proxy.assertSwipeBack(on: nav)
            return
        }
        let proxy = NavDelegateProxy(original: nav.delegate)
        objc_setAssociatedObject(
            nav, &NavDelegateProxy.associationKey, proxy,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        nav.delegate = proxy
        proxy.assertSwipeBack(on: nav)
    }
}

private final class NavDelegateProxy: NSObject,
    UINavigationControllerDelegate, UIGestureRecognizerDelegate {
    static var associationKey: UInt8 = 0
    private weak var original: UINavigationControllerDelegate?
    private weak var navigationController: UINavigationController?
    private weak var leftSwipeGesture: UIPanGestureRecognizer?
    private var leftSwipeDidPop = false

    init(original: UINavigationControllerDelegate?) {
        self.original = original
        super.init()
    }

    func assertSwipeBack(on nav: UINavigationController) {
        navigationController = nav
        // 保留系统左边缘右滑返回。
        if let gesture = nav.interactivePopGestureRecognizer {
            gesture.isEnabled = true
            gesture.delegate = self
        }
        // 左滑（手指往左）返回：装在导航栈 view 上，
        // 只装一次，重复 assert 只更新代理。
        if let existing = nav.view.gestureRecognizers?
            .compactMap({ $0 as? UIPanGestureRecognizer })
            .first(where: { $0.name == "leftSwipeBack" }) {
            existing.delegate = self
            leftSwipeGesture = existing
            return
        }
        let pan = UIPanGestureRecognizer(
            target: self, action: #selector(handleLeftSwipe(_:)))
        pan.name = "leftSwipeBack"
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        nav.view.addGestureRecognizer(pan)
        leftSwipeGesture = pan
    }

    @objc private func handleLeftSwipe(
        _ pan: UIPanGestureRecognizer) {
        guard let nav = navigationController else { return }
        let t = pan.translation(in: nav.view)
        switch pan.state {
        case .began:
            leftSwipeDidPop = false
        case .changed:
            // 左移达到 80pt 且以水平为主，立即回上一级。
            if !leftSwipeDidPop, t.x <= -80,
               abs(t.x) >= abs(t.y) * 1.4 {
                leftSwipeDidPop = true
                popOneLevel()
            }
        case .ended:
            // 松手兜底：左移 50pt 以上，或快速左甩。
            if !leftSwipeDidPop,
               abs(t.x) >= abs(t.y) * 1.4,
               t.x <= -50
                || (t.x <= -30
                    && pan.velocity(in: nav.view).x <= -600) {
                leftSwipeDidPop = true
                popOneLevel()
            }
        default:
            break
        }
    }

    private func popOneLevel() {
        guard let nav = navigationController,
              nav.viewControllers.count > 1,
              nav.transitionCoordinator == nil else { return }
        nav.popViewController(animated: true)
    }

    // MARK: UINavigationControllerDelegate

    func navigationController(
        _ navigationController: UINavigationController,
        willShow viewController: UIViewController,
        animated: Bool) {
        // push/pop 后 SwiftUI 可能重置手势代理，每次重申。
        assertSwipeBack(on: navigationController)
        original?.navigationController?(
            navigationController, willShow: viewController,
            animated: animated)
    }

    func navigationController(
        _ navigationController: UINavigationController,
        didShow viewController: UIViewController,
        animated: Bool) {
        assertSwipeBack(on: navigationController)
        original?.navigationController?(
            navigationController, didShow: viewController,
            animated: animated)
    }

    // MARK: UIGestureRecognizerDelegate

    func gestureRecognizerShouldBegin(
        _ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let nav = navigationController,
              nav.viewControllers.count > 1,
              nav.transitionCoordinator == nil else { return false }
        // 左滑手势只在明确往左、水平为主时开始，
        // 竖向滚动/右滑不抢。
        if gestureRecognizer === leftSwipeGesture,
           let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let t = pan.translation(in: nav.view)
            return t.x <= -12 && abs(t.x) >= abs(t.y) * 1.4
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === leftSwipeGesture,
              let nav = navigationController,
              nav.viewControllers.count > 1 else { return true }
        // 触摸落在横向可滚区域（海报行）内：左滑优先滚
        // 海报，不接收；已滚到尽头则放行左滑返回。
        // 滑块/分段/文本输入同理不拦截。
        let point = touch.location(in: nav.view)
        var view = nav.view.hitTest(point, with: nil)
        while let current = view {
            if current is UISlider
                || current is UISegmentedControl
                || current is UITextField
                || current is UITextView {
                return false
            }
            if let scroll = current as? UIScrollView,
               scroll.isScrollEnabled,
               scroll.contentSize.width > scroll.bounds.width + 2 {
                let maxOffsetX = scroll.contentSize.width
                    - scroll.bounds.width
                    + scroll.adjustedContentInset.right
                if scroll.contentOffset.x < maxOffsetX - 2 {
                    return false
                }
            }
            view = current.superview
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer)
        -> Bool {
        // 不与海报行/列表滚动同时识别，避免返回时
        // 底下内容还跟着滚。
        false
    }

    // 其余可选代理方法转发给 SwiftUI 原代理。
    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector)
            || (original?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let original, original.responds(to: aSelector) {
            return original
        }
        return super.forwardingTarget(for: aSelector)
    }
}

// MARK: - 设置

/// 设置页：简洁分组（账号 / 影片库 / 播放 / 刮削 /
/// 缓存 / 危险操作 / 说明 / 关于）。语义色跟随系统深浅色。
/// embedded=true 时由外层导航栈承载。
struct SettingsView: View {
    @EnvironmentObject private var store: LibraryStore
    var embedded: Bool = false

    /// 待确认的破坏性操作。只用一个 alert 呈现：
    /// 此前 5 个 confirmationDialog 叠在同一视图上，
    /// SwiftUI 同一视图只认最后一个呈现修饰器，
    /// 前面几个点了不弹（真机反馈二次确认没生效）。
    @State private var pendingConfirm: PendingConfirm?
    @State private var showJavDBLogin = false
    @State private var show115Login = false
    /// 高危操作验证失败/取消提示。
    @State private var authMessage: String?
    /// 设备没设锁屏密码时，待额外确认的高危操作。
    @State private var noPasscodeConfirm: PendingConfirm?
    @State private var javDBLoggedIn = false
    @State private var javDBUsername: String?
    /// 清理缓存后强制刷新占用数字。
    @State private var cacheRefreshTick = 0
    /// 封面缓存占用（后台统计后回填，不在 body 里扫目录）。
    @State private var coverUsage: (bytes: Int64, count: Int) = (0, 0)
    @State private var exportedBackupURL: URL?
    @State private var showBackupShare = false
    @State private var showBackupImporter = false
    @State private var showBackupRestoreConfirm = false
    @State private var pendingOpenBackupImporter = false
    @State private var backupResultMessage: String?
    @AppStorage("scrapeSource") private var scrapeSource = "apiFirst"
    @AppStorage("followDeviceOrientationV2")
    private var followDeviceOrientation = true
    /// 隐私与安全五开关：App 上锁默认关，
    /// 四个操作验证默认开。改任一开关先过面容/锁屏
    /// 密码验证，取消/失败开关原样不动。
    @AppStorage(PrivacyKeys.appLock)
    private var appLockEnabled = false
    @AppStorage(PrivacyKeys.verifyClearCover)
    private var verifyClearCover = true
    @AppStorage(PrivacyKeys.verifyClearPlayback)
    private var verifyClearPlayback = true
    @AppStorage(PrivacyKeys.verifyLogout115)
    private var verifyLogout115 = true
    @AppStorage(PrivacyKeys.verifyClearCache)
    private var verifyClearCache = true
    /// 无锁屏密码时待额外确认的开关更改（App 上锁开启
    /// 除外：无密码直接拒绝开启，防把自己锁在门外）。
    @State private var noPasscodeToggle: PendingToggleChange?

    struct PendingToggleChange: Identifiable {
        let id = UUID()
        let title: String
        let apply: () -> Void
    }

    enum PendingConfirm: Identifiable {
        case logout115, logoutJavDB, clearCache
        case clearCover, clearPlayback
        var id: String { "\(self)" }
        var title: String {
            switch self {
            case .logout115: return "退出 115 登录？"
            case .logoutJavDB: return "退出 JavDB 登录？"
            case .clearCache: return "清空本地缓存？"
            case .clearCover: return "清理封面缓存？"
            case .clearPlayback: return "清理播放缓存？"
            }
        }
        var message: String {
            switch self {
            case .logout115:
                return "退出后需重新登录 115 才能浏览网盘与播放，重新登录折腾不好可能触发 115 风控；本地影片库、封面与播放进度保留。"
            case .logoutJavDB:
                return "退出后刮削会全部失败，需重新登录 JavDB 才能刮削；已刮削的影片信息保留。"
            case .clearCache:
                return "将删除本地影片库记录、刮削信息、封面与播放进度，115 网盘源文件不删；之后需重新导入并重新刮削。"
            case .clearCover:
                return "只删封面图片，影片信息保留；封面下次打开需开 VPN 重新下载。"
            case .clearPlayback:
                return "将清除全部播放进度与继续观看记录，不影响影片库。"
            }
        }
        var authReason: String {
            switch self {
            case .logout115: return "确认退出 115 登录"
            case .clearCache: return "确认清空本地缓存"
            case .clearCover: return "确认清理封面缓存"
            case .clearPlayback: return "确认清理播放缓存"
            case .logoutJavDB: return "确认操作"
            }
        }
        var confirmTitle: String {
            switch self {
            case .logout115, .logoutJavDB: return "退出登录"
            case .clearCache: return "清空"
            case .clearCover: return "清理封面缓存"
            case .clearPlayback: return "清理播放缓存"
            }
        }
    }

    /// 该操作是否要过验证：看「隐私与安全」对应开关
    /// 。退出 JavDB
    /// 不在保护范围，只二次确认。
    private func verificationEnabled(
        for action: PendingConfirm) -> Bool {
        switch action {
        case .clearCover: return verifyClearCover
        case .clearPlayback: return verifyClearPlayback
        case .logout115: return verifyLogout115
        case .clearCache: return verifyClearCache
        case .logoutJavDB: return false
        }
    }

    /// 二次确认文案：验证开关开着才提验证那句，
    /// 关了只说后果，不误导。
    private func confirmMessage(
        for action: PendingConfirm) -> String {
        verificationEnabled(for: action)
            ? action.message
                + "确认后还需验证面容或锁屏密码，通过才执行。"
            : action.message
    }

    /// 改隐私开关先验证：成功才真正写入，取消/失败
    /// 开关保持原样。设备无锁屏密码时：开启 App 上锁
    /// 直接拒绝（防锁死门外）；其余开关走额外确认，
    /// 与高危操作无密码兜底一致，不静默生效。
    private func requestToggleChange(
        title: String, isAppLock: Bool = false,
        target: Bool, apply: @escaping (Bool) -> Void) {
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        context.localizedFallbackTitle = "输入锁屏密码"
        var error: NSError?
        guard context.canEvaluatePolicy(
            .deviceOwnerAuthentication, error: &error) else {
            if isAppLock && target {
                authMessage = "这台设备没有设置锁屏密码，"
                    + "无法开启 App 上锁。请先在系统设置里"
                    + "设好锁屏密码再开启，开关保持关闭。"
            } else {
                noPasscodeToggle = PendingToggleChange(
                    title: title) { apply(target) }
            }
            return
        }
        context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: "确认更改「\(title)」") {
            success, authError in
            DispatchQueue.main.async {
                if success {
                    apply(target)
                } else if let laError = authError as? LAError,
                          laError.code == .userCancel
                            || laError.code == .systemCancel
                            || laError.code == .appCancel {
                    authMessage = "已取消验证，开关未更改。"
                } else {
                    authMessage = "验证未通过，开关未更改。"
                }
            }
        }
    }

    /// 高危操作第二道关：系统面容/锁屏密码验证
    /// （deviceOwnerAuthentication，密码不经过 App）。
    /// 设备没设锁屏密码时不静默执行，弹额外确认。
    private func authenticateThenPerform(_ action: PendingConfirm) {
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        context.localizedFallbackTitle = "输入锁屏密码"
        var error: NSError?
        guard context.canEvaluatePolicy(
            .deviceOwnerAuthentication, error: &error) else {
            noPasscodeConfirm = action
            return
        }
        context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: action.authReason) { success, authError in
            DispatchQueue.main.async {
                if success {
                    perform(action)
                } else if let laError = authError as? LAError,
                          laError.code == .userCancel
                            || laError.code == .systemCancel
                            || laError.code == .appCancel {
                    authMessage = "已取消验证，未执行该操作。"
                } else {
                    authMessage = "验证未通过，未执行该操作。"
                }
            }
        }
    }

    private func perform(_ action: PendingConfirm) {
        switch action {
        case .logout115:
            store.logout()
        case .logoutJavDB:
            Task {
                await JavDBAPIClient.shared.logout()
                await refreshJavDBState()
            }
        case .clearCache:
            store.clearCache()
        case .clearCover:
            store.clearCoverCache()
            cacheRefreshTick += 1
        case .clearPlayback:
            store.clearPlaybackCache()
            cacheRefreshTick += 1
        }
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
        .alert(pendingConfirm?.title ?? "",
               isPresented: Binding(
                   get: { pendingConfirm != nil },
                   set: { if !$0 { pendingConfirm = nil } }),
               presenting: pendingConfirm) { action in
            Button("取消", role: .cancel) { pendingConfirm = nil }
            Button(action.confirmTitle, role: .destructive) {
                pendingConfirm = nil
                if verificationEnabled(for: action) {
                    authenticateThenPerform(action)
                } else {
                    perform(action)
                }
            }
        } message: { action in
            Text(confirmMessage(for: action))
        }
        .alert("未设置锁屏密码",
               isPresented: Binding(
                   get: { noPasscodeConfirm != nil },
                   set: { if !$0 { noPasscodeConfirm = nil } }),
               presenting: noPasscodeConfirm) { action in
            Button("取消", role: .cancel) { noPasscodeConfirm = nil }
            Button("仍然执行", role: .destructive) {
                noPasscodeConfirm = nil
                perform(action)
            }
        } message: { _ in
            Text("这台设备没有设置锁屏密码，无法用密码确认高危操作。建议先在系统设置里设好锁屏密码。确定仍要执行吗？")
        }
        .alert("验证", isPresented: Binding(
            get: { authMessage != nil },
            set: { if !$0 { authMessage = nil } })) {
            Button("好", role: .cancel) { authMessage = nil }
        } message: {
            Text(authMessage ?? "")
        }
        .alert("未设置锁屏密码",
               isPresented: Binding(
                   get: { noPasscodeToggle != nil },
                   set: { if !$0 { noPasscodeToggle = nil } }),
               presenting: noPasscodeToggle) { change in
            Button("取消", role: .cancel) {
                noPasscodeToggle = nil
            }
            Button("仍然更改", role: .destructive) {
                noPasscodeToggle = nil
                change.apply()
            }
        } message: { change in
            Text("这台设备没有设置锁屏密码，无法用密码确认更改「\(change.title)」。确定仍要更改吗？")
        }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                settingsHeader
                accountCard
                libraryCard
                backupCard
                playbackCard
                scrapeCard
                cacheCard
                privacyCard
                dangerCard
                notesCard
                aboutCard
            }
            .padding(.horizontal, AppTheme.pagePadding)
            .padding(.top, 8)
            .padding(.bottom, 36)
            // 全设备全宽适配（iPhone/iPad 横竖屏无黑边）；
            // 背景满幅，第一张卡在状态栏之下。
            .frame(maxWidth: AppTheme.pageMaxWidth)
            .frame(maxWidth: .infinity)
        }
        .background(AppTheme.groupedBackground.ignoresSafeArea())
        // 与其他标签统一隐藏系统导航栏、自绘大标题：
        // 此前设置页有系统大标题栏、其余页隐藏，切标签
        // 与 push 时安全区高度变化，内容下移闪一下。
        .toolbar(.hidden, for: .navigationBar)
        .animation(AppAnimation.standard, value: coverUsage.count)
        .animation(AppAnimation.standard, value: javDBLoggedIn)
        .task { await refreshJavDBState() }
        .task(id: cacheRefreshTick) {
            // 目录枚举+逐文件取大小放后台：此前在 body 同步执行，
            // 封面越多每次渲染卡得越久（设置页在 TabView 里，
            // 还会拖累全局重渲染）。
            let usage = await Task.detached(priority: .utility) {
                CoverCache.shared.usage()
            }.value
            coverUsage = usage
        }
        .confirmationDialog(
            "恢复备份？",
            isPresented: $showBackupRestoreConfirm,
            titleVisibility: .visible
        ) {
            Button("选择备份包并恢复", role: .destructive) {
                // 等确认框收起后再打开文件选择器，
                // 避免两个呈现互相顶掉导致点选无反应。
                pendingOpenBackupImporter = true
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("导入备份会恢复成备份时样子，"
                 + "当前片库中备份里没有的记录会被移除，"
                 + "115 源文件不受影响。账号登录与隐私开关不变。"
                 + "备份包校验不通过时不会改动当前片库。")
        }
        .onChange(of: showBackupRestoreConfirm) { shown in
            guard !shown, pendingOpenBackupImporter else { return }
            pendingOpenBackupImporter = false
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.35) {
                showBackupImporter = true
            }
        }
        .fileImporter(
            isPresented: $showBackupImporter,
            allowedContentTypes: [
                UTType(filenameExtension: "kinobackup") ?? .data,
                .data
            ],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task {
                    do {
                        backupResultMessage =
                            try await store.importBackupPackage(
                                from: url, mode: .exactRestore)
                    } catch {
                        backupResultMessage =
                            "恢复失败：\(error.localizedDescription)"
                    }
                }
            case .failure(let error):
                backupResultMessage =
                    "选择备份包失败：\(error.localizedDescription)"
            }
        }
        .sheet(isPresented: $showBackupShare) {
            if let exportedBackupURL {
                ActivityShareView(items: [exportedBackupURL])
            }
        }
        .alert("备份", isPresented: Binding(
            get: { backupResultMessage != nil },
            set: { if !$0 { backupResultMessage = nil } }
        )) {
            Button("好", role: .cancel) { backupResultMessage = nil }
        } message: {
            Text(backupResultMessage ?? "")
        }
        .sheet(isPresented: $show115Login) {
            LoginView()
                .environmentObject(store)
                .statusBarHidden(false)
                .persistentSystemOverlays(.automatic)
        }
        .sheet(isPresented: $showJavDBLogin) {
            JavDBLoginView {
                Task { await refreshJavDBState() }
            }
            .liquidGlassSheet()
            .statusBarHidden(false)
            .persistentSystemOverlays(.automatic)
        }
    }

    // MARK: 各分组卡

    /// 设置页标题：干净大标题 + 右侧版本号，
    /// 与媒体库等根页同一字号层级，不堆装饰。
    private var settingsHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("设置")
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(.primary)
            Spacer()
            Text(Self.versionText)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 4)
        .padding(.top, 4)
    }

    private var accountCard: some View {
        SettingsGroup(title: "账号", icon: "person.crop.circle.fill",
                      iconColor: .blue) {
            SettingsRow(icon: "cloud.fill", iconColor: .blue,
                        title: "115 登录状态",
                        value: store.isLoggedIn ? "已登录" : "未登录")
            if !store.isLoggedIn {
                SettingsDivider()
                SettingsButtonRow(icon: "key.fill", iconColor: .blue,
                                  title: "登录 115 账号") {
                    show115Login = true
                }
            }
            SettingsDivider()
            SettingsRow(
                icon: "person.crop.circle.fill", iconColor: .green,
                title: "JavDB 登录状态",
                value: javDBLoggedIn
                    ? "已登录\(javDBUsername.map { "（\($0)）" } ?? "")"
                    : "未登录")
            if !javDBLoggedIn {
                SettingsDivider()
                SettingsButtonRow(icon: "key.fill", iconColor: .green,
                                  title: "登录 JavDB 账号") {
                    showJavDBLogin = true
                }
            }
        }
    }

    private var libraryCard: some View {
        SettingsGroup(title: "影片库", icon: "film.stack",
                      iconColor: .purple) {
            SettingsRow(icon: "film.stack", iconColor: .purple,
                        title: "影片数量",
                        value: "\(store.entries.count) 部")
            SettingsDivider()
            SettingsRow(icon: "folder.fill",
                        iconColor: .orange, title: "未识别文件",
                        value: "\(store.unrecognizedFiles.count) 个")
            if let name = store.lastScanRootName {
                SettingsDivider()
                SettingsRow(icon: "folder.fill",
                            iconColor: AppTheme.folderBlue,
                            title: "上次扫描目录", value: name)
            }
            if let date = store.lastScanDate {
                SettingsDivider()
                SettingsRow(icon: "clock.fill", iconColor: .gray,
                            title: "上次扫描时间",
                            value: date.formatted(date: .abbreviated,
                                                  time: .shortened))
            }
        }
    }

    /// 备份：导出全部封面+片库状态为 .kinobackup 存
    /// 手机本地/发另一台设备；导入是整库精确恢复，
    /// 以备份为准，备份里没有的本地记录会被移除。
    private var backupCard: some View {
        SettingsGroup(
            title: "备份", icon: "externaldrive.fill.badge.checkmark",
            iconColor: .green,
            footer: "备份包包含全部封面、影片资料、演员分类与自定义头像、字幕挂载、本地归类、未识别、已导入记录、播放进度和每页排序。导出后在分享面板选「存储到文件」存到手机本地，也可发给另一台装 Noir 的设备。导入备份会恢复成备份时样子，当前片库中备份里没有的记录会被移除，115 源文件不受影响；账号登录与隐私开关不变。") {
            SettingsButtonRow(
                icon: "square.and.arrow.up.fill", iconColor: .green,
                title: store.isBackupWorking
                    ? "正在打包备份…" : "导出备份（全部封面+信息）",
                disabled: store.isBackupWorking) {
                Task {
                    do {
                        exportedBackupURL =
                            try await store.exportBackupPackage()
                        showBackupShare = true
                    } catch {
                        backupResultMessage =
                            "导出失败：\(error.localizedDescription)"
                    }
                }
            }
            SettingsDivider()
            SettingsButtonRow(
                icon: "square.and.arrow.down.fill", iconColor: .blue,
                title: "导入备份包（整库恢复）",
                disabled: store.isBackupWorking
                    || store.isScanning || store.isScraping) {
                showBackupRestoreConfirm = true
            }
            if !store.backupStatusText.isEmpty {
                SettingsDivider()
                Text(store.backupStatusText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        }
    }

    private var playbackCard: some View {
        SettingsGroup(
            title: "播放", icon: "play.rectangle.fill",
            iconColor: .indigo,
            footer: followDeviceOrientation
                ? "播放方向跟随手机：横握横屏、竖握竖屏。"
                : "点播放直接横屏全屏播放。") {
            HStack(spacing: 12) {
                SettingsIcon(systemImage: "iphone.radiowaves.left.and.right",
                             color: .indigo)
                Text("跟随手机方向")
                    .font(.system(size: 15))
                    .foregroundStyle(.primary)
                Spacer()
                Toggle("", isOn: $followDeviceOrientation)
                    .labelsHidden()
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .hitRect()
        }
    }

    private var scrapeCard: some View {
        SettingsGroup(
            title: "刮削与兜底数据源", icon: "wand.and.stars",
            iconColor: .teal,
            footer: "JavDB 接口刮削需要登录账号，不登录会全部刮削失败。JavDB 失败后依次尝试各兜底源，番号严格一致且封面能下载才采用；刮削时请开 VPN，成功后封面与信息缓存在本机。") {
            HStack(spacing: 12) {
                SettingsIcon(systemImage: "antenna.radiowaves.left.and.right",
                             color: .teal)
                Text("刮削来源")
                    .font(.system(size: 15))
                    .foregroundStyle(.primary)
                Spacer()
                Picker("刮削来源", selection: $scrapeSource) {
                    Text("API 优先").tag("apiFirst")
                    Text("仅网页").tag("webOnly")
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .hitRect()
            ForEach(Array(FallbackSource.allCases.enumerated()),
                    id: \.element.rawValue) { index, source in
                SettingsDivider()
                SourceToggleView(source: source)
            }
        }
    }

    private var cacheCard: some View {
        let usage = coverUsage
        return SettingsGroup(
            title: "缓存管理", icon: "internaldrive.fill",
            iconColor: .pink,
            footer: "清理封面缓存只删封面图片，影片信息保留，封面下次打开按需重新下载（需开 VPN）；清理播放缓存只清播放进度与继续观看，不影响影片库。两个清理先二次确认，「隐私与安全」里对应验证开关打开时还需验证面容或锁屏密码。") {
            SettingsRow(
                icon: "photo.stack", iconColor: .pink,
                title: "封面缓存",
                value: "\(usage.count) 张 · "
                    + ByteCountFormatter.string(
                        fromByteCount: usage.bytes, countStyle: .file))
            SettingsDivider()
            SettingsRow(icon: "play.rectangle.fill", iconColor: .orange,
                        title: "播放缓存",
                        value: "\(store.playbackCacheCount) 条继续观看记录")
            SettingsDivider()
            SettingsButtonRow(icon: "photo", iconColor: .red,
                              title: "清理封面缓存", destructive: true,
                              disabled: usage.count == 0) {
                pendingConfirm = .clearCover
            }
            SettingsDivider()
            SettingsButtonRow(icon: "clock.arrow.circlepath",
                              iconColor: .red, title: "清理播放缓存",
                              destructive: true,
                              disabled: store.playbackCacheCount == 0) {
                pendingConfirm = .clearPlayback
            }
        }
    }

    /// 隐私与安全：复用设置页分组卡/行/图标
    /// 组件，图标与对应操作行同符号同颜色，不出现第二
    /// 种类型。五开关独立，改开关先验证（见
    /// requestToggleChange）。
    private var privacyCard: some View {
        SettingsGroup(
            title: "隐私与安全", icon: "lock.shield.fill",
            iconColor: .purple,
            footer: "App 上锁打开后，只有把 Noir 从后台划掉再重新打开才需要验证面容或锁屏密码；只是切到别的软件、回桌面或锁屏解锁回来，有后台活动不上锁。操作验证打开时，对应操作先二次提醒，再验证通过才执行；关掉则只二次提醒。修改以上开关需要先验证一次，防止别人拿到手机偷偷关掉保护。") {
            privacyToggleRow(
                icon: "lock.fill", iconColor: .purple,
                title: "App 上锁",
                subtitle: "划掉后台重开才验证",
                isOn: appLockEnabled) { target in
                requestToggleChange(
                    title: "App 上锁", isAppLock: true,
                    target: target) { appLockEnabled = $0 }
            }
            SettingsDivider()
            privacyToggleRow(
                icon: "photo", iconColor: .red,
                title: "清理封面缓存验证",
                isOn: verifyClearCover) { target in
                requestToggleChange(
                    title: "清理封面缓存验证",
                    target: target) { verifyClearCover = $0 }
            }
            SettingsDivider()
            privacyToggleRow(
                icon: "clock.arrow.circlepath", iconColor: .red,
                title: "清理播放缓存验证",
                isOn: verifyClearPlayback) { target in
                requestToggleChange(
                    title: "清理播放缓存验证",
                    target: target) { verifyClearPlayback = $0 }
            }
            SettingsDivider()
            privacyToggleRow(
                icon: "rectangle.portrait.and.arrow.right",
                iconColor: .red,
                title: "退出 115 登录验证",
                isOn: verifyLogout115) { target in
                requestToggleChange(
                    title: "退出 115 登录验证",
                    target: target) { verifyLogout115 = $0 }
            }
            SettingsDivider()
            privacyToggleRow(
                icon: "trash.fill", iconColor: .red,
                title: "清空本地缓存验证",
                isOn: verifyClearCache) { target in
                requestToggleChange(
                    title: "清空本地缓存验证",
                    target: target) { verifyClearCache = $0 }
            }
        }
    }

    /// 隐私开关行：与播放/刮削开关行同排版（图标+标题
    /// +绿色 Toggle），Toggle 的 set 被拦截先验证，
    /// 验证通过才写入，开关视觉随存储值走。
    private func privacyToggleRow(
        icon: String, iconColor: Color, title: String,
        subtitle: String? = nil, isOn: Bool,
        onChange: @escaping (Bool) -> Void
    ) -> some View {
        HStack(spacing: 12) {
            SettingsIcon(systemImage: icon, color: iconColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            Toggle("", isOn: Binding(
                get: { isOn },
                set: { target in
                    if target != isOn { onChange(target) }
                }))
                .labelsHidden()
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
        .hitRect()
    }

    /// 破坏性操作单独红色区，全部先弹二次确认。
    private var dangerCard: some View {
        SettingsGroup(title: "危险操作", icon: "exclamationmark.triangle.fill",
                      iconColor: .red, danger: true,
                      footer: "退出 115 登录后需重新扫码登录才能浏览网盘与播放，本地影片库、封面与播放进度保留。退出 JavDB 登录后刮削会全部失败，需重新登录才能刮削，已刮削的影片信息保留。清空本地缓存会删除本地影片库记录、刮削信息、封面与播放进度，115 网盘源文件不删，之后需重新导入并重新刮削。以上操作先二次确认；「隐私与安全」里对应验证开关打开时，还需验证面容或锁屏密码，通过才执行。") {
            if store.isLoggedIn {
                SettingsButtonRow(
                    icon: "rectangle.portrait.and.arrow.right",
                    iconColor: .red, title: "退出 115 登录",
                    destructive: true) {
                    pendingConfirm = .logout115
                }
            }
            if store.isLoggedIn && javDBLoggedIn {
                SettingsDivider()
            }
            if javDBLoggedIn {
                SettingsButtonRow(
                    icon: "rectangle.portrait.and.arrow.right",
                    iconColor: .red, title: "退出 JavDB 登录",
                    destructive: true) {
                    pendingConfirm = .logoutJavDB
                }
            }
            if store.isLoggedIn || javDBLoggedIn {
                SettingsDivider()
            }
            SettingsButtonRow(icon: "trash.fill", iconColor: .red,
                              title: "清空本地缓存", destructive: true) {
                pendingConfirm = .clearCache
            }
        }
    }

    private var notesCard: some View {
        SettingsGroup(title: "说明", icon: "doc.text.fill",
                      iconColor: .gray) {
            Text("115 与 JavDB 接口均为非官方实现，可能随对方改版失效。刮削数据与封面仅保存在本机；影片库只显示番号严格一致且有封面的条目，未达标的在媒体库右上角失败入口处理，可手动修改匹配且不被重新扫描覆盖。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
    }

    private var aboutCard: some View {
        SettingsGroup(title: "关于", icon: "info.circle.fill",
                      iconColor: .gray) {
            SettingsRow(icon: "info.circle.fill", iconColor: .gray,
                        title: "软件版本", value: Self.versionText)
            SettingsDivider()
            SettingsRow(icon: "app.fill", iconColor: .blue,
                        title: "Noir", value: "私人影院")
        }
    }

    private func refreshJavDBState() async {
        javDBLoggedIn = await JavDBAPIClient.shared.isLoggedIn
        javDBUsername = await JavDBAPIClient.shared.loggedInUsername
    }
}

extension SettingsView {
    /// 关于页版本（2.0 全新 UI）。
    static var versionText: String { "v2.4.0" }
}

// MARK: - 设置行组件

/// 设置分组：小标题 + 圆角卡 + 可选脚注，简洁排版；
/// danger 仅保留语义标记，卡面与普通分组一致，
/// 破坏性靠行内红字区分。
struct SettingsGroup<Content: View>: View {
    let title: String
    var icon: String = "gearshape.fill"
    var iconColor: Color = .gray
    var danger: Bool = false
    var footer: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) { content() }
                .background(AppTheme.groupedCard,
                            in: RoundedRectangle(cornerRadius: 16,
                                                 style: .continuous))
            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }
}

/// 设置行左侧彩色圆角图标。
struct SettingsIcon: View {
    let systemImage: String
    let color: Color

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(color,
                        in: RoundedRectangle(cornerRadius: 8,
                                             style: .continuous))
    }
}

/// 设置信息行：图标 + 标题 + 右侧值。
struct SettingsRow: View {
    let icon: String
    let iconColor: Color
    let title: String
    let value: String

    var body: some View {
        HStack(spacing: 12) {
            SettingsIcon(systemImage: icon, color: iconColor)
            Text(title)
                .font(.system(size: 15))
                .foregroundStyle(.primary)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
    }
}

/// 设置按钮行。
struct SettingsButtonRow: View {
    let icon: String
    let iconColor: Color
    let title: String
    var destructive: Bool = false
    var disabled: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                SettingsIcon(systemImage: icon, color: iconColor)
                Text(title)
                    .font(.system(size: 15,
                                  weight: destructive ? .regular
                                      : .medium))
                    .foregroundStyle(destructive ? Color.red
                                     : Color.accentColor)
                Spacer()
                if !destructive {
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .hitRect()
        }
        .buttonStyle(PressScaleButtonStyle(scale: 0.99))
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }
}

/// 设置卡内分隔线（左缩进对齐标题）。
struct SettingsDivider: View {
    var body: some View {
        Divider()
            .padding(.leading, 58)
    }
}

/// 单个兜底数据源开关（默认全开，键与 FallbackSource.defaultsKey 一致）。
struct SourceToggleView: View {
    let source: FallbackSource
    @AppStorage private var enabled: Bool

    init(source: FallbackSource) {
        self.source = source
        _enabled = AppStorage(wrappedValue: true, source.defaultsKey)
    }

    var body: some View {
        HStack(spacing: 12) {
            SettingsIcon(systemImage: "globe", color: .cyan)
            Text(source.displayName)
                .font(.system(size: 15))
                .foregroundStyle(.primary)
            Spacer()
            Toggle("", isOn: $enabled.animation(AppAnimation.quick))
                .labelsHidden()
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
        .hitRect()
    }
}


/// 双/多女主选主演员弹窗：逐个排队，
/// 选谁就按谁归类；跳过暂用第一位，不再重复弹。
struct LeadActressChoiceView: View {
    @EnvironmentObject private var store: LibraryStore
    let choice: LeadActressChoice

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("\(choice.code)《\(choice.title)》刮到 "
                         + "\(choice.actresses.count) 位女优，"
                         + "选一位作主演员，影片按她归类。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("选择主演员") {
                    ForEach(choice.actresses, id: \.self) { name in
                        Button {
                            store.resolveLeadChoice(
                                code: choice.code, name: name)
                        } label: {
                            HStack {
                                Text(name)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.bold())
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                    }
                }
                Section {
                    Button("跳过（暂用第一位：\(choice.actresses.first ?? "")）") {
                        store.resolveLeadChoice(
                            code: choice.code, name: nil)
                    }
                }
            }
            .navigationTitle("选主演员")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// 系统分享面板（导出备份包存到「文件」/发给另一台设备）。
struct ActivityShareView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(
        context: Context) -> UIActivityViewController {
        UIActivityViewController(
            activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(
        _ uiViewController: UIActivityViewController,
        context: Context) {}
}
