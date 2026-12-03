import AVFoundation
import Foundation
import Testing
@testable import MeetingTapeCore
@testable import MeetingTapeDesktop
@testable import MeetingTapeTranscription

@Test(arguments: [true, false])
func savingFailedRecordingShowsProgressAndUpdatesThePanelAndLibrary(succeeds: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var failed = SessionSnapshot(recoveryPath: root.appendingPathComponent("recovery").path)
    failed.state = .failed
    failed.startedAt = "2000-01-01T00:00:00Z"
    failed.failureReason = "The microphone disconnected"
    var saved = failed
    saved.state = .completed
    saved.failureReason = nil
    let audio = root.appendingPathComponent("saved.caf")
    saved.outputPath = audio.path
    if succeeds {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        try AVAudioFile(forWriting: audio, settings: format.settings).write(from: buffer)
    }

    try await exerciseRecovery(root: root, failed: failed, saved: saved, audio: audio, succeeds: succeeds)
}

private actor RecoveryCommand {
    let result: Result<SessionSnapshot, DesktopFailure>
    private(set) var arguments: [String]?
    private var released = false

    init(result: Result<SessionSnapshot, DesktopFailure>) { self.result = result }

    func run(_ arguments: [String]) async throws -> SessionSnapshot? {
        self.arguments = arguments
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !released {
            guard clock.now < deadline else { throw DesktopFailure(message: "Recovery fixture timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try result.get()
    }

    func release() { released = true }
}

@MainActor
private func exerciseRecovery(root: URL, failed: SessionSnapshot, saved: SessionSnapshot, audio: URL,
                              succeeds: Bool) async throws {
    let defaults = try #require(UserDefaults(suiteName: root.lastPathComponent))
    defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
    defaults.set(root.path, forKey: "outputDirectory")

    let captions = LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions")))
    let files = LibraryFiles(directory: root.appendingPathComponent("library"))
    let command = RecoveryCommand(result: succeeds ? .success(saved) : .failure(DesktopFailure(message: "Cannot write recovered audio")))
    let model = AppModel(liveCaptions: captions, files: files, defaults: defaults, runRecordingCommand: command.run)
    model.snapshot = failed
    model.activeTitle = "保留录音标题"
    model.query = "unrelated search"
    model.filter = "starred"
    var libraryOpened = false
    model.onOpenLibrary = { [weak model] in
        libraryOpened = true
        #expect(model?.snapshot == nil)
        #expect(model?.panelVisible == false)
        #expect(model?.selectedID == audio.path)
        #expect(model?.savedMessage == "录音已恢复到资料库")
        #expect(captions.sessionID == saved.sessionID)
    }

    let saving = Task { await model.recover() }
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while await command.arguments == nil, clock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await command.arguments == ["recover", failed.recoveryPath, "--out", root.path, "--json"])
    #expect(model.operation == "正在保存已录音频")
    #expect(model.panelExpanded && model.panelVisible)
    #expect(model.snapshot?.state == .failed)
    #expect(!libraryOpened)
    model.keepFailedMaterials()
    #expect(model.snapshot?.sessionID == failed.sessionID)

    await command.release()
    await saving.value
    #expect(model.operation == nil)
    #expect(libraryOpened == succeeds, Comment(rawValue: model.errorMessage ?? "No error reported"))
    if succeeds {
        #expect(model.visibleRecords.map(\.title) == ["保留录音标题"])
        #expect(await model.flush())
        #expect(try await files.load().map(\.id) == [audio.path])
    } else {
        #expect(model.snapshot?.sessionID == failed.sessionID)
        #expect(model.snapshot?.state == .failed)
        #expect(model.snapshot?.recoveryPath == failed.recoveryPath)
        #expect(model.panelExpanded && model.panelVisible && model.canRecover)
        #expect(model.errorMessage == "Cannot write recovered audio")
        #expect(model.savedMessage == nil)
        #expect(model.records.isEmpty)
    }
}
