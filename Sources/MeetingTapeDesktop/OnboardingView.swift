import AppKit
import AVFoundation
import MeetingTapeTranscription
import Observation
import SwiftUI

private enum OnboardingStep: Int, CaseIterable {
    case introduction, permissions, models

    var title: String {
        switch self {
        case .introduction: "留住会议里的每个决定"
        case .permissions: "准备好两路声音"
        case .models: "选择需要的功能"
        }
    }
}

@Observable @MainActor
final class OnboardingPlayback {
    struct Line {
        let from: TimeInterval
        let original: String
        let translation: String
    }

    static let lines = [
        Line(from: 0, original: "Let’s keep the recording bar simple.", translation: "录音时，伴随条保持简单就好。"),
        Line(from: 2.12, original: "The original sentence comes first, then the translation.", translation: "先显示原文，再补上译文。")
    ]

    private(set) var playing = false
    private(set) var line = 0
    private(set) var progress = 0.0
    private(set) var translated = false
    private(set) var error: String?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var tracker: Task<Void, Never>?

    func toggle() {
        if playing {
            tracker?.cancel()
            player?.pause()
            playing = false
        } else {
            play()
        }
    }

    func play(line index: Int? = nil) {
        tracker?.cancel()
        do {
            if player == nil {
                guard let url = Bundle.main.url(forResource: "Welcome", withExtension: "m4a") else {
                    throw DesktopFailure(message: "找不到示例音频。")
                }
                player = try AVAudioPlayer(contentsOf: url)
            }
            guard let player else { throw DesktopFailure(message: "示例音频暂时无法播放。") }
            if let index, Self.lines.indices.contains(index) {
                line = index
                player.currentTime = Self.lines[index].from
            }
            guard player.play() else { throw DesktopFailure(message: "示例音频暂时无法播放。") }
            error = nil
            playing = true
            tracker = Task { [weak self] in
                while !Task.isCancelled {
                    guard player.isPlaying else { self?.stop(); return }
                    let position = player.currentTime
                    let index = Self.lines.lastIndex { $0.from <= position } ?? 0
                    self?.line = index
                    self?.translated = position - Self.lines[index].from >= 0.45
                    self?.progress = position / max(0.01, player.duration)
                    do { try await Task.sleep(for: .milliseconds(40)) }
                    catch { return }
                }
            }
        } catch {
            playing = false
            self.error = error.localizedDescription
        }
    }

    func stop() {
        tracker?.cancel()
        tracker = nil
        player?.stop()
        player?.currentTime = 0
        line = 0
        progress = 0
        translated = false
        playing = false
    }
}

struct OnboardingView: View {
    var model: AppModel
    var updater: AppUpdater
    @State private var step = OnboardingStep.introduction
    @State private var repair: MeetingSetupRepair?
    @State private var preparing = false
    @State private var senseVoice: MeetingSetupStatus = .checking
    @State private var textSettings: TextModelSettings?
    @State private var minutesStatus: MeetingSetupStatus = .checking
    @State private var error: String?

    private var playback: OnboardingPlayback { model.onboardingPlayback }
    private var captions: LiveCaptionModel { model.liveCaptions }
    private var preferences: SettingsPreferences { model.settingsPreferences }
    private var inventory: TranscriptionInventory? { model.transcription.inventory }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 31, height: 31)
                    .accessibilityHidden(true)
                Text("MeetingTape").font(.headline)
                Spacer()
                Button("稍后设置", action: model.finishOnboarding).buttonStyle(.link)
            }.padding(.horizontal, 25).padding(.vertical, 15)
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    Text(step.title).font(.system(size: 27, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    switch step {
                    case .introduction: introduction
                    case .permissions: permissions
                    case .models: features
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 29).padding(.top, 8).padding(.bottom, 20)
            }
            .id(step)
            Divider()
            footer.padding(.horizontal, 25).padding(.vertical, 14)
        }
        .frame(maxWidth: 625, maxHeight: 575)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Color.primary.opacity(0.09)) }
        .shadow(color: .black.opacity(0.09), radius: 20, y: 8)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            LinearGradient(colors: [.blue.opacity(0.12), .indigo.opacity(0.16)], startPoint: .bottomLeading, endPoint: .topTrailing)
        }
        .onChange(of: step) { _, _ in playback.stop() }
        .onDisappear { playback.stop() }
        .onAppear(perform: refreshSetup)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshSetup() }
        .sheet(item: $repair, onDismiss: refreshSetup) { repair in
            MeetingSetupSheet(model: model, repair: repair, returnTitle: "返回引导")
        }
        .sheet(isPresented: $preparing) { MeetingSetupRecordingView(model: model) }
    }

    private var footer: some View {
        ZStack {
            HStack(spacing: 8) {
                ForEach(OnboardingStep.allCases, id: \.rawValue) { item in
                    Circle().fill(item == step ? Color.accentColor : Color.secondary.opacity(0.4)).frame(width: 5, height: 5)
                }
            }.accessibilityLabel("第 \(step.rawValue + 1) 步，共 \(OnboardingStep.allCases.count) 步")
            HStack {
                if let previous = OnboardingStep(rawValue: step.rawValue - 1) {
                    Button { step = previous } label: { Label("上一步", systemImage: "chevron.left") }
                }
                Spacer()
                if let next = OnboardingStep(rawValue: step.rawValue + 1) {
                    Button("继续") { step = next }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                } else {
                    Button("进入资料库", action: model.finishOnboarding)
                    Button("开始录音…") { preparing = true }.buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction).disabled(!model.canStart)
                }
            }
        }
    }

    private var introduction: some View {
        let line = OnboardingPlayback.lines[playback.line]
        return Group {
            VStack(spacing: 13) {
                VStack(alignment: .leading, spacing: 8) {
                    if playback.playing || playback.progress > 0 {
                        Text(line.original).font(.system(size: 16, weight: .medium))
                        Text(playback.translated ? line.translation : "正在翻译…")
                            .font(.system(size: 15)).foregroundStyle(Color.accentColor)
                    } else {
                        Label("试听一段英文会议", systemImage: "waveform").font(.headline)
                        Text("内置示例会先显示原文，再显示译文。无需开启麦克风。").foregroundStyle(.secondary)
                    }
                }
                .padding(17).frame(maxWidth: .infinity, minHeight: 100, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                ProgressView(value: playback.progress).accessibilityLabel("示例播放进度")
                HStack(spacing: 9) {
                    Button {
                        guard model.canStart else { return }
                        playback.toggle()
                    } label: {
                        Label(playback.playing ? "暂停示例" : "试听双语字幕", systemImage: playback.playing ? "pause.fill" : "play.fill")
                    }
                    ForEach(OnboardingPlayback.lines.indices, id: \.self) { index in
                        Button(recordingTime(OnboardingPlayback.lines[index].from)) {
                            playback.play(line: index)
                        }
                        .font(.caption.monospacedDigit())
                        .accessibilityLabel("试听第 \(index + 1) 句")
                        .accessibilityAddTraits(playback.line == index ? .isSelected : [])
                    }
                }.disabled(!model.canStart)
            }.padding(17).background { SettingsSampleBackground() }
            if let error = playback.error { Text(error).font(.caption).foregroundStyle(.orange) }
            Text("从一段会议录音生成转写和纪要，点击时间就能回听原话。")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var permissions: some View {
        Group {
            MeetingSetupPermissions()
            SettingsGroup("录音文件") {
                SettingsRow("保存位置", detail: model.outputDirectory, symbol: "folder") {
                    Button("更改…") { model.chooseDirectory() }.disabled(model.active || model.operation != nil)
                }
            }
        }
    }

    private var features: some View {
        let primary = preferences.value.models.first ?? .qwen
        let live = MeetingSetup.recognition(captions.recognitionProvider, inventory: inventory, senseVoice: senseVoice)
        let post = MeetingSetup.post(primary, inventory: inventory)
        let translation = captions.provider == .local ? MeetingSetupStatus.ready : MeetingSetup.doubao(inventory: inventory)
        let recognitionDetail = captions.recognitionProvider == .senseVoice ? "在本机识别语音" : "音频将发送给豆包"
        let translator = captions.provider.name
        return Group {
            Text("只录音可以直接开始。字幕、转写和纪要可随时在设置中开启。")
                .font(.callout).foregroundStyle(.secondary)
            SettingsGroup("录音与整理") {
                SettingsRow("实时字幕", detail: "\(recognitionDetail) · \(live.label)", symbol: "captions.bubble") {
                    Picker("语音识别", selection: Binding(get: { captions.recognitionProvider }, set: { captions.setRecognitionProvider($0) })) {
                        ForEach(LiveRecognitionProvider.allCases) { Text($0.name).tag($0) }
                    }.labelsHidden().frame(width: 155)
                    Toggle("显示原文", isOn: Binding(get: { captions.enabled }, set: { enabled in
                        if enabled, let missing = live.repair { repair = missing }
                        else { captions.setEnabled(enabled) }
                    })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .disabled(!captions.enabled && !live.usable && live.repair == nil)
                    configure(live.repair ?? (captions.recognitionProvider == .senseVoice ? .senseVoice : .doubao), label: live.label)
                }
                Divider()
                SettingsRow("实时翻译", detail: "\(translator) · 需先识别语音", symbol: "globe") {
                    if !captions.translationEnabled, let missing = live.repair {
                        Button("先配置语音识别…") { repair = missing }
                    } else {
                        Toggle("显示译文", isOn: Binding(get: { captions.translationEnabled }, set: { enabled in
                            if enabled, let missing = translation.repair { repair = missing }
                            else { captions.setTranslationEnabled(enabled) }
                        })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                            .disabled(!captions.translationEnabled && (!live.usable || !translation.usable && translation.repair == nil))
                    }
                    if captions.provider == .local {
                        Button("语言包…") { repair = .translation(captions.targetLanguage) }
                    } else {
                        configure(.doubao, label: translation.label)
                    }
                }
                Divider()
                SettingsRow("录后转写", detail: preferences.value.models.map(\.name).joined(separator: "、"), symbol: "waveform") {
                    Toggle("自动转写", isOn: Binding(get: { preferences.value.automatic }, set: { preferences.set(\.automatic, to: $0) }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(!preferences.editable)
                    configure(post.repair ?? (primary.local ? .post(primary) : .doubao), label: post.label)
                }
                Divider()
                SettingsRow("会议纪要", detail: minutesDetail, symbol: "sparkles") {
                    if let textSettings {
                        Toggle("自动生成", isOn: Binding(get: { textSettings.automatic }, set: { setAutomaticMinutes($0) }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    configure(.minutes(textSettings?.provider ?? .local), label: minutesStatus.label)
                }
            }
            if preferences.value.models.contains(.doubao) {
                Text("使用豆包转写时会上传录音，按账户用量计费。").font(.caption).foregroundStyle(.secondary)
            }
            if let message = error ?? preferences.error {
                Text(message).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
        }
    }

    private var minutesDetail: String {
        guard let settings = textSettings else { return minutesStatus.label }
        if settings.automatic && !minutesStatus.usable {
            return "\(settings.provider.name)未就绪，录后不会自动生成纪要。"
        }
        return "\(settings.provider.name) · \(minutesStatus.label)"
    }

    private func configure(_ action: MeetingSetupRepair, label: String) -> some View {
        Button("配置…") { repair = action }.help(label)
    }

    private func refreshSetup() {
        senseVoice = MeetingSetup.senseVoice()
        do {
            let settings = try TextModelConfiguration().load()
            textSettings = settings
            minutesStatus = MeetingSetup.minutes(settings)
            error = nil
        } catch {
            textSettings = nil
            minutesStatus = .unavailable("无法读取配置")
            self.error = error.localizedDescription
        }
    }

    private func setAutomaticMinutes(_ enabled: Bool) {
        do {
            let configuration = TextModelConfiguration()
            var latest = try configuration.load()
            latest.automatic = enabled
            try configuration.save(latest)
            refreshSetup()
        } catch { self.error = error.localizedDescription }
    }
}
