import MeetingTapeTranscription
import SwiftUI
@preconcurrency import Translation

@available(macOS 26.0, *)
struct LocalTranslationSetup: View {
    let target: String
    @State private var sourceOverride: String?
    @State private var configuration: TranslationSession.Configuration?
    @State private var availability: LanguageAvailability.Status?
    @State private var failed = false
    @State private var busy = false
    private var source: String { sourceOverride ?? (target == "en" ? "zh-Hans" : "en") }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent("目标语言", value: SubtitleLanguage.name(target))
            Picker("示例源语言", selection: Binding(get: { source }, set: { sourceOverride = $0 })) {
                ForEach(SubtitleLanguage.identifiers.filter { $0 != target }, id: \.self) {
                    Text(SubtitleLanguage.name($0)).tag($0)
                }
            }.disabled(busy)
            HStack {
                Text(status).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(failed ? "重试准备" : "准备语言包", action: prepare)
                    .disabled(busy || availability == nil || availability == .installed || availability == .unsupported)
            }
            Text("实时翻译会根据识别到的语种查找对应语言包。").font(.caption).foregroundStyle(.secondary)
        }
        .task(id: source) {
            failed = false
            availability = nil
            configuration = nil
            await refresh()
        }
        .translationTask(configuration) { session in
            do { try await session.prepareTranslation(); await refresh() }
            catch {
                if !Task.isCancelled { failed = true }
            }
            busy = false
        }
    }

    private var status: String {
        if failed { return "语言包未就绪，请重试。" }
        if busy { return "正在准备语言包…" }
        guard let availability else { return "正在检查语言包…" }
        switch availability {
        case .installed: return "本地语言包已就绪"
        case .supported: return "首次使用需下载语言包"
        case .unsupported: return "此语言对暂不支持本地翻译"
        @unknown default: return "无法确认语言包状态"
        }
    }

    private func prepare() {
        busy = true
        failed = false
        if configuration == nil {
            configuration = TranslationSession.Configuration(source: Locale.Language(identifier: source), target: Locale.Language(identifier: target))
        } else { configuration?.invalidate() }
    }

    private func refresh() async {
        let requestedSource = source
        let result = await LanguageAvailability().status(from: Locale.Language(identifier: requestedSource), to: Locale.Language(identifier: target))
        if !Task.isCancelled, source == requestedSource { availability = result }
    }
}
