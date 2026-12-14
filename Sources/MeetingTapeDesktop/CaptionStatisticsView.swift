import Foundation
import MeetingTapeTranscription
import SwiftUI

struct CaptionStatisticsView: View {
    let archive: LiveCaptionArchive
    let versionID: String?
    let playbackDisabled: Bool
    let onPlay: ((Double) -> Void)?
    @State private var expanded = false
    @State private var attemptsExpanded = false
    @State private var statistics: CaptionRunStatistics?
    @State private var loadedKey: String?

    init(archive: LiveCaptionArchive, versionID: String? = nil, expanded: Bool = false, playbackDisabled: Bool = false, onPlay: ((Double) -> Void)? = nil) {
        self.archive = archive
        self.versionID = versionID
        self.playbackDisabled = playbackDisabled
        self.onPlay = onPlay
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        let key = "\(archive.sessionID):\(archive.updateRevision):\(versionID ?? "live")"
        DisclosureGroup("运行明细", isExpanded: $expanded) {
            if expanded {
                if let statistics, loadedKey == key {
                    details(statistics)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .font(.callout)
        .task(id: expanded ? key : nil) {
            guard expanded, loadedKey != key else { return }
            let archive = archive
            let versionID = versionID
            let result = await Task.detached { CaptionRunStatistics(archive: archive, versionID: versionID) }.value
            guard !Task.isCancelled else { return }
            statistics = result
            loadedKey = key
        }
    }

    private func details(_ statistics: CaptionRunStatistics) -> some View {
        let segments = versionID.flatMap { id in archive.translationVersions.first { $0.id == id }?.segments } ?? archive.segments
        let byID = attemptsExpanded ? Dictionary(segments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) : [:]
        return LazyVStack(alignment: .leading, spacing: 12) {
            if let first = segments.first {
                let finalizedCount = segments.count(where: \.final)
                let end = segments.map(\.end).max() ?? first.end
                Text("已定稿 \(finalizedCount) 段 · 文本范围 \(recordingTime(first.start))–\(recordingTime(end))")
                    .fontWeight(.medium)
            }
            if statistics.groups.isEmpty && statistics.recognitionGroups.isEmpty && archive.connections.isEmpty && archive.coverage.isEmpty {
                Text("暂无运行数据").foregroundStyle(.secondary)
            }
            ForEach(archive.coverage) { interval in
                let feature = interval.feature == "transcription" ? "识别" : "翻译"
                let state = interval.state == "enabled" ? "已开启" : interval.state == "disabled" ? "未开启" : "状态未知"
                Text("\(recordingTime(interval.start))–\(recordingTime(interval.end)) · \(interval.source.name) · \(feature)\(state)")
            }
            ForEach(Array(statistics.recognitionGroups.enumerated()), id: \.offset) { _, group in
                VStack(alignment: .leading, spacing: 3) {
                    Text("识别 · \(group.provider.name) · \(group.source.name)").fontWeight(.medium)
                    Text("首批字幕绘制 \(distribution(group.firstDisplaySeconds))")
                    Text("定稿绘制 \(distribution(group.finalDisplaySeconds))")
                    Text("取得音频至识别结果 \(distribution(group.receptionSeconds))")
                    Text("识别结果至绘制 \(distribution(group.presentationSeconds))")
                }
            }
            ForEach(Array(statistics.groups.enumerated()), id: \.offset) { _, group in
                VStack(alignment: .leading, spacing: 3) {
                    Text("翻译 · \(group.provider.name) · \(group.source.name) · \(group.final ? "定稿" : "草稿")")
                        .fontWeight(.medium)
                    Text("排队 \(distribution(group.queueSeconds))")
                    Text("草稿频控等待 \(distribution(group.throttleSeconds))")
                    Text("重试就绪等待 \(distribution(group.retryWaitSeconds))")
                    Text("执行 \(distribution(group.executionSeconds))")
                    Text("取得音频至译文绘制 \(distribution(group.audioToDisplaySeconds))")
                    Text("译文结果至绘制 \(distribution(group.displaySeconds))")
                    Text("失败 \(group.failed) · 重试 \(group.retries) · 取消 \(group.cancelled) · 被替代 \(group.superseded) · 跳过 \(group.skipped) · 中断 \(group.interrupted)")
                }
            }
            Text("音频以客户端取得对应音频块为起点；绘制回执来自 AppKit 绘制回调。未观测项显示未知。").foregroundStyle(.secondary)
            ForEach(archive.connections) { connection in
                VStack(alignment: .leading, spacing: 3) {
                    Text("识别 · \(connection.modelName) · \(connection.source.name)").fontWeight(.medium)
                    let state = connection.complete ? "完成" : connection.state == "failed" ? "连接失败" : "未完成"
                    Text("\(recordingTime(connection.start))–\(recordingTime(connection.end)) · \(state)")
                    Text("资源范围：\(connection.resourceScope ?? "未知")")
                    Text("CPU 时间 \(seconds(connection.cpuSeconds)) · 峰值内存 \(bytes(connection.peakResidentBytes))")
                }
            }
            if !statistics.attempts.isEmpty {
                DisclosureGroup("逐请求明细", isExpanded: $attemptsExpanded) {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(statistics.attempts, id: \.attemptID) { attempt in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(attempt.provider.name) · \(attempt.source.name) · \(attempt.final ? "定稿" : "草稿") · 修订 \(attempt.revision) · \(attempt.state)")
                                Text("排队 \(seconds(attempt.queueSeconds)) · 执行 \(seconds(attempt.executionSeconds)) · 用量 \(usage(attempt.usage))")
                                Text("片段 \(attempt.segmentID) · 目标 \(attempt.targetLanguage) · 任务 \(attempt.jobID) · 请求 \(attempt.attemptID)")
                                    .foregroundStyle(.secondary).textSelection(.enabled)
                                if let onPlay, let segment = byID[attempt.segmentID], segment.revision == attempt.revision {
                                    TranscriptReaderTimeButton(time: segment.start, disabled: playbackDisabled, onPlay: onPlay)
                                }
                            }
                        }
                    }.padding(.top, 6)
                }
            }
        }
        .font(.system(size: 11))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 6)
    }

    private func distribution(_ value: CaptionRunStatistics.Distribution) -> String {
        "n=\(value.n) · p50 \(seconds(value.p50)) · p95 \(seconds(value.p95))"
    }

    private func seconds(_ value: Double?) -> String {
        guard let value else { return "未知" }
        return String(format: "%.2f 秒", value)
    }

    private func bytes(_ value: Int64?) -> String {
        guard let value else { return "未知" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .memory)
    }

    private func usage(_ value: [String: Int]?) -> String {
        guard let value else { return "未知" }
        guard !value.isEmpty else { return "未知" }
        return value.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", ")
    }
}
