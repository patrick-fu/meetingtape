import AppKit
import Observation
import MeetingTapeCore
import MeetingTapeTranscription

protocol LiveCaptionRunning: Actor {
    func finish(_ value: SessionSnapshot) async
    func cancel() async
    func retryFailed(at time: Double) async -> Bool
    func run(update: @escaping @Sendable (LiveCaptionArchive) async -> Void) async -> LiveCaptionArchive
}

extension LiveCaptionSession: LiveCaptionRunning {}
extension LiveCaptionRunning { func retryFailed(at time: Double) async -> Bool { false } }

@Observable @MainActor
final class LiveCaptionModel {
    typealias SessionFactory = @MainActor (SessionSnapshot, Double, LiveCaptionStore, CaptionTranslationQueue) -> any LiveCaptionRunning
    private(set) var enabled: Bool
    private(set) var translationEnabled: Bool
    private(set) var targetLanguage: String
    private(set) var provider: SubtitleTranslationProvider
    private(set) var recognitionProvider: LiveRecognitionProvider
    var installingLocal = false { didSet { onInstallingLocalChange?() } }
    @ObservationIgnored var onInstallingLocalChange: (() -> Void)?
    @ObservationIgnored var onSessionJobsChange: (() -> Void)?
    private(set) var localInstallationMessage: String?
    private(set) var health = LiveCaptionHealth()
    private(set) var recognitionStopped = false
    private(set) var recognitionMessage: String?
    private var storageMessage: String?
    private var archiveStorageMessage: String?
    private(set) var sessionID: String?
    private(set) var segments: [LiveCaptionSegment] = []
    private(set) var latest: LiveCaptionSegment?
    private(set) var message: String?
    private(set) var connecting = false
    private(set) var archiveRevision = 0
    private(set) var hasPendingTranslations = false
    @ObservationIgnored let store: LiveCaptionStore
    @ObservationIgnored var onResize: (() -> Void)?
    @ObservationIgnored private let makeSession: SessionFactory?
    @ObservationIgnored private let translator: CaptionTranslate?
    private struct Job {
        var sessionID: String
        var service: (any LiveCaptionRunning)?
        var task: Task<Void, Never>
        var finishing = false
    }
    @ObservationIgnored private var jobs: [Int: Job] = [:]
    @ObservationIgnored private var translationQueues: [String: CaptionTranslationQueue] = [:]
    @ObservationIgnored private var pendingTranslationSessions: Set<String> = []
    @ObservationIgnored private var current: Int?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var acceptedRevision = 0
    @ObservationIgnored private var snapshot: SessionSnapshot?
    @ObservationIgnored private var observedAt = ProcessInfo.processInfo.systemUptime
    @ObservationIgnored private var coverageAt = -1.0
    @ObservationIgnored private var terminalRecorded = false
    @ObservationIgnored private var terminalRecordInFlight = false
    private struct BackgroundFlushError {
        var sessionID: String
        var message: String
    }
    @ObservationIgnored private var backgroundFlushError: BackgroundFlushError?
    @ObservationIgnored private var controls: Task<Void, Never>?
    @ObservationIgnored private var displayWrites: Task<Void, Never>?
    private var retrying: Int?

    init(enabled: Bool? = nil, store: LiveCaptionStore = LiveCaptionStore(), translator: CaptionTranslate? = nil, makeSession: SessionFactory? = nil) {
        self.enabled = enabled ?? UserDefaults.standard.bool(forKey: "liveCaptionsEnabled")
        translationEnabled = enabled == nil && UserDefaults.standard.bool(forKey: "liveTranslationEnabled")
        targetLanguage = UserDefaults.standard.string(forKey: "liveTargetLanguage") ?? "zh-Hans"
        provider = SubtitleTranslationProvider(rawValue: UserDefaults.standard.string(forKey: "liveTranslationProvider") ?? "local") ?? .local
        recognitionProvider = LiveRecognitionProvider(rawValue: UserDefaults.standard.string(forKey: "liveRecognitionProvider") ?? "doubao") ?? .doubao
        self.store = store; self.makeSession = makeSession; self.translator = translator
        store.setScheduledFlushErrorHandler { [weak self] sessionID, errorMessage in
            Task { @MainActor [weak self] in
                self?.handleScheduledFlushError(sessionID: sessionID, errorMessage: errorMessage)
            }
        }
    }

    var presentationStorageMessage: String? { archiveStorageMessage ?? storageMessage }

    func hasActiveJob(for sessionID: String) -> Bool {
        jobs.values.contains { $0.sessionID == sessionID }
    }

    func waitForSessionJobs(for sessionID: String) async {
        while true {
            let activeTasks = jobs.values.filter { $0.sessionID == sessionID }.map(\.task)
            guard !activeTasks.isEmpty else { return }
            for task in activeTasks {
                await task.value
            }
        }
    }
    var anyEnabled: Bool { enabled || translationEnabled }
    var compactShowsOriginal: Bool {
        enabled || (translationEnabled && latest.map {
            !$0.text.isEmpty && ($0.translation?.state == .failed || $0.translation?.state == .interrupted)
        } == true)
    }

    var compactHeight: CGFloat {
        guard anyEnabled else { return 54 }
        let size = SettingsTextSize(rawValue: UserDefaults.standard.string(forKey: SettingsTextSize.captionsKey) ?? "") ?? .standard
        return compactShowsOriginal && translationEnabled ? 158 + size.increase * 6 : 120 + size.increase * 3
    }
    var lagSeconds: Double { health.recognitionLag }
    var reconnecting: Bool { retrying != nil }
    var hasRecognitionFailure: Bool { recognitionStopped || !health.failedSources.isEmpty || recognitionMessage != nil }
    var currentLine: String {
        guard anyEnabled else { return "" }
        if let last = latest {
            if enabled, !last.text.isEmpty { return last.text }
            if let text = last.targetText { return text }
        }
        if hasRecognitionFailure, !connecting, !reconnecting { return "字幕暂不可用" }
        return connecting ? "正在连接字幕…" : "正在聆听…"
    }
    var translationLine: String {
        guard translationEnabled else { return "" }
        guard let value = latest?.translation else { return "等待翻译…" }
        switch value.state {
        case .pending: return value.text.map { $0 + " · 更新中" } ?? "正在翻译…"
        case .failed: return value.text.map { $0 + " · 更新失败" } ?? "翻译暂不可用"
        case .interrupted: return value.text.map { $0 + " · 未完成" } ?? "翻译未完成"
        case .sameLanguage: return enabled ? "无需翻译" : latest?.targetText ?? "无需翻译"
        case .translated: return value.text ?? ""
        }
    }
    var hasFinalText: Bool {
        segments.contains { $0.final && !Self.finalText($0).isEmpty }
    }

    var finalText: String {
        segments.lazy.filter(\.final).map(Self.finalText).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private nonisolated static func finalText(_ segment: LiveCaptionSegment) -> String {
        switch segment.translation?.state {
        case .translated, .sameLanguage: segment.plainText
        default: segment.text
        }
    }
    var canRetry: Bool { anyEnabled && active && retrying == nil && (current == nil || !health.failedSources.isEmpty) && jobs.count < 4 }
    private var active: Bool { snapshot.map { [.starting, .recording, .interrupted].contains($0.state) } ?? false }
    private var options: SubtitleOptions {
        var value = SubtitleOptions()
        value.transcription = enabled; value.translation = translationEnabled
        value.targetLanguage = targetLanguage; value.provider = provider
        return value
    }
    private var now: Double {
        guard let snapshot else { return 0 }
        return snapshot.elapsedSeconds + (active ? max(0, ProcessInfo.processInfo.systemUptime - observedAt) : 0)
    }

    private var activeBackgroundFlushErrorMessage: String? {
        guard let error = backgroundFlushError else { return nil }
        if let activeSessionID = snapshot?.sessionID {
            return activeSessionID.caseInsensitiveCompare(error.sessionID) == .orderedSame ? error.message : nil
        }
        return error.message
    }

    func observe(_ value: SessionSnapshot?, fromStart: Bool = false) {
        guard let value else {
            snapshot = nil
            if sessionID != nil { sessionID = nil }
            terminalRecorded = false
            terminalRecordInFlight = false
            retireCurrent()
            return
        }
        let changed = snapshot?.sessionID != value.sessionID
        snapshot = value
        observedAt = ProcessInfo.processInfo.systemUptime
        if changed {
            sessionID = value.sessionID
            retireCurrent()
            segments = []
            latest = nil
            health = LiveCaptionHealth()
            recognitionStopped = false
            recognitionMessage = nil
            storageMessage = nil
            archiveStorageMessage = nil
            message = nil
            backgroundFlushError = nil
            acceptedRevision = 0
            coverageAt = -1
            terminalRecorded = false
            terminalRecordInFlight = false
        }
        let terminal = [.completed, .failed].contains(value.state)
        let enteredTerminal = terminal && !terminalRecorded && !terminalRecordInFlight
        let advancedCoverage = floor(value.elapsedSeconds) > floor(coverageAt)
        if changed || advancedCoverage || enteredTerminal {
            if terminal { terminalRecordInFlight = true }
            recordControls(
                at: fromStart && changed ? 0 : value.elapsedSeconds,
                newObserver: changed && !fromStart,
                flushImmediately: terminal,
                marksTerminal: terminal
            )
        }
        if [.completed, .failed].contains(value.state) {
            if let current, var job = jobs[current], job.sessionID == value.sessionID, !job.finishing {
                job.finishing = true; jobs[current] = job
                if let service = job.service { Task { await service.finish(value) } }
            }
            return
        }
        if changed, anyEnabled { start(at: fromStart ? 0 : now) }
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        if value, !anyEnabled, !confirmCloudASR() { return }
        enabled = value; UserDefaults.standard.set(value, forKey: "liveCaptionsEnabled")
        reconfigure()
    }

    func setTranslationEnabled(_ value: Bool) {
        guard value != translationEnabled else { return }
        if value, !anyEnabled, !confirmCloudASR() { return }
        translationEnabled = value; UserDefaults.standard.set(value, forKey: "liveTranslationEnabled")
        health.beginTranslation(at: Date())
        reconfigure()
    }

    func setTargetLanguage(_ value: String) {
        guard value != targetLanguage, SubtitleLanguage.identifiers.contains(value) else { return }
        targetLanguage = value; UserDefaults.standard.set(value, forKey: "liveTargetLanguage")
        health.beginTranslation(at: Date())
        reconfigure()
    }

    func setProvider(_ value: SubtitleTranslationProvider) {
        guard value != provider else { return }
        provider = value; UserDefaults.standard.set(value.rawValue, forKey: "liveTranslationProvider")
        health.beginTranslation(at: Date())
        reconfigure()
    }

    func setRecognitionProvider(_ value: LiveRecognitionProvider) {
        guard value != recognitionProvider else { return }
        if value == .doubao, anyEnabled, !confirmCloudASR(force: true) { return }
        recognitionProvider = value; UserDefaults.standard.set(value.rawValue, forKey: "liveRecognitionProvider")
        reconfigure()
    }

    func installLocal() async {
        guard !installingLocal else { return }
        installingLocal = true; localInstallationMessage = nil
        defer { installingLocal = false }
        do {
            _ = try await RecordingClient().data(["transcribe", "live", "install"])
            localInstallationMessage = "本地字幕模型已就绪。"
        } catch { localInstallationMessage = error.localizedDescription }
    }

    private func confirmCloudASR(force: Bool = false) -> Bool {
        if !force, recognitionProvider == .senseVoice {
            do { _ = try LocalLiveRuntime().installation(); return true }
            catch { recognitionMessage = error.localizedDescription; message = error.localizedDescription; onResize?(); return false }
        }
        let alert = NSAlert()
        alert.messageText = "开启实时语音识别？"
        alert.informativeText = "实时字幕和字幕翻译均需将声音发送至豆包语音识别，使用你的账户计费。选择本地翻译时，文字翻译在设备上完成。"
        alert.addButton(withTitle: "开启"); alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func reconfigure() {
        if snapshot != nil { recordControls(at: now, flushImmediately: true) }
        if anyEnabled, active { start(at: now) }
        else { retireCurrent(); recognitionStopped = false; recognitionMessage = nil; message = nil }
        onResize?()
    }

    func retry() {
        guard canRetry else { return }
        if let current, let service = jobs[current]?.service {
            let time = now
            let failedIDs = Set(health.connections.values.filter { $0.state == "failed" }.map(\.id))
            retrying = current
            onResize?()
            Task { [weak self] in
                let resumed = await service.retryFailed(at: time)
                guard let self, self.current == current, self.active, self.anyEnabled else { return }
                self.retrying = nil
                if resumed {
                    self.health.retireConnections(failedIDs)
                    self.recognitionMessage = nil
                } else if !self.health.connections.values.contains(where: { ["starting", "connecting", "running"].contains($0.state) }) {
                    self.start(at: self.now)
                }
                self.onResize?()
            }
        } else {
            start(at: now)
        }
    }

    @discardableResult func shutdown(preserveTranslations: Bool = false) async -> Bool {
        let pending = Array(jobs.values)
        for job in pending where preserveTranslations || !job.finishing { job.task.cancel(); if let service = job.service { await service.cancel() } }
        await controls?.value
        if !preserveTranslations { for job in pending { await job.task.value } }
        var saved = true
        for queue in translationQueues.values {
            if preserveTranslations {
                do { try await queue.preserveUnfinished() }
                catch { message = "译文任务未保存：\(error.localizedDescription)"; saved = false }
            } else {
                do { try await queue.drain() }
                catch { message = error.localizedDescription; saved = false }
            }
        }
        await displayWrites?.value
        do { try await store.flushAll() }
        catch { message = "实时字幕未保存：\(error.localizedDescription)"; saved = false }
        return saved
    }

    func waitForSources(_ sessionID: String) async throws {
        let controls = self.controls
        let pending = jobs.values.filter { $0.sessionID == sessionID }.map(\.task)
        await controls?.value
        for job in pending { await job.value }
        try Task.checkCancellation()
        try await translationQueues[sessionID]?.drain()
        try await store.flush(sessionID)
    }

    private func recordControls(at offset: Double, newObserver: Bool = false, flushImmediately: Bool = false, marksTerminal: Bool = false) {
        guard let snapshot else { return }
        let sessionID = snapshot.sessionID
        let previous = controls, store = self.store, options = self.options
        let mode = snapshot.recognitionMode ?? .merged
        coverageAt = offset
        controls = Task { [weak self] in
            await previous?.value
            do {
                try await store.recordControls(sessionID, at: offset, mode: mode, options: options, newObserver: newObserver, flushImmediately: flushImmediately)
                guard let self, self.snapshot?.sessionID == sessionID else { return }
                if marksTerminal {
                    self.terminalRecorded = true
                    self.terminalRecordInFlight = false
                }
                if self.storageMessage?.hasPrefix("字幕覆盖记录未保存：") == true {
                    self.message = self.activeBackgroundFlushErrorMessage
                    self.storageMessage = self.activeBackgroundFlushErrorMessage
                    self.onResize?()
                }
            } catch {
                guard let self, self.snapshot?.sessionID == sessionID else { return }
                if marksTerminal {
                    self.terminalRecorded = false
                    self.terminalRecordInFlight = false
                }
                self.message = "字幕覆盖记录未保存：\(error.localizedDescription)"
                self.storageMessage = self.message
                self.onResize?()
            }
        }
    }

    private func handleScheduledFlushError(sessionID: String, errorMessage: String?) {
        if let activeSessionID = snapshot?.sessionID,
           activeSessionID.caseInsensitiveCompare(sessionID) != .orderedSame {
            return
        }
        if let errorMessage {
            let formatted = "实时字幕后台保存失败：\(errorMessage)"
            backgroundFlushError = BackgroundFlushError(sessionID: sessionID, message: formatted)
            message = formatted
            storageMessage = formatted
            onResize?()
        } else if let previous = backgroundFlushError,
                  previous.sessionID.caseInsensitiveCompare(sessionID) == .orderedSame {
            backgroundFlushError = nil
            if message == previous.message { message = nil }
            if storageMessage == previous.message {
                storageMessage = nil
                onResize?()
            }
        }
    }

    private func retireCurrent() {
        if let current, let job = jobs[current], !job.finishing {
            job.task.cancel(); if let service = job.service { Task { await service.cancel() } }
        }
        current = nil; connecting = false; retrying = nil
    }

    private func start(at offset: Double) {
        guard let starting = snapshot else { return }
        retireCurrent()
        guard jobs.count < 4 else {
            recognitionMessage = "前几段字幕正在收尾，稍后可重连。"
            message = recognitionMessage
            onResize?()
            return
        }
        revision += 1
        let id = revision
        let barriers = jobs.values.filter { $0.sessionID == starting.sessionID }.map(\.task)
        let controls = self.controls
        current = id; connecting = true; message = nil
        recognitionStopped = false
        recognitionMessage = nil
        health.beginRecognition(at: offset)
        onResize?()
        let task = Task { [weak self] in
            for previous in barriers { await previous.value }
            await controls?.value
            guard let self else { return }
            guard !Task.isCancelled, let value = self.snapshot, value.sessionID == starting.sessionID else { self.finished(id, document: nil); return }
            let begin = offset == 0 && barriers.isEmpty ? 0 : max(offset, self.now)
            self.health.beginRecognition(at: begin)
            let queue: CaptionTranslationQueue
            if let existing = self.translationQueues[value.sessionID] { queue = existing }
            else {
                queue = CaptionTranslationQueue(sessionID: value.sessionID, store: self.store, translator: self.translator, update: { [weak self] archive in
                    await self?.acceptTranslations(archive)
                })
                self.translationQueues[value.sessionID] = queue
            }
            let service = self.makeSession?(value, begin, self.store, queue) ?? LiveCaptionSession(snapshot: value, startAt: begin, store: self.store, options: self.options, recognitionProvider: self.recognitionProvider, translationQueue: queue)
            self.jobs[id]?.service = service
            if [.completed, .failed].contains(value.state) { await service.finish(value) }
            let document = await service.run { [weak self] value in await self?.accept(value, id: id) }
            self.finished(id, document: document)
        }
        jobs[id] = Job(sessionID: starting.sessionID, task: task)
    }

    func refreshArchive() { archiveRevision += 1 }

    func acknowledgeDisplay(_ segment: LiveCaptionSegment, sessionID: String, original: Bool, translation: Bool, at date: Date, uptime: Double) {
        guard sessionID == snapshot?.sessionID else { return }
        let previous = displayWrites
        displayWrites = Task {
            await previous?.value
            do {
                if try await store.acknowledgeDisplay(sessionID, segmentID: segment.id, revision: segment.revision, original: original, translation: translation, at: date, uptime: uptime) { archiveRevision += 1 }
            } catch {
                guard sessionID == snapshot?.sessionID else { return }
                message = "字幕显示统计未保存：\(error.localizedDescription)"
                storageMessage = message
                onResize?()
            }
        }
    }

    func completeTranslations(_ sessionID: String, parentID: String?, includeCompleted: Bool = false) async throws -> String {
        guard !active || sessionID != self.sessionID else { throw TranscriptionFailure("停止录音后即可补齐译文。") }
        let queue: CaptionTranslationQueue
        if let existing = translationQueues[sessionID] { queue = existing }
        else {
            queue = CaptionTranslationQueue(sessionID: sessionID, store: store, translator: translator, update: { [weak self] archive in await self?.acceptTranslations(archive) })
            translationQueues[sessionID] = queue
        }
        let versionID = try await queue.complete(parentID: parentID, includeCompleted: includeCompleted)
        return versionID
    }

    private func acceptTranslations(_ value: LiveCaptionArchive) {
        archiveRevision += 1
        let runs = Set(translationQueues.values.map(\.runID))
        if value.translationJobs.contains(where: { runs.contains($0.runID) && ($0.state == .queued || $0.state == .running) }) { pendingTranslationSessions.insert(value.sessionID) }
        else { pendingTranslationSessions.remove(value.sessionID) }
        hasPendingTranslations = !pendingTranslationSessions.isEmpty
        acceptArchive(value)
    }

    private func accept(_ value: LiveCaptionArchive, id: Int) {
        guard id == current else { return }
        acceptArchive(value, fromRecognition: true)
    }

    private func acceptArchive(_ value: LiveCaptionArchive, fromRecognition: Bool = false) {
        guard value.sessionID == snapshot?.sessionID, value.updateRevision >= acceptedRevision else { return }
        let sources = (snapshot?.recognitionMode ?? .merged).sources
        acceptedRevision = value.updateRevision
        segments = value.segments
        latest = segments.max { $0.end == $1.end ? $0.start < $1.start : $0.end < $1.end }
        message = value.message ?? activeBackgroundFlushErrorMessage
        health.update(value, sources: sources, translationOptions: options, runID: translationQueues[value.sessionID]?.runID)
        if let detail = value.message, detail.contains("未保存") || detail.hasPrefix("无法读取已有字幕") {
            archiveStorageMessage = detail
        } else {
            archiveStorageMessage = nil
        }
        if fromRecognition {
            connecting = false
            if let detail = value.message, value.connections.isEmpty, !detail.hasPrefix("无法读取已有字幕") {
                recognitionMessage = detail
            } else {
                recognitionMessage = nil
            }
        }
        onResize?()
    }

    private func finished(_ id: Int, document: LiveCaptionArchive?) {
        jobs.removeValue(forKey: id); archiveRevision += 1
        if id == current {
            if let document { accept(document, id: id) }
            current = nil; connecting = false; retrying = nil
            recognitionStopped = active && anyEnabled
            onResize?()
        }
        onSessionJobsChange?()
    }
}
