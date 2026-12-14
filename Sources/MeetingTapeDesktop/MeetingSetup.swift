import AppKit
import AVFoundation
import MeetingTapeTranscription
import SwiftUI

enum MeetingSetupRepair: Hashable, Identifiable {
    case senseVoice
    case post(TranscriptModel)
    case doubao
    case translation(String)
    case minutes(TextModelLocation)

    var id: Self { self }
    var title: String {
        switch self {
        case .senseVoice: "SenseVoice 本地字幕"
        case .post(let model): model.name
        case .doubao: "豆包 · 火山引擎"
        case .translation: "翻译语言包"
        case .minutes(let provider): provider.name
        }
    }
}

enum MeetingSetupStatus: Equatable {
    case ready
    case configured
    case checking
    case missing(MeetingSetupRepair)
    case unavailable(String)

    var usable: Bool { self == .ready || self == .configured }
    var repair: MeetingSetupRepair? {
        if case .missing(let repair) = self { return repair }
        return nil
    }
    var label: String {
        switch self {
        case .ready: "已就绪"
        case .configured: "已配置"
        case .checking: "正在读取配置…"
        case .missing: "未就绪"
        case .unavailable(let reason): reason
        }
    }
}

enum MeetingSetup {
    static func post(_ model: TranscriptModel, inventory: TranscriptionInventory?) -> MeetingSetupStatus {
        guard model.local else { return doubao(inventory: inventory) }
        guard let inventory else { return .checking }
        guard inventory.localSupported else { return .unavailable("需要 Apple 芯片和至少 16 GB 内存") }
        if inventory.settings.installations[model.rawValue]?.available == true { return .ready }
        return .missing(.post(model))
    }

    static func doubao(inventory: TranscriptionInventory?, verified: Bool = false) -> MeetingSetupStatus {
        guard let inventory else { return .checking }
        guard inventory.credentialConfigured else { return .missing(.doubao) }
        return verified ? .ready : .configured
    }

    static func senseVoice() -> MeetingSetupStatus {
        (try? LocalLiveRuntime().installation()) == nil ? .missing(.senseVoice) : .ready
    }

    static func recognition(_ provider: LiveRecognitionProvider, inventory: TranscriptionInventory?, senseVoice: MeetingSetupStatus) -> MeetingSetupStatus {
        provider == .senseVoice ? senseVoice : doubao(inventory: inventory)
    }

    static func minutes(_ settings: TextModelSettings, hasCloudKey: (TextModelConnection) -> Bool = {
        (try? TextModelCredentials.load(connection: $0)) != nil
    }) -> MeetingSetupStatus {
        guard settings.configured else { return .missing(.minutes(settings.provider)) }
        if settings.provider == .cloud && !hasCloudKey(settings.connection) { return .missing(.minutes(.cloud)) }
        return .configured
    }
}

struct MeetingSetupSheet: View {
    let model: AppModel
    let repair: MeetingSetupRepair
    var returnTitle = "完成"
    var canReturn: () -> Bool = { true }
    var onReturn: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        switch repair {
        case .senseVoice:
            LocalLiveSettingsView(captions: model.liveCaptions, returnTitle: returnTitle, onReturn: finish)
        case .post(let family):
            SettingsLocalModelView(model: model.transcription, family: family, returnTitle: returnTitle, onReturn: finish)
        case .doubao:
            SettingsDoubaoConnectionView(model: model.transcription, returnTitle: returnTitle, onReturn: finish)
        case .minutes(let provider):
            SettingsTextConnectionView(provider: provider, returnTitle: returnTitle, onReturn: finish)
        case .translation(let target):
            VStack(alignment: .leading, spacing: 18) {
                Text(repair.title).font(.title2.weight(.semibold))
                if #available(macOS 26, *) { LocalTranslationSetup(target: target) }
                else { Text("本地实时翻译需要 macOS 26。").foregroundStyle(.secondary) }
                HStack { Spacer(); Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction) }
            }.padding(26).frame(width: 470)
        }
    }

    private func finish() {
        let current = canReturn()
        dismiss()
        if current { onReturn() }
    }
}

struct MeetingSetupPermissions: View {
    @State private var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var requesting = false

    var body: some View {
        SettingsGroup("录音权限") {
            SettingsRow("麦克风", detail: "录下自己的声音。", symbol: "mic") {
                switch microphone {
                case .authorized:
                    Label("已允许", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .restricted:
                    Text("由系统限制").foregroundStyle(.secondary)
                case .notDetermined:
                    Button("允许访问", action: requestMicrophone).disabled(requesting)
                default:
                    Button("打开麦克风设置") { openPrivacy("Privacy_Microphone") }
                }
            }
            Divider()
            SettingsRow("系统音频", detail: "录下会议中其他人的声音。首次录音时由系统请求授权。", symbol: "speaker.wave.2") {
                Button("打开系统音频设置") { openPrivacy("Privacy_ScreenCapture") }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshMicrophone()
        }
        .onAppear(perform: refreshMicrophone)
    }

    private func requestMicrophone() {
        requesting = true
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            refreshMicrophone()
            requesting = false
        }
    }

    private func refreshMicrophone() { microphone = AVCaptureDevice.authorizationStatus(for: .audio) }

    private func openPrivacy(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }
}
