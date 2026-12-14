import MeetingTapeTranscription
import SwiftUI

struct LocalLiveSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    var captions: LiveCaptionModel
    var returnTitle = "完成"
    var onReturn: (() -> Void)?
    @State private var status: LocalLiveStatus?
    @State private var readiness: MeetingSetupStatus = .checking
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("SenseVoice 本地字幕", systemImage: "waveform").font(.title2.weight(.semibold))
            Text("在设备上识别中文、英语、日语、韩语和粤语，支持中英混合。首次安装约需 230 MB 模型空间。")
                .font(.callout)
            if installing {
                HStack { ProgressView().controlSize(.small); Text(phase).font(.caption) }
            } else if readiness.usable {
                SettingsStatusLabel(status: readiness)
            }
            if let message = message ?? captions.localInstallationMessage ?? status?.message {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack {
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if readiness.usable {
                    Button("重新验证", action: install).disabled(installing)
                    Button(returnTitle) { if let onReturn { onReturn() } else { dismiss() } }
                        .keyboardShortcut(.defaultAction).disabled(installing)
                } else {
                    Button(status?.state == "failed" ? "重试安装" : "安装模型", action: install)
                        .keyboardShortcut(.defaultAction).disabled(installing)
                }
            }
        }.padding(26).frame(width: 475)
            .task {
                while !Task.isCancelled {
                    refresh()
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { return }
                }
            }
    }

    private var installing: Bool { captions.installingLocal || status?.state == "installing" }
    private var phase: String {
        switch status?.phase {
        case "runtime": "正在配置运行环境…"
        case "model": "正在下载模型…"
        case "licenses": "正在准备模型许可…"
        case "verifying": "正在验证模型…"
        default: "正在准备本地字幕…"
        }
    }

    private func refresh() {
        readiness = MeetingSetup.senseVoice()
        do { status = try LocalLiveRuntime().status(); message = nil }
        catch { message = error.localizedDescription }
    }

    private func install() {
        Task { await captions.installLocal(); refresh() }
    }
}
