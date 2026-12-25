import SwiftUI
import CoreImage.CIFilterBuiltins

/// 115 登录方式（仅四种）：扫码（默认）/ 账号密码 / 短信验证码 / 网页。
/// 四种最终都保存同一份登录 Cookie 到钥匙串。密码、手机号、验证码
/// 只存在于本页 @State 内存，不持久化、不打印。
enum LoginMethod: String, CaseIterable, Identifiable {
    case qrCode
    case password
    case sms
    case web

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .qrCode: return "扫码"
        case .password: return "密码"
        case .sms: return "短信"
        case .web: return "网页"
        }
    }
}

struct LoginView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var method: LoginMethod = .qrCode
    @State private var showWebLogin = false
    @State private var showJavDBLogin = false
    @State private var javDBLoggedIn = false

    /// 2.0.0 首次启动清空了旧登录时提示重新登录（媒体库缓存保留）。
    @AppStorage(LoginReset200.noticePendingKey)
    private var resetNoticePending = false

    // 扫码状态。终端持久化，默认支付宝小程序；已保存的选择不擅自改，
    // 选了其它终端时在界面上一行提醒推荐项。
    @AppStorage(LoginAppType.storageKey)
    private var appTypeRaw = LoginAppType.alipaymini.rawValue
    @State private var qrImage: UIImage?
    @State private var qrStatus = "正在获取二维码…"
    @State private var qrRefreshTrigger = 0
    @State private var qrFailed = false
    @State private var isQRRefreshCoolingDown = false

    // 账号密码状态（仅内存）。
    @State private var account = ""
    @State private var password = ""
    @State private var isPasswordLoggingIn = false
    @State private var passwordError = ""
    @State private var passwordNeedsWeb = false
    @State private var isPasswordCoolingDown = false

    // 短信状态（仅内存）。
    @State private var phone = ""
    @State private var smsCode = ""
    @State private var isSendingSMS = false
    @State private var smsCountdown = 0
    @State private var isSMSLoggingIn = false
    @State private var smsStatus = ""
    @State private var smsNeedsWeb = false
    @State private var isSMSCoolingDown = false

    /// 横屏（高度紧凑）二维码 180；iPad regular 280；
    /// 手机竖屏 240。分屏窄窗按 compact 处理不溢出。
    private var qrSize: CGFloat {
        if verticalSizeClass == .compact { return 180 }
        return horizontalSizeClass == .regular ? 280 : 240
    }

    /// 表单限宽：iPad regular 520 居中卡片感，手机
    /// 横屏 560、竖屏 420；背景满幅同色无黑边。
    private var formMaxWidth: CGFloat {
        if verticalSizeClass == .compact { return 560 }
        return horizontalSizeClass == .regular ? 520 : 420
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                // 表单限宽居中（iPad 520）：不拉满整屏；
                // ScrollView + 系统安全区保证横屏小高度可滚动、
                // 刘海侧边不遮挡。旋转不改视图身份，@State 输入不丢。
                VStack(spacing: 18) {
                    Text("登录 115 网盘")
                        .font(.title2.bold())
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .liquidGlass(in: Capsule())
                        .chromeTextShadow()

                    if resetNoticePending {
                        resetNoticeBanner
                    }

                    GlassSegmentedControl(
                        options: LoginMethod.allCases.map {
                            (value: $0, title: $0.displayName)
                        },
                        selection: $method)

                    switch method {
                    case .qrCode:
                        qrSection
                    case .password:
                        passwordSection
                    case .sms:
                        smsSection
                    case .web:
                        webSection
                    }

                    Divider()
                    javDBRow
                }
                .frame(maxWidth: formMaxWidth)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .background(AppTheme.background.ignoresSafeArea())
            .navigationTitle("Noir")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    GlassCircleButton(systemImage: "xmark",
                                      size: 44, badgeCount: 0) {
                        dismiss()
                    }
                    .accessibilityLabel("关闭")
                }
            }
            // 登录成功自动关 sheet 回原页面（设置/网盘）；
            // 扫码轮询 .task 随 sheet 关闭自动取消。
            .onChange(of: store.isLoggedIn) { loggedIn in
                if loggedIn { dismiss() }
            }
            // 只在扫码页跑单条轮询；切方式/终端/刷新才重启，旋转不重启。
            .task(id: "\(method.rawValue)-\(qrRefreshTrigger)-\(appTypeRaw)") {
                guard method == .qrCode else { return }
                await runQRLogin()
            }
            .task {
                javDBLoggedIn = await JavDBAPIClient.shared.isLoggedIn
            }
            .sheet(isPresented: $showWebLogin) {
                WebLoginView()
                    .environmentObject(store)
                    .statusBarHidden(false)
                    .persistentSystemOverlays(.automatic)
            }
            .sheet(isPresented: $showJavDBLogin, onDismiss: {
                Task { javDBLoggedIn = await JavDBAPIClient.shared.isLoggedIn }
            }) {
                JavDBLoginView()
                    .statusBarHidden(false)
                    .persistentSystemOverlays(.automatic)
            }
        }
        .immersiveStatusBar()
        .liquidGlassTopEdge()
    }

    // MARK: - 通用小组件

    private var resetNoticeBanner: some View {
        HStack(spacing: 10) {
            Text("2.0.0 已清空旧登录，请重新登录一次；媒体库缓存保留。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            Button("知道了") { resetNoticePending = false }
                .buttonStyle(GlassCapsuleButtonStyle(
                    kind: .normal, compact: true))
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12)
            .fill(Color.secondary.opacity(0.12)))
    }

    private func tip(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
    }

    private func errorText(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.red)
            .multilineTextAlignment(.center)
    }

    /// 115 要求人工验证时的兜底按钮（不绕过验证码，去官方网页手动完成）。
    private var webFallbackButton: some View {
        Button("打开网页登录验证") { showWebLogin = true }
            .buttonStyle(GlassCapsuleButtonStyle(
                kind: .normal, compact: false))
    }

    /// 失败冷却：禁用按钮数秒，防连点重试触发风控。
    private func startCooldown(_ flag: Binding<Bool>, seconds: UInt64 = 8) {
        flag.wrappedValue = true
        Task {
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            flag.wrappedValue = false
        }
    }

    // MARK: - 扫码

    private var qrSection: some View {
        VStack(spacing: 14) {
            if let qrImage {
                Image(uiImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: qrSize, height: qrSize)
                    .background(Color.white)
                    .cornerRadius(12)
                    .shadow(radius: 4)
            } else {
                ProgressView()
                    .frame(width: qrSize, height: qrSize)
            }

            Text(qrStatus)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 12) {
                Text("终端")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Picker(selection: $appTypeRaw) {
                    ForEach(LoginAppType.allCases) { type in
                        Text(type.displayName).tag(type.rawValue)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(LoginAppType(rawValue: appTypeRaw)?
                                .displayName ?? "选择终端")
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .glassCapsuleLabel(kind: .normal, compact: true)
                }
                .pickerStyle(.menu)
                Spacer()
                Button(isQRRefreshCoolingDown ? "请稍候" : "刷新") {
                    qrRefreshTrigger += 1
                    startCooldown($isQRRefreshCoolingDown, seconds: 5)
                }
                .buttonStyle(GlassCapsuleButtonStyle(
                    kind: .normal, compact: true))
                .disabled(isQRRefreshCoolingDown)
            }

            if appTypeRaw != LoginAppType.alipaymini.rawValue {
                tip("当前终端可能被 115 下架，推荐改选「支付宝小程序（推荐）」。")
            } else {
                tip("用手机 115 官方 App「扫一扫」确认；二维码不要发给任何人。")
            }

            if qrFailed {
                HStack(spacing: 12) {
                    Button("改用密码登录") { method = .password }
                        .buttonStyle(GlassCapsuleButtonStyle(
                            kind: .primary, compact: false))
                    Button("改用网页登录") { method = .web }
                        .buttonStyle(GlassCapsuleButtonStyle(
                            kind: .normal, compact: false))
                }
            }
        }
    }

    /// 取 token → 显示二维码 → 3 秒一次轮询（最多约 3 分钟）→ 兑换一次。
    /// 任一步失败即停，不自动重试，由用户刷新/换终端/换方式。
    private func runQRLogin() async {
        let appType = LoginAppType(rawValue: appTypeRaw) ?? .alipaymini
        let client = Pan115Client(cookie: nil, appType: appType.rawValue)
        qrImage = nil
        qrFailed = false
        qrStatus = "正在获取二维码…"
        do {
            let token = try await client.fetchQRToken()
            // 优先用接口返回的二维码内容本地生成（扫码真正认的内容，
            // 且少一次请求）；没有才拉官方二维码图；再不行才拼 dg- 链接兜底。
            if let content = token.qrcode, !content.isEmpty,
               let image = Self.makeQRCode(from: content) {
                qrImage = image
            } else if let data = await client.fetchQRImageData(uid: token.uid),
                      let image = UIImage(data: data) {
                qrImage = image
            } else {
                qrImage = Self.makeQRCode(from: "https://115.com/scan/dg-\(token.uid)")
            }
            qrStatus = "请用 115 官方 App 扫一扫并确认（终端：\(appType.displayName)）"

            var consecutiveUnknown = 0
            for _ in 0..<60 {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 3_000_000_000)
                switch try await client.pollQRStatus(token: token) {
                case .waitingScan:
                    consecutiveUnknown = 0
                case .scannedWaitingConfirm:
                    consecutiveUnknown = 0
                    qrStatus = "已扫码，请在手机上确认登录"
                case .confirmed:
                    qrStatus = "登录成功，正在保存…"
                    // 兑换只发一次，失败不自动重试。
                    store.saveCookie(try await client.exchangeCookie(uid: token.uid))
                    return
                case .expired:
                    qrStatus = "二维码已失效，请刷新，或换一种登录方式"
                    qrFailed = true
                    return
                case .cancelled:
                    qrStatus = "已取消，请刷新二维码重试"
                    qrFailed = true
                    return
                case .unknown(let message):
                    consecutiveUnknown += 1
                    if message.contains("下架") {
                        qrStatus = "该终端已被 115 下架，请换「支付宝小程序（推荐）」"
                        qrFailed = true
                        return
                    }
                    qrStatus = "状态异常：\(message)"
                    if consecutiveUnknown >= 3 {
                        qrStatus = "扫码状态连续异常，已停止，请稍后再刷新或换方式"
                        qrFailed = true
                        return
                    }
                }
            }
            qrStatus = "二维码可能已过期，请刷新"
            qrFailed = true
        } catch is CancellationError {
            // 切方式/刷新触发，静默结束。
        } catch {
            let message = error.localizedDescription
            qrStatus = message.contains("下架")
                ? "该终端已被 115 下架，请换「支付宝小程序（推荐）」"
                : "扫码失败：\(message)"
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

    // MARK: - 账号密码（原生表单）

    private var passwordSection: some View {
        VStack(spacing: 14) {
            TextField("手机号 / 邮箱 / 115 账号", text: $account)
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .frame(minHeight: 50)
                .liquidGlass(in: RoundedRectangle(
                    cornerRadius: 16, style: .continuous))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .textContentType(.username)
                .submitLabel(.next)

            SecureField("密码", text: $password)
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .frame(minHeight: 50)
                .liquidGlass(in: RoundedRectangle(
                    cornerRadius: 16, style: .continuous))
                .textContentType(.password)
                .submitLabel(.go)
                .onSubmit { Task { await loginWithPassword() } }

            if !passwordError.isEmpty {
                errorText(passwordError)
            }
            if passwordNeedsWeb {
                webFallbackButton
            }

            Button {
                Task { await loginWithPassword() }
            } label: {
                if isPasswordLoggingIn {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text(isPasswordCoolingDown ? "登录（请稍候）" : "登录")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(GlassCapsuleButtonStyle(
                kind: .primary, compact: false))
            .disabled(account.trimmingCharacters(in: .whitespaces).isEmpty
                      || password.isEmpty
                      || isPasswordLoggingIn || isPasswordCoolingDown)

            tip("密码只发给 115 官方接口（哈希后），本机不保存。")
        }
    }

    private func loginWithPassword() async {
        guard !isPasswordLoggingIn, !isPasswordCoolingDown else { return }
        isPasswordLoggingIn = true
        passwordError = ""
        passwordNeedsWeb = false
        // 密码用完即清，不留在界面状态里。
        let submittedPassword = password
        password = ""
        do {
            let cookie = try await Pan115Client(cookie: nil)
                .loginWithPassword(account: account, password: submittedPassword)
            store.saveCookie(cookie)
        } catch Pan115Error.captchaRequired(let message) {
            passwordError = "115 要求人工验证（\(message)），请用网页登录完成验证。"
            passwordNeedsWeb = true
            startCooldown($isPasswordCoolingDown)
        } catch {
            passwordError = "\(error.localizedDescription)。请勿连续重试，稍后再试。"
            startCooldown($isPasswordCoolingDown)
        }
        isPasswordLoggingIn = false
    }

    // MARK: - 短信验证码

    private var smsSection: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                TextField("手机号", text: $phone)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .frame(minHeight: 50)
                    .liquidGlass(in: RoundedRectangle(
                        cornerRadius: 16, style: .continuous))
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                    .autocorrectionDisabled()
                Button(sendSMSButtonTitle) {
                    Task { await sendSMSCode() }
                }
                .buttonStyle(GlassCapsuleButtonStyle(
                    kind: .normal, compact: false))
                .disabled(isSendingSMS || smsCountdown > 0
                          || !Pan115Client.isPlausiblePhone(
                                Pan115Client.normalizedPhone(phone)))
            }

            TextField("短信验证码", text: $smsCode)
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .frame(minHeight: 50)
                .liquidGlass(in: RoundedRectangle(
                    cornerRadius: 16, style: .continuous))
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .autocorrectionDisabled()

            if !smsStatus.isEmpty {
                tip(smsStatus)
            }
            if smsNeedsWeb {
                webFallbackButton
            }

            Button {
                Task { await loginWithSMS() }
            } label: {
                if isSMSLoggingIn {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text(isSMSCoolingDown ? "登录（请稍候）" : "登录")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(GlassCapsuleButtonStyle(
                kind: .primary, compact: false))
            .disabled(smsCode.count < 4 || isSMSLoggingIn || isSMSCoolingDown
                      || !Pan115Client.isPlausiblePhone(
                            Pan115Client.normalizedPhone(phone)))

            tip("验证码 60 秒内只能发一次；若要求滑块验证，请改用网页登录。")
        }
    }

    private var sendSMSButtonTitle: String {
        if isSendingSMS { return "发送中…" }
        if smsCountdown > 0 { return "\(smsCountdown) 秒后重发" }
        return "发送验证码"
    }

    private func sendSMSCode() async {
        guard !isSendingSMS, smsCountdown == 0 else { return }
        isSendingSMS = true
        smsStatus = ""
        smsNeedsWeb = false
        do {
            try await Pan115Client(cookie: nil).sendSMSCode(phone: phone)
            smsStatus = "验证码已发送，请查收短信"
            startSMSCountdown()
        } catch Pan115Error.captchaRequired(let message) {
            smsStatus = "115 要求人工验证（\(message)），请用网页登录完成验证。"
            smsNeedsWeb = true
            startSMSCountdown()
        } catch {
            smsStatus = "\(error.localizedDescription)。请勿连续重试，稍后再试。"
            startSMSCountdown()
        }
        isSendingSMS = false
    }

    /// 发码后 60 秒倒计时（成功失败都计，防连发触发风控）。
    private func startSMSCountdown() {
        smsCountdown = 60
        Task {
            while smsCountdown > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if smsCountdown > 0 { smsCountdown -= 1 }
            }
        }
    }

    private func loginWithSMS() async {
        guard !isSMSLoggingIn, !isSMSCoolingDown else { return }
        isSMSLoggingIn = true
        smsStatus = ""
        smsNeedsWeb = false
        let submittedCode = smsCode
        smsCode = ""
        do {
            let cookie = try await Pan115Client(cookie: nil)
                .loginWithSMS(phone: phone, code: submittedCode)
            store.saveCookie(cookie)
        } catch Pan115Error.captchaRequired(let message) {
            smsStatus = "115 要求人工验证（\(message)），请用网页登录完成验证。"
            smsNeedsWeb = true
            startCooldown($isSMSCoolingDown)
        } catch {
            smsStatus = "\(error.localizedDescription)。请勿连续重试，稍后再试。"
            startCooldown($isSMSCoolingDown)
        }
        isSMSLoggingIn = false
    }

    // MARK: - 网页登录（官方页面）

    private var webSection: some View {
        VStack(spacing: 14) {
            Image(systemName: "safari")
                .font(.system(size: 48))
                .foregroundStyle(.tint)
            tip("在 115 官方页面登录，输入前核对域名是 115.com。")
            Button {
                showWebLogin = true
            } label: {
                Text("打开 115 官方登录页")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(GlassCapsuleButtonStyle(
                kind: .primary, compact: false))
        }
        .padding(.top, 8)
    }

    // MARK: - JavDB（底部紧凑一行）

    private var javDBRow: some View {
        HStack(spacing: 10) {
            Label("JavDB 账号（刮削用）", systemImage: "person.badge.key")
                .font(.subheadline)
            Text(javDBLoggedIn ? "已登录" : "未登录")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            Button(javDBLoggedIn ? "查看" : "登录") {
                showJavDBLogin = true
            }
            .buttonStyle(GlassCapsuleButtonStyle(
                kind: .normal, compact: true))
        }
    }
}
