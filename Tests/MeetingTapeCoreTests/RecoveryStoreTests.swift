import AVFoundation
import Darwin
import Foundation
import Testing
@testable import MeetingTapeCore

@Test(arguments: [false, true]) func recoveryUsesCommittedTimelineAndRawSamples(legacyCAFHeader: Bool) throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let directory = root.appendingPathComponent("session.recovery")
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: root) }
    let existing = root.appendingPathComponent("existing.m4a")
    try Data("existing recording".utf8).write(to: existing)
    var snapshot = SessionSnapshot(recoveryPath: directory.path)
    let stereo = (0..<48_000).flatMap { frame -> [Float] in
        let time = Double(frame) / 48_000
        return [Float(0.15 * sin(2 * .pi * 440 * time)), Float(0.12 * sin(2 * .pi * 880 * time))]
    }
    do {
        let store = try RecoveryStore(directory: directory, keepRaw: true, snapshot: snapshot)
        try store.append(stereo: stereo, rawMicrophone: Array(repeating: 0.125, count: 48_000), at: 0)
        try store.append(stereo: stereo, rawMicrophone: Array(repeating: 0.25, count: 48_000), at: 144_000)
        snapshot.elapsedSeconds = 5
        #expect(try store.checkpoint(snapshot) == 240_000)
        for (name, channels, expected) in [("audio.caf", 2, Array(stereo.prefix(4))),
                                           ("microphone.caf", 1, [Float](repeating: 0.125, count: 2))] {
            let file = try AVAudioFile(forReading: directory.appendingPathComponent(name),
                                       commonFormat: .pcmFormatFloat32, interleaved: true)
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 2))
            try file.read(into: pcm, frameCount: 2)
            let decoded = Array(UnsafeBufferPointer(start: try #require(pcm.floatChannelData?[0]), count: 2 * channels))
            #expect(decoded == expected)
        }
        do {
            _ = try RecoveryStore.recover(directory: directory, outputDirectory: root)
            Issue.record("Recovery accepted a live writer")
        } catch {
            #expect(String(describing: error).contains("active writer"))
        }
        try store.append(stereo: stereo, rawMicrophone: Array(repeating: 0.75, count: 48_000), at: 240_000)
    }
    if legacyCAFHeader {
        for name in ["audio.caf", "microphone.caf"] {
            let file = try FileHandle(forWritingTo: directory.appendingPathComponent(name))
            try file.seek(toOffset: 32)
            try file.write(contentsOf: Data([0, 0, 0, 9]))
            try file.close()
        }
    }
    let result = try RecoveryStore.recover(directory: directory, outputDirectory: root)
    #expect(result.state == .completed)
    #expect(result.elapsedSeconds == 5)
    #expect(result.committedSeconds == 5)
    #expect(try Data(contentsOf: existing) == Data("existing recording".utf8))
    #expect(!manager.fileExists(atPath: directory.path))
    let audioURL = URL(fileURLWithPath: try #require(result.outputPath))
    let metadata = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: audioURL.deletingPathExtension().appendingPathExtension("json")))
    #expect(metadata.outputPath == result.outputPath)
    #expect(metadata.rawOutputPath == result.rawOutputPath)
    #expect(metadata.state == .completed)
    let audio = try AVAudioFile(forReading: audioURL, commonFormat: .pcmFormatFloat32, interleaved: true)
    #expect(audio.processingFormat.sampleRate == 48_000)
    #expect(audio.processingFormat.channelCount == 2)
    #expect(abs(audio.length - 240_000) < 4_096)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 48_000))
    audio.framePosition = 72_000
    try audio.read(into: buffer, frameCount: 48_000)
    let samples = try #require(buffer.floatChannelData?[0])
    #expect((0..<96_000).allSatisfy { abs(samples[$0]) < 0.0001 })
    let rawURL = URL(fileURLWithPath: try #require(result.rawOutputPath))
    let raw = try AVAudioFile(forReading: rawURL, commonFormat: .pcmFormatFloat32, interleaved: true)
    #expect(raw.length == 240_000)
    #expect(raw.processingFormat.channelCount == 1)
    let rawBuffer = try #require(AVAudioPCMBuffer(pcmFormat: raw.processingFormat, frameCapacity: 240_000))
    try raw.read(into: rawBuffer)
    let rawSamples = try #require(rawBuffer.floatChannelData?[0])
    #expect(rawSamples[24_000] == 0.125)
    #expect(rawSamples[96_000] == 0)
    #expect(rawSamples[168_000] == 0.25)
    #expect(rawSamples[216_000] == 0)
}

@Test func recoveryRefusesTruncatedCommittedExtentAndKeepsMaterials() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let directory = root.appendingPathComponent("session.recovery")
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: root) }
    var snapshot = SessionSnapshot(recoveryPath: directory.path)
    do {
        let store = try RecoveryStore(directory: directory, keepRaw: false, snapshot: snapshot)
        try store.append(stereo: Array(repeating: 0.1, count: 960), rawMicrophone: nil, at: 0)
        snapshot.elapsedSeconds = 0.01
        try store.checkpoint(snapshot)
    }
    let audioURL = directory.appendingPathComponent("audio.caf")
    let originalAudio = try Data(contentsOf: audioURL)
    try originalAudio.dropLast().write(to: audioURL)
    let manifestURL = directory.appendingPathComponent("manifest.json")
    let originalManifest = try Data(contentsOf: manifestURL)
    do {
        _ = try RecoveryStore.recover(directory: directory, outputDirectory: root)
        Issue.record("Recovery accepted a truncated committed extent")
    } catch {
        #expect(String(describing: error).contains("truncated"))
    }
    #expect(try Data(contentsOf: manifestURL) == originalManifest)
    #expect(try Data(contentsOf: audioURL) == originalAudio.dropLast())
}

@Test func recoveryAvailabilityReadsTheCommittedManifest() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let directory = root.appendingPathComponent("session.recovery")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var snapshot = SessionSnapshot(recoveryPath: directory.path)
    do {
        let store = try RecoveryStore(directory: directory, keepRaw: false, snapshot: snapshot)
        #expect(try RecordingRecovery.hasCommittedTimeline(directory: directory.path) == false)
        try store.append(stereo: Array(repeating: 0.125, count: 960), rawMicrophone: nil, at: 0)
        #expect(try RecordingRecovery.hasCommittedTimeline(directory: directory.path) == false)
        snapshot.elapsedSeconds = 0.01
        try store.checkpoint(snapshot)
    }
    let manifest = directory.appendingPathComponent("manifest.json")
    let before = try Data(contentsOf: manifest)
    #expect(try RecordingRecovery.hasCommittedTimeline(directory: directory.path))
    #expect(try Data(contentsOf: manifest) == before)
    try Data("invalid".utf8).write(to: manifest)
    #expect(throws: (any Error).self) { try RecordingRecovery.hasCommittedTimeline(directory: directory.path) }
}


@Test func recoveryInspectDetectsLockAndTimelineFrames() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-inspect-\(UUID().uuidString)")
    let directory = root.appendingPathComponent(".meetingtape-test1.recovery")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var snapshot = SessionSnapshot(sessionID: "inspect-session", recoveryPath: directory.path)
    do {
        let store = try RecoveryStore(directory: directory, keepRaw: false, snapshot: snapshot)
        let locked = try RecordingRecovery.inspect(directory: directory.path)
        #expect(locked.locked == true)
        #expect(locked.isEmpty == true)
        #expect(RecordingRecovery.isLocked(directory: directory.path) == true)
        try store.append(stereo: Array(repeating: 0.1, count: 960), rawMicrophone: nil, at: 0)
        snapshot.elapsedSeconds = 0.01
        try store.checkpoint(snapshot)
    }
    let unlocked = try RecordingRecovery.inspect(directory: directory.path)
    #expect(unlocked.locked == false)
    #expect(unlocked.isEmpty == false)
    #expect(unlocked.hasCommittedTimeline == true)
    #expect(unlocked.timelineFrames == 480)
    #expect(unlocked.audioFrames == 480)
    #expect(unlocked.snapshot.sessionID == "inspect-session")
}

@Test func removeEmptyIfUnusedEnforcesLockEmptyAndNoExtraFiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-empty-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // 1. Locked empty directory must NOT be removed
    let lockedDir = root.appendingPathComponent(".meetingtape-locked.recovery")
    try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
    let lockedSnap = SessionSnapshot(sessionID: "locked-session", recoveryPath: lockedDir.path)
    let activeStore = try RecoveryStore(directory: lockedDir, keepRaw: false, snapshot: lockedSnap)
    #expect(try RecordingRecovery.removeEmptyIfUnused(directory: lockedDir.path) == nil)
    #expect(FileManager.default.fileExists(atPath: lockedDir.path))
    withExtendedLifetime(activeStore) {}

    // 2. Unlocked 0-frame directory with no extra files IS removed cleanly
    let emptyDir = root.appendingPathComponent(".meetingtape-empty.recovery")
    try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
    do {
        let snap = SessionSnapshot(sessionID: "empty-session", recoveryPath: emptyDir.path)
        _ = try RecoveryStore(directory: emptyDir, keepRaw: false, snapshot: snap)
    }
    let removedID = try RecordingRecovery.removeEmptyIfUnused(directory: emptyDir.path)
    #expect(removedID == "empty-session")
    #expect(!FileManager.default.fileExists(atPath: emptyDir.path))

    // 3. Non-empty directory (timelineFrames > 0) must NEVER be removed
    let audioDir = root.appendingPathComponent(".meetingtape-audio.recovery")
    try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
    do {
        var snap = SessionSnapshot(sessionID: "audio-session", recoveryPath: audioDir.path)
        let store = try RecoveryStore(directory: audioDir, keepRaw: false, snapshot: snap)
        try store.append(stereo: Array(repeating: 0.1, count: 960), rawMicrophone: nil, at: 0)
        snap.elapsedSeconds = 0.01
        try store.checkpoint(snap)
    }
    #expect(try RecordingRecovery.removeEmptyIfUnused(directory: audioDir.path) == nil)
    #expect(FileManager.default.fileExists(atPath: audioDir.path))

    // 4. Empty directory containing unexpected extra file must NOT be removed
    let extraDir = root.appendingPathComponent(".meetingtape-extra.recovery")
    try FileManager.default.createDirectory(at: extraDir, withIntermediateDirectories: true)
    do {
        let snap = SessionSnapshot(sessionID: "extra-session", recoveryPath: extraDir.path)
        _ = try RecoveryStore(directory: extraDir, keepRaw: false, snapshot: snap)
    }
    try Data("keep".utf8).write(to: extraDir.appendingPathComponent("notes.txt"))
    #expect(try RecordingRecovery.removeEmptyIfUnused(directory: extraDir.path) == nil)
    #expect(FileManager.default.fileExists(atPath: extraDir.appendingPathComponent("notes.txt").path))
}

@Test func discoverSkipsLockedAndHostTransportClearsMatchingFailedCache() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-discover-\(UUID().uuidString)")
    let stateDir = root.appendingPathComponent("state")
    let outDir = root.appendingPathComponent("out")
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let lockedDir = outDir.appendingPathComponent(".meetingtape-live.recovery")
    let orphanDir = outDir.appendingPathComponent(".meetingtape-orphan.recovery")
    let emptyDir = outDir.appendingPathComponent(".meetingtape-empty.recovery")
    for d in [lockedDir, orphanDir, emptyDir] {
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    }

    let liveStore = try RecoveryStore(directory: lockedDir, keepRaw: false,
                                      snapshot: SessionSnapshot(sessionID: "live", recoveryPath: lockedDir.path))
    do {
        var snap = SessionSnapshot(sessionID: "orphan", recoveryPath: orphanDir.path)
        let store = try RecoveryStore(directory: orphanDir, keepRaw: false, snapshot: snap)
        try store.append(stereo: Array(repeating: 0.2, count: 960), rawMicrophone: nil, at: 0)
        snap.elapsedSeconds = 0.01
        try store.checkpoint(snap)
    }
    var emptySnap = SessionSnapshot(sessionID: "empty", recoveryPath: emptyDir.path)
    emptySnap.state = .failed
    do {
        _ = try RecoveryStore(directory: emptyDir, keepRaw: false, snapshot: emptySnap)
    }

    let entries = RecordingRecovery.discover(in: [outDir.path])
    let validIDs = entries.compactMap { entry -> String? in
        if case .valid(let insp) = entry { return insp.snapshot.sessionID }
        return nil
    }
    #expect(Set(validIDs) == Set(["orphan", "empty"]))
    withExtendedLifetime(liveStore) {}

    // Verify HostTransport.removeEmptyRecovery clears matching last-session.json
    let paths = try HostPaths(environment: ["MEETINGTAPE_STATE_DIR": stateDir.path])
    try SessionCache.store(emptySnap, paths: paths)
    #expect(try HostTransport.querySnapshot(.status, paths: paths)?.sessionID == "empty")
    #expect(try HostTransport.removeEmptyRecovery(directory: emptyDir.path, paths: paths) == true)
    #expect(!FileManager.default.fileExists(atPath: emptyDir.path))
    #expect(try HostTransport.querySnapshot(.status, paths: paths) == nil)
}


@Test func removeEmptyIfUnusedPreservesUncheckpointedPCMAndInvalidCAF() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-pcm-guard-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // 1. 0-frame manifest, but audio.caf has uncheckpointed PCM payload appended before crash
    let uncheckpointedAudio = root.appendingPathComponent(".meetingtape-uncheckpointed-audio.recovery")
    try FileManager.default.createDirectory(at: uncheckpointedAudio, withIntermediateDirectories: true)
    do {
        let snap = SessionSnapshot(sessionID: "uncheckpointed-audio", recoveryPath: uncheckpointedAudio.path)
        let store = try RecoveryStore(directory: uncheckpointedAudio, keepRaw: false, snapshot: snap)
        // Append PCM without calling checkpoint(): manifest remains 0 frames, audio.caf size > 68 bytes.
        try store.append(stereo: Array(repeating: 0.25, count: 960), rawMicrophone: nil, at: 0)
    }
    let audioSizeBefore = try FileManager.default.attributesOfItem(atPath: uncheckpointedAudio.appendingPathComponent("audio.caf").path)[.size] as? Int64
    #expect((audioSizeBefore ?? 0) > 68)
    #expect(try RecordingRecovery.removeEmptyIfUnused(directory: uncheckpointedAudio.path) == nil)
    #expect(FileManager.default.fileExists(atPath: uncheckpointedAudio.appendingPathComponent("audio.caf").path))

    // 2. 0-frame manifest with keepRaw, audio.caf is 68 bytes, but microphone.caf has extra PCM payload
    let uncheckpointedMic = root.appendingPathComponent(".meetingtape-uncheckpointed-mic.recovery")
    try FileManager.default.createDirectory(at: uncheckpointedMic, withIntermediateDirectories: true)
    do {
        let snap = SessionSnapshot(sessionID: "uncheckpointed-mic", recoveryPath: uncheckpointedMic.path)
        _ = try RecoveryStore(directory: uncheckpointedMic, keepRaw: true, snapshot: snap)
    }
    let micHandle = try FileHandle(forWritingTo: uncheckpointedMic.appendingPathComponent("microphone.caf"))
    try micHandle.seekToEnd()
    try micHandle.write(contentsOf: Data(repeating: 0x11, count: 16))
    try micHandle.close()
    #expect(try RecordingRecovery.removeEmptyIfUnused(directory: uncheckpointedMic.path) == nil)
    #expect(FileManager.default.fileExists(atPath: uncheckpointedMic.appendingPathComponent("microphone.caf").path))

    // 3. 0-frame manifest with corrupt 68-byte CAF header must NOT be deleted
    let corruptCAF = root.appendingPathComponent(".meetingtape-corrupt-caf.recovery")
    try FileManager.default.createDirectory(at: corruptCAF, withIntermediateDirectories: true)
    do {
        let snap = SessionSnapshot(sessionID: "corrupt-caf", recoveryPath: corruptCAF.path)
        _ = try RecoveryStore(directory: corruptCAF, keepRaw: false, snapshot: snap)
    }
    try Data(repeating: 0x00, count: 68).write(to: corruptCAF.appendingPathComponent("audio.caf"))
    #expect(try RecordingRecovery.removeEmptyIfUnused(directory: corruptCAF.path) == nil)
    #expect(FileManager.default.fileExists(atPath: corruptCAF.appendingPathComponent("audio.caf").path))
}

@Test func discoverAndRemoveEmptyRejectSymlinkRecoveryDirectories() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-symlink-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let outsideDir = root.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let targetEmpty = outsideDir.appendingPathComponent(".meetingtape-outside-empty.recovery")
    let targetAudio = outsideDir.appendingPathComponent(".meetingtape-outside-audio.recovery")
    try FileManager.default.createDirectory(at: targetEmpty, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: targetAudio, withIntermediateDirectories: true)
    do {
        let snap = SessionSnapshot(sessionID: "outside-empty", recoveryPath: targetEmpty.path)
        _ = try RecoveryStore(directory: targetEmpty, keepRaw: false, snapshot: snap)
    }
    do {
        var snap = SessionSnapshot(sessionID: "outside-audio", recoveryPath: targetAudio.path)
        let store = try RecoveryStore(directory: targetAudio, keepRaw: false, snapshot: snap)
        try store.append(stereo: Array(repeating: 0.2, count: 960), rawMicrophone: nil, at: 0)
        snap.elapsedSeconds = 0.01
        try store.checkpoint(snap)
    }

    let symEmpty = outDir.appendingPathComponent(".meetingtape-sym-empty.recovery")
    let symAudio = outDir.appendingPathComponent(".meetingtape-sym-audio.recovery")
    try FileManager.default.createSymbolicLink(at: symEmpty, withDestinationURL: targetEmpty)
    try FileManager.default.createSymbolicLink(at: symAudio, withDestinationURL: targetAudio)

    // discover() must never follow symlink recovery directories outside root
    let discovered = RecordingRecovery.discover(in: [outDir.path])
    #expect(discovered.isEmpty)

    // removeEmptyIfUnused() must refuse symlink recovery directory and preserve target untouched
    #expect(try RecordingRecovery.removeEmptyIfUnused(directory: symEmpty.path) == nil)
    #expect(FileManager.default.fileExists(atPath: targetEmpty.appendingPathComponent("manifest.json").path))
    #expect(FileManager.default.fileExists(atPath: targetEmpty.appendingPathComponent("audio.caf").path))
    #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: symEmpty.path)) != nil)
}

@Test func isLockedAndDiscoverDoNotBlockOnFIFOWriterLock() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-fifo-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let fifoDir = outDir.appendingPathComponent(".meetingtape-fifo.recovery")
    try FileManager.default.createDirectory(at: fifoDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    do {
        let snap = SessionSnapshot(sessionID: "fifo-session", recoveryPath: fifoDir.path)
        _ = try RecoveryStore(directory: fifoDir, keepRaw: false, snapshot: snap)
    }
    let lockPath = fifoDir.appendingPathComponent("writer.lock").path
    try FileManager.default.removeItem(atPath: lockPath)
    #expect(mkfifo(lockPath, 0o600) == 0)

    // None of these may block on the readerless FIFO
    #expect(RecordingRecovery.isLocked(directory: fifoDir.path) == false)
    let entries = RecordingRecovery.discover(in: [outDir.path])
    #expect(entries.count == 1)
    #expect(try RecordingRecovery.removeEmptyIfUnused(directory: fifoDir.path) == nil)
    #expect(FileManager.default.fileExists(atPath: fifoDir.appendingPathComponent("manifest.json").path))
}

@Test func readOnlyParentPreventsHalfCleanAndSessionCacheClearSurfacesErrors() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-ro-parent-\(UUID().uuidString)")
    let roParent = root.appendingPathComponent("ro-parent")
    let stateDir = root.appendingPathComponent("state")
    let emptyDir = roParent.appendingPathComponent(".meetingtape-ro-empty.recovery")
    try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer {
        _ = chmod(roParent.path, 0o700)
        _ = chmod(stateDir.path, 0o700)
        try? FileManager.default.removeItem(at: root)
    }

    var snap = SessionSnapshot(sessionID: "ro-empty-session", recoveryPath: emptyDir.path)
    snap.state = .failed
    do {
        _ = try RecoveryStore(directory: emptyDir, keepRaw: false, snapshot: snap)
    }

    // Make parent read-only so rename/rmdir cannot succeed
    #expect(chmod(roParent.path, 0o500) == 0)
    #expect(try RecordingRecovery.removeEmptyIfUnused(directory: emptyDir.path) == nil)
    // All internal files must remain completely intact (no half-cleaned directory!)
    #expect(FileManager.default.fileExists(atPath: emptyDir.appendingPathComponent("audio.caf").path))
    #expect(FileManager.default.fileExists(atPath: emptyDir.appendingPathComponent("manifest.json").path))
    #expect(FileManager.default.fileExists(atPath: emptyDir.appendingPathComponent("writer.lock").path))

    // Restore parent permissions; verify cache-clear error is thrown when stateDir is read-only
    #expect(chmod(roParent.path, 0o700) == 0)
    let paths = try HostPaths(environment: ["MEETINGTAPE_STATE_DIR": stateDir.path])
    try SessionCache.store(snap, paths: paths)
    #expect(chmod(stateDir.path, 0o500) == 0)

    let detailed = try HostTransport.removeEmptyRecoveryDetailed(directory: emptyDir.path, paths: paths)
    #expect(detailed.removedDirectory == true)
    #expect(detailed.sessionID == "ro-empty-session")
    #expect(detailed.cacheClearError != nil)
    #expect(FileManager.default.fileExists(atPath: stateDir.appendingPathComponent("last-session.json").path))

    // Direct clearFailedCache throws while unwritable, then succeeds once writable
    #expect(throws: Error.self) {
        try HostTransport.clearFailedCache(sessionID: "ro-empty-session", paths: paths)
    }
    #expect(chmod(stateDir.path, 0o700) == 0)
    try HostTransport.clearFailedCache(sessionID: "ro-empty-session", paths: paths)
    #expect(!FileManager.default.fileExists(atPath: stateDir.appendingPathComponent("last-session.json").path))
}


@Test func recoverAndInspectRejectLeafSymlinkRecoveryDirectory() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-recover-symlink-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let outsideDir = root.appendingPathComponent("outside")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let targetAudio = outsideDir.appendingPathComponent(".meetingtape-outside-recover.recovery")
    try FileManager.default.createDirectory(at: targetAudio, withIntermediateDirectories: true)
    do {
        var snap = SessionSnapshot(sessionID: "outside-recover", recoveryPath: targetAudio.path)
        let store = try RecoveryStore(directory: targetAudio, keepRaw: false, snapshot: snap)
        try store.append(stereo: Array(repeating: 0.25, count: 9_600), rawMicrophone: nil, at: 0)
        snap.elapsedSeconds = 0.1
        try store.checkpoint(snap)
    }

    let symAudio = outDir.appendingPathComponent(".meetingtape-sym-recover.recovery")
    try FileManager.default.createSymbolicLink(at: symAudio, withDestinationURL: targetAudio)

    #expect(throws: Error.self) {
        _ = try RecordingRecovery.inspect(directory: symAudio.path)
    }
    #expect(throws: Error.self) {
        _ = try RecordingRecovery.recover(directory: symAudio.path, outputDirectory: outDir.path)
    }
    let paths = try HostPaths(environment: ["MEETINGTAPE_STATE_DIR": stateDir.path])
    #expect(throws: Error.self) {
        _ = try HostTransport.recover(directory: symAudio.path, outputDirectory: outDir.path, paths: paths)
    }

    // Target recovery materials must remain completely untouched, and no .m4a output was produced
    #expect(FileManager.default.fileExists(atPath: targetAudio.appendingPathComponent("audio.caf").path))
    #expect(FileManager.default.fileExists(atPath: targetAudio.appendingPathComponent("manifest.json").path))
    #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: symAudio.path)) != nil)
    let outEntries = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
    #expect(!outEntries.contains(where: { $0.hasSuffix(".m4a") }))
}

@Test func removeEmptyIfUnusedOnlyRollsBackBeforeDeletingAndNeverRestoresHalfDeletedDir() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-partial-cleanup-\(UUID().uuidString)")
    let parent = root.appendingPathComponent("recordings")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

    var immutablePaths: [String] = []
    var restrictedDirs: [String] = []
    defer {
        for p in immutablePaths {
            _ = chflags(p, 0)
        }
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: parent.path) {
            for entry in entries {
                let candidate = parent.appendingPathComponent(entry).appendingPathComponent("manifest.json").path
                _ = chflags(candidate, 0)
            }
        }
        for d in restrictedDirs {
            _ = chmod(d, 0o700)
        }
        try? FileManager.default.removeItem(at: root)
    }

    // Part 1: First unlink fails before any file is deleted (!deletedAny) -> rolls back original name cleanly
    let roEmpty = parent.appendingPathComponent(".meetingtape-ro-inner.recovery")
    try FileManager.default.createDirectory(at: roEmpty, withIntermediateDirectories: true)
    do {
        let snap = SessionSnapshot(sessionID: "ro-inner", recoveryPath: roEmpty.path)
        _ = try RecoveryStore(directory: roEmpty, keepRaw: false, snapshot: snap)
    }
    #expect(chmod(roEmpty.path, 0o500) == 0)
    restrictedDirs.append(roEmpty.path)

    #expect(try RecordingRecovery.removeEmptyIfUnused(directory: roEmpty.path) == nil)
    #expect(FileManager.default.fileExists(atPath: roEmpty.appendingPathComponent("audio.caf").path))
    #expect(FileManager.default.fileExists(atPath: roEmpty.appendingPathComponent("manifest.json").path))
    #expect(FileManager.default.fileExists(atPath: roEmpty.appendingPathComponent("writer.lock").path))
    let entriesAfterRollback = try FileManager.default.contentsOfDirectory(atPath: parent.path)
    #expect(!entriesAfterRollback.contains(where: { $0.hasPrefix(".meetingtape-cleanup-") }))

    #expect(chmod(roEmpty.path, 0o700) == 0)
    try FileManager.default.removeItem(at: roEmpty)

    // Part 2: audio.caf unlinks (deletedAny == true), then manifest.json fails (UF_IMMUTABLE)
    // -> MUST throw and MUST NOT rename the half-deleted quarantine dir back to original .recovery name!
    let partialDir = parent.appendingPathComponent(".meetingtape-half-delete.recovery")
    try FileManager.default.createDirectory(at: partialDir, withIntermediateDirectories: true)
    do {
        let snap = SessionSnapshot(sessionID: "half-delete", recoveryPath: partialDir.path)
        _ = try RecoveryStore(directory: partialDir, keepRaw: false, snapshot: snap)
    }
    let manifestPath = partialDir.appendingPathComponent("manifest.json").path
    #expect(chflags(manifestPath, UInt32(UF_IMMUTABLE)) == 0)
    immutablePaths.append(manifestPath)

    #expect(throws: Error.self) {
        _ = try RecordingRecovery.removeEmptyIfUnused(directory: partialDir.path)
    }

    // Original .recovery path must NOT be restored as a half-deleted directory
    #expect(!FileManager.default.fileExists(atPath: partialDir.path))
    let parentEntries = try FileManager.default.contentsOfDirectory(atPath: parent.path)
    let quarantine = try #require(parentEntries.first(where: { $0.hasPrefix(".meetingtape-cleanup-") && $0.hasSuffix(".tmp") }))
    let quarantineURL = parent.appendingPathComponent(quarantine)
    let quarantinedManifest = quarantineURL.appendingPathComponent("manifest.json").path
    immutablePaths.append(quarantinedManifest)
    #expect(!FileManager.default.fileExists(atPath: quarantineURL.appendingPathComponent("audio.caf").path))
    #expect(FileManager.default.fileExists(atPath: quarantinedManifest))
    // discover() must not surface the quarantined half-deleted directory
    #expect(RecordingRecovery.discover(in: [parent.path]).isEmpty)
}
