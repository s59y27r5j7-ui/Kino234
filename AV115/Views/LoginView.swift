import SwiftUI
import CoreImage.CIFilterBuiltins

/// 115 登录方式。默认安全扫码：二维码由 115 官方扫码接口按所选
/// 官方终端生成，用 115 官方 App 扫码确认；扫码失败/终端被下架时，
/// 再用账号密码官方网页登录兜底，手动粘贴 Cookie 是最后兜底。
enum LoginMethod: String, CaseIterable, Identifiable {
    case qrCode
    case accountPassword
    case manualCookie

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .qrCode: return "安全扫码"
        case .accountPassword: return "网页账号"
        case .manualCookie: return "Cookie"
        }
    }
}

struct LoginView: View {
    @EnvironmentObject private var store: LibraryStore
    /// 2.0.0 默认安全扫码，不再默认账号密码网页登录。
    @State private var method: LoginMethod = .qrCode
    @State private var showWebLogin = false
    @State private var showJavDBLogin = false

    /// 2.0.0 首次启动清空了旧登录时提示重新登录（媒体库缓存保留）。
    @AppStorage(LoginReset200.noticePendingKey)
    private var resetNoticePending = false

    // 扫码登录状态
    @State private var qrImage: UIImage?
    @State private var statusText = "正在获取二维码…"
    @State private var refreshTrigger = 0
    /// 扫码失败/过期/终端下架后置位，显示账号密码与 Cookie 兜底入口。
    @State private var qrFailed = false
    /// 刷新二维码冷却：防短时间反复刷新触发 115 风控（见刷新按钮）。
    @State private var isRefreshCoolingDown = false
    /// 扫码登录终端，持久化到 UserDefaults；切换后自动重新生成二维码。
    /// 默认支付宝小程序（LoginAppType.saved 的默认值），2.0.0 首次启动
    /// 已把旧版所选终端重置回默认，避免一上来就撞已下架终端。
    @AppStorage(LoginAppType.storageKey)
    private var appTypeRaw = LoginAppType.alipaymini.rawValue

    // 手动 Cookie 状态
    @State private var manualCookie = ""
    @State private var manualStatusText = ""
    @State private var isVerifyingManual = false
    /// 手动验证失败后冷却，防反复提交触发风控。
    @State private var isManualCoolingDown = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Text("登录 115 网盘")
                        .font(.title2.bold())

                    if resetNoticePending {
                        resetNoticeBanner
                    }

                    Picker("登录方式", selection: $method) {
                        ForEach(LoginMethod.allCases) { method in
                            Text(method.displayName).tag(method)
                        }
                    }
                    .pickerStyle(.segmented)

                    switch method {
                    case .qrCode:
                        qrCodeSection
                    case .accountPassword:
                        accountPasswordSection
                    case .manualCookie:
                        manualCookieSection
                    }

                    Divider()

                    javDBSection

                    Spacer()
                }
                .padding()
            }
            .navigationTitle("Kino")
            // 只在扫码页时才跑二维码轮询；切换方式/终端/刷新都会重启。
            .task(id: "\(method.rawValue)-\(refreshTrigger)-\(appTypeRaw)") {
                guard method == .qrCode else { return }
                await runQRLogin()
            }
            .sheet(isPresented: $showWebLogin) {
                WebLoginView()
                    .environmentObject(store)
                    .statusBarHidden(false)
                    .persistentSystemOverlays(.automatic)
            }
            .sheet(isPresented: $showJavDBLogin) {
                JavDBLoginView()
                    .statusBarHidden(false)
                    .persistentSystemOverlays(.automatic)
            }
        }
        .immersiveStatusBar()
    }

    // MARK: - 2.0.0 登录重置提示

    private var resetNoticeBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("2.0.0 需重新登录", systemImage: "arrow.clockwise.circle.fill")
                .font(.subheadline.bold())
            Text("已清空旧版 115 与 JavDB 登录状态，请重新登录一次："
                 + "115 用下方安全扫码，JavDB 用页面下方入口。"
                 + "媒体库、封面与播放进度缓存没有清除，登录后照常显示。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("知道了") {
                resetNoticePending = false
            }
            .font(.footnote.bold())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.secondary.opacity(0.12))
        )
    }

    // MARK: - 安全扫码登录（默认，推荐）

    private var qrCodeSection: some View {
        VStack(spacing: 16) {
            Label("安全扫码登录（推荐）", systemImage: "qrcode.viewfinder")
                .font(.headline)

            if let qrImage {
                Image(uiImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 240, height: 240)
                    .background(Color.white)
                    .cornerRadius(12)
                    .shadow(radius: 4)
            } else {
                ProgressView()
                    .frame(width: 240, height: 240)
            }

            Text(statusText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button(isRefreshCoolingDown ? "刷新二维码（请稍候）" : "刷新二维码") {
                // 频率克制：手动刷新后冷却 5 秒，防短时间反复取码
                // 触发 115 风控；首次刷新不受影响。
                isRefreshCoolingDown = true
                refreshTrigger += 1
                Task {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    isRefreshCoolingDown = false
                }
            }
            .buttonStyle(.bordered)
            .disabled(isRefreshCoolingDown)

            HStack {
                Text("登录终端")
                Picker("登录终端", selection: $appTypeRaw) {
                    ForEach(LoginAppType.allCases) { type in
                        Text(type.displayName).tag(type.rawValue)
                    }
                }
                .pickerStyle(.menu)
            }
            .font(.subheadline)

            Text("二维码由 115 官方扫码接口按所选终端生成，请用手机上的 "
                 + "115 官方 App「扫一扫」并确认登录，App 不接触你的密码。"
                 + "扫码是为所选终端（默认支付宝小程序）新增一个独立登录会话，"
                 + "不会顶掉手机 115 官方 App 本身的登录，没有顶号风险。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Text("风险提示：不要把二维码发给任何人，也不要扫来路不明的二维码；"
                 + "只在自己手机的 115 官方 App 里确认。失败后不要短时间反复"
                 + "刷新、切换终端或重试登录，频繁重试可能触发 115 风控验证，"
                 + "先等一会儿再试。若提示“系统已下架”，换一个终端再试；"
                 + "仍不行再用下方兜底方式。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if qrFailed {
                fallbackButtons
            }
        }
    }

    /// 扫码失败/终端下架时的兜底入口：账号密码官方网页 + 手动 Cookie。
    private var fallbackButtons: some View {
        VStack(spacing: 10) {
            Text("扫码没成功？可以用兜底方式登录：")
                .font(.footnote)
                .foregroundStyle(.secondary)

            Button {
                method = .accountPassword
            } label: {
                Text("改用账号密码（115 官方网页）")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Button {
                method = .manualCookie
            } label: {
                Text("手动粘贴 Cookie")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - 账号密码登录（兜底）

    private var accountPasswordSection: some View {
        VStack(spacing: 16) {
            Image(systemName: "person.crop.circle.badge.checkmark")
                .font(.system(size: 56))
                .foregroundStyle(.tint)

            Text("兜底方式：仅在扫码失败或终端被 115 下架时使用。"
                 + "在 115 官方页面输入账号密码登录，登录成功后自动保存登录状态。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button {
                showWebLogin = true
            } label: {
                Text("打开 115 官方登录页")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            Button("返回安全扫码") {
                method = .qrCode
            }
            .buttonStyle(.bordered)

            Text("账号密码只在 115 官方页面（115.com）输入，输入前核对域名，"
                 + "App 不接触、不保存你的密码，只把登录 Cookie 保存到本机钥匙串。"
                 + "网页登录是网页端会话，可能影响其它网页端的登录状态，"
                 + "所以优先用安全扫码。密码输错或登录失败后不要连续反复重试，"
                 + "频繁重试可能触发 115 风控/锁定，先停一会儿确认账号密码再试。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 12)
    }

    // MARK: - 手动粘贴 Cookie（最后兜底）

    private var manualCookieSection: some View {
        VStack(spacing: 12) {
            Text("最后兜底：扫码与账号密码都用不了时，在浏览器登录 115 后复制 "
                 + "Cookie（需含 UID、SEID，CID/KID 有则带上）粘贴到这里。"
                 + "Cookie 只保存在本机钥匙串。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            TextField("UID=…; CID=…; SEID=…; KID=…", text: $manualCookie, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .lineLimit(3...6)

            if !manualStatusText.isEmpty {
                Text(manualStatusText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button {
                Task { await loginWithManualCookie() }
            } label: {
                if isVerifyingManual {
                    ProgressView()
                } else {
                    Text("验证并登录")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(manualCookie.isEmpty || isVerifyingManual || isManualCoolingDown)

            Button("返回安全扫码") {
                method = .qrCode
            }
            .buttonStyle(.bordered)
        }
    }

    private func loginWithManualCookie() async {
        isVerifyingManual = true
        manualStatusText = "正在验证 Cookie…"
        do {
            try await store.loginWithCookie(manualCookie)
            manualStatusText = "登录成功"
        } catch {
            manualStatusText = "验证失败：\(error.localizedDescription)"
                + "。请勿连续反复重试，先确认 Cookie 完整、等一会儿再试，"
                + "频繁重试可能触发 115 风控。"
            isManualCoolingDown = true
            Task {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                isManualCoolingDown = false
            }
        }
        isVerifyingManual = false
    }

    // MARK: - JavDB 账号（独立设备会话）

    private var javDBSection: some View {
        VStack(spacing: 10) {
            Label("JavDB 账号（刮削用）", systemImage: "person.badge.key")
                .font(.headline)

            Text("JavDB 在本 App 里是独立设备会话：用本 App 独立生成的设备标识"
                 + "登录、token 单独保存在钥匙串，与 JavDB 官方 App 的登录互不影响，"
                 + "不会把官方 App 顶下线。登录 115 后也可以在「设置 → JavDB 账号」里登录。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button {
                showJavDBLogin = true
            } label: {
                Text("登录 JavDB 账号")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - 扫码登录流程

    /// 扫码登录全流程：取 token → 显示二维码 → 轮询状态 → 兑换 Cookie。
    /// 任一步失败都置 qrFailed，露出账号密码/手动 Cookie 兜底入口。
    private func runQRLogin() async {
        let appType = LoginAppType(rawValue: appTypeRaw) ?? .alipaymini
        let client = Pan115Client(cookie: nil, appType: appType.rawValue)
        qrImage = nil
        qrFailed = false
        statusText = "正在获取二维码…"
        do {
            let token = try await client.fetchQRToken()
            // 优先所选终端的二维码图片接口，失败再本地生成兜底。
            if let imageData = await client.fetchQRImageData(uid: token.uid),
               let image = UIImage(data: imageData) {
                qrImage = image
            } else {
                qrImage = Self.makeQRCode(from: "https://115.com/scan/dg-\(token.uid)")
            }
            statusText = "请用手机 115 官方 App 扫一扫（当前终端：\(appType.displayName)），并确认登录"

            // 轮询约 3 分钟（3 秒一次，降频防风控）；失败即停、不自动重试，
            // 避免频繁请求触发 115 风控，由用户决定刷新/换终端/兜底。
            var consecutiveUnknown = 0
            for _ in 0..<60 {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 3_000_000_000)
                let status = try await client.pollQRStatus(token: token)
                switch status {
                case .waitingScan:
                    consecutiveUnknown = 0
                    continue
                case .scannedWaitingConfirm:
                    consecutiveUnknown = 0
                    statusText = "已扫码，请在手机 115 官方 App 上确认登录"
                case .confirmed:
                    statusText = "登录成功，正在保存…"
                    let cookie = try await client.exchangeCookie(uid: token.uid)
                    store.saveCookie(cookie)
                    return
                case .expired:
                    statusText = "二维码已过期，请点「刷新二维码」，或用下方兜底方式"
                    qrFailed = true
                    return
                case .cancelled:
                    statusText = "已取消登录，请点「刷新二维码」重试，或用下方兜底方式"
                    qrFailed = true
                    return
                case .unknown(let message):
                    consecutiveUnknown += 1
                    statusText = "状态未知：\(message)"
                    // 终端被下架时继续轮询没有意义，直接露出兜底入口，
                    // 并提示换终端（切换终端会自动重新生成二维码）。
                    if message.contains("下架") {
                        statusText = "该终端已被 115 下架（\(message)），请换一个终端，"
                            + "或用下方兜底方式登录"
                        qrFailed = true
                        return
                    }
                    // 状态连续异常就停轮询，不无限重试刷接口。
                    if consecutiveUnknown >= 5 {
                        statusText = "扫码状态连续异常（\(message)），已停止重试，"
                            + "请等一会儿再刷新，或用下方兜底方式登录"
                        qrFailed = true
                        return
                    }
                }
            }
            statusText = "二维码可能已过期，请点「刷新二维码」，或用下方兜底方式"
            qrFailed = true
        } catch is CancellationError {
            // 视图消失或刷新触发，静默结束。
        } catch {
            let message = error.localizedDescription
            if message.contains("下架") {
                statusText = "该终端已被 115 下架（\(message)），请换一个终端，"
                    + "或用下方兜底方式登录"
            } else {
                statusText = "扫码登录失败：\(message)\n可以点刷新、换终端，"
                    + "或用下方兜底方式登录"
            }
            qrFailed = true
        }
    }

    private static func makeQRCode(from string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
