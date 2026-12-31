import CaptureSupport
import Foundation

struct CapturedAudio {
    let source: AudioSource
    let hostTime: UInt64
    let sampleRate: Double
    let channels: Int
    let generation: UInt64
    let samples: [Float]
}

struct CaptureHealth {
    let systemAvailable: Bool
    let microphoneAvailable: Bool
    let systemReason: String?
    let microphoneReason: String?
    let fatalError: String?
}

struct CaptureOpenFailure: Error, CustomStringConvertible {
    let description: String
    var cleanupFailed = false
}

protocol CaptureStream: Sendable {
    func begin()
    func quiesce()
    func status() -> MTStreamStatus
    func needsRefresh() -> Bool
    func drain() -> [CapturedAudio]
    func stop() -> String?
}

private final class NativeCaptureStream: CaptureStream, @unchecked Sendable {
    private let source: AudioSource
    private let stream: MTStreamRef

    init(source: AudioSource, generation: UInt64) throws {
        var cleanupFailed = false
        var message = [CChar](repeating: 0, count: 1024)
        let nativeSource = source == .system ? MTCaptureSystem : MTCaptureMicrophone
        guard let stream = MTStreamCreate(nativeSource, generation, &cleanupFailed, &message, message.count) else {
            throw CaptureOpenFailure(description: Self.decode(message), cleanupFailed: cleanupFailed)
        }
        self.source = source
        self.stream = stream
    }

    deinit { MTStreamDestroy(stream) }

    func begin() { MTStreamBegin(stream) }
    func quiesce() { MTStreamQuiesce(stream) }
    func status() -> MTStreamStatus { MTStreamPoll(stream) }
    func needsRefresh() -> Bool { MTStreamNeedsRefresh(stream) }

    func stop() -> String? {
        var message = [CChar](repeating: 0, count: 1024)
        return MTStreamStop(stream, &message, message.count) ? nil : Self.decode(message)
    }

    func drain() -> [CapturedAudio] {
        var chunks: [CapturedAudio] = []
        var info = MTChunkInfo()
        while MTStreamPeek(stream, &info) {
            let count = Int(info.frames) * Int(info.channels)
            var samples = [Float](repeating: 0, count: count)
            let read = samples.withUnsafeMutableBufferPointer {
                MTStreamRead(stream, $0.baseAddress, UInt32(count), &info)
            }
            guard read else { break }
            chunks.append(CapturedAudio(
                source: source, hostTime: info.hostTime, sampleRate: info.sampleRate,
                channels: Int(info.channels), generation: info.generation, samples: samples
            ))
        }
        return chunks
    }

    private static func decode(_ message: [CChar]) -> String {
        String(decoding: message.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

final class AudioCapture {
    typealias StreamFactory = @Sendable (AudioSource, UInt64) throws -> any CaptureStream

    private let system: SourceCapture
    private let microphone: SourceCapture
    private let stopWait: DispatchTimeInterval
    private var running = false

    init(stopWait: DispatchTimeInterval = .milliseconds(650), makeStream: @escaping StreamFactory = {
        try NativeCaptureStream(source: $0, generation: $1)
    }) {
        system = SourceCapture(source: .system, makeStream: makeStream)
        microphone = SourceCapture(source: .microphone, makeStream: makeStream)
        self.stopWait = stopWait
    }

    deinit { stop() }

    func start(beforeReceiving: () -> Void = {}) throws {
        guard !running else { return }
        try beginRun(receiving: false)
        let deadline = DispatchTime.now() + .seconds(10)
        do {
            try system.waitForInitialStream(until: deadline)
            try microphone.waitForInitialStream(until: deadline)
            beforeReceiving()
            system.beginReceiving()
            microphone.beginReceiving()
        } catch {
            stop()
            throw error
        }
    }

    func beginRun() throws {
        try beginRun(receiving: true)
    }

    private func beginRun(receiving: Bool) throws {
        guard !running else { return }
        if let fatal = health().fatalError { throw CaptureOpenFailure(description: fatal) }
        running = true
        system.beginRun(receiving: receiving)
        microphone.beginRun(receiving: receiving)
    }

    func drain() -> [CapturedAudio] { system.drain() + microphone.drain() }

    func health() -> CaptureHealth {
        let system = system.health()
        let microphone = microphone.health()
        return CaptureHealth(
            systemAvailable: system.reason == nil, microphoneAvailable: microphone.reason == nil,
            systemReason: system.reason, microphoneReason: microphone.reason,
            fatalError: system.fatal ?? microphone.fatal
        )
    }

    func refreshIfNeeded() {
        guard running else { return }
        system.refresh()
        microphone.refresh()
    }

    func stop() {
        guard running else { return }
        running = false
        system.endRun()
        microphone.endRun()
        let deadline = DispatchTime.now() + stopWait
        system.waitForStop(until: deadline)
        microphone.waitForStop(until: deadline)
    }
}

// HAL work runs on a serial queue per source. The lock protects handoffs and
// serializes ring reads. HAL queries, creation and teardown never hold it.
private final class SourceCapture: @unchecked Sendable {
    private let source: AudioSource
    private let makeStream: AudioCapture.StreamFactory
    private let queue: DispatchQueue
    private let lock = NSLock()
    private let work = DispatchGroup()
    private var busy = false
    private var updateRequested = false
    private var run: UInt64 = 0
    private var running = false
    private var receiving = false
    private var generation: UInt64 = 0
    private var stream: (run: UInt64, value: any CaptureStream)?
    private var retiring = false
    private var reason = "Capture is stopped"
    private var retryAfter = 0.0
    private var openFailures = 0
    private var fatal: String?
    private var stopTimedOut = false
    private var pending: [CapturedAudio] = []

    init(source: AudioSource, makeStream: @escaping AudioCapture.StreamFactory) {
        self.source = source
        self.makeStream = makeStream
        queue = DispatchQueue(label: "com.paaatrickfu.meetingtape.capture.\(source.rawValue)", qos: .userInitiated)
    }

    func beginRun(receiving: Bool) {
        lock.withLock {
            run += 1
            running = true
            self.receiving = receiving
            reason = "Opening audio capture"
            retryAfter = 0
            openFailures = 0
            requestUpdate()
        }
    }

    func waitForInitialStream(until deadline: DispatchTime) throws {
        guard work.wait(timeout: deadline) == .success else {
            throw CaptureOpenFailure(description: "\(source.rawValue): audio capture setup timed out")
        }
        try lock.withLock {
            if let fatal { throw CaptureOpenFailure(description: fatal) }
            guard stream != nil else { throw CaptureOpenFailure(description: reason) }
        }
    }

    func beginReceiving() {
        lock.withLock {
            receiving = true
            stream?.value.begin()
        }
    }

    func endRun() {
        lock.withLock {
            running = false
            stream?.value.quiesce()
            reason = "Capture is stopped"
            requestUpdate()
        }
    }

    func waitForStop(until deadline: DispatchTime) {
        guard work.wait(timeout: deadline) == .timedOut else { return }
        lock.withLock {
            // A cancelled factory can return later. Its predecessor's tail and
            // errors have already been published before entering the factory.
            if stream != nil {
                stopTimedOut = true
            }
        }
    }

    func refresh() {
        lock.withLock { requestUpdate() }
    }

    // The caller holds lock. A run change must be observed even if it arrived
    // after the current worker decided what to do.
    private func requestUpdate() {
        guard !busy else { updateRequested = true; return }
        busy = true
        work.enter()
        queue.async { [self] in
            update()
            lock.withLock {
                busy = false
                if updateRequested {
                    updateRequested = false
                    requestUpdate()
                }
                work.leave()
            }
        }
    }

    private func update() {
        let current = lock.withLock { stream }
        if let current {
            let stillRunning = lock.withLock { running && current.run == run }
            let status = current.value.status()
            let needsRefresh = (stillRunning || source == .microphone) && current.value.needsRefresh()
            let retirement = lock.withLock { () -> (stop: Bool, wasSwitching: Bool) in
                let configurationChanged = status.configurationChanged || current.value.status().configurationChanged
                let wasSwitching = source == .microphone && (needsRefresh || configurationChanged)
                latch(status.callbackError, wasSwitching: wasSwitching)
                let stalled = source == .microphone && status.secondsSinceCallback > 3
                guard !running || current.run != run || fatal != nil || needsRefresh || configurationChanged || stalled else {
                    return (false, wasSwitching)
                }
                retiring = true
                if running { reason = "Reconnecting audio capture" }
                current.value.quiesce()
                return (true, wasSwitching)
            }
            if retirement.stop {
                let teardownError = current.value.stop()
                lock.withLock {
                    latch(current.value.status().callbackError, wasSwitching: retirement.wasSwitching)
                    fatal = fatal ?? teardownError
                    pending += current.value.drain()
                    stream = nil
                    retiring = false
                }
            }
        }

        let attempt = lock.withLock { () -> (run: UInt64, generation: UInt64)? in
            guard running, stream == nil, fatal == nil, ProcessInfo.processInfo.systemUptime >= retryAfter else { return nil }
            generation += 1
            return (run, generation)
        }
        guard let attempt else { return }
        do {
            let opened = try makeStream(source, attempt.generation)
            let accepted = lock.withLock {
                guard running, run == attempt.run, fatal == nil else { return false }
                stream = (run, opened)
                openFailures = 0
                if receiving { opened.begin() }
                return true
            }
            if !accepted {
                let teardownError = opened.stop()
                lock.withLock { fatal = fatal ?? teardownError }
            }
        } catch {
            let message = String(describing: error)
            lock.withLock {
                if (error as? CaptureOpenFailure)?.cleanupFailed == true { fatal = fatal ?? message }
                if running, run == attempt.run {
                    reason = message
                    openFailures += 1
                    let delay: Double = openFailures == 1 ? 0.15 : (openFailures == 2 ? 0.3 : 1.0)
                    retryAfter = ProcessInfo.processInfo.systemUptime + delay
                }
            }
        }
    }

    func drain() -> [CapturedAudio] {
        lock.withLock {
            var chunks = pending
            pending.removeAll(keepingCapacity: true)
            if let stream { chunks += stream.value.drain() }
            return chunks
        }
    }

    func health() -> (reason: String?, fatal: String?) {
        lock.withLock {
            guard running, !retiring, let stream, stream.run == run else {
                if running, !retiring, stream == nil, fatal == nil, !busy,
                   ProcessInfo.processInfo.systemUptime >= retryAfter {
                    requestUpdate()
                }
                let timeout = stopTimedOut ? "\(source.rawValue): audio capture retirement did not finish before stop" : nil
                return (reason, fatal ?? timeout)
            }
            let status = stream.value.status()
            if status.callbackError != MTCaptureNoError {
                if possiblySwitchRelated(status.callbackError) {
                    // A callback can race the HAL listener. Let the worker
                    // confirm the default input before treating it as fatal.
                    if !busy { requestUpdate() }
                } else {
                    latch(status.callbackError, wasSwitching: false)
                }
                return (callbackFailure(status.callbackError), fatal)
            }
            if status.configurationChanged {
                if !busy { requestUpdate() }
                return ("Audio device configuration changed", fatal)
            }
            if source == .microphone {
                if status.secondsSinceCallback > 3 {
                    if !busy { requestUpdate() }
                    return ("Microphone callbacks have stopped", fatal)
                }
                if !status.receivedAudio { return ("Waiting for the first microphone callback", fatal) }
            }
            return (nil, fatal)
        }
    }

    private func possiblySwitchRelated(_ error: MTCaptureCallbackError) -> Bool {
        source == .microphone && (error == MTCaptureInvalidTimestamp || error == MTCaptureInvalidLayout)
    }

    private func latch(_ error: MTCaptureCallbackError, wasSwitching: Bool) {
        guard error != MTCaptureNoError, !(wasSwitching && possiblySwitchRelated(error)) else { return }
        fatal = fatal ?? callbackFailure(error)
    }

    private func callbackFailure(_ error: MTCaptureCallbackError) -> String {
        let reason: String
        switch error {
        case MTCaptureOverflow: reason = "The one-second audio queue overflowed"
        case MTCaptureInvalidLayout: reason = "The audio callback supplied an unsupported layout"
        case MTCaptureInvalidTimestamp: reason = "The audio callback supplied an invalid or nonmonotonic host timestamp"
        case MTCaptureNonfiniteSample: reason = "The audio callback supplied a nonfinite sample"
        case MTCaptureConcurrentCallback: reason = "Audio callbacks overlapped for a single source"
        default: reason = "The audio callback failed"
        }
        return "\(source.rawValue): \(reason)"
    }
}
