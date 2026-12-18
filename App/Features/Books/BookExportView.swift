import SwiftUI
import UniformTypeIdentifiers

struct BookExportView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: BookExportViewModel
    @State private var showsFolderPicker = false

    init(book: Book, source: BookSource?, initialChapters: [BookChapter]) {
        _model = StateObject(wrappedValue: BookExportViewModel(
            book: book, source: source, initialChapters: initialChapters
        ))
    }

    var body: some View {
        ReadingNavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "book.closed")
                            .font(.title2)
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.book.name).font(.headline)
                            if !model.book.author.isEmpty {
                                Text(model.book.author).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if model.book.origin == "local" {
                        Text("本地书籍直接读取现有文件中的全部章节。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else if model.source == nil {
                        Text("未找到这本书的书源，无法下载缺失章节。")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    } else {
                        Text("导出前会自动下载未缓存的章节，全部章节保存到本地后才开始生成文件。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("导出设置") {
                    Picker("导出格式", selection: $model.format) {
                        ForEach(BookExportFormat.allCases) { format in
                            Text(format.displayName).tag(format)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.isExporting)

                    Button {
                        showsFolderPicker = true
                    } label: {
                        HStack {
                            Label("导出文件夹", systemImage: "folder")
                            Spacer()
                            Text(model.selectedFolder?.lastPathComponent ?? "未选择")
                                .foregroundStyle(model.selectedFolder == nil ? .secondary : .primary)
                        }
                    }
                    .disabled(model.isExporting)

                    if let folder = model.selectedFolder {
                        Text(folder.path)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                if let progress = model.progress {
                    Section("进度") {
                        if progress.phase == .downloading, progress.total > 0 {
                            ProgressView(value: Double(progress.completed), total: Double(progress.total))
                        } else {
                            ProgressView()
                        }
                        Text(statusText(progress))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                if let result = model.result {
                    Section("导出完成") {
                        Label("已导出 \(result.chapterCount) 章", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(result.url.lastPathComponent)
                            .font(.headline)
                            .textSelection(.enabled)
                        Text(result.url.path)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                Section {
                    Button {
                        model.startExport()
                    } label: {
                        HStack {
                            Spacer()
                            if model.isExporting {
                                ProgressView()
                                    .padding(.trailing, 4)
                                Text("正在导出")
                            } else {
                                Text(model.result == nil ? "开始导出" : "再次导出")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(!canExport)
                }
            }
            .navigationTitle("导出书籍")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.result == nil ? "取消" : "完成") { dismiss() }
                        .disabled(model.isExporting)
                }
            }
        }
        .interactiveDismissDisabled(model.isExporting)
        .onDisappear { model.cleanup() }
        .fileImporter(
            isPresented: $showsFolderPicker,
            allowedContentTypes: [.folder]
        ) { result in
            switch result {
            case .success(let url):
                model.setFolder(url)
            case .failure(let error):
                model.errorMessage = error.localizedDescription
            }
        }
        .alert("导出失败", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("好") {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var canExport: Bool {
        model.selectedFolder != nil && !model.isExporting &&
            (model.book.origin == "local" || model.source != nil)
    }

    private func statusText(_ progress: BookExportProgress) -> String {
        switch progress.phase {
        case .preparing:
            return "正在准备目录…"
        case .downloading:
            if progress.completed >= progress.total, progress.total > 0 {
                return "全部章节已保存到本地，正在打包…"
            }
            if let title = progress.title, !title.isEmpty {
                return "正在下载 \(progress.completed + 1)/\(progress.total)：\(title)"
            }
            return "正在下载章节 \(progress.completed)/\(progress.total)"
        case .packaging:
            return "正在生成 \(model.format.displayName) 文件…"
        }
    }
}

@MainActor
final class BookExportViewModel: ObservableObject {
    let book: Book
    let source: BookSource?
    private let initialChapters: [BookChapter]
    private let service = BookExportService()
    private var exportTask: Task<Void, Never>?
    private var folderAccessActive = false

    @Published var format: BookExportFormat = .txt
    @Published var selectedFolder: URL?
    @Published var progress: BookExportProgress?
    @Published var isExporting = false
    @Published var errorMessage: String?
    @Published var result: BookExportResult?

    init(book: Book, source: BookSource?, initialChapters: [BookChapter]) {
        self.book = book
        self.source = source
        self.initialChapters = initialChapters
    }

    func setFolder(_ url: URL) {
        if let previous = selectedFolder, folderAccessActive {
            previous.stopAccessingSecurityScopedResource()
        }
        folderAccessActive = url.startAccessingSecurityScopedResource()
        selectedFolder = url
        result = nil
        errorMessage = nil
    }

    func startExport() {
        guard !isExporting else { return }
        guard let folder = selectedFolder else {
            errorMessage = "请先选择导出文件夹"
            return
        }
        guard book.origin == "local" || source != nil else {
            errorMessage = BookExportError.sourceUnavailable.localizedDescription
            return
        }
        errorMessage = nil
        result = nil
        isExporting = true
        progress = BookExportProgress(phase: .preparing)
        let format = format
        let book = book
        let source = source
        let initialChapters = initialChapters
        exportTask = Task { [weak self] in
            guard let self else { return }
            do {
                try Task.checkCancellation()
                var cached = initialChapters
                if cached.isEmpty, let database = try? LegadoDatabase.shared() {
                    cached = (try? await database.loadChapters(bookURL: book.bookUrl)) ?? []
                }
                try Task.checkCancellation()
                let chapters = try await service.resolveChapters(
                    book: book, source: source, cachedChapters: cached
                )
                let output = try await service.export(
                    book: book, chapters: chapters, source: source, format: format, to: folder
                ) { [weak self] update in
                    await MainActor.run {
                        self?.progress = update
                    }
                }
                try Task.checkCancellation()
                result = output
                isExporting = false
            } catch is CancellationError {
                isExporting = false
            } catch {
                errorMessage = error.localizedDescription
                isExporting = false
            }
        }
    }

    func cleanup() {
        exportTask?.cancel()
        exportTask = nil
        if folderAccessActive, let selectedFolder {
            selectedFolder.stopAccessingSecurityScopedResource()
        }
        folderAccessActive = false
    }
}
