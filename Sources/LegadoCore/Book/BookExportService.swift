import Foundation
import ZIPFoundation

public enum BookExportFormat: String, CaseIterable, Identifiable, Sendable {
    case txt
    case epub

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .txt: "TXT"
        case .epub: "EPUB"
        }
    }
}

public enum BookExportPhase: Sendable, Equatable {
    case preparing
    case downloading
    case packaging
}

public struct BookExportProgress: Sendable, Equatable {
    public var phase: BookExportPhase
    public var completed: Int
    public var total: Int
    public var title: String?

    public init(phase: BookExportPhase, completed: Int = 0, total: Int = 0, title: String? = nil) {
        self.phase = phase
        self.completed = completed
        self.total = total
        self.title = title
    }
}

public struct BookExportResult: Sendable, Equatable {
    public var url: URL
    public var format: BookExportFormat
    public var chapterCount: Int

    public init(url: URL, format: BookExportFormat, chapterCount: Int) {
        self.url = url
        self.format = format
        self.chapterCount = chapterCount
    }
}

public enum BookExportError: Error, LocalizedError, Equatable, Sendable {
    case noChapters
    case sourceUnavailable
    case invalidFolder
    case chapterListFailed(String)
    case chapterDownloadFailed(title: String, reason: String)
    case chapterEmpty(title: String)
    case cacheVerificationFailed(title: String)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noChapters:
            "这本书没有可导出的章节"
        case .sourceUnavailable:
            "找不到这本书的书源，无法下载缺失章节"
        case .invalidFolder:
            "无法访问所选导出文件夹"
        case .chapterListFailed(let reason):
            "获取目录失败：\(reason)"
        case .chapterDownloadFailed(let title, let reason):
            "章节《\(title)》下载失败：\(reason)"
        case .chapterEmpty(let title):
            "章节《\(title)》没有可导出的正文"
        case .cacheVerificationFailed(let title):
            "章节《\(title)》未能保存到本地，已中止导出"
        case .writeFailed(let reason):
            "导出文件写入失败：\(reason)"
        }
    }
}

/// Exports a complete book only after every non-volume chapter is available locally.
public actor BookExportService {
    private struct PreparedChapter {
        let title: String
        let content: String
    }

    private let coordinator: ChapterContentCoordinator
    private let localService: LocalBookService
    private let networkService: NetworkBookService

    public init(
        coordinator: ChapterContentCoordinator = ChapterContentCoordinator(),
        localService: LocalBookService = .live(),
        networkService: NetworkBookService = NetworkBookService()
    ) {
        self.coordinator = coordinator
        self.localService = localService
        self.networkService = networkService
    }

    public func resolveChapters(
        book: Book,
        source: BookSource?,
        cachedChapters: [BookChapter]
    ) async throws -> [BookChapter] {
        var chapters = cachedChapters
        if chapters.isEmpty {
            if book.origin == "local" {
                do {
                    chapters = try localService.loadChapters(book: book).chapters
                } catch {
                    throw BookExportError.chapterListFailed(error.localizedDescription)
                }
            } else if let source {
                let report = await networkService.loadChapters(book: book, source: source)
                if let failure = report.diagnostics.first(where: { $0.severity == .error }) {
                    throw BookExportError.chapterListFailed(failure.message)
                }
                chapters = report.chapters
            } else {
                throw BookExportError.sourceUnavailable
            }
        }
        guard !chapters.isEmpty else { throw BookExportError.noChapters }
        return chapters
    }

    public func export(
        book: Book,
        chapters: [BookChapter],
        source: BookSource?,
        format: BookExportFormat,
        to folder: URL,
        progress: @escaping @Sendable (BookExportProgress) async -> Void = { _ in }
    ) async throws -> BookExportResult {
        guard !chapters.isEmpty else { throw BookExportError.noChapters }
        let isLocal = book.origin == "local"
        if !isLocal && source == nil { throw BookExportError.sourceUnavailable }
        try Self.validateFolder(folder)

        let sorted = chapters.sorted { $0.index < $1.index }
        let contentChapters = sorted.filter { !$0.isVolume }
        guard !contentChapters.isEmpty else { throw BookExportError.noChapters }
        let total = contentChapters.count
        await progress(BookExportProgress(phase: .preparing, completed: 0, total: total))

        var prepared: [PreparedChapter] = []
        prepared.reserveCapacity(sorted.count)
        var completed = 0
        let fileManager = FileManager.default
        let workDirectory = fileManager.temporaryDirectory.appendingPathComponent(
            "LegadoBookExport-\(UUID().uuidString)", isDirectory: true
        )
        do {
            try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)
            defer { try? fileManager.removeItem(at: workDirectory) }

            for (offset, chapter) in sorted.enumerated() {
                try Task.checkCancellation()
                if chapter.isVolume {
                    prepared.append(PreparedChapter(title: chapter.title, content: ""))
                    continue
                }
                await progress(BookExportProgress(
                    phase: .downloading, completed: completed, total: total, title: chapter.title
                ))
                let nextURL = Self.nextContentURL(after: offset, in: sorted)
                let rawContent: String
                if isLocal {
                    rawContent = try localContent(book: book, chapter: chapter)
                } else if let source {
                    rawContent = try await onlineContent(
                        book: book, chapter: chapter, source: source, nextURL: nextURL
                    )
                } else {
                    throw BookExportError.sourceUnavailable
                }
                let text = Self.normalizedText(rawContent)
                guard !text.isEmpty else { throw BookExportError.chapterEmpty(title: chapter.title) }
                prepared.append(PreparedChapter(title: chapter.title, content: text))
                completed += 1
                await progress(BookExportProgress(
                    phase: .downloading, completed: completed, total: total, title: chapter.title
                ))
            }

            await progress(BookExportProgress(phase: .packaging, completed: completed, total: total))
            let temporaryFile: URL
            switch format {
            case .txt:
                temporaryFile = workDirectory.appendingPathComponent("book.txt")
                try writeTXT(book: book, chapters: prepared, to: temporaryFile)
            case .epub:
                temporaryFile = workDirectory.appendingPathComponent("book.epub")
                try writeEPUB(book: book, chapters: prepared, to: temporaryFile)
            }
            let destination = Self.availableDestination(
                for: book.name, fileExtension: format.rawValue, in: folder
            )
            let staging = folder.appendingPathComponent(
                ".legado-export-\(UUID().uuidString).tmp"
            )
            do {
                try fileManager.copyItem(at: temporaryFile, to: staging)
                if fileManager.fileExists(atPath: destination.path) {
                    try? fileManager.removeItem(at: staging)
                    throw CocoaError(.fileWriteFileExists)
                }
                try fileManager.moveItem(at: staging, to: destination)
            } catch {
                try? fileManager.removeItem(at: staging)
                throw BookExportError.writeFailed(error.localizedDescription)
            }
            return BookExportResult(url: destination, format: format, chapterCount: completed)
        } catch let error as BookExportError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw BookExportError.writeFailed(error.localizedDescription)
        }
    }

    private func onlineContent(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextURL: String?
    ) async throws -> String {
        let result = await coordinator.load(
            book: book, chapter: chapter, source: source, nextChapterURL: nextURL
        )
        if let failure = result.report.diagnostics.first(where: { $0.severity == .error }) {
            throw BookExportError.chapterDownloadFailed(title: chapter.title, reason: failure.message)
        }
        guard let cached = await coordinator.cachedContent(book: book, chapter: chapter, source: source) else {
            throw BookExportError.cacheVerificationFailed(title: chapter.title)
        }
        if let failure = cached.report.diagnostics.first(where: { $0.severity == .error }) {
            throw BookExportError.chapterDownloadFailed(title: chapter.title, reason: failure.message)
        }
        return Self.combinedContent(cached.report)
    }

    private func localContent(book: Book, chapter: BookChapter) throws -> String {
        let report: ChapterContentReport
        do {
            report = try localService.loadContent(book: book, chapter: chapter)
        } catch {
            throw BookExportError.chapterDownloadFailed(title: chapter.title, reason: error.localizedDescription)
        }
        if let failure = report.diagnostics.first(where: { $0.severity == .error }) {
            throw BookExportError.chapterDownloadFailed(title: chapter.title, reason: failure.message)
        }
        return Self.combinedContent(report)
    }

    private static func combinedContent(_ report: ChapterContentReport) -> String {
        [report.content, report.supplementalContent, report.lyric]
            .compactMap { $0 }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
    }

    private static func normalizedText(_ content: String) -> String {
        MetadataTextSanitizer().clean(content) ?? ""
    }

    private static func nextContentURL(after index: Int, in chapters: [BookChapter]) -> String? {
        guard index + 1 < chapters.count else { return nil }
        return chapters[(index + 1)...].first(where: { !$0.isVolume })?.url
    }

    private static func validateFolder(_ folder: URL) throws {
        var isDirectory: ObjCBool = false
        guard folder.isFileURL,
              FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw BookExportError.invalidFolder }
    }

    private static func availableDestination(for title: String, fileExtension: String, in folder: URL) -> URL {
        let stem = sanitizedFileName(title)
        var suffix = ""
        var number = 2
        while true {
            let name = "\(stem)\(suffix).\(fileExtension)"
            let candidate = folder.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            suffix = " (\(number))"
            number += 1
        }
    }

    private static func sanitizedFileName(_ value: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let cleaned = value
            .components(separatedBy: invalid)
            .joined(separator: "_")
            .components(separatedBy: .controlCharacters)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let result = String(cleaned.prefix(80))
        return result.isEmpty ? "未命名书籍" : result
    }

    private func writeTXT(book: Book, chapters: [PreparedChapter], to url: URL) throws {
        var output = book.name + "\n"
        if !book.author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            output += "作者：\(book.author)\n"
        }
        output += "\n"
        for chapter in chapters {
            output += chapter.title + "\n\n"
            if !chapter.content.isEmpty {
                output += chapter.content + "\n\n"
            }
        }
        do {
            try output.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            throw BookExportError.writeFailed(error.localizedDescription)
        }
    }

    private func writeEPUB(book: Book, chapters: [PreparedChapter], to url: URL) throws {
        let identifier = "urn:uuid:\(UUID().uuidString)"
        let language = "zh-CN"
        let archive: Archive
        do {
            archive = try Archive(url: url, accessMode: .create)
        } catch {
            throw BookExportError.writeFailed(error.localizedDescription)
        }
        do {
            try archive.addEntry(
                with: "mimetype", type: .file,
                uncompressedSize: Int64(Data("application/epub+zip".utf8).count),
                compressionMethod: .none
            ) { position, size in
                Data("application/epub+zip".utf8).subdata(in: Int(position)..<Int(position) + size)
            }
            try addTextEntry(
                to: archive,
                path: "META-INF/container.xml",
                text: Self.containerXML
            )
            try addTextEntry(to: archive, path: "OEBPS/content.opf", text: opfXML(
                identifier: identifier, language: language,
                title: book.name, author: book.author, chapters: chapters
            ))
            try addTextEntry(
                to: archive,
                path: "OEBPS/toc.ncx",
                text: ncxXML(identifier: identifier, title: book.name, chapters: chapters)
            )
            try addTextEntry(
                to: archive,
                path: "OEBPS/style.css",
                text: """
                body { margin: 1.5em; line-height: 1.7; }
                h1 { font-size: 1.35em; line-height: 1.4; margin: 1.2em 0 0.8em; }
                p { margin: 0 0 0.75em; text-indent: 2em; }
                """
            )
            for (index, chapter) in chapters.enumerated() {
                let name = String(format: "chapter-%04d.xhtml", index + 1)
                try addTextEntry(
                    to: archive,
                    path: "OEBPS/\(name)",
                    text: chapterXHTML(title: chapter.title, content: chapter.content, language: language)
                )
            }
        } catch let error as BookExportError {
            throw error
        } catch {
            throw BookExportError.writeFailed(error.localizedDescription)
        }
    }

    private func addTextEntry(to archive: Archive, path: String, text: String) throws {
        let data = Data(text.utf8)
        do {
            try archive.addEntry(
                with: path, type: .file, uncompressedSize: Int64(data.count),
                compressionMethod: .deflate
            ) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        } catch {
            throw BookExportError.writeFailed(error.localizedDescription)
        }
    }

    private static let containerXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
      <rootfiles>
        <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
      </rootfiles>
    </container>
    """

    private func opfXML(
        identifier: String,
        language: String,
        title: String,
        author: String,
        chapters: [PreparedChapter]
    ) -> String {
        let escapedTitle = Self.xmlEscaped(title)
        let creator = author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ""
            : "    <dc:creator opf:role=\"aut\">\(Self.xmlEscaped(author))</dc:creator>\n"
        let manifest = (0..<chapters.count).map { index in
            let number = index + 1
            return "    <item id=\"chapter-\(number)\" href=\"chapter-\(String(format: "%04d", number)).xhtml\" media-type=\"application/xhtml+xml\"/>"
        }.joined(separator: "\n")
        let spine = (0..<chapters.count).map { index in
            "    <itemref idref=\"chapter-\(index + 1)\"/>"
        }.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="BookId">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
            <dc:title>\(escapedTitle)</dc:title>
        \(creator)    <dc:language>\(Self.xmlEscaped(language))</dc:language>
            <dc:identifier id="BookId">\(Self.xmlEscaped(identifier))</dc:identifier>
          </metadata>
          <manifest>
            <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="style" href="style.css" media-type="text/css"/>
        \(manifest)
          </manifest>
          <spine toc="ncx">
        \(spine)
          </spine>
        </package>
        """
    }

    private func ncxXML(identifier: String, title: String, chapters: [PreparedChapter]) -> String {
        let navPoints = chapters.enumerated().map { index, chapter in
            let number = index + 1
            return """
                <navPoint id="navPoint-\(number)" playOrder="\(number)">
                  <navLabel><text>\(Self.xmlEscaped(chapter.title))</text></navLabel>
                  <content src="chapter-\(String(format: "%04d", number)).xhtml"/>
                </navPoint>
            """
        }.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
          <head>
            <meta name="dtb:uid" content="\(Self.xmlEscaped(identifier))"/>
            <meta name="dtb:depth" content="1"/>
            <meta name="dtb:totalPageCount" content="0"/>
            <meta name="dtb:maxPageNumber" content="0"/>
          </head>
          <docTitle><text>\(Self.xmlEscaped(title))</text></docTitle>
          <navMap>
        \(navPoints)
          </navMap>
        </ncx>
        """
    }

    private func chapterXHTML(title: String, content: String, language: String) -> String {
        let paragraphs = content
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { "<p>\(Self.xmlEscaped($0))</p>" }
            .joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml" xml:lang="\(Self.xmlEscaped(language))" lang="\(Self.xmlEscaped(language))">
        <head>
          <title>\(Self.xmlEscaped(title))</title>
          <link rel="stylesheet" type="text/css" href="style.css"/>
        </head>
        <body>
          <h1>\(Self.xmlEscaped(title))</h1>
          \(paragraphs)
        </body>
        </html>
        """
    }

    private static func xmlEscaped(_ value: String) -> String {
        let scalars = value.unicodeScalars.filter { scalar in
            scalar.value == 0x9 || scalar.value == 0xA || scalar.value == 0xD ||
                (scalar.value >= 0x20 && scalar.value <= 0xD7FF) ||
                (scalar.value >= 0xE000 && scalar.value <= 0xFFFD) ||
                (scalar.value >= 0x10000 && scalar.value <= 0x10FFFF)
        }
        let filtered = String(String.UnicodeScalarView(scalars))
        return filtered
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
