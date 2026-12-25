import SwiftUI
import UIKit

/// JavDB 账号登录页：用户名/邮箱 + 密码 + 图形验证码。
///
/// 独立设备会话：JavDBAPIClient 用本 App 独立生成的设备标识
/// （javdbDeviceUUID 等）登记设备、单独保存 token，与 JavDB 官方
/// App 的登录是两个分开的会话，在这里登录不会顶掉官方 App。
/// 密码只用于本次登录请求、不落盘；登录成功后 token 存 Keychain，
/// 刮削 API 请求自动带 Bearer token。验证码一次性消费，失败需刷新；
/// 失败后不要连续反复重试，以免触发风控。
struct JavDBLoginView: View {
    @Environment(\.dismiss) private var dismiss
    var onLoggedIn: () -> Void = {}

    @State private var username = ""
    @State private var password = ""
    @State private var captchaText = ""
    @State private var captchaKey = ""
    @State private var captchaImage: UIImage?
    @State private var isLoadingCaptcha = false
    @State private var isLoggingIn = false
    @State private var errorMessage: String?
    /// 2.0.0 首次启动清空了旧 JavDB 登录时提示重新登录。
    @AppStorage(LoginReset200.noticePendingKey)
    private var resetNoticePending = false

    var body: some View {
        NavigationStack {
            Form {
                if resetNoticePending {
                    Section {
                        Text("2.0.0 已清空旧版 JavDB 登录，请重新登录一次。"
                             + "媒体库与封面缓存没有清除，不受影响。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("独立设备会话") {
                    Text("本 App 用独立生成的设备标识登录 JavDB，token 单独保存在"
                         + "本机钥匙串，是与 JavDB 官方 App 分开的独立设备会话，"
                         + "在这里登录不会把官方 App 顶下线。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("JavDB 账号") {
                    TextField("用户名 / 邮箱", text: $username)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(minHeight: 48)
                        .liquidGlass(in: RoundedRectangle(
                            cornerRadius: 14, style: .continuous))
                        .textContentType(.username)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("密码", text: $password)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(minHeight: 48)
                        .liquidGlass(in: RoundedRectangle(
                            cornerRadius: 14, style: .continuous))
                        .textContentType(.password)
                }
                Section("验证码") {
                    HStack(spacing: 12) {
                        TextField("输入验证码", text: $captchaText)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .frame(minHeight: 48)
                            .liquidGlass(in: RoundedRectangle(
                                cornerRadius: 14, style: .continuous))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.characters)
                        Button {
                            Task { await loadCaptcha() }
                        } label: {
                            if isLoadingCaptcha {
                                ProgressView()
                                    .frame(width: 110, height: 44)
                            } else if let captchaImage {
                                Image(uiImage: captchaImage)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 110, height: 44)
                                    .background(Color.white)
                                    .cornerRadius(6)
                            } else {
                                Text("获取验证码")
                                    .frame(width: 110, height: 44)
                            }
                        }
                        .buttonStyle(PressScaleButtonStyle())
                        .disabled(isLoadingCaptcha || isLoggingIn)
                    }
                    Text("点验证码图片可刷新。验证码只能用一次，登录失败后会自动换一张。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    Button {
                        Task { await login() }
                    } label: {
                        HStack {
                            Spacer()
                            if isLoggingIn {
                                ProgressView()
                            } else {
                                Text("登录")
                            }
                            Spacer()
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .primary, compact: false))
                    .listRowBackground(Color.clear)
                    .disabled(isLoggingIn || isLoadingCaptcha
                              || username.trimmingCharacters(in: .whitespaces).isEmpty
                              || password.isEmpty
                              || captchaText.trimmingCharacters(in: .whitespaces).isEmpty
                              || captchaKey.isEmpty)
                }
                Section {
                    Text("密码只用于本次登录、不保存在手机上；登录状态（token）存放在系统钥匙串。登录失败后不要连续反复重试，以免触发风控，先确认账号密码与验证码、等一会儿再试。没有 JavDB 账号的话，先去 JavDB 官网/App 注册再回来登录。刮削需要开 VPN。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("登录 JavDB")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    GlassCircleButton(systemImage: "xmark",
                                      size: 44, badgeCount: 0) {
                        dismiss()
                    }
                    .accessibilityLabel("取消")
                }
            }
            .task { await loadCaptcha() }
        }
        .immersiveStatusBar()
        .frostedTopGradient(height: 44)
    }

    private func loadCaptcha() async {
        guard !isLoadingCaptcha else { return }
        isLoadingCaptcha = true
        captchaText = ""
        do {
            let captcha = try await JavDBAPIClient.shared.fetchLoginCaptcha()
            captchaKey = captcha.key
            captchaImage = UIImage(data: captcha.imageData)
            if captchaImage == nil {
                errorMessage = "验证码图片显示失败，点图片位置重试"
            }
        } catch {
            captchaKey = ""
            captchaImage = nil
            errorMessage = "获取验证码失败：\(error.localizedDescription)（确认 VPN 已开）"
        }
        isLoadingCaptcha = false
    }

    private func login() async {
        guard !isLoggingIn else { return }
        isLoggingIn = true
        errorMessage = nil
        do {
            try await JavDBAPIClient.shared.login(
                username: username.trimmingCharacters(in: .whitespaces),
                password: password,
                captchaKey: captchaKey,
                captcha: captchaText.trimmingCharacters(in: .whitespaces)
            )
            password = ""
            captchaText = ""
            isLoggingIn = false
            onLoggedIn()
            dismiss()
        } catch {
            // 验证码已消费，失败后自动刷新一张。
            errorMessage = "登录失败：\(error.localizedDescription)"
            isLoggingIn = false
            await loadCaptcha()
        }
    }
}
