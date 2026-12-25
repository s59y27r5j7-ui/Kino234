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
                        .frame(width: 44, height: 44)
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

    /// 顶部硬底统一毛玻璃渐变：状态栏那一整条不再纯黑/
    /// 纯白硬切。材质模糊层用渐变遮罩从顶部实到向下
    /// 透明，再叠一层页面底色渐变，与下面页面连成一片；
    /// 只盖最上边约 96pt 且不挡触摸，时间/电量仍清晰，
    /// 下面列表/卡片/按钮一律不动。根视图套一次即覆盖
    /// 全部主页面与 push 内页；弹窗露出的顶部条同样被
    /// 根层这条毛玻璃垫住，弹窗自身再套一次做过渡。
    func frostedTopGradient(height: CGFloat = 96) -> some View {
        overlay(alignment: .top) {
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                LinearGradient(
                    colors: [AppTheme.background.opacity(0.62),
                             AppTheme.background.opacity(0.28),
                             AppTheme.background.opacity(0)],
                    startPoint: .top, endPoint: .bottom)
            }
            .frame(height: height)
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: height > 60 ? 0.45 : 0.18),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .top, endPoint: .bottom)
            }
            .ignoresSafeArea(.container, edges: .top)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// 分组圆角卡：语义卡底 + 细描边，设置/文件列表共用。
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

/// 胶囊按钮语义：普通/主操作（蓝玻璃）/危险/已选中。
/// 除 primary 外材质与底栏、圆钮同一套 liquidGlass，
/// 只换文字色；primary 用强调色染色玻璃 + 白字。
enum GlassButtonKind {
    case normal
    case primary
    case destructive
    case selected
}

private extension View {
    /// 胶囊按钮底：primary 为蓝玻璃（iOS 26 染色
    /// glassEffect，低版本强调色填充 + 白色高光描边 +
    /// 阴影兜底），其余走通用 liquidGlass。
    @ViewBuilder
    func glassCapsuleBackground(kind: GlassButtonKind,
                                isEnabled: Bool) -> some View {
        if kind == .primary {
            if #available(iOS 26.0, *) {
                self.glassEffect(
                    .regular.tint(
                        AppTheme.accent.opacity(isEnabled ? 1 : 0.8)),
                    in: Capsule())
            } else {
                self
                    .background {
                        Capsule().fill(AppTheme.accent.opacity(
                            isEnabled ? 1 : 0.75))
                    }
                    .overlay {
                        Capsule().stroke(
                            LinearGradient(
                                colors: [Color.white.opacity(0.55),
                                         Color.white.opacity(0.12),
                                         Color.white.opacity(0.30)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing),
                            lineWidth: 0.8)
                    }
                    .shadow(color: AppTheme.accent.opacity(0.35),
                            radius: 10, y: 4)
            }
        } else {
            self.liquidGlass(in: Capsule())
        }
    }
}

/// 胶囊按钮标签外观（ButtonStyle 与 Menu/NavigationLink
/// 标签共用同一份，避免两处样式漂移）。禁用态读
/// isEnabled 环境：整体淡化，primary 填充另降一档。
private struct GlassCapsuleLabelModifier: ViewModifier {
    let kind: GlassButtonKind
    let compact: Bool
    @Environment(\.isEnabled) private var isEnabled

    private var foreground: Color {
        switch kind {
        case .normal: return .primary
        case .primary: return .white
        case .destructive: return .red
        case .selected: return AppTheme.accent
        }
    }

    func body(content: Content) -> some View {
        content
            .font(.system(size: compact ? 14 : 16, weight: .semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, compact ? 12 : 18)
            .padding(.vertical, compact ? 8 : 12)
            .frame(minHeight: compact ? 36 : 46)
            .glassCapsuleBackground(kind: kind, isEnabled: isEnabled)
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : 0.45)
    }
}

/// 全 App 普通页面胶囊按钮：与底栏/圆钮同一液态玻璃
/// 材质。按压缩小 + 提亮，禁用淡化。标签不要自带
/// font/foregroundStyle，否则会盖掉这里的语义色。
struct GlassCapsuleButtonStyle: ButtonStyle {
    var kind: GlassButtonKind = .normal
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        Inner(configuration: configuration, kind: kind, compact: compact)
    }

    private struct Inner: View {
        let configuration: ButtonStyleConfiguration
        let kind: GlassButtonKind
        let compact: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .modifier(GlassCapsuleLabelModifier(
                    kind: kind, compact: compact))
                .scaleEffect(configuration.isPressed && isEnabled
                             ? 0.96 : 1)
                .brightness(configuration.isPressed && isEnabled
                            ? 0.04 : 0)
                .animation(.spring(response: 0.28, dampingFraction: 0.8),
                           value: configuration.isPressed)
        }
    }
}

/// 设置页整行可点按钮的标签外观（圆角玻璃行）。
private struct GlassRowLabelModifier: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .liquidGlass(in: RoundedRectangle(cornerRadius: 18,
                                               style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 18,
                                           style: .continuous))
            .opacity(isEnabled ? 1 : 0.45)
    }
}

/// 设置页可点行按钮样式：整行玻璃底 + 轻按压反馈。
/// 标签内容（图标/文字/Spacer/箭头）由调用方排，
/// 不要再自带横向 padding。
struct GlassRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Inner(configuration: configuration)
    }

    private struct Inner: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .modifier(GlassRowLabelModifier())
                .scaleEffect(configuration.isPressed && isEnabled
                             ? 0.985 : 1)
                .brightness(configuration.isPressed && isEnabled
                            ? 0.04 : 0)
                .animation(.spring(response: 0.28, dampingFraction: 0.8),
                           value: configuration.isPressed)
        }
    }
}

extension View {
    /// 胶囊玻璃标签：给 Menu / NavigationLink 等没有
    /// ButtonStyle 按压态的标签用，外观与
    /// GlassCapsuleButtonStyle 一致（无按压反馈）。
    func glassCapsuleLabel(kind: GlassButtonKind = .normal,
                           compact: Bool = false) -> some View {
        modifier(GlassCapsuleLabelModifier(kind: kind, compact: compact))
    }

    /// 玻璃行标签：给 NavigationLink 等标签用，
    /// 外观与 GlassRowButtonStyle 一致（无按压反馈）。
    func glassRowLabel() -> some View {
        modifier(GlassRowLabelModifier())
    }
}

/// 分段控件一比一照底部 Dock：毛玻璃渐变轨道（材质
/// 模糊 + 渐变染色，不再纯黑底板），选中气泡收在轨道
/// 内四边内缩 4；气泡用 matchedGeometryEffect 只横向
/// 滑动，高度与上下中心全程锁死（每段固定 48 高、
/// 气泡固定 40 高居中），绝不上下窜。滑动 spring
/// response 0.35 / dampingFraction 0.8，与 Dock 选中
/// 气泡同量级；选中蓝字、未选中主色，颜色随滑动渐变。
/// 适用于 2–4 个选项（女优/女演员、登录方式共用）。
struct GlassSegmentedControl<T: Hashable>: View {
    let options: [(value: T, title: String)]
    @Binding var selection: T
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var bubbleNamespace

    init(options: [(value: T, title: String)],
         selection: Binding<T>) {
        self.options = options
        self._selection = selection
    }

    /// Dock 选中气泡填充：浅色蓝灰亮玻璃，深色亮一档
    /// 炭灰玻璃，半透明收在轨道内。
    private var bubbleFill: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.20)
            : Color(red: 0.88, green: 0.92, blue: 0.97)
                .opacity(0.92)
    }

    /// 轨道毛玻璃渐变染色：上亮下透，深浅色都不是实心
    /// 纯黑/纯白，底下内容透出模糊，和 Dock 同质感。
    private var trackGradient: LinearGradient {
        LinearGradient(
            colors: colorScheme == .dark
                ? [Color.white.opacity(0.16),
                   Color.white.opacity(0.07),
                   Color.white.opacity(0.10)]
                : [Color.white.opacity(0.72),
                   Color.white.opacity(0.42),
                   Color(red: 0.90, green: 0.94, blue: 0.99)
                       .opacity(0.55)],
            startPoint: .top, endPoint: .bottom)
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                let isSelected = options[index].value == selection
                Button {
                    withAnimation(.spring(
                        response: 0.35, dampingFraction: 0.8)) {
                        selection = options[index].value
                    }
                } label: {
                    Text(options[index].title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isSelected
                                         ? AppTheme.accent
                                         : Color.primary.opacity(0.85))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(bubbleFill)
                                    .overlay {
                                        Capsule().stroke(
                                            LinearGradient(
                                                colors: [
                                                    Color.white.opacity(
                                                        colorScheme == .dark
                                                            ? 0.38 : 0.85),
                                                    Color.primary
                                                        .opacity(0.06),
                                                    Color.white.opacity(
                                                        colorScheme == .dark
                                                            ? 0.14 : 0.4)],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing),
                                            lineWidth: 0.8)
                                    }
                                    .shadow(
                                        color: .black.opacity(
                                            colorScheme == .dark
                                                ? 0.35 : 0.12),
                                        radius: 5, y: 2)
                                    .padding(4)
                                    .matchedGeometryEffect(
                                        id: "segmentedBubble",
                                        in: bubbleNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(
                    isSelected ? .isSelected
                        : AccessibilityTraits())
            }
        }
        .frame(height: 48)
        .background {
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay { Capsule().fill(trackGradient) }
                .overlay {
                    Capsule().stroke(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(
                                    colorScheme == .dark
                                        ? 0.30 : 0.75),
                                Color.primary.opacity(0.06),
                                Color.white.opacity(
                                    colorScheme == .dark
                                        ? 0.10 : 0.35)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing),
                        lineWidth: 0.8)
                }
                .shadow(color: .black.opacity(
                            colorScheme == .dark ? 0.28 : 0.10),
                        radius: 8, y: 3)
        }
        .animation(.spring(response: 0.35,
                           dampingFraction: 0.8),
                   value: selection)
    }
}

/// 文件列表液态玻璃图标：文件夹为蓝色玻璃文件夹形
/// （页签 + 主体），视频/字幕/文档为玻璃圆角牌。
/// 统一占位宽 size、高 size*0.82，各类居中对齐，
/// 列表行图标列不跳动。
struct GlassFileIcon: View {
    enum Kind {
        case folder
        case video
        case subtitle
        case document
    }

    let kind: Kind
    var size: CGFloat = 44

    init(kind: Kind, size: CGFloat = 44) {
        self.kind = kind
        self.size = size
    }

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            switch kind {
            case .folder: folderIcon
            case .video: videoIcon
            case .subtitle: subtitleIcon
            case .document: documentIcon
            }
        }
        .frame(width: size, height: size * 0.82)
        .accessibilityHidden(true)
    }

    // MARK: 文件夹

    private var folderIcon: some View {
        ZStack {
            // 页签（在主体后方，只露出左上部分）。
            RoundedRectangle(cornerRadius: size * 0.09,
                             style: .continuous)
                .fill(LinearGradient(
                    colors: [AppTheme.folderBlue,
                             Color(red: 0.16, green: 0.52, blue: 0.95)],
                    startPoint: .top, endPoint: .bottom))
                .frame(width: size * 0.44, height: size * 0.24)
                .offset(x: -size * 0.25, y: -size * 0.28)
            // 主体：蓝玻璃渐变 + 顶部高光 + 高光描边。
            RoundedRectangle(cornerRadius: size * 0.12,
                             style: .continuous)
                .fill(LinearGradient(
                    colors: [Color(red: 0.55, green: 0.80, blue: 1.0),
                             AppTheme.folderBlue,
                             Color(red: 0.20, green: 0.56, blue: 0.97)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay {
                    RoundedRectangle(cornerRadius: size * 0.12,
                                     style: .continuous)
                        .fill(LinearGradient(
                            colors: [Color.white.opacity(0.32),
                                     Color.white.opacity(0.0)],
                            startPoint: .top, endPoint: .center))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: size * 0.12,
                                     style: .continuous)
                        .stroke(LinearGradient(
                            colors: [Color.white.opacity(0.65),
                                     Color.white.opacity(0.15)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing),
                                lineWidth: 0.8)
                }
                .frame(width: size * 0.96, height: size * 0.66)
                .offset(y: size * 0.07)
        }
        .shadow(color: AppTheme.folderBlue.opacity(
                    colorScheme == .dark ? 0.35 : 0.30),
                radius: size * 0.09, y: 2)
    }

    // MARK: 玻璃牌（视频/字幕/文档共用底）

    private func glassPlate(cornerRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(LinearGradient(
                colors: colorScheme == .dark
                    ? [Color(white: 0.24), Color(white: 0.15)]
                    : [Color.white.opacity(0.80),
                       Color.white.opacity(0.48)],
                startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius,
                                 style: .continuous)
                    .stroke(LinearGradient(
                        colors: [Color.white.opacity(
                                    colorScheme == .dark ? 0.40 : 0.90),
                                 Color.primary.opacity(0.10),
                                 Color.white.opacity(
                                    colorScheme == .dark ? 0.15 : 0.45)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing),
                            lineWidth: 0.8)
            }
            .shadow(color: .black.opacity(
                        colorScheme == .dark ? 0.40 : 0.14),
                    radius: size * 0.09, y: 2)
    }

    private var videoIcon: some View {
        ZStack {
            glassPlate(cornerRadius: size * 0.16)
                .frame(width: size * 0.96, height: size * 0.72)
            Circle()
                .fill(LinearGradient(
                    colors: [AppTheme.accent.opacity(0.85),
                             AppTheme.accent],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay {
                    Circle().stroke(Color.white.opacity(0.45),
                                    lineWidth: 0.8)
                }
                .frame(width: size * 0.42, height: size * 0.42)
                .shadow(color: AppTheme.accent.opacity(0.35),
                        radius: size * 0.07, y: 1)
            Image(systemName: "play.fill")
                .font(.system(size: size * 0.18, weight: .bold))
                .foregroundStyle(.white)
                .offset(x: size * 0.02)
        }
    }

    private var subtitleIcon: some View {
        ZStack {
            glassPlate(cornerRadius: size * 0.16)
                .frame(width: size * 0.80, height: size * 0.62)
            Text("CC")
                .font(.system(size: size * 0.30, weight: .heavy))
                .foregroundStyle(AppTheme.accent)
        }
    }

    private var documentIcon: some View {
        let fold = size * 0.18
        return ZStack {
            glassPlate(cornerRadius: size * 0.14)
                .frame(width: size * 0.68, height: size * 0.80)
                .overlay(alignment: .topTrailing) {
                    // 右上折角：淡色三角 + 折线。
                    ZStack {
                        Path { path in
                            path.move(to: CGPoint(x: 0, y: 0))
                            path.addLine(to: CGPoint(x: fold, y: 0))
                            path.addLine(to: CGPoint(x: fold, y: fold))
                            path.closeSubpath()
                        }
                        .fill(Color.secondary.opacity(0.30))
                        Path { path in
                            path.move(to: CGPoint(x: 0, y: 0))
                            path.addLine(to: CGPoint(x: fold, y: fold))
                        }
                        .stroke(Color.secondary.opacity(0.55),
                                lineWidth: 0.8)
                    }
                    .frame(width: fold, height: fold)
                    .padding(.top, 1)
                    .padding(.trailing, 1)
                }
            VStack(alignment: .leading, spacing: size * 0.10) {
                ForEach(Array(([0.42, 0.42, 0.28] as [CGFloat])
                                .enumerated()),
                        id: \.offset) { _, fraction in
                    Capsule()
                        .fill(Color.secondary.opacity(0.55))
                        .frame(width: size * fraction,
                               height: max(2, size * 0.045))
                }
            }
            .offset(y: size * 0.06)
        }
    }
}

/// 玻璃复选框（多选行用）：选中为强调色填充 + 白勾 +
/// 高光描边，未选为材质底 + 分隔线描边。纯指示器，
/// 点击与无障碍由外层行按钮负责。
struct GlassCheckbox: View {
    let isOn: Bool
    var size: CGFloat = 26

    var body: some View {
        ZStack {
            if isOn {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(LinearGradient(
                        colors: [AppTheme.accent.opacity(0.85),
                                 AppTheme.accent],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8,
                                         style: .continuous)
                            .stroke(LinearGradient(
                                colors: [Color.white.opacity(0.55),
                                         Color.white.opacity(0.15)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing),
                                    lineWidth: 0.8)
                    }
                    .shadow(color: AppTheme.accent.opacity(0.35),
                            radius: 5, y: 2)
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: 8,
                                         style: .continuous)
                            .stroke(AppTheme.separator, lineWidth: 1)
                    }
            }
            if isOn {
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.52, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .animation(AppAnimation.quick, value: isOn)
        .accessibilityHidden(true)
    }
}

/// 圆形玻璃按钮（媒体库右上排序/刷新、详情返回/更多等）。
/// tint 指定图标色；isSelected 时图标变强调色（排序/
/// 筛选生效态），tint 优先于 isSelected。
struct GlassCircleButton: View {
    let systemImage: String
    var size: CGFloat = 44
    var badgeCount: Int = 0
    var tint: Color? = nil
    var isSelected: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(tint ?? (isSelected
                                          ? AppTheme.accent : Color.primary))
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
            .brightness(configuration.isPressed ? 0.04 : 0)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(AppAnimation.quick, value: configuration.isPressed)
    }
}

/// 播放页液态玻璃按钮：胶囊玻璃材质 + 按压缩放提亮。
/// prominent 为强调色文字，普通为白字（深色画面/封面
/// 上使用）；普通页面按钮用 GlassCapsuleButtonStyle。
struct LiquidGlassButtonStyle: ButtonStyle {
    var prominent: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(prominent ? Color.accentColor : Color.white)
            .padding(.vertical, 13)
            .padding(.horizontal, 20)
            .frame(minHeight: 44)
            .liquidGlass(in: Capsule())
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .brightness(configuration.isPressed ? 0.04 : 0)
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

/// 类型/信息胶囊（玻璃观感但走廉价路线：材质底 +
/// 高光描边 + 微影，不用 glassEffect，网格里成批
/// 出现也不拖滚动；深浅色自适应）。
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
        .background(.ultraThinMaterial, in: Capsule())
        .overlay {
            Capsule().stroke(
                LinearGradient(
                    colors: [Color.primary.opacity(0.28),
                             Color.primary.opacity(0.07),
                             Color.primary.opacity(0.16)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing),
                lineWidth: 0.8)
        }
        .shadow(color: .black.opacity(0.08), radius: 4, y: 1)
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
                    .buttonStyle(GlassCapsuleButtonStyle(kind: .primary))
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 36)
        .padding(.vertical, 48)
        .transition(.opacity)
    }
}
