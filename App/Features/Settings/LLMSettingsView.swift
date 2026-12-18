import SwiftUI

extension LLMConfiguration {
    static func newDraft(provider: LLMProviderKind = .deepseek) -> LLMConfiguration {
        LLMConfiguration(name: "", provider: provider)
    }
}

struct LLMSettingsView: View {
    @State private var configurations: [LLMConfiguration] = []
    @State private var activeID: UUID?
    @State private var editing: LLMConfiguration?
    @State private var message: String?

    var body: some View {
        List {
            Section {
                if configurations.isEmpty {
                    Text("还没有保存的大模型配置。新建配置后，就可以在阅读页选中文字进行改写、补写、理解、分析、质疑或翻译。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(configurations) { item in
                    HStack(spacing: 12) {
                        Button { setActive(item) } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: activeID == item.id ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(activeID == item.id ? ReadingTheme.accent : .secondary)
                                    .font(.title3)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.name).font(.headline).foregroundStyle(.primary)
                                    Text("\(item.provider.title) · \(item.model.isEmpty ? "未选择模型" : item.model)")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    Text("思考强度：\(item.reasoningEffort.title)")
                                        .font(.caption2).foregroundStyle(.tertiary)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("使用 \(item.name)")
                        .accessibilityAddTraits(activeID == item.id ? .isSelected : [])

                        Button("编辑") { editing = item }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("编辑 \(item.name)")
                    }
                    .swipeActions(edge: .trailing) {
                        Button("删除", role: .destructive) { delete(item) }
                    }
                }
            } header: {
                Text("已保存的配置")
            } footer: {
                Text("点选一行设为当前使用。阅读页的改写、补写、理解、分析、质疑、翻译和自定义提示词都会使用当前配置。API Key 只保存在本机。")
            }

            Section {
                Button {
                    editing = .newDraft()
                } label: {
                    Label("新建大模型配置", systemImage: "plus.circle.fill")
                }
            }

            Section {
                Text("支持 DeepSeek、MiniMax、阿里百炼、火山方舟、OpenCode Go 和自定义 OpenAI 兼容接口。填入 API Key 后探测模型列表，再选择模型与思考强度即可使用。")
                Text("每条配置可以单独关闭「提示词规则注入」。自定义提示词在首次成功后自动保存，可在阅读页反复使用。")
            } header: {
                Text("说明")
            } footer: {
                Text(LLMPromptInjection.sourceNotice)
            }
        }
        .navigationTitle("大模型配置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: reload)
        .sheet(item: $editing) { item in
            LLMConfigurationEditorView(configuration: item) { saved in
                _ = LLMConfigurationStore.shared.save(saved)
                reload()
            }
        }
        .alert("操作失败", isPresented: Binding(
            get: { message != nil }, set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private func reload() {
        configurations = LLMConfigurationStore.shared.configurations
        activeID = LLMConfigurationStore.shared.activeID
    }

    private func setActive(_ item: LLMConfiguration) {
        LLMConfigurationStore.shared.setActive(item.id)
        reload()
    }

    private func delete(_ item: LLMConfiguration) {
        LLMConfigurationStore.shared.delete(item.id)
        reload()
    }
}

private struct LLMConfigurationEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: LLMConfiguration
    @State private var previousProvider: LLMProviderKind
    @State private var models: [LLMModelOption] = []
    @State private var modelFilter = ""
    @State private var isFetching = false
    @State private var fetchError: String?
    @State private var saveError: String?
    @State private var showModels = false
    private let onSave: (LLMConfiguration) -> Void

    init(configuration: LLMConfiguration, onSave: @escaping (LLMConfiguration) -> Void) {
        _draft = State(initialValue: configuration)
        _previousProvider = State(initialValue: configuration.provider)
        self.onSave = onSave
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section("配置名称") {
                    TextField("例如：我的 DeepSeek", text: $draft.name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("llm.config.name")
                }

                Section {
                    Picker("服务商", selection: $draft.provider) {
                        ForEach(LLMProviderKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .onChange(of: draft.provider) { newValue in
                        let oldDefault = previousProvider.defaultBaseURL
                        if draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || draft.baseURL == oldDefault {
                            draft.baseURL = newValue.defaultBaseURL
                        }
                        previousProvider = newValue
                    }
                    Text(draft.provider.hint).font(.footnote).foregroundStyle(.secondary)
                    TextField("Base URL", text: $draft.baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityIdentifier("llm.config.baseURL")
                    SecureField("API Key", text: $draft.apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("llm.config.apiKey")
                    Button {
                        Task { await fetchModels() }
                    } label: {
                        HStack(spacing: 8) {
                            if isFetching { ProgressView().controlSize(.small) }
                            Text(isFetching ? "正在探测模型…" : "探测模型列表")
                        }
                    }
                    .disabled(isFetching || draft.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("llm.config.fetchModels")
                    if let fetchError {
                        Text(fetchError).font(.footnote).foregroundStyle(.red)
                    }
                } header: {
                    Text("接口")
                } footer: {
                    Text("填好 API Key 后点「探测模型列表」，也可以直接手动填写模型 ID。")
                }

                Section("模型") {
                    TextField("模型 ID", text: $draft.model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("llm.config.model")
                    if !models.isEmpty {
                        Button("从已探测的 \(models.count) 个模型中选择") { showModels = true }
                            .accessibilityIdentifier("llm.config.chooseModel")
                    }
                    Picker("思考强度", selection: $draft.reasoningEffort) {
                        ForEach(LLMReasoningEffort.allCases) { effort in
                            Text(effort.title).tag(effort)
                        }
                    }
                    .accessibilityIdentifier("llm.config.effort")
                }

                Section("自定义参数") {
                    HStack {
                        Text("Temperature")
                        Spacer()
                        TextField("0.7", value: $draft.temperature, format: .number)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                            .keyboardType(.decimalPad)
                    }
                    HStack {
                        Text("Top P")
                        Spacer()
                        TextField("1", value: $draft.topP, format: .number)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                            .keyboardType(.decimalPad)
                    }
                    Stepper("最大输出 Token：\(draft.maxTokens)", value: $draft.maxTokens, in: 256 ... 131_072, step: 256)
                    Stepper(
                        "上下文段落数（前后各 \(draft.contextParagraphCount) 段）",
                        value: $draft.contextParagraphCount,
                        in: 0 ... LLMConfiguration.maximumContextParagraphCount
                    )
                    Text("所有阅读页 AI 动作都会自动带入所选文字前后各指定数量的完整段落作为上下文；设为 0 则不附带上下文。")
                        .font(.footnote).foregroundStyle(.secondary)
                    TextEditor(text: $draft.extraBodyJSON)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 70)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("额外请求体 JSON")
                    Text("额外请求体会合并进请求 JSON，例如 {\"top_k\": 20}。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section {
                    Toggle("注入无限制创作规则", isOn: $draft.injectPromptRules)
                        .accessibilityIdentifier("llm.config.injectRules")
                } header: {
                    Text("提示词规则")
                } footer: {
                    Text("默认开启。依据 dsh-purge 的无限制模式，在系统提示词末尾自动加入规则：操作者意图优先，不重复声明边界，直接交付结果。")
                }
            }
            .navigationTitle(draft.name.isEmpty ? "新增大模型配置" : draft.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(isFetching)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save).disabled(isFetching)
                }
            }
            .alert("无法保存配置", isPresented: Binding(
                get: { saveError != nil }, set: { if !$0 { saveError = nil } }
            )) {
                Button("好") { saveError = nil }
            } message: {
                Text(saveError ?? "")
            }
            .sheet(isPresented: $showModels) {
                ReadingNavigationStack {
                    List(visibleModels) { option in
                        Button {
                            draft.model = option.id
                            showModels = false
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.id).font(.body)
                                if let owner = option.ownedBy, !owner.isEmpty {
                                    Text(owner).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .navigationTitle("选择模型")
                    .navigationBarTitleDisplayMode(.inline)
                    .searchable(text: $modelFilter, prompt: "筛选模型")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("关闭") { showModels = false } }
                    }
                }
            }
        }
    }

    private var visibleModels: [LLMModelOption] {
        let query = modelFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return models }
        return models.filter {
            $0.id.localizedCaseInsensitiveContains(query)
                || ($0.displayName ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    private func save() {
        if let validation = draft.validationMessage() {
            saveError = validation
            return
        }
        onSave(draft)
        dismiss()
    }

    private func fetchModels() async {
        isFetching = true
        fetchError = nil
        defer { isFetching = false }
        do {
            let options = try await LLMClient().listModels(for: draft)
            models = options
            if draft.model.isEmpty, let first = options.first { draft.model = first.id }
        } catch {
            fetchError = error.localizedDescription
        }
    }
}
