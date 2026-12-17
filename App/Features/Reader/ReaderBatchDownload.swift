import SwiftUI

struct ReaderChapterDownloadContext {
    let book: Book
    let source: BookSource
    let chapters: [BookChapter]
}

/// Downloads a hand-picked list of network chapters into the normal chapter
/// content cache. The table of contents observes this object for progress.
@MainActor
final class ReaderChapterBatchDownloader: ObservableObject {
    @Published private(set) var isDownloading = false
    @Published private(set) var total = 0
    @Published private(set) var completed = 0
    @Published private(set) var failed = 0
    @Published private(set) var currentTitle = ""
    @Published private(set) var lastError: String?
    @Published private(set) var message: String?

    private var task: Task<Void, Never>?

    func start(indices: [Int], context: ReaderChapterDownloadContext, cache: ChapterContentCache) {
        guard !isDownloading else { return }
        let ordered = Array(Set(indices)).sorted().filter { context.chapters.indices.contains($0) && !context.chapters[$0].isVolume }
        guard !ordered.isEmpty else { return }
        total = ordered.count
        completed = 0
        failed = 0
        lastError = nil
        message = nil
        currentTitle = ""
        isDownloading = true
        task = Task { [weak self] in
            guard let self else { return }
            let coordinator = ChapterContentCoordinator(loader: NetworkBookService(), cache: cache)
            for (position, index) in ordered.enumerated() {
                if Task.isCancelled { break }
                let chapter = context.chapters[index]
                self.currentTitle = chapter.title
                let nextURL = context.chapters[(index + 1)...].first(where: { !$0.isVolume })?.url
                let result = await coordinator.load(
                    book: context.book, chapter: chapter, source: context.source, nextChapterURL: nextURL
                )
                let usable = !result.report.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !result.report.diagnostics.contains(where: { $0.severity == .error })
                if usable {
                    self.completed += 1
                } else {
                    self.failed += 1
                    self.lastError = result.report.diagnostics.first(where: { $0.severity == .error })?.message
                        ?? "《\(chapter.title)》没有获取到正文"
                }
                // Keep the label meaningful while waiting for the next chapter.
                if !Task.isCancelled, position + 1 < ordered.count {
                    self.currentTitle = context.chapters[ordered[position + 1]].title
                }
            }
            if Task.isCancelled {
                self.message = "已停止下载（完成 \(self.completed) 章）"
            } else if self.failed > 0 {
                self.message = "下载结束：成功 \(self.completed) 章，失败 \(self.failed) 章"
            } else {
                self.message = "已下载 \(self.completed) 章"
            }
            self.currentTitle = ""
            self.isDownloading = false
            self.task = nil
        }
    }

    func cancel() {
        task?.cancel()
    }
}
