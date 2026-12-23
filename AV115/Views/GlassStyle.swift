import SwiftUI
import UIKit

// MARK: - 主题（跟随系统深浅色，全部语义色）

/// 全 App 配色只用系统语义色：深色下是深灰影院风，
/// 浅色下自动变浅底深字；强调色用系统 tint，不写死颜色。
enum AppTheme {
    /// 页面底色。
    static let background = Color(.systemBackground)
    /// 卡片底色（封面占位、海报卡、胶囊等）。
    static let cardBackground = Color(.secondarySystemBackground)
    /// 分组页底色（设置页）。
    static let groupedBackground = Color(.systemGroupedBackground)
    /// 分组页上的圆角卡底色。
    static let groupedCard = Color(.secondarySystemGroupedBackground)
    /// 填充型次级底（搜索框、标签胶囊）。
    static let fillBackground = Color(.tertiarySystemFill)
    static let separator = Color(.separator)
    static let accent = Color.accentColor
    /// 网盘文件夹蓝（截图式浅蓝，深浅色都清晰）。
    static let folderBlue = Color(red: 0.35, green: 0.68, blue: 1.0)
    static let cornerRadius: CGFloat = 14
    static let cardCornerRadius: CGFloat = 18
    /// 页面边距：iPad 24、iPhone 16（分屏窄窗仍是
    /// iPad 边距，内容区自适应收缩不溢出）。
    static var pagePadding: CGFloat {
        UIDevice.current.userInterfaceIdiom == .pad ? 24 : 16
    }
    /// 内容最大宽度：全设备全宽适配不留黑边（含 iPad
    /// 横屏与分屏）；此前 iPad 限 900 在横屏留出两侧
    /// 空列被看成黑边，已取消。卡片/行自然拉宽，
    /// 文字图片不拉伸变形，背景满幅。
    static var pageMaxWidth: CGFloat { .infinity }

    /// 海报网格列：regular 宽度（iPad 全屏/大分屏）封面
    /// 更大（150–230），compact（iPhone/小分屏）保持
    /// 原 110–170；列数由 adaptive 按可用宽自动算，
    /// 旋转/分屏拖动实时重排，状态不丢。
    static func posterGridColumns(regularWidth: Bool) -> [GridItem] {
        [GridItem(.adaptive(minimum: regularWidth ? 150 : 110,
                            maximum: regularWidth ? 230 : 170),
                  spacing: regularWidth ? 16 : 12)]
    }

    /// 女优头像网格列：regular 更大头像，compact 原样。
    static func actressGridColumns(regularWidth: Bool) -> [GridItem] {
        [GridItem(.adaptive(minimum: regularWidth ? 150 : 110,
                            maximum: regularWidth ? 240 : 180),
                  spacing: regularWidth ? 18 : 14)]
    }
}

/// 全 App 统一动画：轻微弹性 + 淡入淡出，不做大幅旋转/位移。
/// 页面/列表/弹窗状态变化统一走 standard，避免各页时长
/// 不一、个别页面生硬跳变。
enum AppAnimation {
    static let standard = Animation.spring(
        response: 0.42, dampingFraction: 0.88)
    static let quick = Animation.easeOut(duration: 0.18)
    static let fade = Animation.easeInOut(duration: 0.25)
}

extension View {
    /// 可点区域整块响应：图片/头像为防溢出抢触摸关了
    /// hitTesting 后，按钮标签的热区只剩文字部分
    /// （女优页点头像没反应、点名字才有反应就是这个）。
    /// 所有可点卡片/行统一加矩形热区，视觉多大点多大。
    func hitRect() -> some View {
        contentShape(Rectangle())
    }
}

/// 二级页统一顶栏：返回圆钮 + 标题/副标题 + 右侧操作。
/// 全 App 标签页统一隐藏系统导航栏改自绘顶栏：此前根页
/// 隐藏导航栏、二级页显示 inline 导航栏，push 时导航栏
/// 出现把内容整体顶下移一截，pop 又跳回；统一后顶栏
/// 高度恒定，push/pop 内容不跳。左滑返回/点标签回一级
/// 走导航栈本身，不受导航栏显隐影响。
struct PageTopBar<Trailing: View>: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    var subtitle: String?
    var showBack: Bool = true
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            if showBack {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 40, height: 40)
                        .liquidGlass(in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(PressScaleButtonStyle())
                .accessibilityLabel("返回")
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, AppTheme.pagePadding)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .frame(minHeight: 60)
    }
}

extension PageTopBar where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil,
         showBack: Bool = true) {
        self.title = title
        self.subtitle = subtitle
        self.showBack = showBack
        self.trailing = { EmptyView() }
    }
}

// MARK: - Liquid Glass 材质

extension View {
    /// Apple Liquid Glass：iOS 26/27 用系统 glassEffect；
    /// iOS 16–25 用 ultraThinMaterial + 高光描边兜底。
    /// 不用 .interactive()：每个按钮都做触摸形变玻璃会持续
    /// 采样背景并重算，按键多时全局发涩；普通玻璃观感一致，
    /// 按压反馈由 PressScaleButtonStyle 提供。
    @ViewBuilder
    func liquidGlass<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay {
                    shape.stroke(
                        LinearGradient(
                            colors: [Color.primary.opacity(0.28),
                                     Color.primary.opacity(0.07),
                                     Color.primary.opacity(0.16)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing),
                        lineWidth: 0.8)
                }
                .shadow(color: .black.opacity(0.22), radius: 12, y: 4)
        }
    }

    /// 播放页液态玻璃：暗色染色保证黑底画面上白图标可读；
    /// 低版本强制暗色材质 + 白色高光描边兜底。
    /// 播放页中心五键、顶/底栏、侧钮、面板统一用它。
    @ViewBuilder
    func playerLiquidGlass<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(
                .regular.tint(Color.black.opacity(0.22)),
                in: shape)
        } else {
            self
                .background {
                    shape.fill(.ultraThinMaterial)
                        .overlay { shape.fill(Color.white.opacity(0.10)) }
                        .environment(\.colorScheme, .dark)
                }
                .overlay {
                    shape.stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.55),
                                     Color.white.opacity(0.12),
                                     Color.white.opacity(0.30)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing),
                        lineWidth: 0.9)
                }
                .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
        }
    }

    /// 弹窗/面板统一液态玻璃底（sheet 呈现背景用材质）。
    @ViewBuilder
    func liquidGlassSheet() -> some View {
        if #available(iOS 16.4, *) {
            self.presentationBackground(.ultraThinMaterial)
        } else {
            self
        }
    }

    /// 分组圆角卡：语义卡底 + 细描边，设置/失败/文件列表共用。
    func groupedCard(cornerRadius: CGFloat = AppTheme.cardCornerRadius)
        -> some View {
        self
            .background(AppTheme.groupedCard,
                        in: RoundedRectangle(cornerRadius: cornerRadius,
                                             style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius,
                                 style: .continuous)
                    .stroke(AppTheme.separator.opacity(0.45),
                            lineWidth: 0.5)
            }
    }

    /// 普通圆角卡（非分组页）。
    func surfaceCard(cornerRadius: CGFloat = AppTheme.cornerRadius)
        -> some View {
        self
            .background(AppTheme.cardBackground,
                        in: RoundedRectangle(cornerRadius: cornerRadius,
                                             style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius,
                                 style: .continuous)
                    .stroke(AppTheme.separator.opacity(0.4),
                            lineWidth: 0.5)
            }
    }
}

// MARK: - 通用控件

/// 圆形玻璃按钮（媒体库右上排序/刷新/失败、详情返回/更多等）。
struct GlassCircleButton: View {
    let systemImage: String
    var size: CGFloat = 44
    var badgeCount: Int = 0
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
                .liquidGlass(in: Circle())
                .contentShape(Circle())
                .overlay(alignment: .topTrailing) {
                    if badgeCount > 0 {
                        Text("\(badgeCount)")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(.red))
                            .offset(x: 4, y: -4)
                    }
                }
        }
        .buttonStyle(PressScaleButtonStyle())
    }
}

/// 按压缩放反馈（全 App 轻触感一致）。
struct PressScaleButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.94

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            // 标签整块可点：含 Spacer/图片（图片关触摸）的
            // 卡片行不再只有文字部分响应。
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(AppAnimation.quick, value: configuration.isPressed)
    }
}

/// 全 App 统一液态玻璃按钮（播放页、弹窗操作等）：
/// 胶囊玻璃材质 + 按压缩放。prominent 为强调色文字，
/// 普通为白字（深色画面/封面上使用）。
struct LiquidGlassButtonStyle: ButtonStyle {
    var prominent: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(prominent ? Color.accentColor : Color.white)
            .padding(.vertical, 13)
            .padding(.horizontal, 20)
            .liquidGlass(in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(AppAnimation.quick, value: configuration.isPressed)
    }
}

/// 区块标题行：「名称 数量 >」，点整行进完整页。
struct SectionHeaderLink<Destination: View>: View {
    let title: String
    let count: Int
    @ViewBuilder var destination: () -> Destination

    var body: some View {
        NavigationLink {
            destination()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(.primary)
                Text("\(count)")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, AppTheme.pagePadding)
    }
}

/// 无跳转的区块标题行。
struct SectionHeader: View {
    let title: String
    var count: Int?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.system(size: 21, weight: .bold))
                .foregroundStyle(.primary)
            if let count {
                Text("\(count)")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, AppTheme.pagePadding)
    }
}

/// 评分角标（海报右下角，黑底白字一位小数）。
struct RatingBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.black.opacity(0.58),
                        in: RoundedRectangle(cornerRadius: 5,
                                             style: .continuous))
    }
}

/// 类型/信息胶囊（语义填充底，深浅色自适应）。
struct MetaCapsule: View {
    let text: String
    var count: Int?
    /// 紧凑版（媒体库类型分类四列网格）：字号/内边距缩小、
    /// 撑满列宽等宽对齐，名称过长截断、数量始终完整显示。
    var compact: Bool = false

    var body: some View {
        HStack(spacing: compact ? 4 : 5) {
            Text(text)
                .font(.system(size: compact ? 13 : 14, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
            if let count {
                Text("\(count)")
                    .font(.system(size: compact ? 11 : 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: compact ? .infinity : nil)
        .padding(.horizontal, compact ? 8 : 14)
        .padding(.vertical, compact ? 7 : 9)
        .background(AppTheme.fillBackground, in: Capsule())
        .overlay {
            Capsule().stroke(AppTheme.separator.opacity(0.5),
                             lineWidth: 0.5)
        }
        .contentShape(Capsule())
    }
}

/// 播放进度细条（最近观看/海报底部）。
struct PlaybackProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.white.opacity(0.28))
                Rectangle().fill(Color.accentColor)
                    .frame(width: geometry.size.width
                           * min(max(fraction, 0), 1))
            }
        }
        .frame(height: 3)
    }
}

/// 空状态（图标 + 标题 + 说明 + 可选按钮），各页共用。
struct EmptyStateView: View {
    let systemImage: String
    let title: String
    var message: String?
    var buttonTitle: String?
    var buttonAction: (() -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)
            if let message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let buttonTitle, let buttonAction {
                Button(buttonTitle, action: buttonAction)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 36)
        .padding(.vertical, 48)
        .transition(.opacity)
    }
}
