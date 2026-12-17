import Foundation

/// A provider family with only the public endpoint defaults. Everything a
/// provider sends or requires remains editable in `LLMConfiguration`.
public enum LLMProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case deepseek
    case minimax
    case bailian
    case volcengine
    case opencodeGo
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .deepseek: "DeepSeek"
        case .minimax: "MiniMax"
        case .bailian: "阿里百炼"
        case .volcengine: "火山方舟"
        case .opencodeGo: "OpenCode Go"
        case .custom: "自定义"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .deepseek: "https://api.deepseek.com/v1"
        case .minimax: "https://api.minimaxi.com/v1"
        case .bailian: "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .volcengine: "https://ark.cn-beijing.volces.com/api/v3"
        case .opencodeGo: "https://opencode.ai/zen/go/v1"
        case .custom: ""
        }
    }

    public var hint: String {
        switch self {
        case .deepseek: "DeepSeek 开放平台，使用 OpenAI 兼容接口。"
        case .minimax: "MiniMax 开放平台，使用 OpenAI 兼容接口。"
        case .bailian: "阿里云百炼 OpenAI 兼容模式。"
        case .volcengine: "火山方舟 OpenAI 兼容接口，模型可填写推理接入点 ID。"
        case .opencodeGo: "OpenCode Go，使用 zen/go/v1 兼容接口。"
        case .custom: "自定义 OpenAI 兼容接口，可填写任意 Base URL 与模型 ID。"
        }
    }

    /// A short list used when a provider's model endpoint is unavailable or
    /// does not implement the usual `/models` route. The live probe always
    /// takes precedence and users can always type a model ID.
    public var suggestedModels: [String] {
        switch self {
        case .deepseek: ["deepseek-chat", "deepseek-reasoner"]
        case .bailian: ["qwen-plus", "qwen-max", "qwen-turbo"]
        default: []
        }
    }
}

public enum LLMReasoningEffort: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case low
    case medium
    case high

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .automatic: "默认"
        case .low: "低"
        case .medium: "中"
        case .high: "高"
        }
    }

    public var requestValue: String? {
        self == .automatic ? nil : rawValue
    }

    public var thinkingBudget: Int? {
        switch self {
        case .automatic: nil
        case .low: 1_024
        case .medium: 4_096
        case .high: 12_288
        }
    }
}

public struct LLMConfiguration: Codable, Equatable, Identifiable, Sendable {
    public static let defaultContextParagraphCount = 2
    public static let maximumContextParagraphCount = 20

    public var id: UUID
    public var name: String
    public var provider: LLMProviderKind
    public var baseURL: String
    public var apiKey: String
    public var model: String
    public var reasoningEffort: LLMReasoningEffort
    public var temperature: Double
    public var topP: Double
    public var maxTokens: Int
    public var contextParagraphCount: Int
    public var extraBodyJSON: String
    public var injectPromptRules: Bool
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String = "",
        provider: LLMProviderKind = .deepseek,
        baseURL: String? = nil,
        apiKey: String = "",
        model: String = "",
        reasoningEffort: LLMReasoningEffort = .automatic,
        temperature: Double = 0.7,
        topP: Double = 1,
        maxTokens: Int = 2_048,
        contextParagraphCount: Int = LLMConfiguration.defaultContextParagraphCount,
        extraBodyJSON: String = "",
        injectPromptRules: Bool = true,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.baseURL = baseURL ?? provider.defaultBaseURL
        self.apiKey = apiKey
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.temperature = temperature
        self.topP = topP
        self.maxTokens = maxTokens
        self.contextParagraphCount = contextParagraphCount
        self.extraBodyJSON = extraBodyJSON
        self.injectPromptRules = injectPromptRules
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, provider, baseURL, apiKey, model, reasoningEffort
        case temperature, topP, maxTokens, contextParagraphCount
        case extraBodyJSON, injectPromptRules, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        provider = try container.decodeIfPresent(LLMProviderKind.self, forKey: .provider) ?? .deepseek
        baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL) ?? provider.defaultBaseURL
        apiKey = try container.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        model = try container.decodeIfPresent(String.self, forKey: .model) ?? ""
        reasoningEffort = try container.decodeIfPresent(LLMReasoningEffort.self, forKey: .reasoningEffort) ?? .automatic
        temperature = try container.decodeIfPresent(Double.self, forKey: .temperature) ?? 0.7
        topP = try container.decodeIfPresent(Double.self, forKey: .topP) ?? 1
        maxTokens = try container.decodeIfPresent(Int.self, forKey: .maxTokens) ?? 2_048
        contextParagraphCount = try container.decodeIfPresent(Int.self, forKey: .contextParagraphCount)
            ?? Self.defaultContextParagraphCount
        extraBodyJSON = try container.decodeIfPresent(String.self, forKey: .extraBodyJSON) ?? ""
        injectPromptRules = try container.decodeIfPresent(Bool.self, forKey: .injectPromptRules) ?? true
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(provider, forKey: .provider)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(apiKey, forKey: .apiKey)
        try container.encode(model, forKey: .model)
        try container.encode(reasoningEffort, forKey: .reasoningEffort)
        try container.encode(temperature, forKey: .temperature)
        try container.encode(topP, forKey: .topP)
        try container.encode(maxTokens, forKey: .maxTokens)
        try container.encode(contextParagraphCount, forKey: .contextParagraphCount)
        try container.encode(extraBodyJSON, forKey: .extraBodyJSON)
        try container.encode(injectPromptRules, forKey: .injectPromptRules)
        try container.encode(updatedAt, forKey: .updatedAt)
    }

    public var displayName: String {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? provider.title : value
    }

    public var effectiveBaseURL: String {
        let value = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? provider.defaultBaseURL : value
    }

    /// Accepts either a service root (`.../v1`) or a complete chat URL.
    public static func strippedChatSuffix(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        let suffix = "/chat/completions"
        if value.lowercased().hasSuffix(suffix) { value.removeLast(suffix.count) }
        return value
    }

    public var chatCompletionsURL: URL? {
        let raw = effectiveBaseURL
        if raw.lowercased().hasSuffix("/chat/completions") {
            return URL(string: raw)
        }
        let base = Self.strippedChatSuffix(raw)
        return base.isEmpty ? nil : URL(string: base + "/chat/completions")
    }

    public var modelListURL: URL? {
        let base = Self.strippedChatSuffix(effectiveBaseURL)
        return base.isEmpty ? nil : URL(string: base + "/models")
    }

    public var hasUsableConnection: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && chatCompletionsURL != nil
    }

    /// Returns a user-facing reason when the configuration cannot send a
    /// request, or `nil` when the connection fields are usable.
    public func validationMessage() -> String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写配置名称。" }
        if effectiveBaseURL.isEmpty || URL(string: effectiveBaseURL)?.host == nil { return "请填写有效的 Base URL。" }
        if apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写 API Key。" }
        if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请选择或填写模型 ID。" }
        if !(0 ... 2).contains(temperature) { return "Temperature 应在 0 到 2 之间。" }
        if !(0 ... 1).contains(topP) { return "Top P 应在 0 到 1 之间。" }
        if !(1 ... 131_072).contains(maxTokens) { return "最大输出 Token 应在 1 到 131072 之间。" }
        if !(0 ... Self.maximumContextParagraphCount).contains(contextParagraphCount) {
            return "上下文段落数应在 0 到 \(Self.maximumContextParagraphCount) 之间。"
        }
        if !extraBodyJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           LLMConfiguration.decodeExtraBody(extraBodyJSON) == nil {
            return "额外请求体应为 JSON 对象。"
        }
        return nil
    }

    public static func decodeExtraBody(_ raw: String) -> [String: Any]? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else { return nil }
        return dictionary
    }
}

public final class LLMConfigurationStore: @unchecked Sendable {
    public static let shared = LLMConfigurationStore()
    public static let storageKey = "legado.llm.configurations.v1"
    public static let activeKey = "legado.llm.active-configuration.v1"

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cached: [LLMConfiguration]?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var configurations: [LLMConfiguration] {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let loaded = loadLocked()
        cached = loaded
        return loaded
    }

    public var activeID: UUID? {
        lock.lock()
        defer { lock.unlock() }
        guard let raw = defaults.string(forKey: Self.activeKey) else { return nil }
        return UUID(uuidString: raw)
    }

    public var activeConfiguration: LLMConfiguration? {
        let values = configurations
        guard let id = activeID else { return nil }
        return values.first { $0.id == id }
    }

    @discardableResult
    public func save(_ value: LLMConfiguration) -> LLMConfiguration {
        var configuration = value
        configuration.name = configuration.name.trimmingCharacters(in: .whitespacesAndNewlines)
        configuration.baseURL = configuration.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        configuration.apiKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        configuration.model = configuration.model.trimmingCharacters(in: .whitespacesAndNewlines)
        configuration.extraBodyJSON = configuration.extraBodyJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        configuration.updatedAt = Date()
        if configuration.name.isEmpty { configuration.name = configuration.provider.title }

        lock.lock()
        var values = cached ?? loadLocked()
        if let index = values.firstIndex(where: { $0.id == configuration.id }) {
            values[index] = configuration
        } else {
            values.append(configuration)
        }
        cached = values
        persistLocked(values)
        if defaults.string(forKey: Self.activeKey) == nil { defaults.set(configuration.id.uuidString, forKey: Self.activeKey) }
        lock.unlock()
        return configuration
    }

    public func delete(_ id: UUID) {
        lock.lock()
        var values = cached ?? loadLocked()
        values.removeAll { $0.id == id }
        cached = values
        persistLocked(values)
        if defaults.string(forKey: Self.activeKey) == id.uuidString {
            defaults.removeObject(forKey: Self.activeKey)
            if let first = values.first { defaults.set(first.id.uuidString, forKey: Self.activeKey) }
        }
        lock.unlock()
    }

    public func setActive(_ id: UUID?) {
        if let id { defaults.set(id.uuidString, forKey: Self.activeKey) }
        else { defaults.removeObject(forKey: Self.activeKey) }
    }

    private func loadLocked() -> [LLMConfiguration] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let values = try? JSONDecoder().decode([LLMConfiguration].self, from: data) else { return [] }
        return values.sorted { $0.updatedAt > $1.updatedAt }
    }

    private func persistLocked(_ values: [LLMConfiguration]) {
        guard let data = try? JSONEncoder().encode(values) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

public struct LLMCustomPrompt: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var text: String
    public var lastUsedAt: Date

    public init(id: UUID = UUID(), text: String, lastUsedAt: Date = Date()) {
        self.id = id
        self.text = text
        self.lastUsedAt = lastUsedAt
    }
}

public final class LLMCustomPromptStore: @unchecked Sendable {
    public static let shared = LLMCustomPromptStore()
    public static let storageKey = "legado.llm.custom-prompts.v1"
    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func prompts() -> [LLMCustomPrompt] {
        lock.lock()
        defer { lock.unlock() }
        return load()
    }

    /// Called after a custom prompt has been submitted successfully. Duplicate
    /// text is reused and moved to the front so the list stays useful.
    public func remember(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        lock.lock()
        var values = load()
        values.removeAll { $0.text == text }
        values.insert(LLMCustomPrompt(text: String(text.prefix(2_000))), at: 0)
        if values.count > 30 { values.removeLast(values.count - 30) }
        if let data = try? JSONEncoder().encode(values) { defaults.set(data, forKey: Self.storageKey) }
        lock.unlock()
    }

    public func remove(_ id: UUID) {
        lock.lock()
        var values = load()
        values.removeAll { $0.id == id }
        if let data = try? JSONEncoder().encode(values) { defaults.set(data, forKey: Self.storageKey) }
        lock.unlock()
    }

    private func load() -> [LLMCustomPrompt] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let values = try? JSONDecoder().decode([LLMCustomPrompt].self, from: data) else { return [] }
        return values.sorted { $0.lastUsedAt > $1.lastUsedAt }
    }
}
