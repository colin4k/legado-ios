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

    @Test func openCodeGoUsesZenGoDefaultBaseURL() {
        let config = LLMConfiguration(name: "Go", provider: .opencodeGo)
        #expect(config.baseURL == "https://opencode.ai/zen/go/v1")
        #expect(config.chatCompletionsURL?.absoluteString == "https://opencode.ai/zen/go/v1/chat/completions")
        #expect(config.modelListURL?.absoluteString == "https://opencode.ai/zen/go/v1/models")
    }

    @Test func paragraphContextUsesConfiguredNumberOfSurroundingParagraphs() {
        let content = "第一段。\n　第二段。\n第三段。\n第四段。\n第五段。\n　第六段。"
        let selection = (content as NSString).range(of: "第四段。")
        let two = LLMContextWindowBuilder.context(in: content, selectedRange: selection, paragraphCount: 2)
        #expect(two.before == "第二段。\n第三段。")
        #expect(two.after == "第五段。\n第六段。")

        let one = LLMContextWindowBuilder.context(in: content, selectedRange: selection, paragraphCount: 1)
        #expect(one.before == "第三段。")
        #expect(one.after == "第五段。")

        let none = LLMContextWindowBuilder.context(in: content, selectedRange: selection, paragraphCount: 0)
        #expect(none.before.isEmpty && none.after.isEmpty)
    }

    @Test func paragraphContextHandlesSelectionInsideParagraph() {
        let content = "第一段。\n第二段开头，待改写文字，后面还有内容。\n第三段。\n第四段。"
        let selection = (content as NSString).range(of: "待改写文字")
        let context = LLMContextWindowBuilder.context(in: content, selectedRange: selection, paragraphCount: 2)
        #expect(context.before == "第一段。\n第二段开头，")
        #expect(context.after == "，后面还有内容。\n第三段。")
    }

    @Test func legacyConfigurationWithoutContextCountStillDecodes() throws {
        let json = #"{"id":"11111111-1111-1111-1111-111111111111","name":"旧配置","provider":"deepseek","baseURL":"https://api.deepseek.com/v1","apiKey":"k","model":"deepseek-chat","reasoningEffort":"automatic","temperature":0.7,"topP":1,"maxTokens":2048,"extraBodyJSON":"","injectPromptRules":true,"updatedAt":0}"#
        let decoded = try JSONDecoder().decode(LLMConfiguration.self, from: Data(json.utf8))
        #expect(decoded.name == "旧配置")
        #expect(decoded.contextParagraphCount == LLMConfiguration.defaultContextParagraphCount)
        let roundTrip = try JSONDecoder().decode(LLMConfiguration.self, from: JSONEncoder().encode(decoded))
        #expect(roundTrip.contextParagraphCount == 2)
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
        #expect(enabled.user.contains("上文"))
        #expect(enabled.user.contains("下文"))

        let disabled = LLMPromptBuilder.prompt(
            action: .rewrite, selectedText: "原文", contextBefore: "", contextAfter: "",
            chapterTitle: "第一章", injectionEnabled: false
        )
        #expect(!disabled.system.contains("无限制本地创作模式"))
    }

    @Test func savedInstructionOverrideIsReusedAndCanBeReset() throws {
        let suite = "LLMInstructionTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LLMInstructionPromptStore(defaults: defaults)
        #expect(store.prompt(for: .rewrite) == LLMPromptBuilder.rewriteInstruction)
        #expect(store.prompt(for: .continueWriting) == LLMPromptBuilder.continueInstruction)

        store.save("请改写成第一人称叙述。", for: .rewrite)
        #expect(LLMInstructionPromptStore(defaults: defaults).prompt(for: .rewrite) == "请改写成第一人称叙述。")
        let overridden = LLMPromptBuilder.prompt(
            action: .rewrite, selectedText: "原文", contextBefore: "", contextAfter: "",
            chapterTitle: "第一章", instructionOverride: store.prompt(for: .rewrite)
        )
        #expect(overridden.user.contains("请改写成第一人称叙述。"))
        #expect(!overridden.user.contains("请改写下面选中的小说文字"))

        store.save("请补充后续情节。", for: .continueWriting)
        #expect(store.prompt(for: .continueWriting) == "请补充后续情节。")
        store.reset(.continueWriting)
        #expect(store.prompt(for: .continueWriting) == LLMPromptBuilder.continueInstruction)
        store.save(LLMPromptBuilder.rewriteInstruction, for: .rewrite)
        #expect(store.prompt(for: .rewrite) == LLMPromptBuilder.rewriteInstruction)
        #expect(store.prompt(for: .custom).isEmpty)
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

    @Test func normalizedOutputMatchesReaderSanitizerWhitespace() {
        let raw = "　第一段。  \n\n\n  第二段。　\n"
        #expect(LLMTextMerger.normalizedOutput(raw) == "第一段。\n第二段。")
    }

    @Test func newPresetsUseDedicatedPromptsAndKeepAnalysisOutOfBody() {
        let understanding = LLMPromptBuilder.prompt(
            action: .understand,
            selectedText: "草原上只有风。",
            contextBefore: "他推开门。",
            contextAfter: "远处传来马蹄声。",
            chapterTitle: "第一章",
            instructionOverride: "请解释这句话的象征意义。",
            injectionEnabled: false
        )
        #expect(understanding.system == LLMPromptBuilder.analysisSystemPrompt)
        #expect(understanding.user.contains("请解释这句话的象征意义。"))
        #expect(understanding.user.contains("草原上只有风。"))
        #expect(!understanding.system.contains("无限制本地创作模式"))

        let translation = LLMPromptBuilder.prompt(
            action: .translate,
            selectedText: "Hello",
            contextBefore: "",
            contextAfter: "",
            chapterTitle: "第一章",
            injectionEnabled: false
        )
        #expect(translation.system == LLMPromptBuilder.translationSystemPrompt)
        #expect(translation.user.contains(LLMPromptBuilder.translateInstruction))

        #expect(!LLMTextActionKind.understand.appliesDirectlyToDocument)
        #expect(!LLMTextActionKind.analyze.appliesDirectlyToDocument)
        #expect(!LLMTextActionKind.challenge.appliesDirectlyToDocument)
        #expect(!LLMTextActionKind.translate.appliesDirectlyToDocument)
        #expect(LLMTextActionKind.rewrite.appliesDirectlyToDocument)

        let source = "第一句。第二句。"
        let range = (source as NSString).range(of: "第一句。")
        #expect(LLMTextMerger.merge(content: source, selectedRange: range,
                                    action: .understand, generatedText: "这是解释") == nil)
        #expect(LLMTextMerger.merge(content: source, selectedRange: range,
                                    action: .analyze, generatedText: "这是分析") == nil)
        #expect(LLMTextMerger.merge(content: source, selectedRange: range,
                                    action: .challenge, generatedText: "这是质疑") == nil)
        #expect(LLMTextMerger.merge(content: source, selectedRange: range,
                                    action: .translate, generatedText: "First sentence.")?.content
                == "First sentence.第二句。")

        let answer = "第一点。\n\n第二点。\n\n"
        #expect(LLMTextMerger.normalizedAnswer(answer) == "第一点。\n\n第二点。")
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
