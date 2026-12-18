import Foundation
import Testing
import ZIPFoundation
@testable import LegadoCore

struct BookExportServiceTests {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func folder(in root: URL) throws -> URL {
        let url = root.appendingPathComponent("export", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func exportsOnlineBookOnlyAfterDownloadingMissingChapters() async throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let out = try folder(in: root)
        let cache = ChapterContentCache(directory: root.appendingPathComponent("cache", isDirectory: true))
        let loader = StubExportLoader(contents: ["c1": "<p>正文一</p>", "c2": "<p>正文二</p>"])
        let coordinator = ChapterContentCoordinator(loader: loader, cache: cache)
        let service = BookExportService(coordinator: coordinator)
        let book = Book(bookUrl: "https://example.com/book", name: "测试书", author: "作者", origin: "source")
        let source = BookSource(bookSourceUrl: "https://source.example.com", bookSourceName: "测试源")
        let chapters = [
            BookChapter(url: "c1", title: "第一章", bookUrl: book.bookUrl, index: 0),
            BookChapter(url: "c2", title: "第二章", bookUrl: book.bookUrl, index: 1)
        ]
        _ = await coordinator.load(book: book, chapter: chapters[0], source: source)

        let result = try await service.export(
            book: book, chapters: chapters, source: source, format: .txt, to: out
        )

        #expect(result.chapterCount == 2)
        #expect(await loader.calls() == ["c1", "c2"])
        let text = try String(contentsOf: result.url, encoding: .utf8)
        #expect(text.contains("第一章"))
        #expect(text.contains("正文一"))
        #expect(text.contains("第二章"))
        #expect(text.contains("正文二"))
        #expect(!text.contains("【本章尚未缓存】"))

        let epub = try await service.export(
            book: book, chapters: chapters, source: source, format: .epub, to: out
        )
        #expect(epub.url.pathExtension == "epub")
        let archive = try Archive(url: epub.url, accessMode: .read)
        let paths = archive.map(\.path)
        #expect(paths.contains("mimetype"))
        #expect(paths.contains("META-INF/container.xml"))
        #expect(paths.contains("OEBPS/content.opf"))
        #expect(paths.contains("OEBPS/chapter-0001.xhtml"))
        #expect(paths.contains("OEBPS/chapter-0002.xhtml"))
        let parsed = try EPUBBook(url: epub.url)
        let parsedChapters = try parsed.chapters(book: book)
        #expect(parsedChapters.count == 2)
        #expect(try parsed.content(chapter: parsedChapters[0]).content.contains("正文一"))
        #expect(try parsed.content(chapter: parsedChapters[1]).content.contains("正文二"))
    }

    @Test func abortsWithoutWritingWhenAChapterCannotBeDownloaded() async throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let out = try folder(in: root)
        let cache = ChapterContentCache(directory: root.appendingPathComponent("cache", isDirectory: true))
        let loader = StubExportLoader(
            contents: ["c1": "<p>正文一</p>"],
            failures: ["c2"]
        )
        let coordinator = ChapterContentCoordinator(loader: loader, cache: cache)
        let service = BookExportService(coordinator: coordinator)
        let book = Book(bookUrl: "https://example.com/book", name: "测试书", origin: "source")
        let source = BookSource(bookSourceUrl: "https://source.example.com", bookSourceName: "测试源")
        let chapters = [
            BookChapter(url: "c1", title: "第一章", bookUrl: book.bookUrl, index: 0),
            BookChapter(url: "c2", title: "第二章", bookUrl: book.bookUrl, index: 1)
        ]

        await #expect(throws: BookExportError.self) {
            try await service.export(
                book: book, chapters: chapters, source: source, format: .txt, to: out
            )
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: out.path)
        #expect(files.isEmpty)
        #expect(await loader.calls() == ["c1", "c2"])
    }

    @Test func exportsLocalBookContents() async throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let out = try folder(in: root)
        let sourceURL = root.appendingPathComponent("本地书.txt")
        let content = "第一章\n本地正文\n"
        try content.write(to: sourceURL, atomically: true, encoding: .utf8)
        let data = try Data(contentsOf: sourceURL)
        let book = Book(
            bookUrl: sourceURL.absoluteString, name: "本地书", author: "作者", origin: "local"
        )
        var chapter = BookChapter(url: "local://1", title: "本地章节", bookUrl: book.bookUrl, index: 0)
        chapter.start = 0
        chapter.end = Int64(data.count)
        let service = BookExportService()

        let result = try await service.export(
            book: book, chapters: [chapter], source: nil, format: .txt, to: out
        )
        let text = try String(contentsOf: result.url, encoding: .utf8)
        #expect(text.contains("本地章节"))
        #expect(text.contains("本地正文"))
        #expect(result.chapterCount == 1)
    }
}

private actor StubExportLoader: ChapterContentLoading {
    private let contents: [String: String]
    private let failures: Set<String>
    private var storedCalls: [String] = []

    init(contents: [String: String], failures: Set<String> = []) {
        self.contents = contents
        self.failures = failures
    }

    func loadContent(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String?,
        maxPages: Int
    ) async -> ChapterContentReport {
        storedCalls.append(chapter.url)
        if failures.contains(chapter.url) {
            return .init(title: chapter.title, diagnostics: [
                .init(severity: .error, code: "test.download", message: "下载失败", rule: chapter.url)
            ])
        }
        return .init(title: chapter.title, content: contents[chapter.url] ?? "")
    }

    func calls() -> [String] { storedCalls }
}
