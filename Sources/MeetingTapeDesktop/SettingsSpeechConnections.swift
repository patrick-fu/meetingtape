import MeetingTapeTranscription
import SwiftUI

struct SettingsDoubaoConnectionView: View {
    var model: TranscriptionModel
    var returnTitle = "完成"
    var onReturn: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var legacy = false
    @State private var apiKey = ""
    @State private var appID = ""
    @State private var accessToken = ""
    @State private var testMessage: String?
    @State private var testing: Task<Void, Never>?
    @State private var showOperation = false
    @State private var removeConfirmation = false

    private var configured: Bool { model.inventory?.credentialConfigured == true }
    private var enteringCredential: Bool { !configured || editing }
    private var busy: Bool { model.busy || model.updating || testing != nil }

    private var credential: DoubaoCredential {
        DoubaoCredential(apiKey: legacy ? "" : trimmed(apiKey),
                         appID: legacy ? trimmed(appID) : "", accessToken: legacy ? trimmed(accessToken) : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("豆包 · 火山引擎", systemImage: "cloud").font(.title2.weight(.semibold))
            Text("文件转写测试会发送 1 秒静音。实时识别与字幕翻译需要分别开通服务。")
                .font(.caption).foregroundStyle(.secondary)
            if enteringCredential {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("接入方式", selection: $legacy) { Text("API Key").tag(false); Text("旧版凭据").tag(true) }
                        .pickerStyle(.segmented)
                    if legacy {
                        TextField("App ID", text: $appID)
                        SecureField("Access Token", text: $accessToken)
                    } else {
                        SecureField("API Key", text: $apiKey)
                    }
                    HStack {
                        Label("保存至系统钥匙串", systemImage: "lock")
                        Spacer()
                        Link("获取 API Key ↗", destination: URL(string: "https://console.volcengine.com/speech/new/setting/apikeys")!)
                    }.font(.caption).foregroundStyle(.secondary)
                }.disabled(busy)
            } else {
                SettingsStatusLabel(status: MeetingSetup.doubao(inventory: model.inventory, verified: model.fileConnectionVerified))
                HStack {
                    Button("更新凭据…") { editing = true; showOperation = false }
                    Button("移除钥匙串凭据", role: .destructive) { removeConfirmation = true }
                }.disabled(busy)
            }
            if let message = testMessage ?? (showOperation ? model.message : nil) {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.busy)
                Button("测试连接", action: test).disabled(busy || (enteringCredential && !valid))
                if enteringCredential {
                    Button("测试并保存", action: connect).keyboardShortcut(.defaultAction).disabled(busy || !valid)
                } else {
                    Button(returnTitle) { if let onReturn { onReturn() } else { dismiss() } }
                        .keyboardShortcut(.defaultAction).disabled(busy)
                }
            }
        }
        .textFieldStyle(.roundedBorder).padding(26).frame(width: 485)
        .interactiveDismissDisabled(model.busy)
        .confirmationDialog("移除钥匙串里的豆包凭据？", isPresented: $removeConfirmation) {
            Button("移除", role: .destructive) { showOperation = true; testMessage = nil; model.removeCredentials() }
        }
        .onChange(of: legacy) { _, _ in clearInputs() }
        .onChange(of: apiKey) { _, _ in testMessage = nil }
        .onChange(of: appID) { _, _ in testMessage = nil }
        .onChange(of: accessToken) { _, _ in testMessage = nil }
        .onDisappear { testing?.cancel(); clearInputs() }
    }

    private var valid: Bool {
        let credential = credential
        return legacy ? !credential.appID.isEmpty && !credential.accessToken.isEmpty : !credential.apiKey.isEmpty
    }

    private func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func clearInputs() { apiKey = ""; appID = ""; accessToken = ""; testMessage = nil }

    private func test() {
        if !enteringCredential {
            testMessage = nil
            showOperation = true
            model.testConnection()
            return
        }
        let value = credential
        let request = Task.detached { try TranscriptionConnection.test(credential: value) }
        showOperation = false
        testMessage = "正在测试连接…"
        testing = Task {
            defer { testing = nil }
            do {
                try await request.value
                if !Task.isCancelled { testMessage = "连接测试通过，可以选择测试并保存。" }
            } catch {
                if !Task.isCancelled { testMessage = error.localizedDescription }
            }
        }
    }

    private func connect() {
        testMessage = nil
        showOperation = true
        model.connect(credential) { saved in
            if saved { clearInputs(); editing = false }
        }
    }
}

struct SettingsLocalModelView: View {
    var model: TranscriptionModel
    let family: TranscriptModel
    var returnTitle = "完成"
    var onReturn: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var profile = "low-memory"
    @State private var requestedProfile = false
    @State private var showOperation = false

    private var inventory: TranscriptionInventory? { model.inventory }
    private var installation: LocalInstallation? { inventory?.settings.installations[family.rawValue] }
    private var status: ModelInstallationStatus? { inventory?.installations.first { $0.model == family } }
    private var busy: Bool { model.busy || model.updating || inventory?.installations.contains { ["installing", "validating"].contains($0.state) } == true }
    private var ready: Bool { MeetingSetup.post(family, inventory: inventory).usable }
    private var unavailable: Bool { inventory?.localSupported != true || busy }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(family.name, systemImage: "waveform").font(.title2.weight(.semibold))
            if let inventory {
                Text("\(inventory.memoryGiB) GB 内存 · 推荐\(inventory.recommendedProfile == "standard" ? "标准版" : "节省内存版")")
                    .font(.caption).foregroundStyle(.secondary)
                if ready {
                    Label("已安装 \(installation?.profile == "standard" ? "8-bit" : "4-bit")", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                Picker("模型版本", selection: $profile) {
                    Text("节省内存 · 4-bit").tag("low-memory")
                    Text("标准 · 8-bit").tag("standard")
                }.pickerStyle(.segmented).disabled(unavailable)
                Text("首次安装需要约 \(profile == "standard" ? "12" : "10") GB 可用空间。").font(.caption).foregroundStyle(.secondary)
                if !inventory.localSupported { Text("本地模型需要 Apple 芯片和至少 16 GB 内存。").font(.caption).foregroundStyle(.orange) }
                if let status {
                    HStack {
                        if busy && ["installing", "validating"].contains(status.state) { ProgressView().controlSize(.small) }
                        Text(status.message).font(.caption).textSelection(.enabled)
                    }
                }
            } else { ProgressView().controlSize(.small) }
            if showOperation, let message = model.message { Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            HStack {
                Button("查找已有模型…") { showOperation = true; model.discoverExisting() }.disabled(busy)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if ready {
                    Button(returnTitle) { if let onReturn { onReturn() } else { dismiss() } }.keyboardShortcut(.defaultAction)
                }
            }
            HStack {
                Spacer()
                if model.existingModels[family.rawValue] != nil {
                    Button("使用已有模型") { install(reuse: true) }.disabled(unavailable)
                }
                Button(status?.state == "failed" ? "重试安装" : ready ? "安装所选版本" : "安装模型") { install(reuse: false) }
                    .buttonStyle(.borderedProminent).disabled(unavailable)
            }
        }
        .padding(26).frame(width: 485)
        .onChange(of: inventory?.recommendedProfile, initial: true) {
            guard !requestedProfile else { return }
            guard let inventory else { return }
            profile = installation?.profile ?? inventory.recommendedProfile
            requestedProfile = true
        }
    }

    private func install(reuse: Bool) {
        showOperation = true
        model.install(family, profile: profile, reuse: reuse)
    }
}
