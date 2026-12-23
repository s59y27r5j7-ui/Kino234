import SwiftUI
import UIKit
import AVFoundation
import MediaPlayer
import VLCKit

// MARK: - 清晰度（115 转码 m3u8）

/// 一个可选清晰度。原画 = 原始文件直链；其余为 115 转码
/// HLS 分档；ISO 另有「内置原画」= 应用内解析 ISO 主片流
/// 本地代理播放（见 ISOPlayback.swift），同样无 HLS 地址，
/// 用 isISOBuiltIn 与原画直链区分，ISO 绝不走原画直链。
struct PlaybackQuality: Identifiable, Equatable {
    /// "original" / "iso-built-in" 或转码分档标识（分辨率/码率）。
    let id: String
    let label: String
    /// 转码 HLS 地址；原画/内置原画为 nil。
    let hlsURL: URL?
    /// 转码码率（bps），分档排序用；原画为 0。
    var bandwidth: Int = 0
    /// ISO 内置播放源（解析主片流原画播放）。
    var isISOBuiltIn: Bool = false

    static let original = PlaybackQuality(id: "original", label: "原画", hlsURL: nil)
    static let isoBuiltIn = PlaybackQuality(
        id: "iso-built-in", label: "内置原画", hlsURL: nil,
        isISOBuiltIn: true)
    var isOriginal: Bool { hlsURL == nil && !isISOBuiltIn }
}

/// 拉取 115 转码清晰度列表。
/// 接口：GET https://115.com/api/video/m3u8/{pickcode}.m3u8（网页 Cookie），
/// 返回 master playlist，含各分档 BANDWIDTH / RESOLUTION 与子 playlist 地址
/// （p115client 的 fs_video_m3u8、115 网页播放器同款）。
/// 拉不到/未转码时返回空数组，播放页只显示「原画」。
enum TranscodeQualityFetcher {
    static func fetch(pickcode: String, cookie: String?) async -> [PlaybackQuality] {
        guard !pickcode.isEmpty,
              let url = URL(string: "https://115.com/api/video/m3u8/\(pickcode).m3u8")
        else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(Pan115Client.userAgent, forHTTPHeaderField: "User-Agent")
        if let cookie, !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let text = String(data: data, encoding: .utf8),
              text.contains("#EXTM3U")
        else { return [] }
        return parseMasterPlaylist(text, baseURL: url)
    }

    static func parseMasterPlaylist(_ text: String, baseURL: URL) -> [PlaybackQuality] {
        var qualities: [PlaybackQuality] = []
        var pendingBandwidth: Int?
        var pendingResolution: String?
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                pendingBandwidth = intAttribute("BANDWIDTH", in: line)
                pendingResolution = stringAttribute("RESOLUTION", in: line)
            } else if !line.isEmpty, !line.hasPrefix("#"),
                      let bandwidth = pendingBandwidth {
                if let variantURL = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                    let height = pendingResolution?
                        .split(separator: "x").last.flatMap { Int($0) }
                    let label: String
                    if let height, height > 0 {
                        label = "\(height)P"
                    } else {
                        label = "\(max(bandwidth / 1000, 1))Kbps"
                    }
                    qualities.append(PlaybackQuality(
                        id: "hls-\(bandwidth)-\(height ?? 0)",
                        label: label,
                        hlsURL: variantURL,
                        bandwidth: bandwidth
                    ))
                }
                pendingBandwidth = nil
                pendingResolution = nil
            }
        }
        // 高清在前；同标签去重（保留码率最高的一档，已按码率降序）。
        let sorted = qualities.sorted { $0.bandwidth > $1.bandwidth }
        var seen = Set<String>()
        return sorted.filter { seen.insert($0.label).inserted }
    }

    private static func stringAttribute(_ name: String, in line: String) -> String? {
        guard let range = line.range(of: "\(name)=") else { return nil }
        let rest = line[range.upperBound...]
        let value = rest.prefix { $0 != "," && $0 != "\"" }
        return value.isEmpty ? nil : String(value)
    }

    private static func intAttribute(_ name: String, in line: String) -> Int? {
        stringAttribute(name, in: line).flatMap { Int($0) }
    }
}

// MARK: - 外挂字幕

/// 一条字幕（时间轴 + 文本）。
struct SubtitleCue: Equatable {
    let start: Double
    let end: Double
    let text: String
}

/// 一个可挂载的外挂字幕文件（115 同目录或文件 App 导入）。
struct ExternalSubtitle: Identifiable, Equatable {
    let id: String
    let name: String
    /// 115 文件 pickcode（同目录字幕）；导入字幕为 nil。
    let pickcode: String?
    /// 导入字幕的本地数据；115 字幕播放时按 pickcode 下载。
    let localData: Data?
}

/// SRT / VTT / ASS / SSA 字幕解析（只取时间轴与纯文本，ASS 样式忽略）。
/// 解析结果由播放页自绘覆盖显示，AVPlayer 与 VLC 双引擎通用；
/// 内嵌字幕轨则走各引擎原生选择（VLC spu / AVPlayer legible）。
enum SubtitleParser {
    static let extensions: Set<String> = ["srt", "ass", "ssa", "vtt"]

    static func decode(_ data: Data) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        // 中文字幕常见 GB18030 编码。
        let gb = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let text = String(data: data, encoding: gb) { return text }
        return String(decoding: data, as: UTF8.self)
    }

    static func parse(data: Data, fileName: String) -> [SubtitleCue] {
        let text = decode(data)
        let ext = (fileName as NSString).pathExtension.lowercased()
        let cues: [SubtitleCue]
        switch ext {
        case "ass", "ssa": cues = parseASS(text)
        default: cues = parseSRTOrVTT(text)
        }
        return cues.sorted { $0.start < $1.start }
    }

    /// 当前时间应显示的字幕文本（无则 nil）。
    static func cueText(at position: Double, in cues: [SubtitleCue]) -> String? {
        // 二分查找最后一个 start <= position 的 cue。
        var low = 0, high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].start <= position { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { return nil }
        let cue = cues[low - 1]
        return position <= cue.end ? cue.text : nil
    }

    private static func parseSRTOrVTT(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        let blocks = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") })
            else { continue }
            let parts = lines[timingIndex].components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1])
            else { continue }
            let body = lines[(timingIndex + 1)...]
                .joined(separator: "\n")
            let cleaned = stripTags(body)
            if !cleaned.isEmpty {
                cues.append(SubtitleCue(start: start, end: end, text: cleaned))
            }
        }
        return cues
    }

    private static func parseASS(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var formatFields: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Format:") {
                formatFields = line.dropFirst("Format:".count)
                    .components(separatedBy: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            } else if line.hasPrefix("Dialogue:") {
                let payload = String(line.dropFirst("Dialogue:".count))
                // Text 字段本身可含逗号，按 Format 字段数切分、余下归 Text。
                let fieldCount = max(formatFields.count, 10)
                let parts = payload.split(
                    separator: ",", maxSplits: fieldCount - 1,
                    omittingEmptySubsequences: false).map(String.init)
                func field(_ name: String, fallback: Int) -> String? {
                    if let index = formatFields.firstIndex(of: name),
                       index < parts.count {
                        return parts[index]
                    }
                    return fallback < parts.count ? parts[fallback] : nil
                }
                guard let startText = field("start", fallback: 1),
                      let endText = field("end", fallback: 2),
                      let body = field("text", fallback: 9),
                      let start = parseTimestamp(startText),
                      let end = parseTimestamp(endText)
                else { continue }
                let cleaned = stripTags(
                    body.replacingOccurrences(of: "\\N", with: "\n")
                        .replacingOccurrences(of: "\\n", with: "\n"))
                if !cleaned.isEmpty {
                    cues.append(SubtitleCue(start: start, end: end, text: cleaned))
                }
            }
        }
        return cues
    }

    /// "00:01:23,456" / "01:23.456" / ASS "0:01:23.45" -> 秒。
    private static func parseTimestamp(_ raw: String) -> Double? {
        let text = raw.trimmingCharacters(in: .whitespaces)
            .components(separatedBy: " ").first ?? ""
        let normalized = text.replacingOccurrences(of: ",", with: ".")
        let parts = normalized.split(separator: ":").map(String.init)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let numbers = parts.map { Double($0) }
        guard numbers.allSatisfy({ $0 != nil }) else { return nil }
        let values = numbers.compactMap { $0 }
        return values.count == 3
            ? values[0] * 3600 + values[1] * 60 + values[2]
            : values[0] * 60 + values[1]
    }

    private static func stripTags(_ text: String) -> String {
        var result = text
        // ASS 覆盖标签 {\...} 与 HTML 标签 <...>。
        for pattern in ["\\{[^}]*\\}", "<[^>]+>"] {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                result = regex.stringByReplacingMatches(
                    in: result,
                    range: NSRange(result.startIndex..., in: result),
                    withTemplate: "")
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 视频画面容器

/// AVPlayer 画面（AVPlayerLayer，无系统控制条，控制层由播放页自绘）。
struct AVPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    /// 画幅填满时用 resizeAspectFill 裁切（图层 bounds 不变，
    /// 内嵌字幕仍渲染在屏幕内）；否则完整显示留黑边。
    var fillScreen: Bool = false

    func makeUIView(context: Context) -> PlayerLayerUIView {
        let view = PlayerLayerUIView()
        view.backgroundColor = .black
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.contentMode = .scaleAspectFit
        view.playerLayer.player = player
        view.playerLayer.videoGravity = fillScreen
            ? .resizeAspectFill : .resizeAspect
        return view
    }

    func updateUIView(_ uiView: PlayerLayerUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        let gravity: AVLayerVideoGravity = fillScreen
            ? .resizeAspectFill : .resizeAspect
        if uiView.playerLayer.videoGravity != gravity {
            uiView.playerLayer.videoGravity = gravity
        }
    }

    final class PlayerLayerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        override func layoutSubviews() {
            super.layoutSubviews()
            // 横竖屏切换 bounds 交换后图层立即同步铺满，
            // 不停留在旧方向尺寸缩小居中留大黑边。
            playerLayer.frame = bounds
        }
    }
}

/// VLC 视频画面容器。
///
/// 跟随方向切换不同步的根源：VLCKit 把 OpenGL 视频子视图
/// 加进 drawable 时按当时 bounds 定尺寸且不设 autoresizing，
/// 横竖屏切换容器 bounds 宽高交换后子视图仍停留在旧方向
/// 尺寸，画面缩小居中、两侧大黑边（用户截图）。容器在
/// layoutSubviews / didAddSubview 时强制所有子视图 frame
/// 同步为当前 bounds 并设 flexible 宽高，切换即时铺满。
struct VLCVideoView: UIViewRepresentable {
    let mediaPlayer: VLCMediaPlayer
    /// 画幅填满：容器内把 VLC 子视图按视频比例放大到覆盖
    /// 屏幕并居中裁切。不用 SwiftUI scaleEffect 放大 OpenGL
    /// 层（逐帧离屏合成、全屏填满时卡顿），也不做上移
    /// offset（画面整体偏上）。
    var fillScreen: Bool = false
    /// 视频宽高比（宽/高），0 表示未知（未知时不放大）。
    var videoAspect: CGFloat = 0

    func makeUIView(context: Context) -> VLCContainerView {
        let view = VLCContainerView()
        view.backgroundColor = .black
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.contentMode = .scaleAspectFit
        view.clipsToBounds = true
        view.fillScreen = fillScreen
        view.videoAspect = videoAspect
        mediaPlayer.drawable = view
        return view
    }

    func updateUIView(_ uiView: VLCContainerView, context: Context) {
        if mediaPlayer.drawable as? UIView !== uiView {
            mediaPlayer.drawable = uiView
        }
        // 只在填满状态/视频比例真正变化时才重布局。播放进度
        // 等高频 SwiftUI 更新不再强制 layoutIfNeeded，避免
        // 每帧重布局 OpenGL 子视图造成卡顿。
        if uiView.fillScreen != fillScreen
            || uiView.videoAspect != videoAspect {
            uiView.fillScreen = fillScreen
            uiView.videoAspect = videoAspect
            uiView.setNeedsLayout()
        }
    }

    final class VLCContainerView: UIView {
        var fillScreen = false
        var videoAspect: CGFloat = 0

        /// 子视图目标 frame：完整显示时等于 bounds；填满时
        /// 按视频比例放大到覆盖 bounds，上下左右对称居中
        /// 裁切（容器 clipsToBounds），画面不偏上不偏下。
        private var targetFrame: CGRect {
            guard fillScreen, videoAspect > 0,
                  bounds.width > 0, bounds.height > 0 else {
                return bounds
            }
            let boundsAspect = bounds.width / bounds.height
            var size = bounds.size
            if videoAspect > boundsAspect {
                size.width = bounds.height * videoAspect
            } else {
                size.height = bounds.width / videoAspect
            }
            return CGRect(
                x: (bounds.width - size.width) / 2,
                y: (bounds.height - size.height) / 2,
                width: size.width, height: size.height)
        }

        override func didAddSubview(_ subview: UIView) {
            super.didAddSubview(subview)
            subview.frame = targetFrame
            subview.autoresizingMask = []
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let target = targetFrame
            for subview in subviews {
                // frame 没变就不动子视图：不 setNeedsDisplay、
                // 不 setNeedsLayout，GL 层照常出帧不被打断。
                if subview.frame != target {
                    subview.frame = target
                }
                if !subview.autoresizingMask.isEmpty {
                    subview.autoresizingMask = []
                }
            }
        }
    }
}

/// 系统音量控制与系统 HUD 抑制。
///
/// 抑制屡次失效的根源（真机截图：横屏仍出系统竖向音量条）：
/// 1. 全工程从未设置 AVAudioSession 类别并激活——默认
///    soloAmbient 下实体音量键调的是铃声音量，系统照常弹
///    自带 HUD，MPVolumeView 抑制的是媒体音量 HUD，压不住；
/// 2. MPVolumeView 此前 isUserInteractionEnabled=false 又
///    放在根视图层级，系统可能判定它不是「可用的可见音量
///    控件」。
/// 3. 但把它改成可交互并置顶贴顶部条带后，它成了隐形
///    音量滑杆盖在顶栏上：用户点顶栏返回/设置，触摸被
///    滑杆吃掉变成调音量（真机反馈「点右上角返回变成
///    增加音量」）。按键必须优先于它。
///
/// 修法（多重保险，缺一不可）：
/// - 呈现播放时 AVAudioSession 设 .playback 并 setActive(true)，
///   实体键改为调媒体音量；退出播放 setActive(false) 交还；
/// - MPVolumeView 由容器 VC 加到其视图层级，alpha=1、
///   isHidden=false、showsVolumeSlider=true、真实尺寸
///   完整落在屏幕内，滑杆轨道/滑块图全透明做到看不见；
///   但 hitTest 恒返回 nil 且 isUserInteractionEnabled=false，
///   触摸全部穿透到下面的按键/手势层，绝不拦截顶栏点击。
///   它只靠「在可见层级内」抑制系统 HUD，不需要吃触摸；
///   手势调音量是程序化改其滑杆 value，不受穿透影响。
/// 原生系统旋转下方向恒正确，只出自绘音量指示。
/// 手势调音量取其滑杆。
enum SystemVolumeControl {
    /// 触摸穿透的 MPVolumeView：留在可见层级抑制系统 HUD，
    /// 但 hitTest 恒 nil，顶栏按键点击不会被隐形滑杆吃掉。
    final class PassThroughVolumeView: MPVolumeView {
        override func hitTest(_ point: CGPoint,
                              with event: UIEvent?) -> UIView? {
            nil
        }
        override func point(inside point: CGPoint,
                            with event: UIEvent?) -> Bool {
            false
        }
    }

    /// 造一个「真可见但全透明、触摸穿透」的 MPVolumeView。
    static func makeView() -> MPVolumeView {
        let view = PassThroughVolumeView(
            frame: CGRect(x: 0, y: 0, width: 160, height: 40))
        // alpha=1、不能 hidden，系统才判定它是可见音量控件
        // 并抑制自带 HUD；靠透明滑杆图做到看不见。
        // 触摸必须穿透：可交互置顶时它会盖住顶栏按键，
        // 点返回/设置变成拖隐形滑杆调音量。
        view.alpha = 1
        view.isHidden = false
        view.backgroundColor = .clear
        view.isOpaque = false
        view.showsVolumeSlider = true
        view.showsRouteButton = false
        view.isUserInteractionEnabled = false
        view.clipsToBounds = false
        let clear = transparentImage()
        view.setMinimumVolumeSliderImage(clear, for: .normal)
        view.setMinimumVolumeSliderImage(clear, for: .highlighted)
        view.setMaximumVolumeSliderImage(clear, for: .normal)
        view.setMaximumVolumeSliderImage(clear, for: .highlighted)
        view.setVolumeThumbImage(clear, for: .normal)
        view.setVolumeThumbImage(clear, for: .highlighted)
        return view
    }

    private static func transparentImage() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1))
            .image { _ in }
    }

    /// 找到 MPVolumeView 内部滑杆并设置音量（0~1）。
    static func setVolume(_ value: Float, in windows: [UIWindow]) {
        func findSlider(in view: UIView) -> UISlider? {
            if let slider = view as? UISlider, view.superview is MPVolumeView {
                return slider
            }
            for subview in view.subviews {
                if let found = findSlider(in: subview) { return found }
            }
            return nil
        }
        for window in windows {
            if let slider = findSlider(in: window) {
                slider.value = min(max(value, 0), 1)
                return
            }
        }
    }

    /// 呈现播放时激活媒体音频会话：类别 .playback 后实体
    /// 音量键调媒体音量（而非铃声），MPVolumeView 抑制
    /// 系统 HUD 才成立；同时静音开关下也能出声（视频播放
    /// 的标准行为）。
    static func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
    }

    /// 退出播放交还音频会话，让其它 App 恢复播放。
    static func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }

    static func currentVolume() -> Float {
        AVAudioSession.sharedInstance().outputVolume
    }
}
