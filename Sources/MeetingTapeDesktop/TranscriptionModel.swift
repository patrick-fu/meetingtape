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
        var resultsRevision: UInt64
        var changedTaskIDs: Set<String>
        var inventory: TranscriptionInventory
    }

    private let storeRoot: URL?
    private let checkCredentials: @Sendable () -> Bool
    private var cachedCredentialConfigured: Bool?
    private var resultCache: [ResultCacheKey: CachedResult] = [:]
    private var resultsRevision: UInt64 = 0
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

        var activeKeys: Set<ResultCacheKey> = []
        for task in tasks {
            for run in task.runs {
                activeKeys.insert(ResultCacheKey(taskID: task.id, model: run.model))
            }
        }
        var changedTaskIDs: Set<String> = []
        for (key, cached) in resultCache where !activeKeys.contains(key) {
            if cached.result != nil { changedTaskIDs.insert(key.taskID) }
            resultCache.removeValue(forKey: key)
        }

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
                let previousResult = resultCache[key]?.result
                if let decoded = try? store.resultWithSignatures(task.id, model: run.model) {
                    resultDecodeCount += 1
                    if previousResult != decoded.result { changedTaskIDs.insert(task.id) }
                    resultCache[key] = CachedResult(
                        revision: run.revision,
                        runState: run.state,
                        sourceStates: sourceStates,
                        signatures: decoded.signatures,
                        result: decoded.result
                    )
                    values[task.id, default: [:]][run.model] = decoded.result
                } else if signatures.allSatisfy({ $0 == nil }) {
                    if previousResult != nil { changedTaskIDs.insert(task.id) }
                    resultCache[key] = CachedResult(
                        revision: run.revision,
                        runState: run.state,
                        sourceStates: sourceStates,
                        signatures: signatures,
                        result: nil
                    )
                } else {
                    // Do not negative-cache on read/decode failure when a file existed:
                    // avoids TOCTOU caching nil under a newly replaced valid file's signature.
                    if previousResult != nil { changedTaskIDs.insert(task.id) }
                    resultCache.removeValue(forKey: key)
                }
            }
        }
        if !changedTaskIDs.isEmpty { resultsRevision &+= 1 }

        let configured = credentialConfigured(forceRefresh: forceCredentialRefresh)
        let inventory = try LocalModels.inventory(includeExisting: false, credentialConfigured: configured, store: store)
        return Snapshot(tasks: tasks, results: values, resultsRevision: resultsRevision, changedTaskIDs: changedTaskIDs, inventory: inventory)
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

    nonisolated func prepareWatchedDirectories() {
        _ = try? TranscriptionStore(root: storeRoot)
    }

    nonisolated func watchedDirectories() -> [URL] {
        let resolvedRoot = storeRoot
            ?? ProcessInfo.processInfo.environment["MEETINGTAPE_TRANSCRIPTION_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MeetingTape/transcription")
        return [resolvedRoot, resolvedRoot.appendingPathComponent("tasks")]
    }
}

@MainActor
final class TranscriptionModel: ObservableObject {
    struct CachedTaskComparison {
        var indexes: [TranscriptModel: TranscriptComparison.Index]
        var differingIDs: [TranscriptModel: Set<Int>] = [:]

        func matching(_ segment: TranscriptSegment, in model: TranscriptModel) -> [TranscriptSegment] {
            indexes[model]?.matching(segment) ?? []
        }
    }

    @Published var inventory: TranscriptionInventory?
    @Published var tasks: [TranscriptionTask] = [] { didSet { rebuildTaskLookup() } }
    @Published var results: [String: [TranscriptModel: TranscriptResult]] = [:] {
        didSet {
            if applyingSnapshotResults {
                if let changedTaskIDs = pendingChangedTaskIDs {
                    for taskID in changedTaskIDs {
                        comparisonCache.removeValue(forKey: taskID)
                        comparisonCacheOrder.removeAll { $0 == taskID }
                    }
                } else {
                    comparisonCache.removeAll()
                    comparisonCacheOrder.removeAll()
                }
            } else {
                lastAppliedResultsRevision = nil
                comparisonCache.removeAll()
                comparisonCacheOrder.removeAll()
            }
        }
    }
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
    private var launchTask: Task<Void, Never>?
    private var watcherDebounceTask: Task<Void, Never>?
    private var directoryWatchers: [DirectoryWatcher] = []
    private var monitoringStarted = false
    private var monitoringGeneration: UInt64 = 0
    private var pendingExternalRefresh = false
    private var pendingCredentialRefresh = false
    private var existingRoot: URL?
    private var lastReportedUpdateBusy: Bool?
    private var lastAppliedResultsRevision: UInt64?
    private var applyingSnapshotResults = false
    private var pendingChangedTaskIDs: Set<String>?
    private var canonicalPathCache: [String: String] = [:]
    private var tasksByCanonicalPath: [String: TranscriptionTask] = [:]
    private var comparisonCache: [String: CachedTaskComparison] = [:]
    private var comparisonCacheOrder: [String] = []
    private static let maxComparisonCacheEntries = 6
    private static let maxCanonicalPathCacheEntries = 256
    private(set) var comparisonBuildCount = 0

    init(storeRoot: URL? = nil,
         pollInterval: Duration = .seconds(2),
         checkCredentials: @escaping @Sendable () -> Bool = { TranscriptionCredentials.configured() }) {
        self.worker = TranscriptionWorker(storeRoot: storeRoot, checkCredentials: checkCredentials)
        self.pollInterval = pollInterval
    }

    deinit {
        launchTask?.cancel()
        timer?.cancel()
        watcherDebounceTask?.cancel()
        for watcher in directoryWatchers { watcher.cancel() }
    }

    private func isMonitoringActive(generation: UInt64) -> Bool {
        monitoringStarted && monitoringGeneration == generation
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
        monitoringGeneration &+= 1
        let generation = monitoringGeneration
        monitoringStarted = true
        launchTask?.cancel()
        // Ensure store directories exist, then register directory watchers BEFORE the initial scan
        // so initial scan never self-triggers watcher events and external CLI mutations during
        // the startup window cannot be missed.
        worker.prepareWatchedDirectories()
        startDirectoryWatchers(generation: generation)
        launchTask = Task { [weak self] in
            guard let self, self.isMonitoringActive(generation: generation) else { return }
            await self.refresh()
            guard self.isMonitoringActive(generation: generation) else { return }
            self.updatePollingState()
        }
    }

    func stopMonitoring() {
        monitoringStarted = false
        monitoringGeneration &+= 1
        pendingExternalRefresh = false
        launchTask?.cancel(); launchTask = nil
        timer?.cancel(); timer = nil
        watcherDebounceTask?.cancel(); watcherDebounceTask = nil
        for watcher in directoryWatchers { watcher.cancel() }
        directoryWatchers.removeAll()
    }

    func notifyExternalChange(forGeneration expectedGeneration: UInt64? = nil) {
        guard monitoringStarted else { return }
        if let expectedGeneration, expectedGeneration != monitoringGeneration { return }
        let generation = monitoringGeneration
        watcherDebounceTask?.cancel()
        watcherDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self, self.isMonitoringActive(generation: generation) else { return }
            if self.polling || self.busy {
                self.pendingExternalRefresh = true
                return
            }
            await self.refresh()
            guard self.isMonitoringActive(generation: generation) else { return }
            self.updatePollingState()
        }
    }

    var isPollingTimerActive: Bool { timer != nil }
    var activeWatcherCount: Int { directoryWatchers.count }

    private func startDirectoryWatchers(generation: UInt64) {
        for watcher in directoryWatchers { watcher.cancel() }
        directoryWatchers.removeAll()
        guard isMonitoringActive(generation: generation) else { return }
        let directories = worker.watchedDirectories()
        for dir in directories {
            let watcher = DirectoryWatcher(directory: dir, onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.notifyExternalChange(forGeneration: generation)
                }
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
        pendingCredentialRefresh = true
        guard !busy, !polling else { return }
        Task { [weak self] in
            _ = await self?.refreshCredentialStatusNow()
        }
    }

    @discardableResult func refreshCredentialStatusNow() async -> Bool {
        pendingCredentialRefresh = true
        while polling { await withCheckedContinuation { pollingWaiters.append($0) } }
        guard !busy else { return false }
        return await refresh(duringOperation: false, forceCredentialRefresh: true)
    }

    private func schedulePendingRefreshIfNeeded() {
        guard !busy, !polling, pendingCredentialRefresh || (pendingExternalRefresh && monitoringStarted) else { return }
        Task { [weak self] in
            _ = await self?.refresh()
        }
    }

    @discardableResult func refresh(duringOperation: Bool = false, forceCredentialRefresh: Bool = false) async -> Bool {
        if forceCredentialRefresh { pendingCredentialRefresh = true }
        guard !polling, !busy || duringOperation else { return false }
        polling = true
        defer {
            polling = false
            let waiters = pollingWaiters; pollingWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        var overallSuccess = false
        var firstPass = true
        while firstPass || pendingCredentialRefresh || (pendingExternalRefresh && monitoringStarted) {
            let shouldForceCredentials = pendingCredentialRefresh
            if shouldForceCredentials { pendingCredentialRefresh = false }
            let wasExternal = pendingExternalRefresh
            if wasExternal { pendingExternalRefresh = false }
            firstPass = false

            let revision = operationRevision
            do {
                let snapshot = try await worker.refresh(forceCredentialRefresh: shouldForceCredentials)
                guard revision == operationRevision else {
                    if shouldForceCredentials { pendingCredentialRefresh = true }
                    if wasExternal { pendingExternalRefresh = true }
                    return overallSuccess
                }
                if self.tasks != snapshot.tasks { self.tasks = snapshot.tasks }
                if lastAppliedResultsRevision != snapshot.resultsRevision {
                    let evictedIDs = lastAppliedResultsRevision == nil ? nil : snapshot.changedTaskIDs
                    lastAppliedResultsRevision = snapshot.resultsRevision
                    applyingSnapshotResults = true
                    pendingChangedTaskIDs = evictedIDs
                    self.results = snapshot.results
                    pendingChangedTaskIDs = nil
                    applyingSnapshotResults = false
                }
                if self.inventory != snapshot.inventory { self.inventory = snapshot.inventory }
                stateLoaded = true
                overallSuccess = true
                updatePollingState()
                notifyUpdateBusyIfChanged()
            } catch {
                if revision == operationRevision { message = error.localizedDescription }
                return overallSuccess
            }
        }
        return overallSuccess
    }

    private func canonicalPath(for path: String) -> String {
        if let cached = canonicalPathCache[path] { return cached }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if canonicalPathCache.count >= Self.maxCanonicalPathCacheEntries {
            canonicalPathCache.removeAll(keepingCapacity: true)
        }
        canonicalPathCache[path] = resolved
        return resolved
    }

    private func rebuildTaskLookup() {
        canonicalPathCache.removeAll(keepingCapacity: true)
        var lookup: [String: TranscriptionTask] = [:]
        lookup.reserveCapacity(tasks.count)
        for task in tasks {
            let key = canonicalPath(for: task.inputPath)
            if lookup[key] == nil {
                lookup[key] = task
            }
        }
        tasksByCanonicalPath = lookup
    }

    func task(for path: String) -> TranscriptionTask? {
        tasksByCanonicalPath[canonicalPath(for: path)]
    }

    func comparison(for taskID: String, activeModel: TranscriptModel) -> (indexes: [TranscriptModel: TranscriptComparison.Index], differingIDs: Set<Int>) {
        guard let taskResults = results[taskID], !taskResults.isEmpty else {
            return ([:], [])
        }
        var entry: CachedTaskComparison
        if let cached = comparisonCache[taskID] {
            entry = cached
        } else {
            var indexes: [TranscriptModel: TranscriptComparison.Index] = [:]
            indexes.reserveCapacity(taskResults.count)
            for (model, result) in taskResults {
                indexes[model] = TranscriptComparison.Index(result: result)
            }
            comparisonBuildCount += 1
            entry = CachedTaskComparison(indexes: indexes)
        }
        if let cachedDiffs = entry.differingIDs[activeModel] {
            touchComparisonCacheOrder(taskID)
            return (entry.indexes, cachedDiffs)
        }
        let diffs: Set<Int>
        if let activeResult = taskResults[activeModel] {
            diffs = TranscriptComparison.differingSegmentIDs(for: activeResult, against: entry.indexes)
        } else {
            diffs = []
        }
        entry.differingIDs[activeModel] = diffs
        comparisonCache[taskID] = entry
        touchComparisonCacheOrder(taskID)
        while comparisonCacheOrder.count > Self.maxComparisonCacheEntries {
            let evicted = comparisonCacheOrder.removeFirst()
            comparisonCache.removeValue(forKey: evicted)
        }
        return (entry.indexes, diffs)
    }

    private func touchComparisonCacheOrder(_ taskID: String) {
        comparisonCacheOrder.removeAll { $0 == taskID }
        comparisonCacheOrder.append(taskID)
    }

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
            updatePollingState()
            notifyUpdateBusyIfChanged()
            schedulePendingRefreshIfNeeded()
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
            schedulePendingRefreshIfNeeded()
        }
    }

    private func refreshAfterOperation() async {
        while polling { await withCheckedContinuation { pollingWaiters.append($0) } }
        await refresh(duringOperation: true)
    }
}
