import SwiftUI
import MeetingTapeTranscription

struct TranscriptSection: View {
    @EnvironmentObject private var transcription: TranscriptionModel
    @ObservedObject var model: AppModel
    let item: RecordingItem
    @State private var selected: [TranscriptModel] = []
    @State private var reading: TranscriptModel?
    @State private var expanded: Set<Int> = []
    private var task: TranscriptionTask? { transcription.task(for: item.url.path) }
    private var activeRun: TranscriptRun? { task.flatMap { Self.activeRun(in: $0, reading: reading) } }
    private var results: [TranscriptModel: TranscriptResult] { task.flatMap { transcription.results[$0.id] } ?? [:] }
    private var result: TranscriptResult? { results[activeRun?.model ?? reading ?? task?.primaryModel ?? .qwen] }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("语音转写").font(.system(size: 17, weight: .semibold))
                Spacer()
                if let task { TranscriptExportButton(item: item, primary: task.id + ":" + (activeRun?.model ?? task.primaryModel).rawValue) }
                if let task, !task.finished { ProgressView().controlSize(.small); Text(Self.statusText(for: task.state)).font(.system(size: 11)).foregroundStyle(.secondary) }
            }
            HStack(spacing: 15) {
                ForEach(TranscriptModel.allCases) { family in
                    Toggle(family.name, isOn: Binding(get: { selected.contains(family) }, set: { value in
                        if value { selected.append(family) } else { selected.removeAll { $0 == family } }
                    })).toggleStyle(.checkbox).font(.system(size: 11))
                }
                Spacer(minLength: 0)
                Button(task == nil ? "转写" : "重新转写") { transcription.start(item, models: selected) }
                    .disabled(selected.isEmpty || (transcription.busy || transcription.updating) || model.active || !item.exists || task?.finished == false)
            }
            if selected.contains(.doubao) { Text("本次会上传录音至豆包，使用你的账户计费。") .font(.system(size: 11)).foregroundStyle(.secondary) }
            if let message = transcription.message { Text(message).font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled) }
            if let task {
                HStack(spacing: 10) {
                    ForEach(task.runs) { run in
                        Button {
                            reading = run.model; expanded = []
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
                    if result.segments.isEmpty { Text(result.partial ? "暂无已识别文本" : "未识别到语音").foregroundStyle(.secondary).font(.system(size: 12)) }
                    ForEach(result.segments) { segment in
                        VStack(alignment: .leading, spacing: 11) {
                            Button {
                                if expanded.contains(segment.id) { expanded.remove(segment.id) } else { expanded.insert(segment.id) }
                            } label: {
                                HStack(alignment: .top, spacing: 13) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(recordingTime(segment.start)).monospacedDigit()
                                        if task.recognitionMode == .separate { Text(segment.source.name).font(.system(size: 9)) }
                                        if segment.precision == "chunk" { Text("音频块").font(.system(size: 8)) }
                                    }.font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                                    Text(segment.text).font(.system(size: 13)).lineSpacing(5).frame(maxWidth: .infinity, alignment: .leading)
                                    if differs(segment, from: result.model) { Circle().fill(Color.orange.opacity(0.7)).frame(width: 5, height: 5).padding(.top, 6).accessibilityLabel("模型内容有差异") }
                                    Image(systemName: expanded.contains(segment.id) ? "chevron.up" : "chevron.down").font(.system(size: 9)).foregroundStyle(.tertiary)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            if expanded.contains(segment.id) {
                                VStack(alignment: .leading, spacing: 12) {
                                    ForEach(task.runs) { run in
                                        if let other = results[run.model] {
                                            let matches = TranscriptComparison.matching(segment, in: other)
                                            VStack(alignment: .leading, spacing: 4) {
                                                Text(run.model.name).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                                                Text(matches.isEmpty ? "该时间范围无对应文本" : matches.map(\.text).joined(separator: " ")).font(.system(size: 12)).textSelection(.enabled)
                                            }
                                        }
                                    }
                                    Button { model.playSegment(segment.start) } label: { Label("从 \(recordingTime(segment.start)) 回听", systemImage: "play.fill") }
                                        .font(.system(size: 11)).disabled(model.active || model.operation != nil)
                                }.padding(13).frame(maxWidth: .infinity, alignment: .leading).background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 9))
                            }
                        }.padding(.vertical, 9)
                        Divider().opacity(0.45)
                    }
                } else if task.finished { Text("正文缺失或不可读取，执行记录已保留。") .font(.system(size: 12)).foregroundStyle(.orange) }
            }
        }
        .onAppear { selected = transcription.inventory?.settings.models ?? [.qwen] }
        .onChange(of: transcription.inventory?.settings.models) { _, models in if task == nil, let models { selected = models } }
        .onChange(of: task?.id) { _, _ in reading = nil; expanded = [] }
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

    private func differs(_ segment: TranscriptSegment, from source: TranscriptModel) -> Bool {
        results.contains { model, result in model != source && TranscriptComparison.differs(segment.text, from: TranscriptComparison.matching(segment, in: result).map(\.text).joined()) }
    }
}
