import AppKit
import Foundation
import MeetingTapeCore
import MeetingTapeTranscription
import Observation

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

    private struct CachedComparison {
        var tokens: [TranscriptModel: UInt64]
        var indexes: [TranscriptModel: TranscriptComparison.Index]
        var differingIDsByModel: [TranscriptModel: Set<Int>]
    }

    struct Snapshot: Sendable {
        var tasks: [TranscriptionTask]
        var results: [String: [TranscriptModel: TranscriptResult]]
        var resultTokens: [String: [TranscriptModel: UInt64]]
        var canonicalInputPaths: [String: String]
        var inventory: TranscriptionInventory
    }

    private let storeRoot: URL?
    private let checkCredentials: @Sendable () -> Bool
    private var cachedCredentialConfigured: Bool?
    private var resultCache: [ResultCacheKey: CachedResult] = [:]
    private var resultTokens: [String: [TranscriptModel: UInt64]] = [:]
    private var nextToken: UInt64 = 0
    private var comparisonCache: [String: CachedComparison] = [:]
    private var comparisonCacheOrder: [String] = []
    private let maxComparisonCacheEntries = 6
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
        var activeTaskIDs: Set<String> = []
        for task in tasks {
            activeTaskIDs.insert(task.id)
            for run in task.runs {
                activeKeys.insert(ResultCacheKey(taskID: task.id, model: run.model))
            }
        }
        for (key, _) in resultCache where !activeKeys.contains(key) {
            resultCache.removeValue(forKey: key)
            resultTokens[key.taskID]?.removeValue(forKey: key.model)
            if resultTokens[key.taskID]?.isEmpty == true {
                resultTokens.removeValue(forKey: key.taskID)
            }
        }
        for taskID in Array(comparisonCache.keys) where !activeTaskIDs.contains(taskID) {
            comparisonCache.removeValue(forKey: taskID)
            comparisonCacheOrder.removeAll { $0 == taskID }
        }

        var values: [String: [TranscriptModel: TranscriptResult]] = [:]
        var canonicalInputPaths: [String: String] = [:]
        canonicalInputPaths.reserveCapacity(tasks.count)

        for task in tasks {
            canonicalInputPaths[task.id] = URL(fileURLWithPath: task.inputPath).resolvingSymlinksInPath().path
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
                    if previousResult != decoded.result || resultTokens[task.id]?[run.model] == nil {
                        nextToken &+= 1
                        resultTokens[task.id, default: [:]][run.model] = nextToken
                    }
                    resultCache[key] = CachedResult(
                        revision: run.revision,
                        runState: run.state,
                        sourceStates: sourceStates,
                        signatures: decoded.signatures,
                        result: decoded.result
                    )
                    values[task.id, default: [:]][run.model] = decoded.result
                } else if signatures.allSatisfy({ $0 == nil }) {
                    if previousResult != nil {
                        resultTokens[task.id]?.removeValue(forKey: run.model)
                    }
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
                    if previousResult != nil {
                        resultTokens[task.id]?.removeValue(forKey: run.model)
                    }
                    resultCache.removeValue(forKey: key)
                }
            }
        }

        let configured = credentialConfigured(forceRefresh: forceCredentialRefresh)
        let inventory = try LocalModels.inventory(includeExisting: false, credentialConfigured: configured, store: store)
        return Snapshot(
            tasks: tasks,
            results: values,
            resultTokens: resultTokens,
            canonicalInputPaths: canonicalInputPaths,
            inventory: inventory
        )
    }

    func buildComparison(
        taskID: String,
        activeModel: TranscriptModel,
        results: [TranscriptModel: TranscriptResult],
        tokens: [TranscriptModel: UInt64]
    ) -> (snapshot: TaskComparisonSnapshot, builds: Int) {
        guard !results.isEmpty else {
            return (TaskComparisonSnapshot(indexes: [:], differingIDsByModel: [:], tokens: tokens), 0)
        }
        var entry: CachedComparison
        var builds = 0
        if let cached = comparisonCache[taskID], cached.tokens == tokens {
            entry = cached
        } else {
            var indexes: [TranscriptModel: TranscriptComparison.Index] = [:]
            indexes.reserveCapacity(results.count)
            for (model, result) in results {
                indexes[model] = TranscriptComparison.Index(result: result)
            }
            builds = 1
            entry = CachedComparison(tokens: tokens, indexes: indexes, differingIDsByModel: [:])
        }
        if entry.differingIDsByModel[activeModel] == nil {
            if let activeResult = results[activeModel] {
                entry.differingIDsByModel[activeModel] = TranscriptComparison.differingSegmentIDs(
                    for: activeResult,
                    against: entry.indexes
                )
            } else {
                entry.differingIDsByModel[activeModel] = []
            }
        }
        comparisonCache[taskID] = entry
        comparisonCacheOrder.removeAll { $0 == taskID }
        comparisonCacheOrder.append(taskID)
        while comparisonCacheOrder.count > maxComparisonCacheEntries {
            let evicted = comparisonCacheOrder.removeFirst()
            comparisonCache.removeValue(forKey: evicted)
        }
        return (
            TaskComparisonSnapshot(
                indexes: entry.indexes,
                differingIDsByModel: entry.differingIDsByModel,
                tokens: entry.tokens
            ),
            builds
        )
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
        let resolvedRoot = storeRoot ?? AppStoragePaths.defaultTranscriptionDirectory()
        return [resolvedRoot, resolvedRoot.appendingPathComponent("tasks")]
    }
}

struct TaskComparisonSnapshot: Sendable {
    var indexes: [TranscriptModel: TranscriptComparison.Index]
    var differingIDsByModel: [TranscriptModel: Set<Int>]
    var tokens: [TranscriptModel: UInt64]
}

@Observable @MainActor
final class TaskTranscriptSlot {
    let taskID: String
    var task: TranscriptionTask?
    var results: [TranscriptModel: TranscriptResult] = [:]
    var resultTokens: [TranscriptModel: UInt64] = [:]
    var comparison: TaskComparisonSnapshot?
    var version: UInt64 = 0

    init(taskID: String) {
        self.taskID = taskID
    }
}

@Observable @MainActor
final class TranscriptionModel {
    var inventory: TranscriptionInventory? { didSet { onInventoryChange?(inventory) } }
    var tasks: [TranscriptionTask] = [] { didSet { rebuildTaskLookup(); onTasksChange?(tasks) } }
    var results: [String: [TranscriptModel: TranscriptResult]] = [:] {
        didSet { syncSlotsFromResults(previousResults: oldValue) }
    }
    var message: String?
    var busy = false
    var updating = false
    private(set) var fileConnectionVerified = false
    private(set) var stateLoaded = false
    var existingModels: [String: LocalInstallation] = [:]

    @ObservationIgnored var onStateChange: (() -> Void)?
    @ObservationIgnored var onInventoryChange: ((TranscriptionInventory?) -> Void)?
    @ObservationIgnored var onTasksChange: (([TranscriptionTask]) -> Void)?

    var updateBusy: Bool {
        !stateLoaded || busy || tasks.contains { !$0.finished }
            || inventory?.installations.contains { ["installing", "validating"].contains($0.state) } == true
    }
    var needsPolling: Bool {
        tasks.contains { !$0.finished }
            || inventory?.installations.contains { ["installing", "validating"].contains($0.state) } == true
    }

    @ObservationIgnored let worker: TranscriptionWorker
    @ObservationIgnored private let pollInterval: Duration
    @ObservationIgnored private var polling = false
    @ObservationIgnored private var pollingWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var operationRevision = 0
    @ObservationIgnored private nonisolated(unsafe) var timer: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var launchTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var watcherDebounceTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var directoryWatchers: [DirectoryWatcher] = []
    @ObservationIgnored private var monitoringStarted = false
    @ObservationIgnored private var monitoringGeneration: UInt64 = 0
    @ObservationIgnored private var pendingExternalRefresh = false
    @ObservationIgnored private var pendingCredentialRefresh = false
    @ObservationIgnored private var existingRoot: URL?
    @ObservationIgnored private var lastReportedUpdateBusy: Bool?

    @ObservationIgnored private var slots: [String: TaskTranscriptSlot] = [:]
    @ObservationIgnored private var resultTokens: [String: [TranscriptModel: UInt64]] = [:]
    @ObservationIgnored private var applyingSnapshotResults = false
    @ObservationIgnored private var pendingSnapshotTokens: [String: [TranscriptModel: UInt64]]?
    @ObservationIgnored private var manualTokenCounter: UInt64 = 1 << 48
    private(set) var taskLookupRevision: UInt64 = 0
    private(set) var sessionVersions: [String: UInt64] = [:]
    @ObservationIgnored private var canonicalInputPaths: [String: String] = [:]
    @ObservationIgnored private var tasksByCanonicalPath: [String: TranscriptionTask] = [:]
    @ObservationIgnored private var tasksBySessionID: [String: TranscriptionTask] = [:]
    @ObservationIgnored private var mainComparisonOrder: [String] = []
    @ObservationIgnored private let maxComparisonCacheEntries = 6
    @ObservationIgnored private var inFlightComparisons: Set<ComparisonRequestKey> = []
    private(set) var comparisonBuildCount = 0

    private struct ComparisonRequestKey: Hashable {
        let taskID: String
        let activeModel: TranscriptModel
        let tokens: [TranscriptModel: UInt64]
    }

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
                if url.startAccessingSecurityScopedResource() { existingRoot = url }
            } catch {
                UserDefaults.standard.removeObject(forKey: "transcriptionModelBookmark")
            }
        }
        monitoringStarted = true
        monitoringGeneration &+= 1
        let generation = monitoringGeneration
        launchTask?.cancel()
        launchTask = Task { [weak self] in
            guard let self else { return }
            self.worker.prepareWatchedDirectories()
            guard self.isMonitoringActive(generation: generation) else { return }
            self.startDirectoryWatchers(generation: generation)
            _ = await self.refresh()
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
                let pathsChanged = canonicalInputPaths != snapshot.canonicalInputPaths
                canonicalInputPaths = snapshot.canonicalInputPaths
                if self.tasks != snapshot.tasks {
                    self.tasks = snapshot.tasks
                } else if pathsChanged {
                    rebuildTaskLookup()
                }
                if self.results != snapshot.results || self.resultTokens != snapshot.resultTokens {
                    applyingSnapshotResults = true
                    pendingSnapshotTokens = snapshot.resultTokens
                    self.results = snapshot.results
                    pendingSnapshotTokens = nil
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

    private func syncSlotsFromResults(previousResults: [String: [TranscriptModel: TranscriptResult]]) {
        if applyingSnapshotResults, let snapshotTokens = pendingSnapshotTokens {
            resultTokens = snapshotTokens
        } else {
            var nextTokens = resultTokens
            for (taskID, prevModels) in previousResults where results[taskID] == nil {
                _ = prevModels
                nextTokens.removeValue(forKey: taskID)
            }
            for (taskID, currentModels) in results {
                let prevModels = previousResults[taskID] ?? [:]
                var taskTokens = nextTokens[taskID] ?? [:]
                for model in Array(taskTokens.keys) where currentModels[model] == nil {
                    taskTokens.removeValue(forKey: model)
                }
                for (model, result) in currentModels {
                    if prevModels[model] != result || taskTokens[model] == nil {
                        manualTokenCounter &+= 1
                        taskTokens[model] = manualTokenCounter
                    }
                }
                nextTokens[taskID] = taskTokens
            }
            resultTokens = nextTokens
        }

        let tasksByID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        let allIDs = Set(slots.keys).union(results.keys)
        var touchedSessions: Set<String> = []
        for taskID in allIDs {
            let newTaskResults = results[taskID] ?? [:]
            let newTaskTokens = resultTokens[taskID] ?? [:]
            let existingSlot = slots[taskID]
            let changed = existingSlot == nil || existingSlot?.results != newTaskResults || existingSlot?.resultTokens != newTaskTokens
            if changed {
                if let sessionID = tasksByID[taskID]?.sessionID {
                    touchedSessions.insert(sessionID)
                }
                if let slot = existingSlot {
                    slot.results = newTaskResults
                    slot.resultTokens = newTaskTokens
                    if slot.comparison?.tokens != newTaskTokens {
                        slot.comparison = nil
                        mainComparisonOrder.removeAll { $0 == taskID }
                    }
                    slot.version &+= 1
                }
            }
        }
        for sessionID in touchedSessions {
            sessionVersions[sessionID, default: 0] &+= 1
        }
    }

    func slot(for taskID: String) -> TaskTranscriptSlot {
        if let existing = slots[taskID] { return existing }
        let created = TaskTranscriptSlot(taskID: taskID)
        created.task = tasks.first { $0.id == taskID }
        created.results = results[taskID] ?? [:]
        created.resultTokens = resultTokens[taskID] ?? [:]
        slots[taskID] = created
        return created
    }

    func sessionVersion(for sessionID: String, inputPath: String) -> UInt64 {
        _ = taskLookupRevision
        let sessionCounter = sessionVersions[sessionID] ?? 0
        let fallbackTaskVersion = task(for: inputPath, sessionID: sessionID).map { slot(for: $0.id).version } ?? 0
        return sessionCounter &+ fallbackTaskVersion
    }

    private func canonicalPath(for path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private func rebuildTaskLookup() {
        var byPath: [String: TranscriptionTask] = [:]
        var bySession: [String: TranscriptionTask] = [:]
        var touchedSessions: Set<String> = []
        byPath.reserveCapacity(tasks.count)
        let tasksByID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })

        for task in tasks {
            if let sessionID = task.sessionID {
                if bySession[sessionID.lowercased()] == nil {
                    bySession[sessionID.lowercased()] = task
                }
                touchedSessions.insert(sessionID)
            }
            let key = canonicalInputPaths[task.id] ?? canonicalPath(for: task.inputPath)
            if byPath[key] == nil {
                byPath[key] = task
            }
        }

        for (taskID, slot) in slots {
            let nextTask = tasksByID[taskID]
            if slot.task != nextTask {
                slot.task = nextTask
                slot.version &+= 1
            }
        }
        for sessionID in touchedSessions {
            sessionVersions[sessionID, default: 0] &+= 1
        }

        tasksByCanonicalPath = byPath
        tasksBySessionID = bySession
        taskLookupRevision &+= 1
    }

    func task(for item: RecordingItem) -> TranscriptionTask? {
        let current = task(for: item.id, sessionID: item.snapshot.sessionID)
        if let current, item.owns(current), item.legacyTaskIDs == nil { return current }
        if current == nil && item.legacyTaskIDs == nil { return nil }
        return tasks.first(where: item.owns)
    }

    func task(for path: String, sessionID: String? = nil) -> TranscriptionTask? {
        _ = taskLookupRevision
        let pathMatch = tasksByCanonicalPath[canonicalPath(for: path)].flatMap { task -> TranscriptionTask? in
            if let owner = task.sessionID, let sessionID, owner.caseInsensitiveCompare(sessionID) != .orderedSame { return nil }
            return task
        }
        let sessionMatch = sessionID.flatMap { tasksBySessionID[$0.lowercased()] }
        switch (pathMatch, sessionMatch) {
        case let (p?, s?):
            if p.id == s.id { return p }
            return p.createdAt >= s.createdAt ? p : s
        case let (p?, nil):
            return p
        case let (nil, s?):
            return s
        case (nil, nil):
            return nil
        }
    }

    private func storeComparisonSnapshot(_ snapshot: TaskComparisonSnapshot, for taskID: String) {
        let slot = slot(for: taskID)
        if var existing = slot.comparison, existing.tokens == snapshot.tokens {
            for (model, diffs) in snapshot.differingIDsByModel {
                existing.differingIDsByModel[model] = diffs
            }
            slot.comparison = existing
        } else {
            slot.comparison = snapshot
        }
        mainComparisonOrder.removeAll { $0 == taskID }
        mainComparisonOrder.append(taskID)
        while mainComparisonOrder.count > maxComparisonCacheEntries {
            let evicted = mainComparisonOrder.removeFirst()
            slots[evicted]?.comparison = nil
        }
    }

    func comparison(
        for taskID: String,
        activeModel: TranscriptModel
    ) -> (indexes: [TranscriptModel: TranscriptComparison.Index], differingIDs: Set<Int>) {
        let slot = slot(for: taskID)
        let currentTokens = resultTokens[taskID] ?? [:]
        guard !slot.results.isEmpty else { return ([:], []) }
        if let cached = slot.comparison,
           cached.tokens == currentTokens,
           let diffs = cached.differingIDsByModel[activeModel] {
            return (cached.indexes, diffs)
        }
        scheduleComparisonBuild(for: taskID, activeModel: activeModel, results: slot.results, tokens: currentTokens)
        return ([:], [])
    }

    private func scheduleComparisonBuild(
        for taskID: String,
        activeModel: TranscriptModel,
        results: [TranscriptModel: TranscriptResult],
        tokens: [TranscriptModel: UInt64]
    ) {
        let reqKey = ComparisonRequestKey(taskID: taskID, activeModel: activeModel, tokens: tokens)
        guard !inFlightComparisons.contains(reqKey) else { return }
        inFlightComparisons.insert(reqKey)
        Task { [weak self] in
            guard let self else { return }
            let built = await self.worker.buildComparison(
                taskID: taskID,
                activeModel: activeModel,
                results: results,
                tokens: tokens
            )
            self.inFlightComparisons.remove(reqKey)
            self.comparisonBuildCount += built.builds
            guard (self.resultTokens[taskID] ?? [:]) == tokens else { return }
            self.storeComparisonSnapshot(built.snapshot, for: taskID)
        }
    }

    func prepareComparison(for taskID: String, activeModel: TranscriptModel) async {
        let taskResults = results[taskID] ?? [:]
        let currentTokens = resultTokens[taskID] ?? [:]
        guard !taskResults.isEmpty else { return }
        let slot = slot(for: taskID)
        if let cached = slot.comparison,
           cached.tokens == currentTokens,
           cached.differingIDsByModel[activeModel] != nil {
            return
        }
        let built = await worker.buildComparison(
            taskID: taskID,
            activeModel: activeModel,
            results: taskResults,
            tokens: currentTokens
        )
        comparisonBuildCount += built.builds
        guard (resultTokens[taskID] ?? [:]) == currentTokens else { return }
        storeComparisonSnapshot(built.snapshot, for: taskID)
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

extension RecordingItem {
    func owns(_ task: TranscriptionTask) -> Bool {
        if let session = task.sessionID { return session.caseInsensitiveCompare(snapshot.sessionID) == .orderedSame }
        return task.inputPath == id || legacyTaskIDs?.contains(task.id) == true
    }
}
