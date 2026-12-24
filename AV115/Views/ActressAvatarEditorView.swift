import SwiftUI
import UIKit

/// 头像编辑目标：演员名 + 她归类下的影片（选封面用）。
struct ActressAvatarEditTarget: Identifiable {
    let name: String
    let entries: [LibraryEntry]
    var id: String { name }
}

/// 自定义头像编辑：从归类影片里选一部，编辑底图
/// 必须是该影片的高清帧原图（已有高清帧封面直接用，
/// 没有现截），绝不拿低清封面缩略图放大。方形框内
/// 拖动/双指缩放截取，保存后效果与 JavDB 头像同规格。
/// 排版按确认预览：选封面行 → 大方框截取 → 保存后
/// 效果 → 蓝色保存钮；iPad/横屏宽窗左右分栏，
/// 手机竖屏上下排，全部复用 Noir 现有颜色/圆角/间距。
struct ActressAvatarEditorView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    let target: ActressAvatarEditTarget

    @State private var selectedCode: String?
    @State private var sourceImage: UIImage?
    @State private var isLoadingFrame = false
    @State private var errorText: String?
    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var dragStartOffset: CGSize = .zero
    @State private var pinchStartScale: CGFloat = 1
    @State private var cropSide: CGFloat = 320
    @State private var isSaving = false
    @State private var showCategoryPrompt = false

    private var selectedEntry: LibraryEntry? {
        target.entries.first { $0.code == selectedCode }
            ?? target.entries.first
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if geometry.size.width >= 760 {
                        HStack(alignment: .top, spacing: 24) {
                            VStack(alignment: .leading,
                                   spacing: 18) {
                                coverChoices
                                cropSection(
                                    side: min(
                                        geometry.size.width * 0.52,
                                        560))
                            }
                            VStack(alignment: .leading,
                                   spacing: 18) {
                                finalPreview
                                saveButton
                            }
                            .frame(width: 300)
                        }
                    } else {
                        coverChoices
                        cropSection(
                            side: min(
                                geometry.size.width
                                    - AppTheme.pagePadding * 2,
                                520))
                        finalPreview
                        saveButton
                    }
                    if let errorText {
                        errorCard(errorText)
                    }
                }
                .padding(.horizontal, AppTheme.pagePadding)
                .padding(.top, 18)
                .padding(.bottom, 28)
                .frame(maxWidth: 980)
                .frame(maxWidth: .infinity)
            }
        }
        .background(AppTheme.background.ignoresSafeArea())
        .task {
            if selectedCode == nil {
                selectedCode = target.entries.first?.code
            }
            if sourceImage == nil, let entry = selectedEntry {
                await loadFrame(entry)
            }
        }
        .confirmationDialog(
            "保存后归类为",
            isPresented: $showCategoryPrompt,
            titleVisibility: .visible
        ) {
            Button("女优") {
                store.setActressCategory(
                    target.name, category: .actress)
                dismiss()
            }
            Button("女演员") {
                store.setActressCategory(
                    target.name, category: .performer)
                dismiss()
            }
            Button("稍后再选", role: .cancel) {
                dismiss()
            }
        } message: {
            Text("「\(target.name)」的头像已保存。选好分类后，"
                 + "她会出现在对应页面；之后长按卡片可改。")
        }
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text("编辑头像")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(.primary)
                Text("\(target.name) · 选择封面")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button("取消") { dismiss() }
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(minWidth: 52, minHeight: 44)
                .contentShape(Rectangle())
        }
    }

    /// 选影片行：封面缩略图只用来选哪部影片，
    /// 点中后加载该影片高清帧作编辑底图。
    private var coverChoices: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("选择影片")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(target.entries) { entry in
                        Button {
                            selectedCode = entry.code
                            Task { await loadFrame(entry) }
                        } label: {
                            VStack(spacing: 6) {
                                CachedImageView(
                                    code: entry.code,
                                    urlString: entry.posterURL,
                                    cacheKey: entry.posterCacheKey,
                                    mode: .fill,
                                    cropRightHalf:
                                        entry.posterNeedsRightHalfCrop,
                                    maxPixelDimension: 360,
                                    revision: store.coverRevision)
                                    .frame(width: 104, height: 140)
                                    .clipped()
                                    .cornerRadius(12)
                                    .overlay {
                                        RoundedRectangle(
                                            cornerRadius: 12,
                                            style: .continuous)
                                            .stroke(
                                                selectedEntry?.code
                                                    == entry.code
                                                    ? Color.accentColor
                                                    : Color.clear,
                                                lineWidth: 3)
                                    }
                                Text(entry.code)
                                    .font(.system(
                                        size: 12,
                                        weight: .medium))
                                    .foregroundStyle(
                                        selectedEntry?.code
                                            == entry.code
                                            ? Color.accentColor
                                            : Color.secondary)
                                    .lineLimit(1)
                                    .frame(width: 104)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(
                            PressScaleButtonStyle(scale: 0.97))
                        .accessibilityLabel(
                            "用 \(entry.code) 的高清帧编辑头像")
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func cropSection(side: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("拖动缩放，方框内就是最终头像")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
            ZStack {
                AppTheme.cardBackground
                if let sourceImage {
                    cropImage(sourceImage, side: side)
                } else if isLoadingFrame {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(store.pan115CoverReadStage
                             ?? "正在加载高清帧…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "photo")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text("选一部影片加载高清帧")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if isLoadingFrame, sourceImage != nil {
                    Color.black.opacity(0.35)
                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(.white)
                        Text(store.pan115CoverReadStage
                             ?? "正在加载高清帧…")
                            .font(.footnote)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                }
                // 三分网格线，与预览一致。
                Path { path in
                    for fraction: CGFloat in [1.0 / 3.0, 2.0 / 3.0] {
                        path.move(to: CGPoint(
                            x: side * fraction, y: 0))
                        path.addLine(to: CGPoint(
                            x: side * fraction, y: side))
                        path.move(to: CGPoint(
                            x: 0, y: side * fraction))
                        path.addLine(to: CGPoint(
                            x: side, y: side * fraction))
                    }
                }
                .stroke(Color.white.opacity(0.45), lineWidth: 1)
                .allowsHitTesting(false)
            }
            .frame(width: side, height: side)
            .clipped()
            .cornerRadius(18)
            .overlay {
                RoundedRectangle(cornerRadius: 18,
                                 style: .continuous)
                    .stroke(Color.white.opacity(0.85),
                            lineWidth: 2)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(dragGesture(side: side))
            .simultaneousGesture(pinchGesture(side: side))
            .onAppear { cropSide = side }
            .onChange(of: side) { cropSide = $0 }
            .frame(maxWidth: .infinity)
        }
    }

    /// 高清帧在方框内等比填满显示（不拉伸），
    /// scale/offset 即用户截取变换。
    private func cropImage(_ image: UIImage,
                           side: CGFloat) -> some View {
        let aspect = image.size.height > 0
            ? image.size.width / image.size.height : 1
        let displayWidth = side * max(1, aspect)
        let displayHeight = side * max(1, 1 / max(aspect, 0.01))
        return Image(uiImage: image)
            .resizable()
            .interpolation(.high)
            .frame(width: displayWidth, height: displayHeight)
            .scaleEffect(scale)
            .offset(offset)
            .allowsHitTesting(false)
    }

    private var finalPreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("保存后效果")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
            HStack(alignment: .top, spacing: 16) {
                VStack(spacing: 8) {
                    ZStack {
                        AppTheme.cardBackground
                        if let sourceImage {
                            let side: CGFloat = 150
                            let aspect = sourceImage.size.height > 0
                                ? sourceImage.size.width
                                    / sourceImage.size.height : 1
                            Image(uiImage: sourceImage)
                                .resizable()
                                .interpolation(.high)
                                .frame(
                                    width: side * max(1, aspect),
                                    height: side * max(
                                        1, 1 / max(aspect, 0.01)))
                                .scaleEffect(scale)
                                .offset(
                                    x: offset.width * side
                                        / max(cropSide, 1),
                                    y: offset.height * side
                                        / max(cropSide, 1))
                        } else {
                            Image(systemName: "person.crop.rectangle")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 150, height: 150)
                    .clipped()
                    .cornerRadius(12)
                    Text(target.name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(width: 150)
                        .multilineTextAlignment(.center)
                    Text("\(target.entries.count) 部")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("和 JavDB 头像一致")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("同大小 · 同圆角\n铺满不留边 · 不拉伸\n无图标 · 无自定义标记")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .lineSpacing(4)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppTheme.cardBackground,
                            in: RoundedRectangle(
                                cornerRadius: 18,
                                style: .continuous))
            }
        }
    }

    private var saveButton: some View {
        Button {
            save()
        } label: {
            if isSaving {
                ProgressView().tint(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
            } else {
                Text("保存头像")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(sourceImage == nil || isLoadingFrame || isSaving)
    }

    private func errorCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(text, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.red)
            if let entry = selectedEntry {
                Button("重试加载高清帧") {
                    Task { await loadFrame(entry) }
                }
                .font(.footnote.bold())
            }
            Text("也可以换一部影片再试。不会用低清封面凑头像。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 16,
                                         style: .continuous))
    }

    // MARK: 加载高清帧

    private func loadFrame(_ entry: LibraryEntry) async {
        guard !isLoadingFrame else { return }
        isLoadingFrame = true
        errorText = nil
        defer { isLoadingFrame = false }
        do {
            let data = try await store.hdFrameJPEGForAvatar(
                entry: entry)
            guard let image = UIImage(data: data) else {
                throw NSError(
                    domain: "ActressAvatarEditor", code: 0,
                    userInfo: [NSLocalizedDescriptionKey:
                        "高清帧图片无法打开，换一部影片再试"])
            }
            // 方向归一化 + 编辑尺寸上限 1920，截取坐标
            // 与像素一一对应；原图更高清时保存仍取
            // 截取区原生像素（上限 1080 方图）。
            sourceImage = Self.normalized(image, maxDimension: 1920)
            scale = 1
            offset = .zero
            dragStartOffset = .zero
            pinchStartScale = 1
        } catch {
            if !(error is CancellationError) {
                errorText = "高清帧加载失败："
                    + error.localizedDescription
            }
        }
    }

    private static func normalized(_ image: UIImage,
                                   maxDimension: CGFloat) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let factor = min(1, maxDimension / max(size.width, size.height))
        let target = CGSize(width: size.width * factor,
                            height: size.height * factor)
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    // MARK: 手势与截取

    private func clampedOffset(_ value: CGSize,
                               side: CGFloat) -> CGSize {
        guard let sourceImage else { return .zero }
        let aspect = sourceImage.size.height > 0
            ? sourceImage.size.width / sourceImage.size.height : 1
        let displayWidth = side * max(1, aspect) * scale
        let displayHeight = side * max(
            1, 1 / max(aspect, 0.01)) * scale
        let maxX = max(0, (displayWidth - side) / 2)
        let maxY = max(0, (displayHeight - side) / 2)
        return CGSize(
            width: min(max(value.width, -maxX), maxX),
            height: min(max(value.height, -maxY), maxY))
    }

    private func dragGesture(side: CGFloat) -> some Gesture {
        DragGesture()
            .onChanged { value in
                offset = clampedOffset(
                    CGSize(
                        width: dragStartOffset.width
                            + value.translation.width,
                        height: dragStartOffset.height
                            + value.translation.height),
                    side: side)
            }
            .onEnded { _ in dragStartOffset = offset }
    }

    private func pinchGesture(side: CGFloat) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
                scale = min(max(pinchStartScale * value, 1), 5)
                offset = clampedOffset(offset, side: side)
            }
            .onEnded { _ in
                pinchStartScale = scale
                dragStartOffset = offset
            }
    }

    /// 按当前变换从高清帧原生像素截方图，
    /// 输出边长 = 截取区原生像素（上限 1080）。
    private func croppedJPEG() -> Data? {
        guard let sourceImage,
              let cg = sourceImage.cgImage else { return nil }
        let pixelWidth = CGFloat(cg.width)
        let pixelHeight = CGFloat(cg.height)
        guard pixelWidth > 0, pixelHeight > 0, cropSide > 0
        else { return nil }
        let aspect = pixelWidth / pixelHeight
        let displayWidth = cropSide * max(1, aspect) * scale
        let pointsPerPixel = displayWidth / pixelWidth
        guard pointsPerPixel > 0 else { return nil }
        let cropPixels = cropSide / pointsPerPixel
        let centerX = pixelWidth / 2 - offset.width / pointsPerPixel
        let centerY = pixelHeight / 2 - offset.height / pointsPerPixel
        var rect = CGRect(
            x: centerX - cropPixels / 2,
            y: centerY - cropPixels / 2,
            width: cropPixels, height: cropPixels)
        rect.origin.x = min(
            max(rect.origin.x, 0), pixelWidth - rect.width)
        rect.origin.y = min(
            max(rect.origin.y, 0), pixelHeight - rect.height)
        guard rect.width > 0, rect.height > 0,
              let cropped = cg.cropping(to: rect) else {
            return nil
        }
        var image = UIImage(cgImage: cropped)
        if cropped.width > 1080 {
            let renderer = UIGraphicsImageRenderer(
                size: CGSize(width: 1080, height: 1080))
            image = renderer.image { _ in
                image.draw(in: CGRect(
                    x: 0, y: 0, width: 1080, height: 1080))
            }
        }
        return image.jpegData(compressionQuality: 0.92)
    }

    private func save() {
        guard !isSaving, let jpeg = croppedJPEG() else {
            errorText = "截取失败，请调整位置后重试"
            return
        }
        isSaving = true
        defer { isSaving = false }
        do {
            let needsPrompt = try store.saveCustomAvatar(
                name: target.name, jpegData: jpeg)
            if needsPrompt {
                showCategoryPrompt = true
            } else {
                dismiss()
            }
        } catch {
            errorText = error.localizedDescription
        }
    }
}
