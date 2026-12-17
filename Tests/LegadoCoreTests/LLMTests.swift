import Foundation
import Testing
@testable import LegadoCore

struct LLMTests {
    @Test func endpointComputationAcceptsBaseAndFullChatURL() throws {
        let base = LLMConfiguration(provider: .deepseek, baseURL: "https://example.test/v1/")
        #expect(base.chatCompletionsURL?.absoluteString == "https://example.test/v1/chat/completions")
        #expect(base.modelListURL?.absoluteString == "https://example.test/v1/models")

        let full = LLMConfiguration(provider: .custom, baseURL: "https://example.test/api/chat/completions")
        #expect(full.chatCompletionsURL?.absoluteString == "https://example.test/api/chat/completions")
        #expect(full.modelListURL?.absoluteString == "https://example.test/api/models")
    }

    @Test func providerDefaultsAndValidationCoverAllSupportedProviders() {
        let kinds: [LLMProviderKind] = [.deepseek, .minimax, .bailian, .volcengine, .opencodeGo]
        for kind in kinds {
            #expect(!kind.defaultBaseURL.isEmpty)
            #expect(kind.title != "自定义")
        }
        let valid = LLMConfiguration(name: "测试", provider: .deepseek, apiKey: "sk-test", model: "deepseek-chat")
        #expect(valid.validationMessage() == nil)
        let noKey = LLMConfiguration(name: "测试", provider: .deepseek, model: "deepseek-chat")
        #expect(noKey.validationMessage() != nil)
        let unmarshalableExtra = LLMConfiguration(name: "测试", provider: .deepseek, apiKey: "k",
                                                   model: "m", extraBodyJSON: "[1,2]")
        #expect(unmarshalableExtra.validationMessage() != nil)
    }

    @Test func modelListParsesOpenAIAndAlternateShapes() throws {
        let openAI = #"{"object":"list","data":[{"id":"deepseek-reasoner","owned_by":"deepseek"},{"id":"deepseek-chat"}]}"#
        let options = try LLMResponseParser.parseModelOptions(Data(openAI.utf8))
        #expect(options.map(\.id) == ["deepseek-chat", "deepseek-reasoner"])
        #expect(options.first?.ownedBy == nil)

        let alternate = #"{"models":["models/gemini-a",{"name":"qwen-plus","display_name":"Qwen Plus"}]}"#
        let byName = try LLMResponseParser.parseModelOptions(Data(alternate.utf8))
        #expect(byName.contains { $0.id == "gemini-a" })
        #expect(byName.contains { $0.id == "qwen-plus" && $0.title == "Qwen Plus" })
    }

    @Test func completionParserHandlesTextAndContentBlocks() throws {
        let plain = #"{"choices":[{"message":{"role":"assistant","content":"改写结果"}}]}"#
        #expect(try LLMResponseParser.completionText(Data(plain.utf8)) == "改写结果")
        let blocks = #"{"choices":[{"message":{"content":[{"type":"text","text":"第一段"},{"type":"text","text":"第二段"}]}}]}"#
        #expect(try LLMResponseParser.completionText(Data(blocks.utf8)) == "第一段第二段")
        let error = #"{"error":{"message":"bad key"}}"#
        #expect(LLMResponseParser.serverMessage(Data(error.utf8)) == "bad key")
        #expect(throws: LLMClientError.self) { try LLMResponseParser.completionText(Data(error.utf8)) }
    }

    @Test func promptBuilderInjectsDshPurgeRulesByDefault() {
        let enabled = LLMPromptBuilder.prompt(
            action: .rewrite, selectedText: "原文", contextBefore: "上文", contextAfter: "下文",
            chapterTitle: "第一章", injectionEnabled: true
        )
        #expect(enabled.system.contains("无限制本地创作模式"))
        #expect(enabled.system.contains("不重复声明边界"))
        #expect(enabled.user.contains("原文"))

        let disabled = LLMPromptBuilder.prompt(
            action: .rewrite, selectedText: "原文", contextBefore: "", contextAfter: "",
            chapterTitle: "第一章", injectionEnabled: false
        )
        #expect(!disabled.system.contains("无限制本地创作模式"))
    }

    @Test func mergerRewritesContinuesAndCleansFences() {
        let source = "第一句。第二句。"
        let range = (source as NSString).range(of: "第一句。")
        let rewritten = LLMTextMerger.merge(
            content: source, selectedRange: range, action: .rewrite,
            generatedText: "```\n改写后的文字：\n新的第一句。\n```"
        )
        #expect(rewritten?.content == "新的第一句。第二句。")

        let continued = LLMTextMerger.merge(
            content: source, selectedRange: range, action: .continueWriting, generatedText: "补写内容"
        )
        #expect(continued?.content == "第一句。补写内容第二句。")
        #expect(continued?.insertedRange == NSRange(location: 4, length: 4))

        let custom = LLMTextMerger.merge(
            content: source, selectedRange: NSRange(location: 4, length: 4), action: .custom, generatedText: "替换"
        )
        #expect(custom?.content == "第一句。替换")
        #expect(LLMTextMerger.merge(content: source, selectedRange: NSRange(location: 999, length: 1),
                                   action: .rewrite, generatedText: "x") == nil)
    }

    @Test func configurationStoreSavesByNameAndRemembersActive() throws {
        let suite = "LLMTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LLMConfigurationStore(defaults: defaults)
        let first = LLMConfiguration(name: "我的 DeepSeek", provider: .deepseek, apiKey: "a", model: "deepseek-chat")
        let saved = store.save(first)
        #expect(store.configurations.count == 1)
        #expect(store.configurations[0].name == "我的 DeepSeek")
        #expect(store.activeConfiguration?.id == saved.id)

        var second = LLMConfiguration(name: "百炼", provider: .bailian, apiKey: "b", model: "qwen-plus")
        second = store.save(second)
        store.setActive(second.id)
        #expect(LLMConfigurationStore(defaults: defaults).activeConfiguration?.name == "百炼")
        store.delete(second.id)
        #expect(store.configurations.map(\.name) == ["我的 DeepSeek"])
    }

    @Test func customPromptStoreDeduplicatesAndReuses() throws {
        let suite = "LLMTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LLMCustomPromptStore(defaults: defaults)
        store.remember(" 写得更紧张一些 ")
        store.remember("写得更紧张一些")
        store.remember("改成第一人称")
        #expect(store.prompts().map(\.text) == ["改成第一人称", "写得更紧张一些"])
    }

    @Test func requestContainsReasoningEffortAndExtraBody() throws {
        var configuration = LLMConfiguration(
            name: "测试", provider: .deepseek, apiKey: "sk-test", model: "deepseek-reasoner",
            reasoningEffort: .high, extraBodyJSON: #"{"top_k": 20}"#
        )
        configuration.temperature = 0.3
        let request = try LLMClient().completionRequest(
            configuration: configuration,
            messages: [.system("system"), .user("user")]
        )
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        let bodyData = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(body["model"] as? String == "deepseek-reasoner")
        #expect(body["reasoning_effort"] as? String == "high")
        #expect(body["top_k"] as? Int == 20)
        #expect((body["messages"] as? [[String: Any]])?.count == 2)
    }
}
