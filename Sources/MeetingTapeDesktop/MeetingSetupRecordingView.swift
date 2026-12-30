import MeetingTapeTranscription
import SwiftUI

struct MeetingSetupRecordingView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var attempt = false
    @State private var repair: MeetingSetupRepair?
    @State private var senseVoice: MeetingSetupStatus = .checking

    private var captions: LiveCaptionModel { model.liveCaptions }
    private var inventory: TranscriptionInventory? { model.transcription.inventory }
    private var recognition: MeetingSetupStatus {
        MeetingSetup.recognition(captions.recognitionProvider, inventory: inventory, senseVoice: senseVoice)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            Label("录音前检查", systemImage: "record.circle").font(.system(size: 20, weight: .semibold))
            MeetingSetupPermissions()
            SettingsGroup("字幕与翻译") {
                SettingsRow("语音识别", detail: captions.anyEnabled ? captions.recognitionProvider.name : "已关闭", symbol: "captions.bubble") {
                    if captions.anyEnabled { status(recognition) }
                }
                Divider()
                SettingsRow("字幕翻译", detail: captions.translationEnabled ? "\(captions.provider.name) · \(SubtitleLanguage.name(captions.targetLanguage))" : "已关闭", symbol: "globe") {
                    if captions.translationEnabled {
                        if captions.provider == .local {
                            Button("检查语言包…") { repair = .translation(captions.targetLanguage) }
                        } else { status(MeetingSetup.doubao(inventory: inventory)) }
                    }
                }
            }
            if attempt, let error = model.errorMessage {
                Text(error).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
            }
            HStack {
                if attempt, let operation = model.operation {
                    ProgressView().controlSize(.small)
                    Text(operation).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("返回") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(attempt && model.errorMessage != nil ? "重试录音" : "开始录音") {
                    attempt = true
                    model.start()
                }.buttonStyle(.borderedProminent).tint(MeetingStyle.record).disabled(!model.canStart).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 540).tint(MeetingStyle.accent)
        .onAppear { senseVoice = MeetingSetup.senseVoice() }
        .onChange(of: model.active) { _, active in if attempt && active { dismiss() } }
        .sheet(item: $repair, onDismiss: { senseVoice = MeetingSetup.senseVoice() }) {
            MeetingSetupSheet(model: model, repair: $0, returnTitle: "返回录音检查")
        }
    }

    @ViewBuilder private func status(_ status: MeetingSetupStatus) -> some View {
        if let missing = status.repair { Button("配置…") { repair = missing } }
        else { SettingsStatusLabel(status: status) }
    }
}
