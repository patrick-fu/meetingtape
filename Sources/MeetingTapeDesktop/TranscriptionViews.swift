import SwiftUI
import MeetingTapeTranscription

struct TranscriptSection: View {
    @Environment(TranscriptionModel.self) private var transcription
    let item: RecordingItem
    var detail: DetailSessionEntry
    let recordingActive: Bool
    let playbackDisabled: Bool
    let onPlaySegment: (Double) -> Void

    private var selected: [TranscriptModel] {
        get { detail.selectedTranscribeModels ?? (transcription.inventory?.settings.models ?? [.qwen]) }
        nonmutating set { detail.selectedTranscribeModels = newValue }
    }
    private var reading: TranscriptModel? {
        get { detail.readingModel }
        nonmutating set { detail.readingModel = newValue }
    }
    private var expanded: Set<Int> {
        get { detail.expandedSegmentIDs }
        nonmutating set { detail.expandedSegmentIDs = newValue }
    }

    var body: some View {
        let task = transcription.task(for: item.url.path, sessionID: item.snapshot.sessionID)
        let taskSwitched = detail.lastTranscriptTaskID != task?.id
        let effectiveReading = taskSwitched ? nil : reading
        let effectiveExpanded = taskSwitched ? [] : expanded
        let activeRun = task.flatMap { Self.activeRun(in: $0, reading: effectiveReading) }
        let slot = task.map { transcription.slot(for: $0.id) }
        let results = slot?.results ?? [:]
        let activeModel = activeRun?.model ?? effectiveReading ?? task?.primaryModel ?? .qwen
        let result = results[activeModel]
        let activeSelection = selected
        let comparisonTaskKey = "\(task?.id ?? "")-\(activeModel.rawValue)-\(slot?.version ?? 0)"

        Group {
            HStack {
                Text("语音转写").font(.system(size: 17, weight: .semibold))
                Spacer()
                if let task { TranscriptExportButton(item: item, primary: task.id + ":" + (activeRun?.model ?? task.primaryModel).rawValue) }
                if let task, !task.finished { ProgressView().controlSize(.small); Text(Self.statusText(for: task.state)).font(.system(size: 11)).foregroundStyle(.secondary) }
            }
            HStack(spacing: 15) {
                ForEach(TranscriptModel.allCases) { family in
                    Toggle(family.name, isOn: Binding(get: { activeSelection.contains(family) }, set: { value in
                        var updated = activeSelection
                        if value {
                            if !updated.contains(family) { updated.append(family) }
                        } else {
                            updated.removeAll { $0 == family }
                        }
                        selected = updated
                    })).toggleStyle(.checkbox).font(.system(size: 11))
                }
                Spacer(minLength: 0)
                Button(task == nil ? "转写" : "重新转写") { transcription.start(item, models: activeSelection) }
                    .disabled(activeSelection.isEmpty || (transcription.busy || transcription.updating) || recordingActive || !item.exists || task?.finished == false)
            }
            if activeSelection.contains(.doubao) { Text("本次会上传录音至豆包，使用你的账户计费。") .font(.system(size: 11)).foregroundStyle(.secondary) }
            if let message = transcription.message { Text(message).font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled) }
            if let task {
                HStack(spacing: 10) {
                    ForEach(task.runs) { run in
                        Button {
                            reading = run.model
                            expanded = []
                        } label: {
                            HStack(spacing: 5) {
                                Text(run.model.name)
                                if run.model == task.primaryModel { Text("主稿").font(.system(size: 9)) }
                                if run.state == .failed || run.state == .partial {
                                    Image(systemName: "exclamationmark.circle")
                                        .foregroundStyle(.orange)
                                        .accessibilityLabel(run.state == .failed ? "转写失败" : "部分完成")
                                }
                            }.font(.system(size: 11)).padding(.horizontal, 10).padding(.vertical, 6)
                                .background(activeRun?.model == run.model ? Color.accentColor.opacity(0.1) : Color.primary.opacity(0.035), in: Capsule())
                        }.buttonStyle(.plain)
                    }
                }
                if let run = activeRun {
                    ForEach(run.sources.filter { $0.state == .failed || $0.state == .partial }) { source in
                        HStack(alignment: .top) {
                            Text("\(run.model.name) · \(source.source.name)：\(source.error ?? "转写未完成")").font(.system(size: 11)).foregroundStyle(.orange).textSelection(.enabled)
                            Spacer()
                            Button("重试\(source.source.name)") { transcription.retry(task, model: run.model, source: source.source) }.font(.system(size: 11)).disabled(!task.finished || (transcription.busy || transcription.updating))
                        }
                    }
                }
                if let result {
                    if !result.unavailableSources.isEmpty {
                        Text(result.unavailableSources.map(\.name).joined(separator: "、") + "正文缺失或不可读取，以下为可读取的部分结果").foregroundStyle(.orange).font(.system(size: 11))
                    } else if result.partial { Text("部分结果，转写尚未完整完成").foregroundStyle(.orange).font(.system(size: 11)) }
                    if result.segments.isEmpty {
                        Text(result.partial ? "暂无已识别文本" : "未识别到语音").foregroundStyle(.secondary).font(.system(size: 12))
                    } else {
                        let comparison = transcription.comparison(for: task.id, activeModel: result.model)
                        let showSource = task.recognitionMode == .separate
                        ForEach(result.segments) { segment in
                            let isExpanded = effectiveExpanded.contains(segment.id)
                            TranscriptSegmentRow(
                                segment: segment,
                                showSource: showSource,
                                differs: comparison.differingIDs.contains(segment.id),
                                isExpanded: isExpanded,
                                playbackDisabled: playbackDisabled,
                                expandedRuns: isExpanded ? Self.expandedRuns(for: segment, task: task, results: results, indexes: comparison.indexes) : [],
                                onToggle: toggleSegment,
                                onPlay: onPlaySegment
                            ).equatable()
                        }
                    }
                } else if task.finished { Text("正文缺失或不可读取，执行记录已保留。") .font(.system(size: 12)).foregroundStyle(.orange) }
            }
        }
        .task(id: comparisonTaskKey) {
            if detail.lastTranscriptTaskID != task?.id {
                detail.lastTranscriptTaskID = task?.id
                detail.readingModel = nil
                detail.expandedSegmentIDs = []
            }
            guard let task, results[activeModel] != nil else { return }
            await transcription.prepareComparison(for: task.id, activeModel: activeModel)
        }
        .onChange(of: task?.id) { _, newID in
            if detail.lastTranscriptTaskID != newID {
                detail.lastTranscriptTaskID = newID
                detail.readingModel = nil
                detail.expandedSegmentIDs = []
            }
        }
    }

    private func toggleSegment(_ id: Int) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }

    private static func expandedRuns(
        for segment: TranscriptSegment,
        task: TranscriptionTask,
        results: [TranscriptModel: TranscriptResult],
        indexes: [TranscriptModel: TranscriptComparison.Index]
    ) -> [TranscriptSegmentRow.ExpandedRun] {
        task.runs.compactMap { run in
            guard let other = results[run.model] else { return nil }
            let matches = indexes[run.model]?.matching(segment) ?? TranscriptComparison.matching(segment, in: other)
            let text = matches.isEmpty ? "该时间范围无对应文本" : matches.map(\.text).joined(separator: " ")
            return TranscriptSegmentRow.ExpandedRun(model: run.model, text: text)
        }
    }

    nonisolated static func activeRun(in task: TranscriptionTask, reading: TranscriptModel?) -> TranscriptRun? {
        if let reading, let match = task.runs.first(where: { $0.model == reading }) { return match }
        return task.runs.first(where: { $0.model == task.primaryModel }) ?? task.runs.first
    }

    nonisolated static func statusText(for state: String) -> String {
        switch state {
        case "waitingForRecording": "录音优先，转写等待中"
        case "queued": "排队等待转写中"
        default: "正在转写"
        }
    }
}

private struct TranscriptSegmentRow: View, Equatable {
    struct ExpandedRun: Equatable, Identifiable {
        let model: TranscriptModel
        let text: String
        var id: TranscriptModel { model }
    }

    let segment: TranscriptSegment
    let showSource: Bool
    let differs: Bool
    let isExpanded: Bool
    let playbackDisabled: Bool
    let expandedRuns: [ExpandedRun]
    let onToggle: (Int) -> Void
    let onPlay: (Double) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.segment == rhs.segment
            && lhs.showSource == rhs.showSource
            && lhs.differs == rhs.differs
            && lhs.isExpanded == rhs.isExpanded
            && lhs.playbackDisabled == rhs.playbackDisabled
            && lhs.expandedRuns == rhs.expandedRuns
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            VStack(alignment: .leading, spacing: 11) {
                Button {
                    onToggle(segment.id)
                } label: {
                    HStack(alignment: .top, spacing: 13) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(recordingTime(segment.start)).monospacedDigit()
                            if showSource { Text(segment.source.name).font(.system(size: 9)) }
                            if segment.precision == "chunk" { Text("音频块").font(.system(size: 8)) }
                        }.font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                        Text(segment.text).font(.system(size: 13)).lineSpacing(5).frame(maxWidth: .infinity, alignment: .leading)
                        if differs { Circle().fill(Color.orange.opacity(0.7)).frame(width: 5, height: 5).padding(.top, 6).accessibilityLabel("模型内容有差异") }
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down").font(.system(size: 9)).foregroundStyle(.tertiary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                if isExpanded {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(expandedRuns) { run in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(run.model.name).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                                Text(run.text).font(.system(size: 12)).textSelection(.enabled)
                            }
                        }
                        Button { onPlay(segment.start) } label: { Label("从 \(recordingTime(segment.start)) 回听", systemImage: "play.fill") }
                            .font(.system(size: 11)).disabled(playbackDisabled)
                    }.padding(13).frame(maxWidth: .infinity, alignment: .leading).background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 9))
                }
            }.padding(.vertical, 9)
            Divider().opacity(0.45)
        }
    }
}
