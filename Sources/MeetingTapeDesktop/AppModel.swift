import AppKit
import AVFoundation
import Darwin
import Observation
import MeetingTapeCore
import MeetingTapeTranscription

enum PrimaryRecordAction: Equatable, Sendable {
    case start
    case showPanel(elapsed: Double)
    case busy(label: String)

    var canStart: Bool { self == .start }
    var isBusy: Bool {
        if case .busy = self { return true }
        return false
    }
    var libraryButtonTitle: String {
        switch self {
        case .start: return "开始录音"
        case .showPanel: return "显示录音窗口"
        case .busy(let label): return label
        }
    }
    var menuItemTitle: String {
        switch self {
        case .start: return "开始录音"
        case .showPanel: return "停止录音"
        case .busy(let label): return label
        }
    }
    var menuItemEnabled: Bool {
        switch self {
        case .start, .showPanel: return true
        case .busy: return false
        }
    }
}

enum PendingRecoveryStatus: Equatable, Sendable {
    case queued
    case waitingForRecordingToFinish
    case recovering
    case failed(String)

    var isPendingWork: Bool {
        switch self {
        case .queued, .waitingForRecordingToFinish, .recovering: return true
        case .failed: return false
        }
    }
}

struct PendingRecovery: Identifiable, Equatable, Sendable {
    var id: String { recoveryPath }
    let sessionID: String
    let recoveryPath: String
    let startedAt: String
    let committedSeconds: Double
    let title: String
    var status: PendingRecoveryStatus
    var failureReason: String?
    var activeAttemptID: UUID? = nil

    var date: Date { ISO8601Timestamp.date(from: startedAt) ?? .distantPast }
}

enum InterruptedRecoveryDisposition: Equatable, Sendable {
    case checking
    case hasCommittedAudio
    case emptyCleaned
    case emptyRetained
    case materialsMissing
}

struct InterruptedSessionAlert: Equatable, Sendable {
    let sessionID: String
    let title: String
    let reason: String
    let hasCommittedAudio: Bool
    let recoveryPath: String
    var disposition: InterruptedRecoveryDisposition
    var cleanupNote: String?

    init(
        sessionID: String,
        title: String,
        reason: String,
        hasCommittedAudio: Bool,
        recoveryPath: String,
        disposition: InterruptedRecoveryDisposition? = nil,
        cleanupNote: String? = nil
    ) {
        self.sessionID = sessionID
        self.title = title
        self.reason = reason
        self.hasCommittedAudio = hasCommittedAudio
        self.recoveryPath = recoveryPath
        self.disposition = disposition ?? (hasCommittedAudio ? .hasCommittedAudio : .emptyCleaned)
        self.cleanupNote = cleanupNote
    }

    var panelEmptyMessage: String {
        switch disposition {
        case .emptyCleaned:
            return "中断前没有已提交的录音，临时目录已自动清理。"
        case .emptyRetained:
            return "中断前没有已提交的录音，但恢复目录未能自动清理，原材料仍保留。"
        case .checking:
            return "正在检查中断前的录音材料…"
        case .hasCommittedAudio:
            return "恢复材料仍保留在本地。"
        case .materialsMissing:
            return "未找到该会话的本地恢复目录，可能已在外部恢复、移走或删除。"
        }
    }

    func bannerDetail(pending: PendingRecovery?, recovered: Bool) -> String {
        switch disposition {
        case .checking:
            return "正在检查中断前的录音材料，可立即重新开始录音。\(reason)"
        case .emptyCleaned:
            if let cleanupNote {
                return "中断前尚未提交可恢复音频，临时目录已自动清理。\(cleanupNote) \(reason)"
            }
            return "中断前尚未提交可恢复音频，临时目录已自动清理。\(reason)"
        case .emptyRetained:
            return "中断前尚未提交可恢复音频，但恢复目录未能自动清理，原材料仍保留。\(reason)"
        case .hasCommittedAudio:
            if recovered {
                return "已录音频已自动恢复到资料库。\(reason)"
            }
            if case .failed(let msg) = pending?.status {
                return "后台自动恢复失败（\(msg)），恢复材料已保留。\(reason)"
            }
            if pending == nil {
                return "恢复材料仍保留在本地。\(reason)"
            }
            return "已录音频正在后台自动恢复，可立即重新开始录音。\(reason)"
        case .materialsMissing:
            if let cleanupNote {
                return "未找到本地恢复材料（可能已在外部处理或删除）。\(cleanupNote) \(reason)"
            }
            return "未找到本地恢复材料（可能已在外部处理或删除）。\(reason)"
        }
    }
}

enum RecoveryConcurrencyPolicy: Equatable, Sendable {
    case concurrentLowPriority
    case yieldDuringActiveRecording
}

@Observable @MainActor
final class PlaybackState {
    var waveform = Waveform()
    var playing = false
    var seconds = 0.0
    var duration = 0.0
}

private final class PlaybackAudioDelegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    var onFinish: (@MainActor (ObjectIdentifier) -> Void)?

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let callback = onFinish
        let playerID = ObjectIdentifier(player)
        Task { @MainActor in callback?(playerID) }
    }
}

@Observable @MainActor
final class AppModel {
    let library = LibraryStore()
    let playback = PlaybackState()
    let detailState = DetailSessionStore()

    var records: [RecordingItem] {
        get { library.records }
        set { library.records = newValue }
    }
    var selectedID: String? {
        get { library.selectedID }
        set { library.selectedID = newValue }
    }
    var query: String {
        get { library.query }
        set { library.query = newValue }
    }
    var filter: String {
        get { library.filter }
        set { library.filter = newValue }
    }
    var libraryReadOnly: Bool {
        get { library.readOnly }
        set { library.readOnly = newValue }
    }

    var snapshot: SessionSnapshot? {
        didSet {
            let nextActive = snapshot.map { Self.isLiveState($0.state) } ?? false
            if isRecordingActive != nextActive { isRecordingActive = nextActive }
            notifyUpdateBusyIfChanged()
        }
    }
    private(set) var isRecordingActive = false
    var operation: String? { didSet { notifyUpdateBusyIfChanged() } }
    private(set) var pendingRecoveries: [PendingRecovery] = [] {
        didSet { notifyUpdateBusyIfChanged(); onChange?() }
    }
    private(set) var interruptedAlert: InterruptedSessionAlert? {
        didSet { onChange?() }
    }
    var activeTitle = "新录音" {
        didSet {
            guard active, let sessionID = snapshot?.sessionID else { return }
            rememberSessionTitle(activeTitle, for: sessionID)
        }
    }
    var panelExpanded = false
    var panelPinned: Bool {
        didSet { defaults.set(panelPinned, forKey: "recordingPanelPinned"); onChange?() }
    }
    var errorMessage: String?
    var savedMessage: String?
    var liveLevels = Array(repeating: 0.04, count: 36)
    var waveform: Waveform {
        get { playback.waveform }
        set { playback.waveform = newValue }
    }
    var playing: Bool {
        get { playback.playing }
        set { playback.playing = newValue }
    }
    var playbackSeconds: Double {
        get { playback.seconds }
        set { playback.seconds = newValue }
    }
    var playbackDuration: Double {
        get { playback.duration }
        set { playback.duration = newValue }
    }
    var isPlaybackTimerActive: Bool { playbackTask != nil }
    var outputDirectory: String
    var keepRaw: Bool
    var showingOnboarding = false
    var installingUpdate = false { didSet { onChange?() } }
    @ObservationIgnored private(set) var recordingStatusLoaded = false { didSet { notifyUpdateBusyIfChanged() } }
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onUpdateBusyChange: (() -> Void)?
    @ObservationIgnored var onOpenLibrary: (() -> Void)?
    @ObservationIgnored var onShowRecordingPanel: (() -> Void)?
    @ObservationIgnored var onOpenSettings: (() -> Void)?
    @ObservationIgnored var onOpenMinutesSettings: (() -> Void)?
    var settingsSection = SettingsSection.models
    @ObservationIgnored private let runRecordingCommand: @Sendable ([String]) async throws -> SessionSnapshot?
    @ObservationIgnored private let discoverRecoveries: @Sendable ([String]) async -> [RecoveryDirectoryEntry]
    @ObservationIgnored private let inspectRecovery: @Sendable (String, SessionSnapshot) async -> Result<RecoveryInspection?, Error>
    let transcription: TranscriptionModel
    @ObservationIgnored lazy var minutes = MeetingMinutesModel(transcription: transcription, captions: liveCaptions)
    @ObservationIgnored lazy var settingsPreferences = SettingsPreferences(transcription: transcription)
    let onboardingPlayback = OnboardingPlayback()
    let liveCaptions: LiveCaptionModel
    @ObservationIgnored private let files: LibraryFiles
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let hostWatchEnvironment: [String: String]
    @ObservationIgnored private let activePollInterval: Duration
    @ObservationIgnored private let idleFallbackInterval: Duration
    @ObservationIgnored let recoveryConcurrencyPolicy: RecoveryConcurrencyPolicy
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var recoveryWorkerTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var waveformTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var activePollTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var idleFallbackTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var watcherDebounceTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var directoryWatchers: [DirectoryWatcher] = []
    @ObservationIgnored private var busyObserversBound = false
    @ObservationIgnored private var lastReportedUpdateBusy: Bool?
    @ObservationIgnored private var monitoringStarted = false
    @ObservationIgnored private var shuttingDown = false
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var playbackDelegate: PlaybackAudioDelegate?
    @ObservationIgnored private nonisolated(unsafe) var playbackTask: Task<Void, Never>?
    @ObservationIgnored private var polling = false
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var libraryLoaded = false
    @ObservationIgnored private var onboardingReviewed = false
    @ObservationIgnored private var notifiedCompletedSessionIDs: Set<String> = []
    @ObservationIgnored private(set) var pollCount = 0

    init(liveCaptions: LiveCaptionModel = LiveCaptionModel(), files: LibraryFiles = LibraryFiles(),
         defaults: UserDefaults = .standard,
         transcription: TranscriptionModel = TranscriptionModel(),
         hostWatchEnvironment: [String: String] = ProcessInfo.processInfo.environment,
         activePollInterval: Duration = .milliseconds(500),
         idleFallbackInterval: Duration = .seconds(30),
         recoveryConcurrencyPolicy: RecoveryConcurrencyPolicy = .concurrentLowPriority,
         discoverRecoveries: @escaping @Sendable ([String]) async -> [RecoveryDirectoryEntry] = { directories in
             await Task.detached(priority: .utility) {
                 RecordingRecovery.discover(in: directories)
             }.value
         },
         inspectRecovery: @escaping @Sendable (String, SessionSnapshot) async -> Result<RecoveryInspection?, Error> = { path, raw in
             await Task.detached(priority: .utility) {
                 var entryStat = Darwin.stat()
                 if Darwin.lstat(path, &entryStat) != 0 {
                     let err = errno
                     if err == ENOENT || err == ENOTDIR {
                         return .success(nil)
                     }
                 }
                 if RecordingRecovery.isLocked(directory: path) {
                     return .success(RecoveryInspection(directory: path, snapshot: raw, audioFrames: 0, timelineFrames: 0, locked: true))
                 }
                 return Result { try RecordingRecovery.inspect(directory: path) }
             }.value
         },
         runRecordingCommand: @escaping @Sendable ([String]) async throws -> SessionSnapshot? = RecordingClient.defaultCommand) {
        self.liveCaptions = liveCaptions
        self.transcription = transcription
        self.discoverRecoveries = discoverRecoveries
        self.inspectRecovery = inspectRecovery
        self.runRecordingCommand = runRecordingCommand
        self.files = files
        self.defaults = defaults
        self.hostWatchEnvironment = hostWatchEnvironment
        self.activePollInterval = activePollInterval
        self.idleFallbackInterval = idleFallbackInterval
        self.recoveryConcurrencyPolicy = recoveryConcurrencyPolicy
        panelPinned = defaults.object(forKey: "recordingPanelPinned") as? Bool ?? true
        outputDirectory = defaults.string(forKey: "outputDirectory")
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("MeetingTape").path
        keepRaw = defaults.bool(forKey: "keepRaw")
        migrateLegacyRecoveryPreferences()
        self.transcription.onStateChange = { [weak self] in self?.notifyUpdateBusyIfChanged() }
        self.liveCaptions.onInstallingLocalChange = { [weak self] in self?.notifyUpdateBusyIfChanged() }
        self.liveCaptions.onSessionJobsChange = { [weak self] in self?.scheduleNextRecovery() }
    }

    deinit {
        playbackTask?.cancel()
        waveformTask?.cancel()
        activePollTask?.cancel()
        idleFallbackTask?.cancel()
        watcherDebounceTask?.cancel()
        for watcher in directoryWatchers { watcher.cancel() }
    }

    var active: Bool {
        guard let state = snapshot?.state else { return false }
        return Self.isLiveState(state)
    }

    var primaryRecordAction: PrimaryRecordAction {
        if installingUpdate { return .busy(label: "正在安装更新") }
        if let operation { return .busy(label: operation) }
        if let snapshot {
            switch snapshot.state {
            case .starting: return .busy(label: "正在准备录音")
            case .stopping, .finalizing: return .busy(label: "正在保存录音")
            case .recording, .interrupted: return .showPanel(elapsed: snapshot.elapsedSeconds)
            case .completed, .failed: break
            }
        }
        return .start
    }

    var panelVisible: Bool { active || operation != nil || interruptedAlert != nil }
    var canStart: Bool { primaryRecordAction.canStart }
    var hasActiveRecovery: Bool { pendingRecoveries.contains { $0.status.isPendingWork } }
    var isRecoveringInBackground: Bool { pendingRecoveries.contains { $0.status == .recovering } }
    var updateBusy: Bool {
        !recordingStatusLoaded || active || operation != nil || hasActiveRecovery
            || transcription.updateBusy || minutes.busy || liveCaptions.installingLocal
    }

    func readyForUpdateExit() async -> Bool {
        guard await transcription.refresh(), !updateBusy else { return false }
        do {
            let current = try await runRecordingCommand(["status", "--json"])
            return !(current.map { Self.isLiveState($0.state) } ?? false) && !updateBusy
        } catch { return false }
    }

    var canStop: Bool { active && operation == nil && snapshot?.state != .finalizing && snapshot?.state != .stopping }
    var selected: RecordingItem? { library.selected }
    var visibleRecords: [RecordingItem] { library.visibleRecords }

    func flushPersistence() async {
        await saveTask?.value
    }
    var statusText: String {
        if let operation { return operation }
        switch snapshot?.state {
        case .interrupted: return "音源中断，正在重连"
        case .finalizing, .stopping: return "正在保存"
        case .starting: return "正在准备录音"
        default: return active ? "正在录音" : "准备就绪"
        }
    }

    var latestIgnoredRecoveryPath: String? {
        ignoredRecoveryPaths().last { FileManager.default.fileExists(atPath: $0) }
    }

    func launch() {
        _ = minutes
        bindBusyObservers()
        transcription.launch()
        Task {
            do { records = try await files.load() }
            catch { libraryReadOnly = true; errorMessage = "无法读取资料库索引，原文件已保留。\n\(error.localizedDescription)" }
            await refreshLibrary()
            libraryLoaded = true
            if selectedID == nil, let first = records.sorted(by: { $0.date > $1.date }).first { select(first.id) }
            monitoringStarted = true
            await poll()
            await scanPendingRecoveries()
            startDirectoryWatchers()
            updateMonitoringMode()
        }
    }

    func stopMonitoring() {
        monitoringStarted = false
        activePollTask?.cancel(); activePollTask = nil
        idleFallbackTask?.cancel(); idleFallbackTask = nil
        watcherDebounceTask?.cancel(); watcherDebounceTask = nil
        for watcher in directoryWatchers { watcher.cancel() }
        directoryWatchers.removeAll()
        transcription.stopMonitoring()
    }

    func notifyUpdateBusyIfChanged() {
        let current = updateBusy
        guard lastReportedUpdateBusy != current else { return }
        lastReportedUpdateBusy = current
        onUpdateBusyChange?()
    }

    func handleApplicationDidBecomeActive() {
        guard transcription.stateLoaded else { return }
        transcription.refreshCredentialStatus()
    }

    func bindBusyObservers() {
        guard !busyObserversBound else { return }
        busyObserversBound = true
        transcription.onStateChange = { [weak self] in self?.notifyUpdateBusyIfChanged() }
        liveCaptions.onInstallingLocalChange = { [weak self] in self?.notifyUpdateBusyIfChanged() }
        liveCaptions.onSessionJobsChange = { [weak self] in self?.scheduleNextRecovery() }
        minutes.onBusyChange = { [weak self] in self?.notifyUpdateBusyIfChanged() }
    }

    private func startDirectoryWatchers() {
        for watcher in directoryWatchers { watcher.cancel() }
        directoryWatchers.removeAll()
        guard let paths = try? HostPaths(environment: hostWatchEnvironment) else { return }
        let directories = [paths.directory, paths.transportDirectory]
        for dir in directories {
            let watcher = DirectoryWatcher(directory: dir, onChange: { [weak self] in
                Task { @MainActor [weak self] in self?.handleDirectoryChange() }
            })
            directoryWatchers.append(watcher)
        }
    }

    private func handleDirectoryChange() {
        guard monitoringStarted else { return }
        watcherDebounceTask?.cancel()
        watcherDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, let self, self.monitoringStarted else { return }
            await self.poll()
            self.updateMonitoringMode()
        }
    }

    private func updateMonitoringMode() {
        guard monitoringStarted else { return }
        if active {
            idleFallbackTask?.cancel(); idleFallbackTask = nil
            if activePollTask == nil {
                let interval = activePollInterval
                activePollTask = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: interval)
                        guard !Task.isCancelled, let self else { return }
                        await self.poll()
                        if !self.active {
                            self.updateMonitoringMode()
                            return
                        }
                    }
                }
            }
        } else {
            activePollTask?.cancel(); activePollTask = nil
            if directoryWatchers.isEmpty { startDirectoryWatchers() }
            if idleFallbackTask == nil {
                let interval = idleFallbackInterval
                idleFallbackTask = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: interval)
                        guard !Task.isCancelled, let self else { return }
                        if self.active {
                            self.updateMonitoringMode()
                            return
                        }
                        if self.directoryWatchers.isEmpty { self.startDirectoryWatchers() }
                        await self.poll()
                        self.updateMonitoringMode()
                    }
                }
            }
        }
    }

    func persist() {
        guard !libraryReadOnly else { return }
        let previous = saveTask
        let items = records
        saveTask = Task {
            await previous?.value
            do { try await files.save(items) }
            catch { libraryReadOnly = true; errorMessage = "资料库变更未保存：\(error.localizedDescription)"; onChange?() }
        }
    }

    @discardableResult func flush(preserveTranslations: Bool = false) async -> Bool {
        shuttingDown = true
        onboardingPlayback.stop()
        await recoveryWorkerTask?.value
        await saveTask?.value
        _ = minutes.prepareForExit(preserve: preserveTranslations)
        let captionsSaved = await liveCaptions.shutdown(preserveTranslations: preserveTranslations)
        let minutesSaved = await minutes.finish(preserve: preserveTranslations)
        if !captionsSaved { errorMessage = liveCaptions.message; onChange?() }
        if !minutesSaved { errorMessage = "纪要执行记录未能保存，请重试后退出。"; onChange?() }
        let saved = captionsSaved && minutesSaved
        if !saved { resumeAfterCancelledExit() }
        return saved
    }

    func resumeAfterCancelledExit() {
        shuttingDown = false
        minutes.resumeAfterCancelledExit()
        scheduleNextRecovery()
    }

    func refreshLibrary(autoSelectIfEmpty: Bool = true) async {
        let directories = allRecordingDirectories()
        do {
            let snapshots = try await files.discover(in: directories)
            let existingIDs = Set(records.map(\.id))
            var discovered: [RecordingItem] = []
            var seenIDs = existingIDs
            for value in snapshots {
                guard let path = value.outputPath, seenIDs.insert(path).inserted else { continue }
                discovered.append(RecordingItem(snapshot: value, title: defaultTitle(for: value)))
            }
            library.appendMissing(discovered)
            if let alert = interruptedAlert, alert.disposition == .checking,
               records.contains(where: { $0.snapshot.sessionID == alert.sessionID }) {
                resolveCheckingInterruptedAlert(for: alert.sessionID)
            }
            if autoSelectIfEmpty, selectedID == nil, let first = records.sorted(by: { $0.date > $1.date }).first { select(first.id) }
            persist()
        } catch { errorMessage = "无法读取录音文件夹：\(error.localizedDescription)" }
    }

    func poll() async {
        guard operation == nil, !polling else { return }
        polling = true
        pollCount += 1
        let requestedRevision = revision
        defer { polling = false }
        do {
            let raw = try await runRecordingCommand(["status", "--json"])
            guard requestedRevision == revision, operation == nil else { return }
            recordingStatusLoaded = true
            let previous = snapshot
            let previousCheckingAlert = (interruptedAlert?.disposition == .checking) ? interruptedAlert : nil
            let nextActive = (raw.map { Self.isLiveState($0.state) } ?? false) ? raw : nil

            if let previous, previous.sessionID != nextActive?.sessionID {
                if let raw, raw.state == .failed, raw.sessionID == previous.sessionID {
                    let savedTitle = activeTitle
                    rememberSessionTitle(savedTitle, for: previous.sessionID)
                    if snapshot != nil { snapshot = nil }
                    liveCaptions.observe(raw)
                    await handleFailedSnapshot(raw, wasActive: true, activeSessionTitle: savedTitle)
                    guard requestedRevision == revision, operation == nil else { return }
                } else if let raw, raw.state == .completed, raw.sessionID == previous.sessionID {
                    if snapshot != nil { snapshot = nil }
                    liveCaptions.observe(raw)
                    try acceptCompleted(raw)
                } else {
                    await refreshLibrary()
                    guard requestedRevision == revision, operation == nil else { return }
                    liveCaptions.observe(records.first { $0.snapshot.sessionID == previous.sessionID }?.snapshot)
                    if snapshot != nextActive { snapshot = nextActive }
                    if let raw, raw.state == .failed {
                        await handleFailedSnapshot(raw, wasActive: false, activeSessionTitle: nil)
                        guard requestedRevision == revision, operation == nil else { return }
                    }
                }
            } else {
                if snapshot != nextActive { snapshot = nextActive }
                if let raw, raw.state == .completed {
                    try acceptCompleted(raw)
                } else if let raw, raw.state == .failed {
                    await handleFailedSnapshot(raw, wasActive: false, activeSessionTitle: nil)
                    guard requestedRevision == revision, operation == nil else { return }
                }
            }

            if active && showingOnboarding { finishOnboarding() }

            if let current = snapshot {
                if current.sessionID != previous?.sessionID {
                    activeTitle = defaultTitle(for: current)
                    interruptedAlert = nil
                }
                liveCaptions.observe(current)
                rememberDirectory(URL(fileURLWithPath: current.recoveryPath).deletingLastPathComponent().path)
                stopPlayback()
                let level = max(current.systemLevel ?? 0, current.microphoneLevel ?? 0)
                liveLevels.removeFirst(); liveLevels.append(meterHeight(level))
            } else if previous == nil, raw == nil {
                liveCaptions.observe(nil)
            }

            if let checkingAlert = previousCheckingAlert,
               raw?.sessionID != checkingAlert.sessionID {
                await reconcileCheckingInterruptedAlert(
                    checkingAlert,
                    expectedRevision: requestedRevision,
                    allowAlertMutation: snapshot == nil
                )
                guard requestedRevision == revision, operation == nil else { return }
            }

            if libraryLoaded && !onboardingReviewed {
                onboardingReviewed = true
                if !records.isEmpty {
                    defaults.set(true, forKey: "onboardingCompleted")
                } else if snapshot == nil && pendingRecoveries.isEmpty && !libraryReadOnly && !defaults.bool(forKey: "onboardingCompleted") {
                    showingOnboarding = true
                }
            }

            if let alert = interruptedAlert, alert.disposition == .checking {
                if records.contains(where: { $0.snapshot.sessionID == alert.sessionID }) {
                    resolveCheckingInterruptedAlert(for: alert.sessionID)
                } else if let pending = pendingRecoveries.first(where: { $0.sessionID == alert.sessionID }) {
                    resolveCheckingInterruptedAlert(for: alert.sessionID, recoveryPath: pending.recoveryPath)
                }
            }

            scheduleNextRecovery()
            updateMonitoringMode()
            onChange?()
        } catch {
            guard requestedRevision == revision else { return }
            errorMessage = "无法读取录音状态：\(error.localizedDescription)"
            updateMonitoringMode()
            onChange?()
        }
    }

    @discardableResult
    private func enqueuePendingRecovery(
        sessionID: String,
        recoveryPath: String,
        startedAt: String,
        committedSeconds: Double,
        title: String,
        status: PendingRecoveryStatus,
        failureReason: String?,
        allowIgnored: Bool
    ) -> Bool {
        let path = Self.standardizedPath(recoveryPath)
        guard !path.isEmpty else { return false }
        let activePath = snapshot.map { Self.standardizedPath($0.recoveryPath) }
        if path == activePath || (!sessionID.isEmpty && snapshot?.sessionID == sessionID) { return false }
        if !sessionID.isEmpty && records.contains(where: { $0.snapshot.sessionID == sessionID }) {
            resolveCheckingInterruptedAlert(for: sessionID, recoveryPath: path)
            return false
        }
        if !allowIgnored && isRecoveryIgnored(path: path, sessionID: sessionID) { return false }
        if pendingRecoveries.contains(where: { $0.recoveryPath == path || (!sessionID.isEmpty && $0.sessionID == sessionID) }) {
            resolveCheckingInterruptedAlert(for: sessionID, recoveryPath: path)
            return false
        }
        let resolvedStatus: PendingRecoveryStatus = (status == .queued && shouldYieldRecovery) ? .waitingForRecordingToFinish : status
        let item = PendingRecovery(
            sessionID: sessionID,
            recoveryPath: path,
            startedAt: startedAt,
            committedSeconds: committedSeconds,
            title: title,
            status: resolvedStatus,
            failureReason: failureReason,
            activeAttemptID: nil
        )
        pendingRecoveries.append(item)
        pendingRecoveries.sort { $0.date > $1.date }
        resolveCheckingInterruptedAlert(for: sessionID, recoveryPath: path)
        return true
    }

    private func resolveCheckingInterruptedAlert(
        for sessionID: String,
        recoveryPath: String? = nil,
        disposition: InterruptedRecoveryDisposition = .hasCommittedAudio,
        hasCommittedAudio: Bool = true,
        cleanupNote: String? = nil
    ) {
        guard !sessionID.isEmpty,
              let alert = interruptedAlert,
              alert.sessionID == sessionID,
              alert.disposition == .checking else { return }
        let resolvedPath = recoveryPath.map(Self.standardizedPath).flatMap { $0.isEmpty ? nil : $0 } ?? alert.recoveryPath
        interruptedAlert = InterruptedSessionAlert(
            sessionID: alert.sessionID,
            title: alert.title,
            reason: alert.reason,
            hasCommittedAudio: hasCommittedAudio,
            recoveryPath: resolvedPath,
            disposition: disposition,
            cleanupNote: cleanupNote ?? alert.cleanupNote
        )
    }

    private func updateInterruptedAlertIfCurrent(
        sessionID: String,
        expectedRevision: Int,
        title: String,
        reason: String,
        hasCommittedAudio: Bool,
        recoveryPath: String,
        disposition: InterruptedRecoveryDisposition,
        cleanupNote: String? = nil
    ) {
        guard revision == expectedRevision,
              !active,
              operation == nil,
              interruptedAlert?.sessionID == sessionID else { return }
        interruptedAlert = InterruptedSessionAlert(
            sessionID: sessionID,
            title: title,
            reason: reason,
            hasCommittedAudio: hasCommittedAudio,
            recoveryPath: recoveryPath,
            disposition: disposition,
            cleanupNote: cleanupNote
        )
    }

    func scanPendingRecoveries() async {
        let directories = allRecordingDirectories()
        let entries = await discoverRecoveries(directories)
        let env = hostWatchEnvironment
        var changed = false

        for entry in entries {
            let path = Self.standardizedPath(entry.directory)
            guard !path.isEmpty else { continue }
            let activePath = snapshot.map { Self.standardizedPath($0.recoveryPath) }
            if path == activePath || pendingRecoveries.contains(where: { $0.recoveryPath == path }) { continue }
            switch entry {
            case .valid(let inspection):
                guard !inspection.locked else { continue }
                let snap = inspection.snapshot
                if isRecoveryIgnored(path: path, sessionID: snap.sessionID) { continue }
                if snapshot?.sessionID == snap.sessionID { continue }
                if records.contains(where: { $0.snapshot.sessionID == snap.sessionID }) { continue }
                if pendingRecoveries.contains(where: { $0.sessionID == snap.sessionID }) { continue }
                if inspection.isEmpty {
                    if liveCaptions.hasActiveJob(for: snap.sessionID) { continue }
                    let cleanupResult: Result<HostTransport.EmptyRecoveryCleanupResult, Error> = await Task.detached(priority: .utility) {
                        Result {
                            let paths = try HostPaths(environment: env)
                            return try HostTransport.removeEmptyRecoveryDetailed(directory: path, paths: paths)
                        }
                    }.value
                    switch cleanupResult {
                    case .success(let result) where result.removedDirectory:
                        clearSessionTitle(for: snap.sessionID)
                        if let cacheError = result.cacheClearError {
                            errorMessage = "无法清除上次失败会话缓存：\(cacheError)"
                        }
                        resolveCheckingInterruptedAlert(
                            for: snap.sessionID,
                            recoveryPath: path,
                            disposition: .emptyCleaned,
                            hasCommittedAudio: false,
                            cleanupNote: result.cacheClearError.map { "会话状态缓存未能清除（\($0)），稍后将自动重试。" }
                        )
                    case .success:
                        resolveCheckingInterruptedAlert(
                            for: snap.sessionID,
                            recoveryPath: path,
                            disposition: .emptyRetained,
                            hasCommittedAudio: false
                        )
                    case .failure(let error):
                        errorMessage = "无法清理空恢复目录：\(error.localizedDescription)"
                        resolveCheckingInterruptedAlert(
                            for: snap.sessionID,
                            recoveryPath: path,
                            disposition: .emptyRetained,
                            hasCommittedAudio: false,
                            cleanupNote: error.localizedDescription
                        )
                    }
                    continue
                }
                if enqueuePendingRecovery(
                    sessionID: snap.sessionID,
                    recoveryPath: path,
                    startedAt: snap.startedAt,
                    committedSeconds: Double(inspection.timelineFrames) / 48_000.0,
                    title: defaultTitle(for: snap),
                    status: .queued,
                    failureReason: snap.failureReason,
                    allowIgnored: false
                ) {
                    changed = true
                }
            case .unreadable(let directory, let error):
                if isRecoveryIgnored(path: path, sessionID: nil) { continue }
                if enqueuePendingRecovery(
                    sessionID: URL(fileURLWithPath: directory).lastPathComponent,
                    recoveryPath: path,
                    startedAt: ISO8601Timestamp.string(from: Date()),
                    committedSeconds: 0,
                    title: "未完成的录音",
                    status: .failed(error),
                    failureReason: error,
                    allowIgnored: false
                ) {
                    changed = true
                }
            }
        }
        if changed {
            scheduleNextRecovery()
        }
    }

    private func handleFailedSnapshot(_ raw: SessionSnapshot, wasActive: Bool, activeSessionTitle: String?) async {
        let path = Self.standardizedPath(raw.recoveryPath)
        let title = activeSessionTitle ?? defaultTitle(for: raw)
        let reason = raw.failureReason ?? "录音会话意外中断"

        if !wasActive {
            guard !path.isEmpty else { return }
            if isRecoveryIgnored(path: path, sessionID: raw.sessionID) { return }
            if records.contains(where: { $0.snapshot.sessionID == raw.sessionID }) {
                resolveCheckingInterruptedAlert(for: raw.sessionID, recoveryPath: path)
                return
            }
            if pendingRecoveries.contains(where: { $0.recoveryPath == path || $0.sessionID == raw.sessionID }) {
                resolveCheckingInterruptedAlert(for: raw.sessionID, recoveryPath: path)
                return
            }
        }

        if !path.isEmpty {
            rememberDirectory(URL(fileURLWithPath: path).deletingLastPathComponent().path)
        }

        let alertRevision = revision
        if wasActive {
            interruptedAlert = InterruptedSessionAlert(
                sessionID: raw.sessionID,
                title: title,
                reason: reason,
                hasCommittedAudio: raw.committedSeconds > 0,
                recoveryPath: path,
                disposition: .checking
            )
            panelExpanded = true
        }

        let env = hostWatchEnvironment
        guard !path.isEmpty else {
            let cacheError: String? = await Task.detached(priority: .utility) {
                do {
                    let paths = try HostPaths(environment: env)
                    try HostTransport.clearFailedCache(sessionID: raw.sessionID, paths: paths)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            if let cacheError {
                errorMessage = "无法清除上次失败会话缓存：\(cacheError)"
            } else if errorMessage?.hasPrefix("无法清除上次失败会话缓存：") == true {
                errorMessage = nil
            }
            updateInterruptedAlertIfCurrent(
                sessionID: raw.sessionID,
                expectedRevision: alertRevision,
                title: title,
                reason: reason,
                hasCommittedAudio: false,
                recoveryPath: path,
                disposition: .emptyCleaned,
                cleanupNote: cacheError.map { "会话状态缓存未能清除（\($0)），稍后将自动重试。" }
            )
            return
        }

        let inspectionResult = await inspectRecovery(path, raw)

        switch inspectionResult {
        case .success(nil):
            if !records.contains(where: { $0.snapshot.sessionID == raw.sessionID }) {
                await refreshLibrary(autoSelectIfEmpty: false)
                guard revision == alertRevision, operation == nil else { return }
            }
            let cacheError: String? = await Task.detached(priority: .utility) {
                do {
                    let paths = try HostPaths(environment: env)
                    try HostTransport.clearFailedCache(sessionID: raw.sessionID, paths: paths)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            guard revision == alertRevision, operation == nil else { return }
            if let cacheError {
                errorMessage = "无法清除上次失败会话缓存：\(cacheError)"
            } else if errorMessage?.hasPrefix("无法清除上次失败会话缓存：") == true {
                errorMessage = nil
            }
            if let record = records.first(where: { $0.snapshot.sessionID == raw.sessionID }) {
                notifyRecordingCompletedIfNeeded(record.snapshot)
                clearSessionTitle(for: raw.sessionID)
                updateInterruptedAlertIfCurrent(
                    sessionID: raw.sessionID,
                    expectedRevision: alertRevision,
                    title: title,
                    reason: reason,
                    hasCommittedAudio: true,
                    recoveryPath: path,
                    disposition: .hasCommittedAudio
                )
            } else {
                clearSessionTitle(for: raw.sessionID)
                updateInterruptedAlertIfCurrent(
                    sessionID: raw.sessionID,
                    expectedRevision: alertRevision,
                    title: title,
                    reason: reason,
                    hasCommittedAudio: false,
                    recoveryPath: path,
                    disposition: raw.committedSeconds > 0 ? .materialsMissing : .emptyCleaned,
                    cleanupNote: cacheError.map { "会话状态缓存未能清除（\($0)），稍后将自动重试。" }
                )
            }
        case .success(let inspection?):
            if !wasActive && isRecoveryIgnored(path: inspection.directory, sessionID: inspection.snapshot.sessionID) {
                return
            }
            if inspection.locked { return }
            if inspection.isEmpty {
                await cleanupEmptyRecovery(
                    sessionID: raw.sessionID,
                    path: path,
                    title: title,
                    reason: reason,
                    expectedRevision: alertRevision,
                    allowAlertMutation: true
                )
                return
            }
            _ = enqueuePendingRecovery(
                sessionID: raw.sessionID,
                recoveryPath: path,
                startedAt: inspection.snapshot.startedAt,
                committedSeconds: Double(inspection.timelineFrames) / 48_000.0,
                title: title,
                status: .queued,
                failureReason: reason,
                allowIgnored: wasActive
            )
            updateInterruptedAlertIfCurrent(
                sessionID: raw.sessionID,
                expectedRevision: alertRevision,
                title: title,
                reason: reason,
                hasCommittedAudio: true,
                recoveryPath: path,
                disposition: .hasCommittedAudio
            )
            scheduleNextRecovery()
        case .failure(let error):
            _ = enqueuePendingRecovery(
                sessionID: raw.sessionID,
                recoveryPath: path,
                startedAt: raw.startedAt,
                committedSeconds: raw.committedSeconds,
                title: title,
                status: .failed(error.localizedDescription),
                failureReason: reason,
                allowIgnored: wasActive
            )
            updateInterruptedAlertIfCurrent(
                sessionID: raw.sessionID,
                expectedRevision: alertRevision,
                title: title,
                reason: reason,
                hasCommittedAudio: true,
                recoveryPath: path,
                disposition: .hasCommittedAudio
            )
        }
    }

    private func cleanupEmptyRecovery(
        sessionID: String,
        path: String,
        title: String,
        reason: String,
        expectedRevision: Int,
        allowAlertMutation: Bool
    ) async {
        if liveCaptions.hasActiveJob(for: sessionID) { return }
        let env = hostWatchEnvironment
        let cleanupResult: Result<HostTransport.EmptyRecoveryCleanupResult, Error> = await Task.detached(priority: .utility) {
            Result {
                let paths = try HostPaths(environment: env)
                return try HostTransport.removeEmptyRecoveryDetailed(directory: path, paths: paths)
            }
        }.value
        switch cleanupResult {
        case .success(let result) where result.removedDirectory:
            clearSessionTitle(for: sessionID)
            if let cacheError = result.cacheClearError, revision == expectedRevision, operation == nil {
                errorMessage = "无法清除上次失败会话缓存：\(cacheError)"
            }
            if allowAlertMutation {
                updateInterruptedAlertIfCurrent(
                    sessionID: sessionID,
                    expectedRevision: expectedRevision,
                    title: title,
                    reason: reason,
                    hasCommittedAudio: false,
                    recoveryPath: path,
                    disposition: .emptyCleaned,
                    cleanupNote: result.cacheClearError.map { "会话状态缓存未能清除（\($0)），稍后将自动重试。" }
                )
            }
        case .success:
            if allowAlertMutation {
                updateInterruptedAlertIfCurrent(
                    sessionID: sessionID,
                    expectedRevision: expectedRevision,
                    title: title,
                    reason: reason,
                    hasCommittedAudio: false,
                    recoveryPath: path,
                    disposition: .emptyRetained
                )
            }
        case .failure(let error):
            if revision == expectedRevision, operation == nil {
                errorMessage = "无法清理空恢复目录：\(error.localizedDescription)"
            }
            if allowAlertMutation {
                updateInterruptedAlertIfCurrent(
                    sessionID: sessionID,
                    expectedRevision: expectedRevision,
                    title: title,
                    reason: reason,
                    hasCommittedAudio: false,
                    recoveryPath: path,
                    disposition: .emptyRetained,
                    cleanupNote: error.localizedDescription
                )
            }
        }
    }

    private func reconcileCheckingInterruptedAlert(
        _ alert: InterruptedSessionAlert,
        expectedRevision: Int,
        allowAlertMutation: Bool
    ) async {
        guard revision == expectedRevision, operation == nil else { return }
        let path = Self.standardizedPath(alert.recoveryPath)

        if let record = records.first(where: { $0.snapshot.sessionID == alert.sessionID }) {
            notifyRecordingCompletedIfNeeded(record.snapshot)
            clearSessionTitle(for: alert.sessionID)
            if allowAlertMutation {
                resolveCheckingInterruptedAlert(for: alert.sessionID, recoveryPath: path)
            }
            return
        }
        if let pending = pendingRecoveries.first(where: { $0.sessionID == alert.sessionID || (!path.isEmpty && $0.recoveryPath == path) }) {
            if allowAlertMutation {
                resolveCheckingInterruptedAlert(for: alert.sessionID, recoveryPath: pending.recoveryPath)
            }
            return
        }
        if allowAlertMutation {
            guard !active, interruptedAlert == alert else { return }
        }

        await refreshLibrary(autoSelectIfEmpty: false)
        guard revision == expectedRevision, operation == nil else { return }

        if let record = records.first(where: { $0.snapshot.sessionID == alert.sessionID }) {
            notifyRecordingCompletedIfNeeded(record.snapshot)
            clearSessionTitle(for: alert.sessionID)
            if allowAlertMutation {
                resolveCheckingInterruptedAlert(for: alert.sessionID, recoveryPath: path)
            }
            return
        }
        if let pending = pendingRecoveries.first(where: { $0.sessionID == alert.sessionID || (!path.isEmpty && $0.recoveryPath == path) }) {
            if allowAlertMutation {
                resolveCheckingInterruptedAlert(for: alert.sessionID, recoveryPath: pending.recoveryPath)
            }
            return
        }
        if allowAlertMutation {
            guard !active, interruptedAlert == alert else { return }
        }

        let env = hostWatchEnvironment
        guard !path.isEmpty else {
            let cacheError: String? = await Task.detached(priority: .utility) {
                do {
                    let paths = try HostPaths(environment: env)
                    try HostTransport.clearFailedCache(sessionID: alert.sessionID, paths: paths)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            guard revision == expectedRevision, operation == nil else { return }
            if let cacheError {
                errorMessage = "无法清除上次失败会话缓存：\(cacheError)"
            } else if errorMessage?.hasPrefix("无法清除上次失败会话缓存：") == true {
                errorMessage = nil
            }
            clearSessionTitle(for: alert.sessionID)
            if allowAlertMutation {
                updateInterruptedAlertIfCurrent(
                    sessionID: alert.sessionID,
                    expectedRevision: expectedRevision,
                    title: alert.title,
                    reason: alert.reason,
                    hasCommittedAudio: false,
                    recoveryPath: path,
                    disposition: alert.hasCommittedAudio ? .materialsMissing : .emptyCleaned,
                    cleanupNote: cacheError.map { "会话状态缓存未能清除（\($0)），稍后将自动重试。" }
                )
            }
            return
        }

        var fallback = SessionSnapshot(sessionID: alert.sessionID, recoveryPath: path)
        fallback.state = .failed
        fallback.failureReason = alert.reason
        let inspectionResult = await inspectRecovery(path, fallback)
        guard revision == expectedRevision, operation == nil else { return }

        if let record = records.first(where: { $0.snapshot.sessionID == alert.sessionID }) {
            notifyRecordingCompletedIfNeeded(record.snapshot)
            clearSessionTitle(for: alert.sessionID)
            if allowAlertMutation {
                resolveCheckingInterruptedAlert(for: alert.sessionID, recoveryPath: path)
            }
            return
        }
        if let pending = pendingRecoveries.first(where: { $0.sessionID == alert.sessionID || $0.recoveryPath == path }) {
            if allowAlertMutation {
                resolveCheckingInterruptedAlert(for: alert.sessionID, recoveryPath: pending.recoveryPath)
            }
            return
        }
        if allowAlertMutation {
            guard !active, interruptedAlert == alert else { return }
        }

        switch inspectionResult {
        case .success(nil):
            await refreshLibrary(autoSelectIfEmpty: false)
            guard revision == expectedRevision, operation == nil else { return }
            if let record = records.first(where: { $0.snapshot.sessionID == alert.sessionID }) {
                notifyRecordingCompletedIfNeeded(record.snapshot)
                clearSessionTitle(for: alert.sessionID)
                if allowAlertMutation {
                    resolveCheckingInterruptedAlert(for: alert.sessionID, recoveryPath: path)
                }
                return
            }
            let cacheError: String? = await Task.detached(priority: .utility) {
                do {
                    let paths = try HostPaths(environment: env)
                    try HostTransport.clearFailedCache(sessionID: alert.sessionID, paths: paths)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            guard revision == expectedRevision, operation == nil else { return }
            if let cacheError {
                errorMessage = "无法清除上次失败会话缓存：\(cacheError)"
            } else if errorMessage?.hasPrefix("无法清除上次失败会话缓存：") == true {
                errorMessage = nil
            }
            clearSessionTitle(for: alert.sessionID)
            if allowAlertMutation {
                updateInterruptedAlertIfCurrent(
                    sessionID: alert.sessionID,
                    expectedRevision: expectedRevision,
                    title: alert.title,
                    reason: alert.reason,
                    hasCommittedAudio: false,
                    recoveryPath: path,
                    disposition: alert.hasCommittedAudio ? .materialsMissing : .emptyCleaned,
                    cleanupNote: cacheError.map { "会话状态缓存未能清除（\($0)），稍后将自动重试。" }
                )
            }
        case .success(let inspection?):
            if inspection.locked { return }
            if inspection.isEmpty {
                await cleanupEmptyRecovery(
                    sessionID: alert.sessionID,
                    path: path,
                    title: alert.title,
                    reason: alert.reason,
                    expectedRevision: expectedRevision,
                    allowAlertMutation: allowAlertMutation
                )
                return
            }
            _ = enqueuePendingRecovery(
                sessionID: alert.sessionID,
                recoveryPath: path,
                startedAt: inspection.snapshot.startedAt,
                committedSeconds: Double(inspection.timelineFrames) / 48_000.0,
                title: alert.title,
                status: .queued,
                failureReason: alert.reason,
                allowIgnored: true
            )
            if allowAlertMutation {
                updateInterruptedAlertIfCurrent(
                    sessionID: alert.sessionID,
                    expectedRevision: expectedRevision,
                    title: alert.title,
                    reason: alert.reason,
                    hasCommittedAudio: true,
                    recoveryPath: path,
                    disposition: .hasCommittedAudio
                )
            }
            scheduleNextRecovery()
        case .failure(let error):
            _ = enqueuePendingRecovery(
                sessionID: alert.sessionID,
                recoveryPath: path,
                startedAt: ISO8601Timestamp.string(from: Date()),
                committedSeconds: 0,
                title: alert.title,
                status: .failed(error.localizedDescription),
                failureReason: alert.reason,
                allowIgnored: true
            )
            if allowAlertMutation {
                updateInterruptedAlertIfCurrent(
                    sessionID: alert.sessionID,
                    expectedRevision: expectedRevision,
                    title: alert.title,
                    reason: alert.reason,
                    hasCommittedAudio: true,
                    recoveryPath: path,
                    disposition: .hasCommittedAudio
                )
            }
        }
    }

    private var shouldYieldRecovery: Bool {
        recoveryConcurrencyPolicy == .yieldDuringActiveRecording && (active || operation != nil)
    }

    private func scheduleNextRecovery() {
        guard !shuttingDown else { return }
        if shouldYieldRecovery {
            for idx in pendingRecoveries.indices where pendingRecoveries[idx].status == .queued {
                pendingRecoveries[idx].status = .waitingForRecordingToFinish
            }
            return
        }
        for idx in pendingRecoveries.indices where pendingRecoveries[idx].status == .waitingForRecordingToFinish {
            pendingRecoveries[idx].status = .queued
        }
        guard recoveryWorkerTask == nil,
              pendingRecoveries.contains(where: { $0.status == .queued && !liveCaptions.hasActiveJob(for: $0.sessionID) }) else { return }
        recoveryWorkerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.recoveryWorkerTask = nil
                self.notifyUpdateBusyIfChanged()
                self.onChange?()
            }
            while !self.shuttingDown {
                if self.shouldYieldRecovery {
                    for idx in self.pendingRecoveries.indices where self.pendingRecoveries[idx].status == .queued {
                        self.pendingRecoveries[idx].status = .waitingForRecordingToFinish
                    }
                    break
                }
                guard let index = self.pendingRecoveries.firstIndex(where: {
                    $0.status == .queued && !self.liveCaptions.hasActiveJob(for: $0.sessionID)
                }) else { break }
                let attemptID = UUID()
                self.pendingRecoveries[index].status = .recovering
                self.pendingRecoveries[index].activeAttemptID = attemptID
                let item = self.pendingRecoveries[index]
                let destination = self.outputDirectory
                var settled = false
                defer {
                    if !settled,
                       let currentIdx = self.pendingRecoveries.firstIndex(where: { $0.id == item.id && $0.activeAttemptID == attemptID }) {
                        self.pendingRecoveries[currentIdx].activeAttemptID = nil
                        if self.pendingRecoveries[currentIdx].status == .recovering {
                            self.pendingRecoveries[currentIdx].status = self.shouldYieldRecovery ? .waitingForRecordingToFinish : .queued
                        }
                    }
                }
                do {
                    try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
                    guard let recovered = try await self.runRecordingCommand(["recover", item.recoveryPath, "--out", destination, "--json"]) else {
                        throw DesktopFailure(message: "未收到录音恢复结果。")
                    }
                    try self.acceptRecovered(recovered, title: item.title)
                    self.pendingRecoveries.removeAll { $0.id == item.id && $0.activeAttemptID == attemptID }
                    self.clearSessionTitle(for: recovered.sessionID)
                    settled = true
                } catch {
                    if let currentIdx = self.pendingRecoveries.firstIndex(where: { $0.id == item.id && $0.activeAttemptID == attemptID }) {
                        self.pendingRecoveries[currentIdx].activeAttemptID = nil
                        self.pendingRecoveries[currentIdx].status = .failed(error.localizedDescription)
                    }
                    settled = true
                }
            }
        }
    }

    func retryRecovery(_ id: String) {
        guard let idx = pendingRecoveries.firstIndex(where: { $0.id == id }) else { return }
        guard case .failed = pendingRecoveries[idx].status, pendingRecoveries[idx].activeAttemptID == nil else { return }
        pendingRecoveries[idx].status = shouldYieldRecovery ? .waitingForRecordingToFinish : .queued
        scheduleNextRecovery()
    }

    func dismissRecovery(_ id: String) {
        guard let idx = pendingRecoveries.firstIndex(where: { $0.id == id }) else { return }
        guard case .failed = pendingRecoveries[idx].status, pendingRecoveries[idx].activeAttemptID == nil else { return }
        let removed = pendingRecoveries.remove(at: idx)
        var ignored = ignoredRecoveryPaths()
        if !ignored.contains(removed.recoveryPath) {
            ignored.append(removed.recoveryPath)
            defaults.set(ignored, forKey: "ignoredRecoveryPaths")
        }
        if !removed.sessionID.isEmpty, !removed.sessionID.hasSuffix(".recovery") {
            var ignoredSessions = ignoredRecoverySessionIDs()
            if !ignoredSessions.contains(removed.sessionID) {
                ignoredSessions.append(removed.sessionID)
                defaults.set(ignoredSessions, forKey: "ignoredRecoverySessionIDs")
            }
        }
        clearSessionTitle(for: removed.sessionID)
    }

    func dismissInterruptedAlert() {
        interruptedAlert = nil
    }

    func waitForRecoveriesToSettle() async {
        while true {
            if let task = recoveryWorkerTask {
                await task.value
                continue
            }
            if let blocked = pendingRecoveries.first(where: { $0.status == .queued && liveCaptions.hasActiveJob(for: $0.sessionID) }) {
                await liveCaptions.waitForSessionJobs(for: blocked.sessionID)
                scheduleNextRecovery()
                continue
            }
            break
        }
    }

    func start() {
        guard canStart else { return }
        onboardingPlayback.stop()
        revision += 1; operation = "正在准备录音"; errorMessage = nil; savedMessage = nil
        interruptedAlert = nil
        stopPlayback(); panelExpanded = false; onChange?()
        let destination = outputDirectory
        let raw = keepRaw
        Task {
            do {
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                guard granted else { throw DesktopFailure(message: "请在系统设置的“隐私与安全性 → 麦克风”中允许 MeetingTape 使用麦克风。") }
                try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
                let value = try await runRecordingCommand(["start", "--out", destination, "--json"] + (raw ? ["--keep-raw"] : []))
                guard let value, value.state == .recording else { throw DesktopFailure(message: "录音尚未就绪。") }
                snapshot = value; activeTitle = defaultTitle(for: value)
                if showingOnboarding { finishOnboarding() }
                liveCaptions.observe(value, fromStart: true)
                rememberDirectory(destination)
            } catch { errorMessage = error.localizedDescription }
            operation = nil; onChange?()
            updateMonitoringMode()
            scheduleNextRecovery()
            await poll()
        }
    }

    func showOnboarding() {
        guard canStart else { return }
        stopPlayback()
        showingOnboarding = true
    }

    func finishOnboarding() {
        showingOnboarding = false
        defaults.set(true, forKey: "onboardingCompleted")
    }

    func stop() async -> Bool {
        guard canStop, let expected = snapshot?.sessionID else { return false }
        revision += 1; operation = "正在保存录音"; errorMessage = nil; onChange?()
        do {
            guard let value = try await runRecordingCommand(["stop", "--session", expected, "--json"]) else { throw DesktopFailure(message: "未收到录音保存结果。") }
            liveCaptions.observe(value)
            try acceptCompleted(value)
            clearSessionTitle(for: value.sessionID)
            snapshot = nil; operation = nil; savedMessage = libraryReadOnly ? "录音文件已保存；资料库整理信息未保存" : "已保存到资料库"
            scheduleNextRecovery()
            updateMonitoringMode(); onChange?()
            return true
        } catch {
            errorMessage = error.localizedDescription
            operation = nil; panelExpanded = true; onChange?()
            await poll()
            return false
        }
    }

    private func acceptCompleted(_ value: SessionSnapshot) throws {
        let path = try validateCompletedOutput(value)
        if !records.contains(where: { $0.id == path }) {
            let title = snapshot?.sessionID == value.sessionID ? activeTitle : defaultTitle(for: value)
            records.append(RecordingItem(snapshot: value, title: title))
            persist()
            notifyRecordingCompletedIfNeeded(value)
        }
        resolveCheckingInterruptedAlert(for: value.sessionID, recoveryPath: value.recoveryPath)
        rememberDirectory(URL(fileURLWithPath: path).deletingLastPathComponent().path)
        filter = "all"; query = ""; select(path)
    }

    /// Accepts a background-recovered recording WITHOUT hijacking active snapshot, activeTitle,
    /// selectedID, filter/query, or LiveCaptionModel.
    private func acceptRecovered(_ value: SessionSnapshot, title: String) throws {
        let path = try validateCompletedOutput(value)
        if !records.contains(where: { $0.id == path }) {
            records.append(RecordingItem(snapshot: value, title: title))
            persist()
        }
        resolveCheckingInterruptedAlert(for: value.sessionID, recoveryPath: value.recoveryPath)
        notifyRecordingCompletedIfNeeded(value)
        rememberDirectory(URL(fileURLWithPath: path).deletingLastPathComponent().path)
    }

    private func notifyRecordingCompletedIfNeeded(_ value: SessionSnapshot) {
        guard notifiedCompletedSessionIDs.insert(value.sessionID).inserted else { return }
        let completedAt = ISO8601Timestamp.date(from: value.startedAt).map { $0.addingTimeInterval(value.elapsedSeconds) } ?? .distantPast
        minutes.recordingCompleted(sessionID: value.sessionID, at: completedAt)
        transcription.notifyExternalChange()
    }

    private func validateCompletedOutput(_ value: SessionSnapshot) throws -> String {
        guard value.state == .completed, let path = value.outputPath,
              FileManager.default.isReadableFile(atPath: path),
              let size = try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber, size.intValue > 0 else {
            throw DesktopFailure(message: "录音文件未完成，恢复材料仍保留在 \(value.recoveryPath)")
        }
        return path
    }

    private func allRecordingDirectories() -> [String] {
        var directories = defaults.stringArray(forKey: "recordingDirectories") ?? []
        directories.append(outputDirectory)
        return Array(Set(directories))
    }

    private func rememberDirectory(_ path: String) {
        var directories = defaults.stringArray(forKey: "recordingDirectories") ?? []
        guard !directories.contains(path) else { return }
        directories.append(path); defaults.set(directories, forKey: "recordingDirectories")
    }

    private func rememberSessionTitle(_ title: String, for sessionID: String) {
        defaults.set(["sessionID": sessionID, "title": title], forKey: "activeRecordingTitle")
        var titles = defaults.dictionary(forKey: "pendingSessionTitles") as? [String: String] ?? [:]
        titles[sessionID] = title
        defaults.set(titles, forKey: "pendingSessionTitles")
    }

    private func clearSessionTitle(for sessionID: String) {
        if var titles = defaults.dictionary(forKey: "pendingSessionTitles") as? [String: String],
           titles.removeValue(forKey: sessionID) != nil {
            defaults.set(titles, forKey: "pendingSessionTitles")
        }
    }

    private func migrateLegacyRecoveryPreferences() {
        if let legacyPath = defaults.string(forKey: "retainedRecoveryPath") {
            let standardized = Self.standardizedPath(legacyPath)
            if !standardized.isEmpty {
                var ignored = ignoredRecoveryPaths()
                if !ignored.contains(standardized) {
                    ignored.append(standardized)
                    defaults.set(ignored, forKey: "ignoredRecoveryPaths")
                }
            }
        }
        if let legacySession = defaults.string(forKey: "dismissedFailedSession")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !legacySession.isEmpty {
            var persisted = (defaults.stringArray(forKey: "ignoredRecoverySessionIDs") ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !persisted.contains(legacySession) {
                persisted.append(legacySession)
                defaults.set(persisted, forKey: "ignoredRecoverySessionIDs")
            }
        }
    }

    private func ignoredRecoveryPaths() -> [String] {
        var result: [String] = []
        for raw in defaults.stringArray(forKey: "ignoredRecoveryPaths") ?? [] {
            let standardized = Self.standardizedPath(raw)
            if !standardized.isEmpty, !result.contains(standardized) {
                result.append(standardized)
            }
        }
        return result
    }

    private func ignoredRecoverySessionIDs() -> [String] {
        var result: [String] = []
        for raw in defaults.stringArray(forKey: "ignoredRecoverySessionIDs") ?? [] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !result.contains(trimmed) {
                result.append(trimmed)
            }
        }
        if let legacy = defaults.string(forKey: "dismissedFailedSession")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty, !result.contains(legacy) {
            result.append(legacy)
        }
        return result
    }

    private func isRecoveryIgnored(path: String, sessionID: String?) -> Bool {
        let standardized = Self.standardizedPath(path)
        if !standardized.isEmpty, ignoredRecoveryPaths().contains(standardized) {
            return true
        }
        if let sessionID = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sessionID.isEmpty,
           ignoredRecoverySessionIDs().contains(sessionID) {
            return true
        }
        return false
    }

    private func defaultTitle(for value: SessionSnapshot) -> String {
        if let titles = defaults.dictionary(forKey: "pendingSessionTitles") as? [String: String],
           let title = titles[value.sessionID] {
            return title
        }
        if let saved = defaults.dictionary(forKey: "activeRecordingTitle") as? [String: String],
           saved["sessionID"] == value.sessionID, let title = saved["title"] {
            return title
        }
        let date = ISO8601Timestamp.date(from: value.startedAt) ?? Date()
        return "录音 " + date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
    }

    private static func isLiveState(_ state: RecordingState) -> Bool {
        [.starting, .recording, .interrupted, .stopping, .finalizing].contains(state)
    }

    private static func standardizedPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let clean = URL(fileURLWithPath: path).standardizedFileURL
        let leaf = clean.lastPathComponent
        guard !leaf.isEmpty, leaf != "/", leaf != ".", leaf != ".." else {
            return clean.path
        }
        let parent = clean.deletingLastPathComponent()
        return parent.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent(leaf).path
    }

    func select(_ id: String) {
        guard id != selectedID else { return }
        stopPlayback(); selectedID = id; waveform = Waveform()
        waveformTask?.cancel()
        guard let item = selected else { return }
        let url = item.url
        waveformTask = Task {
            do {
                let result = try await Task.detached(priority: .utility) { try Waveform.read(url) }.value
                guard !Task.isCancelled, selectedID == id else { return }
                waveform = result
            } catch {
                guard !Task.isCancelled, selectedID == id else { return }
                errorMessage = "无法读取录音波形：\(error.localizedDescription)"
            }
        }
    }

    func rename(_ id: String, to title: String) {
        guard !libraryReadOnly else { return }
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].title = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未命名录音" : title
        persist()
    }

    func toggleStar(_ id: String) {
        guard !libraryReadOnly else { return }
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].starred.toggle(); persist()
    }

    func chooseDirectory() {
        guard !active, operation == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "选择"; panel.message = "新录音保存到此文件夹"
        panel.directoryURL = URL(fileURLWithPath: outputDirectory)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        outputDirectory = url.path; defaults.set(outputDirectory, forKey: "outputDirectory")
        rememberDirectory(outputDirectory)
        Task {
            await refreshLibrary()
            await scanPendingRecoveries()
        }
    }

    func setKeepRaw(_ value: Bool) { keepRaw = value; defaults.set(value, forKey: "keepRaw") }

    private func ensurePlayer(for url: URL) throws -> AVAudioPlayer {
        if let player { return player }
        let created = try AVAudioPlayer(contentsOf: url)
        let delegate = PlaybackAudioDelegate()
        delegate.onFinish = { [weak self] finishedID in
            guard let self, self.player.map(ObjectIdentifier.init) == finishedID else { return }
            self.playbackTask?.cancel()
            self.playbackTask = nil
            let current = self.player?.currentTime ?? 0
            if self.playbackSeconds != current { self.playbackSeconds = current }
            if self.playing { self.playing = false }
        }
        created.delegate = delegate
        playbackDelegate = delegate
        player = created
        playbackDuration = created.duration
        return created
    }

    func togglePlayback() {
        if playing {
            player?.pause()
            let current = player?.currentTime ?? playbackSeconds
            if playbackSeconds != current { playbackSeconds = current }
            playbackTask?.cancel()
            playbackTask = nil
            playing = false
            return
        }
        guard let item = selected, item.exists, !active, operation == nil else { return }
        do {
            let activePlayer = try ensurePlayer(for: item.url)
            guard activePlayer.play() else { throw DesktopFailure(message: "无法播放这段录音。") }
            playing = true
            playbackTask?.cancel()
            playbackTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled, let self else { return }
                    let current = self.player?.currentTime ?? 0
                    let isPlaying = self.player?.isPlaying ?? false
                    if self.playbackSeconds != current { self.playbackSeconds = current }
                    if self.playing != isPlaying { self.playing = isPlaying }
                    if !isPlaying {
                        self.playbackTask = nil
                        return
                    }
                }
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func seek(_ value: Double) {
        guard let player else { return }
        player.currentTime = value
        if playbackSeconds != value { playbackSeconds = value }
    }

    func playSegment(_ value: Double) {
        guard !active, operation == nil else { return }
        if !playing { togglePlayback() }
        guard playing else { return }
        seek(min(max(0, value), playbackDuration))
    }

    func locateSegment(_ value: Double) {
        guard let item = selected, item.exists, !active, operation == nil else { return }
        do {
            _ = try ensurePlayer(for: item.url)
            player?.pause()
            playbackTask?.cancel()
            playbackTask = nil
            if playing { playing = false }
            seek(min(max(0, value), playbackDuration))
        } catch { errorMessage = error.localizedDescription }
    }

    private func stopPlayback() {
        playbackTask?.cancel(); playbackTask = nil
        player?.delegate = nil; player?.stop(); player = nil; playbackDelegate = nil
        if playing { playing = false }
        if playbackSeconds != 0 { playbackSeconds = 0 }
        if playbackDuration != 0 { playbackDuration = 0 }
    }

    func reveal(_ item: RecordingItem) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
    func revealRecovery(path: String? = nil) {
        guard let target = path ?? snapshot?.recoveryPath ?? interruptedAlert?.recoveryPath ?? latestIgnoredRecoveryPath else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: target)
    }
}
