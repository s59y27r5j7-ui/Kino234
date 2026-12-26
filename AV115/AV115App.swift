import SwiftUI
import UIKit

/// 方向：主界面竖屏+横屏都适配（iPhone 竖/横，iPad
/// 四向，与 Info.plist/project.yml 一致）；播放器呈现时
/// 由其容器 VC 的 supportedInterfaceOrientations 读取
/// orientationLock 做跟随/强制横屏，退出后主界面恢复
/// 自由旋转，不被播放器退出时写回的 .portrait 锁死。
final class AppDelegate: NSObject, UIApplicationDelegate {
    /// 播放器专用方向掩码（PlayerContainerViewController
    /// 读取）；主界面方向不看它，见下方 delegate 方法。
    static var orientationLock: UIInterfaceOrientationMask =
        .allButUpsideDown

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        // App 级掩码恒放行主界面全部方向：iPhone 竖+左右
        // 横（不含倒置），iPad 四向。播放器的方向限制由
        // 其容器 VC 自己的 supportedInterfaceOrientations
        // （= orientationLock）与系统取交集实现；这样播放
        // 退出时即使 orientationLock 被写回 .portrait，
        // 主界面也不会被锁死竖屏，用户仍可横握旋转。
        UIDevice.current.userInterfaceIdiom == .pad
            ? .all : .allButUpsideDown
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

// 根视图直接用标准 SwiftUI WindowGroup 承载（见
// AV115App.body），不再嵌套 UIViewControllerRepresentable
// + 内层 UIHostingController。此前双层 hosting 叠加：
// 外层 SwiftUI hosting 按安全区内缩 representable，
// 内层 hosting 再按自身安全区排版一遍，顶部多出一截
// 黑带且内容被状态栏裁切（横屏侧边安全区同理双算）。
// 独立签名 App（非 LiveContainer 宿主）无需那层包装。
// 状态栏：Info.plist UIViewControllerBasedStatusBar
// Appearance=true，标准 SwiftUI 根 hosting honours
// .statusBarHidden(false) 正常显示；播放页全屏模态
// 自己的 .statusBarHidden(true) + 容器 VC 仍可沉浸隐藏。

/// 根容器：主界面 + 冷启动开屏动画（Noir 紫→品红
/// 渐变底、图标+字标轻入场后淡出，露出主界面）。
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

/// 开屏动画：灵动岛展开铺满全屏。渐变块从灵动岛
/// 尺寸/位置/R角出发，弹簧展开到全屏（四角与屏幕
/// R角对齐），真实 App 图标模糊淡入变清晰，
/// 「Noir」字标随之出现，停留后整层淡出进首页。
/// 总时长约 1.1s，不太慢也不太快；不吃触摸、
/// 不挡主界面加载。iPad 无灵动岛，从顶部中央
/// 同尺寸展开。减弱动态效果时只淡入淡出。
struct SplashView: View {
    let onFinished: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    @State private var logoScale: CGFloat = 0.78
    @State private var logoBlur: CGFloat = 10
    @State private var contentOpacity: Double = 0
    @State private var layerOpacity: Double = 1

    var body: some View {
        GeometryReader { geo in
            let full = geo.size
            let isPad = UIDevice.current.userInterfaceIdiom == .pad
            // 灵动岛尺寸约 126x37、R角约 18；屏幕R角
            // iPhone 约 55、iPad 约 18，展开时插值对齐。
            let w = expanded ? full.width + 2 : 126
            let h = expanded ? full.height + 2 : 37
            let r: CGFloat = expanded ? (isPad ? 18 : 55) : 18
            ZStack {
                Color.black
                RoundedRectangle(cornerRadius: r, style: .continuous)
                    .fill(LinearGradient(
                        colors: [
                            Color(red: 0.416, green: 0, blue: 0.957),
                            Color(red: 1, green: 0.078, blue: 0.576)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing))
                    .frame(width: w, height: h)
                    .position(x: full.width / 2,
                              y: expanded ? full.height / 2 : 30)
                VStack(spacing: 18) {
                    logo
                        .scaleEffect(reduceMotion ? 1 : logoScale)
                        .blur(radius: reduceMotion ? 0 : logoBlur)
                    Text("Noir")
                        .font(.system(size: 34, weight: .bold,
                                      design: .rounded))
                        .foregroundStyle(.white)
                }
                .opacity(contentOpacity)
                .position(x: full.width / 2,
                          y: full.height / 2 - 30)
            }
        }
        .ignoresSafeArea()
        .opacity(layerOpacity)
        .allowsHitTesting(false)
        .environment(\.colorScheme, .dark)
        .statusBarHidden(false)
        .persistentSystemOverlays(.automatic)
        .task {
            await play()
        }
    }

    private var logo: some View {
        Image("SplashIcon")
            .resizable()
            .interpolation(.high)
            .frame(width: 104, height: 104)
            .clipShape(RoundedRectangle(cornerRadius: 23,
                                        style: .continuous))
    }

    private func play() async {
        if reduceMotion {
            expanded = true
            withAnimation(.easeOut(duration: 0.3)) {
                contentOpacity = 1
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                layerOpacity = 0
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            onFinished()
            return
        }
        // 先停在灵动岛尺寸，等系统打开动画过去，
        // 再弹簧展开铺满，图标模糊淡入变清晰。
        try? await Task.sleep(nanoseconds: 350_000_000)
        guard !Task.isCancelled else { return }
        withAnimation(.spring(response: 0.62,
                              dampingFraction: 0.88)) {
            expanded = true
        }
        try? await Task.sleep(nanoseconds: 260_000_000)
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.45)) {
            logoScale = 1
            logoBlur = 0
            contentOpacity = 1
        }
        try? await Task.sleep(nanoseconds: 520_000_000)
        guard !Task.isCancelled else { return }
        withAnimation(.easeInOut(duration: 0.38)) {
            layerOpacity = 0
        }
        try? await Task.sleep(nanoseconds: 380_000_000)
        guard !Task.isCancelled else { return }
        onFinished()
    }
}

extension View {
    /// 状态栏正常显示。保留旧函数名避免逐页改调用，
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
            // 标准 SwiftUI 根：单层 hosting，安全区只算
            // 一遍——内容在状态栏/刘海/Dynamic Island 之下，
            // 各页面背景自行 ignoresSafeArea 满幅（横屏
            // 侧边安全区同理，内容内缩、背景满幅）。
            // 状态栏正常显示；仅播放页沉浸隐藏。
            RootContainerView()
                .environmentObject(store)
                .statusBarHidden(false)
                .persistentSystemOverlays(.automatic)
        }
    }
}
