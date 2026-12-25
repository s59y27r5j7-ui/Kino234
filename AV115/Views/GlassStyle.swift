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
            // 标题去圆圈单纯文字：小字标题 + 计数/副文案
            // 同一行跟在后边，不再掉第二行、无底无边框。
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // 标题优先级最低：空间不够先截标题，
                    // 不许挤压右侧按键（曾把「选择」胶囊
                    // 挤成竖空胶囊、字消失）。
                    .layoutPriority(-1)
                if let subtitle {
                    // 部数/副文案保全不截断：窄屏先截标题，
                    // 「· 191 部」完整露出不被右侧按键挤掉。
                    Text("· \(subtitle)")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
            }
            .chromeTextShadow()
            Spacer(minLength: 8)
            // 右侧按键定死自然尺寸、优先级最高：新建/
            // 选择/排序/取消完整显示，永不被标题和
            // 部数挤压变形。其他调用处 trailing 为空，
            // 不受影响。
            trailing()
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)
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
    /// 液态玻璃（照系统 Dock）：透明，底下照片/列表
    /// 清晰透出来，不是毛玻璃糊层、不是深灰实心。
    /// iOS 26 用系统 glassEffect(.regular.interactive())；
    /// iOS 16–25 回退极低不透明度染色 + 高光渐变 +
    /// 亮描边 + 轻阴影，不用 material 模糊。
    @ViewBuilder
    func liquidGlass<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: shape)
        } else {
            self
                .background {
                    shape.fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.14),
                                     Color.white.opacity(0.04),
                                     Color.black.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing))
                }
                .overlay {
                    shape.stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.65),
                                     Color.white.opacity(0.14),
                                     Color.white.opacity(0.38)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing),
                        lineWidth: 0.9)
                }
                .shadow(color: .black.opacity(0.20), radius: 12, y: 4)
        }
    }

    /// 浮动顶/底栏文字可读性：压在封面照片上加轻阴影。
    func chromeTextShadow() -> some View {
        shadow(color: .black.opacity(0.28), radius: 5, y: 1)
    }

    /// 滚动内容全屏穿透：顶到底铺满屏幕，滚动时从
    /// 浮动液态玻璃顶/底栏与系统 Dock 底下穿过去
    /// 透出来；首尾留白由各页内容 padding 负责，
    /// 不用 safeAreaInset 实底栏截断内容。
    func fullBleedScroll() -> some View {
        ignoresSafeArea(.container, edges: [.top, .bottom])
    }

    /// 弹窗最上边液态玻璃过渡：呈现背景透明（露出
    /// 底下页面而非纯黑条）、导航栏无实底，顶部一条
    /// 透明液态玻璃高光边与下面页面连贯。只动最上边，
    /// 弹窗下面内容原样。
    @ViewBuilder
    func liquidGlassTopEdge() -> some View {
        let base = self
            .toolbarBackground(.hidden, for: .navigationBar)
            .overlay(alignment: .top) {
                Capsule()
                    .fill(LinearGradient(
                        colors: [Color.white.opacity(0.35),
                                 Color.white.opacity(0.05)],
                        startPoint: .top, endPoint: .bottom))
                    .frame(height: 5)
                    .padding(.horizontal, 90)
                    .padding(.top, 7)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        if #available(iOS 16.4, *) {
            base.presentationBackground(Color.clear)
        } else {
            base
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
                    shape.fill(Color.black.opacity(0.18))
                        .overlay { shape.fill(Color.white.opacity(0.08)) }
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

    /// 弹窗呈现背景透明：顶部露出底下页面，不留纯黑/纯白条。
    @ViewBuilder
    func liquidGlassSheet() -> some View {
        if #available(iOS 16.4, *) {
            self.presentationBackground(Color.clear)
        } else {
            self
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

/// 分段控件一比一照底部 Dock：透明液态玻璃轨道，
/// 选中气泡深色半透明、无白边描边，收在轨道内。
/// 轻点切换；按住拖动气泡跟手指横滑；按住时长按
/// 效果：气泡放大成透明液态透镜，上下超出轨道，
/// 边缘折射高光，底下文字透过透镜放大，松手弹簧
/// 吸附到最近一段并缩回轨道。气泡中心上下锁死。
/// 适用于 2–4 个选项（女优/女演员、登录方式共用）。
struct GlassSegmentedControl<T: Hashable>: View {
    let options: [(value: T, title: String)]
    @Binding var selection: T
    /// Dock 样式点选模式（女优/女演员）：轨道加高到
    /// Dock 比例（64）、每格图标在上文字在下、选中
    /// 气泡内嵌无描边（里边白边已去掉，只深色气泡）；
    /// 只点选切换，无长按、无手指滑动、无透镜，
    /// 点选后气泡移动动画保留。
    /// 登录页不传此参数，保持原拖动透镜行为不变。
    var tapOnlyDockStyle: Bool = false
    /// tapOnlyDockStyle 时每格图标（与 options 同序）。
    var icons: [String] = []
    @Environment(\.colorScheme) private var colorScheme
    /// 手指按下中（透镜展开）。
    @State private var isPressing = false
    /// 拖动中气泡中心 x（控件本地坐标）；nil 时停在
    /// 当前选中段中心。
    @State private var dragCenterX: CGFloat?

    init(options: [(value: T, title: String)],
         selection: Binding<T>,
         tapOnlyDockStyle: Bool = false,
         icons: [String] = []) {
        self.options = options
        self._selection = selection
        self.tapOnlyDockStyle = tapOnlyDockStyle
        self.icons = icons
    }

    private var selectedIndex: Int {
        options.firstIndex { $0.value == selection } ?? 0
    }

    /// Dock 选中气泡：深色半透明椭圆（浅色为浅灰
    /// 半透明）；展开成透镜时更透明，底下文字透出。
    private func bubbleFill(expanded: Bool) -> Color {
        if colorScheme == .dark {
            return Color.black.opacity(expanded ? 0.16 : 0.42)
        }
        return Color.white.opacity(expanded ? 0.22 : 0.55)
    }

    var body: some View {
        if tapOnlyDockStyle {
            dockTapOnlyBody
        } else {
            dragLensBody
        }
    }

    /// Dock 栏复刻（点选版）：透明液态玻璃轨道高 64，
    /// 选中气泡内嵌轨道（四边留 4）、圆角方块无描边
    /// （里边白边去掉）、图标文字蓝色；未选中透明底。
    /// 每格是普通按钮，只响应点按，不挂拖动/长按手势。
    private var dockTapOnlyBody: some View {
        GeometryReader { geometry in
            let count = max(options.count, 1)
            let segmentWidth = geometry.size.width / CGFloat(count)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.clear)
                    .frame(height: 64)
                    .liquidGlass(in: Capsule())
                // 选中气泡无描边：里边白边去掉，只留
                // 深色半透明内嵌气泡 + 轻阴影分层。
                RoundedRectangle(cornerRadius: 28,
                                 style: .continuous)
                    .fill(bubbleFill(expanded: false))
                    .shadow(
                        color: .black.opacity(
                            colorScheme == .dark ? 0.35 : 0.12),
                        radius: 5, y: 2)
                    .frame(width: max(segmentWidth - 8, 0),
                           height: 56)
                    .offset(x: segmentWidth
                            * CGFloat(selectedIndex) + 4)
                HStack(spacing: 0) {
                    ForEach(options.indices, id: \.self) { index in
                        let isSelected = index == selectedIndex
                        Button {
                            withAnimation(.spring(
                                response: 0.35,
                                dampingFraction: 0.8)) {
                                selection = options[index].value
                            }
                        } label: {
                            VStack(spacing: 3) {
                                Image(systemName: icons.indices
                                      .contains(index)
                                      ? icons[index]
                                      : "person.fill")
                                    .font(.system(
                                        size: 20, weight: .semibold))
                                Text(options[index].title)
                                    .font(.system(
                                        size: 13, weight: .semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                            .foregroundStyle(
                                isSelected
                                    ? AppTheme.accent
                                    : Color.primary.opacity(0.85))
                            .frame(maxWidth: .infinity)
                            .frame(height: 64)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(options[index].title)
                        .accessibilityAddTraits(
                            isSelected ? [.isSelected] : [])
                    }
                }
            }
            .animation(.spring(response: 0.35,
                               dampingFraction: 0.8),
                       value: selection)
        }
        .frame(height: 64)
    }

    private var dragLensBody: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let count = max(options.count, 1)
            let segmentWidth = width / CGFloat(count)
            let centerX = dragCenterX
                ?? (segmentWidth * (CGFloat(selectedIndex) + 0.5))
            // 展开 0→1 由 isPressing 动画驱动尺寸插值。
            let expand: CGFloat = isPressing ? 1 : 0
            let bubbleWidth = segmentWidth - 8 + 36 * expand
            let bubbleHeight: CGFloat = 40 + 36 * expand
            ZStack {
                // 轨道：透明液态玻璃照 Dock，无实心底。
                Capsule()
                    .fill(Color.clear)
                    .frame(height: 48)
                    .liquidGlass(in: Capsule())
                // 气泡/透镜：中心上下锁死在轨道中线，
                // 展开时上下超出轨道且不裁切。
                bubble(expanded: isPressing)
                    .frame(width: bubbleWidth, height: bubbleHeight)
                    .position(x: centerX, y: 24)
                // 标签层在透镜上方：靠近透镜中心的字
                // 放大（透镜放大感），最近一段变蓝。
                HStack(spacing: 0) {
                    ForEach(options.indices, id: \.self) { index in
                        let labelCenter = segmentWidth
                            * (CGFloat(index) + 0.5)
                        let proximity = max(
                            0, 1 - abs(centerX - labelCenter)
                                / max(segmentWidth, 1))
                        let isNearest = index == nearestIndex(
                            centerX: centerX,
                            segmentWidth: segmentWidth)
                        Text(options[index].title)
                            .font(.system(size: 15,
                                          weight: .semibold))
                            .foregroundStyle(
                                isNearest
                                    ? AppTheme.accent
                                    : Color.primary.opacity(0.85))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .scaleEffect(
                                1 + 0.22 * expand * proximity)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                    }
                }
                .allowsHitTesting(false)
            }
            .frame(height: 48)
            .contentShape(Rectangle())
            .gesture(dragGesture(width: width,
                                 segmentWidth: segmentWidth))
            .animation(.spring(response: 0.35,
                               dampingFraction: 0.8),
                       value: isPressing)
            .animation(.spring(response: 0.35,
                               dampingFraction: 0.8),
                       value: selection)
        }
        .frame(height: 48)
        // 透镜展开超出轨道上下边，不许被父级裁切。
        .zIndex(isPressing ? 2 : 0)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            options.map { $0.title }.joined(separator: " / "))
        .accessibilityValue(
            options.indices.contains(selectedIndex)
                ? options[selectedIndex].title : "")
        .accessibilityAdjustableAction { direction in
            let next: Int
            switch direction {
            case .increment:
                next = min(selectedIndex + 1, options.count - 1)
            case .decrement:
                next = max(selectedIndex - 1, 0)
            @unknown default:
                next = selectedIndex
            }
            if options.indices.contains(next) {
                selection = options[next].value
            }
        }
    }

    private func nearestIndex(centerX: CGFloat,
                              segmentWidth: CGFloat) -> Int {
        guard segmentWidth > 0, !options.isEmpty else { return 0 }
        let raw = Int((centerX / segmentWidth).rounded(.down))
        return min(max(raw, 0), options.count - 1)
    }

    /// 气泡本体：静止时深色半透明、无白边；展开时
    /// 透明液态透镜——iOS 26 系统 glassEffect 放大
    /// 透镜，低版本回退低不透明染色 + 折射彩边描边。
    @ViewBuilder
    private func bubble(expanded: Bool) -> some View {
        let shape = Capsule()
        if expanded {
            if #available(iOS 26.0, *) {
                shape.fill(bubbleFill(expanded: true))
                    .glassEffect(.regular.interactive(), in: shape)
                    .shadow(color: .black.opacity(0.25),
                            radius: 10, y: 4)
            } else {
                shape.fill(bubbleFill(expanded: true))
                    .overlay {
                        // 折射彩边：青/品红双描边微错位，
                        // 照 Dock 长按透镜边缘的色散感。
                        shape.stroke(
                            Color.cyan.opacity(0.55), lineWidth: 1.6)
                            .offset(x: -1.5)
                        shape.stroke(
                            Color.pink.opacity(0.45), lineWidth: 1.6)
                            .offset(x: 1.5)
                        shape.stroke(
                            LinearGradient(
                                colors: [Color.white.opacity(0.7),
                                         Color.white.opacity(0.1),
                                         Color.white.opacity(0.45)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing),
                            lineWidth: 1.2)
                    }
                    .shadow(color: .black.opacity(0.25),
                            radius: 10, y: 4)
            }
        } else {
            shape.fill(bubbleFill(expanded: false))
                .shadow(
                    color: .black.opacity(
                        colorScheme == .dark ? 0.35 : 0.12),
                    radius: 5, y: 2)
        }
    }

    /// 拖动手势：minimumDistance 0 按下即展开透镜
    /// （照 Dock 长按），气泡中心跟手指横向移动并
    /// clamp 在首尾段中心之间；松手吸附最近一段。
    /// 轻点（几乎不动）同样走松手吸附，落点即所选段。
    /// 本控件在浮动顶栏 overlay 里，不在滚动视图内，
    /// 纵向拖动不会与页面滚动抢手势；横向跟随只取
    /// location.x，手指上下移动不影响气泡中心。
    private func dragGesture(width: CGFloat,
                             segmentWidth: CGFloat)
        -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if !isPressing {
                    withAnimation(.spring(
                        response: 0.32, dampingFraction: 0.78)) {
                        isPressing = true
                    }
                }
                let half = segmentWidth / 2
                dragCenterX = min(
                    max(value.location.x, half),
                    max(width - half, half))
            }
            .onEnded { value in
                let half = segmentWidth / 2
                let endX = min(
                    max(value.location.x, half),
                    max(width - half, half))
                let index = nearestIndex(
                    centerX: endX, segmentWidth: segmentWidth)
                withAnimation(.spring(
                    response: 0.35, dampingFraction: 0.8)) {
                    if options.indices.contains(index) {
                        selection = options[index].value
                    }
                    dragCenterX = nil
                    isPressing = false
                }
            }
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
                    .fill(Color.white.opacity(0.08))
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

/// 类型/信息胶囊（透明液态玻璃 +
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
        .liquidGlass(in: Capsule())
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
