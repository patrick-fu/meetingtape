import AppKit
import Combine
import Darwin
import Foundation
import MeetingTapeTranscription

actor TranscriptionWorker {
    private struct ResultCacheKey: Hashable {
        var taskID: String
        var model: TranscriptModel
    }

    private struct CachedResult {
        var revision: String
        var runState: TranscriptRunState
        var sourceStates: [TranscriptRunState]
        var signatures: [TranscriptFileSignature?]
        var result: TranscriptResult?
    }

    struct Snapshot: Sendable {
        var tasks: [TranscriptionTask]
        var results: [String: [TranscriptModel: TranscriptResult]]
        var inventory: TranscriptionInventory
    }

    private let storeRoot: URL?
    private let checkCredentials: @Sendable () -> Bool
    private var cachedCredentialConfigured: Bool?
    private var resultCache: [ResultCacheKey: CachedResult] = [:]
    private(set) var resultDecodeCount = 0
    private(set) var credentialCheckCount = 0
    private(set) var refreshCount = 0

    init(storeRoot: URL? = nil, checkCredentials: @escaping @Sendable () -> Bool = { TranscriptionCredentials.configured() }) {
        self.storeRoot = storeRoot
        self.checkCredentials = checkCredentials
    }

    func credentialConfigured(forceRefresh: Bool = false) -> Bool {
        if !forceRefresh, let cached = cachedCredentialConfigured {
            return cached
        }
        credentialCheckCount += 1
        let value = checkCredentials()
        cachedCredentialConfigured = value
        return value
    }

    func setCachedCredentialConfigured(_ value: Bool?) {
        cachedCredentialConfigured = value
    }

    func refresh(forceCredentialRefresh: Bool = false) throws -> Snapshot {
        refreshCount += 1
        let store = try TranscriptionStore(root: storeRoot)
        let rawTasks = try store.tasks()
        let tasks: [TranscriptionTask] = rawTasks.map { task in
            if !task.finished || task.workerPID != nil {
                return (try? TranscriptionManager.status(task.id, store: store)) ?? task
            }
            return task
        }

        let activeTaskIDs = Set(tasks.map(\.id))
        resultCache = resultCache.filter { activeTaskIDs.contains($0.key.taskID) }

        var values: [String: [TranscriptModel: TranscriptResult]] = [:]
        for task in tasks {
            for run in task.runs {
                let key = ResultCacheKey(taskID: task.id, model: run.model)
                var signatures: [TranscriptFileSignature?] = []
                signatures.reserveCapacity(run.sources.count * 2)
                for source in run.sources {
                    for partial in [false, true] {
                        let url = try? store.resultPath(task.id, model: run.model, source: source.source, partial: partial)
                        signatures.append(url.flatMap(TranscriptFileSignature.of))
                    }
                }
                let sourceStates = run.sources.map(\.state)
                if let cached = resultCache[key],
                   cached.revision == run.revision,
                   cached.runState == run.state,
                   cached.sourceStates == sourceStates,
                   cached.signatures == signatures {
                    if let transcript = cached.result {
                        values[task.id, default: [:]][run.model] = transcript
                    }
                    continue
                }
                if let decoded = try? store.resultWithSignatures(task.id, model: run.model) {
                    resultDecodeCount += 1
                    resultCache[key] = CachedResult(
                        revision: run.revision,
                        runState: run.state,
                        sourceStates: sourceStates,
                        signatures: decoded.signatures,
                        result: decoded.result
                    )
                    values[task.id, default: [:]][run.model] = decoded.result
                } else {
                    var currentSignatures: [TranscriptFileSignature?] = []
                    currentSignatures.reserveCapacity(run.sources.count * 2)
                    for source in run.sources {
                        for partial in [false, true] {
                            let url = try? store.resultPath(task.id, model: run.model, source: source.source, partial: partial)
                            currentSignatures.append(url.flatMap(TranscriptFileSignature.of))
                        }
                    }
                    resultCache[key] = CachedResult(
                        revision: run.revision,
                        runState: run.state,
                        sourceStates: sourceStates,
                        signatures: currentSignatures,
                        result: nil
                    )
                }
            }
        }

        let configured = credentialConfigured(forceRefresh: forceCredentialRefresh)
        let inventory = try LocalModels.inventory(includeExisting: false, credentialConfigured: configured, store: store)
        return Snapshot(tasks: tasks, results: values, inventory: inventory)
    }

    func start(inputPath: String, models: [TranscriptModel]) throws {
        _ = try TranscriptionManager.enqueue(input: inputPath, models: models)
    }

    func retry(taskID: String, model: TranscriptModel, source: TranscriptSource) throws {
        let store = try storeRoot.map { try TranscriptionStore(root: $0) }
        _ = try TranscriptionManager.retry(taskID, model: model, source: source, store: store)
    }

    func install(model: TranscriptModel, profile: String, reuse: Bool, reuseRoot: String?) throws {
        try LocalModels.launch(model: model, profile: profile, reuse: reuse, reuseRoot: reuseRoot)
    }

    func discoverExisting(root: URL) -> [String: LocalInstallation] {
        LocalModels.existing(root: root)
    }

    func saveSettings(_ settings: TranscriptionSettings) throws {
        let store = try TranscriptionStore(root: storeRoot)
        try store.saveSettings(settings)
    }

    func connect(_ credential: DoubaoCredential) throws {
        try TranscriptionConnection.test(credential: credential)
        try TranscriptionCredentials.save(credential)
        cachedCredentialConfigured = true
    }

    func testConnection() throws {
        do {
            try TranscriptionConnection.test()
            cachedCredentialConfigured = true
        } catch {
            cachedCredentialConfigured = nil
            throw error
        }
    }

    func removeCredentials() throws {
        try TranscriptionCredentials.remove()
        cachedCredentialConfigured = false
    }

    func watchedDirectories() -> [URL] {
        let resolvedRoot = storeRoot
            ?? ProcessInfo.processInfo.environment["MEETINGTAPE_TRANSCRIPTION_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MeetingTape/transcription")
        return [resolvedRoot, resolvedRoot.appendingPathComponent("tasks")]
    }
}

@MainActor
final class TranscriptionModel: ObservableObject {
    @Published var inventory: TranscriptionInventory?
    @Published var tasks: [TranscriptionTask] = []
    @Published var results: [String: [TranscriptModel: TranscriptResult]] = [:]
    @Published var message: String?
    @Published var busy = false
    @Published var updating = false
    @Published private(set) var fileConnectionVerified = false
    private(set) var stateLoaded = false
    var onStateChange: (() -> Void)?
    var updateBusy: Bool {
        !stateLoaded || busy || tasks.contains { !$0.finished }
            || inventory?.installations.contains { ["installing", "validating"].contains($0.state) } == true
    }
    var needsPolling: Bool {
        tasks.contains { !$0.finished }
            || inventory?.installations.contains { ["installing", "validating"].contains($0.state) } == true
    }
    @Published var existingModels: [String: LocalInstallation] = [:]
    let worker: TranscriptionWorker
    private let pollInterval: Duration
    private var polling = false
    private var pollingWaiters: [CheckedContinuation<Void, Never>] = []
    private var operationRevision = 0
    private var timer: Task<Void, Never>?
    private var watcherDebounceTask: Task<Void, Never>?
    private var directoryWatchers: [DirectoryWatcher] = []
    private var monitoringStarted = false
    private var existingRoot: URL?
    private var lastReportedUpdateBusy: Bool?

    init(storeRoot: URL? = nil,
         pollInterval: Duration = .seconds(2),
         checkCredentials: @escaping @Sendable () -> Bool = { TranscriptionCredentials.configured() }) {
        self.worker = TranscriptionWorker(storeRoot: storeRoot, checkCredentials: checkCredentials)
        self.pollInterval = pollInterval
    }

    deinit {
        timer?.cancel()
        watcherDebounceTask?.cancel()
        for watcher in directoryWatchers { watcher.cancel() }
    }

    func launch() {
        if let data = UserDefaults.standard.data(forKey: "transcriptionModelBookmark") {
            var stale = false
            do {
                let url = try URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale)
                _ = url.startAccessingSecurityScopedResource(); existingRoot = url
                if stale { UserDefaults.standard.set(try url.bookmarkData(options: .withSecurityScope), forKey: "transcriptionModelBookmark") }
            } catch { message = "已有模型目录访问凭据需要刷新，请在设置中重新选择目录。" }
        }
        monitoringStarted = true
        Task { [weak self] in
            guard let self else { return }
            await self.refresh()
            await self.startDirectoryWatchers()
            self.updatePollingState()
        }
    }

    func stopMonitoring() {
        monitoringStarted = false
        timer?.cancel(); timer = nil
        watcherDebounceTask?.cancel(); watcherDebounceTask = nil
        for watcher in directoryWatchers { watcher.cancel() }
        directoryWatchers.removeAll()
    }

    func notifyExternalChange() {
        guard monitoringStarted else { return }
        watcherDebounceTask?.cancel()
        watcherDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self, self.monitoringStarted else { return }
            await self.refresh()
            self.updatePollingState()
        }
    }

    var isPollingTimerActive: Bool { timer != nil }

    private func startDirectoryWatchers() async {
        for watcher in directoryWatchers { watcher.cancel() }
        directoryWatchers.removeAll()
        let directories = await worker.watchedDirectories()
        for dir in directories {
            let watcher = DirectoryWatcher(directory: dir, onChange: { [weak self] in
                Task { @MainActor [weak self] in self?.notifyExternalChange() }
            })
            directoryWatchers.append(watcher)
        }
    }

    private func updatePollingState() {
        guard monitoringStarted else { return }
        if needsPolling {
            if timer == nil {
                let interval = pollInterval
                timer = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: interval)
                        guard !Task.isCancelled, let self else { return }
                        await self.refresh()
                        if !self.needsPolling {
                            self.timer = nil
                            return
                        }
                    }
                }
            }
        } else {
            timer?.cancel()
            timer = nil
        }
    }

    private func notifyUpdateBusyIfChanged() {
        let current = updateBusy
        if lastReportedUpdateBusy != current {
            lastReportedUpdateBusy = current
            onStateChange?()
        }
    }

    func refreshCredentialStatus() {
        Task { [weak self] in
            _ = await self?.refreshCredentialStatusNow()
        }
    }

    @discardableResult func refreshCredentialStatusNow() async -> Bool {
        if polling { await withCheckedContinuation { pollingWaiters.append($0) } }
        return await refresh(duringOperation: false, forceCredentialRefresh: true)
    }

    @discardableResult func refresh(duringOperation: Bool = false, forceCredentialRefresh: Bool = false) async -> Bool {
        guard !polling, !busy || duringOperation else { return false }
        polling = true
        defer {
            polling = false
            let waiters = pollingWaiters; pollingWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        let revision = operationRevision
        do {
            let snapshot = try await worker.refresh(forceCredentialRefresh: forceCredentialRefresh)
            guard revision == operationRevision else { return false }
            self.tasks = snapshot.tasks
            self.results = snapshot.results
            self.inventory = snapshot.inventory
            stateLoaded = true
            updatePollingState()
            notifyUpdateBusyIfChanged()
            return true
        } catch {
            if revision == operationRevision { message = error.localizedDescription }
            return false
        }
    }

    func task(for path: String) -> TranscriptionTask? { tasks.first { URL(fileURLWithPath: $0.inputPath).resolvingSymlinksInPath().path == URL(fileURLWithPath: path).resolvingSymlinksInPath().path } }

    func start(_ item: RecordingItem, models: [TranscriptModel]) {
        let inputPath = item.url.path
        perform(work: { try await $0.start(inputPath: inputPath, models: models) })
    }

    func retry(_ task: TranscriptionTask, model: TranscriptModel, source: TranscriptSource) {
        let taskID = task.id
        perform(work: { try await $0.retry(taskID: taskID, model: model, source: source) })
    }

    func install(_ model: TranscriptModel, profile: String, reuse: Bool) {
        let reuseRoot = reuse ? existingRoot?.path : nil
        perform(work: { try await $0.install(model: model, profile: profile, reuse: reuse, reuseRoot: reuseRoot) })
    }

    func discoverExisting() {
        guard !updating else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        panel.message = "选择已有模型的运行时文件夹（包含 active.json）"
        panel.prompt = "使用此目录"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        existingRoot?.stopAccessingSecurityScopedResource()
        _ = url.startAccessingSecurityScopedResource(); existingRoot = url
        do { UserDefaults.standard.set(try url.bookmarkData(options: .withSecurityScope), forKey: "transcriptionModelBookmark") }
        catch {
            UserDefaults.standard.removeObject(forKey: "transcriptionModelBookmark")
            message = "本次可使用所选目录，重开应用后需要重新选择。"
        }
        Task {
            existingModels = await worker.discoverExisting(root: url)
            if existingModels.isEmpty { message = "未发现已有本地转写模型，可选择一键安装。" }
        }
    }

    func save(_ settings: TranscriptionSettings, completion: @escaping (Bool) -> Void) {
        perform(work: { try await $0.saveSettings(settings) }, success: "转写偏好已保存", completion: completion)
    }

    func connect(_ credential: DoubaoCredential, completion: @escaping (Bool) -> Void) {
        guard !busy, !updating else { completion(false); return }
        operationRevision += 1
        busy = true; message = nil
        notifyUpdateBusyIfChanged()
        Task {
            var saved = false
            do {
                try await worker.connect(credential)
                fileConnectionVerified = true; saved = true
                message = "文件转写连接已验证，凭据已保存到钥匙串。"
            } catch { message = error.localizedDescription }
            await refreshAfterOperation(); completion(saved); busy = false
            notifyUpdateBusyIfChanged()
        }
    }

    func testConnection() {
        perform(work: { try await $0.testConnection() }, success: "文件转写连接已验证。实时转写与翻译需分别开通。") { [weak self] passed in
            self?.fileConnectionVerified = passed
        }
    }

    func removeCredentials() {
        perform(work: { try await $0.removeCredentials() }, success: "已移除钥匙串中的豆包凭据") { [weak self] removed in
            if removed { self?.fileConnectionVerified = false }
        }
    }

    private func perform(work: @escaping @Sendable (TranscriptionWorker) async throws -> Void, success: String? = nil, completion: ((Bool) -> Void)? = nil) {
        guard !busy, !updating else { completion?(false); return }
        operationRevision += 1
        busy = true; message = nil
        notifyUpdateBusyIfChanged()
        Task {
            var passed = false
            do { try await work(worker); message = success; passed = true }
            catch { message = error.localizedDescription }
            await refreshAfterOperation()
            completion?(passed)
            busy = false
            updatePollingState()
            notifyUpdateBusyIfChanged()
        }
    }

    private func refreshAfterOperation() async {
        if polling { await withCheckedContinuation { pollingWaiters.append($0) } }
        await refresh(duringOperation: true)
    }
}
