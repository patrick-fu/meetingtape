import MeetingTapeTranscription
import SwiftUI

private struct TranscriptReaderScrollProxyKey: EnvironmentKey {
    static var defaultValue: ScrollViewProxy? { nil }
}

extension EnvironmentValues {
    var transcriptReaderScrollProxy: ScrollViewProxy? {
        get { self[TranscriptReaderScrollProxyKey.self] }
        set { self[TranscriptReaderScrollProxyKey.self] = newValue }
    }
}

extension View {
    func transcriptReaderScrollProxy(_ proxy: ScrollViewProxy) -> some View {
        environment(\.transcriptReaderScrollProxy, proxy)
    }
}

enum TranscriptReaderAnchor: Equatable {
    case transcript(Int)
    case caption(String)
}

struct TranscriptReaderLocation: Equatable {
    let citation: TranscriptCitation
    let anchor: TranscriptReaderAnchor
}

struct TranscriptReaderScrollRequest: ViewModifier {
    @Environment(\.transcriptReaderScrollProxy) private var proxy
    let location: TranscriptReaderLocation?

    func body(content: Content) -> some View {
        content.task(id: location) {
            guard let location, let proxy else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            switch location.anchor {
            case .transcript(let id): proxy.scrollTo(id, anchor: .center)
            case .caption(let id): proxy.scrollTo(id, anchor: .center)
            }
        }
    }
}

struct TranscriptReaderTimeButton: View {
    let time: Double
    let disabled: Bool
    let onPlay: (Double) -> Void

    var body: some View {
        Button { onPlay(time) } label: {
            Label(recordingTime(time), systemImage: "play.fill")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .frame(minWidth: 66, minHeight: 24, alignment: .leading)
                .fixedSize()
        }
        .buttonStyle(.plain).foregroundStyle(MeetingStyle.accent)
        .disabled(disabled)
        .accessibilityLabel("从 \(recordingTime(time)) 回听")
    }
}

struct TranscriptReaderNotice<Actions: View>: View {
    let message: String
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Label(message, systemImage: "exclamationmark.circle")
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            actions
        }
        .padding(12)
        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct TranscriptReaderFrozenQuote: View {
    let citation: TranscriptCitation
    let playbackDisabled: Bool
    let onPlay: (Double) -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TranscriptReaderNotice(message: "当前稿本无法精确定位，以下是纪要保存的原话。") {
                Button("关闭", action: onDismiss)
            }
            HStack(alignment: .top, spacing: 12) {
                TranscriptReaderTimeButton(time: citation.start, disabled: playbackDisabled, onPlay: onPlay)
                VStack(alignment: .leading, spacing: 4) {
                    Text(citation.model + " · " + citation.source.name).font(.caption).foregroundStyle(.secondary)
                    Text(citation.text).textSelection(.enabled)
                }
            }
            .padding(.horizontal, 12)
        }
    }
}

extension TranscriptCitation {
    func belongs(to sessionID: String) -> Bool {
        guard let recordedSession = self.sessionID else { return true }
        guard let current = UUID(uuidString: sessionID) else { return false }
        return UUID(uuidString: recordedSession) == current
    }
}
