import AVFoundation
import Darwin
import Foundation

public struct RecoveryInspection: Sendable, Equatable {
    public var directory: String
    public var snapshot: SessionSnapshot
    public var audioFrames: Int64
    public var timelineFrames: Int64
    public var locked: Bool

    public var isEmpty: Bool { timelineFrames == 0 && audioFrames == 0 }
    public var hasCommittedTimeline: Bool { timelineFrames > 0 }

    public init(directory: String, snapshot: SessionSnapshot, audioFrames: Int64, timelineFrames: Int64, locked: Bool) {
        self.directory = directory
        self.snapshot = snapshot
        self.audioFrames = audioFrames
        self.timelineFrames = timelineFrames
        self.locked = locked
    }
}

public enum RecoveryDirectoryEntry: Sendable, Equatable {
    case valid(RecoveryInspection)
    case unreadable(directory: String, error: String)

    public var directory: String {
        switch self {
        case .valid(let inspection): return inspection.directory
        case .unreadable(let directory, _): return directory
        }
    }
}

final class RecoveryStore {
    private struct Span: Codable, Sendable {
        var startFrame: Int64
        var frameCount: Int64

        var endFrame: Int64 { startFrame + frameCount }
    }

    private struct Manifest: Codable {
        var version = 1
        var sampleRate = 48_000
        var channels = 2
        var audioFile = "audio.caf"
        var rawFile: String?
        var audioFrames: Int64
        var timelineFrames: Int64
        var spans: [Span]
        var snapshot: SessionSnapshot
    }

    private struct StorageError: Error, CustomStringConvertible, LocalizedError {
        let reason: String
        let directory: String

        var description: String { "\(reason). Recovery materials: \(directory)" }
        var errorDescription: String? { description }
    }

    private enum State {
        case active
        case failed(String)
        case finalized
    }

    private static let sampleRate = 48_000.0
    private static let headerBytes: Int64 = 68
    private static let maximumManifestBytes = 8 * 1_024 * 1_024
    private static let maximumSpans = 100_000
    private static let maximumFrames = Int64.max / 16
    private let directory: URL
    private let directoryFD: Int32
    private let lockFD: Int32
    private let audioFD: Int32
    private let rawFD: Int32?
    private var manifest: Manifest
    private var state = State.active
    private let liveAudio: LiveEncoder?
    private let liveMicrophone: LiveEncoder?

    init(directory: URL, keepRaw: Bool, snapshot: SessionSnapshot) throws {
        let directory = directory.standardizedFileURL.resolvingSymlinksInPath()
        let directoryFD = try Self.openDirectory(directory)
        var lockFD: Int32 = -1
        var audioFD: Int32 = -1
        var rawFD: Int32?
        do {
            lockFD = try Self.acquireLock(directoryFD, directory: directory)
            try Self.validateSnapshot(snapshot, directory: directory)
            for name in ["audio.caf", "microphone.caf", "manifest.json"] {
                var info = stat()
                guard fstatat(directoryFD, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                    throw Self.error("The recovery directory already contains recording materials", directory: directory)
                }
            }
            audioFD = try Self.createFile("audio.caf", in: directoryFD, directory: directory)
            try Self.writeAll(Self.cafHeader(channels: 2), to: audioFD, directory: directory)
            if keepRaw {
                rawFD = try Self.createFile("microphone.caf", in: directoryFD, directory: directory)
                try Self.writeAll(Self.cafHeader(channels: 1), to: rawFD!, directory: directory)
            }
        } catch {
            if let rawFD { close(rawFD) }
            if audioFD >= 0 { close(audioFD) }
            if lockFD >= 0 { close(lockFD) }
            close(directoryFD)
            throw error
        }
        self.directory = directory
        self.directoryFD = directoryFD
        self.lockFD = lockFD
        self.audioFD = audioFD
        self.rawFD = rawFD
        self.liveAudio = LiveEncoder(source: audioFD, directory: directory, sessionID: snapshot.sessionID, channels: 2)
        self.liveMicrophone = rawFD.flatMap {
            LiveEncoder(source: $0, directory: directory, sessionID: snapshot.sessionID, channels: 1)
        }
        self.manifest = Manifest(rawFile: keepRaw ? "microphone.caf" : nil,
                                 audioFrames: 0, timelineFrames: 0, spans: [], snapshot: snapshot)
        try checkpoint(snapshot)
    }

    private init(recovering directory: URL) throws {
        let anchored = try Self.openAnchoredDirectory(directory)
        close(anchored.parentFD)
        let directory = anchored.url
        let directoryFD = anchored.directoryFD
        var lockFD: Int32 = -1
        var audioFD: Int32 = -1
        var rawFD: Int32?
        let manifest: Manifest
        do {
            lockFD = try Self.acquireLock(directoryFD, directory: directory)
            manifest = try Self.readManifest(in: directoryFD, directory: directory)
            audioFD = try Self.openAudio("audio.caf", channels: 2, frames: manifest.audioFrames,
                                         in: directoryFD, directory: directory)
            if manifest.rawFile != nil {
                rawFD = try Self.openAudio("microphone.caf", channels: 1, frames: manifest.audioFrames,
                                           in: directoryFD, directory: directory)
            }
        } catch {
            if let rawFD { close(rawFD) }
            if audioFD >= 0 { close(audioFD) }
            if lockFD >= 0 { close(lockFD) }
            close(directoryFD)
            throw error
        }
        self.directory = directory
        self.directoryFD = directoryFD
        self.lockFD = lockFD
        self.audioFD = audioFD
        self.rawFD = rawFD
        self.liveAudio = nil
        self.liveMicrophone = nil
        self.manifest = manifest
    }

    deinit {
        close(audioFD)
        if let rawFD { close(rawFD) }
        if case .finalized = state {
            unlinkat(directoryFD, "writer.lock", 0)
            rmdir(directory.path)
        }
        close(lockFD)
        close(directoryFD)
    }

    func append(stereo: [Float], rawMicrophone: [Float]?, at frame: Int64) throws {
        try requireWritable()
        let frameCount = Int64(stereo.count / 2)
        guard !stereo.isEmpty, stereo.count.isMultiple(of: 2), frame >= 0,
              frame <= Self.maximumFrames - frameCount,
              frame >= (manifest.spans.last?.endFrame ?? 0),
              manifest.audioFrames <= Self.maximumFrames - frameCount,
              stereo.allSatisfy(\.isFinite) else {
            throw error("Invalid or overlapping stereo audio frames")
        }
        if rawFD != nil {
            guard let rawMicrophone, rawMicrophone.count == Int(frameCount),
                  rawMicrophone.allSatisfy(\.isFinite) else {
                throw error("Raw microphone frames do not match the stereo audio")
            }
        }
        guard manifest.spans.last?.endFrame == frame || manifest.spans.count < Self.maximumSpans else {
            throw error("The recovery timeline has too many separate audio spans")
        }
        do {
            try stereo.withUnsafeBytes { try Self.writeAll($0, to: audioFD, directory: directory) }
            if let rawFD, let rawMicrophone {
                try rawMicrophone.withUnsafeBytes { try Self.writeAll($0, to: rawFD, directory: directory) }
            }
            if manifest.spans.last?.endFrame == frame {
                manifest.spans[manifest.spans.count - 1].frameCount += frameCount
            } else {
                manifest.spans.append(Span(startFrame: frame, frameCount: frameCount))
            }
            manifest.audioFrames += frameCount
        } catch {
            state = .failed(String(describing: error))
            throw error
        }
    }

    @discardableResult
    func checkpoint(_ snapshot: SessionSnapshot) throws -> Int64 {
        try requireWritable()
        try Self.validateSnapshot(snapshot, directory: directory)
        guard snapshot.sessionID == manifest.snapshot.sessionID else {
            throw error("The checkpoint belongs to another recording session")
        }
        var next = manifest
        next.timelineFrames = max(manifest.spans.last?.endFrame ?? 0,
                                  Int64((snapshot.elapsedSeconds * Self.sampleRate).rounded(.down)))
        guard next.timelineFrames >= manifest.timelineFrames else {
            throw error("The checkpoint would move the committed timeline backwards")
        }
        next.snapshot = snapshot
        next.snapshot.recoveryPath = directory.path
        next.snapshot.elapsedSeconds = Double(next.timelineFrames) / Self.sampleRate
        next.snapshot.committedSeconds = next.snapshot.elapsedSeconds
        next.snapshot.outputPath = nil
        next.snapshot.rawOutputPath = nil
        do {
            try Self.sync(audioFD, directory: directory)
            if let rawFD { try Self.sync(rawFD, directory: directory) }
            let data = try Self.encoder().encode(next)
            guard data.count <= Self.maximumManifestBytes else {
                throw error("The recovery manifest exceeds the supported size")
            }
            try Self.replaceManifest(data, in: directoryFD, directory: directory)
            manifest = next
            if (snapshot.state == .recording || snapshot.state == .interrupted), next.audioFrames > 0 {
                liveAudio?.advance(next.spans)
                liveMicrophone?.advance(next.spans)
            }
            return next.timelineFrames
        } catch {
            state = .failed(String(describing: error))
            throw error
        }
    }

    func finalize(_ snapshot: SessionSnapshot, outputDirectory: URL) throws -> SessionSnapshot {
        try checkpoint(snapshot)
        return try encode(outputDirectory: outputDirectory)
    }

    static func hasCommittedTimeline(directory: URL) throws -> Bool {
        let directory = directory.standardizedFileURL.resolvingSymlinksInPath()
        let fd = try openDirectory(directory)
        defer { close(fd) }
        return try readManifest(in: fd, directory: directory).timelineFrames > 0
    }

    private struct AnchoredDirectory {
        let parentFD: Int32
        let directoryFD: Int32
        let leaf: String
        let url: URL
        let stat: Darwin.stat

        func closeAll() {
            close(directoryFD)
            close(parentFD)
        }
    }

    private struct DirectoryIdentity: Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    static func isLocked(directory: URL) -> Bool {
        guard let anchored = try? openAnchoredDirectory(directory) else { return false }
        defer { anchored.closeAll() }
        return checkLocked(in: anchored.directoryFD)
    }

    static func inspect(directory: URL) throws -> RecoveryInspection {
        let anchored = try openAnchoredDirectory(directory)
        defer { anchored.closeAll() }
        return try inspect(directoryFD: anchored.directoryFD, directory: anchored.url)
    }

    private static func inspect(directoryFD: Int32, directory: URL) throws -> RecoveryInspection {
        let locked = checkLocked(in: directoryFD)
        let manifest = try readManifest(in: directoryFD, directory: directory)
        return RecoveryInspection(
            directory: directory.path,
            snapshot: manifest.snapshot,
            audioFrames: manifest.audioFrames,
            timelineFrames: manifest.timelineFrames,
            locked: locked
        )
    }

    /// Atomically removes a recovery directory if and only if:
    /// 1. The target leaf is an anchored regular directory (not a symlink) under its parent;
    /// 2. Nobody holds `writer.lock` (exclusive non-blocking flock succeeds);
    /// 3. `manifest.json` is valid and has `timelineFrames == 0 && audioFrames == 0 && spans.isEmpty`;
    /// 4. No unexpected or non-regular entries exist inside the recovery directory;
    /// 5. `audio.caf` (and `microphone.caf` when present/referenced) are regular files with valid CAF
    ///    headers and size strictly equal to `headerBytes` (zero uncheckpointed PCM payload).
    /// Performs an atomic quarantine rename inside the parent directory before unlinking internal files
    /// so a read-only parent never causes a half-cleaned directory.
    /// Returns the removed sessionID if cleaned up, or `nil` if locked / non-empty / skipped / refused.
    static func removeEmptyIfUnused(directory: URL) throws -> String? {
        let anchored: AnchoredDirectory
        do {
            anchored = try openAnchoredDirectory(directory)
        } catch {
            return nil
        }
        defer { anchored.closeAll() }

        let lockFD: Int32
        do {
            lockFD = try acquireLock(anchored.directoryFD, directory: anchored.url)
        } catch {
            return nil
        }
        defer { close(lockFD) }

        var currentEntryStat = Darwin.stat()
        guard fstatat(anchored.parentFD, anchored.leaf, &currentEntryStat, AT_SYMLINK_NOFOLLOW) == 0,
              (currentEntryStat.st_mode & S_IFMT) == S_IFDIR,
              currentEntryStat.st_dev == anchored.stat.st_dev,
              currentEntryStat.st_ino == anchored.stat.st_ino else {
            return nil
        }

        guard let manifest = try? readManifest(in: anchored.directoryFD, directory: anchored.url),
              manifest.timelineFrames == 0,
              manifest.audioFrames == 0,
              manifest.spans.isEmpty else {
            return nil
        }

        let allowedFiles: Set<String> = ["audio.caf", "microphone.caf", "manifest.json", "writer.lock"]
        guard let entries = try? listDirectoryEntries(in: anchored.directoryFD, directory: anchored.url),
              entries.allSatisfy({ allowedFiles.contains($0) }) else {
            return nil
        }
        for name in entries {
            var st = Darwin.stat()
            guard fstatat(anchored.directoryFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG else {
                return nil
            }
        }

        guard verifyEmptyAudioFile("audio.caf", channels: 2, in: anchored.directoryFD, directory: anchored.url) else {
            return nil
        }
        if entries.contains("microphone.caf") || manifest.rawFile != nil {
            guard verifyEmptyAudioFile("microphone.caf", channels: 1, in: anchored.directoryFD, directory: anchored.url) else {
                return nil
            }
        }

        let quarantineName = ".meetingtape-cleanup-\(UUID().uuidString.lowercased()).tmp"
        guard renameat(anchored.parentFD, anchored.leaf, anchored.parentFD, quarantineName) == 0 else {
            return nil
        }

        let orderedFiles = ["audio.caf", "microphone.caf", "manifest.json", "writer.lock"].filter { entries.contains($0) }
        var deletedAny = false
        for name in orderedFiles {
            if unlinkat(anchored.directoryFD, name, 0) != 0 {
                let err = errno
                if err == ENOENT { continue }
                let reason = String(cString: strerror(err))
                if !deletedAny {
                    _ = renameat(anchored.parentFD, quarantineName, anchored.parentFD, anchored.leaf)
                    return nil
                }
                throw error("Cannot remove empty recovery file \(name): \(reason)", directory: anchored.url)
            }
            deletedAny = true
        }

        if unlinkat(anchored.parentFD, quarantineName, AT_REMOVEDIR) != 0 {
            let err = errno
            if err != ENOENT {
                let reason = String(cString: strerror(err))
                throw error("Cannot remove empty recovery directory: \(reason)", directory: anchored.url)
            }
        }
        return manifest.snapshot.sessionID
    }

    static func discover(in directories: [String]) -> [RecoveryDirectoryEntry] {
        var seenPaths: Set<String> = []
        var seenIdentities: Set<DirectoryIdentity> = []
        var results: [RecoveryDirectoryEntry] = []
        for rawDir in Set(directories) where !rawDir.isEmpty {
            let root = URL(fileURLWithPath: rawDir, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
            let parentFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard parentFD >= 0 else { continue }
            defer { close(parentFD) }

            guard let names = try? listDirectoryEntries(in: parentFD, directory: root) else { continue }
            for name in names {
                guard name.hasPrefix(".meetingtape-"), name.hasSuffix(".recovery") else { continue }
                var entryStat = Darwin.stat()
                guard fstatat(parentFD, name, &entryStat, AT_SYMLINK_NOFOLLOW) == 0,
                      (entryStat.st_mode & S_IFMT) == S_IFDIR else { continue }
                let childFD = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard childFD >= 0 else { continue }
                defer { close(childFD) }

                var childStat = Darwin.stat()
                guard fstat(childFD, &childStat) == 0,
                      (childStat.st_mode & S_IFMT) == S_IFDIR,
                      childStat.st_dev == entryStat.st_dev,
                      childStat.st_ino == entryStat.st_ino else { continue }

                let anchoredURL = root.appendingPathComponent(name, isDirectory: true)
                let identity = DirectoryIdentity(dev: childStat.st_dev, ino: childStat.st_ino)
                guard seenIdentities.insert(identity).inserted,
                      seenPaths.insert(anchoredURL.path).inserted else { continue }

                if checkLocked(in: childFD) { continue }
                do {
                    let inspection = try inspect(directoryFD: childFD, directory: anchoredURL)
                    if inspection.locked { continue }
                    results.append(.valid(inspection))
                } catch {
                    // Avoid false positives on a freshly created directory before its first manifest write.
                    let modified = Date(timeIntervalSince1970: TimeInterval(childStat.st_mtimespec.tv_sec)
                        + TimeInterval(childStat.st_mtimespec.tv_nsec) / 1_000_000_000)
                    if Date().timeIntervalSince(modified) < 5 {
                        continue
                    }
                    results.append(.unreadable(directory: anchoredURL.path, error: String(describing: error)))
                }
            }
        }
        return results.sorted { $0.directory < $1.directory }
    }

    static func recover(directory: URL, outputDirectory: URL) throws -> SessionSnapshot {
        let store = try RecoveryStore(recovering: directory)
        return try store.encode(outputDirectory: outputDirectory, recovered: true)
    }

    private func encode(outputDirectory: URL, recovered: Bool = false) throws -> SessionSnapshot {
        try requireWritable()
        guard manifest.timelineFrames > 0 else { throw error("There is no committed audio timeline to recover") }
        let outputDirectory = outputDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let outputFD = try Self.openDirectory(outputDirectory)
        defer { close(outputFD) }
        let stem = "meetingtape-\(manifest.snapshot.sessionID)-\(UUID().uuidString.lowercased())"
        let audioName = stem + ".m4a"
        let rawName = stem + "-microphone.caf"
        let metadataName = stem + ".json"
        let audioStage = "." + audioName + ".partial.m4a"
        let rawStage = "." + rawName + ".partial.caf"
        let metadataStage = "." + metadataName + ".partial"
        do {
            try stageTrack(liveAudio, source: audioFD, channels: 2,
                           at: outputDirectory.appendingPathComponent(audioStage), in: outputFD)
            if let rawFD {
                try stageTrack(liveMicrophone, source: rawFD, channels: 1,
                               at: outputDirectory.appendingPathComponent(rawStage), in: outputFD)
            }
            try Self.publish(audioStage, as: audioName, in: outputFD, directory: directory)
            if rawFD != nil { try Self.publish(rawStage, as: rawName, in: outputFD, directory: directory) }
            var completed = manifest.snapshot
            completed.state = .completed
            completed.failureReason = nil
            if recovered {
                completed.recoveryNote = "Recovered through the last committed checkpoint. Audio after this checkpoint is unknown."
            }
            completed.outputPath = outputDirectory.appendingPathComponent(audioName).path
            completed.rawOutputPath = rawFD == nil ? nil : outputDirectory.appendingPathComponent(rawName).path
            let metadataFD = try Self.createFile(metadataStage, in: outputFD, directory: directory)
            do {
                try Self.writeAll(try Self.encoder().encode(completed), to: metadataFD, directory: directory)
                try Self.sync(metadataFD, directory: directory)
                close(metadataFD)
            } catch {
                close(metadataFD)
                throw error
            }
            try Self.publish(metadataStage, as: metadataName, in: outputFD, directory: directory)
            try Self.sync(outputFD, directory: directory)
            state = .finalized
            for name in ["audio.caf", "microphone.caf", "manifest.json",
                         LiveEncoder.filename(for: manifest.snapshot.sessionID, channels: 2),
                         LiveEncoder.filename(for: manifest.snapshot.sessionID, channels: 1)] {
                unlinkat(directoryFD, name, 0)
            }
            for name in [audioStage, rawStage, metadataStage] {
                unlinkat(outputFD, name, 0)
            }
            return completed
        } catch {
            throw self.error("Finalization failed: \(error)")
        }
    }

    private func stageTrack(_ encoder: LiveEncoder?, source: Int32, channels: Int, at url: URL, in outputFD: Int32) throws {
        if encoder?.finish(manifest, in: directoryFD, to: outputFD, stage: url.lastPathComponent) == true { return }
        let track = try TrackWriter(url: url, channels: channels, directory: directory)
        do {
            try track.finish(source, manifest: manifest)
        } catch {
            if track.isOriginalFile { unlinkat(outputFD, url.lastPathComponent, 0) }
            throw error
        }
    }

    private final class LiveEncoder: @unchecked Sendable {
        private let channels: Int
        private let name: String
        private let source: Int32
        private let directory: URL
        private let work = DispatchGroup()
        private var track: TrackWriter?
        private var disabled = false

        static func filename(for sessionID: String, channels: Int) -> String {
            sessionID + (channels == 2 ? ".partial.m4a" : ".partial.caf")
        }

        init?(source: Int32, directory: URL, sessionID: String, channels: Int) {
            self.name = Self.filename(for: sessionID, channels: channels)
            self.channels = channels
            self.source = fcntl(source, F_DUPFD_CLOEXEC, 0)
            self.directory = directory
            if self.source < 0 { return nil }
        }

        deinit {
            discard()
            close(source)
        }

        // Only the session submits work. A busy encoder skips this checkpoint and catches up from disk.
        func advance(_ spans: [Span]) {
            guard work.wait(timeout: .now()) == .success, !disabled else { return }
            DispatchQueue.global(qos: .utility).async(group: work) { [self] in
                do {
                    var volume = statfs()
                    let reserve: UInt64 = (channels == 2 ? 256 : 1_024) * 1_024 * 1_024
                    let pending = (spans.last?.endFrame ?? 0) - (track?.cursor ?? 0)
                    let requiredBytes = reserve + UInt64(pending) * UInt64(channels * MemoryLayout<Float>.size)
                    guard fstatfs(source, &volume) == 0, volume.f_bsize > 0,
                          volume.f_bavail > requiredBytes / UInt64(volume.f_bsize) else {
                        discard()
                        return
                    }
                    if track == nil {
                        track = try TrackWriter(url: directory.appendingPathComponent(name),
                                                channels: channels, directory: directory)
                    }
                    try track?.append(source, spans: spans)
                } catch {
                    discard()
                }
            }
        }

        func finish(_ manifest: Manifest, in directoryFD: Int32, to outputFD: Int32, stage: String) -> Bool {
            guard work.wait(timeout: .now() + .milliseconds(250)) == .success,
                  let track, track.isOriginalFile else { return false }
            defer { discard() }
            do {
                try track.finish(source, manifest: manifest)
                return track.isOriginalFile && linkat(directoryFD, name, outputFD, stage, 0) == 0
            } catch {
                return false
            }
        }

        private func discard() {
            disabled = true
            if let track, track.isOriginalFile { unlink(track.url.path) }
            track = nil
        }
    }

    private final class TrackWriter {
        let url: URL
        private let directory: URL
        private let channels: Int
        private var writer: AVAudioFile?
        private let buffer: AVAudioPCMBuffer
        private var identity = stat()
        private(set) var cursor: Int64 = 0
        private var compactOffset: Int64 = 0
        private var spanIndex = 0

        var isOriginalFile: Bool {
            var info = stat()
            return lstat(url.path, &info) == 0 && info.st_dev == identity.st_dev && info.st_ino == identity.st_ino
        }

        init(url: URL, channels: Int, directory: URL) throws {
            self.url = url
            self.channels = channels
            self.directory = directory
            let reservation = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard reservation >= 0 else {
                throw RecoveryStore.error("Cannot reserve encoded output: \(systemReason())", directory: directory)
            }
            close(reservation)
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                       channels: AVAudioChannelCount(channels), interleaved: true)!
            let settings: [String: Any] = channels == 2
                ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
                   AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: 192_000]
                : format.settings
            writer = try AVAudioFile(forWriting: url, settings: settings,
                                     commonFormat: .pcmFormatFloat32, interleaved: true)
            guard lstat(url.path, &identity) == 0, identity.st_mode & S_IFMT == S_IFREG,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else {
                throw RecoveryStore.error("Cannot prepare the encoded track", directory: directory)
            }
            self.buffer = buffer
        }

        func append(_ source: Int32, spans: [Span], final: Bool = false) throws {
            // The last span can grow. Silence after it is provisional until the final checkpoint.
            while spanIndex < spans.count {
                let span = spans[spanIndex]
                if cursor < span.startFrame { try write(until: span.startFrame, from: nil) }
                let last = spanIndex == spans.count - 1
                let tail = last && !final ? span.frameCount % Int64(buffer.frameCapacity) : 0
                try write(until: span.endFrame - tail, from: source)
                if last { break }
                spanIndex += 1
            }
        }

        private func write(until end: Int64, from source: Int32?) throws {
            guard let writer, let samples = buffer.mutableAudioBufferList.pointee.mBuffers.mData else {
                throw RecoveryStore.error("Missing encoding buffer", directory: directory)
            }
            while cursor < end {
                let frames = Int(min(end - cursor, Int64(buffer.frameCapacity)))
                let byteCount = frames * channels * MemoryLayout<Float>.size
                if let source {
                    try readAll(into: samples, count: byteCount, from: source,
                                offset: headerBytes + compactOffset * Int64(channels * 4), directory: directory)
                    let floats = UnsafeBufferPointer(start: samples.assumingMemoryBound(to: Float.self),
                                                     count: frames * channels)
                    guard floats.allSatisfy(\.isFinite) else {
                        throw RecoveryStore.error("Committed audio contains nonfinite samples", directory: directory)
                    }
                    compactOffset += Int64(frames)
                } else {
                    memset(samples, 0, byteCount)
                }
                buffer.frameLength = AVAudioFrameCount(frames)
                try writer.write(from: buffer)
                cursor += Int64(frames)
            }
        }

        func finish(_ source: Int32, manifest: Manifest) throws {
            try append(source, spans: manifest.spans, final: true)
            guard compactOffset == manifest.audioFrames, cursor <= manifest.timelineFrames else {
                throw RecoveryStore.error("Encoded track diverged from the checkpoint", directory: directory)
            }
            try write(until: manifest.timelineFrames, from: nil)
            writer = nil
            try validateTrack(url, channels: channels, frames: manifest.timelineFrames, directory: directory)
        }
    }

    private static func validateTrack(_ url: URL, channels: Int, frames: Int64, directory: URL) throws {
        let encodedFD = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard encodedFD >= 0 else { throw error("Cannot reopen encoded audio", directory: directory) }
        defer { close(encodedFD) }
        try sync(encodedFD, directory: directory)
        let reader = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        let capacity: AVAudioFrameCount = 8_192
        guard reader.processingFormat.channelCount == channels, reader.processingFormat.sampleRate == sampleRate,
              reader.length > 0, abs(reader.length - frames) <= (channels == 2 ? 4_096 : 0),
              let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: capacity) else {
            throw error("Encoded audio has an unexpected format or duration", directory: directory)
        }
        try reader.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(capacity), reader.length)))
        guard buffer.frameLength > 0 else { throw error("Encoded audio cannot be decoded", directory: directory) }
        reader.framePosition = max(0, reader.length - Int64(capacity))
        try reader.read(into: buffer, frameCount: capacity)
        guard buffer.frameLength > 0 else { throw error("The encoded audio tail cannot be decoded", directory: directory) }
    }

    private func requireWritable() throws {
        switch state {
        case .active: return
        case .failed(let reason): throw error(reason)
        case .finalized: throw error("The recording is already finalized")
        }
    }

    private func error(_ reason: String) -> StorageError {
        Self.error(reason, directory: directory)
    }

    private static func error(_ reason: String, directory: URL) -> StorageError {
        StorageError(reason: reason, directory: directory.path)
    }

    private static func validateSnapshot(_ snapshot: SessionSnapshot, directory: URL) throws {
        let id = snapshot.sessionID.utf8
        guard snapshot.schemaVersion == 1, !id.isEmpty, id.count <= 128,
              id.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }),
              URL(fileURLWithPath: snapshot.recoveryPath).standardizedFileURL.resolvingSymlinksInPath().path == directory.path,
              snapshot.elapsedSeconds.isFinite, snapshot.elapsedSeconds >= 0,
              snapshot.elapsedSeconds <= Double(maximumFrames) / sampleRate,
              snapshot.committedSeconds.isFinite, snapshot.committedSeconds >= 0,
              snapshot.interruptions.count <= maximumSpans, snapshot.degradedIntervals.count <= maximumSpans,
              (snapshot.interruptions + snapshot.degradedIntervals).allSatisfy({
                  $0.startSeconds.isFinite && $0.endSeconds.isFinite && $0.startSeconds >= 0 && $0.endSeconds >= $0.startSeconds
              }) else {
            throw error("Invalid recording snapshot in the recovery manifest", directory: directory)
        }
    }

    private static func readManifest(in directoryFD: Int32, directory: URL) throws -> Manifest {
        let fd = openat(directoryFD, "manifest.json", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw error("Cannot open the committed recovery manifest: \(systemReason())", directory: directory) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= maximumManifestBytes else {
            throw error("Invalid recovery manifest file or size", directory: directory)
        }
        var data = Data(count: Int(info.st_size))
        try data.withUnsafeMutableBytes {
            try readAll(into: $0.baseAddress!, count: $0.count, from: fd, offset: 0, directory: directory)
        }
        let manifest: Manifest
        do { manifest = try JSONDecoder().decode(Manifest.self, from: data) }
        catch { throw self.error("Cannot decode the committed recovery manifest: \(error)", directory: directory) }
        try validateSnapshot(manifest.snapshot, directory: directory)
        guard manifest.version == 1, manifest.sampleRate == 48_000, manifest.channels == 2,
              manifest.audioFile == "audio.caf", manifest.rawFile == nil || manifest.rawFile == "microphone.caf",
              manifest.audioFrames >= 0, manifest.audioFrames <= maximumFrames,
              manifest.timelineFrames >= 0, manifest.timelineFrames <= maximumFrames,
              manifest.spans.count <= maximumSpans,
              abs(manifest.snapshot.committedSeconds - Double(manifest.timelineFrames) / sampleRate) < 1 / sampleRate,
              abs(manifest.snapshot.elapsedSeconds - Double(manifest.timelineFrames) / sampleRate) < 1 / sampleRate else {
            throw error("Unsupported or inconsistent recovery manifest", directory: directory)
        }
        var end: Int64 = 0
        var frames: Int64 = 0
        for span in manifest.spans {
            guard span.startFrame >= end, span.frameCount > 0,
                  span.startFrame <= maximumFrames - span.frameCount,
                  frames <= maximumFrames - span.frameCount else {
                throw error("Invalid audio spans in the recovery manifest", directory: directory)
            }
            end = span.endFrame
            frames += span.frameCount
        }
        guard frames == manifest.audioFrames, end <= manifest.timelineFrames else {
            throw error("The committed audio extent does not match its timeline", directory: directory)
        }
        return manifest
    }

    private static func openAudio(_ name: String, channels: Int, frames: Int64,
                                  in directoryFD: Int32, directory: URL) throws -> Int32 {
        let fd = openat(directoryFD, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw error("Cannot open committed \(name): \(systemReason())", directory: directory) }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size >= headerBytes + frames * Int64(channels * 4) else {
                throw error("Committed \(name) is truncated or is not a regular file", directory: directory)
            }
            var header = Data(count: Int(headerBytes))
            try header.withUnsafeMutableBytes {
                try readAll(into: $0.baseAddress!, count: $0.count, from: fd, offset: 0, directory: directory)
            }
            let legacyHeader = cafHeader(channels: channels, formatFlags: 9)
            guard header == cafHeader(channels: channels) || header == legacyHeader else {
                throw error("Unsupported CAF header in \(name)", directory: directory)
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func cafHeader(channels: Int, formatFlags: UInt32 = 3) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var value = value.bigEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "caff".utf8)
        append(UInt16(1))
        append(UInt16(0))
        data.append(contentsOf: "desc".utf8)
        append(UInt64(32))
        append(sampleRate.bitPattern)
        data.append(contentsOf: "lpcm".utf8)
        append(formatFlags)
        append(UInt32(channels * 4))
        append(UInt32(1))
        append(UInt32(channels))
        append(UInt32(32))
        data.append(contentsOf: "data".utf8)
        append(UInt64.max)
        append(UInt32(0))
        return data
    }

    private static func openDirectory(_ directory: URL) throws -> Int32 {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw error("Cannot open the existing directory: \(systemReason())", directory: directory) }
        return fd
    }

    private static func openAnchoredDirectory(_ directory: URL) throws -> AnchoredDirectory {
        let clean = directory.standardizedFileURL
        let leaf = clean.lastPathComponent
        guard !leaf.isEmpty, leaf != "/", leaf != ".", leaf != ".." else {
            throw error("Invalid recovery directory path", directory: clean)
        }
        let parentURL = clean.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let parentFD = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else {
            throw error("Cannot open parent directory: \(systemReason())", directory: clean)
        }
        var entryStat = Darwin.stat()
        guard fstatat(parentFD, leaf, &entryStat, AT_SYMLINK_NOFOLLOW) == 0 else {
            let reason = systemReason()
            close(parentFD)
            throw error("Cannot inspect recovery directory entry: \(reason)", directory: clean)
        }
        guard (entryStat.st_mode & S_IFMT) == S_IFDIR else {
            close(parentFD)
            throw error("Recovery path is not a regular directory", directory: clean)
        }
        let directoryFD = openat(parentFD, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else {
            let reason = systemReason()
            close(parentFD)
            throw error("Cannot open recovery directory: \(reason)", directory: clean)
        }
        var dirStat = Darwin.stat()
        guard fstat(directoryFD, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_dev == entryStat.st_dev,
              dirStat.st_ino == entryStat.st_ino else {
            close(directoryFD)
            close(parentFD)
            throw error("Recovery directory identity changed while opening", directory: clean)
        }
        let anchoredURL = parentURL.appendingPathComponent(leaf, isDirectory: true)
        return AnchoredDirectory(parentFD: parentFD, directoryFD: directoryFD, leaf: leaf, url: anchoredURL, stat: dirStat)
    }

    private static func listDirectoryEntries(in directoryFD: Int32, directory: URL) throws -> [String] {
        let dupFD = dup(directoryFD)
        guard dupFD >= 0 else {
            throw error("Cannot duplicate directory descriptor: \(systemReason())", directory: directory)
        }
        guard let stream = fdopendir(dupFD) else {
            let reason = systemReason()
            close(dupFD)
            throw error("Cannot open directory stream: \(reason)", directory: directory)
        }
        defer { closedir(stream) }
        rewinddir(stream)
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 {
                    throw error("Cannot read directory entries: \(systemReason())", directory: directory)
                }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            names.append(name)
        }
        return names
    }

    private static func verifyEmptyAudioFile(_ name: String, channels: Int, in directoryFD: Int32, directory: URL) -> Bool {
        let fd = openat(directoryFD, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size == headerBytes else {
            return false
        }
        var header = Data(count: Int(headerBytes))
        do {
            try header.withUnsafeMutableBytes {
                try readAll(into: $0.baseAddress!, count: $0.count, from: fd, offset: 0, directory: directory)
            }
        } catch {
            return false
        }
        return header == cafHeader(channels: channels) || header == cafHeader(channels: channels, formatFlags: 9)
    }

    private static func checkLocked(in directoryFD: Int32) -> Bool {
        let fd = openat(directoryFD, "writer.lock", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    private static func acquireLock(_ directoryFD: Int32, directory: URL) throws -> Int32 {
        let fd = openat(directoryFD, "writer.lock", O_RDWR | O_CREAT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw error("Cannot open the recovery lock: \(systemReason())", directory: directory) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            close(fd)
            throw error("The recovery lock is not a private regular file", directory: directory)
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw error("This recovery directory has an active writer or recovery process", directory: directory)
        }
        return fd
    }

    private static func createFile(_ name: String, in directoryFD: Int32, directory: URL) throws -> Int32 {
        let fd = openat(directoryFD, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw error("Cannot create \(name): \(systemReason())", directory: directory) }
        return fd
    }

    private static func replaceManifest(_ data: Data, in directoryFD: Int32, directory: URL) throws {
        let name = "manifest-\(UUID().uuidString.lowercased()).tmp"
        let fd = try createFile(name, in: directoryFD, directory: directory)
        defer { close(fd) }
        try writeAll(data, to: fd, directory: directory)
        try sync(fd, directory: directory)
        guard renameat(directoryFD, name, directoryFD, "manifest.json") == 0 else {
            throw error("Cannot publish the recovery checkpoint: \(systemReason())", directory: directory)
        }
        try sync(directoryFD, directory: directory)
    }

    private static func publish(_ stage: String, as name: String, in directoryFD: Int32, directory: URL) throws {
        guard linkat(directoryFD, stage, directoryFD, name, 0) == 0 else {
            throw error("Cannot publish \(name) without overwriting an existing file: \(systemReason())", directory: directory)
        }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func writeAll(_ data: Data, to fd: Int32, directory: URL) throws {
        try data.withUnsafeBytes { try writeAll($0, to: fd, directory: directory) }
    }

    private static func writeAll(_ bytes: UnsafeRawBufferPointer, to fd: Int32, directory: URL) throws {
        var offset = 0
        while offset < bytes.count {
            let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw error("Cannot write recovery data: \(systemReason())", directory: directory) }
            offset += count
        }
    }

    private static func readAll(into buffer: UnsafeMutableRawPointer, count: Int, from fd: Int32,
                                offset: Int64, directory: URL) throws {
        var readCount = 0
        while readCount < count {
            let result = pread(fd, buffer.advanced(by: readCount), count - readCount, offset + Int64(readCount))
            if result < 0 && errno == EINTR { continue }
            guard result > 0 else { throw error("Cannot read the committed audio extent: \(systemReason())", directory: directory) }
            readCount += result
        }
    }

    private static func sync(_ fd: Int32, directory: URL) throws {
        while fsync(fd) != 0 {
            if errno == EINTR { continue }
            throw error("Cannot synchronize recovery data: \(systemReason())", directory: directory)
        }
    }

    private static func systemReason() -> String {
        String(cString: strerror(errno))
    }
}
