import Foundation
import AVFoundation
import CoreImage
import UIKit
import VLCKit

/// 视频帧截取：115 生成封面读不到/太小时的最后一路兜底。
/// 只由用户手动点「从 115 读取封面」触发（同一次点击内），
/// 不自动批量跑。用 AVAssetImageGenerator 从直链/转码 HLS
/// 截一帧转 JPEG；mkv 等 AVAsset 不支持的容器由调用方改走
/// 115 转码 HLS 地址再截；AV 路线全失败后走 VLCKit 快照
/// 兜底（captureJPEGWithVLC，API 已查证，见该函数注释），
/// 救 mkv/iso 无转码、特殊编码等 AVAsset 打不开的文件。
///
/// 成功率兜底（有的能截有的不能，多为下面几类）：
/// - 容差 1s 在远程流上找不到可解帧 → 阶梯放宽 5s/10s；
/// - 候选时间点落在片头黑帧/转场 → 扩充到 8 个时间点
///   （含 50%/75% 靠后位置），黑帧判定只跳近纯黑，
///   全暗时返回最亮一帧而不是失败；
/// - 时长读不到（HLS/直链元数据不全）→ 不整路失败，
///   改试固定时间点；
/// - isPlayable 为 false 但有视频轨（部分 HLS）→ 照样试；
/// - 单个时间点生成挂起 → 逐点超时并 cancelAllCGImage
///   Generation 真正打断，不被一个坏点拖死整路
///   （async image(at:) 不响应任务取消，旧版整体超时
///   任务组会一直等它，等于没超时）。
enum VideoFrameCapture {
    enum CaptureError: LocalizedError {
        case notPlayable
        case noVideoTrack
        case timeout
        case encodeFailed
        case generationFailed(String)

        var errorDescription: String? {
            switch self {
            case .notPlayable:
                return "该地址 AVAsset 无法解析（容器/编码不支持）"
            case .noVideoTrack:
                return "该地址没有视频轨"
            case .timeout:
                return "截帧超时（网络拉流太慢）"
            case .encodeFailed:
                return "截到的帧转 JPEG 失败"
            case .generationFailed(let detail):
                return detail
            }
        }
    }

    /// 从视频地址截一帧高清 JPEG。headers 带直链绑定的 UA 与
    /// Cookie（与播放页 AVPlayer 同款）。timeout 为整路预算，
    /// 调用方按路线（直链/重试/HLS 各档）分配。
    static func captureJPEG(url: URL,
                            headers: [String: String],
                            timeout: TimeInterval = 60) async throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        // 115 转码 HLS 分片可能查 Referer，与封面下载同款补上；
        // UA/Cookie 由调用方传入（与播放页同款）。
        var allHeaders = headers
        if allHeaders["Referer"] == nil {
            allHeaders["Referer"] = "https://115.com/"
        }
        // HLS（master 或 variant）走 AVPlayer 视频输出截帧：
        // AVAssetImageGenerator 对 HLS 的 loadTracks 常返回空轨
        // （真机实测 2160P/1080P 分档均报「没有视频轨」），
        // 播放器管线能播就能出帧。失败再落回 generator 路。
        if url.pathExtension.lowercased() == "m3u8"
            || url.absoluteString.contains(".m3u8") {
            do {
                return try await captureJPEGViaPlayerOutput(
                    url: url, headers: allHeaders,
                    deadline: deadline)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if deadline.timeIntervalSinceNow <= 5 {
                    throw error
                }
                // 落回下方 generator 路再试（剩余预算内）。
            }
        }
        let asset = AVURLAsset(
            url: url,
            options: ["AVURLAssetHTTPHeaderFieldsKey": allHeaders])

        // isPlayable 读不到/false 不直接判死：部分 HLS 元数据
        // 不全时 isPlayable 为 false 但视频轨可截。先看视频轨，
        // 没轨才按不可解析报；loadTracks 的真实错误不吞，
        // 带进提示方便截图定位（鉴权/网络/解析）。
        var loadError: Error?
        var videoTracks: [AVAssetTrack] = []
        do {
            videoTracks = try await asset.loadTracks(
                withMediaType: .video)
        } catch {
            loadError = error
        }
        if videoTracks.isEmpty {
            // 再等 tracks 属性整体加载后重试一次（HLS 元数据
            // 异步到达，首次查询可能抢跑返回空）。
            _ = try? await asset.load(.tracks)
            videoTracks = (try? await asset.loadTracks(
                withMediaType: .video)) ?? []
        }
        guard !videoTracks.isEmpty else {
            if let loadError {
                throw CaptureError.generationFailed(
                    "视频轨加载失败：" + describe(loadError))
            }
            let playable = (try? await asset.load(.isPlayable)) ?? false
            throw playable ? CaptureError.noVideoTrack
                : CaptureError.notPlayable
        }
        // 时长读不到不整路失败：固定时间点照样能截。
        let duration = try? await asset.load(.duration)
        let seconds = duration.map { CMTimeGetSeconds($0) } ?? .nan

        var lastError: Error?
        // 容差阶梯：1s 精确（避转场/运动模糊）→ 5s → 10s。
        // 放宽只在上一档全部时间点都生成失败时才走；只要
        // 截到过任何一帧（哪怕暗）就在该档内返回，不降级。
        for (level, tolerance) in [1.0, 5.0, 10.0].enumerated() {
            let candidates = candidateSeconds(duration: seconds)
            // 放宽档只重试前几个优先时间点，控制总耗时。
            let points = level == 0 ? candidates
                : Array(candidates.prefix(4))
            var brightest: (image: CGImage, luminance: Double)?
            for candidate in points {
                if Task.isCancelled { throw CancellationError() }
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 3 else {
                    throw lastError ?? CaptureError.timeout
                }
                let generator = makeGenerator(
                    asset: asset, tolerance: tolerance)
                do {
                    let image = try await generateImage(
                        generator: generator,
                        at: candidate,
                        timeout: min(25, remaining))
                    let luminance = averageLuminance(of: image)
                    if brightest == nil
                        || luminance > brightest!.luminance {
                        brightest = (image, luminance)
                    }
                    // 只跳近纯黑（片头/转场）；暗场戏保留，
                    // 此前 0.03 阈值会把正常暗场全跳掉。
                    if luminance > 0.008 {
                        return try jpegData(from: image)
                    }
                } catch {
                    lastError = error
                }
            }
            if let brightest {
                return try jpegData(from: brightest.image)
            }
            if deadline.timeIntervalSinceNow <= 3 { break }
        }
        throw lastError ?? CaptureError.notPlayable
    }

    /// HLS 截帧：AVPlayer + AVPlayerItemVideoOutput 取帧。
    /// master playlist 交给 AVAsset 自己选 variant（不手动
    /// 拼分片地址）；variant 地址同理。静音播放、逐候选点
    /// seek 后等新像素缓冲落地再拷帧，黑帧跳过、全暗取最亮。
    @MainActor
    private static func captureJPEGViaPlayerOutput(
        url: URL, headers: [String: String],
        deadline: Date) async throws -> Data {
        let asset = AVURLAsset(
            url: url,
            options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String:
                kCVPixelFormatType_32BGRA
        ])
        item.add(output)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = false
        defer {
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        player.play()
        // 等 item 就绪（或失败带原因）。
        let readyDeadline = min(
            deadline, Date().addingTimeInterval(30))
        while Date() < readyDeadline {
            if Task.isCancelled { throw CancellationError() }
            if item.status == .readyToPlay { break }
            if item.status == .failed {
                throw CaptureError.generationFailed(
                    "HLS 加载失败："
                    + describe(item.error))
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard item.status == .readyToPlay else {
            throw CaptureError.generationFailed(
                "HLS 加载超时（转码流拉不动）")
        }
        let duration = CMTimeGetSeconds(item.duration)
        let candidates = candidateSeconds(
            duration: duration.isFinite ? duration : .nan)
        var brightest: (jpeg: Data, luminance: Double)?
        var lastError: Error?
        for candidate in candidates {
            if Task.isCancelled { throw CancellationError() }
            guard deadline.timeIntervalSinceNow > 5 else { break }
            let target = CMTime(
                seconds: candidate, preferredTimescale: 600)
            await player.seek(
                to: target,
                toleranceBefore: CMTime(
                    seconds: 2, preferredTimescale: 600),
                toleranceAfter: CMTime(
                    seconds: 2, preferredTimescale: 600))
            player.play()
            // 等该位置的新帧进输出缓冲（最多约 12 秒）。
            let frameDeadline = min(
                deadline, Date().addingTimeInterval(12))
            var image: CGImage?
            while Date() < frameDeadline {
                if Task.isCancelled { throw CancellationError() }
                let time = item.currentTime()
                if output.hasNewPixelBuffer(forItemTime: time),
                   let buffer = output.copyPixelBuffer(
                       forItemTime: time, itemTimeForDisplay: nil) {
                    let ci = CIImage(cvPixelBuffer: buffer)
                    image = CIContext().createCGImage(
                        ci, from: ci.extent)
                    if image != nil { break }
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard let image else {
                lastError = CaptureError.generationFailed(
                    "HLS \(Int(candidate)) 秒处无帧输出")
                continue
            }
            let luminance = averageLuminance(of: image)
            do {
                let jpeg = try jpegData(from: UIImage(cgImage: image))
                if brightest == nil
                    || luminance > brightest!.luminance {
                    brightest = (jpeg, luminance)
                }
                if luminance > 0.008 { return jpeg }
            } catch {
                lastError = error
            }
        }
        if let brightest { return brightest.jpeg }
        throw lastError ?? CaptureError.generationFailed(
            "HLS 截帧无图像返回")
    }

    /// VLCKit 快照兜底：AV 路线（直链/刷新/HLS 各档）全失败
    /// 后才走，救 mkv/iso 无转码、AVFoundation 不支持的编码。
    /// API 查证：VLCKit 官方头文件 VLCMediaPlayer.h 声明
    /// `- (void)saveVideoSnapshotAt:(NSString *)path
    /// withWidth:(int)width andHeight:(int)height;`
    /// （videolan.videolan.me VLCKit 文档，Headers/Public/
    /// VLCMediaPlayer.h 第 295 行；宽高传 0 为原始尺寸），
    /// 快照异步落文件。独立 VLCMediaPlayer 实例 + 隐藏
    /// drawable（无视频输出则无帧可截），静音禁字幕，
    /// 定位候选时间点后暂停截快照，校验尺寸/黑帧，
    /// 用完 stop 并移除 drawable，不影响正常播放。
    @MainActor
    static func captureJPEGWithVLC(
        url: URL, headers: [String: String],
        timeout: TimeInterval = 90) async throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        guard let media = VLCMedia(url: url) else {
            throw CaptureError.generationFailed(
                "VLC 无法打开该文件直链")
        }
        var options: [String: Any] = [
            ":network-caching": 3000,
            ":no-audio": NSNull(),
            ":no-spu": NSNull()
        ]
        if let userAgent = headers["User-Agent"] {
            options[":http-user-agent"] = userAgent
        }
        if url.pathExtension.lowercased() == "iso" {
            options[":dvdnav"] = NSNull()
        }
        media.addOptions(options)

        let player = VLCMediaPlayer()
        // drawable 挂 key window 最底层真实渲染：alpha 0.01
        // 近透明在 LiveContainer/离屏合成下可能被系统跳过
        // 出帧（真机实测快照无图像）。改正常不透明、屏幕
        // 尺寸，被 App 界面盖住用户看不见，但视频输出真实
        // 渲染；不接收触摸，结束即移除。
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .windows.first(where: { $0.isKeyWindow })
        let drawable = UIView(
            frame: window?.bounds
                ?? CGRect(x: 0, y: 0, width: 1280, height: 720))
        drawable.alpha = 1
        drawable.isOpaque = true
        drawable.isUserInteractionEnabled = false
        drawable.backgroundColor = .black
        drawable.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window?.addSubview(drawable)
        window?.sendSubviewToBack(drawable)
        drawable.setNeedsLayout()
        drawable.layoutIfNeeded()
        player.drawable = drawable
        defer {
            player.stop()
            player.media = nil
            drawable.removeFromSuperview()
        }
        player.media = media
        player.play()

        // 等真出帧：state playing 且 videoSize 非零（视频输出
        // 已建）且 time 在推进，三者齐了快照才有图。此前只等
        // playing/时长，输出未建就截 → 无图像返回。
        var lastTimeMs: Int32 = -1
        var timeAdvanced = false
        let opened = await waitUntil(
            deadline: min(deadline,
                          Date().addingTimeInterval(40))) {
            if player.state == .error || player.state == .stopped {
                return true
            }
            let nowMs = player.time.intValue
            if lastTimeMs >= 0, nowMs > lastTimeMs {
                timeAdvanced = true
            }
            lastTimeMs = nowMs
            return player.state == .playing
                && player.videoSize.width > 0
                && player.videoSize.height > 0
                && timeAdvanced
        }
        if player.state == .error {
            throw CaptureError.generationFailed(
                "VLC 打开失败（直链失效或文件损坏）")
        }
        guard opened else {
            throw CaptureError.generationFailed(
                "VLC 起播超时（拉流太慢）")
        }
        let lengthMs = player.media?.length.intValue ?? 0
        let duration = lengthMs > 0
            ? Double(lengthMs) / 1000 : Double.nan
        let candidates = candidateSeconds(duration: duration)

        var brightest: (jpeg: Data, luminance: Double)?
        var lastError: Error?
        for candidate in candidates {
            if Task.isCancelled { throw CancellationError() }
            guard deadline.timeIntervalSinceNow > 8 else { break }
            // 定位并等缓冲落地（位置追上目标 ±3 秒内）。
            player.time = VLCTime(
                int: Int32(min(candidate * 1000,
                               Double(Int32.max))))
            player.play()
            let landed = await waitUntil(
                deadline: min(deadline,
                              Date().addingTimeInterval(20))) {
                if player.state == .error
                    || player.state == .stopped { return true }
                let position = Double(player.time.intValue) / 1000
                return position >= candidate - 3
                    && player.state == .playing
            }
            if player.state == .error {
                lastError = CaptureError.generationFailed(
                    "VLC 定位后播放出错")
                continue
            }
            guard landed else {
                lastError = CaptureError.generationFailed(
                    "VLC 定位 \(Int(candidate)) 秒处缓冲超时")
                continue
            }
            do {
                // 播放中截（暂停态视频输出可能停帧/快照无图，
                // 真机实测）；每候选点重试 3 次、间隔 500ms，
                // 等 videoSize 非零再截。
                var image: UIImage?
                for attempt in 0..<3 {
                    if image != nil { break }
                    if attempt > 0 {
                        try? await Task.sleep(
                            nanoseconds: 500_000_000)
                    }
                    if player.state != .playing { player.play() }
                    _ = await waitUntil(
                        deadline: min(
                            deadline,
                            Date().addingTimeInterval(5))) {
                        player.videoSize.width > 0
                            && player.state == .playing
                    }
                    image = try await vlcSnapshot(
                        player: player, deadline: deadline)
                }
                guard let image, let cgImage = image.cgImage
                else {
                    lastError = CaptureError.generationFailed(
                        "VLC 快照无图像返回")
                    continue
                }
                let luminance = averageLuminance(of: cgImage)
                let jpeg = try jpegData(from: image)
                if brightest == nil
                    || luminance > brightest!.luminance {
                    brightest = (jpeg, luminance)
                }
                if luminance > 0.008 { return jpeg }
            } catch {
                lastError = error
            }
        }
        if let brightest { return brightest.jpeg }
        throw lastError ?? CaptureError.generationFailed(
            "VLC 快照失败，原因未知")
    }

    /// 截一张 VLC 快照到临时文件并读回（异步落盘，轮询
    /// 文件出现且大小稳定；宽高 0=原始尺寸，超过 2560
    /// 等比缩到 2560 内保高清又不爆内存）。
    @MainActor
    private static func vlcSnapshot(
        player: VLCMediaPlayer,
        deadline: Date) async throws -> UIImage? {
        let path = NSTemporaryDirectory()
            + "vlc-frame-\(UUID().uuidString).png"
        defer { try? FileManager.default.removeItem(atPath: path) }
        var width: Int32 = 0
        var height: Int32 = 0
        let videoSize = player.videoSize
        let longest = max(videoSize.width, videoSize.height)
        if longest > 2560 {
            let scale = 2560 / longest
            width = Int32(videoSize.width * scale)
            height = Int32(videoSize.height * scale)
        }
        player.saveVideoSnapshot(
            at: path, withWidth: width, andHeight: height)
        let waitDeadline = min(
            deadline, Date().addingTimeInterval(8))
        var lastSize: Int64 = -1
        while Date() < waitDeadline {
            if Task.isCancelled { throw CancellationError() }
            if let attributes = try? FileManager.default
                .attributesOfItem(atPath: path),
               let size = attributes[.size] as? NSNumber,
               size.int64Value > 0 {
                if size.int64Value == lastSize,
                   let data = try? Data(
                       contentsOf: URL(fileURLWithPath: path)),
                   let image = UIImage(data: data),
                   image.size.width >= 320 {
                    return image
                }
                lastSize = size.int64Value
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return nil
    }

    /// 轮询等待条件成立（200ms 一查），到时返回 false。
    @MainActor
    private static func waitUntil(
        deadline: Date,
        condition: () -> Bool) async -> Bool {
        while Date() < deadline {
            if condition() { return true }
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return condition()
    }

    /// UIImage 转 JPEG：最大边超 2560 先等比缩（VLC 原始
    /// 尺寸快照 4K 直转 JPEG 文件过大、详情解码也重）。
    private static func jpegData(from image: UIImage) throws -> Data {
        var target = image
        let longest = max(image.size.width, image.size.height)
        if longest > 2560 {
            let scale = 2560 / longest
            let size = CGSize(width: image.size.width * scale,
                              height: image.size.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            target = UIGraphicsImageRenderer(
                size: size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
        }
        guard let data = target.jpegData(compressionQuality: 0.92),
              !data.isEmpty
        else { throw CaptureError.encodeFailed }
        return data
    }

    private static func makeGenerator(
        asset: AVAsset, tolerance: Double) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        // 高清：最大边 2560（原画 4K 截下来详情头图全宽
        // @3x 也不糊）。
        generator.maximumSize = CGSize(width: 2560, height: 2560)
        let time = CMTime(seconds: tolerance, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = time
        generator.requestedTimeToleranceAfter = time
        return generator
    }

    /// 单时间点生成，带真超时：到时 cancelAllCGImageGeneration
    /// 打断底层生成并抛 timeout，调用方换下一个时间点/路线。
    /// continuation 只 resume 一次（锁保护，回调在任意队列）。
    private static func generateImage(
        generator: AVAssetImageGenerator,
        at seconds: Double,
        timeout: TimeInterval) async throws -> CGImage {
        let box = ResumeBox()
        return try await withCheckedThrowingContinuation { continuation in
            box.continuation = continuation
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            generator.generateCGImagesAsynchronously(
                forTimes: [NSValue(time: time)]
            ) { _, image, _, result, error in
                switch result {
                case .succeeded:
                    if let image {
                        box.resume(returning: image)
                    } else {
                        box.resume(throwing: CaptureError
                            .generationFailed("截帧无图像返回"))
                    }
                case .failed:
                    box.resume(throwing: CaptureError.generationFailed(
                        describe(error)))
                case .cancelled:
                    box.resume(throwing: CaptureError.timeout)
                @unknown default:
                    box.resume(throwing: CaptureError.generationFailed(
                        describe(error)))
                }
            }
            DispatchQueue.global(qos: .utility)
                .asyncAfter(deadline: .now() + timeout) {
                    if box.resume(throwing: CaptureError.timeout) {
                        generator.cancelAllCGImageGeneration()
                    }
                }
        }
    }

    /// 把底层错误翻成用户能截图反馈的原因（带错误码）。
    private static func describe(_ error: Error?) -> String {
        guard let error else { return "截帧生成失败" }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut:
                return "网络超时（拉流太慢）"
            case NSURLErrorNotConnectedToInternet,
                 NSURLErrorNetworkConnectionLost:
                return "网络连接中断"
            case NSURLErrorUserAuthenticationRequired,
                 NSURLErrorNoPermissionsToReadFile:
                return "直链鉴权失败（可能已过期）"
            default:
                return "网络错误（\(ns.code)）"
            }
        }
        if ns.domain == AVFoundationErrorDomain {
            switch ns.code {
            case AVError.Code.mediaServicesWereReset.rawValue:
                return "系统媒体服务重置，请重试"
            case AVError.Code.fileFormatNotRecognized.rawValue,
                 AVError.Code.fileFailedToParse.rawValue:
                return "容器/编码 AVAsset 不支持（\(ns.code)）"
            case AVError.Code.decodeFailed.rawValue:
                return "视频解码失败（编码不支持，\(ns.code)）"
            default:
                return "截帧生成失败（\(ns.code)）"
            }
        }
        return "截帧生成失败：\(error.localizedDescription)"
    }

    /// 候选截帧时间点：优先约 10% 时长处（避片头），再试
    /// 30/60 秒、25%/5%/50%/75%/120 秒；时长未知试固定点
    /// （含靠后的 120/300 秒，长片片头广告也能避开）。
    private static func candidateSeconds(duration: Double) -> [Double] {
        var raw: [Double]
        if duration.isFinite, duration > 0 {
            raw = [duration * 0.1, 30, 60, duration * 0.25,
                   duration * 0.05, duration * 0.5,
                   duration * 0.75, 120]
            raw = raw.filter { $0 > 1 && $0 < duration - 1 }
            if raw.isEmpty { raw = [max(duration / 2, 0.5)] }
        } else {
            raw = [30, 60, 10, 120, 300, 5]
        }
        var seen = Set<Int>()
        return raw.filter { seen.insert(Int($0)).inserted }
    }

    private static func jpegData(from image: CGImage) throws -> Data {
        guard let data = UIImage(cgImage: image)
            .jpegData(compressionQuality: 0.92), !data.isEmpty
        else { throw CaptureError.encodeFailed }
        return data
    }

    /// 把帧缩到 16x16 算平均亮度（0~1），只用于判断黑帧。
    private static func averageLuminance(of image: CGImage) -> Double {
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return 1 }
        context.draw(image, in: CGRect(x: 0, y: 0,
                                       width: side, height: side))
        var total = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            total += 0.299 * Double(pixels[index])
                + 0.587 * Double(pixels[index + 1])
                + 0.114 * Double(pixels[index + 2])
        }
        return total / Double(side * side) / 255.0
    }

    /// continuation 一次性 resume 盒（生成回调与超时回调竞态）。
    private final class ResumeBox {
        private let lock = NSLock()
        private var done = false
        var continuation: CheckedContinuation<CGImage, Error>?

        @discardableResult
        func resume(returning image: CGImage) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !done, let continuation else { return false }
            done = true
            continuation.resume(returning: image)
            return true
        }

        @discardableResult
        func resume(throwing error: Error) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !done, let continuation else { return false }
            done = true
            continuation.resume(throwing: error)
            return true
        }
    }
}
