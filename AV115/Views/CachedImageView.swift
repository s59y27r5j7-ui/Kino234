import SwiftUI
import UIKit
import ImageIO

/// 简单异步信号量：限制图片解码/下载并发，等待者 FIFO。
actor ImageLoadLimiter {
    private var permits: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(permits: Int) { self.permits = permits }

    func acquire() async {
        if permits > 0 {
            permits -= 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            permits += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}

/// 封面布局尺寸：发售封面原生横版比例约 1.48:1，详情与
/// 最近观看的容器都按此比例随屏宽自适应高度，完整清晰显示
/// 不裁切、不模糊，几乎不留空白；个别比例略有出入的封面，
/// 空白处与页面背景同色融合、无硬边不割裂。
enum CoverLayout {
    static let releaseAspect: CGFloat = 1.48
}

/// 封面图显示模式。
enum CoverDisplayMode {
    /// 填满格子裁切（海报墙竖格、最近观看 16:9 大卡片）：
    /// 竖版正面封面直接填满；只有横版发售封面时裁右半正面区域。
    case fill
    /// 完整显示不裁切（详情页发售封面）。
    case fit
    /// 按容器宽度等比显示：图片宽度全部显示、左右绝不
    /// 裁切，高度超出容器时只裁上下（详情高版头图）。
    case fillWidth
}


/// 封面/头像内存缓存 + 后台降采样解码。
/// 此前每个格子出现时都在主线程读磁盘文件并全尺寸解码原图，
/// 无内存缓存：海报墙滚动时同一张图反复读盘+解码，横版封面
/// 还在每次 body 渲染时重新裁切，是运行一段时间后越来越卡、
/// 内存只涨不落的主要原因之一。现在：解码在后台按显示尺寸
/// 降采样（海报格约 420px、详情头图约 2400px），
/// 结果进有上限的 NSCache（系统内存紧张时自动回收），
/// 同一图片并发加载合并为一次。
enum CoverImageLoader {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 48 * 1024 * 1024
        cache.countLimit = 400
        return cache
    }()
    private static let lock = NSLock()
    private static var inFlight: [String: Task<UIImage?, Never>] = [:]
    /// 解码/下载并发上限：此前每个格子一个 .userInitiated
    /// detached 任务无上限并发，滚动时几十张图同时读盘解码
    /// 抢 CPU，主线程按键跟着卡。限 4 并发排队。
    private static let limiter = ImageLoadLimiter(permits: 4)

    static func memoryImage(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    /// 启动预加载开关决定内存缓存上限：开时放大到
    /// 160MB/1600 张，预加载的封面留得住、滑动直接
    /// 命中；关时恢复 48MB/400 张的原上限。NSCache
    /// 仍有硬上限，系统内存紧张自动回收，不会爆内存。
    static func setPreloadEnabled(_ enabled: Bool) {
        cache.totalCostLimit = enabled
            ? 160 * 1024 * 1024 : 48 * 1024 * 1024
        cache.countLimit = enabled ? 1600 : 400
    }

    /// 与 CachedImageView 完全一致的内存键拼法，
    /// 预加载暖的正是格子显示时读的那一份。
    static func coverMemoryKey(cacheKey: String,
                               urlString: String?,
                               maxPixelDimension: CGFloat,
                               revision: Int,
                               cropRightHalf: Bool) -> String {
        "\(cacheKey)|\(urlString ?? "")"
            + "|\(Int(maxPixelDimension))|r\(revision)"
            + "|\(cropRightHalf ? "crop" : "full")"
    }

    /// 与 ActressAvatarView 完全一致的内存键拼法。
    static func avatarMemoryKey(name: String,
                                customAvatarKey: String?,
                                avatarURL: String?,
                                revision: Int) -> String {
        "avatar|\(name)|\(customAvatarKey ?? "")"
            + "|\(avatarURL ?? "")|r\(revision)"
    }

    /// 清空内存图片缓存（清理封面缓存/删除影片/更换主封面后
    /// 调用，避免旧图继续显示）；磁盘缓存不受影响，下次按需
    /// 重新解码。
    static func clearMemoryCache() {
        cache.removeAllObjects()
    }

    /// 加载并处理图片：内存命中直接返回；否则后台读本地缓存
    /// 文件（缺失才下载落盘），降采样解码，必要时裁右半正面，
    /// 结果写入内存缓存。cacheKey 为磁盘缓存键。
    static func load(memoryKey: String, cacheKey: String,
                     urlString: String?, maxPixelDimension: CGFloat,
                     cropRightHalf: Bool) async -> UIImage? {
        if let hit = memoryImage(forKey: memoryKey) { return hit }
        // NSLock 不在 async 上下文直接 lock/unlock（noasync），
        // 临界区抽同步小函数。
        if let existing = claimInFlight(forKey: memoryKey) {
            return await existing.value
        }
        let task = Task.detached(priority: .utility) {
            () -> UIImage? in
            await limiter.acquire()
            defer { Task { await limiter.release() } }
            if Task.isCancelled { return nil }
            var data = CoverCache.shared.cachedData(for: cacheKey)
            if data == nil, let urlString, !urlString.isEmpty {
                data = await CoverCache.shared.download(
                    urlString: urlString, code: cacheKey)
            }
            guard let data,
                  let decoded = downsample(data,
                                           maxPixel: maxPixelDimension)
            else { return nil }
            let shown = cropRightHalf ? cropRight(decoded) : decoded
            let cost = Int(shown.size.width * shown.scale)
                * Int(shown.size.height * shown.scale) * 4
            cache.setObject(shown, forKey: memoryKey as NSString,
                            cost: max(cost, 1))
            return shown
        }
        storeInFlight(task, forKey: memoryKey)
        let result = await task.value
        removeInFlight(forKey: memoryKey)
        return result
    }

    private static func claimInFlight(
        forKey key: String) -> Task<UIImage?, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return inFlight[key]
    }

    private static func storeInFlight(
        _ task: Task<UIImage?, Never>, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        inFlight[key] = task
    }

    private static func removeInFlight(forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        inFlight[key] = nil
    }

    /// 用 ImageIO 直接解码到目标尺寸，不先把原图全尺寸解进内存。
    private static func downsample(_ data: Data,
                                   maxPixel: CGFloat) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(
            data as CFData, options) else {
            return UIImage(data: data)
        }
        let thumbOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixel, 64),
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        guard let cg = CGImageSourceCreateThumbnailAtIndex(
            source, 0, thumbOptions) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cg)
    }

    /// 横版发售封面裁右半正面区域（正面约占右半，47% 处起裁），
    /// 只在加载时做一次并缓存结果，不再每次渲染重裁。
    private static func cropRight(_ image: UIImage) -> UIImage {
        guard image.size.width > image.size.height * 1.15,
              let cg = image.cgImage else { return image }
        let width = CGFloat(cg.width)
        let height = CGFloat(cg.height)
        let rect = CGRect(x: width * 0.47, y: 0,
                          width: width * 0.53, height: height)
        guard let cropped = cg.cropping(to: rect) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale,
                       orientation: image.imageOrientation)
    }
}

/// 封面图：只读本地持久缓存，命中时零网络请求（离线/不开 VPN
/// 也能看海报墙）；仅当缓存缺失（如用户清过封面缓存）才按需
/// 下载并重新落盘，此时需要开 VPN。
///
/// 尺寸受控：以 Color.clear 撑住父视图给定的格子，图片只在
/// overlay 内绘制并 clipped，绝不溢出重叠到相邻格子。
struct CachedImageView: View {
    let code: String
    let urlString: String?
    /// 缓存键（竖版海报图与发售封面分开缓存）；nil 时用番号。
    var cacheKey: String? = nil
    var mode: CoverDisplayMode = .fit
    /// 横版发售封面填竖格时裁右半正面区域（正面封面在右半）。
    var cropRightHalf: Bool = false
    /// 完整显示时空白处底色（与所在页面背景融合的纯色）；
    /// nil 时用卡片底色。
    var backdrop: Color? = nil
    /// 解码降采样上限（像素）：海报格传小值、详情头图传大值，
    /// 避免小格子里装全尺寸原图占内存、拖慢滚动。
    var maxPixelDimension: CGFloat = 900
    /// 封面版本（store.coverRevision）：主封面图片被覆盖
    /// 时递增，进 memoryKey 强制 .task 重跑换新图，
    /// 杜绝同键旧糊图残留。
    var revision: Int = 0
    /// 图片加载后回传原图宽高比，详情页据此按真实比例算
    /// 容器高度，绝不用写死比例把封面拉宽/压扁。
    var onAspectRatio: ((CGFloat) -> Void)? = nil
    @State private var image: UIImage?

    private var key: String { cacheKey ?? code }

    private var memoryKey: String {
        "\(key)|\(urlString ?? "")|\(Int(maxPixelDimension))|r\(revision)"
            + "|\(cropRightHalf && mode != .fit ? "crop" : "full")"
    }

    var body: some View {
        // 内存命中直接显示，不等 .task 回填 @State：格子复用
        // 时不闪占位图、少一轮状态发布与重渲染。
        let shownImage = image
            ?? CoverImageLoader.memoryImage(forKey: memoryKey)
        return Color.clear
            .overlay {
                ZStack {
                    backdrop ?? AppTheme.cardBackground
                    if let image = shownImage {
                        // 等比缩放绝不拉伸：显式用原图宽高比，
                        // fit 完整显示 / fill 等比填满裁切，
                        // 任何容器比例下人物都不变形。
                        let shown = image
                        if mode == .fillWidth {
                            // 宽度全部显示：图宽严格等于容器宽，
                            // 高度按原图比例等比换算居中，左右
                            // 一像素不裁；高版头图只裁上下，
                            // 底部由渐变融入。绝不拉伸。
                            GeometryReader { geometry in
                                let aspect = shown.size.height > 0
                                    ? shown.size.width / shown.size.height
                                    : 1
                                Image(uiImage: shown)
                                    .resizable()
                                    .interpolation(
                                        maxPixelDimension >= 1600
                                            ? .high : .medium)
                                    .frame(width: geometry.size.width,
                                           height: geometry.size.width
                                               / max(aspect, 0.1))
                                    .position(x: geometry.size.width / 2,
                                              y: geometry.size.height / 2)
                            }
                        } else {
                            Image(uiImage: shown)
                                .resizable()
                                // 小格解码尺寸已匹配显示尺寸，
                                // medium 插值省滚动；详情头图
                                // 等大图用 high 保清晰。
                                .interpolation(
                                    maxPixelDimension >= 1600
                                        ? .high : .medium)
                                .aspectRatio(
                                    shown.size.height > 0
                                        ? shown.size.width / shown.size.height
                                        : nil,
                                    contentMode: mode == .fill ? .fill : .fit)
                        }
                    } else {
                        VStack(spacing: 6) {
                            Image(systemName: "photo")
                                .foregroundStyle(.secondary)
                            Text(code)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .clipped()
            // 图片只作展示不吃触摸：fill 模式图比格子宽时
            // 溢出部分（clipped 只裁视觉不裁热区）会抢相邻
            // 格子的点击，让热区整体看起来偏移。触摸交给
            // 外层格子/按钮的 contentShape 矩形。
            .allowsHitTesting(false)
            .task(id: memoryKey) {
                if let hit = CoverImageLoader.memoryImage(
                    forKey: memoryKey) {
                    if image !== hit { image = hit }
                    reportAspect(hit)
                    return
                }
                if image != nil { image = nil }
                let loaded = await CoverImageLoader.load(
                    memoryKey: memoryKey, cacheKey: key,
                    urlString: urlString,
                    maxPixelDimension: maxPixelDimension,
                    cropRightHalf: cropRightHalf && mode != .fit)
                guard !Task.isCancelled else { return }
                image = loaded
                if let loaded { reportAspect(loaded) }
            }
    }

    private func reportAspect(_ image: UIImage) {
        guard image.size.height > 0 else { return }
        onAspectRatio?(image.size.width / image.size.height)
    }
}

/// 演员头像：自定义头像（高清帧截取）优先，其次 JavDB
/// 刮削真头像；都没有显示占位。自定义与 JavDB 显示规格
/// 完全一致：方形填满、无边框无标记，由外层统一圆角。
/// 自定义文件缺失时自动回退 JavDB。
struct ActressAvatarView: View {
    let name: String
    let avatarURL: String?
    var customAvatarKey: String? = nil
    var revision: Int = 0
    @State private var image: UIImage?

    var body: some View {
        let shownImage = image
            ?? CoverImageLoader.memoryImage(forKey: memoryKey)
        return Color.clear
            .overlay {
                ZStack {
                    AppTheme.cardBackground
                    if let image = shownImage {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        VStack(spacing: 6) {
                            Image(systemName: "person.crop.rectangle")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            Text(String(name.prefix(1)))
                                .font(.headline.bold())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .clipped()
            .allowsHitTesting(false)
            .task(id: memoryKey) {
                if let hit = CoverImageLoader.memoryImage(
                    forKey: memoryKey) {
                    if image !== hit { image = hit }
                    return
                }
                if image != nil { image = nil }
                var loaded: UIImage?
                if let customAvatarKey {
                    loaded = await CoverImageLoader.load(
                        memoryKey: memoryKey,
                        cacheKey: customAvatarKey,
                        urlString: nil,
                        maxPixelDimension: 720,
                        cropRightHalf: false)
                }
                if loaded == nil {
                    loaded = await CoverImageLoader.load(
                        memoryKey: memoryKey,
                        cacheKey: CoverCache.avatarCacheKey(for: name),
                        urlString: avatarURL,
                        maxPixelDimension: 360, cropRightHalf: false)
                }
                guard !Task.isCancelled else { return }
                image = loaded
            }
    }

    private var memoryKey: String {
        "avatar|\(name)|\(customAvatarKey ?? "")|\(avatarURL ?? "")|r\(revision)"
    }
}
