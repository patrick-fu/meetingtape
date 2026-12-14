import AVFoundation
import Foundation
import Observation

struct Waveform: Sendable {
    var system: [Double] = []
    var microphone: [Double] = []

    static func read(_ url: URL) throws -> Waveform {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.length > 0, file.processingFormat.channelCount >= 2,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 2048) else {
            throw DesktopFailure(message: "无法读取双声道录音。")
        }
        var result = Waveform()
        for index in 0..<160 {
            try Task.checkCancellation()
            file.framePosition = AVAudioFramePosition(Double(file.length - 1) * Double(index) / 160)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(2048, file.length - file.framePosition)))
            guard let channels = buffer.floatChannelData else { continue }
            var levels = [0.0, 0.0]
            for channel in 0..<2 {
                var peak: Float = 0
                for frame in 0..<Int(buffer.frameLength) { peak = max(peak, abs(channels[channel][frame])) }
                levels[channel] = Double(peak)
            }
            result.system.append(levels[0]); result.microphone.append(levels[1])
        }
        return result
    }
}

private final class PlaybackAudioDelegate: NSObject, AVAudioPlayerDelegate {
    private let onFinish: @MainActor @Sendable (String?) -> Void

    init(onFinish: @escaping @MainActor @Sendable (String?) -> Void) {
        self.onFinish = onFinish
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finish(error: flag ? nil : "录音播放失败。")
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        finish(error: error?.localizedDescription ?? "无法解码这段录音。")
    }

    private func finish(error: String?) {
        let onFinish = onFinish
        Task { @MainActor in onFinish(error) }
    }
}

typealias PlaybackState = ReviewPlayback

@Observable @MainActor
final class ReviewPlayback {
    var waveform = Waveform()
    var playing = false
    var seconds = 0.0
    var duration = 0.0
    var error: String?
    private var currentRate: Float = 1
    var rate: Float {
        get { currentRate }
        set {
            guard newValue.isFinite else { return }
            let next = min(max(newValue, 0.5), 2)
            if currentRate != next { currentRate = next }
            player?.rate = next
        }
    }

    @ObservationIgnored private var selectionToken: UUID?
    @ObservationIgnored private var url: URL?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var delegate: PlaybackAudioDelegate?
    @ObservationIgnored private var runID: UUID?
    @ObservationIgnored private nonisolated(unsafe) var timer: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var waveformTask: Task<Void, Never>?

    var isTimerActive: Bool { timer != nil }

    deinit {
        timer?.cancel()
        waveformTask?.cancel()
    }

    func bind(_ item: RecordingItem?, token: UUID?) {
        stop()
        waveformTask?.cancel()
        waveformTask = nil
        waveform = Waveform()
        error = nil
        selectionToken = token
        url = item?.url
        guard let item, let token, item.exists else { return }
        let url = item.url
        let worker = Task.detached(priority: .utility) { try Waveform.read(url) }
        waveformTask = Task { [weak self] in
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let self, self.selectionToken == token else { return }
            self.waveformTask = nil
            switch result {
            case .success(let waveform): self.waveform = waveform
            case .failure(let error): self.error = "无法读取录音波形：\(error.localizedDescription)"
            }
        }
    }

    func toggle(allowed: Bool, selectionToken: UUID?) {
        guard owns(selectionToken) else { return }
        if playing { pause() }
        else if allowed { start(at: nil) }
    }

    func seek(_ value: Double, selectionToken: UUID?) {
        guard owns(selectionToken), let player else { return }
        seek(value, in: player)
    }

    func playSegment(_ value: Double, allowed: Bool, selectionToken: UUID?) {
        guard allowed, owns(selectionToken) else { return }
        if playing, let player { seek(value, in: player) }
        else { start(at: value) }
    }

    func locateSegment(_ value: Double, allowed: Bool, selectionToken: UUID?) {
        guard allowed, owns(selectionToken), let url, FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let player = try ensurePlayer(for: url)
            pause()
            seek(value, in: player)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func stop() {
        endRun()
        player?.stop()
        player = nil
        if playing { playing = false }
        if seconds != 0 { seconds = 0 }
        if duration != 0 { duration = 0 }
    }

    private func owns(_ token: UUID?) -> Bool {
        token != nil && token == selectionToken
    }

    private func ensurePlayer(for url: URL) throws -> AVAudioPlayer {
        if let player { return player }
        let player = try AVAudioPlayer(contentsOf: url)
        player.enableRate = true
        player.rate = currentRate
        self.player = player
        duration = player.duration
        return player
    }

    private func start(at position: Double?) {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let player = try ensurePlayer(for: url)
            if let position { seek(position, in: player) }
            endRun()
            let runID = UUID()
            let delegate = PlaybackAudioDelegate { [weak self] error in
                guard let self, self.runID == runID else { return }
                self.finish(error: error)
            }
            player.delegate = delegate
            self.delegate = delegate
            self.runID = runID
            guard player.play() else {
                endRun()
                throw DesktopFailure(message: "无法播放这段录音。")
            }
            error = nil
            playing = true
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled, let self, self.runID == runID, let player = self.player else { return }
                    self.syncPosition(from: player)
                    guard player.isPlaying else {
                        self.playing = false
                        self.timer = nil
                        return
                    }
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func seek(_ value: Double, in player: AVAudioPlayer) {
        guard value.isFinite else { return }
        let position = min(max(0, value), player.duration)
        player.currentTime = position
        if seconds != position { seconds = position }
    }

    private func pause() {
        if let player {
            player.pause()
            syncPosition(from: player)
        }
        endRun()
        if playing { playing = false }
    }

    private func finish(error: String?) {
        if let player { syncPosition(from: player) }
        endRun()
        if playing { playing = false }
        if let error { self.error = error }
    }

    private func syncPosition(from player: AVAudioPlayer) {
        let current = player.currentTime
        if seconds != current { seconds = current }
    }

    private func endRun() {
        timer?.cancel()
        timer = nil
        runID = nil
        player?.delegate = nil
        delegate = nil
    }
}
