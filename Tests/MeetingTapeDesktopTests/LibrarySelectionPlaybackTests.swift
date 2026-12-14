import AVFoundation
import Foundation
import Testing
import MeetingTapeCore
@testable import MeetingTapeTranscription
@testable import MeetingTapeDesktop

@Test @MainActor
func visibleSelectionFollowsSearchFiltersAndExternalUpdates() {
    let library = LibraryStore()
    let cedar = reviewItem("Cedar", path: "/tmp/cedar.m4a", seconds: 2, starred: true)
    let billing = reviewItem("Billing", path: "/tmp/billing.m4a", seconds: 1, starred: true)
    library.records = [billing, cedar]
    #expect(library.selectedID == cedar.id)
    let cedarToken = library.selectionToken

    library.matchingContentIDs = [billing.id]
    library.query = "cedar"
    #expect(library.matchingContentIDs.isEmpty)
    library.matchingContentIDs = [billing.id]
    #expect(library.visibleRecords.map(\.id) == [cedar.id, billing.id])
    #expect(library.selectionToken == cedarToken)

    library.stepSelection(Int.max)
    #expect(library.selectedID == billing.id)
    let billingToken = library.selectionToken
    library.query = ""
    library.filter = "starred"
    #expect(library.selectionToken == billingToken)

    library.records[0].starred = false
    #expect(library.selectedID == cedar.id)
    library.query = "cedar"
    library.records[1].title = "Retitled"
    #expect(library.selected == nil)
    #expect(library.selectionToken == nil)
    library.query = ""
    library.pendingItemIDs = [billing.id]
    library.filter = "tasks"
    #expect(library.selectedID == billing.id)
    library.pendingItemIDs = [cedar.id]
    #expect(library.selectedID == cedar.id)
    library.records.removeAll { $0.id == cedar.id }
    #expect(library.selectedID == nil)
}

@Test @MainActor
func backgroundLibraryAppendPreservesReviewFocus() {
    let library = LibraryStore()
    let cedar = reviewItem("Cedar", path: "/tmp/cedar.m4a", seconds: 1)
    let recovered = reviewItem("Recovered", path: "/tmp/recovered.m4a", seconds: 2)
    library.appendMissing([cedar], autoSelectIfEmpty: false)
    #expect(library.visibleRecords == [cedar])
    #expect(library.selected == nil)

    library.select(cedar.id)
    let token = library.selectionToken
    library.appendMissing([recovered], autoSelectIfEmpty: false)
    #expect(library.visibleRecords == [recovered, cedar])
    #expect(library.selected == cedar)
    #expect(library.selectionToken == token)
}

@Test @MainActor
func reviewReleasesAudioAndRejectsStaleCallbacksWhenSelectionChanges() async throws {
    let suite = "meetingtape-review-\(UUID().uuidString)"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions"))),
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        transcription: TranscriptionModel(storeRoot: root.appendingPathComponent("transcription"), checkCredentials: { false })
    )
    let cedarURL = root.appendingPathComponent("cedar.wav")
    let billingURL = root.appendingPathComponent("billing.wav")
    try writeReviewWave(to: cedarURL, seconds: 4, level: 0.25)
    try writeReviewWave(to: billingURL, seconds: 2, level: 0.5)
    let cedar = reviewItem("Cedar", path: cedarURL.path, seconds: 2)
    let billing = reviewItem("Billing", path: billingURL.path, seconds: 1)

    model.records = [cedar, billing]
    let firstCedarToken = try #require(model.selectionToken)
    model.playbackRate = 1.5
    model.locateSegment(3)
    #expect(model.playbackDuration == 4)
    #expect(model.playbackSeconds == 3)
    model.playbackError = "旧会议的播放错误"
    model.errorMessage = "录音错误"

    model.query = "billing"
    #expect(model.selectedID == billing.id)
    #expect(model.playbackError == nil)
    #expect(model.errorMessage == "录音错误")
    #expect(model.playbackDuration == 0)
    #expect(model.waveform.system.isEmpty)
    model.locateSegment(1)
    #expect(model.playbackDuration == 2)
    #expect(model.playbackSeconds == 1)

    model.query = "no match"
    #expect(model.selected == nil)
    #expect(model.playbackSeconds == 0)
    #expect(model.playbackDuration == 0)
    #expect(model.waveform.system.isEmpty)
    #expect(!model.playing)
    #expect(!model.isPlaybackTimerActive)

    model.query = "cedar"
    #expect(model.selectedID == cedar.id)
    #expect(model.selectionToken != firstCedarToken)
    model.locateSegment(2, selectionToken: firstCedarToken)
    #expect(model.playbackDuration == 0)
    model.locateSegment(1.5, selectionToken: model.selectionToken)
    model.seek(3, selectionToken: firstCedarToken)
    #expect(model.playbackSeconds == 1.5)
    #expect(model.playbackRate == 1.5)

    let deadline = ContinuousClock.now + .seconds(2)
    while model.waveform.system.isEmpty && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.waveform.system.count == 160)
    #expect(model.waveform.system.first == 0.25)
    #expect(model.playbackError == nil)

    var recording = SessionSnapshot(sessionID: "live", recoveryPath: root.path)
    recording.state = .recording
    model.snapshot = recording
    model.locateSegment(1)
    #expect(model.selectedID == cedar.id)
    #expect(model.playbackDuration == 0)
}

private func reviewItem(_ title: String, path: String, seconds: TimeInterval, starred: Bool = false) -> RecordingItem {
    var snapshot = SessionSnapshot(sessionID: title, recoveryPath: path + ".recovery")
    snapshot.startedAt = ISO8601Timestamp.string(from: Date(timeIntervalSince1970: seconds))
    snapshot.state = .completed
    snapshot.outputPath = path
    return RecordingItem(snapshot: snapshot, title: title, starred: starred)
}

private func writeReviewWave(to url: URL, seconds: Double, level: Float) throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 2))
    let frames = AVAudioFrameCount(seconds * format.sampleRate)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    let channels = try #require(buffer.floatChannelData)
    for channel in 0..<2 {
        channels[channel].initialize(repeating: level, count: Int(frames))
    }
    buffer.frameLength = frames
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
}

@Test @MainActor
func relinkingKeepsFilteredFocusAndRejectsTranscriptsOwnedByAnotherMeeting() throws {
    let library = LibraryStore()
    let original = reviewItem("Cedar", path: "/tmp/lost.m4a", seconds: 4)
    let other = reviewItem("Billing", path: "/tmp/other.m4a", seconds: 6)
    library.records = [original, other]
    library.query = "deadline"
    library.matchingContentIDs = [other.id, original.id]
    library.pendingItemIDs = [other.id, original.id]
    library.filter = "tasks"
    library.select(original.id)
    var changed: [String] = []
    library.onSelectionChange = { item, _ in changed.append(item?.id ?? "") }
    var linked = original
    linked.snapshot.outputPath = "/tmp/found.m4a"
    linked.legacyTaskIDs = ["old"]
    library.relink(original, to: linked)
    #expect(changed == [linked.id])
    #expect(library.selectedID == linked.id)
    #expect(library.visibleRecords.count == 2)
    let restored = try JSONDecoder().decode(RecordingItem.self, from: JSONEncoder().encode(linked))
    let transcription = TranscriptionModel(checkCredentials: { false })
    func task(_ id: String, path: String, owner: String?) -> TranscriptionTask {
        TranscriptionTask(schemaVersion: 2, id: id, inputPath: path, inputSHA256: "test", sessionID: owner,
                          duration: 4, createdAt: "2026-12-14T10:00:00Z", primaryModel: .qwen,
                          runs: [TranscriptRun(model: .qwen, revision: "r1", sources: [.merged])], recognitionMode: .merged)
    }
    let foreign = task("foreign", path: linked.id, owner: UUID().uuidString)
    let legacy = task("old", path: original.id, owner: nil)
    transcription.tasks = [foreign]
    #expect(transcription.task(for: restored) == nil)
    #expect(transcription.task(for: restored.id, sessionID: restored.snapshot.sessionID) == nil)
    transcription.tasks = [foreign, legacy]
    #expect(transcription.task(for: restored)?.id == legacy.id)
    var removed = restored
    removed.removedAt = Date()
    library.records = [removed, other]
    #expect(library.selectedID == other.id)
    #expect(library.visibleRecords == [other])
}

@Test
func rebuildProtectsOriginalIndexAndRefusesAStalePreview() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = LibraryFiles(directory: directory)
    let index = directory.appendingPathComponent("library.json")
    try Data("broken".utf8).write(to: index)
    let stale = try await files.scan(directories: [directory.path], existing: [])
    let newer = Data("changed on disk".utf8)
    try newer.write(to: index)
    await #expect(throws: DesktopFailure.self) { try await files.commit(stale) }
    #expect(try Data(contentsOf: index) == newer)
    let current = try await files.scan(directories: [directory.path], existing: [])
    let backup = try #require(try await files.commit(current))
    #expect(try Data(contentsOf: backup) == newer)
    #expect(try await files.load().isEmpty)
}
