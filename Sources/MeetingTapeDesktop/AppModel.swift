import AppKit
import AVFoundation
import Combine
import MeetingTapeCore
import MeetingTapeTranscription

@MainActor
final class AppModel: ObservableObject {
    @Published var records: [RecordingItem] = []
    @Published var selectedID: String?
    @Published var query = ""
    @Published var filter = "all"
    @Published var snapshot: SessionSnapshot? { didSet { notifyUpdateBusyIfChanged() } }
    @Published var operation: String? { didSet { notifyUpdateBusyIfChanged() } }
    @Published var activeTitle = "新录音" {
        didSet {
            guard active, let sessionID = snapshot?.sessionID else { return }
            defaults.set(["sessionID": sessionID, "title": activeTitle], forKey: "activeRecordingTitle")
        }
    }
    @Published var panelExpanded = false
    @Published var panelPinned: Bool {
        didSet { defaults.set(panelPinned, forKey: "recordingPanelPinned"); onChange?() }
    }
    @Published var errorMessage: String?
    @Published var savedMessage: String?
    @Published private(set) var libraryReadOnly = false
    @Published private(set) var retainedRecoveryPath: String?
    @Published private(set) var recoveryHasTimeline: Bool?
    @Published var liveLevels = Array(repeating: 0.04, count: 36)
    @Published var waveform = Waveform()
    @Published var playing = false
    @Published var playbackSeconds = 0.0
    @Published var playbackDuration = 0.0
    @Published var outputDirectory: String
    @Published var keepRaw: Bool
    @Published var showingOnboarding = false
    @Published var installingUpdate = false { didSet { onChange?() } }
    private(set) var recordingStatusLoaded = false { didSet { notifyUpdateBusyIfChanged() } }
    var onChange: (() -> Void)?
    var onUpdateBusyChange: (() -> Void)?
    var onOpenLibrary: (() -> Void)?
    var onShowRecordingPanel: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onOpenMinutesSettings: (() -> Void)?
    @Published var settingsSection = SettingsSection.models
    private let runRecordingCommand: @Sendable ([String]) async throws -> SessionSnapshot?
    let transcription: TranscriptionModel
    lazy var minutes = MeetingMinutesModel(transcription: transcription, captions: liveCaptions)
    lazy var settingsPreferences = SettingsPreferences(transcription: transcription)
    let onboardingPlayback = OnboardingPlayback()
    let liveCaptions: LiveCaptionModel
    private let files: LibraryFiles
    private let defaults: UserDefaults
    private let hostWatchEnvironment: [String: String]
    private let activePollInterval: Duration
    private let idleFallbackInterval: Duration
    private var saveTask: Task<Void, Never>?
    private var waveformTask: Task<Void, Never>?
    private var activePollTask: Task<Void, Never>?
    private var idleFallbackTask: Task<Void, Never>?
    private var watcherDebounceTask: Task<Void, Never>?
    private var directoryWatchers: [DirectoryWatcher] = []
    private var busyObserversBound = false
    private var lastReportedUpdateBusy: Bool?
    private var monitoringStarted = false
    private var player: AVAudioPlayer?
    private var playbackTimer: Timer?
    private var polling = false
    private var revision = 0
    private var libraryLoaded = false
    private var onboardingReviewed = false
    private(set) var pollCount = 0

    init(liveCaptions: LiveCaptionModel = LiveCaptionModel(), files: LibraryFiles = LibraryFiles(),
         defaults: UserDefaults = .standard,
         transcription: TranscriptionModel = TranscriptionModel(),
         hostWatchEnvironment: [String: String] = ProcessInfo.processInfo.environment,
         activePollInterval: Duration = .milliseconds(500),
         idleFallbackInterval: Duration = .seconds(30),
         runRecordingCommand: @escaping @Sendable ([String]) async throws -> SessionSnapshot? = RecordingClient.defaultCommand) {
        self.liveCaptions = liveCaptions
        self.transcription = transcription
        self.runRecordingCommand = runRecordingCommand
        self.files = files
        self.defaults = defaults
        self.hostWatchEnvironment = hostWatchEnvironment
        self.activePollInterval = activePollInterval
        self.idleFallbackInterval = idleFallbackInterval
        panelPinned = defaults.object(forKey: "recordingPanelPinned") as? Bool ?? true
        outputDirectory = defaults.string(forKey: "outputDirectory")
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("MeetingTape").path
        keepRaw = defaults.bool(forKey: "keepRaw")
        retainedRecoveryPath = defaults.string(forKey: "retainedRecoveryPath")
        self.transcription.onStateChange = { [weak self] in self?.notifyUpdateBusyIfChanged() }
        self.liveCaptions.onInstallingLocalChange = { [weak self] in self?.notifyUpdateBusyIfChanged() }
    }

    deinit {
        activePollTask?.cancel()
        idleFallbackTask?.cancel()
        watcherDebounceTask?.cancel()
        for watcher in directoryWatchers { watcher.cancel() }
    }

    var active: Bool {
        guard let state = snapshot?.state else { return false }
        return [.starting, .recording, .interrupted, .stopping, .finalizing].contains(state)
    }
    var panelVisible: Bool { active || operation != nil || snapshot?.state == .failed }
    var canStart: Bool { !installingUpdate && !active && operation == nil && snapshot?.state != .failed }
    var updateBusy: Bool { !recordingStatusLoaded || active || operation != nil || transcription.updateBusy || minutes.busy || liveCaptions.installingLocal }

    func readyForUpdateExit() async -> Bool {
        guard await transcription.refresh(), !updateBusy else { return false }
        do {
            let current = try await runRecordingCommand(["status", "--json"])
            return ![.starting, .recording, .interrupted, .stopping, .finalizing].contains(current?.state) && !updateBusy
        } catch { return false }
    }
    var canStop: Bool { active && operation == nil && snapshot?.state != .finalizing && snapshot?.state != .stopping }
    var canRecover: Bool { snapshot?.state == .failed && recoveryHasTimeline != false }
    var recordingFailureMessage: String {
        let cause = snapshot?.failureReason ?? statusText
        guard let errorMessage else { return cause }
        return errorMessage.contains(cause) ? errorMessage : "\(cause)\n\(errorMessage)"
    }
    var selected: RecordingItem? { records.first { $0.id == selectedID } }
    var visibleRecords: [RecordingItem] {
        records.filter { record in
            (filter != "starred" || record.starred) && (filter != "today" || Calendar.current.isDateInToday(record.date))
                && (query.isEmpty || record.title.localizedCaseInsensitiveContains(query))
        }.sorted { $0.date > $1.date }
    }
    var statusText: String {
        if let operation { return operation }
        switch snapshot?.state {
        case .interrupted: return "音源中断，正在重连"
        case .finalizing, .stopping: return "正在保存"
        case .failed: return "录音中断，已保留恢复材料"
        case .starting: return "正在准备录音"
        default: return active ? "正在录音" : "准备就绪"
        }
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
        _ = minutes.prepareForExit(preserve: preserveTranslations)
        onboardingPlayback.stop(); await saveTask?.value
        let captionsSaved = await liveCaptions.shutdown(preserveTranslations: preserveTranslations)
        let minutesSaved = await minutes.finish(preserve: preserveTranslations)
        if !captionsSaved { errorMessage = liveCaptions.message; onChange?() }
        if !minutesSaved { errorMessage = "纪要执行记录未能保存，请重试后退出。"; onChange?() }
        let saved = captionsSaved && minutesSaved
        if !saved { minutes.resumeAfterCancelledExit() }
        return saved
    }

    func refreshLibrary() async {
        var directories = defaults.stringArray(forKey: "recordingDirectories") ?? []
        directories.append(outputDirectory)
        do {
            let snapshots = try await files.discover(in: directories)
            for value in snapshots where !records.contains(where: { $0.id == value.outputPath }) {
                records.append(RecordingItem(snapshot: value, title: defaultTitle(for: value)))
            }
            if selectedID == nil, let first = records.sorted(by: { $0.date > $1.date }).first { select(first.id) }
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
            var value = try await runRecordingCommand(["status", "--json"])
            guard requestedRevision == revision, operation == nil else { return }
            if value?.state == .failed, value?.sessionID == defaults.string(forKey: "dismissedFailedSession") { value = nil }
            let previous = snapshot
            if let previous, previous.sessionID != value?.sessionID {
                await refreshLibrary()
                guard requestedRevision == revision, operation == nil else { return }
                liveCaptions.observe(records.first { $0.snapshot.sessionID == previous.sessionID }?.snapshot)
            }
            snapshot = value
            if active && showingOnboarding { finishOnboarding() }
            if let value, value.state == .failed {
                recoveryHasTimeline = try? RecordingRecovery.hasCommittedTimeline(directory: value.recoveryPath)
            } else { recoveryHasTimeline = nil }
            recordingStatusLoaded = true
            if value?.sessionID != previous?.sessionID, let value { activeTitle = defaultTitle(for: value) }
            if let value {
                liveCaptions.observe(value)
                rememberDirectory(URL(fileURLWithPath: value.recoveryPath).deletingLastPathComponent().path)
                if value.state == .completed { try acceptCompleted(value) }
                if value.state == .failed { panelExpanded = true }
            } else {
                liveCaptions.observe(nil)
            }
            if active {
                stopPlayback()
                let level = max(value?.systemLevel ?? 0, value?.microphoneLevel ?? 0)
                liveLevels.removeFirst(); liveLevels.append(meterHeight(level))
            }
            if libraryLoaded && !onboardingReviewed {
                onboardingReviewed = true
                if !records.isEmpty {
                    defaults.set(true, forKey: "onboardingCompleted")
                } else if value == nil && !libraryReadOnly && !defaults.bool(forKey: "onboardingCompleted") {
                    showingOnboarding = true
                }
            }
            updateMonitoringMode()
            onChange?()
        } catch {
            guard requestedRevision == revision else { return }
            errorMessage = "无法读取录音状态：\(error.localizedDescription)"
            updateMonitoringMode()
            onChange?()
        }
    }

    func start() {
        guard canStart else { return }
        onboardingPlayback.stop()
        revision += 1; operation = "正在准备录音"; errorMessage = nil; savedMessage = nil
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
            snapshot = nil; operation = nil; savedMessage = libraryReadOnly ? "录音文件已保存；资料库整理信息未保存" : "已保存到资料库"
            updateMonitoringMode(); onChange?()
            return true
        } catch {
            errorMessage = error.localizedDescription
            operation = nil; panelExpanded = true; onChange?()
            await poll()
            return false
        }
    }

    func recover() async {
        guard operation == nil, canRecover, let source = snapshot?.recoveryPath else { return }
        revision += 1
        operation = "正在保存已录音频"
        errorMessage = nil
        savedMessage = nil
        panelExpanded = true
        onChange?()
        do {
            try FileManager.default.createDirectory(atPath: outputDirectory, withIntermediateDirectories: true)
            guard let value = try await runRecordingCommand(["recover", source, "--out", outputDirectory, "--json"]) else {
                throw DesktopFailure(message: "未收到录音保存结果。")
            }
            try acceptCompleted(value)
            liveCaptions.observe(value)
            snapshot = nil
            recoveryHasTimeline = nil
            savedMessage = libraryReadOnly ? "录音文件已保存；资料库整理信息未保存" : "录音已恢复到资料库"
            operation = nil
            onChange?()
            onOpenLibrary?()
        } catch {
            errorMessage = error.localizedDescription
            operation = nil
            panelExpanded = true
            onChange?()
        }
    }

    func keepFailedMaterials() {
        guard operation == nil, let value = snapshot, value.state == .failed else { return }
        defaults.set(value.sessionID, forKey: "dismissedFailedSession")
        retainedRecoveryPath = value.recoveryPath
        defaults.set(value.recoveryPath, forKey: "retainedRecoveryPath")
        snapshot = nil; errorMessage = nil; onChange?()
    }

    private func acceptCompleted(_ value: SessionSnapshot) throws {
        guard value.state == .completed, let path = value.outputPath,
              FileManager.default.isReadableFile(atPath: path),
              let size = try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber, size.intValue > 0 else {
            throw DesktopFailure(message: "录音文件未完成，恢复材料仍保留在 \(value.recoveryPath)")
        }
        if !records.contains(where: { $0.id == path }) {
            let title = snapshot?.sessionID == value.sessionID ? activeTitle : defaultTitle(for: value)
            records.append(RecordingItem(snapshot: value, title: title))
            persist()
            let completedAt = ISO8601DateFormatter().date(from: value.startedAt).map { $0.addingTimeInterval(value.elapsedSeconds) } ?? .distantPast
            minutes.recordingCompleted(sessionID: value.sessionID, at: completedAt)
            transcription.notifyExternalChange()
        }
        rememberDirectory(URL(fileURLWithPath: path).deletingLastPathComponent().path)
        filter = "all"; query = ""; select(path)
    }

    private func rememberDirectory(_ path: String) {
        var directories = defaults.stringArray(forKey: "recordingDirectories") ?? []
        guard !directories.contains(path) else { return }
        directories.append(path); defaults.set(directories, forKey: "recordingDirectories")
    }

    private func defaultTitle(for value: SessionSnapshot) -> String {
        if let saved = defaults.dictionary(forKey: "activeRecordingTitle") as? [String: String],
           saved["sessionID"] == value.sessionID, let title = saved["title"] { return title }
        let date = ISO8601DateFormatter().date(from: value.startedAt) ?? Date()
        return "录音 " + date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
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
        Task { await refreshLibrary() }
    }

    func setKeepRaw(_ value: Bool) { keepRaw = value; defaults.set(value, forKey: "keepRaw") }

    func togglePlayback() {
        if playing { player?.pause(); playing = false; return }
        guard let item = selected, item.exists, !active, operation == nil else { return }
        do {
            if player == nil { player = try AVAudioPlayer(contentsOf: item.url); playbackDuration = player?.duration ?? 0 }
            guard player?.play() == true else { throw DesktopFailure(message: "无法播放这段录音。") }
            playing = true
            playbackTimer?.invalidate()
            playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.playbackSeconds = self.player?.currentTime ?? 0
                    self.playing = self.player?.isPlaying ?? false
                }
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func seek(_ value: Double) {
        guard let player else { return }
        player.currentTime = value; playbackSeconds = value
    }

    func playSegment(_ value: Double) {
        guard !active, operation == nil else { return }
        if !playing { togglePlayback() }
        seek(value)
    }

    func locateSegment(_ value: Double) {
        guard let item = selected, item.exists, !active, operation == nil else { return }
        do {
            if player == nil { player = try AVAudioPlayer(contentsOf: item.url); playbackDuration = player?.duration ?? 0 }
            player?.pause(); playing = false
            seek(min(max(0, value), playbackDuration))
        } catch { errorMessage = error.localizedDescription }
    }

    private func stopPlayback() {
        playbackTimer?.invalidate(); playbackTimer = nil
        player?.stop(); player = nil; playing = false; playbackSeconds = 0; playbackDuration = 0
    }

    func reveal(_ item: RecordingItem) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
    func revealRecovery() {
        guard let path = snapshot?.recoveryPath ?? retainedRecoveryPath else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }
}
