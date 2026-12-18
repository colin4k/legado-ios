import Foundation

public enum KnowledgeClipKind: String, Codable, CaseIterable, Sendable {
    case selection
    case aiResult

    public var title: String {
        switch self {
        case .selection: "摘录"
        case .aiResult: "AI 结果"
        }
    }
}

/// 一条保存在本机知识库中的阅读摘录或 AI 生成结果。
public struct KnowledgeClip: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var content: String
    /// 保存 AI 结果时记录对应的选中原文，便于回溯上下文。
    public var sourceText: String?
    public var kind: KnowledgeClipKind
    /// 产生这条结果的阅读器动作（LLMTextActionKind 的 rawValue）。
    public var action: String?
    /// 生成时使用的提示词；内置预设动作可为空。
    public var prompt: String?
    public var bookTitle: String
    public var chapterTitle: String?
    public var bookURL: String?
    public var chapterURL: String?
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        content: String,
        sourceText: String? = nil,
        kind: KnowledgeClipKind = .selection,
        action: String? = nil,
        prompt: String? = nil,
        bookTitle: String = "",
        chapterTitle: String? = nil,
        bookURL: String? = nil,
        chapterURL: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.content = content
        self.sourceText = sourceText
        self.kind = kind
        self.action = action
        self.prompt = prompt
        self.bookTitle = bookTitle
        self.chapterTitle = chapterTitle
        self.bookURL = bookURL
        self.chapterURL = chapterURL
        self.createdAt = createdAt
    }

    public var sourceDescription: String {
        let title = bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let chapter = chapterTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if title.isEmpty, chapter.isEmpty { return "未知来源" }
        if title.isEmpty { return chapter }
        if chapter.isEmpty { return title }
        return "\(title) · \(chapter)"
    }

    public func matches(query: String) -> Bool {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return true }
        let haystack = [
            content,
            sourceText ?? "",
            prompt ?? "",
            bookTitle,
            chapterTitle ?? ""
        ].joined(separator: "\n")
        return haystack.range(
            of: keyword,
            options: [.caseInsensitive, .diacriticInsensitive]
        ) != nil
    }
}
