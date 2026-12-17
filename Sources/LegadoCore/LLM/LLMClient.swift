import Foundation

public struct LLMMessage: Codable, Equatable, Sendable {
    public var role: String
    public var content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }

    public static func system(_ content: String) -> LLMMessage { .init(role: "system", content: content) }
    public static func user(_ content: String) -> LLMMessage { .init(role: "user", content: content) }
}

public struct LLMModelOption: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var displayName: String?
    public var ownedBy: String?

    public init(id: String, displayName: String? = nil, ownedBy: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.ownedBy = ownedBy
    }

    public var title: String {
        guard let displayName, !displayName.isEmpty, displayName != id else { return id }
        return displayName
    }
}

public enum LLMClientError: LocalizedError, Equatable, Sendable {
    case invalidConfiguration(String)
    case invalidURL(String)
    case invalidResponse(String)
    case httpStatus(Int, String)
    case emptyResponse
    case emptyModelList

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message): message
        case .invalidURL(let value): "模型接口地址无效：\(value)"
        case .invalidResponse(let message): "模型接口返回了无法解析的响应：\(message)"
        case .httpStatus(let code, let detail):
            detail.isEmpty ? "模型接口返回 HTTP \(code)。" : "模型接口返回 HTTP \(code)：\(detail)"
        case .emptyResponse: "模型没有返回正文内容。"
        case .emptyModelList: "模型接口没有返回可用模型。"
        }
    }
}

public struct LLMClient: Sendable {
    private let sessionID: String

    public init(sessionID: String = UUID().uuidString) {
        self.sessionID = sessionID
    }

    public func listModels(for configuration: LLMConfiguration) async throws -> [LLMModelOption] {
        guard !configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LLMClientError.invalidConfiguration("请先填写 API Key。")
        }
        guard let url = configuration.modelListURL else {
            throw LLMClientError.invalidURL(configuration.baseURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("Bearer \(configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        applyProviderHeaders(to: &request, configuration: configuration)
        let data = try await perform(request)
        let values = try LLMResponseParser.parseModelOptions(data)
        guard !values.isEmpty else { throw LLMClientError.emptyModelList }
        return values
    }

    public func complete(
        configuration: LLMConfiguration,
        systemPrompt: String,
        userPrompt: String
    ) async throws -> String {
        try await complete(
            configuration: configuration,
            messages: [.system(systemPrompt), .user(userPrompt)]
        )
    }

    public func complete(configuration: LLMConfiguration, messages: [LLMMessage]) async throws -> String {
        let request = try completionRequest(configuration: configuration, messages: messages)
        let data = try await perform(request)
        let text = try LLMResponseParser.completionText(data)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LLMClientError.emptyResponse
        }
        return text
    }

    /// Internal rather than private so request-shape tests can inspect the
    /// payload without sending any network traffic.
    func completionRequest(configuration: LLMConfiguration, messages: [LLMMessage]) throws -> URLRequest {
        guard let url = configuration.chatCompletionsURL else {
            throw LLMClientError.invalidURL(configuration.baseURL)
        }
        guard !configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LLMClientError.invalidConfiguration("请先填写 API Key。")
        }
        guard !configuration.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LLMClientError.invalidConfiguration("请选择或填写模型。")
        }
        guard !messages.isEmpty else { throw LLMClientError.invalidConfiguration("提示词不能为空。") }

        var body: [String: Any] = [
            "model": configuration.model.trimmingCharacters(in: .whitespacesAndNewlines),
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
            "stream": false,
            "max_tokens": configuration.maxTokens
        ]
        if configuration.temperature >= 0 { body["temperature"] = configuration.temperature }
        if configuration.topP > 0 { body["top_p"] = configuration.topP }
        if let effort = configuration.reasoningEffort.requestValue {
            body["reasoning_effort"] = effort
            if configuration.provider == .bailian {
                body["enable_thinking"] = true
                if let budget = configuration.reasoningEffort.thinkingBudget {
                    body["thinking_budget"] = budget
                }
            }
        }
        if let extra = configuration.extraBodyJSON.data(using: .utf8),
           let dictionary = try? JSONSerialization.jsonObject(with: extra) as? [String: Any] {
            for (key, value) in dictionary { body[key] = value }
        }
        let payload = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.httpBody = payload
        request.setValue("Bearer \(configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        applyProviderHeaders(to: &request, configuration: configuration)
        return request
    }

    private func applyProviderHeaders(to request: inout URLRequest, configuration: LLMConfiguration) {
        request.setValue("Legado-iOS/1.0", forHTTPHeaderField: "User-Agent")
        if configuration.provider == .opencodeGo {
            request.setValue("legado-ios-\(sessionID)", forHTTPHeaderField: "x-opencode-session")
        }
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = max(request.timeoutInterval, 15)
        configuration.timeoutIntervalForResource = 180
        try? ApplicationSettingsStore.shared.settings.configure(configuration)
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            throw LLMClientError.invalidResponse("没有收到 HTTP 响应。")
        }
        guard (200 ... 299).contains(http.statusCode) else {
            throw LLMClientError.httpStatus(http.statusCode, LLMResponseParser.serverMessage(data))
        }
        return data
    }
}

public enum LLMResponseParser {
    public static func serverMessage(_ data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = object["error"] as? [String: Any] {
                if let message = error["message"] as? String, !message.isEmpty { return clip(message) }
                if let type = error["type"] as? String, !type.isEmpty { return clip(type) }
            }
            if let message = object["message"] as? String, !message.isEmpty { return clip(message) }
            if let detail = object["detail"] as? String, !detail.isEmpty { return clip(detail) }
        }
        return clip(String(decoding: data.prefix(800), as: UTF8.self))
    }

    private static func clip(_ value: String) -> String {
        let trimmed = value.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(500))
    }

    public static func parseModelOptions(_ data: Data) throws -> [LLMModelOption] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            throw LLMClientError.invalidResponse("模型列表不是 JSON。")
        }
        var rows: [Any] = []
        if let array = root as? [Any] {
            rows = array
        } else if let object = root as? [String: Any] {
            if let array = object["data"] as? [Any] { rows = array }
            else if let array = object["models"] as? [Any] { rows = array }
            else if let array = object["result"] as? [Any] { rows = array }
        }
        var options: [LLMModelOption] = []
        var seen = Set<String>()
        for row in rows {
            var id: String?
            var name: String?
            var owner: String?
            if let value = row as? String {
                id = value
            } else if let dict = row as? [String: Any] {
                id = (dict["id"] as? String) ?? (dict["model"] as? String) ?? (dict["name"] as? String)
                name = (dict["display_name"] as? String) ?? (dict["displayName"] as? String)
                    ?? (dict["name"] as? String)
                owner = (dict["owned_by"] as? String) ?? (dict["ownedBy"] as? String)
            }
            guard var value = id?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { continue }
            if value.hasPrefix("models/") { value.removeFirst("models/".count) }
            guard seen.insert(value).inserted else { continue }
            options.append(LLMModelOption(id: value, displayName: name, ownedBy: owner))
        }
        return options.sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
    }

    public static func completionText(_ data: Data) throws -> String {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMClientError.invalidResponse("模型响应不是 JSON 对象。")
        }
        if let error = root["error"] as? [String: Any] {
            let message = (error["message"] as? String) ?? "未知错误"
            throw LLMClientError.invalidResponse(message)
        }
        if let choices = root["choices"] as? [[String: Any]], let first = choices.first {
            if let message = first["message"] as? [String: Any] {
                if let text = contentText(message["content"]) { return text }
                if let text = message["reasoning_content"] as? String, !text.isEmpty { return text }
            }
            if let text = first["text"] as? String, !text.isEmpty { return text }
            if let text = contentText(first["delta"]) { return text }
        }
        if let text = contentText(root["output_text"]) { return text }
        if let data = root["data"] as? [[String: Any]], let first = data.first,
           let text = contentText(first["content"]) ?? (first["text"] as? String) { return text }
        throw LLMClientError.invalidResponse("响应中没有 choices[0].message.content。")
    }

    private static func contentText(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let blocks = value as? [[String: Any]] {
            let pieces = blocks.compactMap { block -> String? in
                if let text = block["text"] as? String { return text }
                if let text = block["content"] as? String { return text }
                return nil
            }
            if !pieces.isEmpty { return pieces.joined() }
        }
        if let object = value as? [String: Any] {
            if let text = object["text"] as? String { return text }
            if let text = object["content"] as? String { return text }
        }
        return nil
    }
}
