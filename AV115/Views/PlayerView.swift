import SwiftUI
import Combine
import UIKit
import AVFoundation
import UniformTypeIdentifiers
import VLCKit

/// 一次播放请求：番号 + 要播的文件。
/// `initialPosition` 为可选起播秒数（继续观看可直接指定）；
/// 不传时按 LibraryStore 里保存的进度续播。旧调用点
/// `PlaybackRequest(code:file:)` 保持兼容。
struct PlaybackRequest: Identifiable {
    let code: String
    let file: VideoFile
    var initialPosition: Double? = nil
    var id: String { "\(code)-\(file.id)" }
}

/// 全屏播放器（全新简洁版）。
///
/// 呈现链（状态栏隐藏的最简可靠链）：`playerCover` 用 UIKit
/// 全屏模态呈现 `PlayerContainerViewController`——
/// modalPresentationStyle=.fullScreen、
/// modalPresentationCapturesStatusBarAppearance=true、
/// 容器 prefersStatusBarHidden=true 且
/// childForStatusBarHidden/Style=nil（不委托 SwiftUI hosting），
/// 决定权只在容器一处。全 App 状态栏恒隐藏（应用级
/// UIStatusBarHidden + 根视图 .statusBarHidden(true)），
/// 播放页内外都不显示时间/信号/WiFi/电池。
///
/// 方向：无横竖屏切换按键。播放期间方向只跟随手机/
/// 设置「跟随手机方向」：开则系统原生旋转跟随手机横竖，
/// 关则起播锁定横屏。不做手动旋转，避免乱转。
///
/// 引擎：原画 mp4/mov/m4v 走 AVPlayer（编码不支持自动切
/// VLC），其余格式（含 MKV/ISO）走 VLC 全格式内核；115
/// 转码清晰度为 HLS，走 AVPlayer。外挂字幕解析后自绘覆盖，
/// 双引擎通用；内嵌音轨/字幕走引擎原生选择。
/// 播放器恒黑底深色，控件用 Liquid Glass（iOS 26/27 系统
/// glassEffect，低版本材质兜底，见 GlassStyle）。
struct PlayerView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let request: PlaybackRequest
    /// UIKit 容器呈现时的关闭回调（nil 时用 SwiftUI dismiss）。
    var onClose: (() -> Void)?

    /// 设置「跟随手机方向」（与设置页同一键，默认开）。
    static var followDeviceOrientation: Bool {
        UserDefaults.standard.object(
            forKey: "followDeviceOrientationV2") as? Bool ?? true
    }

    /// 当前设备方向是否横握；平放等方向不明返回 nil。
    static func deviceLandscape() -> Bool? {
        switch UIDevice.current.orientation {
        case .landscapeLeft, .landscapeRight: return true
        case .portrait, .portraitUpsideDown: return false
        default: return nil
        }
    }

    @StateObject private var engine = PlayerEngine()
    @State private var currentRequest: PlaybackRequest
    @State private var controlsVisible = true
    @State private var locked = false
    @State private var fillScreen = false
    @State private var panel: Panel?
    @State private var showSubtitleSettings = false
    @State private var isClosing = false
    /// 字幕大小档位（0 极小…4 极大，默认 2）与位置
    /// （0 置底…1 置顶，0.5 为默认贴近底部），持久化保存。
    @AppStorage("subtitleSizeIndex") private var subtitleSizeIndex = 2
    @AppStorage("subtitlePositionValue")
    private var subtitlePositionValue = 0.5
    @State private var showSubtitleImporter = false
    @State private var scrubFraction: Double?
    @State private var scrubClearTask: Task<Void, Never>?
    @State private var indicator: Indicator?
    @State private var hideTask: Task<Void, Never>?
    @State private var indicatorTask: Task<Void, Never>?
    @State private var lastOutputVolume: Float?
    @State private var dragMode: DragMode = .none
    @State private var dragStartValue: Double = 0

    enum Panel: Equatable {
        case rate, quality, audio, subtitle, playlist
        var title: String {
            switch self {
            case .rate: return "倍速"
            case .quality: return "清晰度"
            case .audio: return "音轨"
            case .subtitle: return "字幕"
            case .playlist: return "选集"
            }
        }
    }

    struct Indicator: Equatable {
        var icon: String
        var text: String
        var fraction: Double?
    }

    enum DragMode { case none, ignored, seek, brightness, volume }

    init(request: PlaybackRequest, onClose: (() -> Void)? = nil) {
        self.request = request
        self.onClose = onClose
        _currentRequest = State(initialValue: request)
    }

    private func close() {
        guard !isClosing else { return }
        isClosing = true
        hideTask?.cancel()
        indicatorTask?.cancel()
        scrubClearTask?.cancel()
        // 先立刻 dismiss 回上一页，播放器停止/释放/进度保存
        // 延后到退出动画之后异步清理，不阻塞退出响应。
        // 强引用 engine/store 保证视图释放后清理仍执行。
        let engine = engine
        let store = store
        if let onClose { onClose() } else { dismiss() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            engine.stop(store: store)
        }
    }

    /// 只读取当前前台 Scene 的 Key Window 安全区，避免多 Scene /
    /// 多窗口环境下误取到其他窗口的 Insets。横屏时左右安全区
    /// 由系统按当前设备方向与传感器区域提供，不写死 iPhone 尺寸。
    private var windowSafeInsets: EdgeInsets {
        let activeScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
        let window = activeScene?.windows.first(where: { $0.isKeyWindow })
        let insets = window?.safeAreaInsets ?? .zero
        return EdgeInsets(
            top: insets.top,
            leading: insets.left,
            bottom: insets.bottom,
            trailing: insets.right
        )
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let landscape = size.width > size.height
            let safe = windowSafeInsets
            ZStack {
                Color.black
                videoLayer(size: size)
                gestureLayer(size: size, safe: safe)

                if engine.isLoading {
                    loadingOverlay
                } else if let error = engine.errorMessage {
                    errorOverlay(error)
                }

                subtitleOverlay(size: size, landscape: landscape, safe: safe)

                if locked {
                    unlockButton(safe: safe)
                } else if controlsVisible {
                    controlsOverlay(size: size, landscape: landscape, safe: safe)
                }

                if let indicator = indicator {
                    indicatorOverlay(indicator)
                }

                if let panel = panel {
                    panelOverlay(panel, size: size, safe: safe)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .animation(.easeInOut(duration: 0.25), value: panel)
            .animation(.easeInOut(duration: 0.2), value: controlsVisible)
        }
        .ignoresSafeArea()
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .onReceive(AVAudioSession.sharedInstance()
            .publisher(for: \.outputVolume)) { volume in
            defer { lastOutputVolume = volume }
            guard let last = lastOutputVolume,
                  abs(volume - last) > 0.001, dragMode != .volume
            else { return }
            showIndicator(icon: volume <= 0.01
                            ? "speaker.slash.fill" : "speaker.wave.2.fill",
                          text: "音量 \(Int(volume * 100))%",
                          fraction: Double(volume))
        }
        .task {
            await engine.play(request: currentRequest, store: store)
            scheduleAutoHide()
        }
        .onDisappear {
            hideTask?.cancel()
            indicatorTask?.cancel()
            scrubClearTask?.cancel()
            // 主动退出时 stop 已在 close() 里延后异步执行，
            // 这里不再同步 stop 阻塞退出动画；非主动消失
            // （系统回收等）仍立即清理。
            if !isClosing {
                engine.stop(store: store)
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                engine.pauseAndSave(store: store)
            }
        }
        .onChange(of: engine.position) { position in
            // seek 落地（引擎位置追上拖动目标）后释放预览，
            // 进度条无缝接回真实位置。
            if let fraction = scrubFraction, engine.duration > 0,
               abs(position - fraction * engine.duration) <= 2 {
                scrubFraction = nil
                scrubClearTask?.cancel()
            }
        }
        .fileImporter(isPresented: $showSubtitleImporter,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                engine.importSubtitle(from: url)
            }
        }
    }

    // MARK: - 画面 / 字幕 / 提示层

    @ViewBuilder
    private func videoLayer(size: CGSize) -> some View {
        Group {
            if engine.usesVLC {
                VLCVideoView(mediaPlayer: engine.vlcPlayer,
                             fillScreen: fillScreen,
                             videoAspect: vlcVideoAspect)
            } else if let player = engine.avPlayer {
                AVPlayerLayerView(player: player, fillScreen: fillScreen)
            } else {
                Color.black
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private var vlcVideoAspect: CGFloat {
        let videoSize = engine.vlcPlayer.videoSize
        guard videoSize.width > 0, videoSize.height > 0 else { return 0 }
        return videoSize.width / videoSize.height
    }

    @ViewBuilder
    private func subtitleOverlay(size: CGSize, landscape: Bool,
                                 safe: EdgeInsets) -> some View {
        if let raw = engine.currentSubtitleText {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let sideMargin = max(safe.leading, safe.trailing) + 24
                // 默认贴近底部（距底约 8% 屏高，图 3 效果）；
                // 位置滑杆 0.5=默认，往左更贴底、往右上移。
                let bottomPadding = safe.bottom
                    + size.height * subtitleBottomFraction
                VStack {
                    Spacer()
                    // 沉浸显示：不要黑框底，直接描边白字压在
                    // 画面上（多向阴影拼描边，亮画面也看得清）。
                    Text(text)
                        .font(.system(size: subtitleFontSize(landscape: landscape),
                                      weight: .semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: max(size.width - sideMargin * 2, 200))
                        .shadow(color: .black.opacity(0.95), radius: 1, x: 1, y: 1)
                        .shadow(color: .black.opacity(0.95), radius: 1, x: -1, y: 1)
                        .shadow(color: .black.opacity(0.95), radius: 1, x: 1, y: -1)
                        .shadow(color: .black.opacity(0.95), radius: 1, x: -1, y: -1)
                        .shadow(color: .black.opacity(0.6), radius: 4, y: 2)
                        .padding(.horizontal, sideMargin)
                        .padding(.bottom, bottomPadding)
                }
                .frame(width: size.width, height: size.height)
                .allowsHitTesting(false)
            }
        }
    }


    /// 外挂字幕字号：默认横屏 27 / 竖屏 21（比旧版 22/18 大）。
    private func subtitleFontSize(landscape: Bool) -> CGFloat {
        let sizes: [CGFloat] = landscape
            ? [18, 22, 27, 32, 38] : [15, 18, 21, 25, 30]
        return sizes[min(max(subtitleSizeIndex, 0), sizes.count - 1)]
    }

    /// 字幕距底比例：滑杆 0→2%、0.5（默认）→8%、1→82%。
    private var subtitleBottomFraction: CGFloat {
        let value = min(max(subtitlePositionValue, 0), 1)
        if value <= 0.5 {
            return CGFloat(0.02 + value / 0.5 * 0.06)
        }
        return CGFloat(0.08 + (value - 0.5) / 0.5 * 0.74)
    }

    private var subtitlePositionLabel: String {
        abs(subtitlePositionValue - 0.5) < 0.01
            ? "默认" : "\(Int((subtitlePositionValue * 100).rounded()))%"
    }

    private func resetSubtitleSettings() {
        subtitleSizeIndex = 2
        subtitlePositionValue = 0.5
        engine.resetSubtitleOffset()
    }

    private var loadingOverlay: some View {
        VStack(spacing: 10) {
            ProgressView().tint(.white)
            Text(engine.statusText)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.9))
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .playerLiquidGlass(in: RoundedRectangle(cornerRadius: 28))
        .allowsHitTesting(false)
    }

    private func errorOverlay(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.yellow)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("重试") {
                    Task {
                        await engine.play(request: currentRequest, store: store)
                        scheduleAutoHide()
                    }
                }
                .buttonStyle(LiquidGlassButtonStyle(prominent: true))
                Button("关闭") { close() }
                    .buttonStyle(LiquidGlassButtonStyle())
            }
        }
        .padding(24)
        .playerLiquidGlass(in: RoundedRectangle(cornerRadius: 28))
        .padding(.horizontal, 24)
    }

    private func indicatorOverlay(_ indicator: Indicator) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: indicator.icon)
                    .font(.system(size: 16, weight: .semibold))
                Text(indicator.text)
                    .font(.subheadline.weight(.medium).monospacedDigit())
            }
            if let fraction = indicator.fraction {
                Capsule()
                    .fill(.white.opacity(0.3))
                    .frame(width: 110, height: 4)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(.white)
                            .frame(width: 110 * min(max(fraction, 0), 1),
                                   height: 4)
                    }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .playerLiquidGlass(in: Capsule())
        .allowsHitTesting(false)
    }

    private func showIndicator(icon: String, text: String,
                               fraction: Double? = nil) {
        let newIndicator = Indicator(icon: icon, text: text,
                                     fraction: fraction)
        // 拖动 seek/亮度/音量时 onChanged 高频触发：内容相同
        // 直接返回；仅文本变化时只更新显示、不重启隐藏计时
        // 任务，避免每帧取消/新建 Task 拖慢手势。
        if indicator == newIndicator { return }
        indicator = newIndicator
        // 拖动中只更新显示、不重启隐藏计时（松手时再排隐藏）。
        if dragMode != .none {
            indicatorTask?.cancel()
            indicatorTask = nil
            return
        }
        scheduleIndicatorHide()
    }

    private func scheduleIndicatorHide() {
        indicatorTask?.cancel()
        indicatorTask = Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            if !Task.isCancelled { indicator = nil }
        }
    }

    // MARK: - 控制层（全部收在安全区内，不出界）

    private func controlsOverlay(size: CGSize, landscape: Bool,
                                 safe: EdgeInsets) -> some View {
        ZStack {
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.55), .clear],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 110)
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.6)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 150)
            }
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                topBar(landscape: landscape)
                Spacer()
                centerControls(landscape: landscape)
                Spacer()
                bottomBar(landscape: landscape)
            }
            .padding(.leading, safe.leading + 14)
            .padding(.trailing, safe.trailing + 14)
            .padding(.top, safe.top + 10)
            .padding(.bottom, safe.bottom + 10)
        }
        .frame(width: size.width, height: size.height)
    }

    private func topBar(landscape: Bool) -> some View {
        HStack(spacing: 10) {
            circleButton(icon: "xmark", size: 52) { close() }
            VStack(alignment: .leading, spacing: 1) {
                Text(engine.titleText(for: currentRequest, store: store))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(currentRequest.file.name)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            Spacer(minLength: 4)
            if landscape {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down.circle")
                        .font(.caption)
                    Text(engine.networkSpeedText)
                        .font(.caption.monospacedDigit())
                }
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .playerLiquidGlass(in: Capsule())
            }
            circleButton(icon: "lock.open", size: 52) {
                locked = true
                panel = nil
                hideTask?.cancel()
            }
        }
    }

    private func centerControls(landscape: Bool) -> some View {
        let small: CGFloat = landscape ? 56 : 52
        let big: CGFloat = landscape ? 76 : 70
        return HStack(spacing: landscape ? 20 : 10) {
            circleButton(icon: "backward.end.fill", size: small,
                         disabled: !canPlayPrevious) {
                playAdjacent(offset: -1)
            }
            circleButton(icon: "gobackward.10", size: small) {
                engine.skip(by: -10)
                showIndicator(icon: "gobackward.10", text: "-10秒")
                scheduleAutoHide()
            }
            circleButton(icon: engine.isPlaying ? "pause.fill" : "play.fill",
                         size: big, iconSize: 30) {
                engine.togglePlayPause()
                scheduleAutoHide()
            }
            circleButton(icon: "goforward.10", size: small) {
                engine.skip(by: 10)
                showIndicator(icon: "goforward.10", text: "+10秒")
                scheduleAutoHide()
            }
            circleButton(icon: "forward.end.fill", size: small,
                         disabled: !canPlayNext) {
                playAdjacent(offset: 1)
            }
        }
    }

    private func bottomBar(landscape: Bool) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Text(PlaybackProgress.formatTime(displayPosition))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white)
                Slider(value: Binding(
                        get: { scrubFraction ?? engine.fraction },
                        set: { scrubFraction = $0 }),
                       in: 0...1,
                       onEditingChanged: { editing in
                    if editing {
                        // 拖动中只更新预览位置/时间，不 seek；
                        // 取消上一次松手后的预览清除。
                        scrubClearTask?.cancel()
                        hideTask?.cancel()
                    } else if let fraction = scrubFraction {
                        // 松手才 seek 一次。预览先保留到引擎位置
                        // 追上目标（或超时），避免松手瞬间进度条
                        // 被定时器的旧位置拉回去、来回跳造成卡顿感。
                        engine.seek(toFraction: fraction)
                        scheduleAutoHide()
                        scrubClearTask?.cancel()
                        scrubClearTask = Task {
                            try? await Task.sleep(
                                nanoseconds: 2_500_000_000)
                            if !Task.isCancelled,
                               scrubFraction == fraction {
                                scrubFraction = nil
                            }
                        }
                    }
                })
                .tint(.white)
                .frame(height: 38)
                Text(PlaybackProgress.formatTime(engine.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
            }
            HStack(spacing: 6) {
                bottomButton(icon: "gauge.with.dots.needle.50percent",
                             label: rateLabel,
                             highlighted: engine.rate != 1) {
                    togglePanel(.rate)
                }
                bottomButton(icon: "rectangle.stack",
                             label: engine.quality.label) {
                    togglePanel(.quality)
                }
                bottomButton(icon: "waveform", label: "音轨") {
                    togglePanel(.audio)
                }
                bottomButton(icon: "captions.bubble", label: "字幕") {
                    togglePanel(.subtitle)
                }
                bottomButton(icon: "list.bullet", label: "选集") {
                    togglePanel(.playlist)
                }
                bottomButton(icon: fillScreen
                                ? "arrow.down.right.and.arrow.up.left"
                                : "arrow.up.left.and.arrow.down.right",
                             label: fillScreen ? "完整" : "填满") {
                    fillScreen.toggle()
                    scheduleAutoHide()
                }
            }
        }
    }

    private var displayPosition: Double {
        if let scrubFraction = scrubFraction, engine.duration > 0 {
            return scrubFraction * engine.duration
        }
        return engine.position
    }

    private var rateLabel: String {
        let rate = engine.rate
        return (rate == rate.rounded()
                ? String(format: "%.1f", rate)
                : String(format: "%g", rate)) + "×"
    }

    private func circleButton(icon: String, size: CGFloat,
                              iconSize: CGFloat = 20,
                              disabled: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(.white.opacity(disabled ? 0.35 : 1))
                .frame(width: size, height: size)
                .playerLiquidGlass(in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func bottomButton(icon: String, label: String,
                              highlighted: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .semibold))
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            // 非 1.0× 时倍速钮高亮，菜单关掉也能一眼看出
            // 还挂着倍速，不会卡在 2× 无提示。
            .foregroundStyle(highlighted ? Color.yellow : .white)
            .frame(maxWidth: .infinity)
            .frame(height: 56)
            .playerLiquidGlass(in: RoundedRectangle(cornerRadius: 18))
            .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
    }

    private func unlockButton(safe: EdgeInsets) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                Button {
                    locked = false
                    controlsVisible = true
                    scheduleAutoHide()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill")
                        Text("解锁")
                            .font(.body.weight(.medium))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .playerLiquidGlass(in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.trailing, safe.trailing + 14)
                .padding(.bottom, safe.bottom + 18)
            }
        }
    }

    private func togglePanel(_ target: Panel) {
        if panel != target { showSubtitleSettings = false }
        panel = panel == target ? nil : target
        if panel == nil { scheduleAutoHide() } else { hideTask?.cancel() }
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        guard !locked, panel == nil else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if !Task.isCancelled, engine.isPlaying, panel == nil, !locked {
                controlsVisible = false
            }
        }
    }

    // MARK: - 右侧面板（音轨/字幕/倍速/清晰度/选集统一靠右）

    private func panelOverlay(_ panel: Panel, size: CGSize,
                              safe: EdgeInsets) -> some View {
        let width = min(330, max(size.width - safe.leading
                                 - safe.trailing - 24, 220))
        let height = max(size.height - safe.top - safe.bottom - 24, 200)
        return ZStack(alignment: .trailing) {
            Color.black.opacity(0.35)
                .onTapGesture { self.panel = nil; showSubtitleSettings = false; scheduleAutoHide() }
            VStack(spacing: 0) {
                HStack {
                    if panel == .subtitle && showSubtitleSettings {
                        Button {
                            showSubtitleSettings = false
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Text(panel == .subtitle && showSubtitleSettings
                         ? "字幕设置" : panel.title)
                        .font(.headline)
                        .foregroundStyle(.white)
                    Spacer()
                    if panel == .subtitle && showSubtitleSettings {
                        Button {
                            resetSubtitleSettings()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.counterclockwise")
                                Text("恢复默认")
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        self.panel = nil
                        showSubtitleSettings = false
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white.opacity(0.7))
                            .frame(width: 52, height: 52)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                Divider().overlay(.white.opacity(0.15))
                ScrollView {
                    panelContent(panel)
                        .padding(.vertical, 8)
                }
            }
            .frame(width: width, height: height)
            .playerLiquidGlass(in: RoundedRectangle(cornerRadius: 28))
            .clipShape(RoundedRectangle(cornerRadius: 28))
            .padding(.trailing, safe.trailing + 12)
            .padding(.top, safe.top + 12)
            .padding(.bottom, safe.bottom + 12)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
        .frame(width: size.width, height: size.height)
    }

    @ViewBuilder
    private func panelContent(_ panel: Panel) -> some View {
        switch panel {
        case .rate:
            ForEach(PlayerEngine.rates, id: \.self) { rate in
                panelRow(title: rateText(rate) + "×",
                         selected: engine.rate == rate) {
                    // 先下发倍速再关面板；关面板去动画，
                    // 点选瞬间就生效、不等滑出动画。
                    engine.setRate(rate)
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { self.panel = nil }
                    showIndicator(icon: "forward.fill",
                                  text: rateText(rate) + "×")
                    scheduleAutoHide()
                }
            }
        case .quality:
            ForEach(engine.qualities) { quality in
                panelRow(title: quality.label,
                         subtitle: quality.isOriginal
                            ? "原始文件直链" : "115 在线转码",
                         selected: engine.quality == quality) {
                    self.panel = nil
                    Task {
                        await engine.switchQuality(quality, store: store)
                        scheduleAutoHide()
                    }
                }
            }
            if let note = engine.qualityNote {
                panelNote(note)
            }
        case .audio:
            if engine.audioTracks.isEmpty {
                panelNote("暂无可选音轨（单音轨或轨道尚未就绪）。")
            } else {
                ForEach(engine.audioTracks) { track in
                    panelRow(title: track.name, selected: track.selected) {
                        engine.selectAudioTrack(track)
                    }
                }
            }
        case .subtitle:
            if showSubtitleSettings {
                subtitleSettingsContent
            } else {
            Button {
                showSubtitleSettings = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "textformat.size")
                    Text("字幕设置")
                        .font(.system(size: 16, weight: .medium))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            panelRow(title: "关闭字幕",
                     selected: engine.activeExternalSubtitleID == nil
                        && !engine.embeddedSubtitleTracks.contains {
                            $0.selected
                        }) {
                engine.disableSubtitles()
            }
            if !engine.embeddedSubtitleTracks.isEmpty {
                panelSectionTitle("内嵌字幕")
                ForEach(engine.embeddedSubtitleTracks) { track in
                    panelRow(title: track.name, selected: track.selected) {
                        engine.selectEmbeddedSubtitle(track)
                    }
                }
            }
            panelSectionTitle("外挂字幕（导入自动对应同名视频）")
            if engine.externalSubtitles.isEmpty {
                panelNote("未发现字幕文件，可手动导入。")
            } else {
                ForEach(engine.externalSubtitles) { subtitle in
                    panelRow(title: subtitle.name,
                             selected: engine.activeExternalSubtitleID
                                == subtitle.id) {
                        Task {
                            await engine.mountExternalSubtitle(
                                subtitle, store: store)
                        }
                    }
                }
            }
            Button {
                showSubtitleImporter = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.down")
                    Text("导入字幕文件（srt/ass/vtt 等）")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let note = engine.subtitleNote {
                panelNote(note)
            }
            }
        case .playlist:
            playlistContent
        }
    }


    /// 字幕设置（图 4）：大小分段、位置滑杆、时间偏移、
    /// 恢复默认。大小/位置持久化，偏移仅当前视频。
    @ViewBuilder
    private var subtitleSettingsContent: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 12) {
                Text("字幕大小")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                HStack(spacing: 4) {
                    ForEach(Array(["极小", "小", "默认", "大", "极大"]
                        .enumerated()), id: \.offset) { index, label in
                        Button {
                            subtitleSizeIndex = index
                        } label: {
                            Text(label)
                                .font(.subheadline.weight(
                                    subtitleSizeIndex == index
                                        ? .semibold : .regular))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 42)
                                .background(
                                    subtitleSizeIndex == index
                                        ? Color.white.opacity(0.22)
                                        : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 10))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
                .background(Color.white.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 14))
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("字幕位置")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                    Text(subtitlePositionLabel)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.65))
                }
                Slider(value: $subtitlePositionValue, in: 0...1)
                    .tint(.white)
                HStack {
                    Text("置底")
                    Spacer()
                    Text("置顶")
                }
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("时间偏移")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                    Text("仅当前视频有效")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.55))
                }
                HStack(spacing: 10) {
                    Button {
                        engine.adjustSubtitleOffset(by: -0.5)
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "chevron.left")
                            Text("提前")
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .frame(width: 82, height: 44)
                        .background(Color.white.opacity(0.14),
                                    in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Text(engine.subtitleOffsetText)
                        .font(.body.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                    Spacer()
                    Button {
                        engine.adjustSubtitleOffset(by: 0.5)
                    } label: {
                        HStack(spacing: 2) {
                            Text("延后")
                            Image(systemName: "chevron.right")
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .frame(width: 82, height: 44)
                        .background(Color.white.opacity(0.14),
                                    in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Button {
                resetSubtitleSettings()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.counterclockwise")
                    Text("恢复默认")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                }
                .foregroundStyle(.white)
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text("外挂字幕大小、位置与偏移立即生效；内嵌字幕偏移立即生效，大小与位置下次播放时生效。")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
                .lineSpacing(3)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    private func rateText(_ rate: Double) -> String {
        rate == rate.rounded() ? String(format: "%.1f", rate)
            : String(format: "%g", rate)
    }

    private func panelRow(title: String, subtitle: String? = nil,
                          selected: Bool,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 16, weight: selected ? .semibold : .regular))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let subtitle = subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(minHeight: 54)
            .background(selected ? Color.white.opacity(0.10) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func panelSectionTitle(_ title: String) -> some View {
        HStack {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.55))
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 2)
    }

    private func panelNote(_ text: String) -> some View {
        HStack {
            Text(text)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.leading)
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    // MARK: - 选集（同番号多文件 + 同主演优先的影片列表）

    /// 同主演女优的影片优先成列，否则全部可见影片。
    private var playlist: [LibraryEntry] {
        // 用缓存分组，避免播放页每次 body 全量过滤可见条目
        // （position 每 0.5 秒发布一次，body 频繁重算）。
        guard let current = store.entry(code: currentRequest.code),
              current.isLibraryVisible
        else { return store.visibleEntries }
        if let actress = current.metadata?.leadActress,
           let same = store.actressGroups
               .first(where: { $0.value == actress })?.entries,
           same.count > 1 {
            return same
        }
        return store.visibleEntries
    }

    private var playlistIndex: Int? {
        playlist.firstIndex(where: { $0.code == currentRequest.code })
    }

    private var canPlayPrevious: Bool { (playlistIndex ?? 0) > 0 }

    private var canPlayNext: Bool {
        guard let index = playlistIndex else { return false }
        return index < playlist.count - 1
    }

    private func playAdjacent(offset: Int) {
        guard let index = playlistIndex else { return }
        let target = index + offset
        guard playlist.indices.contains(target),
              let file = playlist[target].preferredPlayableFile
        else { return }
        switchTo(PlaybackRequest(code: playlist[target].code, file: file))
    }

    private func switchTo(_ next: PlaybackRequest) {
        guard next.id != currentRequest.id else { return }
        currentRequest = next
        panel = nil
        controlsVisible = true
        Task {
            await engine.play(request: next, store: store)
            scheduleAutoHide()
        }
    }

    @ViewBuilder
    private var playlistContent: some View {
        let currentEntry = store.entries.first(
            where: { $0.code == currentRequest.code })
        if let entry = currentEntry, entry.files.count > 1 {
            panelSectionTitle("\(entry.code) · 本片文件")
            ForEach(entry.files) { file in
                panelRow(title: file.name,
                         subtitle: file.sizeText,
                         selected: file.id == currentRequest.file.id) {
                    switchTo(PlaybackRequest(code: entry.code, file: file))
                }
            }
            panelSectionTitle("影片列表")
        }
        if playlist.isEmpty {
            panelNote("媒体库暂无其他影片。")
        } else {
            ForEach(playlist) { entry in
                panelRow(title: "\(entry.code)  \(entry.displayTitle)",
                         selected: entry.code == currentRequest.code) {
                    if let file = entry.preferredPlayableFile {
                        switchTo(PlaybackRequest(code: entry.code, file: file))
                    }
                }
            }
        }
    }

    // MARK: - 手势（单击显隐/双击快进退/横滑进度/左亮度右音量；倍速只走底部菜单手动选，不做长按）

    /// 触摸是否落在按键区：手势只在空白区响应，
    /// 按键区一律只归按键，避免拖动/双击抢触摸。
    private func isInButtonZone(_ location: CGPoint, size: CGSize,
                                safe: EdgeInsets) -> Bool {
        if locked { return true }
        guard controlsVisible else { return false }
        if location.y < safe.top + 72 { return true }
        if location.y > size.height - safe.bottom - 128 { return true }
        if abs(location.y - size.height / 2) < 56
            && abs(location.x - size.width / 2) < 210 { return true }
        return false
    }

    private func gestureLayer(size: CGSize, safe: EdgeInsets) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { location in
                guard !locked, panel == nil,
                      !isInButtonZone(location, size: size, safe: safe)
                else { return }
                if location.x < size.width / 3 {
                    engine.skip(by: -10)
                    showIndicator(icon: "gobackward.10", text: "-10秒")
                } else if location.x > size.width * 2 / 3 {
                    engine.skip(by: 10)
                    showIndicator(icon: "goforward.10", text: "+10秒")
                } else {
                    engine.togglePlayPause()
                    showIndicator(icon: engine.isPlaying
                                    ? "play.fill" : "pause.fill",
                                  text: engine.isPlaying ? "播放" : "暂停")
                }
                controlsVisible = true
                scheduleAutoHide()
            }
            .onTapGesture(count: 1) { location in
                guard !locked, panel == nil,
                      !isInButtonZone(location, size: size, safe: safe)
                else { return }
                controlsVisible.toggle()
                if controlsVisible { scheduleAutoHide() }
                else { hideTask?.cancel() }
            }
            .gesture(dragGesture(size: size, safe: safe))
    }

    private func dragGesture(size: CGSize,
                             safe: EdgeInsets) -> some Gesture {
        DragGesture(minimumDistance: 14)
            .onChanged { value in
                guard !locked, panel == nil else { return }
                if dragMode == .none {
                    if isInButtonZone(value.startLocation,
                                      size: size, safe: safe) {
                        dragMode = .ignored
                        return
                    }
                    let dx = abs(value.translation.width)
                    let dy = abs(value.translation.height)
                    if dx > dy {
                        dragMode = .seek
                        dragStartValue = engine.position
                    } else if value.startLocation.x < size.width / 2 {
                        dragMode = .brightness
                        dragStartValue = Double(UIScreen.main.brightness)
                    } else {
                        dragMode = .volume
                        dragStartValue = Double(
                            SystemVolumeControl.currentVolume())
                    }
                }
                switch dragMode {
                case .seek:
                    let target = seekTarget(value: value, size: size)
                    let delta = Int(target - dragStartValue)
                    showIndicator(
                        icon: delta >= 0 ? "goforward" : "gobackward",
                        text: "\(PlaybackProgress.formatTime(target))"
                            + "（\(delta >= 0 ? "+" : "")\(delta)秒）")
                case .brightness:
                    let level = min(max(dragStartValue
                        - Double(value.translation.height) / 240, 0), 1)
                    UIScreen.main.brightness = CGFloat(level)
                    showIndicator(icon: "sun.max.fill",
                                  text: "亮度 \(Int(level * 100))%",
                                  fraction: level)
                case .volume:
                    let level = min(max(dragStartValue
                        - Double(value.translation.height) / 240, 0), 1)
                    SystemVolumeControl.setVolume(
                        Float(level), in: allWindows)
                    showIndicator(icon: level <= 0.01
                                    ? "speaker.slash.fill"
                                    : "speaker.wave.2.fill",
                                  text: "音量 \(Int(level * 100))%",
                                  fraction: level)
                case .none, .ignored:
                    break
                }
            }
            .onEnded { value in
                if dragMode == .seek {
                    engine.seek(to: seekTarget(value: value, size: size))
                    controlsVisible = true
                    scheduleAutoHide()
                }
                dragMode = .none
                if indicator != nil {
                    scheduleIndicatorHide()
                }
            }
    }

    private func seekTarget(value: DragGesture.Value,
                            size: CGSize) -> Double {
        let span = max(engine.duration, 1)
        let delta = Double(value.translation.width)
            / Double(max(size.width, 1)) * span * 0.6
        return min(max(dragStartValue + delta, 0), span)
    }

    private var allWindows: [UIWindow] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
    }
}

// MARK: - 播放引擎（AVPlayer + VLC 双引擎，统一状态）

@MainActor
final class PlayerEngine: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    static let rates: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    /// 内嵌 VLC 字幕大小：freetype-rel-fontsize 数值越小
    /// 字越大；默认档 12（旧版 16 偏小），五档对应菜单。
    static var vlcSubtitleFontSize: Int {
        let index = UserDefaults.standard.object(
            forKey: "subtitleSizeIndex") as? Int ?? 2
        return [20, 16, 12, 9, 6][min(max(index, 0), 4)]
    }

    /// 内嵌 VLC 字幕距底边距（px）：位置滑杆 0.5（默认）
    /// →32 贴近底部（旧版 80 偏上），0→8，1→640 上移。
    static var vlcSubtitleMargin: Int {
        let value = UserDefaults.standard.object(
            forKey: "subtitlePositionValue") as? Double ?? 0.5
        let clamped = min(max(value, 0), 1)
        if clamped <= 0.5 {
            return Int((8 + clamped / 0.5 * 24).rounded())
        }
        return Int((32 + (clamped - 0.5) / 0.5 * 608).rounded())
    }

    struct TrackOption: Identifiable, Equatable {
        /// VLC 为轨道数组下标；AVPlayer 为 media selection 选项下标。
        let id: Int
        let name: String
        var selected: Bool
    }

    @Published var avPlayer: AVPlayer?
    @Published var usesVLC = false
    @Published var isLoading = false
    @Published var statusText = "正在获取播放直链…"
    @Published var errorMessage: String?
    @Published var isPlaying = false
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var rate: Double = 1
    @Published var quality: PlaybackQuality = .original
    @Published var qualities: [PlaybackQuality] = [.original]
    @Published var qualityNote: String?
    @Published var audioTracks: [TrackOption] = []
    @Published var embeddedSubtitleTracks: [TrackOption] = []
    @Published var externalSubtitles: [ExternalSubtitle] = []
    @Published var activeExternalSubtitleID: String?
    @Published var subtitleNote: String?
    /// 字幕时间偏移（秒，正=延后、负=提前），仅当前视频，
    /// 切集/退出重置，不持久化。
    @Published private(set) var subtitleOffsetSeconds: Double = 0

    var subtitleOffsetText: String {
        let value = subtitleOffsetSeconds
        if abs(value) < 0.001 { return "0.00s" }
        return String(format: "%+.2fs", value)
    }

    func adjustSubtitleOffset(by delta: Double) {
        subtitleOffsetSeconds = min(max(
            ((subtitleOffsetSeconds + delta) * 2).rounded() / 2, -30), 30)
        applySubtitleOffsetToVLC()
    }

    func resetSubtitleOffset() {
        subtitleOffsetSeconds = 0
        applySubtitleOffsetToVLC()
    }

    private func applySubtitleOffsetToVLC() {
        guard usesVLC else { return }
        // VLCMediaPlayer.currentVideoSubTitleDelay 单位微秒，
        // 正值字幕延后、负值提前（官方头文件属性）。
        vlcPlayer.currentVideoSubTitleDelay =
            Int(subtitleOffsetSeconds * 1_000_000)
    }
    @Published private(set) var downloadSpeedBytesPerSecond: Double = 0

    var networkSpeedText: String {
        let speed = downloadSpeedBytesPerSecond
        guard speed.isFinite, speed >= 1024 else { return "0 KB/s" }
        let kb = speed / 1024
        if kb < 10 { return String(format: "%.1f KB/s", kb) }
        if kb < 1024 { return String(format: "%.0f KB/s", kb) }
        let mb = kb / 1024
        if mb < 1024 { return String(format: "%.1f MB/s", mb) }
        return String(format: "%.2f GB/s", mb / 1024)
    }

    var fraction: Double {
        duration > 0 ? min(max(position / duration, 0), 1) : 0
    }

    /// 当前外挂字幕文本（自绘覆盖）；内嵌字幕由引擎渲染。
    var currentSubtitleText: String? {
        guard activeExternalSubtitleID != nil else { return nil }
        return SubtitleParser.cueText(
            at: position - subtitleOffsetSeconds, in: subtitleCues)
    }

    let vlcPlayer = VLCMediaPlayer()
    private var timer: Timer?
    private var tick = 0
    private var currentRequest: PlaybackRequest?
    private weak var activeStore: LibraryStore?
    /// 起播代次：切集/切清晰度后旧的异步起播结果一律作废。
    private var generation = 0
    private var vlcResumeTarget: Double?
    /// seek 待落地目标与发起时间：引擎（尤其 VLC/网络流）seek
    /// 后一段时间内仍回报旧位置，期间不让旧位置覆盖预览，
    /// 避免进度条回跳；位置追上目标或超时 3 秒后恢复跟随。
    private var pendingSeekTarget: Double?
    private var pendingSeekDate: Date?
    private var subtitleCues: [SubtitleCue] = []
    private var importedSubtitles: [ExternalSubtitle] = []
    private var endObserver: NSObjectProtocol?
    private var statusCancellable: AnyCancellable?
    private var audibleGroup: AVMediaSelectionGroup?
    private var legibleGroup: AVMediaSelectionGroup?
    /// 原画直链（AVPlayer 播不了时切 VLC 复用，不重新取链）。
    private var originalURL: URL?
    private var didFallbackToVLC = false
    // 网速采样基线。
    private var speedSampleDate: Date?
    private var smoothedSpeed: Double = 0
    private var lastTransferredBytes: Double?
    private var lastVLCReadBytes: Double?

    override init() {
        super.init()
        vlcPlayer.delegate = self
    }

    func titleText(for request: PlaybackRequest,
                   store: LibraryStore) -> String {
        if let entry = store.entry(code: request.code) {
            return "\(request.code)  \(entry.displayTitle)"
        }
        return request.code
    }

    // MARK: 起播 / 切换

    /// 播放（或切换到）一部影片：保存旧进度、重置清晰度为
    /// 原画、按 initialPosition/已存进度续播，后台拉转码
    /// 清晰度与同目录字幕（不阻塞起播）。
    func play(request: PlaybackRequest, store: LibraryStore) async {
        if let current = currentRequest, current.id != request.id {
            saveProgress(store: store)
        }
        generation += 1
        let gen = generation
        subtitleOffsetSeconds = 0
        currentRequest = request
        activeStore = store
        quality = .original
        qualities = [.original]
        qualityNote = nil
        externalSubtitles = importedSubtitles
        activeExternalSubtitleID = nil
        subtitleCues = []
        subtitleNote = request.file.parentCID == nil
            ? "同目录字幕自动挂载需重新扫描一次（旧缓存无目录信息），也可手动导入。"
            : nil
        await start(resumeAt: nil, store: store, generation: gen)
        guard gen == generation else { return }
        Task { await loadQualities(request: request, store: store) }
        Task { await discoverSubtitles(request: request, store: store) }
    }

    func switchQuality(_ target: PlaybackQuality,
                       store: LibraryStore) async {
        guard target != quality, currentRequest != nil else { return }
        generation += 1
        quality = target
        await start(resumeAt: position, store: store,
                    generation: generation)
    }

    private func start(resumeAt: Double?, store: LibraryStore,
                       generation gen: Int) async {
        guard let request = currentRequest else { return }
        stopEngines()
        isLoading = true
        errorMessage = nil
        audioTracks = []
        embeddedSubtitleTracks = []
        didFallbackToVLC = false
        statusText = quality.isOriginal
            ? "正在获取播放直链…" : "正在切换清晰度…"

        let resumeTarget: Double?
        if let resumeAt = resumeAt {
            resumeTarget = resumeAt > 0 ? resumeAt : nil
        } else if let initial = request.initialPosition {
            resumeTarget = initial > 0 ? initial : nil
        } else if let progress = store.progress(for: request.code),
                  progress.fileID == request.file.id,
                  progress.position > 10 {
            resumeTarget = max(progress.position - 3, 0)
        } else {
            resumeTarget = nil
        }

        do {
            let userAgent = Pan115Client.userAgent
            if let hlsURL = quality.hlsURL {
                // 115 转码 HLS：AVPlayer 原生播放，带 Cookie/UA。
                let ok = try await startAVPlayer(
                    url: hlsURL, userAgent: userAgent, store: store,
                    resumeTarget: resumeTarget)
                guard gen == generation else { return }
                if !ok {
                    quality = .original
                    qualityNote = "转码清晰度播放失败，已切回原画。"
                    await start(resumeAt: resumeTarget, store: store,
                                generation: gen)
                    return
                }
            } else {
                // 原画直连：原始文件直链，不带转码参数；
                // 直链绑定获取时的 UA，播放必须带相同 UA。
                let url = try await store.client().fetchDownloadURL(
                    pickcode: request.file.pickcode, userAgent: userAgent)
                guard gen == generation else { return }
                originalURL = url
                statusText = "正在加载影片…"
                if request.file.isPlayableByAVPlayer {
                    let ok = try await startAVPlayer(
                        url: url, userAgent: userAgent, store: store,
                        resumeTarget: resumeTarget)
                    guard gen == generation else { return }
                    if !ok {
                        // 容器是 mp4 但编码不支持，改走 VLC 内核。
                        startVLC(url: url, userAgent: userAgent,
                                 resumeTarget: resumeTarget)
                    }
                } else {
                    // MKV/ISO 等全格式走 VLC 内核原画播放。
                    startVLC(url: url, userAgent: userAgent,
                             resumeTarget: resumeTarget)
                }
            }
            isLoading = false
            startTimer()
            refreshState()
        } catch is CancellationError {
            if gen == generation { isLoading = false }
        } catch {
            guard gen == generation else { return }
            isLoading = false
            errorMessage = "播放失败：\(error.localizedDescription)"
        }
    }

    private func loadQualities(request: PlaybackRequest,
                               store: LibraryStore) async {
        let fetched = await TranscodeQualityFetcher.fetch(
            pickcode: request.file.pickcode, cookie: store.cookie)
        guard currentRequest?.id == request.id else { return }
        if fetched.isEmpty {
            qualities = [.original]
            qualityNote = "115 未提供该文件的转码清晰度（未转码或接口无返回），仅原画。"
        } else {
            qualities = [.original] + fetched
            qualityNote = "转码清晰度由 115 在线转码提供，画质低于原画，弱网时更流畅。"
        }
    }

    // MARK: AVPlayer

    /// 返回 false 表示该地址 AVPlayer 播不了（调用方决定回退）。
    private func startAVPlayer(url: URL, userAgent: String,
                               store: LibraryStore,
                               resumeTarget: Double?) async throws -> Bool {
        var headers = ["User-Agent": userAgent]
        if let cookie = store.cookie, !cookie.isEmpty {
            headers["Cookie"] = cookie
        }
        let asset = AVURLAsset(
            url: url,
            options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let isPlayable = try await asset.load(.isPlayable)
        guard isPlayable else { return false }

        usesVLC = false
        resetSpeed()
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        avPlayer = player
        observeItem(item, store: store)
        if let resumeTarget = resumeTarget, resumeTarget > 0 {
            await player.seek(
                to: CMTime(seconds: resumeTarget, preferredTimescale: 600),
                toleranceBefore: CMTime(seconds: 1, preferredTimescale: 600),
                toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
            position = resumeTarget
        }
        player.play()
        player.rate = Float(rate)
        isPlaying = true
        Task { await loadAVTracks(asset: asset) }
        return true
    }

    private func observeItem(_ item: AVPlayerItem, store: LibraryStore) {
        if let endObserver = endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item,
            queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self = self,
                      let request = self.currentRequest else { return }
                self.isPlaying = false
                store.clearProgress(code: request.code)
            }
        }
        statusCancellable = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard status == .failed else { return }
                Task { @MainActor in self?.handleAVFailure() }
            }
    }

    /// AVPlayer 起播后失败：转码档切回原画；原画 mp4 编码
    /// 不支持时复用同一直链切 VLC；其余报错误。
    private func handleAVFailure() {
        guard !usesVLC, let store = activeStore,
              let request = currentRequest else { return }
        if !quality.isOriginal {
            quality = .original
            qualityNote = "转码清晰度播放失败，已切回原画。"
            generation += 1
            let resume = position
            Task {
                await start(resumeAt: resume, store: store,
                            generation: generation)
            }
        } else if request.file.isPlayableByAVPlayer,
                  !didFallbackToVLC, let url = originalURL {
            didFallbackToVLC = true
            let resume = position > 0 ? position : nil
            stopEngines()
            startVLC(url: url, userAgent: Pan115Client.userAgent,
                     resumeTarget: resume)
            isLoading = false
            startTimer()
        } else {
            isPlaying = false
            errorMessage = "播放失败：文件可能已损坏或直链失效，重新点播放可刷新直链。"
        }
    }

    private func loadAVTracks(asset: AVURLAsset) async {
        audibleGroup = (try? await asset
            .loadMediaSelectionGroup(for: .audible)) ?? nil
        legibleGroup = (try? await asset
            .loadMediaSelectionGroup(for: .legible)) ?? nil
        refreshAVTracks()
    }

    private func refreshAVTracks() {
        guard let item = avPlayer?.currentItem else { return }
        if let group = audibleGroup {
            let selected = item.currentMediaSelection
                .selectedMediaOption(in: group)
            let tracks = group.options.enumerated().map { index, option in
                TrackOption(id: index, name: option.displayName,
                            selected: option == selected)
            }
            if tracks != audioTracks { audioTracks = tracks }
        }
        if let group = legibleGroup {
            // 外挂字幕挂载中时关内嵌，避免双字幕。
            if activeExternalSubtitleID != nil {
                item.select(nil, in: group)
            }
            let selected = item.currentMediaSelection
                .selectedMediaOption(in: group)
            let tracks = group.options.enumerated()
                .map { index, option in
                    TrackOption(id: index, name: option.displayName,
                                selected: option == selected
                                    && activeExternalSubtitleID == nil)
                }
            if tracks != embeddedSubtitleTracks {
                embeddedSubtitleTracks = tracks
            }
            if !tracks.isEmpty, let request = currentRequest {
                activeStore?.markEmbeddedSubtitles(code: request.code)
            }
        }
    }

    // MARK: VLC

    private func startVLC(url: URL, userAgent: String,
                          resumeTarget: Double?) {
        usesVLC = true
        avPlayer = nil
        resetSpeed()
        guard let media = VLCMedia(url: url) else {
            errorMessage = "VLC 无法打开该文件直链，请重试。"
            isLoading = false
            return
        }
        var options: [String: Any] = [
            ":http-user-agent": userAgent,
            // 缓存压到 1 秒：3 秒缓存会让倍速切换要等管线
            // 排空才体感生效（延迟三四秒的元凶）。
            ":network-caching": 1000,
            ":file-caching": 1000,
            ":sub-margin": Self.vlcSubtitleMargin,
            ":freetype-rel-fontsize": Self.vlcSubtitleFontSize,
            ":freetype-bold": NSNull(),
            // 内嵌字幕同样沉浸显示：背景框全透明，只留
            // 描边（未知选项 VLC 会忽略，不影响起播）。
            ":freetype-background-opacity": 0,
            ":freetype-outline-thickness": 4,
            ":freetype-outline-opacity": 255
        ]
        if currentRequest?.file.fileExtension == "iso" {
            options[":dvdnav"] = NSNull()
        }
        media.addOptions(options)
        vlcPlayer.media = media
        vlcResumeTarget = resumeTarget
        vlcPlayer.play()
        vlcPlayer.rate = Float(rate)
        applySubtitleOffsetToVLC()
        isPlaying = true
    }

    private func refreshVLCTracks() {
        // 每 2 秒定期刷新轨道就绪状态；内容没变不赋值发布，
        // 避免播放页无谓重渲染。
        let audio = vlcPlayer.audioTracks.enumerated()
            .map { index, track in
                TrackOption(id: index, name: track.trackName,
                            selected: track.isSelected)
            }
        if audio != audioTracks { audioTracks = audio }
        if activeExternalSubtitleID != nil {
            vlcPlayer.deselectAllTextTracks()
        }
        let subtitles = vlcPlayer.textTracks.enumerated()
            .map { index, track in
                TrackOption(id: index, name: track.trackName,
                            selected: track.isSelected
                                && activeExternalSubtitleID == nil)
            }
        if subtitles != embeddedSubtitleTracks {
            embeddedSubtitleTracks = subtitles
        }
        if !subtitles.isEmpty, let request = currentRequest {
            activeStore?.markEmbeddedSubtitles(code: request.code)
        }
    }

    nonisolated func mediaPlayerStateChanged(
        _ newState: VLCMediaPlayerState
    ) {
        Task { @MainActor in
            self.refreshState()
            switch newState {
            case .error:
                self.resetSpeed()
                self.isLoading = false
                self.errorMessage = "VLC 播放失败：文件可能已损坏、直链失效，或 ISO 镜像结构不受支持。重新点播放可刷新直链。"
            case .stopped:
                if let request = self.currentRequest,
                   let store = self.activeStore,
                   self.duration > 0,
                   self.position >= self.duration - 15 {
                    store.clearProgress(code: request.code)
                }
            default:
                break
            }
        }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        Task { @MainActor in self.refreshState() }
    }

    // MARK: 统一控制

    func togglePlayPause() {
        guard usesVLC || avPlayer != nil else { return }
        let target = !isPlaying
        if usesVLC {
            if target {
                vlcPlayer.play()
                vlcPlayer.rate = Float(rate)
            } else {
                vlcPlayer.pause()
            }
        } else if let player = avPlayer {
            if target {
                player.play()
                player.rate = Float(rate)
            } else {
                player.pause()
            }
        }
        isPlaying = target
        if !target, let store = activeStore {
            saveProgress(store: store)
        }
    }

    func pauseAndSave(store: LibraryStore) {
        if isPlaying { togglePlayPause() }
        refreshState()
        saveProgress(store: store)
    }

    func setRate(_ newRate: Double) {
        rate = newRate
        if usesVLC {
            // 立即下发并 play() 刷新输入时钟：只改 rate 时
            // VLC 要等已缓冲管线排空才体感生效（数秒延迟）。
            vlcPlayer.rate = Float(newRate)
            if isPlaying { vlcPlayer.play() }
        } else if isPlaying {
            // playImmediately 绕过 automaticallyWaitsToMinimizeStalling
            // 的缓冲等待，倍速点选即刻生效。
            avPlayer?.playImmediately(atRate: Float(newRate))
        }
    }

    func seek(toFraction fraction: Double) {
        guard duration > 0 else { return }
        seek(to: fraction * duration)
    }

    func skip(by seconds: Double) {
        seek(to: position + seconds)
    }

    func seek(to target: Double) {
        let clamped = duration > 0
            ? min(max(target, 0), duration) : max(target, 0)
        position = clamped
        pendingSeekTarget = clamped
        pendingSeekDate = Date()
        lastTransferredBytes = nil
        if usesVLC {
            let ms = min(clamped * 1000, Double(Int32.max))
            vlcPlayer.time = VLCTime(int: Int32(ms))
        } else {
            avPlayer?.seek(
                to: CMTime(seconds: clamped, preferredTimescale: 600),
                toleranceBefore: CMTime(seconds: 1, preferredTimescale: 600),
                toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
        }
        if let store = activeStore { saveProgress(store: store) }
    }

    func selectAudioTrack(_ track: TrackOption) {
        if usesVLC {
            let tracks = vlcPlayer.audioTracks
            if tracks.indices.contains(track.id) {
                tracks[track.id].isSelectedExclusively = true
            }
            refreshVLCTracks()
        } else if let group = audibleGroup,
                  group.options.indices.contains(track.id) {
            avPlayer?.currentItem?.select(group.options[track.id], in: group)
            refreshAVTracks()
        }
    }

    func selectEmbeddedSubtitle(_ track: TrackOption) {
        activeExternalSubtitleID = nil
        subtitleCues = []
        if usesVLC {
            let tracks = vlcPlayer.textTracks
            if tracks.indices.contains(track.id) {
                tracks[track.id].isSelectedExclusively = true
            }
            refreshVLCTracks()
        } else if let group = legibleGroup,
                  group.options.indices.contains(track.id) {
            avPlayer?.currentItem?.select(group.options[track.id], in: group)
            refreshAVTracks()
        }
    }

    func disableSubtitles() {
        activeExternalSubtitleID = nil
        subtitleCues = []
        if usesVLC {
            vlcPlayer.deselectAllTextTracks()
            refreshVLCTracks()
        } else if let group = legibleGroup {
            avPlayer?.currentItem?.select(nil, in: group)
            refreshAVTracks()
        }
    }

    // MARK: 外挂字幕（同目录自动发现/挂载 + 手动导入）

    /// 字幕发现：导入时已同名匹配好的字幕优先（中文优先
    /// 已排序）直接自动挂载第一份，不依赖再列目录；
    /// 同目录实时发现作补充去重合并；导入时没匹配上的
    /// 字幕也列入面板可手动对应挂载。
    private func discoverSubtitles(request: PlaybackRequest,
                                   store: LibraryStore) async {
        let matched = (request.file.subtitles ?? []).map {
            ExternalSubtitle(id: "115-\($0.id)", name: $0.name,
                             pickcode: $0.pickcode, localData: nil)
        }
        let unmatched = store.unmatchedSubtitles.map {
            ExternalSubtitle(id: "115-\($0.id)", name: $0.name,
                             pickcode: $0.pickcode, localData: nil)
        }
        if !matched.isEmpty {
            guard currentRequest?.id == request.id else { return }
            var seen = Set(matched.map { $0.id })
            externalSubtitles = matched
                + unmatched.filter { seen.insert($0.id).inserted }
                + importedSubtitles
            if activeExternalSubtitleID == nil,
               let best = matched.first {
                await mountExternalSubtitle(best, store: store)
            }
            return
        }
        guard let parentCID = request.file.parentCID,
              !parentCID.isEmpty,
              let items = try? await store.client().listAll(cid: parentCID)
        else {
            // 列不了目录也把未匹配字幕列出来可手动挂载。
            guard currentRequest?.id == request.id else { return }
            externalSubtitles = unmatched + importedSubtitles
            return
        }
        let videoStem = (request.file.name as NSString)
            .deletingPathExtension
        func rank(_ item: DriveItem) -> Int {
            let stem = (item.name as NSString).deletingPathExtension
            if stem == videoStem { return 0 }
            if stem.hasPrefix(videoStem + ".")
                || stem.hasPrefix(videoStem + "_")
                || stem.hasPrefix(videoStem + " ") { return 1 }
            if stem.lowercased().contains(request.code.lowercased()) {
                return 2
            }
            if stem.contains(videoStem) { return 3 }
            return 4
        }
        let found = items
            .filter { !$0.isDirectory
                && SubtitleTextParser.extensions.contains($0.fileExtension) }
            .sorted { lhs, rhs in
                let left = rank(lhs), right = rank(rhs)
                return left != right ? left < right : lhs.name < rhs.name
            }
            .map {
                ExternalSubtitle(id: "115-\($0.id)", name: $0.name,
                                 pickcode: $0.pickcode, localData: nil)
            }
        guard currentRequest?.id == request.id else { return }
        var seenIDs = Set(found.map { $0.id })
        externalSubtitles = found
            + unmatched.filter { seenIDs.insert($0.id).inserted }
            + importedSubtitles
        guard activeExternalSubtitleID == nil,
              let best = found.first else { return }
        let bestItemRank = items.first {
            "115-\($0.id)" == best.id
        }.map(rank) ?? 4
        if bestItemRank <= 2 || found.count == 1 {
            await mountExternalSubtitle(best, store: store)
        } else if subtitleNote == nil {
            subtitleNote = "同目录发现 \(found.count) 份字幕，在字幕面板中选择挂载。"
        }
    }

    func mountExternalSubtitle(_ subtitle: ExternalSubtitle,
                               store: LibraryStore) async {
        do {
            let data: Data
            if let localData = subtitle.localData {
                data = localData
            } else if let pickcode = subtitle.pickcode {
                let url = try await store.client().fetchDownloadURL(
                    pickcode: pickcode,
                    userAgent: Pan115Client.userAgent)
                var download = URLRequest(url: url)
                download.setValue(Pan115Client.userAgent,
                                  forHTTPHeaderField: "User-Agent")
                let (downloaded, _) = try await URLSession.shared
                    .data(for: download)
                data = downloaded
            } else {
                return
            }
            let cues = SubtitleTextParser.parse(
                data: data, fileName: subtitle.name)
            guard !cues.isEmpty else {
                subtitleNote = "字幕「\(subtitle.name)」解析不到时间轴，未挂载。"
                return
            }
            subtitleCues = cues
            activeExternalSubtitleID = subtitle.id
            subtitleNote = "已挂载字幕：\(subtitle.name)"
            // 关闭内嵌字幕，避免双字幕。
            if usesVLC { refreshVLCTracks() } else { refreshAVTracks() }
        } catch {
            subtitleNote = "字幕挂载失败：\(error.localizedDescription)"
        }
    }

    func importSubtitle(from url: URL) {
        let ext = url.pathExtension.lowercased()
        guard SubtitleTextParser.extensions.contains(ext) || ext == "txt"
        else {
            subtitleNote = "不支持的字幕格式 .\(ext)，支持 srt/ass/ssa/vtt/sbv/sub/ttml/smi/lrc/mpl2。"
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            subtitleNote = "字幕文件读取失败。"
            return
        }
        let subtitle = ExternalSubtitle(
            id: "import-\(url.lastPathComponent)-\(data.count)",
            name: url.lastPathComponent, pickcode: nil, localData: data)
        importedSubtitles.removeAll { $0.id == subtitle.id }
        importedSubtitles.append(subtitle)
        externalSubtitles.removeAll { $0.id == subtitle.id }
        externalSubtitles.append(subtitle)
        if let store = activeStore {
            Task { await mountExternalSubtitle(subtitle, store: store) }
        }
    }

    // MARK: 状态刷新 / 进度 / 网速 / 停止

    private func startTimer() {
        timer?.invalidate()
        tick = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.5,
                                     repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.refreshState()
                self.sampleSpeed()
                self.tick += 1
                if self.tick % 10 == 0, let store = self.activeStore {
                    // 定时保存不强制发布，避免全 App 页面反复重渲染。
                    self.saveProgress(store: store, force: false)
                }
                // VLC 轨道起播后陆续就绪，定期刷新。
                if self.usesVLC, self.tick % 4 == 0 {
                    self.refreshVLCTracks()
                }
            }
        }
    }

    /// 是否接受引擎回报的位置：seek 待落地期间，远离目标的
    /// 旧位置一律忽略（进度条不回跳）；追上目标或超时后放行。
    private func acceptsReportedPosition(_ reported: Double) -> Bool {
        guard let target = pendingSeekTarget,
              let date = pendingSeekDate else { return true }
        if abs(reported - target) <= 2
            || Date().timeIntervalSince(date) > 3 {
            pendingSeekTarget = nil
            pendingSeekDate = nil
            return true
        }
        return false
    }

    private func refreshState() {
        // 只在数值真正变化时才赋值发布：定时器 0.5 秒 + VLC
        // 时间回调频繁触发，无条件赋值会让整个播放页（玻璃
        // 控件层）反复重渲染，长时间播放后越来越卡。
        if usesVLC {
            let playing = vlcPlayer.isPlaying
            if isPlaying != playing { isPlaying = playing }
            let positionMs = vlcPlayer.time.intValue
            if positionMs > 0 {
                let reported = Double(positionMs) / 1000
                if acceptsReportedPosition(reported),
                   abs(reported - position) >= 0.45 {
                    position = reported
                }
            }
            if let length = vlcPlayer.media?.length,
               length.intValue > 0 {
                let total = Double(length.intValue) / 1000
                if abs(total - duration) >= 0.1 { duration = total }
            }
            if let target = vlcResumeTarget, duration > 0 {
                vlcResumeTarget = nil
                let ms = min(target * 1000, Double(Int32.max))
                vlcPlayer.time = VLCTime(int: Int32(ms))
                position = target
                pendingSeekTarget = target
                pendingSeekDate = Date()
            }
        } else if let player = avPlayer {
            let playing = player.rate > 0
            if isPlaying != playing { isPlaying = playing }
            let current = player.currentTime().seconds
            if current.isFinite, acceptsReportedPosition(current),
               abs(current - position) >= 0.45 {
                position = current
            }
            if let total = player.currentItem?.duration.seconds,
               total.isFinite, total > 0,
               abs(total - duration) >= 0.1 {
                duration = total
            }
        }
    }

    private func saveProgress(store: LibraryStore, force: Bool = true) {
        guard let request = currentRequest, position > 0 else { return }
        store.recordProgress(code: request.code, file: request.file,
                             position: position, duration: duration,
                             force: force)
    }

    /// 每秒采样累计传输字节增量估算下载速度，EMA 平滑。
    private func sampleSpeed() {
        let now = Date()
        guard let lastDate = speedSampleDate else {
            speedSampleDate = now
            captureSpeedBaseline()
            return
        }
        let elapsed = now.timeIntervalSince(lastDate)
        guard elapsed >= 0.9 else { return }
        speedSampleDate = now
        var raw: Double = 0
        if usesVLC {
            if let stats = vlcPlayer.media?.statistics {
                let read = Double(stats.readBytes)
                if let last = lastVLCReadBytes, read >= last {
                    raw = (read - last) / elapsed
                }
                lastVLCReadBytes = read
            }
        } else if let item = avPlayer?.currentItem,
                  let event = item.accessLog()?.events.last {
            let transferred = Double(event.numberOfBytesTransferred)
            if let last = lastTransferredBytes, transferred >= last {
                raw = (transferred - last) / elapsed
            } else if event.observedBitrate > 0 {
                raw = event.observedBitrate / 8
            }
            lastTransferredBytes = transferred
        }
        let clamped = raw.isFinite ? min(max(raw, 0), 300_000_000) : 0
        if clamped <= 0 {
            smoothedSpeed *= 0.4
            if smoothedSpeed < 512 { smoothedSpeed = 0 }
        } else if smoothedSpeed <= 0 {
            smoothedSpeed = clamped
        } else {
            smoothedSpeed = smoothedSpeed * 0.55 + clamped * 0.45
        }
        // 网速文本只显示到 KB/s 量级：变化不足 5% 不发布，
        // 避免播放页每秒整层玻璃控件重渲染。
        if abs(smoothedSpeed - downloadSpeedBytesPerSecond)
            > max(downloadSpeedBytesPerSecond * 0.05, 4096) {
            downloadSpeedBytesPerSecond = smoothedSpeed
        }
    }

    private func captureSpeedBaseline() {
        if usesVLC {
            if let stats = vlcPlayer.media?.statistics {
                lastVLCReadBytes = Double(stats.readBytes)
            }
        } else if let event = avPlayer?.currentItem?
            .accessLog()?.events.last {
            lastTransferredBytes = Double(event.numberOfBytesTransferred)
        }
    }

    private func resetSpeed() {
        smoothedSpeed = 0
        downloadSpeedBytesPerSecond = 0
        speedSampleDate = nil
        lastTransferredBytes = nil
        lastVLCReadBytes = nil
    }

    private func stopEngines() {
        timer?.invalidate()
        timer = nil
        statusCancellable?.cancel()
        statusCancellable = nil
        if let endObserver = endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        avPlayer?.pause()
        avPlayer = nil
        if usesVLC {
            vlcPlayer.stop()
            vlcPlayer.media = nil
        }
        usesVLC = false
        isPlaying = false
        position = 0
        duration = 0
        vlcResumeTarget = nil
        pendingSeekTarget = nil
        pendingSeekDate = nil
        resetSpeed()
    }

    /// 离开播放页：保存最后进度并释放播放器。
    func stop(store: LibraryStore) {
        generation += 1
        subtitleOffsetSeconds = 0
        refreshState()
        saveProgress(store: store)
        stopEngines()
        currentRequest = nil
    }
}

// MARK: - 外挂字幕全格式解析（标准格式走 PlayerSupport，其余在此补齐）

/// 支持 srt/ass/ssa/vtt（SubtitleParser）以及
/// sbv/sub（MicroDVD/SubViewer）/ttml/dfxp/smi/sami/lrc/mpl2，
/// 未知文本格式按 SRT 兜底解析。只取时间轴与纯文本。
enum SubtitleTextParser {
    static let extensions: Set<String> = [
        "srt", "ass", "ssa", "vtt", "sbv", "sub",
        "ttml", "dfxp", "smi", "sami", "lrc", "mpl2"
    ]

    static func parse(data: Data, fileName: String) -> [SubtitleCue] {
        let ext = (fileName as NSString).pathExtension.lowercased()
        var cues: [SubtitleCue] = []
        switch ext {
        case "srt", "ass", "ssa", "vtt":
            cues = SubtitleParser.parse(data: data, fileName: fileName)
        case "sbv":
            cues = parseSBV(SubtitleParser.decode(data))
        case "sub":
            let text = SubtitleParser.decode(data)
            cues = parseMicroDVD(text)
            if cues.isEmpty { cues = parseSBV(text) }
        case "ttml", "dfxp":
            cues = parseTTML(SubtitleParser.decode(data))
        case "smi", "sami":
            cues = parseSMI(SubtitleParser.decode(data))
        case "lrc":
            cues = parseLRC(SubtitleParser.decode(data))
        case "mpl2":
            cues = parseMPL2(SubtitleParser.decode(data))
        default:
            break
        }
        if cues.isEmpty {
            // 扩展名与实际内容不符时按 SRT/VTT 兜底。
            cues = SubtitleParser.parse(data: data,
                                        fileName: "subtitle.srt")
        }
        return cues.sorted { $0.start < $1.start }
    }

    // MARK: 各格式

    /// SBV / SubViewer：时间行 "h:mm:ss.mmm,h:mm:ss.mmm" + 文本块。
    private static func parseSBV(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        let blocks = text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("[") }
            guard let first = lines.first, lines.count > 1 else { continue }
            let parts = first.components(separatedBy: ",")
            guard parts.count == 2,
                  let start = timestamp(parts[0]),
                  let end = timestamp(parts[1]) else { continue }
            let body = clean(lines.dropFirst().joined(separator: "\n"))
            if !body.isEmpty {
                cues.append(SubtitleCue(start: start, end: end, text: body))
            }
        }
        return cues
    }

    /// MicroDVD .sub："{起始帧}{结束帧}文本"，按 25fps 换算。
    private static func parseMicroDVD(_ text: String) -> [SubtitleCue] {
        groups(pattern: "\\{(\\d+)\\}\\{(\\d+)\\}(.*)", in: text)
            .compactMap { match in
                guard let startFrame = Double(match[1]),
                      let endFrame = Double(match[2]) else { return nil }
                let body = clean(match[3]
                    .replacingOccurrences(of: "|", with: "\n"))
                guard !body.isEmpty else { return nil }
                return SubtitleCue(start: startFrame / 25,
                                   end: endFrame / 25, text: body)
            }
    }

    /// TTML/DFXP：<p begin=".." end="..">文本</p>（或 dur）。
    private static func parseTTML(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        let withEnd = groups(
            pattern: "<p[^>]*begin=\"([^\"]+)\"[^>]*end=\"([^\"]+)\"[^>]*>(.*?)</p>",
            in: text, dotAll: true)
        for match in withEnd {
            guard let start = timestamp(match[1]),
                  let end = timestamp(match[2]) else { continue }
            let body = clean(match[3])
            if !body.isEmpty {
                cues.append(SubtitleCue(start: start, end: end, text: body))
            }
        }
        if cues.isEmpty {
            let withDur = groups(
                pattern: "<p[^>]*begin=\"([^\"]+)\"[^>]*dur=\"([^\"]+)\"[^>]*>(.*?)</p>",
                in: text, dotAll: true)
            for match in withDur {
                guard let start = timestamp(match[1]),
                      let dur = timestamp(match[2]) else { continue }
                let body = clean(match[3])
                if !body.isEmpty {
                    cues.append(SubtitleCue(start: start,
                                            end: start + dur, text: body))
                }
            }
        }
        return cues
    }

    /// SAMI .smi：<SYNC Start=毫秒>文本，结束取下一条开始。
    private static func parseSMI(_ text: String) -> [SubtitleCue] {
        let matches = groups(
            pattern: "<SYNC[^>]*Start=(\\d+)[^>]*>(.*?)(?=<SYNC|</BODY|$)",
            in: text, dotAll: true)
        var entries: [(start: Double, text: String)] = []
        for match in matches {
            guard let ms = Double(match[1]) else { continue }
            entries.append((ms / 1000, clean(match[2])))
        }
        var cues: [SubtitleCue] = []
        for (index, entry) in entries.enumerated() {
            guard !entry.text.isEmpty else { continue }
            let end = index + 1 < entries.count
                ? entries[index + 1].start : entry.start + 4
            cues.append(SubtitleCue(start: entry.start,
                                    end: max(end, entry.start + 0.5),
                                    text: entry.text))
        }
        return cues
    }

    /// LRC：[mm:ss.xx]文本，结束取下一条开始。
    private static func parseLRC(_ text: String) -> [SubtitleCue] {
        var entries: [(start: Double, text: String)] = []
        for line in text.components(separatedBy: .newlines) {
            let matches = groups(
                pattern: "\\[(\\d+):(\\d+(?:\\.\\d+)?)\\](.*)", in: line)
            guard let match = matches.first,
                  let minutes = Double(match[1]),
                  let seconds = Double(match[2]) else { continue }
            var body = match[3]
            // 一行多个时间标签时取最后一段文本。
            if let lastBracket = body.range(of: "]", options: .backwards) {
                body = String(body[lastBracket.upperBound...])
            }
            entries.append((minutes * 60 + seconds, clean(body)))
        }
        entries.sort { $0.start < $1.start }
        var cues: [SubtitleCue] = []
        for (index, entry) in entries.enumerated() {
            guard !entry.text.isEmpty else { continue }
            let end = index + 1 < entries.count
                ? entries[index + 1].start : entry.start + 4
            cues.append(SubtitleCue(start: entry.start,
                                    end: max(end, entry.start + 0.5),
                                    text: entry.text))
        }
        return cues
    }

    /// MPL2：[起始分秒][结束分秒]文本。
    private static func parseMPL2(_ text: String) -> [SubtitleCue] {
        groups(pattern: "\\[(\\d+)\\]\\[(\\d+)\\](.*)", in: text)
            .compactMap { match in
                guard let start = Double(match[1]),
                      let end = Double(match[2]) else { return nil }
                let body = clean(match[3]
                    .replacingOccurrences(of: "|", with: "\n"))
                guard !body.isEmpty else { return nil }
                return SubtitleCue(start: start / 10, end: end / 10,
                                   text: body)
            }
    }

    // MARK: 工具

    /// "1:02:03.456" / "02:03.456" / "12.5s" / "500ms" -> 秒。
    private static func timestamp(_ raw: String) -> Double? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.hasSuffix("ms") {
            return Double(text.dropLast(2)).map { $0 / 1000 }
        }
        if text.hasSuffix("s") {
            return Double(text.dropLast())
        }
        text = text.replacingOccurrences(of: ",", with: ".")
        let parts = text.split(separator: ":").map(String.init)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let values = parts.map { Double($0) }
        guard values.allSatisfy({ $0 != nil }) else { return nil }
        let numbers = values.compactMap { $0 }
        return numbers.count == 3
            ? numbers[0] * 3600 + numbers[1] * 60 + numbers[2]
            : numbers[0] * 60 + numbers[1]
    }

    private static func clean(_ raw: String) -> String {
        var text = raw
        for (entity, replacement) in [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"),
            ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'")
        ] {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        text = replace(pattern: "<br[^>]*>", in: text, with: "\n")
        text = replace(pattern: "<[^>]+>", in: text, with: "")
        text = replace(pattern: "\\{[^}]*\\}", in: text, with: "")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replace(pattern: String, in text: String,
                                with template: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        return regex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text),
            withTemplate: template)
    }

    /// 返回全部匹配的捕获组（[0] 为整段匹配）。
    private static func groups(pattern: String, in text: String,
                               dotAll: Bool = false) -> [[String]] {
        var options: NSRegularExpression.Options = [.caseInsensitive]
        if dotAll { options.insert(.dotMatchesLineSeparators) }
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: options) else { return [] }
        let nsText = text as NSString
        return regex.matches(
            in: text, range: NSRange(location: 0, length: nsText.length)
        ).map { match in
            (0..<match.numberOfRanges).map { index in
                let range = match.range(at: index)
                return range.location == NSNotFound
                    ? "" : nsText.substring(with: range)
            }
        }
    }
}

// MARK: - 容器 VC（状态栏/方向的最简决定链）

/// 全屏容器：状态栏隐藏只由本 VC 决定
/// （prefersStatusBarHidden=true、child=nil、呈现捕获
/// 状态栏外观），方向由 AppDelegate.orientationLock +
/// 本 VC supportedInterfaceOrientations 决定，系统原生旋转
/// 跟随手机。MPVolumeView 在可见层级抑制系统音量 HUD
/// （触摸穿透，不挡按键），音量反馈用自绘指示。
final class PlayerContainerViewController: UIViewController {
    private let hosting: UIHostingController<AnyView>
    private let volumeView = SystemVolumeControl.makeView()
    private var didInitialOrientationSync = false

    init(rootView: AnyView) {
        hosting = UIHostingController(rootView: rootView)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        modalTransitionStyle = .crossDissolve
        modalPresentationCapturesStatusBarAppearance = true
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        AppDelegate.orientationLock
    }
    override var shouldAutorotate: Bool { true }
    override var prefersStatusBarHidden: Bool { true }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation {
        .fade
    }
    // 不委托子 VC：决定权只在容器，hosting 的默认偏好不介入。
    override var childForStatusBarHidden: UIViewController? { nil }
    override var childForStatusBarStyle: UIViewController? { nil }
    override var childForHomeIndicatorAutoHidden: UIViewController? { nil }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        .all
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        addChild(hosting)
        hosting.view.backgroundColor = .black
        hosting.view.frame = view.bounds
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(hosting.view)
        hosting.didMove(toParent: self)
        view.addSubview(volumeView)
        layoutVolumeView()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 状态栏由本容器唯一负责隐藏。呈现完成后再通知 UIKit
        // 刷新一次，避免横屏全屏呈现时沿用 presenting VC 的外观。
        setNeedsStatusBarAppearanceUpdate()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.setNeedsStatusBarAppearanceUpdate()
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
            #if DEBUG
            let manager = self.view.window?.windowScene?.statusBarManager
            print("[PlayerImmersive] statusBarHidden=\(manager?.isStatusBarHidden ?? false), frame=\(String(describing: manager?.statusBarFrame)), bounds=\(self.view.bounds), safeArea=\(self.view.safeAreaInsets)")
            #endif
        }
        SystemVolumeControl.activateAudioSession()
        layoutVolumeView()
        // 起播方向同步只做一次（导入字幕等子呈现返回不重复，
        // 否则会重复请求方向）。
        guard !didInitialOrientationSync else { return }
        didInitialOrientationSync = true
        if PlayerView.followDeviceOrientation {
            AppDelegate.orientationLock = .allButUpsideDown
            refreshSupportedOrientations()
            if let landscape = PlayerView.deviceLandscape() {
                requestOrientation(mask(landscape: landscape),
                                   retry: true)
            }
        } else {
            let target = mask(landscape: true)
            AppDelegate.orientationLock = target
            refreshSupportedOrientations()
            requestOrientation(target, retry: true)
        }
    }

    override func viewWillTransition(
        to size: CGSize,
        with coordinator: UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        // 轻微淡入淡出掩盖系统旋转，不做视图旋转动画。
        UIView.animate(withDuration: 0.15) { self.hosting.view.alpha = 0.85 }
        coordinator.animate(alongsideTransition: { _ in
            self.layoutVolumeView()
        }, completion: { _ in
            UIView.animate(withDuration: 0.15) {
                self.hosting.view.alpha = 1
            }
            self.view.setNeedsLayout()
            self.hosting.view.setNeedsLayout()
            self.view.layoutIfNeeded()
            self.hosting.view.layoutIfNeeded()
            self.layoutVolumeView()
            self.setNeedsStatusBarAppearanceUpdate()
            #if DEBUG
            let manager = self.view.window?.windowScene?.statusBarManager
            print("[PlayerImmersive] transition statusBarHidden=\(manager?.isStatusBarHidden ?? false), bounds=\(self.view.bounds), safeArea=\(self.view.safeAreaInsets)")
            #endif
        })
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutVolumeView()
    }

    private func layoutVolumeView() {
        guard view.bounds.width > 0 else { return }
        volumeView.frame = CGRect(x: 0, y: 0, width: 160, height: 40)
        volumeView.alpha = 1
        volumeView.isHidden = false
        volumeView.isUserInteractionEnabled = false
        if volumeView.superview === view {
            view.bringSubviewToFront(volumeView)
        }
    }

    // MARK: 方向

    /// 目标横竖对应的单一方向掩码（设备 landscapeLeft
    /// 对应界面 landscapeRight，左右横握不颠倒）。
    private func mask(landscape: Bool) -> UIInterfaceOrientationMask {
        guard landscape else { return .portrait }
        return UIDevice.current.orientation == .landscapeRight
            ? .landscapeLeft : .landscapeRight
    }

    private func refreshSupportedOrientations() {
        // 整条链都刷新：自身、呈现链、窗口根及其子 VC
        // （LiveContainer 宿主的容器 VC 也在其中），任一层
        // 缓存旧方向掩码都会让系统拒绝旋转请求。
        var chain: [UIViewController] = [self]
        var presenter = presentingViewController
        while let vc = presenter {
            chain.append(vc)
            presenter = vc.presentingViewController
        }
        if let root = view.window?.rootViewController {
            var stack = [root]
            while let vc = stack.popLast() {
                chain.append(vc)
                stack.append(contentsOf: vc.children)
                if let presented = vc.presentedViewController {
                    stack.append(presented)
                }
            }
        }
        for vc in chain {
            vc.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    private func requestOrientation(
        _ target: UIInterfaceOrientationMask, retry: Bool
    ) {
        guard let scene = view.window?.windowScene else { return }
        scene.requestGeometryUpdate(
            .iOS(interfaceOrientations: target)
        ) { [weak self, weak scene] error in
            guard let self, let scene else { return }
            #if DEBUG
            print("[PlayerOrientation] request failed: \(error.localizedDescription)")
            #endif

            // 几何请求失败时仅重试一次；不再通过 KVC 强改设备方向。
            // 旋转是否成功由 UIWindowScene / UIKit 完成并回调布局周期。
            guard retry else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                self.refreshSupportedOrientations()
                scene.requestGeometryUpdate(
                    .iOS(interfaceOrientations: target)
                ) { retryError in
                    #if DEBUG
                    print("[PlayerOrientation] retry failed: \(retryError.localizedDescription)")
                    #endif
                }
            }
        }
    }

}

// MARK: - 全屏呈现修饰器

/// `playerCover(item:store:)`：UIKit 全屏模态呈现播放器
/// 容器（状态栏/方向决定链最简），退出恢复主界面竖屏锁
/// 与状态栏。呈现期间 store.isPlayerPresented 让根视图
/// 同步隐藏状态栏，双保险。
struct PlayerCoverModifier: ViewModifier {
    @Binding var request: PlaybackRequest?
    let store: LibraryStore
    @State private var container: PlayerContainerViewController?

    func body(content: Content) -> some View {
        content.onChange(of: request?.id) { _ in
            if let playback = request, container == nil {
                present(playback)
            }
        }
    }

    private func present(_ playback: PlaybackRequest) {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(
                where: { $0.activationState == .foregroundActive })
                ?? scenes.first,
              let root = scene.windows.first(where: { $0.isKeyWindow })?
                .rootViewController
                ?? scene.windows.first?.rootViewController
        else {
            request = nil
            return
        }
        var top = root
        while let presented = top.presentedViewController {
            top = presented
        }
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        AppDelegate.orientationLock = .allButUpsideDown
        SystemVolumeControl.activateAudioSession()
        let container = PlayerContainerViewController(
            rootView: AnyView(
                PlayerView(request: playback, onClose: { dismiss() })
                    .environmentObject(store)))
        self.container = container
        store.isPlayerPresented = true
        top.present(container, animated: true) {
            // 全屏播放器接管状态栏外观后再次请求 UIKit 刷新。
            container.setNeedsStatusBarAppearanceUpdate()
            container.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    private func dismiss() {
        // 退出立即响应：先启动 dismiss 与竖屏几何请求，
        // 音频会话释放延后异步，不阻塞退出动画。
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
        AppDelegate.orientationLock = .portrait
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            SystemVolumeControl.deactivateAudioSession()
        }
        guard let container = container else {
            request = nil
            store.isPlayerPresented = false
            return
        }
        container.setNeedsUpdateOfSupportedInterfaceOrientations()
        container.presentingViewController?
            .setNeedsUpdateOfSupportedInterfaceOrientations()
        let scene = container.view.window?.windowScene
        let presenting = container.presentingViewController
        // 竖屏请求与 dismiss 同步发出，不等动画完成回调，
        // 避免退出后还横屏停留一拍才转回。
        scene?.requestGeometryUpdate(
            .iOS(interfaceOrientations: .portrait)) { _ in }
        container.dismiss(animated: true) {
            self.container = nil
            self.request = nil
            self.store.isPlayerPresented = false
            // 退出全屏后让呈现方重新接管状态栏外观并刷新。
            presenting?.setNeedsStatusBarAppearanceUpdate()
            presenting?.setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
    }
}

extension View {
    func playerCover(item: Binding<PlaybackRequest?>,
                     store: LibraryStore) -> some View {
        modifier(PlayerCoverModifier(request: item, store: store))
    }
}
