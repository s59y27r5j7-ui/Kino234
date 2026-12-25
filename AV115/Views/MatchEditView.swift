import SwiftUI

/// 「修改匹配」目标：已有条目，或未识别番号的文件。
enum MatchEditTarget: Identifiable {
    case entry(LibraryEntry)
    case unrecognized(VideoFile)

    var id: String {
        switch self {
        case .entry(let entry): return "entry-\(entry.id)"
        case .unrecognized(let file): return "file-\(file.id)"
        }
    }
}

/// 手动修改匹配信息：改番号重新刮削（走多数据源兜底链、严格匹配
/// 新番号），或手动编辑标题/女优/封面 URL 保存。保存后标记为
/// 手动匹配，重新扫描不被自动刮削覆盖；有封面即进影片库。
struct MatchEditView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    let target: MatchEditTarget
    /// 保存成功回调最终番号（合并到已有条目时可能与输入不同）。
    var onSaved: (String) -> Void = { _ in }

    @State private var code: String
    @State private var title: String
    @State private var actressesText: String
    @State private var coverURLText: String
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var isSettingCover = false
    /// 从 115 读取生成封面中 / 结果反馈（成功或失败原因）。
    @State private var isReadingPan115Cover = false
    @State private var pan115CoverMessage: String?
    /// 合并到已有影片：当前条目多文件时先选要合并的
    /// 那个文件（默认第一个）；目标影片搜索选择页。
    @State private var mergeFileID: String?
    @State private var showMergePicker = false
    /// 刮削/手动保存撞上已有同番号条目时的待确认选择。
    @State private var pendingDuplicate: PendingDuplicateMatch?

    private enum PendingMatchAction {
        case rescrape
        case manualSave
    }

    private struct PendingDuplicateMatch {
        let action: PendingMatchAction
        let existingCode: String
        let existingTitle: String
    }

    init(target: MatchEditTarget, onSaved: @escaping (String) -> Void = { _ in }) {
        self.target = target
        self.onSaved = onSaved
        switch target {
        case .entry(let entry):
            _code = State(initialValue: entry.code)
            _title = State(initialValue: entry.metadata?.title ?? "")
            _actressesText = State(
                initialValue: entry.effectiveLeadActress ?? "")
            _coverURLText = State(initialValue: entry.metadata?.coverURL ?? "")
        case .unrecognized:
            _code = State(initialValue: "")
            _title = State(initialValue: "")
            _actressesText = State(initialValue: "")
            _coverURLText = State(initialValue: "")
        }
    }

    private var targetEntry: LibraryEntry? {
        if case .entry(let entry) = target { return entry }
        return nil
    }

    private var fileName: String {
        switch target {
        case .entry(let entry): return entry.files.first?.name ?? entry.code
        case .unrecognized(let file): return file.name
        }
    }

    /// 当前条目/未识别文件的全部视频文件。
    private var currentFiles: [VideoFile] {
        switch target {
        case .entry(let entry):
            return store.entries.first { $0.id == entry.id }?.files
                ?? entry.files
        case .unrecognized(let file):
            return [file]
        }
    }

    /// 要合并到已有影片的当前文件（多文件时用户选的，
    /// 没选默认第一个）。
    private var mergeFile: VideoFile? {
        currentFiles.first { $0.id == mergeFileID }
            ?? currentFiles.first
    }

    private var trimmedCode: String {
        code.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(fileName)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Section("番号") {
                    TextField("如 ABC-123", text: $code)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.characters)
                    Button {
                        requestRescrape()
                    } label: {
                        Label("按此番号重新刮削", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .primary, compact: false))
                    .disabled(isWorking || trimmedCode.isEmpty)
                    Text("走全部数据源兜底链，严格匹配此番号；刮削成功后"
                         + "标记为手动匹配，重新扫描不会被覆盖。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("手动编辑") {
                    TextField("标题", text: $title)
                    TextField("主演女优", text: $actressesText)
                    TextField("封面图片 URL", text: $coverURLText)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    Button {
                        requestSaveManual()
                    } label: {
                        Label("保存手动匹配", systemImage: "checkmark.circle")
                    }
                    .buttonStyle(GlassCapsuleButtonStyle(
                        kind: .primary, compact: false))
                    .disabled(isWorking || trimmedCode.isEmpty)
                    Text("封面 URL 填写后会先下载校验再缓存；留空则沿用"
                         + "原封面。没有封面的条目先留在失败列表，"
                         + "补上封面后进影片库。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                mergeSection

                if let entry = targetEntry {
                    coverSection(entry)
                }

                if isWorking {
                    Section {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(store.progressText.isEmpty
                                 ? "处理中…" : store.progressText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .sheet(isPresented: $showMergePicker) {
                if let file = mergeFile {
                    MergeTargetPickerView(
                        sourceEntryID: targetEntry?.id,
                        sourceFile: file,
                        unrecognizedFile: {
                            if case .unrecognized(let file) = target {
                                return file
                            }
                            return nil
                        }(),
                        onMerged: { target in
                            onSaved(target.code)
                            dismiss()
                        })
                    .environmentObject(store)
                    .liquidGlassSheet()
                    .presentationDetents([.large])
                }
            }
            .confirmationDialog(
                pendingDuplicate.map {
                    "已有影片 \($0.existingCode)"
                } ?? "",
                isPresented: Binding(
                    get: { pendingDuplicate != nil },
                    set: { if !$0 { pendingDuplicate = nil } }),
                titleVisibility: .visible
            ) {
                Button("合并到已有影片") {
                    performPendingDuplicate(policy: .merge)
                }
                Button("单独保留") {
                    performPendingDuplicate(policy: .separate)
                }
                Button("取消", role: .cancel) {
                    pendingDuplicate = nil
                }
            } message: {
                if let pending = pendingDuplicate {
                    Text("媒体库已有同番号影片「\(pending.existingTitle)」。"
                         + "合并会把当前文件并到那部影片；"
                         + "单独保留则同番号分开两条，互不影响。")
                }
            }
            .navigationTitle("修改匹配")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .buttonStyle(GlassCapsuleButtonStyle(
                            kind: .normal, compact: true))
                        .disabled(isWorking)
                }
            }
        }
        .immersiveStatusBar()
    }

    /// 合并到已有影片：核对摘到未归类的文件可直接并到
    /// 媒体库已有那部，不用刮削；不选合并则照常按番号
    /// 重新刮削/手动保存成单独一部。
    @ViewBuilder
    private var mergeSection: some View {
        Section("合并到已有影片") {
            if currentFiles.count > 1 {
                Text("当前条目有 \(currentFiles.count) 个文件，"
                     + "先选要合并的那个，其余留在当前条目。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(currentFiles) { file in
                    Button {
                        mergeFileID = file.id
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: mergeFile?.id == file.id
                                  ? "checkmark.circle.fill"
                                  : "circle")
                                .foregroundStyle(
                                    mergeFile?.id == file.id
                                    ? Color.accentColor
                                    : Color.secondary)
                            Text(file.name)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                        }
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .glassRowLabel()
                        .hitRect()
                    }
                    .buttonStyle(PressScaleButtonStyle(scale: 0.99))
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(
                        top: 4, leading: 16, bottom: 4, trailing: 16))
                    .disabled(isWorking)
                }
            }
            Button {
                showMergePicker = true
            } label: {
                Label("选择要合并到的影片",
                      systemImage: "arrow.triangle.merge")
            }
            .buttonStyle(GlassCapsuleButtonStyle(
                kind: .normal, compact: false))
            .disabled(isWorking || mergeFile == nil)
            Text("把当前视频文件合并到媒体库已有的那部影片，"
                 + "字幕跟着过去，目标影片信息和封面不动。"
                 + "不合并就用上方按番号重新刮削，正常识别成单独一部。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// 重新刮削前先查同番号已有条目：有就弹窗让用户
    /// 选合并/单独保留，没有就直接正常刮削。
    private func requestRescrape() {
        if let existing = store.existingEntry(
            forManualCode: trimmedCode,
            excludingEntryID: targetEntry?.id) {
            pendingDuplicate = PendingDuplicateMatch(
                action: .rescrape,
                existingCode: existing.code,
                existingTitle: existing.displayTitle)
        } else {
            Task { await rescrape(policy: .merge) }
        }
    }

    private func requestSaveManual() {
        if let existing = store.existingEntry(
            forManualCode: trimmedCode,
            excludingEntryID: targetEntry?.id) {
            pendingDuplicate = PendingDuplicateMatch(
                action: .manualSave,
                existingCode: existing.code,
                existingTitle: existing.displayTitle)
        } else {
            Task { await saveManual(policy: .merge) }
        }
    }

    private func performPendingDuplicate(
        policy: ManualMergePolicy) {
        guard let pending = pendingDuplicate else { return }
        pendingDuplicate = nil
        Task {
            switch pending.action {
            case .rescrape:
                await rescrape(policy: policy)
            case .manualSave:
                await saveManual(policy: policy)
            }
        }
    }

    /// 只保存主演女优（第一个名字），与分类/详情口径一致。
    private var parsedActresses: [String] {
        let names = actressesText
            .components(separatedBy: CharacterSet(charactersIn: ",，、/;；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return names.first.map { [$0] } ?? []
    }

    /// 主封面来源：刮削封面，或 115 文件生成的封面。
    /// 点选立即下载校验并持久化（不依赖上方保存按钮），
    /// 列表与详情都优先显示所选主封面。
    @ViewBuilder
    private func coverSection(_ entry: LibraryEntry) -> some View {
        // 从 store 取最新条目，选完立即刷新勾选状态。
        let current = store.entries.first { $0.id == entry.id }
            ?? entry
        let panFiles = current.filesWithPan115Cover
        Section("主封面") {
            Button {
                setCover(code: current.id, fileID: nil)
            } label: {
                HStack {
                    Text("刮削封面")
                        .foregroundStyle(.primary)
                    Spacer()
                    if current.preferredPan115CoverFileID == nil
                        && !current.usesFrameCover {
                        Image(systemName: "checkmark")
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 28)
                .glassRowLabel()
                .hitRect()
            }
            .buttonStyle(PressScaleButtonStyle(scale: 0.99))
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(
                top: 4, leading: 16, bottom: 4, trailing: 16))
            .disabled(isWorking || isSettingCover)
            ForEach(panFiles) { file in
                Button {
                    setCover(code: current.id, fileID: file.id)
                } label: {
                    HStack(spacing: 10) {
                        CachedImageView(
                            code: current.id,
                            urlString: file.thumbURL,
                            // 预览按文件分开缓存，避免多文件时
                            // 互相冒充；选定后主封面另存独立键。
                            cacheKey: "pan-preview-\(file.id)",
                            mode: .fill, maxPixelDimension: 300)
                            .frame(width: 54, height: 40)
                            .clipped()
                            .cornerRadius(6)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("115 封面")
                            Text(file.name)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if current.preferredPan115CoverFileID == file.id {
                            Image(systemName: "checkmark")
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassRowLabel()
                    .hitRect()
                }
                .buttonStyle(PressScaleButtonStyle(scale: 0.99))
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(
                    top: 4, leading: 16, bottom: 4, trailing: 16))
                .disabled(isWorking || isSettingCover)
            }
            if current.usesFrameCover {
                HStack(spacing: 10) {
                    CachedImageView(
                        code: current.id, urlString: nil,
                        cacheKey: CoverCache.frameCacheKey(
                            for: current.id),
                        mode: .fill, maxPixelDimension: 300,
                        revision: store.coverRevision)
                        .frame(width: 54, height: 40)
                        .clipped()
                        .cornerRadius(6)
                    Text("视频帧封面")
                    Spacer()
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
            // 手动入口：用户点了才去 115 拉该影片文件的生成
            // 封面（旧缓存无 thumbURL 时靠它补齐，不用重新导入，
            // 也不自动批量拉取；生成封面读不到时同一次点击内
            // 截视频一帧作主封面兜底）。
            Button {
                readPan115Cover(code: current.id)
            } label: {
                HStack(spacing: 8) {
                    if isReadingPan115Cover {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.down.circle")
                    }
                    Text(isReadingPan115Cover
                         ? (store.pan115CoverReadStage
                            ?? "正在从 115 读取封面…")
                         : "从 115 读取封面")
                        .lineLimit(2)
                }
                .frame(minHeight: 28)
            }
            .buttonStyle(GlassCapsuleButtonStyle(
                kind: .normal, compact: true))
            .disabled(isWorking || isSettingCover
                      || isReadingPan115Cover)
            if let pan115CoverMessage {
                Text(pan115CoverMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if panFiles.isEmpty {
                Text("暂无 115 生成封面，点上方按钮从 115 读取。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("选 115 封面后，海报墙、详情与最近观看都以它"
                     + "为主封面；切回刮削封面随时可改。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if isSettingCover {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在下载 115 封面…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 从 115 读取生成封面：成功后本节即可选为 主封面；
    /// 失败把明确原因显示在按钮下方。
    private func readPan115Cover(code: String) {
        guard !isReadingPan115Cover else { return }
        isReadingPan115Cover = true
        pan115CoverMessage = nil
        Task {
            do {
                let outcome = try await store.backfillPan115Thumbs(
                    code: code)
                pan115CoverMessage = outcome.message
            } catch {
                pan115CoverMessage =
                    "读取失败：\(error.localizedDescription)"
            }
            isReadingPan115Cover = false
        }
    }

    private func setCover(code: String, fileID: String?) {
        guard !isSettingCover else { return }
        isSettingCover = true
        errorMessage = nil
        Task {
            do {
                pan115CoverMessage =
                    try await store.setPreferredPan115Cover(
                        code: code, fileID: fileID)
            } catch {
                errorMessage = error.localizedDescription
            }
            isSettingCover = false
        }
    }

    private func rescrape(policy: ManualMergePolicy) async {
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            let finalCode: String
            switch target {
            case .entry(let entry):
                finalCode = try await store.rematchEntry(
                    code: entry.id, newCode: trimmedCode,
                    mergePolicy: policy)
            case .unrecognized(let file):
                finalCode = try await store.matchUnrecognizedFile(
                    file, newCode: trimmedCode, mergePolicy: policy)
            }
            onSaved(finalCode)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveManual(policy: ManualMergePolicy) async {
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            let finalCode: String
            switch target {
            case .entry(let entry):
                finalCode = try await store.saveManualEntry(
                    code: entry.id, newCode: trimmedCode, title: title,
                    actresses: parsedActresses,
                    coverURLString: coverURLText, mergePolicy: policy)
            case .unrecognized(let file):
                finalCode = try await store.saveManualUnrecognizedFile(
                    file, newCode: trimmedCode, title: title,
                    actresses: parsedActresses,
                    coverURLString: coverURLText, mergePolicy: policy)
            }
            onSaved(finalCode)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}


/// 合并目标选择页：搜索已有影片（番号/标题/主演），
/// 点选后确认才合并。排除当前条目本身，不显示封面，
/// 行内只给番号、标题/主演、文件数供核对。
struct MergeTargetPickerView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    let sourceEntryID: String?
    let sourceFile: VideoFile
    let unrecognizedFile: VideoFile?
    var onMerged: (LibraryEntry) -> Void = { _ in }

    @State private var searchText = ""
    @State private var pendingTarget: LibraryEntry?
    @State private var errorMessage: String?
    @State private var isWorking = false

    private var candidates: [LibraryEntry] {
        let keyword = searchText
            .trimmingCharacters(in: .whitespaces)
        let filtered = store.entries.filter { entry in
            guard entry.id != sourceEntryID else { return false }
            guard !keyword.isEmpty else { return true }
            return entry.code.localizedCaseInsensitiveContains(keyword)
                || entry.displayTitle
                    .localizedCaseInsensitiveContains(keyword)
                || (entry.effectiveLeadActress ?? "")
                    .localizedCaseInsensitiveContains(keyword)
        }
        return filtered.sorted {
            $0.code != $1.code ? $0.code < $1.code
                : $0.id < $1.id
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("当前文件：\(sourceFile.name)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if candidates.isEmpty {
                    Text("没有符合条件的影片")
                        .foregroundStyle(.secondary)
                }
                // 库大时只渲染前 300 条，搜索缩小范围；
                // 避免整库列表一次全量建行卡顿。
                ForEach(Array(candidates.prefix(300))) { entry in
                    Button {
                        pendingTarget = entry
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.code)
                                    .font(.system(size: 16,
                                                  weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(subtitle(for: entry))
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Text("\(entry.files.count) 个文件")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .glassRowLabel()
                        .hitRect()
                    }
                    .buttonStyle(PressScaleButtonStyle(scale: 0.99))
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(
                        top: 4, leading: 16, bottom: 4, trailing: 16))
                    .disabled(isWorking)
                }
                if candidates.count > 300 {
                    Text("还有 \(candidates.count - 300) 部，"
                         + "输入番号/标题/演员搜索缩小范围。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(AppTheme.groupedBackground
                .ignoresSafeArea())
            .searchable(text: $searchText,
                        prompt: "搜索番号 / 标题 / 演员")
            .navigationTitle("合并到已有影片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .buttonStyle(GlassCapsuleButtonStyle(
                            kind: .normal, compact: true))
                        .disabled(isWorking)
                }
            }
            .confirmationDialog(
                pendingTarget.map { "合并到「\($0.code)」？" }
                    ?? "",
                isPresented: Binding(
                    get: { pendingTarget != nil },
                    set: { if !$0 { pendingTarget = nil } }),
                titleVisibility: .visible
            ) {
                Button("合并") { performMerge() }
                Button("取消", role: .cancel) {
                    pendingTarget = nil
                }
            } message: {
                if let target = pendingTarget {
                    Text("把「\(sourceFile.name)」合并到"
                         + "「\(target.code) \(target.displayTitle)」。"
                         + "目标影片信息、封面、归类不动，"
                         + "当前条目同步减少这个文件。")
                }
            }
        }
        .immersiveStatusBar()
    }

    private func subtitle(for entry: LibraryEntry) -> String {
        let lead = entry.effectiveLeadActress ?? ""
        if lead.isEmpty { return entry.displayTitle }
        return "\(entry.displayTitle) · \(lead)"
    }

    private func performMerge() {
        guard let target = pendingTarget else { return }
        pendingTarget = nil
        isWorking = true
        errorMessage = nil
        do {
            try store.mergeFileIntoExistingEntry(
                sourceEntryID: sourceEntryID,
                unrecognizedFile: unrecognizedFile,
                fileID: sourceFile.id,
                targetEntryID: target.id)
            isWorking = false
            onMerged(target)
            dismiss()
        } catch {
            isWorking = false
            errorMessage = error.localizedDescription
        }
    }
}
