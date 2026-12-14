import Foundation

public struct TranscriptExportVersion: Sendable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable, Identifiable {
        case minutes, transcript, captions

        public var id: Self { self }
        public var title: String {
            switch self {
            case .minutes: "会议纪要"
            case .transcript: "录后转写"
            case .captions: "实时字幕"
            }
        }
    }

    public let id: String
    public let title: String
    let task: TranscriptionTask?
    let run: TranscriptRun?
    let result: TranscriptResult?
    let live: LiveCaptionArchive?
    let minutes: MeetingMinutesVersion?
    fileprivate let unreadableLive: Bool
    public var exportable: Bool { !unreadableLive && (result != nil || live != nil || run?.state != .succeeded) }
    public var editionLabel: String? {
        guard let minutes else { return nil }
        return minutes.originLabel + " · " + minutes.createdAt.formatted(date: .abbreviated, time: .shortened)
    }
    public var unreviewedCount: Int {
        guard let minutes else { return 0 }
        return Set(minutes.reviewCitationIndices ?? []).intersection(MeetingMinutesVersion.citationIndices(in: minutes.body)).count
    }

    public var kind: Kind { minutes != nil ? .minutes : task != nil ? .transcript : .captions }
    public var hasReadableBody: Bool { minutes != nil || result != nil || live?.segments.isEmpty == false }
    public var isPrimaryRun: Bool { run?.model == task?.primaryModel && task != nil }
    public var hasCandidateTerms: Bool { minutes?.candidateTerms.isEmpty == false }

    public init(task: TranscriptionTask, run: TranscriptRun, result: TranscriptResult?) {
        id = task.id + ":" + run.model.rawValue
        title = "\(run.model.name) · 录后 · \(task.recognitionMode.name) · \(task.createdAt) · \(task.id.prefix(8))"
        self.task = task; self.run = run; self.result = result; live = nil; minutes = nil
        unreadableLive = false
    }

    public init(live: LiveCaptionArchive, versionID: String? = nil, unreadable: Bool = false) {
        id = versionID.map { "live:" + $0 } ?? "live"; title = (versionID.flatMap { id in live.translationVersions.first { $0.id == id }?.title } ?? "实时字幕") + (unreadable ? "" : " · " + live.recognitionMode.name)
        self.live = unreadable ? nil : live.viewingTranslationVersion(versionID); task = nil; run = nil; result = nil; minutes = nil
        unreadableLive = unreadable
    }

    public init(minutes: MeetingMinutesVersion) {
        id = "minutes:" + minutes.id
        title = "会议纪要 · " + minutes.model + " · " + minutes.createdAt.formatted(date: .abbreviated, time: .shortened)
        self.minutes = minutes; task = nil; run = nil; result = nil; live = nil; unreadableLive = false
    }
}

public struct MeetingMarkdownOptions: Equatable, Sendable {
    public var includeCitations = true
    public var includeOtherMinutes = false
    public var includeConfirmedTerms = false
    public var includeCandidateTerms = false
    public var includeStatistics = false

    public init() {}
}

public struct TranscriptExportSnapshot: Sendable {
    public var title: String
    public let versions: [TranscriptExportVersion]
    public let duration: Double?
    public let confirmedTerms: [ConfirmedTerm]
    public private(set) var loadWarnings: [String] = []

    public init(title: String, versions: [TranscriptExportVersion], duration: Double? = nil, confirmedTerms: [ConfirmedTerm] = [], sessionID: String? = nil) {
        self.title = title; self.versions = versions; self.duration = duration
        self.confirmedTerms = confirmedTerms.map { term in
            var value = term
            if let sessionID { value.references = value.references.filter { $0.sessionID.flatMap(UUID.init(uuidString:)) == UUID(uuidString: sessionID) } }
            return value
        }
    }

    public static func load(_ recording: String, title: String = "录音转写", store: TranscriptionStore? = nil, captions: LiveCaptionStore = LiveCaptionStore(), includeContent: Bool = true) throws -> Self {
        try load(recording, title: title, store: store, captions: captions, includeContent: includeContent, recordingPath: nil)
    }

    public static func loadMeeting(_ sessionID: String, title: String, recordingPath: String, legacyTaskIDs: Set<String> = [], store: TranscriptionStore? = nil, captions: LiveCaptionStore = LiveCaptionStore()) throws -> Self {
        try load(sessionID, title: title, store: store, captions: captions, includeContent: true, recordingPath: recordingPath, legacyTaskIDs: legacyTaskIDs)
    }

    private static func load(_ recording: String, title: String, store: TranscriptionStore?, captions: LiveCaptionStore, includeContent: Bool, recordingPath: String?, legacyTaskIDs: Set<String> = []) throws -> Self {
        let store = try store ?? TranscriptionStore()
        guard let recordingID = UUID(uuidString: recording) else { throw TranscriptionFailure("请指定录音或转写任务 ID。") }
        let selected: TranscriptionTask?
        if recordingPath == nil, FileManager.default.fileExists(atPath: try store.taskDirectory(recording).appendingPathComponent("task.json").path) {
            selected = try store.task(recording)
        } else {
            selected = nil
        }
        let all = try store.tasks()
        let sessionID = selected?.sessionID ?? recording
        let tasks = all.filter { task in
            if let recordingPath {
                if let sessionID = task.sessionID { return UUID(uuidString: sessionID) == recordingID }
                return task.inputPath == recordingPath || legacyTaskIDs.contains(task.id)
            }
            if let selected { return task.id == selected.id || task.sessionID != nil && task.sessionID == selected.sessionID || task.inputPath == selected.inputPath && task.inputSHA256 == selected.inputSHA256 }
            return task.sessionID == sessionID
        }
        var versions: [TranscriptExportVersion] = []
        for task in tasks {
            for run in task.runs {
                versions.append(TranscriptExportVersion(task: task, run: run, result: try? store.result(task.id, model: run.model)))
            }
        }
        do {
            if let live = try captions.readSnapshot(sessionID) {
                versions.append(TranscriptExportVersion(live: live))
                versions += live.translationVersions.map { TranscriptExportVersion(live: live, versionID: $0.id) }
            }
        } catch { versions.append(TranscriptExportVersion(live: LiveCaptionArchive(sessionID: sessionID), unreadable: true)) }
        var warnings: [String] = []
        var terms: [ConfirmedTerm] = []
        if includeContent {
            do {
                versions += try MeetingMinutesStore().readSnapshot(sessionID: sessionID).map { TranscriptExportVersion(minutes: $0) }
            } catch {
                guard recordingPath != nil else { throw error }
                warnings.append("会议纪要不可读取。")
            }
            do {
                terms = try ConfirmedTermStore().effective(recordingID: sessionID).terms
            } catch {
                guard recordingPath != nil else { throw error }
                warnings.append("已确认术语不可读取。")
            }
        }
        guard recordingPath != nil || !versions.isEmpty else { throw TranscriptionFailure("这段录音还没有转写版本。") }
        var snapshot = Self(title: title, versions: versions, duration: tasks.first?.duration ?? versions.compactMap(\.live).first?.coverage.map(\.end).max(), confirmedTerms: terms, sessionID: sessionID)
        snapshot.loadWarnings = warnings
        return snapshot
    }

    public func markdown(primary: String, includeVersions: Bool = false) throws -> String {
        guard let selected = versions.first(where: { $0.id == primary }) else { throw TranscriptionFailure("主稿不存在，请从可用版本中明确选择。") }
        guard selected.exportable else { throw TranscriptionFailure("所选版本的正文缺失或不可读取。") }
        let included = [selected] + (includeVersions ? versions.filter { $0.id != primary } : [])
        var lines = ["# " + Self.text(title), "", "- 主稿：" + Self.text(selected.title)]
        if let duration { lines.append("- 录音时长：" + Self.time(duration)) }
        lines += ["", "## 主稿", ""] + Self.body(selected)
        for version in included.dropFirst() {
            lines += ["", "<details>", "<summary>其他版本：\(Self.text(version.title))</summary>", ""] + Self.body(version) + ["", "</details>"]
        }
        lines += ["", "<details>", "<summary>运行统计</summary>", ""]
        for version in included { lines += Self.statistics(version) }
        lines += ["", "</details>", ""]
        if !confirmedTerms.isEmpty {
            lines += ["<details>", "<summary>已确认术语</summary>", ""] + termLines() + ["", "</details>", ""]
        }
        return lines.joined(separator: "\n")
    }

    package func minutesWarnings(primary: String, includeOtherMinutes: Bool) -> [String] {
        let minutes = versions.filter { $0.kind == .minutes }
        var warnings: [String] = []
        if let index = minutes.firstIndex(where: { $0.id == primary }), index + 1 < minutes.count {
            warnings.append("主稿为历史版本 \(index + 1)，最新为版本 \(minutes.count)。")
        }
        if includeOtherMinutes {
            let others = minutes.filter { $0.id != primary }
            if !others.isEmpty {
                let pending = others.reduce(0) { $0 + $1.unreviewedCount }
                let review = pending > 0 ? "其中有 \(pending) 条引文待核对。" : ""
                warnings.append("附录含 \(others.count) 份其他纪要，结论可能不同。" + review)
            }
        }
        return warnings
    }

    public func markdown(primary: String, options: MeetingMarkdownOptions) throws -> String {
        guard let selected = versions.first(where: { $0.id == primary }), selected.hasReadableBody else {
            throw TranscriptionFailure("所选版本的正文缺失或不可读取。")
        }
        let otherMinutes = options.includeOtherMinutes ? versions.filter { $0.kind == .minutes && $0.id != primary } : []
        var lines = ["# " + Self.text(title), "", Self.text(selected.title), ""]
        for warning in minutesWarnings(primary: primary, includeOtherMinutes: options.includeOtherMinutes) {
            lines += ["> " + warning, ""]
        }
        if selected.unreviewedCount > 0 {
            lines += [selected.minutes?.language.hasPrefix("zh") == true
                      ? "> 有 \(selected.unreviewedCount) 条引文待核对。以下正文可能与会议原话不同。"
                      : "> The text may differ from the original recording. Review the flagged citations before sharing.", ""]
        }
        lines += Self.body(selected, options: options, includeCoverage: options.includeStatistics)
        if !otherMinutes.isEmpty {
            lines += ["", "## 其他纪要版本", ""]
            let minutes = versions.filter { $0.kind == .minutes }
            for (index, version) in minutes.enumerated() where version.id != primary {
                let status = index + 1 == minutes.count ? "最新" : "历史"
                let review = version.unreviewedCount > 0 ? " · 待核对" : ""
                lines += ["<details>", "<summary>版本 \(index + 1) · \(status)\(review) · \(Self.text(version.title))</summary>", ""]
                lines += Self.body(version, options: options) + ["", "</details>", ""]
            }
        }
        if options.includeConfirmedTerms && !confirmedTerms.isEmpty {
            lines += ["", "## 已确认术语", ""] + termLines() + [""]
        }
        if options.includeStatistics {
            lines += ["", "## 运行统计", ""]
            for version in [selected] + otherMinutes { lines += Self.statistics(version) }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
    }

    private func termLines() -> [String] {
        var lines: [String] = []
        for term in confirmedTerms {
            lines += ["- **" + Self.text(term.canonical) + "**"]
            if !term.aliases.isEmpty { lines += ["  别名：" + term.aliases.map(Self.text).joined(separator: "、")] }
            if !term.note.isEmpty { lines += ["  " + Self.text(term.note)] }
            if term.preserveOriginal { lines += ["  翻译时保留原文。"] }
            for language in term.translations.keys.sorted() { lines += ["  " + Self.text(language) + "：" + Self.text(term.translations[language]!)] }
            for reference in term.references { lines += ["  来源：" + Self.text(reference.model) + " · " + Self.time(reference.start) + " · " + Self.text(reference.text)] }
        }
        return lines
    }

    private static func minutesBody(_ minutes: MeetingMinutesVersion, options: MeetingMarkdownOptions) -> String {
        let anchor = "minutes-\(minutes.id)-ref-"
        var result = minutes.body
        if options.includeCitations {
            result = result.replacingOccurrences(of: "(#minutes-ref-", with: "(#\(anchor)")
        } else {
            result = result.replacingOccurrences(of: #"\[[^\]\n]+\]\(#minutes-ref-[1-9][0-9]*\)"#, with: "", options: .regularExpression)
        }

        let candidateTerms = options.includeCandidateTerms ? minutes.candidateTerms : []
        let candidateCitationIDs = Set(candidateTerms.flatMap { $0.references.map(\.id) })
        let chinese = minutes.language.hasPrefix("zh")
        if options.includeCitations {
            let inlineIndices = Set(MeetingMinutesVersion.citationIndices(in: minutes.body))
            let citations = minutes.citations.enumerated().filter { index, citation in
                inlineIndices.contains(index) || candidateCitationIDs.contains(citation.id)
            }
            if !citations.isEmpty {
                result += chinese ? "\n\n## 引用依据\n" : "\n\n## References\n"
                let needsReview = Set(minutes.reviewCitationIndices ?? [])
                for (index, citation) in citations {
                    result += "\n<a id=\"\(anchor)\(index + 1)\"></a>\n\n"
                    result += "[\(index + 1)] \(text(citation.model)) · \(citation.source.name) · \(time(citation.start))–\(time(citation.end))\n\n"
                    if needsReview.contains(index) {
                        result += chinese ? "待核对。\n\n" : "Needs review.\n\n"
                    }
                    result += citation.text.components(separatedBy: .newlines).map { "> " + text($0) }.joined(separator: "\n") + "\n"
                }
            }
        }
        if !candidateTerms.isEmpty {
            result += chinese ? "\n\n## 待确认术语\n\n" : "\n\n## Suggested terms\n\n"
            let citationIndexes = Dictionary(minutes.citations.enumerated().map { ($0.element.id, $0.offset + 1) }, uniquingKeysWith: { first, _ in first })
            for term in candidateTerms {
                let details = ([term.canonical] + term.aliases + [term.note]).filter { !$0.isEmpty }.map(text).joined(separator: " · ")
                let references = options.includeCitations ? term.references.compactMap { reference in
                    citationIndexes[reference.id].map { "[\($0)](#\(anchor)\($0))" }
                } : []
                result += "- " + ([details] + references).joined(separator: " ") + "\n"
            }
        }
        return result
    }

    private static func body(_ version: TranscriptExportVersion, options: MeetingMarkdownOptions? = nil, includeCoverage: Bool = true) -> [String] {
        if let minutes = version.minutes {
            return [options.map { minutesBody(minutes, options: $0) } ?? minutes.markdown()]
        }
        if version.unreadableLive { return ["状态：实时归档不可读取，原文件已保留。", ""] }
        var lines: [String] = []
        if let run = version.run {
            let unavailable = version.result?.unavailableSources ?? []
            let availability = version.result == nil && run.state == .succeeded ? "正文缺失或不可读取" : unavailable.isEmpty ? state(run.state) : "部分正文"
            if options == nil || run.state != .succeeded || !unavailable.isEmpty {
                lines += ["状态：\(availability)", ""]
                for source in run.sources where options == nil || source.state != .succeeded || unavailable.contains(source.source) {
                    let missingNote = unavailable.contains(source.source) ? "，正文缺失或不可读取" : ""
                    let detail = options == nil && source.state == .partial ? source.error.map { "（\(text($0))）" } ?? "" : ""
                    lines += ["- \(source.source.name)：\(state(source.state))\(missingNote)\(detail)"]
                }
                lines.append("")
            }
            for segment in version.result?.segments ?? [] {
                let precision = segment.precision == "chunk" ? " · 音频块时间" : ""
                lines += ["**[\(time(segment.start, milliseconds: segment.precision != "chunk"))–\(time(segment.end, milliseconds: segment.precision != "chunk"))] \(segment.source.name)\(precision)**", "", text(segment.text), ""]
            }
            if let result = version.result {
                if result.segments.isEmpty { lines += [result.partial ? "未取得完整正文，已保存的结果将保留。" : "未识别到语音。", ""] }
            } else { lines += ["暂无可读取正文，执行记录已保留。", ""] }
        }
        if let live = version.live {
            if options == nil || !live.complete {
                lines += ["状态：\(live.complete ? "完成" : "部分字幕，含未覆盖或未定稿区间")", ""]
            }
            for segment in live.segments {
                lines += ["**[\(time(segment.start))–\(time(segment.end))] \(segment.source.name)\(segment.final ? "" : " · 未定稿")**", ""]
                if !segment.text.isEmpty { lines += ["原文：" + text(segment.text), ""] }
                if let translation = segment.translation {
                    let language = text(SubtitleLanguage.name(translation.targetLanguage))
                    switch translation.state {
                    case .translated: lines += ["译文（\(language)）：" + text(translation.text ?? ""), ""]
                    case .sameLanguage:
                        if segment.text.isEmpty { lines += ["目标语言字幕（\(language)）：" + text(translation.text ?? ""), ""] }
                        lines += ["无需翻译。", ""]
                    case .pending, .interrupted:
                        if let old = translation.text { lines += ["上一版译文（\(language)）：" + text(old), ""] }
                        lines += ["译文（\(language)）：未完成。", ""]
                    case .failed:
                        if let old = translation.text { lines += ["上一版译文（\(language)）：" + text(old), ""] }
                        lines += ["译文（\(language)）：翻译失败。", ""]
                    }
                }
            }
            if live.segments.isEmpty { lines += ["未取得字幕正文。", ""] }
            guard includeCoverage else { return lines }
            lines += ["### 实时功能覆盖", ""]
            if live.coverage.isEmpty { lines += ["历史未记录开关与连接区间，不能推断为全程开启。", ""] }
            else {
                lines += ["| 录音区间 [起点, 终点) | 音源 | 功能 | 状态 | 目标语言 |", "| --- | --- | --- | --- | --- |"]
                for interval in live.coverage.filter({ $0.end > $0.start }).sorted(by: { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }) {
                    let feature = interval.feature == "transcription" ? "转写" : "字幕翻译"
                    let status = interval.state == "disabled" ? "该期间未开启" + feature : interval.state == "enabled" ? "已开启" : "历史未记录"
                    lines += ["| \(time(interval.start))–\(time(interval.end)) | \(interval.source.name) | \(feature) | \(status) | \(interval.targetLanguage.map { text(SubtitleLanguage.name($0)) } ?? "—") |"]
                }
                lines.append("")
            }
            for connection in live.connections {
                lines += ["- \(connection.source.name)连接：\(time(connection.start))–\(time(connection.end))，\(connection.state == "completed" ? "完成" : connection.state == "cancelled" ? "已停止" : connection.state == "failed" ? "识别连接失败" : "运行中")；仅描述该连接已处理区间，连接间空档不自动补录。"]
            }
            lines += ["", "以上只描述实时功能，不改变录音文件和其他录后版本的覆盖。", ""]
        }
        return lines
    }

    private static func statistics(_ version: TranscriptExportVersion) -> [String] {
        var lines = ["### " + text(version.title), ""]
        if let minutes = version.minutes {
            lines += ["- 纪要生成 · " + text(minutes.provider) + " · " + text(minutes.model) + "：耗时 " + seconds(minutes.elapsedSeconds)]
            if let usage = minutes.usage { lines += usage.keys.sorted().map { "- " + text($0) + "：\(usage[$0]!) tokens" } }
            return lines + [""]
        }
        if version.unreadableLive { return lines + ["实时归档不可读取，统计不可得。", ""] }
        guard let run = version.run, let task = version.task else {
            if let live = version.live {
                if !live.translationJobs.isEmpty || !live.recognitionObservations.isEmpty || live.connections.contains(where: { $0.cpuSeconds != nil || $0.peakResidentBytes != nil }) {
                    return lines + [CaptionRunStatistics(archive: live, versionID: version.id.hasPrefix("live:") ? String(version.id.dropFirst(5)) : nil).markdown(), ""]
                }
                for connection in live.connections {
                    lines += ["- 实时识别 · \(connection.source.name)：连接运行耗时 \(seconds(connection.elapsedSeconds))，包含等待新音频、网络与尾句收尾。"]
                }
                for segment in live.segments {
                    if let translation = segment.translation {
                        lines += ["- 字幕翻译 · \(segment.source.name) · \(time(segment.start)) · \(text(SubtitleLanguage.name(translation.targetLanguage))) · \(text(translation.provider))：耗时 \(seconds(translation.elapsedSeconds))。"]
                        if let usage = translation.usage, !usage.isEmpty {
                            lines += ["  服务返回用量：" + usage.keys.sorted().map { "\($0)=\(usage[$0]!) tokens" }.joined(separator: "，") + "。"]
                        }
                    }
                }
            }
            return lines + ["CPU、内存：未采集。云端资源不可得；未返回的计费用量不作估算。", ""]
        }
        lines += ["| 音源 / 尝试 | 状态 | 已处理音频 | 排队耗时 | 执行耗时 | 总耗时 | CPU 累计时间 | 峰值 RSS |", "| --- | --- | --- | --- | --- | --- | --- | --- |"]
        for source in run.sources {
            if source.attempts.isEmpty {
                let audio = source.state == .succeeded ? "0–\(time(task.duration))" : "未采集"
                lines.append("| \(source.source.name) | \(state(source.state)) | \(audio) | 未采集 | 未采集 | 未采集 | 未采集 | 未采集 |")
            }
            for (index, attempt) in source.attempts.enumerated() {
                let dates = ISO8601DateFormatter()
                let queue = dates.date(from: attempt.queuedAt).flatMap { queued in dates.date(from: attempt.startedAt).map { max(0, $0.timeIntervalSince(queued)) } }
                let total = queue.flatMap { queued in attempt.elapsedSeconds.map { queued + $0 } }
                let audio = attempt.completedAudioSeconds.map { attempt.state == .partial ? "累计 \(time($0))（不含跳过块）" : "0–\(time($0))（累计进度）" } ?? "未采集"
                let cpu = run.model.local ? seconds(attempt.cpuSeconds) : "不可得：服务未提供"
                let memory = run.model.local ? attempt.peakResidentBytes.map { String(format: "%.1f MiB", Double($0) / 1_048_576) } ?? "未采集" : "不可得：服务未提供"
                lines.append("| \(source.source.name) / \(index + 1) | \(state(attempt.state)) | \(audio) | \(seconds(queue)) | \(seconds(attempt.executionSeconds)) | \(seconds(total)) | \(cpu) | \(memory) |")
            }
        }
        for source in run.sources {
            for (index, attempt) in source.attempts.enumerated() where attempt.resourceScope != nil {
                lines += ["", "\(source.source.name)第 \(index + 1) 次尝试：CPU 为 \(attempt.observedChunks) 个已观测 runner 进程的累计时间；RSS 为这些单独进程的峰值最大值，不包含 GPU、其他进程或整机内存。"]
            }
        }
        lines += ["", "排队耗时按保存的时间戳计算，精度可能仅为秒；总耗时为排队与本次运行耗时之和。", run.model.local ? "执行耗时包含音频准备与实际推理；总耗时还包含等待录音优先或本地推理锁的时间。" : "执行与总耗时包含上传、网络等待和轮询；云端 CPU、内存和计费用量不可得，服务未提供。", ""]
        return lines
    }

    private static func state(_ value: TranscriptRunState) -> String {
        switch value {
        case .queued: "排队中"
        case .waitingForRecording: "录音优先，等待中"
        case .running: "转写中"
        case .succeeded: "成功"
        case .failed: "失败"
        case .partial: "部分完成"
        }
    }

    private static func seconds(_ value: Double?) -> String { value.map { String(format: "%.2f s", $0) } ?? "未采集" }

    private static func time(_ value: Double, milliseconds: Bool = true) -> String {
        guard value.isFinite, value >= 0 else { return "时间未知" }
        let count = Int64((value * 1000).rounded())
        let base = String(format: "%02lld:%02lld:%02lld", count / 3_600_000, count / 60_000 % 60, count / 1000 % 60)
        return milliseconds ? base + String(format: ".%03lld", count % 1000) : base
    }

    private static func text(_ value: String) -> String {
        var result = ""
        for character in value {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\\", "`", "*", "_", "[", "]", "{", "}", "#", "|", "!", "~", "-", "+", ".": result += "\\" + String(character)
            case "\n": result += "<br>"
            case "\r": break
            default: if !character.unicodeScalars.allSatisfy({ CharacterSet.controlCharacters.contains($0) }) { result.append(character) }
            }
        }
        return result
    }
}
