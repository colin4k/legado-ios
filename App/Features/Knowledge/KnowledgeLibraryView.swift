import SwiftUI
import UIKit

struct KnowledgeSource: Equatable, Sendable {
    var bookTitle: String
    var bookURL: String
    var chapterTitle: String
    var chapterURL: String

    init(
        bookTitle: String = "",
        bookURL: String = "",
        chapterTitle: String = "",
        chapterURL: String = ""
    ) {
        self.bookTitle = bookTitle
        self.bookURL = bookURL
        self.chapterTitle = chapterTitle
        self.chapterURL = chapterURL
    }
}

/// 本机知识库的界面状态与读写入口。数据保存在 LegadoDatabase 的
/// knowledge_clips 表中，不随大模型配置一起上传。
@MainActor
final class KnowledgeBaseStore: ObservableObject {
    static let shared = KnowledgeBaseStore()

    @Published private(set) var clips: [KnowledgeClip] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private var database: LegadoDatabase?
    private var didLoad = false

    init(database: LegadoDatabase? = nil) {
        self.database = database
    }

    private func resolveDatabase() throws -> LegadoDatabase {
        if let database { return database }
        let value = try LegadoDatabase.shared()
        database = value
        return value
    }

    func load(force: Bool = false) async {
        guard force || !didLoad else { return }
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let db = try resolveDatabase()
            clips = try await db.loadKnowledgeClips()
            didLoad = true
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func addSelection(_ text: String, source: KnowledgeSource) async -> String? {
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return "没有可保存的文字。" }
        let clip = KnowledgeClip(
            content: content,
            kind: .selection,
            bookTitle: source.bookTitle,
            chapterTitle: source.chapterTitle.isEmpty ? nil : source.chapterTitle,
            bookURL: source.bookURL.isEmpty ? nil : source.bookURL,
            chapterURL: source.chapterURL.isEmpty ? nil : source.chapterURL
        )
        return await save(clip)
    }

    @discardableResult
    func addAIResult(
        _ text: String,
        sourceText: String,
        action: LLMTextActionKind,
        prompt: String?,
        source: KnowledgeSource
    ) async -> String? {
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return "没有可保存的结果。" }
        let clip = KnowledgeClip(
            content: content,
            sourceText: sourceText.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: .aiResult,
            action: action.rawValue,
            prompt: prompt?.trimmingCharacters(in: .whitespacesAndNewlines),
            bookTitle: source.bookTitle,
            chapterTitle: source.chapterTitle.isEmpty ? nil : source.chapterTitle,
            bookURL: source.bookURL.isEmpty ? nil : source.bookURL,
            chapterURL: source.chapterURL.isEmpty ? nil : source.chapterURL
        )
        return await save(clip)
    }

    private func save(_ clip: KnowledgeClip) async -> String? {
        do {
            let db = try resolveDatabase()
            try await db.saveKnowledgeClip(clip)
            clips.removeAll { $0.id == clip.id }
            clips.insert(clip, at: 0)
            errorMessage = nil
            return nil
        } catch {
            let message = error.localizedDescription
            errorMessage = message
            return message
        }
    }

    @discardableResult
    func delete(_ clip: KnowledgeClip) async -> Bool {
        do {
            let db = try resolveDatabase()
            try await db.removeKnowledgeClip(id: clip.id)
            clips.removeAll { $0.id == clip.id }
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func removeAll() async {
        do {
            let db = try resolveDatabase()
            try await db.removeAllKnowledgeClips()
            clips = []
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func clearError() {
        errorMessage = nil
    }
}

struct KnowledgeLibraryView: View {
    @StateObject private var store = KnowledgeBaseStore.shared
    @State private var query = ""
    @State private var showsClearConfirmation = false

    var body: some View {
        List {
            if store.isLoading && store.clips.isEmpty {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取知识库…").foregroundStyle(.secondary)
                    }
                }
            } else if visibleClips.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "books.vertical")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                             ? "还没有保存内容"
                             : "没有匹配的内容")
                            .font(.headline)
                        Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                             ? "在阅读页选中文字后点「存知识库」；理解、分析、翻译等生成结果也可以保存在这里。"
                             : "换个关键词试试。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, minHeight: 170)
                }
            } else {
                Section {
                    ForEach(visibleClips) { clip in
                        NavigationLink {
                            KnowledgeClipDetailView(clip: clip, store: store)
                        } label: {
                            KnowledgeClipRow(clip: clip)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                Task { await store.delete(clip) }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "全部内容" : "搜索结果")
                } footer: {
                    Text("共 \(visibleClips.count) 条 · 全部保存在本机")
                }
            }
        }
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索内容、书名或章节"
        )
        .navigationTitle("知识库")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button(role: .destructive) {
                        showsClearConfirmation = true
                    } label: {
                        Label("清空知识库", systemImage: "trash")
                    }
                    .disabled(store.clips.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("知识库操作")
            }
        }
        .task { await store.load() }
        .refreshable { await store.load(force: true) }
        .confirmationDialog(
            "清空知识库？",
            isPresented: $showsClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清空", role: .destructive) {
                Task { await store.removeAll() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会删除本机保存的全部摘录和 AI 结果，无法恢复。")
        }
        .alert(
            "知识库操作失败",
            isPresented: Binding(
                get: { store.errorMessage != nil },
                set: { if !$0 { store.clearError() } }
            )
        ) {
            Button("好") { store.clearError() }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }

    private var visibleClips: [KnowledgeClip] {
        store.clips.filter { $0.matches(query: query) }
    }
}

private struct KnowledgeClipRow: View {
    let clip: KnowledgeClip

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ReadingTheme.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(ReadingTheme.accent.opacity(0.12), in: Capsule())
                Spacer(minLength: 0)
                Text(clip.createdAt, style: .date)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(clip.content)
                .font(.body)
                .lineLimit(3)
                .foregroundStyle(.primary)
            Text(clip.sourceDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
    }

    private var label: String {
        guard clip.kind == .aiResult else { return clip.kind.title }
        if let raw = clip.action, let action = LLMTextActionKind(rawValue: raw) {
            return action == .custom ? "自定义" : action.title
        }
        return clip.kind.title
    }
}

private struct KnowledgeClipDetailView: View {
    @Environment(\.dismiss) private var dismiss
    let clip: KnowledgeClip
    @ObservedObject var store: KnowledgeBaseStore
    @State private var showsDeleteConfirmation = false
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                Text(clip.content)
                    .font(.body)
                    .lineSpacing(4)
                    .textSelection(.enabled)
            } header: {
                Text(label)
            } footer: {
                if let prompt = clip.prompt, !prompt.isEmpty {
                    Text("提示词：\(prompt)")
                }
            }

            if let sourceText = clip.sourceText, !sourceText.isEmpty {
                Section("选中原文") {
                    Text(sourceText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            Section("来源") {
                sourceRow("书籍", clip.bookTitle.isEmpty ? "未知" : clip.bookTitle)
                if let chapter = clip.chapterTitle, !chapter.isEmpty {
                    sourceRow("章节", chapter)
                }
                sourceRow("保存时间", clip.createdAt.formatted(date: .abbreviated, time: .shortened))
            }

            Section {
                Button {
                    UIPasteboard.general.string = clip.content
                    copied = true
                } label: {
                    Label(copied ? "已复制" : "复制内容", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                ReadingShareLink(item: clip.content) {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
                Button(role: .destructive) {
                    showsDeleteConfirmation = true
                } label: {
                    Label("删除这条内容", systemImage: "trash")
                }
            }
        }
        .navigationTitle(label)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "删除这条内容？",
            isPresented: $showsDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                Task {
                    if await store.delete(clip) {
                        dismiss()
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后无法恢复。")
        }
    }

    private var label: String {
        guard clip.kind == .aiResult else { return clip.kind.title }
        if let raw = clip.action, let action = LLMTextActionKind(rawValue: raw) {
            return action == .custom ? "自定义" : action.title
        }
        return clip.kind.title
    }

    private func sourceRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .multilineTextAlignment(.trailing)
        }
    }
}
