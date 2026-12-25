import SwiftUI
import WebKit

/// 网页登录：在 115 官方页面登录，成功后从 WKWebView 的 Cookie
/// 仓库提取登录 Cookie 保存到钥匙串。也是原生密码/短信登录被
/// 115 要求滑块等人工验证时的手动验证入口（绝不绕过验证码）。
/// 频率克制：自动验证有次数与间隔上限、失败不自动重试，防风控。
struct WebLoginView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    @State private var statusText = "请在下方 115 官方页面（115.com）登录，成功后点右上角「登录完成」。"
    @State private var isVerifying = false
    /// 已自动尝试过的 Cookie，避免每次页面跳转完成都重复验证同一份失效 Cookie。
    @State private var lastAttemptedCookie: String?
    /// 递增后让 WebView 重新加载登录页（切换账号清 Cookie 后用）。
    @State private var reloadID = 0
    /// 2.0.0 旧网页 Cookie 清理完成前不加载页面，防止旧登录状态
    /// 被自动提取、绕过「全部重新登录」。
    @State private var isWebReady = false
    /// 自动验证节流：最多自动验证 3 次、两次间隔至少 10 秒，
    /// 失败不自动重试（用户可手动点「登录完成」）。
    @State private var autoAttemptCount = 0
    @State private var lastAttemptDate: Date?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    if isVerifying {
                        ProgressView()
                    }
                    Text(statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .liquidGlass(in: Capsule())
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                if isWebReady {
                    Pan115WebView(
                        reloadID: reloadID,
                        onNavigationFinished: {
                            // 页面加载完成自动检测一次 Cookie（限次限间隔，
                            // 见 attemptLogin），用户也可手动点「登录完成」。
                            Task { await attemptLogin(auto: true) }
                        },
                        onNavigationFailed: { message in
                            statusText = "页面加载失败：\(message)，请检查网络后重试"
                        }
                    )
                } else {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在清理旧版网页登录状态…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .task {
                await purgeOldWebCookiesIfNeeded()
                isWebReady = true
            }
            .navigationTitle("115 网页登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    GlassCircleButton(systemImage: "xmark",
                                      size: 44, badgeCount: 0) {
                        dismiss()
                    }
                    .accessibilityLabel("取消")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("登录完成") {
                        Task { await attemptLogin(auto: false) }
                    }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .primary, compact: true))
                    .disabled(isVerifying)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("切换账号（清除网页登录状态）") {
                        Task { await clearWebCookiesAndReload() }
                    }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .normal, compact: true))
                    .disabled(isVerifying)
                }
            }
        }
        .immersiveStatusBar()
        .liquidGlassTopEdge()
    }

    // MARK: - Cookie 提取与验证

    /// 从 WKWebView 的 Cookie 仓库提取 115 登录 Cookie 并验证保存。
    /// - Parameter auto: true 为页面加载完成后的自动检测（没检测到就静默等待）；
    ///   false 为用户手动点「登录完成」（没检测到要明确提示）。
    private func attemptLogin(auto: Bool) async {
        guard !isVerifying else { return }
        // 频率克制：自动验证限次限间隔，防页面频繁跳转时反复
        // 请求验证接口触发风控；手动点「登录完成」不受次数限制，
        // 但同样受 isVerifying 与下方间隔保护（间隔只卡自动）。
        if auto {
            guard autoAttemptCount < 3 else { return }
            if let lastAttemptDate,
               Date().timeIntervalSince(lastAttemptDate) < 10 {
                return
            }
        }
        guard let cookie = await Self.extractCookieString() else {
            if !auto {
                statusText = "还没检测到登录信息，请先在页面里完成登录，再点「登录完成」"
            }
            return
        }
        // 自动检测时同一份 Cookie 只试一次，防止失效 Cookie 反复报错刷屏；
        // 手动点击不受此限制，方便用户登录后重试。
        if auto, cookie == lastAttemptedCookie { return }
        lastAttemptedCookie = cookie

        if auto { autoAttemptCount += 1 }
        lastAttemptDate = Date()
        isVerifying = true
        statusText = "检测到登录信息，正在验证…"
        do {
            try await store.loginWithCookie(cookie)
            statusText = "登录成功"
            dismiss()
        } catch {
            statusText = "验证失败：\(error.localizedDescription)，请确认已登录成功，稍后再点「登录完成」。"
        }
        isVerifying = false
    }

    /// 提取 .115.com 域下的 UID/CID/SEID/KID，拼成 Cookie 字符串。
    /// 至少需要 UID 和 SEID 才算登录成功，CID/KID 有则带上。
    private static func extractCookieString() async -> String? {
        let cookies = await allWebCookies()
        let wanted = ["UID", "CID", "SEID", "KID"]
        var best: [String: HTTPCookie] = [:]
        for cookie in cookies {
            guard wanted.contains(cookie.name),
                  !cookie.value.isEmpty,
                  cookie.domain == "115.com" || cookie.domain.hasSuffix(".115.com") else {
                continue
            }
            // 同名 Cookie 可能有多个（不同子域），优先 .115.com 主域的。
            if let existing = best[cookie.name],
               domainScore(existing.domain) >= domainScore(cookie.domain) {
                continue
            }
            best[cookie.name] = cookie
        }
        guard best["UID"] != nil, best["SEID"] != nil else { return nil }
        return wanted.compactMap { name in
            best[name].map { "\(name)=\($0.value)" }
        }.joined(separator: "; ")
    }

    private static func domainScore(_ domain: String) -> Int {
        if domain == ".115.com" { return 2 }
        if domain == "115.com" { return 1 }
        return 0
    }

    private static func allWebCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    /// 2.0.0 首次打开本页时，先清掉旧版留在 WKWebView 里的 115
    /// 网页 Cookie 再加载页面，确保账号密码也要重新登录；
    /// 只清登录 Cookie，不动媒体库/封面等本地缓存。
    private func purgeOldWebCookiesIfNeeded() async {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: LoginReset200.webCookiePurgePendingKey) else {
            return
        }
        await Self.clear115WebCookies()
        defaults.set(false, forKey: LoginReset200.webCookiePurgePendingKey)
    }

    /// 清除 WKWebView 里 115 的 Cookie 并重新加载登录页，用于切换账号。
    private func clearWebCookiesAndReload() async {
        await Self.clear115WebCookies()
        lastAttemptedCookie = nil
        autoAttemptCount = 0
        lastAttemptDate = nil
        statusText = "已清除网页登录状态，请重新登录"
        reloadID += 1
    }

    private static func clear115WebCookies() async {
        let cookieStore = WKWebsiteDataStore.default().httpCookieStore
        for cookie in await allWebCookies()
        where cookie.domain == "115.com" || cookie.domain.hasSuffix(".115.com") {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                cookieStore.delete(cookie) {
                    continuation.resume()
                }
            }
        }
    }
}

/// WKWebView 的 SwiftUI 封装，加载 115 官方首页登录。
private struct Pan115WebView: UIViewRepresentable {
    var reloadID: Int
    var onNavigationFinished: () -> Void
    var onNavigationFailed: (String) -> Void

    /// 115 官方入口。passport.115.com 主要是找回账号等子页面，
    /// 首页 https://115.com/ 未登录时会展示登录入口（账号密码/扫码等），
    /// 登录成功后跳转到网盘主页并写入 .115.com 域 Cookie，最适合提取。
    private static let loginURL = URL(string: "https://115.com/")!

    func makeCoordinator() -> Coordinator {
        Coordinator(reloadID: reloadID)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // 用默认（持久化）数据仓库，登录 Cookie 才能被 httpCookieStore 读到；
        // 不要用 nonPersistent，否则提取不到。
        configuration.websiteDataStore = .default()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        // 桌面版 UA：移动版页面容易引导下载 App 或只给短信/扫码登录，
        // 桌面版能直接看到账号密码登录框。
        webView.customUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) " +
            "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.onNavigationFinished = onNavigationFinished
        context.coordinator.onNavigationFailed = onNavigationFailed
        webView.load(URLRequest(url: Self.loginURL))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onNavigationFinished = onNavigationFinished
        context.coordinator.onNavigationFailed = onNavigationFailed
        if context.coordinator.lastReloadID != reloadID {
            context.coordinator.lastReloadID = reloadID
            webView.load(URLRequest(url: Self.loginURL))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var onNavigationFinished: (() -> Void)?
        var onNavigationFailed: ((String) -> Void)?
        var lastReloadID: Int

        init(reloadID: Int) {
            self.lastReloadID = reloadID
            super.init()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onNavigationFinished?()
        }

        func webView(_ webView: WKWebView,
                     didFail navigation: WKNavigation!,
                     withError error: Error) {
            reportFailure(error)
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            reportFailure(error)
        }

        private func reportFailure(_ error: Error) {
            // 主动取消的加载（如快速跳转）不算失败，不打扰用户。
            if let urlError = error as? URLError, urlError.code == .cancelled {
                return
            }
            onNavigationFailed?(error.localizedDescription)
        }
    }
}
