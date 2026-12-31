import CaptureSupport
import Darwin
import Foundation
import Testing
@testable import MeetingTapeCore

private final class TestStream: CaptureStream, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [CapturedAudio] = []
    private var switched = false
    private var callbackError = MTCaptureNoError
    private var receivedAudio: Bool
    private var configurationChanged = false
    private let onStop: @Sendable (TestStream) -> String?
    let began = DispatchSemaphore(value: 0)

    init(receivedAudio: Bool = true, onStop: @escaping @Sendable (TestStream) -> String? = { _ in nil }) {
        self.receivedAudio = receivedAudio
        self.onStop = onStop
    }

    func begin() { began.signal() }
    func quiesce() {}
    func status() -> MTStreamStatus {
        lock.withLock {
            MTStreamStatus(callbackError: callbackError, secondsSinceCallback: 0,
                           receivedAudio: receivedAudio, configurationChanged: configurationChanged)
        }
    }
    func needsRefresh() -> Bool { lock.withLock { switched || configurationChanged } }
    func stop() -> String? { onStop(self) }

    func markSwitch(_ value: Bool) { lock.withLock { switched = value } }
    func markConfigurationChanged(_ value: Bool) { lock.withLock { configurationChanged = value } }
    func setReceivedAudio(_ value: Bool) { lock.withLock { receivedAudio = value } }
    func setError(_ error: MTCaptureCallbackError, configurationChanged: Bool = false) {
        lock.withLock {
            callbackError = error
            self.configurationChanged = configurationChanged
        }
    }
    func append(_ source: AudioSource, sample: Float, generation: UInt64 = 1,
                hostTime: UInt64 = 1, sampleRate: Double = 48_000, count: Int = 1) {
        lock.withLock {
            chunks.append(CapturedAudio(source: source, hostTime: hostTime, sampleRate: sampleRate,
                                        channels: 1, generation: generation, samples: Array(repeating: sample, count: count)))
        }
    }
    func drain() -> [CapturedAudio] {
        lock.withLock {
            let drained = chunks
            chunks.removeAll()
            return drained
        }
    }
}

private final class CaptureGate: Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)

    func block(for limit: DispatchTimeInterval = .seconds(3)) {
        entered.signal()
        #expect(release.wait(timeout: .now() + limit) == .success)
    }

    func waitForEntry() throws {
        try #require(entered.wait(timeout: .now() + .seconds(1)) == .success)
    }

    func waitForEntry() async throws {
        try await waitForSession(for: .seconds(2)) { entered.wait(timeout: .now()) == .success }
    }

    func open() { release.signal() }
}

private func waitForCapture(_ condition: () -> Bool) throws {
    let deadline = DispatchTime.now() + .seconds(1)
    while !condition(), DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.005) }
    try #require(condition())
}

@Test func microphoneReconnectDoesNotHoldTheSystemSourceOrLoseOldFramesDuringStop() throws {
    let retirement = CaptureGate()
    let factory = CaptureGate()
    let oldSystem = TestStream()
    let newSystem = TestStream()
    let oldMic = TestStream { stream in
        retirement.block()
        stream.append(.microphone, sample: 0.25)
        return nil
    }
    let newMic = TestStream()
    let capture = AudioCapture(stopWait: .milliseconds(100)) { source, generation in
        if source == .system { return generation == 1 ? oldSystem : newSystem }
        if generation == 1 { return oldMic }
        factory.block()
        return newMic
    }
    defer { retirement.open(); factory.open(); capture.stop() }

    try capture.start()
    oldMic.markSwitch(true)
    capture.refreshIfNeeded()
    try retirement.waitForEntry()

    oldSystem.append(.system, sample: 0.5)
    #expect(capture.drain().map(\.samples) == [[0.5]])
    #expect(capture.health().systemAvailable)
    #expect(!capture.health().microphoneAvailable)
    oldSystem.markSwitch(true)
    capture.refreshIfNeeded()
    try #require(newSystem.began.wait(timeout: .now() + .seconds(1)) == .success)
    newSystem.append(.system, sample: 0.75, generation: 2)

    retirement.open()
    try factory.waitForEntry()
    let beforeStop = ProcessInfo.processInfo.systemUptime
    capture.stop()
    #expect(ProcessInfo.processInfo.systemUptime - beforeStop < 0.75)
    let chunks = capture.drain()
    #expect(chunks.map(\.samples) == [[0.75], [0.25]])
    #expect(chunks.map(\.generation) == [2, 1])
    #expect(capture.drain().isEmpty)
    #expect(capture.health().fatalError == nil)
    factory.open()
    #expect(newMic.began.wait(timeout: .now() + .milliseconds(100)) == .timedOut)
}

@Test func wakingPreservesCleanupFailureFromACancelledFactory() throws {
    let factory = CaptureGate()
    let oldMic = TestStream()
    let wakingSystem = TestStream()
    let capture = AudioCapture(stopWait: .milliseconds(75)) { source, generation in
        if source == .system { return generation == 1 ? TestStream() : wakingSystem }
        if generation == 1 { return oldMic }
        if generation == 2 {
            factory.block()
            throw CaptureOpenFailure(description: "failed to dispose the partially created input", cleanupFailed: true)
        }
        Issue.record("Microphone must not retry a failed cleanup")
        return TestStream()
    }
    defer { factory.open(); capture.stop() }

    try capture.start()
    oldMic.markSwitch(true)
    capture.refreshIfNeeded()
    try factory.waitForEntry()
    capture.stop()
    try capture.beginRun()
    try #require(wakingSystem.began.wait(timeout: .now() + .seconds(1)) == .success)
    #expect(capture.health().systemAvailable)
    factory.open()

    try waitForCapture { capture.health().fatalError != nil }
    #expect(capture.health().fatalError == "failed to dispose the partially created input")
    capture.stop()
    #expect(throws: CaptureOpenFailure.self) { try capture.beginRun() }
}

@Test func cancelledSuccessfulFactoryRetiresWithoutBeginningAndReportsTeardownError() throws {
    let factory = CaptureGate()
    let oldMic = TestStream()
    let cancelled = TestStream { _ in "could not close unused replacement" }
    let capture = AudioCapture(stopWait: .milliseconds(75)) { source, generation in
        if source == .system { return TestStream() }
        if generation == 1 { return oldMic }
        factory.block()
        return cancelled
    }
    defer { factory.open(); capture.stop() }

    try capture.start()
    oldMic.markSwitch(true)
    capture.refreshIfNeeded()
    try factory.waitForEntry()
    capture.stop()
    factory.open()
    try waitForCapture { capture.health().fatalError != nil }
    #expect(capture.health().fatalError == "could not close unused replacement")
    #expect(cancelled.began.wait(timeout: .now()) == .timedOut)
}

@Test(arguments: [MTCaptureInvalidTimestamp, MTCaptureInvalidLayout])
func confirmedDefaultInputChangeMakesInvalidCallbackRetryable(error: MTCaptureCallbackError) throws {
    let oldMic = TestStream { stream in
        stream.markSwitch(false)
        stream.append(.microphone, sample: 0.125)
        return nil
    }
    let newMic = TestStream()
    let capture = AudioCapture { source, generation in
        source == .system ? TestStream() : (generation == 1 ? oldMic : newMic)
    }
    try capture.start()
    oldMic.markSwitch(true)
    oldMic.setError(error) // HAL changed before the engine delivered a notification.
    #expect(capture.health().fatalError == nil)
    try #require(newMic.began.wait(timeout: .now() + .seconds(1)) == .success)
    #expect(capture.health().microphoneAvailable)
    #expect(capture.health().fatalError == nil)
    #expect(capture.drain().map(\.samples) == [[0.125]])
}

@Test(arguments: [MTCaptureInvalidTimestamp, MTCaptureInvalidLayout])
func invalidMicrophoneCallbackWithoutEvidenceOfASwitchIsFatal(error: MTCaptureCallbackError) throws {
    let mic = TestStream()
    let capture = AudioCapture { source, generation in
        if source == .system { return TestStream() }
        #expect(generation == 1)
        return mic
    }
    try capture.start()
    mic.setError(error)
    try waitForCapture { capture.health().fatalError != nil }
    #expect(capture.health().fatalError?.hasPrefix("microphone: ") == true)
    #expect(!capture.health().microphoneAvailable)
}

@Test func teardownConfigurationChangeCannotMaskANormalStopCallbackError() throws {
    let mic = TestStream { stream in
        stream.append(.microphone, sample: 0.375)
        stream.setError(MTCaptureInvalidLayout, configurationChanged: true)
        return nil
    }
    let capture = AudioCapture { source, _ in source == .system ? TestStream() : mic }
    try capture.start()
    capture.stop()
    #expect(capture.drain().map(\.samples) == [[0.375]])
    #expect(capture.health().fatalError == "microphone: The audio callback supplied an unsupported layout")
}

@Test func oldStreamTeardownFailureAndTailRemainObservableWhenStopOverlapsReconnect() throws {
    let retirement = CaptureGate()
    let mic = TestStream { stream in
        retirement.block()
        stream.append(.microphone, sample: 0.625)
        return "input retirement failed"
    }
    let capture = AudioCapture(stopWait: .milliseconds(75)) { source, generation in
        #expect(generation == 1)
        return source == .system ? TestStream() : mic
    }
    defer { retirement.open(); capture.stop() }

    try capture.start()
    mic.markSwitch(true)
    capture.refreshIfNeeded()
    try retirement.waitForEntry()
    capture.stop()
    #expect(capture.health().fatalError?.contains("did not finish before stop") == true)
    retirement.open()
    try waitForCapture { capture.health().fatalError == "input retirement failed" }
    #expect(capture.drain().map(\.samples) == [[0.625]])
}

private func waitForSession(for duration: Duration, _ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + duration
    while !condition() {
        try #require(clock.now < deadline, "Recording state did not reach the expected condition")
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Test func recordingKeepsCheckpointingThroughAReplacementThatOutlastsTheWatchdogBudget() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let factory = CaptureGate()
    let system = TestStream()
    let microphone = TestStream()
    let capture = AudioCapture(stopWait: .milliseconds(100)) { source, generation in
        if source == .system { return system }
        if generation == 1 { return microphone }
        factory.block(for: .seconds(8))
        return TestStream()
    }
    let session = RecordingSession(capture: capture)
    defer { factory.open(); _ = try? session.stop() }
    _ = try session.start(RecordingConfiguration(outputDirectory: root.path))
    microphone.markSwitch(true)
    try await factory.waitForEntry()
    let before = session.snapshot().committedSeconds
    system.append(.system, sample: 0.25, hostTime: mach_absolute_time(), count: 480)

    try await waitForSession(for: .seconds(6)) {
        session.snapshot().committedSeconds >= before + 3.6
    }
    let interrupted = session.snapshot()
    #expect(interrupted.state == .interrupted)
    #expect(interrupted.systemAvailable)
    #expect(!interrupted.microphoneAvailable)

    let saved = try session.stop()
    #expect(saved.state == .completed)
    #expect(saved.committedSeconds >= interrupted.committedSeconds)
    let output = try #require(saved.outputPath)
    #expect(FileManager.default.isReadableFile(atPath: output))
}

@Test func recordingStopRetainsRecoveryWhenTheWatchdogExpiresDuringTeardown() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let retirement = CaptureGate()
    let microphone = TestStream { _ in retirement.block(for: .seconds(8)); return nil }
    let capture = AudioCapture(stopWait: .seconds(7)) { source, _ in source == .system ? TestStream() : microphone }
    let session = RecordingSession(capture: capture)
    let initial = try session.start(RecordingConfiguration(outputDirectory: root.path))
    let stopping = Task.detached { Result { try session.stop() } }
    do {
        try await retirement.waitForEntry()
        try await waitForSession(for: .seconds(5)) {
            session.snapshot().failureReason?.contains("preservation exceeded") == true
        }
    } catch {
        retirement.open()
        _ = await stopping.value
        throw error
    }
    retirement.open()
    let finished = await stopping.value
    #expect(throws: MeetingTapeError.self) { try finished.get() }
    #expect(session.snapshot().state == .failed)
    #expect(FileManager.default.fileExists(atPath: initial.recoveryPath))
    #expect(session.snapshot().outputPath == nil)
}


@Test func concurrentLargeRecoveryVsLiveRecordingBenchmark() async throws {
    let heavy = ProcessInfo.processInfo.environment["MEETINGTAPE_CONCURRENCY_BENCH"] == "1"
    let recoverySeconds = heavy ? 3600 : 10 // 60 min (~1.38 GB CAF + 0.69 GB raw) in bench mode; 10s in fast CI
    let keepRaw = heavy
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-conc-bench-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // 1. Seed large recovery directory
    let oldDir = root.appendingPathComponent(".meetingtape-large-old.recovery")
    try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
    let prepStart = ProcessInfo.processInfo.systemUptime
    do {
        var snap = SessionSnapshot(sessionID: "large-old", recoveryPath: oldDir.path)
        snap.state = .failed
        let store = try RecoveryStore(directory: oldDir, keepRaw: keepRaw, snapshot: snap)
        // Build a 1-second reusable stereo + mic chunk (48,000 frames)
        var stereoChunk = [Float](repeating: 0, count: 48_000 * 2)
        var micChunk = [Float](repeating: 0, count: 48_000)
        for i in 0..<48_000 {
            let t = Double(i) / 48_000.0
            stereoChunk[i * 2] = Float(0.2 * sin(2 * .pi * 440 * t))
            stereoChunk[i * 2 + 1] = Float(0.18 * sin(2 * .pi * 660 * t))
            micChunk[i] = Float(0.18 * sin(2 * .pi * 660 * t))
        }
        for sec in 0..<recoverySeconds {
            try store.append(stereo: stereoChunk, rawMicrophone: keepRaw ? micChunk : nil, at: Int64(sec) * 48_000)
        }
        snap.elapsedSeconds = Double(recoverySeconds)
        try store.checkpoint(snap)
    }
    let prepElapsed = ProcessInfo.processInfo.systemUptime - prepStart

    // 2. Start a real live RecordingSession feeding 48kHz audio every 10ms (with real APM + RecoveryStore fsync checkpoints)
    let system = TestStream()
    let microphone = TestStream()
    let capture = AudioCapture(stopWait: .milliseconds(100)) { source, _ in
        source == .system ? system : microphone
    }
    let session = RecordingSession(capture: capture)
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    let ticksPerFrame = (1_000_000_000.0 / 48_000.0) * Double(timebase.denom) / Double(timebase.numer)
    let originHostTime = mach_absolute_time()
    _ = try session.start(RecordingConfiguration(outputDirectory: root.path, keepRawMicrophone: keepRaw))
    let feeder = Task.detached(priority: .high) {
        var nextFrame: Int64 = 0
        while !Task.isCancelled {
            let now = mach_absolute_time()
            let elapsedTicks = Double(now >= originHostTime ? now - originHostTime : 0)
            let targetFrame = Int64(elapsedTicks / ticksPerFrame)
            while nextFrame + 480 <= targetFrame {
                let packetHostTime = originHostTime + UInt64(Double(nextFrame) * ticksPerFrame)
                system.append(.system, sample: 0.15, hostTime: packetHostTime, count: 480)
                microphone.append(.microphone, sample: 0.12, hostTime: packetHostTime, count: 480)
                nextFrame += 480
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // 3. Concurrently launch low-QoS (.utility) recovery of the large recovery directory
    let recoverStart = ProcessInfo.processInfo.systemUptime
    let recoveryTask = Task.detached(priority: .utility) {
        try RecordingRecovery.recover(directory: oldDir.path, outputDirectory: root.path)
    }

    // 4. Sample live RecordingSession commit intervals while recovery runs
    var lastCommitted = session.snapshot().committedSeconds
    var lastCommitUptime = ProcessInfo.processInfo.systemUptime
    var commitGaps: [Double] = []
    let recoveryFinished = DispatchSemaphore(value: 0)
    let recoveryMonitor = Task.detached(priority: .utility) {
        let result = try await recoveryTask.value
        recoveryFinished.signal()
        return result
    }

    let minLiveSeconds: Double = 1.0
    let liveStart = ProcessInfo.processInfo.systemUptime
    var finished = false
    while !finished || (ProcessInfo.processInfo.systemUptime - liveStart) < minLiveSeconds {
        if !finished && recoveryFinished.wait(timeout: .now()) == .success { finished = true }
        let snap = session.snapshot()
        #expect(snap.state != .failed, "Live session failed during concurrent recovery: \(snap.failureReason ?? "")")
        let now = ProcessInfo.processInfo.systemUptime
        if snap.committedSeconds > lastCommitted {
            commitGaps.append(now - lastCommitUptime)
            lastCommitted = snap.committedSeconds
            lastCommitUptime = now
        }
        try await Task.sleep(for: .milliseconds(20))
    }

    let recovered = try await recoveryMonitor.value
    let recoverDuration = ProcessInfo.processInfo.systemUptime - recoverStart

    // Stop live feeder & session cleanly
    feeder.cancel()
    _ = await feeder.result
    let liveResult = try session.stop()

    let sortedGaps = commitGaps.sorted()
    let maxGap = sortedGaps.last ?? 0
    let p95Gap = sortedGaps.isEmpty ? 0 : sortedGaps[min(sortedGaps.count - 1, Int(Double(sortedGaps.count) * 0.95))]
    let avgGap = sortedGaps.isEmpty ? 0 : sortedGaps.reduce(0, +) / Double(sortedGaps.count)

    print(String(
        format: "[CONC_BENCH] recoveryAudio=%ds keepRaw=%@ prep=%.2fs recoverWall=%.2fs liveElapsed=%.2fs commits=%d avgGap=%.3fs p95Gap=%.3fs maxGap=%.3fs watchdogBudget=3.500s degraded=%d interruptions=%d",
        recoverySeconds, keepRaw ? "true" : "false", prepElapsed, recoverDuration,
        liveResult.elapsedSeconds, commitGaps.count, avgGap, p95Gap, maxGap,
        liveResult.degradedIntervals.count, liveResult.interruptions.count
    ))

    let apmDegradations = liveResult.degradedIntervals.filter { $0.reason.contains("speech processing") }
    let realInterruptions = liveResult.interruptions.filter { !$0.reason.contains("Capture is stopped") && $0.endSeconds > 0.05 }
    print("[CONC_BENCH_DETAIL] apmDegradations=\(apmDegradations.count) totalDegraded=\(liveResult.degradedIntervals.count) nonStopInterruptions=\(realInterruptions.count)")
    #expect(recovered.state == .completed)
    #expect(liveResult.state == .completed)
    #expect(apmDegradations.isEmpty)
    #expect(realInterruptions.isEmpty)
    #expect(maxGap < 2.0) // Well below the 3.5s preservation watchdog budget!
}


@Test func configurationChangeTriggersImmediateReconnectFromHealthPoll() throws {
    let oldMic = TestStream()
    let newMic = TestStream()
    let capture = AudioCapture { source, generation in
        source == .system ? TestStream() : (generation == 1 ? oldMic : newMic)
    }
    defer { capture.stop() }

    try capture.start()
    oldMic.markConfigurationChanged(true)
    #expect(!capture.health().microphoneAvailable)
    try #require(newMic.began.wait(timeout: .now() + .seconds(1)) == .success)
    try waitForCapture { capture.health().microphoneAvailable }
    #expect(capture.health().fatalError == nil)
}

@Test func startupRecoversFromBluetoothConfigurationChangeWhileSystemAudioExceedsTwoSeconds() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-bt-startup-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let system = TestStream()
    let oldMic = TestStream(receivedAudio: false)
    let newMic = TestStream(receivedAudio: false)
    let releaseReplacement = CaptureGate()
    let capture = AudioCapture(stopWait: .milliseconds(100)) { source, generation in
        if source == .system { return system }
        if generation == 1 { return oldMic }
        releaseReplacement.block(for: .seconds(5))
        return newMic
    }
    let session = RecordingSession(capture: capture, startupTimeout: 5)
    defer { releaseReplacement.open(); _ = try? session.stop() }

    let feeder = Task.detached(priority: .high) {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticksPerFrame = (1.0 / 48_000.0) / (Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000.0)
        var nextSystemFrame: Int64 = 0
        let origin = mach_absolute_time()
        while !Task.isCancelled {
            let now = mach_absolute_time()
            let target = Int64(Double(now >= origin ? now - origin : 0) / ticksPerFrame)
            while nextSystemFrame + 480 <= target {
                let hostTime = origin + UInt64(Double(nextSystemFrame) * ticksPerFrame)
                system.append(.system, sample: 0.15, hostTime: hostTime, count: 480)
                nextSystemFrame += 480
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    let startTask = Task.detached {
        try session.start(RecordingConfiguration(outputDirectory: root.path))
    }

    try await waitForSession(for: .seconds(1)) { oldMic.began.wait(timeout: .now()) == .success }
    oldMic.markConfigurationChanged(true)
    try await releaseReplacement.waitForEntry()
    try await Task.sleep(for: .milliseconds(2250))
    releaseReplacement.open()
    try await waitForSession(for: .seconds(1)) { newMic.began.wait(timeout: .now()) == .success }
    newMic.setReceivedAudio(true)
    newMic.append(.microphone, sample: 0.1, generation: 2, hostTime: mach_absolute_time(), sampleRate: 16_000, count: 320)

    let started = try await startTask.value
    #expect(started.state == .recording)
    #expect(started.systemAvailable)
    #expect(started.microphoneAvailable)

    for _ in 0..<6 {
        newMic.append(.microphone, sample: 0.2, generation: 2, hostTime: mach_absolute_time(), sampleRate: 16_000, count: 320)
        try await Task.sleep(for: .milliseconds(20))
    }

    feeder.cancel()
    _ = await feeder.result
    let saved = try session.stop()
    #expect(saved.state == .completed)
    let output = try #require(saved.outputPath)
    #expect(FileManager.default.isReadableFile(atPath: output))
}

@Test func startupRetriesTransientMicrophoneOpenFailure() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-retry-startup-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let system = TestStream()
    let mic = TestStream()
    let capture = AudioCapture(stopWait: .milliseconds(100)) { source, generation in
        if source == .system { return system }
        if generation == 1 {
            throw CaptureOpenFailure(description: "Default microphone changed while capture was starting", cleanupFailed: false)
        }
        return mic
    }
    let session = RecordingSession(capture: capture, startupTimeout: 3)
    defer { _ = try? session.stop() }

    let before = ProcessInfo.processInfo.systemUptime
    let started = try session.start(RecordingConfiguration(outputDirectory: root.path))
    #expect(started.state == .recording)
    #expect(ProcessInfo.processInfo.systemUptime - before < 1.5)
    let saved = try session.stop()
    #expect(saved.state == .completed)
}

@Test func startupFailsImmediatelyOnFatalCleanupFailure() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-fatal-startup-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let capture = AudioCapture(stopWait: .milliseconds(100)) { source, generation in
        if source == .system { return TestStream() }
        if generation == 1 {
            throw CaptureOpenFailure(description: "failed to clean up broken input", cleanupFailed: true)
        }
        Issue.record("Must not retry after cleanupFailed")
        return TestStream()
    }
    let session = RecordingSession(capture: capture, startupTimeout: 5)
    let before = ProcessInfo.processInfo.systemUptime
    #expect(throws: MeetingTapeError.self) {
        _ = try session.start(RecordingConfiguration(outputDirectory: root.path))
    }
    #expect(ProcessInfo.processInfo.systemUptime - before < 1.0)
}
