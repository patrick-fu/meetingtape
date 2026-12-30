import MeetingTapeTranscription
import SwiftUI

struct CaptionTextView: View {
    @AppStorage(SettingsTextSize.captionsKey) private var size = SettingsTextSize.standard
    let segment: LiveCaptionSegment
    var showsOriginal = true
    var showsTranslation = true
    var displaySessionID: String? = nil
    var onDisplay: (@MainActor (Bool, Date, Double) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            let fallback = showsTranslation && (segment.translation?.state == .failed || segment.translation?.state == .interrupted)
            let originalVisible = (showsOriginal || fallback) && !segment.text.isEmpty
            if originalVisible {
                Text(segment.text).font(.system(size: 14 + size.increase)).foregroundStyle(segment.final ? .primary : .secondary).textSelection(.enabled)
                    .background(alignment: .topLeading) { acknowledgement(translation: false) }
            }
            if showsTranslation, let translation = segment.translation {
                switch translation.state {
                case .translated:
                    Text(SubtitleLanguage.name(translation.targetLanguage)).font(.system(size: 10)).foregroundStyle(.secondary)
                    Text(translation.text ?? "").font(.system(size: 13 + size.increase)).foregroundStyle(MeetingStyle.accent).textSelection(.enabled)
                        .background(alignment: .topLeading) { acknowledgement(translation: true) }
                case .sameLanguage:
                    if !originalVisible { Text(segment.targetText ?? "").font(.system(size: 14 + size.increase)).textSelection(.enabled) }
                    Text("无需翻译").font(.system(size: 10)).foregroundStyle(.secondary)
                        .background(alignment: .topLeading) { acknowledgement(translation: true) }
                case .pending:
                    if let text = translation.text { Text(text).font(.system(size: 13 + size.increase)).foregroundStyle(MeetingStyle.accent.opacity(0.7)).textSelection(.enabled) }
                    Text(translation.text == nil ? "正在翻译…" : "更新中…").font(.system(size: 11)).foregroundStyle(.tertiary)
                case .failed, .interrupted:
                    if let text = translation.text { Text(text).font(.system(size: 13 + size.increase)).foregroundStyle(.secondary).textSelection(.enabled) }
                    Text(translation.state == .failed ? "翻译暂不可用" : "译文未完成").font(.system(size: 11)).foregroundStyle(.orange)
                }
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func acknowledgement(translation: Bool) -> some View {
        if let onDisplay {
            let token = "\(displaySessionID ?? ""):\(segment.id):\(segment.revision):\(translation):\(translation ? segment.translation?.state.rawValue ?? "" : "")"
            CaptionDisplayAcknowledgement(token: token) { date, uptime in
                onDisplay(translation, date, uptime)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityHidden(true)
        }
    }
}

struct CompactCaptionLine: View {
    let text: String
    let translation: Bool
    let size: SettingsTextSize
    var pending = false

    var body: some View {
        Text(text)
            .font(.system(size: 13 + size.increase)).lineLimit(2).truncationMode(.middle)
            .help(text)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(translation ? MeetingStyle.accent.opacity(pending ? 0.65 : 1) : .primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(text)
    }
}
