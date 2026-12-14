import AppKit
import MeetingTapeTranscription
import SwiftUI

struct LiveCaptionArchiveView: View {
    private enum ReadingMode: String, CaseIterable, Identifiable {
        case bilingual = "双语"
        case original = "原文"
        case translation = "译文"

        var id: Self { self }
    }

    var captions: LiveCaptionModel
    @Bindable var detail: DetailSessionEntry
    let item: RecordingItem
    let archive: LiveCaptionArchive
    let recordingActive: Bool
    let playbackDisabled: Bool
    let onPlaySegment: (Double) -> Void
    var citation: TranscriptCitation? = nil

    @State private var busy = false
    @State private var error: String?
    @State private var showingStatistics = false
    @State private var dismissedCitation: TranscriptCitation?
    @State private var readingMode = ReadingMode.bilingual
    @State private var sourceFilter: TranscriptSource?

    var body: some View {
        let quote = activeCitation
        let selectedID = quote.flatMap { availableVersion($0.versionID) }
            ?? availableVersion(detail.liveArchiveVersionID) ?? "live"
        let translationID = selectedID == "live" ? nil : String(selectedID.dropFirst(5))
        let segments = translationID.flatMap { id in archive.translationVersions.first { $0.id == id }?.segments } ?? archive.segments
        let anchor = quote.flatMap { locate($0, in: segments, versionID: selectedID) }
        let location = quote.flatMap { quote in anchor.map { TranscriptReaderLocation(citation: quote, anchor: $0) } }
        let bilingual = segments.contains { $0.translation != nil }
        let mode = anchor == nil && bilingual ? readingMode : .bilingual
        let source = anchor == nil && !bilingual && archive.recognitionMode == .separate ? sourceFilter : nil
        let visibleSegments = source.map { filter in segments.filter { $0.source == filter } } ?? segments
        let canComplete = canCompleteTranslations(segments, versionID: translationID)
        let rowPlaybackDisabled = playbackDisabled || !item.exists

        VStack(alignment: .leading, spacing: 14) {
            if segments.isEmpty && !archive.coverage.contains(where: { $0.state == "enabled" }) && archive.connections.isEmpty && archive.message == nil {
                Label("本场未开启实时字幕", systemImage: "captions.bubble").font(.title3.weight(.semibold))
                Text("可以在转写页阅读录后稿。").foregroundStyle(.secondary)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        versionPicker(selectedID, quote: quote)
                        Spacer(minLength: 8)
                        archiveActions(segments)
                    }
                    VStack(alignment: .leading, spacing: 9) {
                        versionPicker(selectedID, quote: quote)
                        archiveActions(segments)
                    }
                }
                if canComplete {
                    TranscriptReaderNotice(message: "字幕原文已保留，部分时段缺少译文。") {
                        if busy { ProgressView().controlSize(.small) }
                        Button("补齐译文") { completeTranslations(parentID: translationID) }
                            .disabled(busy || recordingActive)
                    }
                }
                if let error { TranscriptReaderNotice(message: error) { EmptyView() } }
                if let message = archive.message { TranscriptReaderNotice(message: message) { EmptyView() } }
                if archive.partial || !item.snapshot.interruptions.isEmpty || archive.connections.contains(where: { $0.state == "failed" }) {
                    TranscriptReaderNotice(message: "字幕覆盖不完整，已保留可用片段。") {
                        Button("查看记录") { showingStatistics = true }
                    }
                }
            }
            if let quote, anchor == nil {
                TranscriptReaderFrozenQuote(citation: quote, playbackDisabled: rowPlaybackDisabled, onPlay: onPlaySegment) {
                    dismissedCitation = quote
                }
            }
            if !segments.isEmpty {
                HStack {
                    Text("字幕归档 · \(visibleSegments.count) 段").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if anchor != nil, let quote { Button("结束引文定位") { dismissedCitation = quote } }
                    if bilingual {
                        Picker("字幕语言", selection: Binding(get: { mode }, set: {
                            readingMode = $0
                        })) {
                            ForEach(ReadingMode.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                        .disabled(anchor != nil)
                    } else if archive.recognitionMode == .separate {
                        Picker("音源", selection: Binding(get: { source }, set: {
                            sourceFilter = $0
                        })) {
                            Text("全部").tag(nil as TranscriptSource?)
                            Text(TranscriptSource.system.name).tag(TranscriptSource.system as TranscriptSource?)
                            Text(TranscriptSource.microphone.name).tag(TranscriptSource.microphone as TranscriptSource?)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                        .disabled(anchor != nil)
                    }
                }
                if visibleSegments.isEmpty { Text("此音源暂无分段").foregroundStyle(.secondary) }
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(visibleSegments) { segment in
                        LiveCaptionSegmentRow(
                            segment: segment, showSource: archive.recognitionMode == .separate,
                            mode: mode, highlighted: anchor == .caption(segment.id),
                            playbackDisabled: rowPlaybackDisabled, onPlay: onPlaySegment
                        ).equatable()
                    }
                }
            } else if !archive.connections.isEmpty || archive.message != nil {
                Text("暂无字幕正文").foregroundStyle(.secondary)
            }
        }
        .modifier(TranscriptReaderScrollRequest(location: location))
        .onChange(of: citation) { _, _ in dismissedCitation = nil }
        .sheet(isPresented: $showingStatistics) {
            VStack(alignment: .leading, spacing: 14) {
                Text("字幕运行明细").font(.title2.weight(.semibold))
                Text(item.title).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(item.snapshot.interruptions.enumerated()), id: \.offset) { _, interval in
                            let source = interval.source == .system ? "系统音频" : interval.source == .microphone ? "麦克风" : "音源"
                            Text("\(recordingTime(interval.startSeconds))–\(recordingTime(interval.endSeconds)) · \(source)中断")
                                .foregroundStyle(.secondary)
                        }
                        CaptionStatisticsView(archive: archive, versionID: translationID, expanded: true, playbackDisabled: rowPlaybackDisabled) { time in
                            showingStatistics = false
                            onPlaySegment(time)
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button("完成") { showingStatistics = false }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(22)
            .frame(width: 560, height: 440)
        }
    }

    private var activeCitation: TranscriptCitation? {
        guard let citation, citation != dismissedCitation, citation.belongs(to: item.snapshot.sessionID),
              citation.versionID == "live" || citation.versionID.hasPrefix("live:") else { return nil }
        return citation
    }

    private func availableVersion(_ id: String) -> String? {
        if id == "live" { return "live" }
        let versionID = id.hasPrefix("live:") ? String(id.dropFirst(5)) : id
        return archive.translationVersions.contains { $0.id == versionID } ? "live:" + versionID : nil
    }

    private func locate(_ quote: TranscriptCitation, in segments: [LiveCaptionSegment], versionID: String) -> TranscriptReaderAnchor? {
        guard versionID == quote.versionID, let segment = segments.first(where: {
            $0.id == quote.segmentID && $0.source == quote.source && $0.start == quote.start && $0.end == quote.end
        }) else { return nil }
        if quote.revision == String(segment.revision), segment.text == quote.text {
            return .caption(segment.id)
        }
        if let translation = segment.translation, [.translated, .sameLanguage].contains(translation.state),
           quote.revision == "\(segment.revision):\(translation.targetLanguage)", segment.targetText == quote.text {
            return .caption(segment.id)
        }
        return nil
    }

    private func canCompleteTranslations(_ segments: [LiveCaptionSegment], versionID: String?) -> Bool {
        guard !archive.translationJobs.isEmpty else { return false }
        var lineage: Set<String?> = [nil]
        var ancestor = versionID
        while let id = ancestor, lineage.insert(id).inserted {
            ancestor = archive.translationVersions.first { $0.id == id }?.parentID
        }
        let pending = Dictionary(segments.compactMap { segment -> (String, Int)? in
            guard let state = segment.translation?.state, [.pending, .failed, .interrupted].contains(state) else { return nil }
            return (segment.id, segment.revision)
        }, uniquingKeysWith: { first, _ in first })
        return archive.translationJobs.contains {
            lineage.contains($0.versionID) && !$0.input.isEmpty && pending[$0.segmentID] == $0.revision
        }
    }

    private func completeTranslations(parentID: String?) {
        let startingSelection = detail.liveArchiveVersionID
        let startingCitation = activeCitation
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let versionID = try await captions.completeTranslations(item.snapshot.sessionID, parentID: parentID)
                guard detail.liveArchiveVersionID == startingSelection, activeCitation == startingCitation else { return }
                if let startingCitation { dismissedCitation = startingCitation }
                detail.liveArchiveVersionID = versionID
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    @ViewBuilder private func versionPicker(_ selectedID: String, quote: TranscriptCitation?) -> some View {
        if !archive.translationVersions.isEmpty {
            Picker("字幕版本", selection: Binding(get: { selectedID }, set: { value in
                if let quote { dismissedCitation = quote }
                detail.liveArchiveVersionID = value == "live" ? value : String(value.dropFirst(5))
            })) {
                Text("实时原版").tag("live")
                ForEach(archive.translationVersions) { Text($0.title).tag("live:" + $0.id) }
            }
            .labelsHidden()
            .frame(maxWidth: 220)
            .disabled(busy)
        } else {
            Text("实时原版").font(.callout.weight(.medium))
        }
    }

    private func archiveActions(_ segments: [LiveCaptionSegment]) -> some View {
        HStack(spacing: 10) {
            Button("运行明细") { showingStatistics = true }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(segments.map(\.plainText).joined(separator: "\n"), forType: .string)
            } label: {
                Label("复制字幕", systemImage: "doc.on.doc")
            }
            .disabled(segments.isEmpty)
        }
    }

    private struct LiveCaptionSegmentRow: View, Equatable {
        let segment: LiveCaptionSegment
        let showSource: Bool
        let mode: ReadingMode
        let highlighted: Bool
        let playbackDisabled: Bool
        let onPlay: (Double) -> Void

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.segment == rhs.segment && lhs.showSource == rhs.showSource && lhs.mode == rhs.mode
                && lhs.highlighted == rhs.highlighted && lhs.playbackDisabled == rhs.playbackDisabled
        }

        var body: some View {
            VStack(spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 13) {
                    TranscriptReaderTimeButton(time: segment.start, disabled: playbackDisabled, onPlay: onPlay)
                    VStack(alignment: .leading, spacing: 5) {
                        if showSource || !segment.final || highlighted {
                            HStack(spacing: 8) {
                                if showSource { Text(segment.source.name) }
                                if !segment.final { Text("未定稿") }
                                if highlighted { Text("引用原文").foregroundStyle(Color.accentColor) }
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                        switch mode {
                        case .bilingual: CaptionTextView(segment: segment)
                        case .original:
                            Text(segment.text.isEmpty ? "未保留原文" : segment.text)
                                .foregroundStyle(segment.text.isEmpty ? .secondary : .primary)
                                .textSelection(.enabled)
                        case .translation:
                            if segment.translation == nil {
                                Text("暂无译文").foregroundStyle(.secondary)
                            } else {
                                CaptionTextView(segment: translatedSegment)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 11)
                .padding(.horizontal, 7)
                .background(highlighted ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
                Divider().opacity(0.5)
            }
        }

        private var translatedSegment: LiveCaptionSegment {
            var value = segment
            if value.translation?.state == .sameLanguage { value.translation?.text = segment.targetText }
            value.text = ""
            return value
        }
    }
}
