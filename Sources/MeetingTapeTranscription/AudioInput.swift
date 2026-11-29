import AVFoundation
import Foundation
import MeetingTapeCore

struct TranscriptionInputDescription {
    let duration: Double
    let channelCount: UInt32
    let nativeSessionID: String?
}

enum TranscriptionAudio {
    static func duration(_ path: URL) throws -> Double {
        let file = try AVAudioFile(forReading: path)
        let value = Double(file.length) / file.processingFormat.sampleRate
        guard value.isFinite, value > 0, value <= 5 * 3600 else { throw TranscriptionFailure("转写支持五小时以内的有效录音。") }
        return value
    }

    static func inspect(_ path: URL) throws -> TranscriptionInputDescription {
        let file = try AVAudioFile(forReading: path)
        let format = file.processingFormat
        let value = Double(file.length) / format.sampleRate
        guard value.isFinite, value > 0, value <= 5 * 3600 else { throw TranscriptionFailure("转写支持五小时以内的有效录音。") }
        return TranscriptionInputDescription(duration: value, channelCount: format.channelCount,
                                             nativeSessionID: nativeSessionID(for: path, channelCount: format.channelCount))
    }

    // Peak <= 3 / 32768 (~ -80.8 dBFS) covers digital zero and AAC silence floors
    // without touching quiet room tone or low-volume speech.
    static let digitalSilencePeakThreshold: Int16 = 3

    @discardableResult
    static func prepare(_ source: URL, destination: URL, start: Double, duration: Double,
                        source transcriptionSource: TranscriptSource = .merged) throws -> Bool {
        let file = try AVAudioFile(forReading: source)
        let format = file.processingFormat
        if transcriptionSource.channel != nil, format.channelCount != 2 {
            throw TranscriptionFailure("分开识别需要包含系统音频和麦克风的双声道录音。")
        }
        guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: mono, to: target) else { throw TranscriptionFailure("无法转换转写音频。") }
        let output = try AVAudioFile(forWriting: destination, settings: target.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let startFrame = max(0, min(file.length, AVAudioFramePosition(llround(start * format.sampleRate))))
        let endFrame = max(startFrame, min(file.length, AVAudioFramePosition(llround((start + duration) * format.sampleRate))))
        file.framePosition = startFrame
        let sourceFrames = endFrame - startFrame
        var remaining = sourceFrames
        var reachedEndOfStream = false
        var writtenFrames: AVAudioFramePosition = 0
        var hasSignal = false
        while remaining > 0 {
            let count = AVAudioFrameCount(min(remaining, 48000))
            guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
                  let mixed = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: count) else { throw TranscriptionFailure("音频转换内存不足。") }
            try file.read(into: input, frameCount: count)
            guard input.frameLength > 0, let channels = input.floatChannelData, let samples = mixed.floatChannelData?[0] else {
                throw TranscriptionFailure("未能完整读取转写音频块。")
            }
            mixed.frameLength = input.frameLength
            if let channel = transcriptionSource.channel {
                for frame in 0..<Int(input.frameLength) { samples[frame] = channels[channel][frame] }
            } else {
                for frame in 0..<Int(input.frameLength) {
                    var value: Float = 0
                    for channel in 0..<Int(format.channelCount) { value += channels[channel][frame] / Float(format.channelCount) }
                    samples[frame] = value
                }
            }
            remaining -= AVAudioFramePosition(input.frameLength)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(count) * 16000 / format.sampleRate) + 128) else { throw TranscriptionFailure("音频转换内存不足。") }
            let feed = ConversionInput(mixed, final: remaining == 0)
            while true {
                var error: NSError?
                let status = converter.convert(to: buffer, error: &error) { _, status in feed.next(status) }
                if let error { throw error }
                if buffer.frameLength > 0 {
                    writtenFrames += AVAudioFramePosition(buffer.frameLength)
                    if !hasSignal, let samples = buffer.int16ChannelData?[0] {
                        let threshold = Int32(digitalSilencePeakThreshold)
                        for index in 0..<Int(buffer.frameLength) {
                            if abs(Int32(samples[index])) > threshold { hasSignal = true; break }
                        }
                    }
                    try output.write(from: buffer)
                }
                if status == .error { throw TranscriptionFailure("无法转换转写音频。") }
                if status == .endOfStream { reachedEndOfStream = true }
                if status != .haveData { break }
            }
        }
        guard writtenFrames > 0 else {
            // A fully consumed sub-sample slice may produce no PCM when downsampling.
            if reachedEndOfStream, sourceFrames > 0, Double(sourceFrames) * target.sampleRate < format.sampleRate {
                return false
            }
            throw TranscriptionFailure("音频块未输出有效采样，无法转写。")
        }
        return hasSignal
    }

    private static func nativeSessionID(for path: URL, channelCount: UInt32) -> String? {
        guard channelCount == 2, path.pathExtension == "m4a" else { return nil }
        let stem = path.deletingPathExtension().lastPathComponent
        guard stem.hasPrefix("meetingtape-") else { return nil }
        let sidecar = path.deletingPathExtension().appendingPathExtension("json")
        guard let sidecarSize = try? sidecar.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              sidecarSize < 8 * 1_048_576,
              let data = try? Data(contentsOf: sidecar),
              let snapshot = try? JSONDecoder().decode(SessionSnapshot.self, from: data),
              snapshot.schemaVersion == 1, snapshot.state == .completed,
              UUID(uuidString: snapshot.sessionID) != nil,
              let outputPath = snapshot.outputPath,
              normalized(URL(fileURLWithPath: outputPath)) == normalized(path),
              FileManager.default.fileExists(atPath: outputPath) else { return nil }
        let filePrefix = "meetingtape-\(snapshot.sessionID)-"
        guard stem.hasPrefix(filePrefix), UUID(uuidString: String(stem.dropFirst(filePrefix.count))) != nil else { return nil }
        return snapshot.sessionID
    }

    private static func normalized(_ path: URL) -> URL {
        path.resolvingSymlinksInPath().standardizedFileURL
    }
}

private final class ConversionInput: @unchecked Sendable {
    private let buffer: AVAudioPCMBuffer
    private let final: Bool
    private var consumed = false
    init(_ buffer: AVAudioPCMBuffer, final: Bool) { self.buffer = buffer; self.final = final }
    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        if consumed { status.pointee = final ? .endOfStream : .noDataNow; return nil }
        consumed = true; status.pointee = .haveData; return buffer
    }
}
