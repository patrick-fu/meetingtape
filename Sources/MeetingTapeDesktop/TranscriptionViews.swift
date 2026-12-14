import SwiftUI
import MeetingTapeTranscription

struct TranscriptSection: View {
    @Environment(TranscriptionModel.self) private var transcription
    @AppStorage(SettingsTextSize.bodyKey) private var textSize = SettingsTextSize.standard
    let item: RecordingItem
    var detail: DetailSessionEntry
    let recordingActive: Bool
    let playbackDisabled: Bool
    let onPlaySegment: (Double) -> Void
    var citation: TranscriptCitation? = nil
    var onSetup: () -> Void = {}
    var onRepair: (MeetingSetupRepair) -> Void = { _ in }

    @State private var sourceFilter: TranscriptSource?
    @State private var comparing = false
    @State private var choosingModels = false
    @State private var dismissedCitation: TranscriptCitation?
    @State private var submittedOperation = false
    @State private var localMessage: String?

    private var selected: [TranscriptModel] {
        get { detail.selectedTranscribeModels ?? (transcription.inventory?.settings.models ?? [.qwen]) }
        nonmutating set { detail.selectedTranscribeModels = newValue }
    }

    private var currentTask: TranscriptionTask? {
        let task = transcription.task(for: item)
        if let task, belongsToRecording(task) { return task }
        return transcription.tasks.first(where: belongsToRecording)
    }

    private var activeCitation: TranscriptCitation? {
        guard let citation, citation != dismissedCitation, citation.belongs(to: item.snapshot.sessionID),
              !citation.versionID.hasPrefix("live") else { return nil }
        return citation
    }

    var body: some View {
        let latest = currentTask
        let quote = activeCitation
        let citedRun = quote.flatMap { citationRun(for: $0) }
        let task = citedRun?.task ?? latest
        let activeRun = task.flatMap {
            Self.activeRun(in: $0, reading: citedRun?.model ?? (detail.lastTranscriptTaskID == $0.id ? detail.readingModel : nil))
        }
        let slot = task.map { transcription.slot(for: $0.id) }
        let result = activeRun.flatMap { slot?.results[$0.model] }
        let versionID = task.flatMap { task in activeRun.map { task.id + ":" + $0.model.rawValue } }
        let anchor = quote.flatMap { locate($0, result: result, versionID: versionID) }
        let location = quote.flatMap { quote in anchor.map { TranscriptReaderLocation(citation: quote, anchor: $0) } }

        VStack(alignment: .leading, spacing: 14) {
            if let task {
                runControls(task, selectedRun: activeRun, historical: task.id != latest?.id)
                if !task.finished { Label(Self.statusText(for: task.state), systemImage: "hourglass").foregroundStyle(.secondary) }
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    Label("还没有录后转写", systemImage: "waveform").font(.title3.weight(.semibold))
                    Text("完成转写后，可以核对原文并生成纪要。").foregroundStyle(.secondary)
                    HStack {
                        transcribeButton(title: "选择转写模型")
                        if transcription.inventory != nil && !selected.allSatisfy(modelReady) {
                            Button("配置转写模型…") { resolve(selected) }
                        }
                    }
                }.padding(.vertical, 12)
            }
            if let message = submittedOperation ? transcription.message : localMessage {
                TranscriptReaderNotice(message: message) { EmptyView() }
            }
            if let quote, anchor == nil {
                TranscriptReaderFrozenQuote(citation: quote, playbackDisabled: playbackDisabled || !item.exists, onPlay: onPlaySegment) {
                    dismissedCitation = quote
                }
            }
            if let task, let run = activeRun {
                retryControls(task, run: run)
                if let result, let slot {
                    if !result.unavailableSources.isEmpty {
                        TranscriptReaderNotice(message: result.unavailableSources.map(\.name).joined(separator: "、") + "正文缺失或不可读取，以下为可读取的部分结果。") { EmptyView() }
                    }
                    if result.segments.isEmpty {
                        Text(result.partial ? "暂无已识别文本" : "未识别到语音").foregroundStyle(.secondary)
                    } else {
                        rows(task: task, slot: slot, result: result, anchor: anchor)
                    }
                } else if run.state == .succeeded {
                    TranscriptReaderNotice(message: "正文缺失或不可读取，执行记录已保留。") { EmptyView() }
                }
            }
        }
        .modifier(TranscriptReaderScrollRequest(location: location))
        .onChange(of: citation) { _, _ in dismissedCitation = nil }
        .onChange(of: transcription.busy) { _, busy in
            guard submittedOperation, !busy else { return }
            localMessage = transcription.message
            submittedOperation = false
        }
    }

    private func belongsToRecording(_ task: TranscriptionTask) -> Bool {
        item.owns(task)
    }

    private func citationRun(for quote: TranscriptCitation) -> (task: TranscriptionTask, model: TranscriptModel)? {
        let components = quote.versionID.split(separator: ":", maxSplits: 1)
        guard components.count == 2, let model = TranscriptModel(rawValue: String(components[1])),
              let task = transcription.tasks.first(where: { $0.id == components[0] && belongsToRecording($0) }),
              task.runs.contains(where: { $0.model == model }) else { return nil }
        return (task, model)
    }

    private func locate(_ quote: TranscriptCitation, result: TranscriptResult?, versionID: String?) -> TranscriptReaderAnchor? {
        guard quote.versionID == versionID, let result, quote.revision == result.revision,
              let id = Int(quote.segmentID),
              result.segments.contains(where: {
                  $0.id == id && $0.source == quote.source && $0.start == quote.start && $0.end == quote.end && $0.text == quote.text
              }) else { return nil }
        return .transcript(id)
    }

    private func runControls(_ task: TranscriptionTask, selectedRun: TranscriptRun?, historical: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                runPicker(task, selectedRun: selectedRun, historical: historical)
                Spacer(minLength: 8)
                transcribeButton(title: "重新转写")
            }
            VStack(alignment: .leading, spacing: 10) {
                runPicker(task, selectedRun: selectedRun, historical: historical)
                transcribeButton(title: "重新转写")
            }
        }
    }

    private func runPicker(_ task: TranscriptionTask, selectedRun: TranscriptRun?, historical: Bool) -> some View {
        HStack(spacing: 10) {
            if task.runs.count > 1 && !historical {
                Picker("转写模型", selection: Binding(get: { selectedRun?.model ?? task.primaryModel }, set: { model in
                    if let activeCitation { dismissedCitation = activeCitation }
                    selectRun(model, task: task)
                })) {
                    ForEach(task.runs) { run in Text(runTitle(run, in: task)).tag(run.model) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            } else if let selectedRun {
                Text(runTitle(selectedRun, in: task)).font(.callout.weight(.medium))
            }
            if task.runs.count > 1 {
                Button(comparing ? "收起对照" : "对照差异") { comparing.toggle() }
            }
            if historical, let activeCitation {
                Button("返回最新转写") { dismissedCitation = activeCitation }
            }
        }
    }

    private func selectRun(_ model: TranscriptModel, task: TranscriptionTask) {
        detail.lastTranscriptTaskID = task.id
        detail.readingModel = model
        detail.expandedSegmentIDs = []
    }

    private func runTitle(_ run: TranscriptRun, in task: TranscriptionTask) -> String {
        let primary = run.model == task.primaryModel ? " · 主稿" : ""
        let failure = run.state == .failed ? " · 失败" : run.state == .partial ? " · 部分完成" : ""
        return run.model.name + primary + failure
    }

    private func modelReady(_ model: TranscriptModel) -> Bool {
        MeetingSetup.post(model, inventory: transcription.inventory).usable
    }

    private func resolve(_ families: [TranscriptModel]) {
        let statuses = families.map { MeetingSetup.post($0, inventory: transcription.inventory) }
        if let issue = statuses.compactMap(\.repair).first { onRepair(issue) } else { onSetup() }
    }

    private func transcribeButton(title: String) -> some View {
        Button(title) { choosingModels = true }
            .popover(isPresented: $choosingModels, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("选择转写模型").font(.headline)
                    ForEach(TranscriptModel.allCases) { model in
                        Toggle(isOn: Binding(get: { selected.contains(model) }, set: { enabled in
                            if enabled {
                                if !selected.contains(model) { selected.append(model) }
                            } else {
                                selected.removeAll { $0 == model }
                            }
                        })) {
                            Text(model.name + (modelReady(model) || transcription.inventory == nil ? "" : " · 未就绪"))
                        }
                        .toggleStyle(.checkbox)
                    }
                    if selected.contains(.doubao) {
                        Text("本次会上传录音至豆包，使用你的账户计费。").font(.caption).foregroundStyle(.secondary)
                    }
                    if transcription.inventory == nil {
                        Text("正在读取转写模型配置。").font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("转写设置") {
                            choosingModels = false
                            resolve(selected)
                        }
                        Spacer()
                        Button("开始转写") {
                            choosingModels = false
                            if let activeCitation { dismissedCitation = activeCitation }
                            submittedOperation = true
                            transcription.start(item, models: selected)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(selected.isEmpty || !selected.allSatisfy(modelReady) || currentTask?.finished == false || !canTranscribe)
                    }
                }
                .frame(width: 280)
                .padding(16)
            }
            .disabled(!canTranscribe || currentTask?.finished == false)
    }

    private var canTranscribe: Bool {
        !transcription.busy && !transcription.updating && !recordingActive && item.exists
    }

    @ViewBuilder private func retryControls(_ task: TranscriptionTask, run: TranscriptRun) -> some View {
        ForEach(run.sources.filter { $0.state == .failed || $0.state == .partial }) { source in
            TranscriptReaderNotice(message: "\(source.source.name)转写未完成\(source.error.map { " · " + $0 } ?? "")") {
                if transcription.inventory != nil && !modelReady(run.model) {
                    Button("配置转写模型…") { resolve([run.model]) }
                } else {
                    Button("重试\(source.source.name)") {
                        submittedOperation = true
                        transcription.retry(task, model: run.model, source: source.source)
                    }
                        .disabled(!task.finished || transcription.busy || transcription.updating || !item.exists || currentTask?.finished == false || !modelReady(run.model))
                }
            }
        }
    }

    private func rows(task: TranscriptionTask, slot: TaskTranscriptSlot, result: TranscriptResult, anchor: TranscriptReaderAnchor?) -> some View {
        let showSource = task.recognitionMode == .separate
        let filter = showSource && anchor == nil ? sourceFilter : nil
        let segments = filter.map { source in result.segments.filter { $0.source == source } } ?? result.segments
        let comparison = comparing ? transcription.comparison(for: task.id, activeModel: result.model) : nil
        let rowPlaybackDisabled = playbackDisabled || !item.exists

        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("录后转写 · \(segments.count) 段").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if anchor != nil, let activeCitation {
                    Button("结束引文定位") { dismissedCitation = activeCitation }
                }
                if showSource {
                    Picker("音源", selection: Binding(get: { filter }, set: { value in
                        sourceFilter = value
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
            if segments.isEmpty { Text("此音源暂无分段").foregroundStyle(.secondary) }
            if let comparison {
                if slot.results.count < 2 {
                    Text("另一模型暂无可对照的正文").font(.caption).foregroundStyle(.secondary)
                } else if comparison.indexes.isEmpty {
                    ProgressView("正在对齐模型分段…").controlSize(.small)
                } else if comparison.differingIDs.isEmpty {
                    Text("对照范围内未发现文本差异").font(.caption).foregroundStyle(.secondary)
                }
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                if comparison == nil {
                    ForEach(segments) { segment in
                        SegmentLine(segment: segment, fontSize: 14 + textSize.increase, showSource: showSource,
                                    highlighted: anchor == .transcript(segment.id), playbackDisabled: rowPlaybackDisabled, onPlay: onPlaySegment)
                    }
                } else {
                    ForEach(segments) { segment in
                        let expandedRuns: [TranscriptSegmentRow.ExpandedRun] =
                            comparison?.differingIDs.contains(segment.id) == true
                            ? Self.expandedRuns(for: segment, task: task, results: slot.results, indexes: comparison?.indexes ?? [:], reading: result.model)
                            : []
                        TranscriptSegmentRow(segment: segment, fontSize: 14 + textSize.increase, showSource: showSource, highlighted: anchor == .transcript(segment.id),
                                             playbackDisabled: rowPlaybackDisabled, expandedRuns: expandedRuns, onPlay: onPlaySegment)
                            .equatable()
                    }
                }
            }
        }
    }

    private static func expandedRuns(
        for segment: TranscriptSegment,
        task: TranscriptionTask,
        results: [TranscriptModel: TranscriptResult],
        indexes: [TranscriptModel: TranscriptComparison.Index],
        reading: TranscriptModel
    ) -> [TranscriptSegmentRow.ExpandedRun] {
        task.runs.compactMap { run in
            guard run.model != reading, let other = results[run.model] else { return nil }
            let matches = indexes[run.model]?.matching(segment) ?? TranscriptComparison.matching(segment, in: other)
            let text = matches.isEmpty ? "该时间范围无对应文本" : matches.map(\.text).joined(separator: " ")
            guard TranscriptComparison.differs(text, from: segment.text) || matches.isEmpty else { return nil }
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
    let fontSize: CGFloat
    let showSource: Bool
    let highlighted: Bool
    let playbackDisabled: Bool
    let expandedRuns: [ExpandedRun]
    let onPlay: (Double) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.segment == rhs.segment && lhs.fontSize == rhs.fontSize && lhs.showSource == rhs.showSource && lhs.highlighted == rhs.highlighted
            && lhs.playbackDisabled == rhs.playbackDisabled && lhs.expandedRuns == rhs.expandedRuns
    }

    var body: some View {
        VStack(spacing: 0) {
            SegmentLine(segment: segment, fontSize: fontSize, showSource: showSource, highlighted: highlighted,
                        playbackDisabled: playbackDisabled, onPlay: onPlay)
            if !expandedRuns.isEmpty {
                ForEach(expandedRuns) { run in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(run.model.name).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        Text(run.text).font(.callout).textSelection(.enabled)
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                    .padding(.leading, 70).padding(.bottom, 10)
                }
            }
            Divider().opacity(0.5)
        }
    }
}

private struct SegmentLine: NSViewRepresentable {
    let segment: TranscriptSegment
    let fontSize: CGFloat
    let showSource: Bool
    let highlighted: Bool
    let playbackDisabled: Bool
    let onPlay: (Double) -> Void

    func makeNSView(context: Context) -> Line { Line() }

    func updateNSView(_ row: Line, context: Context) {
        let time = recordingTime(segment.start)
        row.button.title = " " + time
        row.button.isEnabled = !playbackDisabled
        row.button.setAccessibilityLabel("从 " + time + " 回听")
        row.play = { onPlay(segment.start) }
        row.source.stringValue = [showSource ? segment.source.name : nil, segment.precision == "chunk" ? "音频块" : nil,
                                  highlighted ? "引用原文" : nil].compactMap { $0 }.joined(separator: "   ")
        row.source.textColor = highlighted ? .systemIndigo : .secondaryLabelColor
        row.bodyText.font = .systemFont(ofSize: fontSize)
        row.bodyText.stringValue = segment.text
        row.highlighted = highlighted
        row.needsLayout = true
        row.needsDisplay = true
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: Line, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: view.measuredHeight(width))
    }

    final class Line: NSView {
        let button = NSButton(title: "", target: nil, action: nil)
        let source = NSTextField(labelWithString: "")
        let bodyText = NSTextField(wrappingLabelWithString: "")
        var play: (() -> Void)?
        var highlighted = false
        override var isFlipped: Bool { true }
        override init(frame: NSRect) {
            super.init(frame: frame)
            button.isBordered = false
            button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            button.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .medium))
            button.imagePosition = .imageLeading
            button.contentTintColor = .systemIndigo
            button.target = self
            button.action = #selector(playLine)
            source.font = .systemFont(ofSize: 11)
            bodyText.isSelectable = true
            bodyText.maximumNumberOfLines = 0
            addSubview(button)
            addSubview(source)
            addSubview(bodyText)
        }
        required init?(coder: NSCoder) { nil }
        @objc private func playLine() { play?() }
        private var left: CGFloat { button.title.count > 6 ? 90 : 71 }
        private var top: CGFloat { source.stringValue.isEmpty ? 12 : 31 }
        func measuredHeight(_ width: CGFloat) -> CGFloat {
            let box = NSRect(x: 0, y: 0, width: max(1, width - left - 9), height: 100000)
            return ceil(bodyText.cell?.cellSize(forBounds: box).height ?? 20) + top + 13
        }
        override func layout() {
            super.layout()
            let width = max(1, bounds.width - left - 9)
            button.frame = NSRect(x: 3, y: 7, width: left - 10, height: 23)
            source.frame = NSRect(x: left, y: 10, width: width, height: 16)
            bodyText.frame = NSRect(x: left, y: top, width: width, height: max(1, bounds.height - top - 8))
        }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.separatorColor.withAlphaComponent(0.13).setFill()
            NSRect(x: 0, y: bounds.maxY - 0.5, width: bounds.width, height: 0.5).fill()
            if highlighted {
                NSColor.systemIndigo.withAlphaComponent(0.12).setFill()
                NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
            }
        }
    }
}
