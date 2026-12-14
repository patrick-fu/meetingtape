import MeetingTapeTranscription
import SwiftUI

struct TextModelSettingsView: View {
    @State private var settings: TextModelSettings?
    @State private var connection: MeetingSetupRepair?
    @State private var status: MeetingSetupStatus = .checking
    @State private var error: String?
    private let configuration = TextModelConfiguration()

    var body: some View {
        if let settings {
            SettingsGroup("生成方式") {
                SettingsRow("转写完成后自动生成") {
                    Toggle("转写完成后自动生成纪要", isOn: preference(\.automatic, from: settings))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                Divider()
                SettingsRow("纪要语言") {
                    Picker("纪要语言", selection: preference(\.language, from: settings)) {
                        Text("简体中文").tag("zh-Hans")
                        Text("English").tag("en")
                    }.labelsHidden().frame(width: 140)
                }
            }
            SettingsGroup("文本模型") {
                SettingsRow("运行位置") {
                    Picker("运行位置", selection: preference(\.provider, from: settings)) {
                        Text("本地模型").tag(TextModelLocation.local)
                        Text("云端模型").tag(TextModelLocation.cloud)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 190)
                }
                Divider()
                SettingsRow(settings.provider == .local ? "本地服务" : "云端服务",
                            detail: settings.configured ? settings.connection.model : "填写模型名称与 API 地址。", symbol: "shippingbox") {
                    SettingsStatusLabel(status: status)
                    Button("配置模型…") { connection = .minutes(settings.provider) }
                }
            }
            Text(settings.provider == .local ? "文本模型使用转写文字，原始录音留在本机。" : "生成纪要时会将转写文字发送给已配置的服务。")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let error {
            Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            if settings == nil { Button("重新读取", action: load) }
        }
        Color.clear.frame(height: 0)
            .onAppear(perform: load)
            .sheet(item: $connection, onDismiss: load) { repair in
                if case .minutes(let provider) = repair { SettingsTextConnectionView(provider: provider) }
            }
    }

    private func load() {
        do {
            let saved = try configuration.load()
            settings = saved
            status = MeetingSetup.minutes(saved)
            error = nil
        } catch {
            settings = nil
            self.error = error.localizedDescription
        }
    }

    private func preference<Value>(_ path: WritableKeyPath<TextModelSettings, Value>, from initial: TextModelSettings) -> Binding<Value> {
        Binding(get: { settings?[keyPath: path] ?? initial[keyPath: path] }, set: { value in
            do {
                var next = try configuration.load()
                next[keyPath: path] = value
                try configuration.save(next)
                load()
            } catch { self.error = error.localizedDescription }
        })
    }
}

struct SettingsTextConnectionView: View {
    let provider: TextModelLocation
    var returnTitle = "完成"
    var onReturn: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var draft = TextModelConnection(baseURL: "")
    @State private var key = ""
    @State private var storedCloudKey = false
    @State private var message: String?
    @State private var failed = false
    @State private var verified = false
    @State private var saved = false
    @State private var loaded = false
    @State private var testing: Task<Void, Never>?
    private let configuration = TextModelConfiguration()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("\(provider.name) · 会议纪要").font(.title2.weight(.semibold))
            Text(provider == .cloud ? "测试会发送简短示例，API Key 存入系统钥匙串。" : "输入本机兼容 OpenAI 的服务地址。测试会发送简短示例。")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 12) {
                LabeledContent("API 地址") { TextField("API 地址", text: $draft.baseURL) }
                LabeledContent("模型名称") { TextField("模型名称", text: $draft.model) }
                if provider == .cloud {
                    LabeledContent("API Key") { SecureField("新的 API Key", text: $key) }
                    HStack {
                        Link("获取火山方舟 API Key ↗", destination: URL(string: "https://console.volcengine.com/ark/region:ark+cn-beijing/apiKey")!)
                        Spacer()
                        if storedCloudKey {
                            Button("移除已保存的 API Key", role: .destructive, action: removeStoredKey)
                        }
                    }.font(.caption)
                }
            }.textFieldStyle(.roundedBorder).disabled(testing != nil || !loaded)
            if let message { Text(message).font(.caption).foregroundStyle(failed ? Color.orange : .secondary).textSelection(.enabled) }
            HStack {
                if testing != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if !loaded {
                    Button("重新读取", action: load)
                } else if saved {
                    Button(returnTitle) { if let onReturn { onReturn() } else { dismiss() } }.keyboardShortcut(.defaultAction)
                } else {
                    Button("测试连接") { test(saveAfter: false) }.disabled(!canTest)
                    Button(verified ? "保存连接" : "测试并保存") {
                        if verified { save() } else { test(saveAfter: true) }
                    }.keyboardShortcut(.defaultAction).disabled(!canTest)
                }
            }
        }
        .padding(26).frame(width: 485)
        .onAppear(perform: load)
        .onChange(of: draft) { _, _ in resetVerification() }
        .onChange(of: key) { _, _ in resetVerification() }
        .onDisappear { testing?.cancel(); key = "" }
    }

    private var cleaned: TextModelConnection {
        TextModelConnection(baseURL: draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                            model: draft.model.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var canTest: Bool {
        loaded && testing == nil && !cleaned.model.isEmpty
    }

    private func load() {
        do {
            let settings = try configuration.load()
            draft = provider == .local ? settings.local : settings.cloud
            storedCloudKey = provider == .cloud && (try? TextModelCredentials.load(connection: settings.cloud)) != nil
            loaded = true
            message = nil
            failed = false
        } catch { report(error) }
    }

    private func resetVerification() {
        verified = false
        saved = false
        message = nil
        failed = false
    }

    private func test(saveAfter: Bool) {
        let connection = cleaned
        let suppliedKey = key.isEmpty ? nil : key.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try connection.endpoint(location: provider)
            guard connection.model.utf8.count <= 1024, connection.baseURL.utf8.count <= 4096 else {
                throw TranscriptionFailure("模型名称或 API 地址过长。")
            }
            if let suppliedKey {
                guard !suppliedKey.isEmpty, suppliedKey.utf8.count <= 16384, !suppliedKey.contains("\n"), !suppliedKey.contains("\r") else {
                    throw TranscriptionFailure("请输入有效的 API Key。")
                }
            }
            var next = try configuration.load()
            next.provider = provider
            if provider == .local { next.local = connection } else { next.cloud = connection }
            verified = false
            failed = false
            message = "正在测试连接…"
            testing = Task {
                defer { testing = nil }
                do {
                    _ = try await TextModelClient.generate(system: "Reply only with ready.", user: "Connection test.", settings: next, key: suppliedKey, maxTokens: 32)
                    try Task.checkCancellation()
                    verified = true
                    if saveAfter { save() } else { message = "连接测试通过，可以保存。" }
                } catch {
                    if !Task.isCancelled { report(error) }
                }
            }
        } catch { report(error) }
    }

    private func save() {
        guard verified else { return }
        do {
            let prior = try configuration.load()
            var next = prior
            next.provider = provider
            if provider == .local { next.local = cleaned } else { next.cloud = cleaned }
            try configuration.save(next)
            if provider == .cloud, !key.isEmpty {
                do { try TextModelCredentials.save(key.trimmingCharacters(in: .whitespacesAndNewlines), connection: next.cloud) }
                catch {
                    do { try configuration.save(prior) }
                    catch { throw TranscriptionFailure("API Key 保存失败，恢复之前的纪要设置也失败。请检查存储与钥匙串，再重新配置。") }
                    throw error
                }
            }
            storedCloudKey = provider == .cloud
            saved = true
            failed = false
            message = "连接已保存。"
        } catch { report(error) }
    }

    private func removeStoredKey() {
        do {
            let settings = try configuration.load()
            try TextModelCredentials.remove(connection: settings.cloud)
            resetVerification()
            storedCloudKey = false
            message = "已移除已保存地址的 API Key。"
        } catch { report(error) }
    }

    private func report(_ error: Error) {
        failed = true
        message = error.localizedDescription
    }
}
