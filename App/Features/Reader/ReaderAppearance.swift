import CoreText
import ImageIO
import SwiftUI
import UIKit

private struct ReaderPositionPreferenceKey: PreferenceKey {
    static let defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct ReaderStylePreset: Identifiable {
    let id: String
    let name: String
    let background: UIColor
    let foreground: UIColor

    private init(id: String, name: String, background: UIColor, foreground: UIColor) {
        self.id = id
        self.name = name
        self.background = background
        self.foreground = foreground
    }

    static let legadoDefaults: [ReaderStylePreset] = [
        .init(id: "wechat", name: "微信读书", background: UIColor(hex: 0xC0EDC6), foreground: UIColor(hex: 0x0B0B0B)),
        .init(id: "preset1", name: "预设1", background: UIColor(hex: 0xFFFFFF), foreground: UIColor(hex: 0x000000)),
        .init(id: "preset2", name: "预设2", background: UIColor(hex: 0xDDC090), foreground: UIColor(hex: 0x3E3422)),
        .init(id: "preset3", name: "预设3", background: UIColor(hex: 0xC2D8AA), foreground: UIColor(hex: 0x596C44)),
        .init(id: "preset4", name: "预设4", background: UIColor(hex: 0xDBB8E2), foreground: UIColor(hex: 0x68516C)),
        .init(id: "preset5", name: "预设5", background: UIColor(hex: 0xABCEE0), foreground: UIColor(hex: 0x3D4C54)),
        .init(id: "night", name: "夜间", background: UIColor(hex: 0x000000), foreground: UIColor(hex: 0xADADAD))
    ]
    static let eInk = ReaderStylePreset(
        id: "eink",
        name: "E-Ink",
        background: UIColor(hex: 0xFFFFFF),
        foreground: UIColor(hex: 0x000000)
    )

    static func resolve(_ id: String) -> ReaderStylePreset {
        let migratedID = switch id {
        case "dark": "night"
        case "light": "preset1"
        case "paper": "preset2"
        default: id
        }
        return legadoDefaults.first(where: { $0.id == migratedID }) ?? legadoDefaults[0]
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xff) / 255,
            green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255,
            alpha: 1
        )
    }

    var readerRGB: UInt32? {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        func byte(_ value: CGFloat) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
        return byte(r) << 16 | byte(g) << 8 | byte(b)
    }
}

enum ReaderBackgroundSlot: String, CaseIterable {
    case day, night

    var title: String { self == .day ? "日间" : "夜间" }

    func defaultStyle(for dayPreset: ReaderStylePreset) -> ReaderStylePreset {
        self == .night ? .resolve("night") : dayPreset
    }
}

struct ReaderBackgroundTarget: Hashable {
    let presetID: String
    let slot: ReaderBackgroundSlot

    // Only built-in preset IDs and slot names can become path components.
    init(_ preset: ReaderStylePreset, _ slot: ReaderBackgroundSlot) {
        self.presetID = preset.id
        self.slot = slot
    }
}

struct ReaderBackgroundFile: Equatable {
    let url: URL
    // Replacing a photo at the same path must also invalidate in-flight loads.
    let revision = UUID()
}

@MainActor
final class ReaderBackgroundStore: ObservableObject {
    static let shared = ReaderBackgroundStore()
    nonisolated static let maximumPixelSize = 2560
    private let defaults: UserDefaults
    private let directory: URL
    private static let settingsKey = "readerPresetBackgrounds"

    private struct Settings: Codable {
        var enabled = false
        var textRGB: [String: UInt32] = [:]
    }

    @Published private var settings: [String: Settings]
    @Published private var files: [ReaderBackgroundTarget: ReaderBackgroundFile] = [:]
    private var pendingImports: [ReaderBackgroundTarget: UUID] = [:]

    init(defaults: UserDefaults = .standard, directory: URL = url.deletingLastPathComponent()) {
        self.defaults = defaults
        self.directory = directory
        settings = defaults.data(forKey: Self.settingsKey).flatMap {
            try? JSONDecoder().decode([String: Settings].self, from: $0)
        } ?? [:]
        for preset in ReaderStylePreset.legadoDefaults {
            for slot in ReaderBackgroundSlot.allCases {
                let target = ReaderBackgroundTarget(preset, slot)
                let url = fileURL(for: target)
                if FileManager.default.fileExists(atPath: url.path) {
                    files[target] = ReaderBackgroundFile(url: url)
                }
            }
        }
        migrateLegacyImage()
    }

    nonisolated static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/reader-background.jpg")
    }

    nonisolated static func load(from source: URL = url) -> UIImage? {
        guard let data = try? Data(contentsOf: source, options: .mappedIfSafe) else { return nil }
        return try? downsample(data)
    }

    nonisolated static func save(_ data: Data, to target: URL = url) throws -> UIImage {
        let (image, jpeg) = try prepare(data)
        try write(jpeg, to: target)
        return image
    }

    private nonisolated static func prepare(_ data: Data) throws -> (image: UIImage, jpeg: Data) {
        let image = try downsample(data)
        guard let encoded = image.jpegData(compressionQuality: 0.9) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (image, encoded)
    }

    private nonisolated static func write(_ jpeg: Data, to target: URL) throws {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try jpeg.write(to: target, options: .atomic)
    }

    private nonisolated static func downsample(_ data: Data) throws -> UIImage {
        // Decode only the size used by the reader, including backgrounds saved
        // by older versions. Full-resolution camera photos can exhaust memory.
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize
              ] as CFDictionary) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return UIImage(cgImage: image)
    }

    func file(for target: ReaderBackgroundTarget) -> ReaderBackgroundFile? { files[target] }

    func hasImages(for preset: ReaderStylePreset) -> Bool {
        ReaderBackgroundSlot.allCases.contains { files[ReaderBackgroundTarget(preset, $0)] != nil }
    }

    func isEnabled(for preset: ReaderStylePreset) -> Bool { settings[preset.id]?.enabled == true }

    func setEnabled(_ enabled: Bool, for preset: ReaderStylePreset) {
        settings[preset.id, default: Settings()].enabled = enabled
        persistSettings()
    }

    func textColor(for target: ReaderBackgroundTarget) -> UIColor? {
        settings[target.presetID]?.textRGB[target.slot.rawValue].map(UIColor.init(hex:))
    }

    func setTextColor(_ color: UIColor?, for target: ReaderBackgroundTarget) {
        settings[target.presetID, default: Settings()].textRGB[target.slot.rawValue] = color?.readerRGB
        persistSettings()
    }

    func saveImage(_ data: Data, for target: ReaderBackgroundTarget) async throws {
        let request = UUID()
        pendingImports[target] = request
        defer { if pendingImports[target] == request { pendingImports[target] = nil } }
        let jpeg = try await Task.detached(priority: .userInitiated) { try Self.prepare(data).jpeg }.value
        try Task.checkCancellation()
        guard pendingImports[target] == request else { throw CancellationError() }
        let url = fileURL(for: target)
        try Self.write(jpeg, to: url)
        files[target] = ReaderBackgroundFile(url: url)
        settings[target.presetID, default: Settings()].enabled = true
        persistSettings()
    }

    func removeImage(for target: ReaderBackgroundTarget) throws {
        pendingImports[target] = nil
        guard let file = files[target] else { return }
        do { try FileManager.default.removeItem(at: file.url) }
        catch CocoaError.fileNoSuchFile { /* Already removed from disk. */ }
        files[target] = nil
    }

    private func fileURL(for target: ReaderBackgroundTarget) -> URL {
        directory.appendingPathComponent("reader-backgrounds", isDirectory: true)
            .appendingPathComponent("\(target.presetID)-\(target.slot.rawValue).jpg")
    }

    private func persistSettings() {
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.settingsKey) }
    }

    private func migrateLegacyImage() {
        let legacy = directory.appendingPathComponent("reader-background.jpg")
        guard FileManager.default.fileExists(atPath: legacy.path) else { return }
        // Pin the destination in case the import needs to retry after a preset change.
        let ownerKey = "readerLegacyBackgroundPreset"
        let preset = ReaderStylePreset.resolve(defaults.string(forKey: ownerKey) ?? defaults.string(forKey: "readerTheme") ?? "wechat")
        defaults.set(preset.id, forKey: ownerKey)
        let target = ReaderBackgroundTarget(preset, preset.id == "night" ? .night : .day)
        do {
            if files[target] == nil {
                let url = fileURL(for: target)
                _ = try Self.save(Data(contentsOf: legacy, options: .mappedIfSafe), to: url)
                files[target] = ReaderBackgroundFile(url: url)
            }
            if settings[preset.id] == nil {
                setEnabled(defaults.bool(forKey: "readerUseBackgroundImage"), for: preset)
            }
            try FileManager.default.removeItem(at: legacy)
            defaults.removeObject(forKey: "readerUseBackgroundImage")
            defaults.removeObject(forKey: ownerKey)
        } catch {
            // Keep the original available for another attempt on the next launch.
        }
    }
}

enum ReaderFontError: LocalizedError, Equatable {
    case invalidFontFile

    var errorDescription: String? {
        switch self {
        case .invalidFontFile:
            "所选文件不是有效的字体文件，请选择 .ttf、.otf 或 .ttc 字体文件。"
        }
    }
}

enum ReaderFontDownloadError: LocalizedError, Equatable {
    case httpStatus(Int)
    case incompleteFile
    case downloadFailed

    var errorDescription: String? {
        switch self {
        case .httpStatus(let statusCode):
            "字体下载失败（服务器返回 \(statusCode)），请稍后重试。"
        case .incompleteFile:
            "字体文件下载不完整，请重试。"
        case .downloadFailed:
            "字体下载失败，请检查网络后重试。"
        }
    }
}

/// 按需下载的免费开源阅读字体。下载地址全部固定在发行 tag 上，
/// 同时保留备用来源，避免依赖浮动分支导致内容变化。
struct ReaderOnlineFont: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let styleName: String
    let detail: String
    let fileName: String
    let downloadURLs: [URL]
    let byteCount: Int

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    }

    static let sourceHanSerif = ReaderOnlineFont(
        id: "sourceHanSerif",
        name: "思源宋体",
        styleName: "正文",
        detail: "衬线字形，层次清晰，适合长时间阅读正文。",
        fileName: "SourceHanSerifCN-Regular.otf",
        downloadURLs: [
            URL(string: "https://cdn.jsdelivr.net/gh/adobe-fonts/source-han-serif@2.003R/SubsetOTF/CN/SourceHanSerifCN-Regular.otf")!,
            URL(string: "https://raw.githubusercontent.com/adobe-fonts/source-han-serif/2.003R/SubsetOTF/CN/SourceHanSerifCN-Regular.otf")!
        ],
        byteCount: 11_626_108
    )

    static let lxgwWenkaiGB = ReaderOnlineFont(
        id: "lxgwWenkaiGB",
        name: "霞鹜文楷 GB",
        styleName: "楷体",
        detail: "楷体风格，笔画温润，适合散文与小说。",
        fileName: "LXGWWenKaiGB-Regular.ttf",
        downloadURLs: [
            URL(string: "https://raw.githubusercontent.com/lxgw/LxgwWenkaiGB/v1.530/fonts/TTF/LXGWWenKaiGB-Regular.ttf")!,
            URL(string: "https://github.com/lxgw/LxgwWenkaiGB/releases/download/v1.530/LXGWWenKaiGB-Regular.ttf")!
        ],
        byteCount: 26_170_696
    )

    static let sourceHanSans = ReaderOnlineFont(
        id: "sourceHanSans",
        name: "思源黑体",
        styleName: "现代阅读",
        detail: "无衬线字形，笔画均匀，适合现代阅读。",
        fileName: "SourceHanSansSC-Regular.otf",
        downloadURLs: [
            URL(string: "https://cdn.jsdelivr.net/gh/adobe-fonts/source-han-sans@2.005R/OTF/SimplifiedChinese/SourceHanSansSC-Regular.otf")!,
            URL(string: "https://raw.githubusercontent.com/adobe-fonts/source-han-sans/2.005R/OTF/SimplifiedChinese/SourceHanSansSC-Regular.otf")!
        ],
        byteCount: 16_529_832
    )

    static let all: [ReaderOnlineFont] = [.sourceHanSerif, .lxgwWenkaiGB, .sourceHanSans]
}

enum ReaderFontStore {
    static let systemFontPrefix = "system:"

    struct SystemFontFamily: Identifiable, Hashable {
        let name: String
        let postScriptName: String
        let supportsChinese: Bool
        var id: String { name }
    }

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/fonts", isDirectory: true)
    }

    static func install(from source: URL) throws -> String {
        let file = SecurityScopedImportURL(url: source)
        guard !file.isDirectory else { throw ReaderFontError.invalidFontFile }
        let data = try file.readData()
        return try install(data: data, filename: source.lastPathComponent, sourceURL: source)
    }

    static func install(data: Data, filename: String, sourceURL: URL? = nil) throws -> String {
        let trimmedName = URL(fileURLWithPath: filename).lastPathComponent
        guard !trimmedName.isEmpty, trimmedName != "/",
              font(data: data, size: 20, weight: 0) != nil else {
            throw ReaderFontError.invalidFontFile
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(trimmedName)
        if target != sourceURL {
            try data.write(to: target, options: .atomic)
        }
        return target.lastPathComponent
    }

    /// System fonts are stored as a token rather than a file name so they can
    /// never be confused with an imported font (and survive app updates that
    /// change the sandbox path).
    static func systemFontToken(for postScriptName: String) -> String {
        systemFontPrefix + postScriptName
    }

    static func systemFontName(from path: String) -> String? {
        guard path.hasPrefix(systemFontPrefix) else { return nil }
        let name = String(path.dropFirst(systemFontPrefix.count))
        return name.isEmpty ? nil : name
    }

    static func displayName(for path: String) -> String {
        guard !path.isEmpty else { return "系统默认" }
        if let name = systemFontName(from: path) {
            return UIFont(name: name, size: 16)?.familyName ?? name
        }
        let fileName = URL(fileURLWithPath: path).lastPathComponent
        if let onlineFont = ReaderOnlineFont.all.first(where: { $0.fileName == fileName }) {
            return onlineFont.name
        }
        return fileName
    }

    /// Font families available on this device: the built-in system fonts plus
    /// any fonts the user installed. Faces that cannot display either Chinese
    /// or Latin text (symbol/emoji-only fonts) are not useful for reading.
    static let systemFamilies: [SystemFontFamily] = {
        UIFont.familyNames.compactMap { family -> SystemFontFamily? in
            let names = UIFont.fontNames(forFamilyName: family)
            guard let postScriptName = representativeFontName(from: names),
                  let font = UIFont(name: postScriptName, size: 17) else { return nil }
            let chinese = hasGlyphs("汉字", in: font)
            guard chinese || hasGlyphs("Aa", in: font) else { return nil }
            return SystemFontFamily(name: family, postScriptName: postScriptName,
                                    supportsChinese: chinese)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }()

    private static func representativeFontName(from names: [String]) -> String? {
        let fonts = names.compactMap { name in UIFont(name: name, size: 17).map { (name, $0) } }
        guard !fonts.isEmpty else { return names.first }
        // Use a plain upright face for the preview. The reader's weight
        // control applies bold/light traits on top of this base face.
        if let regular = fonts.first(where: { $0.0.lowercased().contains("regular") }) {
            return regular.0
        }
        let upright = fonts.filter {
            let traits = $0.1.fontDescriptor.symbolicTraits
            return !traits.contains(.traitBold) && !traits.contains(.traitItalic)
        }
        return upright.first?.0 ?? fonts.first?.0
    }

    private static func hasGlyphs(_ sample: String, in font: UIFont) -> Bool {
        let characters = Array(sample.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        let font = CTFontCreateWithName(font.fontName as CFString, 17, nil)
        return CTFontGetGlyphsForCharacters(font, characters, &glyphs, characters.count) && !glyphs.contains(0)
    }

    static func font(at path: String, size: CGFloat, weight: Int) -> UIFont? {
        guard !path.isEmpty else { return nil }
        if let name = systemFontName(from: path) {
            guard let font = UIFont(name: name, size: size) else { return nil }
            return styledFont(from: font, size: size, weight: weight)
        }
        // Older versions saved the absolute sandbox path. Resolve managed fonts
        // against the current container, including after an app update or restore.
        let url = directory.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
        if let provider = CGDataProvider(url: url as CFURL),
           let graphicsFont = CGFont(provider) {
            return styledFont(from: CTFontCreateWithGraphicsFont(graphicsFont, size, nil, nil) as UIFont, size: size, weight: weight)
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return collectionFont(from: data, size: size, weight: weight)
    }

    private static func font(data: Data, size: CGFloat, weight: Int) -> UIFont? {
        if let provider = CGDataProvider(data: data as CFData),
           let graphicsFont = CGFont(provider) {
            return styledFont(from: CTFontCreateWithGraphicsFont(graphicsFont, size, nil, nil) as UIFont, size: size, weight: weight)
        }
        return collectionFont(from: data, size: size, weight: weight)
    }

    private static func collectionFont(from data: Data, size: CGFloat, weight: Int) -> UIFont? {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor],
              let first = descriptors.first else { return nil }
        let base = CTFontCreateWithFontDescriptor(first, size, nil) as UIFont
        return styledFont(from: base, size: size, weight: weight)
    }

    private static func styledFont(from base: UIFont, size: CGFloat, weight: Int) -> UIFont {
        // Use the selected face even when its PostScript name matches an installed font.
        if weight == 1,
           let descriptor = base.fontDescriptor.withSymbolicTraits(.traitBold) {
            return UIFont(descriptor: descriptor, size: size)
        }
        if weight == 2 {
            let descriptor = base.fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.light.rawValue]
            ])
            return UIFont(descriptor: descriptor, size: size)
        }
        return base
    }
}

extension ReaderFontStore {
    static func isDownloaded(_ font: ReaderOnlineFont) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(font.fileName).path)
    }

    /// 依次尝试字体的固定版本地址，校验 HTTP 状态、文件大小和字体结构后
    /// 安装到应用使用的字体目录，返回保存后的文件名。
    static func download(
        _ font: ReaderOnlineFont,
        dataFetcher: @escaping @Sendable (URL) async throws -> (Data, URLResponse) = { url in
            var request = URLRequest(url: url)
            request.timeoutInterval = 120
            return try await URLSession.shared.data(for: request)
        }
    ) async throws -> String {
        var lastError: Error?
        for url in font.downloadURLs {
            try Task.checkCancellation()
            do {
                let (data, response) = try await dataFetcher(url)
                if let httpResponse = response as? HTTPURLResponse,
                   !(200...299).contains(httpResponse.statusCode) {
                    throw ReaderFontDownloadError.httpStatus(httpResponse.statusCode)
                }
                guard data.count == font.byteCount else {
                    throw ReaderFontDownloadError.incompleteFile
                }
                return try install(data: data, filename: font.fileName)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastError = error
            }
        }
        if let error = lastError as? ReaderFontDownloadError {
            throw error
        }
        if let error = lastError as? ReaderFontError {
            throw error
        }
        throw ReaderFontDownloadError.downloadFailed
    }
}

struct ReaderSystemFontPickerView: View {
    let selectedPath: String
    let isEInk: Bool
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filteredFamilies: [ReaderFontStore.SystemFontFamily] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return ReaderFontStore.systemFamilies }
        return ReaderFontStore.systemFamilies.filter {
            $0.name.localizedCaseInsensitiveContains(keyword) ||
                $0.postScriptName.localizedCaseInsensitiveContains(keyword)
        }
    }

    private var chineseFamilies: [ReaderFontStore.SystemFontFamily] {
        filteredFamilies.filter(\.supportsChinese)
    }

    private var otherFamilies: [ReaderFontStore.SystemFontFamily] {
        filteredFamilies.filter { !$0.supportsChinese }
    }

    var body: some View {
        List {
            if filteredFamilies.isEmpty {
                Text("未找到匹配的字体")
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            } else {
                if !chineseFamilies.isEmpty {
                    Section {
                        ForEach(chineseFamilies) { fontRow($0) }
                    } header: {
                        Text("支持中文")
                    }
                }
                if !otherFamilies.isEmpty {
                    Section {
                        ForEach(otherFamilies) { fontRow($0) }
                    } header: {
                        Text("其他字体")
                    }
                }
            }
        }
        .listStyle(.plain)
        .readingScrollContentBackgroundHidden()
        .background(ReaderChromePalette.sheetBackground(isEInk: isEInk).ignoresSafeArea())
        .navigationTitle("系统字体")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索系统字体")
        .readerStyleNavigationBar(isEInk: isEInk)
    }

    private func fontRow(_ family: ReaderFontStore.SystemFontFamily) -> some View {
        let token = ReaderFontStore.systemFontToken(for: family.postScriptName)
        let selected = ReaderFontStore.systemFontName(from: selectedPath) == family.postScriptName
        return Button {
            onSelect(token)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(family.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(family.supportsChinese ? "同舟共济，阅读无界。" : "The quick brown fox 123")
                        .font(.custom(family.postScriptName, size: 18))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(ReadingTheme.accent)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(family.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("reader.systemFont.\(family.postScriptName)")
    }
}

struct ReaderOnlineFontPickerView: View {
    let isEInk: Bool
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedFont: ReaderOnlineFont?
    @State private var downloadedIDs: Set<String>
    @State private var downloadingFontID: String?
    @State private var errorMessage: String?
    @State private var downloadTask: Task<Void, Never>?

    init(selectedPath: String, isEInk: Bool, onSelect: @escaping (String) -> Void) {
        self.isEInk = isEInk
        self.onSelect = onSelect
        let currentFileName = URL(fileURLWithPath: selectedPath).lastPathComponent
        _selectedFont = State(initialValue: ReaderOnlineFont.all.first { $0.fileName == currentFileName })
        _downloadedIDs = State(initialValue: Set(ReaderOnlineFont.all.filter(ReaderFontStore.isDownloaded).map(\.id)))
    }

    var body: some View {
        List {
            Section {
                ForEach(ReaderOnlineFont.all) { font in
                    fontRow(font)
                }
            } header: {
                Text("选择字体")
            } footer: {
                Text("以上字体免费开源，采用 SIL Open Font License 1.1。选择字体后点击下方按钮下载，下载完成会自动保存并启用。")
            }

            if let selectedFont {
                Section {
                    downloadRow(selectedFont)
                } header: {
                    Text("\(selectedFont.name) · \(selectedFont.styleName)")
                }
            }
        }
        .listStyle(.plain)
        .readingScrollContentBackgroundHidden()
        .background(ReaderChromePalette.sheetBackground(isEInk: isEInk).ignoresSafeArea())
        .navigationTitle("免费在线字体")
        .navigationBarTitleDisplayMode(.inline)
        .readerStyleNavigationBar(isEInk: isEInk)
        .onDisappear {
            downloadTask?.cancel()
        }
    }

    private func fontRow(_ font: ReaderOnlineFont) -> some View {
        let selected = selectedFont?.id == font.id
        let installed = downloadedIDs.contains(font.id)
        return Button {
            guard downloadingFontID == nil else { return }
            selectedFont = font
            errorMessage = nil
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(font.name)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text(font.styleName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(ReaderChromePalette.controlWellColor(isEInk: isEInk), in: Capsule())
                    }
                    Text(font.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text(installed ? "已下载" : "约 \(font.sizeText)")
                        .font(.system(size: 11))
                        .foregroundStyle(installed ? ReadingTheme.accent : Color.secondary)
                }
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(ReadingTheme.accent)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(downloadingFontID != nil)
        .accessibilityLabel("\(font.name)（\(font.styleName)）")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("reader.onlineFont.\(font.id)")
    }

    private func downloadRow(_ font: ReaderOnlineFont) -> some View {
        let installed = downloadedIDs.contains(font.id)
        let downloading = downloadingFontID == font.id
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                activate(font)
            } label: {
                HStack(spacing: 8) {
                    if downloading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: installed ? "checkmark.circle" : "arrow.down.circle")
                    }
                    Text(buttonTitle(font, installed: installed, downloading: downloading))
                        .font(.system(size: 14, weight: .semibold))
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
            }
            .buttonStyle(.borderedProminent)
            .disabled(downloadingFontID != nil)
            .accessibilityIdentifier("reader.onlineFont.activate")

            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            } else if installed {
                Text("已保存到本机，可随时使用，无需再次下载。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Text("下载完成后自动保存并启用。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func buttonTitle(_ font: ReaderOnlineFont, installed: Bool, downloading: Bool) -> String {
        if downloading { return "正在下载并保存…" }
        if installed { return "启用“\(font.name)”" }
        return "下载并启用（约 \(font.sizeText)）"
    }

    private func activate(_ font: ReaderOnlineFont) {
        guard downloadingFontID == nil else { return }
        errorMessage = nil
        if downloadedIDs.contains(font.id) {
            onSelect(font.fileName)
            dismiss()
            return
        }
        downloadingFontID = font.id
        downloadTask?.cancel()
        downloadTask = Task {
            do {
                let installed = try await ReaderFontStore.download(font)
                guard !Task.isCancelled else { return }
                downloadedIDs.insert(font.id)
                downloadingFontID = nil
                downloadTask = nil
                onSelect(installed)
                dismiss()
            } catch is CancellationError {
                downloadingFontID = nil
                downloadTask = nil
            } catch {
                guard !Task.isCancelled else { return }
                downloadingFontID = nil
                downloadTask = nil
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct ResolvedReadingPalette {
    let preset: ReaderStylePreset
    let slot: ReaderBackgroundSlot
    let base: ReaderStylePreset
    let foreground: UIColor
    let imageFile: ReaderBackgroundFile?
}

struct ReadingPaletteSelection {
    var presetID: String
    var previousDayID: String
    var manualSlot: ReaderBackgroundSlot?
    var linked: Bool
    var applicationMode: String

    private var preset: ReaderStylePreset { .resolve(presetID) }

    var defaultDayPreset: ReaderStylePreset {
        if preset.id != "night" { return preset }
        let previous = ReaderStylePreset.resolve(previousDayID)
        return previous.id == "night" ? .resolve("wechat") : previous
    }

    private func activeSlot(in scheme: ColorScheme) -> ReaderBackgroundSlot {
        if linked && applicationMode != "3" {
            return applicationMode == "2" || (applicationMode == "0" && scheme == .dark) ? .night : .day
        }
        return manualSlot ?? (preset.id == "night" ? .night : .day)
    }

    @MainActor
    private func owner(for slot: ReaderBackgroundSlot, backgrounds: ReaderBackgroundStore) -> ReaderStylePreset {
        guard preset.id == "night", slot == .day else { return preset }
        // An explicit night preset can supply its own day slot. Otherwise restore
        // the remembered day preset, including that preset's custom settings.
        let day = ReaderBackgroundTarget(preset, .day)
        if backgrounds.isEnabled(for: preset), backgrounds.file(for: day) != nil || backgrounds.textColor(for: day) != nil {
            return preset
        }
        return defaultDayPreset
    }

    @MainActor
    func resolve(in scheme: ColorScheme, backgrounds: ReaderBackgroundStore) -> ResolvedReadingPalette {
        let slot = activeSlot(in: scheme)
        let activePreset = owner(for: slot, backgrounds: backgrounds)
        let base = applicationMode == "3" ? ReaderStylePreset.eInk : slot.defaultStyle(for: defaultDayPreset)
        let target = ReaderBackgroundTarget(activePreset, slot)
        let customized = applicationMode != "3" && backgrounds.isEnabled(for: activePreset)
        return ResolvedReadingPalette(
            preset: activePreset, slot: slot, base: base,
            foreground: customized ? (backgrounds.textColor(for: target) ?? base.foreground) : base.foreground,
            imageFile: customized ? backgrounds.file(for: target) : nil
        )
    }

    mutating func choose(_ id: String, in scheme: ColorScheme) {
        let chosen = ReaderStylePreset.resolve(id)
        select(chosen)
        manualSlot = nil
        // Day swatches select a pair and continue following the linked appearance.
        if chosen.id == "night" { requestNight(true, in: scheme) }
    }

    @MainActor
    mutating func toggleNight(in scheme: ColorScheme, backgrounds: ReaderBackgroundStore) {
        guard applicationMode != "3" else { return }
        let next: ReaderBackgroundSlot = activeSlot(in: scheme) == .day ? .night : .day
        select(owner(for: .day, backgrounds: backgrounds))
        manualSlot = next
        requestNight(next == .night, in: scheme)
    }

    private mutating func select(_ chosen: ReaderStylePreset) {
        if chosen.id != "night" { previousDayID = chosen.id }
        else if preset.id != "night" { previousDayID = preset.id }
        presetID = chosen.id
    }

    private mutating func requestNight(_ night: Bool, in scheme: ColorScheme) {
        guard linked else { return }
        if applicationMode == "0" {
            if night != (scheme == .dark) { linked = false }
        } else if applicationMode != "3" {
            applicationMode = night ? "2" : "1"
        }
    }
}

@MainActor
struct ReadingPalettePreference: DynamicProperty {
    @Environment(\.colorScheme) private var systemAppearance
    @AppStorage("themeMode") private var applicationMode = "0"
    @AppStorage("readerTheme") private var preset = "wechat"
    @AppStorage("readerPreviousDayTheme") private var savedDay = "wechat"
    @AppStorage("readerManualAppearance") private var manualSlot = ""
    @AppStorage("linkReadingAppearance") var linked = false
    @ObservedObject var backgrounds: ReaderBackgroundStore
    @State private var loaded: (file: ReaderBackgroundFile, image: UIImage)?

    init(backgrounds: ReaderBackgroundStore = .shared) {
        self.backgrounds = backgrounds
    }

    private var selection: ReadingPaletteSelection {
        get {
            ReadingPaletteSelection(presetID: preset, previousDayID: savedDay, manualSlot: ReaderBackgroundSlot(rawValue: manualSlot),
                                    linked: linked, applicationMode: applicationMode)
        }
        nonmutating set {
            preset = newValue.presetID
            savedDay = newValue.previousDayID
            manualSlot = newValue.manualSlot?.rawValue ?? ""
            linked = newValue.linked
            applicationMode = newValue.applicationMode
        }
    }

    var resolved: ResolvedReadingPalette { selection.resolve(in: systemAppearance, backgrounds: backgrounds) }
    var defaultDayPreset: ReaderStylePreset { selection.defaultDayPreset }
    func choose(_ id: String) { selection.choose(id, in: systemAppearance) }
    func toggleNight() { selection.toggleNight(in: systemAppearance, backgrounds: backgrounds) }

    var backgroundImage: UIImage? {
        guard let loaded, loaded.file == resolved.imageFile else { return nil }
        return loaded.image
    }

    func loadBackground(_ file: ReaderBackgroundFile?) async {
        guard !Task.isCancelled else { return }
        guard let file else { loaded = nil; return }
        guard loaded?.file != file else { return }
        let image = await Task.detached(priority: .userInitiated) { ReaderBackgroundStore.load(from: file.url) }.value
        guard !Task.isCancelled else { return }
        loaded = image.map { (file, $0) }
    }
}
