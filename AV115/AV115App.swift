import SwiftUI
import UIKit

/// 方向锁：主界面只竖屏；播放器呈现时放行全部方向，
/// 由系统原生旋转跟随手机方向（状态栏/音量条/安全区
/// 全部系统同步适配），退出播放恢复竖屏锁。
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .portrait

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }
}

/// 2.0.0 登录重置：首次启动 2.0.0 时清空旧版 115 / JavDB 登录，
/// 要求按新方式重新登录（115 安全扫码为默认、JavDB 独立设备会话）。
///
/// 只清登录凭据，不清媒体库缓存（条目/封面/播放进度/已导入记录
/// 全部保留，重新登录后照常显示）。
/// 必须在 `LibraryStore` 初始化（读钥匙串 Cookie）与
/// `JavDBAPIClient.shared` 首次访问（读钥匙串 token）之前执行，
/// 否则旧凭据已进内存、删钥匙串也挡不住本次启动直接进主界面。
enum LoginReset200 {
    /// 2.0.0 登录重置已执行的标记（只执行一次，之后正常保留登录）。
    static let doneKey = "av115.loginReset.2.0.0.done"
    /// 曾有旧登录被清空时置位，登录页据此提示用户重新登录，用户确认后清除。
    static let noticePendingKey = "av115.loginReset.2.0.0.noticePending"
    /// WKWebView 里 115 旧网页 Cookie 待清标记：网页 Cookie 清理是异步的，
    /// 由 WebLoginView 首次打开时在加载页面前完成（见该文件）。
    static let webCookiePurgePendingKey = "av115.loginReset.2.0.0.webCookiePurgePending"

    static func performIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }

        // 先记录是否存在旧登录：全新安装没有旧登录，不弹「已清空」提示。
        let hadOldLogin = KeychainStore.load() != nil
            || KeychainStore.load(account: "javdb-token") != nil
            || defaults.string(forKey: "javdbUsername") != nil

        // 115：删钥匙串 Cookie（LibraryStore.saveCookie/logout 同一 account），
        // 并清 URLSession 共享 Cookie 仓库里的 115 Cookie；
        // WKWebView 的网页 Cookie 另走 webCookiePurgePendingKey 异步清理。
        KeychainStore.delete()
        if let cookies = HTTPCookieStorage.shared.cookies {
            for cookie in cookies
            where cookie.domain == "115.com" || cookie.domain.hasSuffix(".115.com") {
                HTTPCookieStorage.shared.deleteCookie(cookie)
            }
        }
        // 扫码终端重置为默认的支付宝小程序，避免旧版选的已下架终端
        // （如电视端/网页端）在 2.0.0 首次扫码就失败。
        defaults.removeObject(forKey: LoginAppType.storageKey)

        // JavDB：删钥匙串 token 与用户名（JavDBAPIClient.logout 同一组键）。
        // 本 App 独立生成的设备标识（javdbDeviceUUID 等）保留：
        // 重新登录仍是本 App 自己的独立设备会话，不顶 JavDB 官方 App。
        KeychainStore.delete(account: "javdb-token")
        defaults.removeObject(forKey: "javdbUsername")

        defaults.set(true, forKey: doneKey)
        defaults.set(true, forKey: webCookiePurgePendingKey)
        if hadOldLogin {
            defaults.set(true, forKey: noticePendingKey)
        }
        // 注意：不动媒体库缓存与刮削/封面缓存，重新登录后直接恢复。
    }
}

/// 根 hosting controller：2.3.4 起状态栏恢复显示
/// （时间/信号/WiFi/电池正常显示），Home 指示条不隐藏；
/// 仅播放页保留沉浸隐藏。
/// 前提是 Info.plist UIViewControllerBasedStatusBarAppearance
/// =true；2.0.9 设 false 时本 override 与 SwiftUI
/// .statusBarHidden 全被忽略，状态栏照常显示（实测截图）。
final class ImmersiveHostingController<Content: View>:
    UIHostingController<Content> {
    override var prefersStatusBarHidden: Bool { false }
    override var preferredStatusBarUpdateAnimation:
        UIStatusBarAnimation { .none }
    override var childForStatusBarHidden: UIViewController? { nil }
    override var childForStatusBarStyle: UIViewController? { nil }
    override var prefersHomeIndicatorAutoHidden: Bool { false }
}

/// 把根视图装进 ImmersiveHostingController。SwiftUI App
/// 生命周期下无法直接替换 WindowGroup 的 hosting
/// controller，用 representable 包装是最稳的可编译做法；
/// 外层再叠 .statusBarHidden(false) 覆盖系统问外层
/// hosting controller 的情况，逐页修饰兜底 push 页面。
struct ImmersiveRootView: UIViewControllerRepresentable {
    let store: LibraryStore

    func makeUIViewController(
        context: Context
    ) -> ImmersiveHostingController<AnyView> {
        let controller = ImmersiveHostingController(rootView: AnyView(
            RootContainerView()
                .environmentObject(store)
                .statusBarHidden(false)
                .persistentSystemOverlays(.automatic)))
        // 内层 hosting view 必须跟随外层 frame 伸缩：
        // 否则窗口尺寸/安全区变化（LiveContainer 宿主
        // 横竖屏、安全区注入）后内层 frame 停在旧值，
        // 视觉与触摸坐标整体错位（点第一个海报要点到
        // 屏幕最左边才触发）。
        controller.view.autoresizingMask = [
            .flexibleWidth, .flexibleHeight]
        return controller
    }

    func updateUIViewController(
        _ uiViewController: ImmersiveHostingController<AnyView>,
        context: Context) {
        // 每次更新把内层 view 钉回父视图 bounds 原点，
        // 杜绝 frame origin 残留偏移。
        if let superview = uiViewController.view.superview,
           uiViewController.view.frame != superview.bounds {
            uiViewController.view.frame = superview.bounds
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiViewController: ImmersiveHostingController<AnyView>,
        context: Context
    ) -> CGSize? {
        // 严格按外层提议尺寸占满，不用 hosting controller
        // 的 fitting size（内容固有尺寸会让根视图小于
        // 窗口、居中偏移，触摸区随之整体错位）。
        proposal.replacingUnspecifiedDimensions()
    }
}

/// 根容器：主界面 + 冷启动开屏动画（一模一样 X：
/// 黑底、App 图标居中静止，随后图标快速放大充满
/// 屏幕同时淡出，露出主界面）。
/// 开屏只是盖在主界面上的视觉层，ContentView 在其下
/// 同步渲染/加载，不挡数据、不卡启动；状态只在进程
/// 首次创建时为 true，热切换回前台不重播。
struct RootContainerView: View {
    @State private var showSplash = true

    var body: some View {
        ZStack {
            ContentView()
            if showSplash {
                SplashView {
                    showSplash = false
                }
                .transition(.opacity)
                .zIndex(1)
            }
        }
    }
}

/// 开屏动画：一模一样 X——全屏黑底，真实 App 图标
/// 居中静止短暂停留（无字标、无先缩小淡入），随后
/// 图标快速放大充满屏幕（放大穿越式）、整层淡出，
/// 露出已加载的主界面。总时长约 1.0 秒；不吃触摸，
/// 动画期间点按直达主界面。
struct SplashView: View {
    let onFinished: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var logoScale: CGFloat = 1
    @State private var layerOpacity: Double = 1

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()
            logo
                .scaleEffect(logoScale)
        }
        .opacity(layerOpacity)
        .allowsHitTesting(false)
        .statusBarHidden(false)
        .persistentSystemOverlays(.automatic)
        .task {
            await play()
        }
    }

    /// 真实 App 图标图：SplashIcon.imageset 的
    /// icon-1024.png 由 scripts/generate_icon.py 与桌面
    /// 图标同一脚本、同一图构建时生成（见 project.yml
    /// preBuildScripts），不是矢量复刻。图标原图是满幅
    /// 方图，按系统图标圆角裁切显示。
    private var logo: some View {
        Image("SplashIcon")
            .resizable()
            .interpolation(.high)
            .frame(width: 104, height: 104)
            .clipShape(RoundedRectangle(cornerRadius: 23,
                                        style: .continuous))
    }

    private func play() async {
        // 图标居中静止短暂停留（X 原版无入场动作）。
        try? await Task.sleep(nanoseconds: 450_000_000)
        guard !Task.isCancelled else { return }
        if reduceMotion {
            // 减弱动态效果：只淡出，不放大。
            withAnimation(.easeIn(duration: 0.3)) {
                layerOpacity = 0
            }
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard !Task.isCancelled else { return }
            onFinished()
            return
        }
        // 图标快速放大充满屏幕，放大后半程整层淡出，
        // 露出主界面（X 的 logo 放大穿越式）。
        withAnimation(.easeIn(duration: 0.55)) {
            logoScale = 14
        }
        withAnimation(.easeIn(duration: 0.35).delay(0.2)) {
            layerOpacity = 0
        }
        try? await Task.sleep(nanoseconds: 580_000_000)
        guard !Task.isCancelled else { return }
        onFinished()
    }
}

extension View {
    /// 2.3.4：状态栏恢复显示。保留旧函数名避免逐页改调用，
    /// 实际为显示状态栏（播放页单独沉浸隐藏不受影响）。
    func immersiveStatusBar() -> some View {
        statusBarHidden(false)
            .persistentSystemOverlays(.automatic)
    }
}

@main
struct AV115App: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store: LibraryStore

    init() {
        // 先做 2.0.0 登录重置，再创建 LibraryStore，
        // 保证它读不到旧版 115 Cookie、首次启动必进登录页。
        LoginReset200.performIfNeeded()
        _store = StateObject(wrappedValue: LibraryStore())
    }

    var body: some Scene {
        WindowGroup {
            // 不对 representable 做 ignoresSafeArea：外层
            // 扩到安全区外、内层 hosting controller 再按
            // 自己窗口安全区排版，两层坐标系叠加在
            // LiveContainer 宿主下会整体触摸偏移。各页面
            // 背景已各自 ignoresSafeArea 满幅，状态栏
            // 隐藏靠 hosting 子类+逐页修饰，不靠这里。
            ImmersiveRootView(store: store)
                // 全 App 沉浸：状态栏恒隐藏 + Home 指示条
                // 尽量隐藏（hosting 子类 + 逐页修饰多重保险）。
                .statusBarHidden(false)
                .persistentSystemOverlays(.automatic)
        }
    }
}
