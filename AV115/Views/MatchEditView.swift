import SwiftUI

/// 「修改匹配」目标：已有条目，或未识别番号的文件。
enum MatchEditTarget: Identifiable {
    case entry(LibraryEntry)
    case unrecognized(VideoFile)

    var id: String {
        switch self {
        case .entry(let entry): return "entry-\(entry.code)"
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
                        Task { await rescrape() }
                    } label: {
                        Label("按此番号重新刮削", systemImage: "arrow.clockwise")
                    }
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
                        Task { await saveManual() }
                    } label: {
                        Label("保存手动匹配", systemImage: "checkmark.circle")
                    }
                    .disabled(isWorking || trimmedCode.isEmpty)
                    Text("封面 URL 填写后会先下载校验再缓存；留空则沿用"
                         + "原封面。没有封面的条目先留在失败列表，"
                         + "补上封面后进影片库。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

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
            .navigationTitle("修改匹配")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isWorking)
                }
            }
        }
        .immersiveStatusBar()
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
        let current = store.entries.first { $0.code == entry.code }
            ?? entry
        let panFiles = current.filesWithPan115Cover
        Section("主封面") {
            Button {
                setCover(code: current.code, fileID: nil)
            } label: {
                HStack {
                    Text("刮削封面")
                    Spacer()
                    if current.preferredPan115CoverFileID == nil
                        && !current.usesFrameCover {
                        Image(systemName: "checkmark")
                            .foregroundStyle(Color.accentColor)
                    }
                }
            }
            .disabled(isWorking || isSettingCover)
            ForEach(panFiles) { file in
                Button {
                    setCover(code: current.code, fileID: file.id)
                } label: {
                    HStack(spacing: 10) {
                        CachedImageView(
                            code: current.code,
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
                }
                .disabled(isWorking || isSettingCover)
            }
            if current.usesFrameCover {
                HStack(spacing: 10) {
                    CachedImageView(
                        code: current.code, urlString: nil,
                        cacheKey: CoverCache.frameCacheKey(
                            for: current.code),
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
                readPan115Cover(code: current.code)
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
                }
            }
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

    private func rescrape() async {
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            let finalCode: String
            switch target {
            case .entry(let entry):
                finalCode = try await store.rematchEntry(
                    code: entry.code, newCode: trimmedCode)
            case .unrecognized(let file):
                finalCode = try await store.matchUnrecognizedFile(
                    file, newCode: trimmedCode)
            }
            onSaved(finalCode)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveManual() async {
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            let finalCode: String
            switch target {
            case .entry(let entry):
                finalCode = try await store.saveManualEntry(
                    code: entry.code, newCode: trimmedCode, title: title,
                    actresses: parsedActresses, coverURLString: coverURLText)
            case .unrecognized(let file):
                finalCode = try await store.saveManualUnrecognizedFile(
                    file, newCode: trimmedCode, title: title,
                    actresses: parsedActresses, coverURLString: coverURLText)
            }
            onSaved(finalCode)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
