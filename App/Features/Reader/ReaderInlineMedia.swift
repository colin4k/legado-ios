import ImageIO
import SwiftUI
@preconcurrency import WebKit

private struct ReaderMediaEntry {
    let body: String
    let inline: ChapterInlineMedia
    var images: [String: UIImage] = [:]
    var imagesByLocation: [Int: UIImage] = [:]
}

@MainActor
final class ReaderMediaLibrary: ObservableObject {
    private let loader: ChapterImageLoader
    init(loader: ChapterImageLoader = .init()) { self.loader = loader }

    private var chapters: [Int: ReaderMediaEntry] = [:]
    @Published private var revision = 0
    private var bookKey: Book.ID?
    private var sourceID: String?

    func presentation(activate: @escaping (Int, ChapterInlineMedia.Item) -> Void) -> ReaderMediaPresentation {
        ReaderMediaPresentation(chapters: chapters, revision: revision, action: activate)
    }

    func image(forChapter chapter: Int, item: ChapterInlineMedia.Item) -> UIImage? {
        let entry = chapters[chapter]
        return entry?.images[item.request] ?? entry?.imagesByLocation[item.range.location]
    }

    func prepare(_ visible: [ReaderScrollChapter], directory: [BookChapter], book: Book, source: BookSource) async {
        if bookKey != book.id || sourceID != source.id {
            chapters.removeAll()
            bookKey = book.id
            sourceID = source.id
            revision &+= 1
        }
        let retained = Set(visible.map(\.id))
        chapters = chapters.filter { retained.contains($0.key) }
        for chapter in visible where directory.indices.contains(chapter.id) {
            let record = directory[chapter.id]
            let base = URL(string: record.baseUrl.isEmpty ? record.url : record.baseUrl)
            if chapters[chapter.id]?.body != chapter.content {
                chapters[chapter.id] = .init(body: chapter.content, inline: ChapterInlineMedia(chapter.content, baseURL: base))
                revision &+= 1
            }
            guard var entry = chapters[chapter.id] else { continue }
            var uniqueRequests: [String] = []
            var seenRequests = Set<String>()
            for item in entry.inline.items where entry.images[item.request] == nil {
                if seenRequests.insert(item.request).inserted {
                    uniqueRequests.append(item.request)
                }
            }
            guard !uniqueRequests.isEmpty else { continue }
            let fetched = await Self.fetchBatch(
                requests: uniqueRequests,
                loader: loader,
                source: source,
                book: book,
                chapter: record
            )
            guard !Task.isCancelled else { return }
            for (request, bitmap) in fetched.bitmaps {
                entry.images[request] = bitmap
            }
            for (request, data) in fetched.vectors {
                guard !Task.isCancelled else { return }
                if let image = try? await ReaderVectorPreview().image(data) {
                    entry.images[request] = image
                }
            }
            for item in entry.inline.items {
                if let bitmap = entry.images[item.request] {
                    entry.imagesByLocation[item.range.location] = bitmap
                }
            }
            guard !Task.isCancelled else { return }
            if chapters[chapter.id]?.images.count != entry.images.count
                || chapters[chapter.id]?.imagesByLocation.count != entry.imagesByLocation.count {
                chapters[chapter.id] = entry
                revision &+= 1
            }
        }
    }

    private nonisolated static func fetchBatch(
        requests: [String],
        loader: ChapterImageLoader,
        source: BookSource,
        book: Book,
        chapter: BookChapter
    ) async -> (bitmaps: [String: UIImage], vectors: [(String, Data)]) {
        var bitmaps: [String: UIImage] = [:]
        var vectors: [(String, Data)] = []
        await withTaskGroup(of: (String, UIImage?, Data?).self) { group in
            var iterator = requests.makeIterator()
            let maxConcurrency = 4
            func enqueueNext() {
                guard !Task.isCancelled, let request = iterator.next() else { return }
                group.addTask {
                    for attempt in 0 ..< 2 {
                        do {
                            let data = try await loader.load(request, source: source, book: book, chapter: chapter)
                            try Task.checkCancellation()
                            if let bitmap = decodeThumbnail(data: data, maxPixelSize: 1440) {
                                return (request, bitmap, nil)
                            }
                            if request.lowercased().hasPrefix("data:image/svg+xml") || data.prefix(512).contains(0x3c) {
                                return (request, nil, data)
                            }
                            if let image = UIImage(data: data) {
                                return (request, image, nil)
                            }
                            return (request, nil, nil)
                        } catch {
                            if Task.isCancelled || attempt == 1 { return (request, nil, nil) }
                            try? await Task.sleep(nanoseconds: 250_000_000)
                        }
                    }
                    return (request, nil, nil)
                }
            }
            for _ in 0..<min(maxConcurrency, requests.count) { enqueueNext() }
            while let (request, bitmap, vectorData) = await group.next() {
                if let bitmap {
                    bitmaps[request] = bitmap
                } else if let vectorData {
                    vectors.append((request, vectorData))
                }
                enqueueNext()
            }
        }
        return (bitmaps, vectors)
    }

    private nonisolated static func decodeThumbnail(data: Data, maxPixelSize: Int) -> UIImage? {
        guard let image = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(image, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: thumbnail)
    }
}

@MainActor
struct ReaderMediaPresentation {
    fileprivate var chapters: [Int: ReaderMediaEntry] = [:]
    var revision = 0
    fileprivate var action: ((Int, ChapterInlineMedia.Item) -> Void)?
    private static let hitKey = NSAttributedString.Key("LegadoReaderMediaHit")

    func document(_ text: String, chapter: Int) -> ChapterInlineMedia {
        if let entry = chapters[chapter], entry.body == text { return entry.inline }
        return ChapterInlineMedia(text)
    }

    func render(_ text: String, inline: ChapterInlineMedia, attributes: [NSAttributedString.Key: Any],
                width: CGFloat, chapter: Int) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: attributes)
        let line = (attributes[.font] as? UIFont)?.lineHeight ?? 20
        let source = text as NSString
        let baseParagraphStyle = (attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
        for item in inline.items.reversed() {
            let entry = chapters[chapter]
            let bitmap = entry?.images[item.request] ?? entry?.imagesByLocation[item.range.location]
            let standalone = Self.isStandaloneImage(item, in: source)
            let attachment = NSTextAttachment()
            attachment.image = bitmap ?? UIImage(systemName: item.action == nil ? "photo" : "text.bubble")
            let size = bitmap?.size ?? CGSize(width: line, height: line)
            let heightLimit: CGFloat
            if item.textSized || bitmap == nil {
                heightLimit = line
            } else if standalone {
                heightLimit = min(max(width, line), 320)
            } else {
                heightLimit = min(max(width, line), 280)
            }
            let scale = min(max(width, line) / max(1, size.width), heightLimit / max(1, size.height))
            attachment.bounds.size = CGSize(width: size.width * scale, height: size.height * scale)
            let token = NSMutableAttributedString(attachment: attachment)
            token.addAttributes(attributes, range: NSRange(location: 0, length: 1))
            token.addAttribute(Self.hitKey, value: ReaderMediaHit(chapter: chapter, item: item),
                               range: NSRange(location: 0, length: 1))
            result.replaceCharacters(in: item.range, with: token)
            if standalone {
                let location = inline.displayedOffset(item.range.location)
                let paragraph = (result.string as NSString).paragraphRange(
                    for: NSRange(location: location, length: 1)
                )
                let style = (baseParagraphStyle?.mutableCopy() as? NSMutableParagraphStyle)
                    ?? NSMutableParagraphStyle()
                style.alignment = .center
                style.firstLineHeadIndent = 0
                style.headIndent = 0
                style.tailIndent = 0
                result.addAttribute(.paragraphStyle, value: style, range: paragraph)
            }
        }
        return result
    }

    private static let imageTrimCharacters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "　"))

    private static func isStandaloneImage(_ item: ChapterInlineMedia.Item, in source: NSString) -> Bool {
        let lineRange = source.lineRange(for: item.range)
        let beforeRange = NSRange(location: lineRange.location,
                                  length: max(0, item.range.location - lineRange.location))
        let afterStart = NSMaxRange(item.range)
        let afterRange = NSRange(location: afterStart,
                                 length: max(0, NSMaxRange(lineRange) - afterStart))
        let before = beforeRange.length > 0 ? source.substring(with: beforeRange) : ""
        let after = afterRange.length > 0 ? source.substring(with: afterRange) : ""
        return before.trimmingCharacters(in: imageTrimCharacters).isEmpty
            && after.trimmingCharacters(in: imageTrimCharacters).isEmpty
    }

    func activate(at point: CGPoint, manager: NSLayoutManager, container: NSTextContainer) -> Bool {
        guard let action, manager.numberOfGlyphs > 0 else { return false }
        let glyph = manager.glyphIndex(for: point, in: container)
        guard glyph < manager.numberOfGlyphs,
              manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(point),
              let hit = manager.textStorage?.attribute(Self.hitKey, at: manager.characterIndexForGlyph(at: glyph),
                                                       effectiveRange: nil) as? ReaderMediaHit else { return false }
        action(hit.chapter, hit.item)
        return true
    }
}

private final class ReaderMediaHit: NSObject {
    let chapter: Int
    let item: ChapterInlineMedia.Item
    init(chapter: Int, item: ChapterInlineMedia.Item) { self.chapter = chapter; self.item = item }
}

@MainActor
private final class ReaderVectorPreview: NSObject, WKNavigationDelegate {
    private let view: WKWebView
    private var finished: CheckedContinuation<Void, Error>?

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 240), configuration: config)
        super.init()
        view.navigationDelegate = self
        view.isOpaque = false
        view.backgroundColor = .clear
    }

    func image(_ data: Data) async throws -> UIImage {
        let html = """
        <meta name="viewport" content="width=device-width"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
        <style>*{margin:0}img{width:100%;height:100%;object-fit:contain}</style>
        <img src="data:image/svg+xml;base64,\(data.base64EncodedString())">
        """
        try await withCheckedThrowingContinuation { continuation in
            finished = continuation
            view.loadHTMLString(html, baseURL: nil)
        }
        try Task.checkCancellation()
        let ratio = try await measureImageAspectRatio()
        guard let ratio, ratio.isFinite, ratio > 0 else { throw ChapterImageError.emptyImage }
        view.frame.size = CGSize(width: 640, height: min(960, max(1, 640 * ratio)))
        return try await view.takeSnapshot(configuration: nil)
    }

    private func measureImageAspectRatio() async throws -> Double? {
        let script = """
        (() => {
            const img = document.images[0];
            if (!img || !img.naturalWidth || !img.naturalHeight) return null;
            return img.naturalHeight / img.naturalWidth;
        })()
        """
        return try await withCheckedThrowingContinuation { continuation in
            view.evaluateJavaScript(script) { value, error in
                if let error {
                    let nsError = error as NSError
                    if nsError.domain == WKError.errorDomain,
                       nsError.code == WKError.javaScriptResultTypeIsUnsupported.rawValue {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(throwing: error)
                    }
                    return
                }
                if let number = value as? NSNumber {
                    continuation.resume(returning: number.doubleValue)
                } else {
                    continuation.resume(returning: value as? Double)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished?.resume(); finished = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail(ChapterImageError.emptyImage) }
    private func fail(_ error: Error) { finished?.resume(throwing: error); finished = nil }
}

struct ReaderImagePreviewItem: Identifiable {
    let id = UUID()
    let request: String
    let chapter: BookChapter
    let placeholder: UIImage?
}

struct ReaderImageViewer: View {
    let preview: ReaderImagePreviewItem
    let source: BookSource
    let book: Book

    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var isLoading = true
    @State private var errorMessage: String?

    init(preview: ReaderImagePreviewItem, source: BookSource, book: Book) {
        self.preview = preview
        self.source = source
        self.book = book
        _image = State(initialValue: preview.placeholder)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                ReaderZoomingImageView(image: image)
                    .ignoresSafeArea()
                    .accessibilityIdentifier("reader.imageViewer")
            } else if isLoading {
                ProgressView("正在加载原图…")
                    .tint(.white)
                    .foregroundStyle(.white)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.largeTitle)
                    Text(errorMessage ?? "图片加载失败")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.white)
                .padding()
            }

            if image != nil, isLoading {
                VStack {
                    Spacer()
                    ProgressView()
                        .tint(.white)
                        .padding(10)
                        .background(.black.opacity(0.55), in: Circle())
                        .padding(.bottom, 24)
                        .accessibilityLabel("正在加载原图")
                }
            }
        }
        .overlay(alignment: .topLeading) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.55), in: Circle())
            }
            .padding(.leading, 16)
            .padding(.top, 8)
            .accessibilityLabel("关闭图片")
            .accessibilityIdentifier("reader.imageViewer.close")
        }
        .preferredColorScheme(.dark)
        .task(id: preview.id) {
            await loadOriginal()
        }
    }

    @MainActor
    private func loadOriginal() async {
        do {
            let data = try await ChapterImageLoader().load(
                preview.request, source: source, book: book, chapter: preview.chapter
            )
            try Task.checkCancellation()
            if let original = UIImage(data: data) {
                image = original
                errorMessage = nil
            } else if image == nil {
                errorMessage = "图片格式无法显示"
            }
        } catch is CancellationError {
            return
        } catch {
            if image == nil { errorMessage = error.localizedDescription }
        }
        isLoading = false
    }
}

private struct ReaderZoomingImageView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ReaderImageScrollView {
        let view = ReaderImageScrollView()
        view.display(image)
        return view
    }

    func updateUIView(_ view: ReaderImageScrollView, context: Context) {
        view.display(image)
    }
}

private final class ReaderImageScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var imageSize: CGSize = .zero
    private var needsInitialFit = true
    private var lastBoundsSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        backgroundColor = .black
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func display(_ image: UIImage) {
        guard imageView.image !== image else { return }
        imageView.image = image
        imageSize = image.size
        imageView.frame = CGRect(origin: .zero, size: imageSize)
        contentSize = imageSize
        zoomScale = 1
        needsInitialFit = true
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0,
              imageSize.width > 0, imageSize.height > 0 else { return }
        if lastBoundsSize != bounds.size {
            lastBoundsSize = bounds.size
            needsInitialFit = true
        }
        if needsInitialFit {
            needsInitialFit = false
            let fit = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
            let initial = min(1, fit)
            minimumZoomScale = initial
            maximumZoomScale = max(4, initial * 4)
            setZoomScale(initial, animated: false)
        }
        centerImage()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImage()
    }

    private func centerImage() {
        let width = imageSize.width * zoomScale
        let height = imageSize.height * zoomScale
        let horizontal = max((bounds.width - width) / 2, 0)
        let vertical = max((bounds.height - height) / 2, 0)
        contentInset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
    }
}
