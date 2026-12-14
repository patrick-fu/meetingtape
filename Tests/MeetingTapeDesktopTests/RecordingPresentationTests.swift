import Foundation
import Testing
import MeetingTapeCore
@testable import MeetingTapeDesktop
@testable import MeetingTapeTranscription

@Test
func recordingPresentationKeepsCaptureHealthSeparateFromInterruptionHistory() {
    var snapshot = SessionSnapshot(recoveryPath: "/synthetic/capture")
    snapshot.state = .starting
    #expect(CaptureStatus(snapshot: snapshot, preparing: false).sourceInterruption == nil)

    snapshot.state = .interrupted
    snapshot.microphoneAvailable = true
    let partial = CaptureStatus(snapshot: snapshot, preparing: false)
    #expect(partial.system == .interrupted)
    #expect(partial.microphone == .available)
    #expect(partial.sourceInterruption?.title == "系统音频中断")

    snapshot.microphoneAvailable = false
    #expect(CaptureStatus(snapshot: snapshot, preparing: false).bothUnavailable)

    snapshot.systemAvailable = true
    #expect(CaptureStatus(snapshot: snapshot, preparing: false).sourceInterruption?.title == "麦克风中断")

    snapshot.state = .recording
    snapshot.microphoneAvailable = true
    snapshot.interruptions = [RecordingInterval(startSeconds: 3, endSeconds: 5, source: .system, reason: "fixture")]
    #expect(CaptureStatus(snapshot: snapshot, preparing: false).sourceInterruption == nil)
}

@Test
func retiredCaptionFailureCannotReplaceAnotherSourcesCurrentHealth() {
    var archive = LiveCaptionArchive(sessionID: "synthetic")
    archive.connections = [
        CaptionConnection(id: "old-mic", source: .microphone, start: 0, end: 1, complete: false, state: "failed"),
        CaptionConnection(id: "failed-mic", source: .microphone, start: 2, end: 3, complete: false, state: "failed"),
        CaptionConnection(id: "system", source: .system, start: 0, end: 5, complete: false, state: "running", lagSeconds: 2.5)
    ]
    archive.message = "部分音源字幕连接失败，录音继续。"
    var health = LiveCaptionHealth()
    let sources: [TranscriptSource] = [.system, .microphone]
    health.update(archive, sources: sources, translationOptions: SubtitleOptions(), runID: nil)
    #expect(health.failedSources == [.microphone])

    health.retireConnections(["failed-mic"])
    health.update(archive, sources: sources, translationOptions: SubtitleOptions(), runID: nil)
    #expect(health.failedSources.isEmpty)
    #expect(health.connections[.microphone] == nil)
    #expect(health.recognitionLag == 2.5)

    archive.connections.append(CaptionConnection(id: "new-mic", source: .microphone, start: 5, end: 6, complete: false, state: "failed"))
    health.update(archive, sources: sources, translationOptions: SubtitleOptions(), runID: nil)
    #expect(health.failedSources == [.microphone])
}

@Test
func translationWarningFollowsTheCurrentConfigurationAndNewestOutcome() {
    let time = Date(timeIntervalSince1970: 100)
    var options = SubtitleOptions()
    options.translation = true
    options.targetLanguage = "en"
    var old = CaptionTranslationJob(runID: "live", segmentID: "old", revision: 0, source: .merged,
                                    input: "旧句", final: true, targetLanguage: "en", provider: .local)
    old.queuedAt = time
    old.state = .failed
    old.message = "暂时不可用"
    var newest = CaptionTranslationJob(runID: "live", segmentID: "new", revision: 0, source: .merged,
                                       input: "新句", final: true, targetLanguage: "en", provider: .local)
    newest.queuedAt = time.addingTimeInterval(2)
    var archive = LiveCaptionArchive(sessionID: "synthetic")
    archive.translationJobs = [newest, old]
    var health = LiveCaptionHealth()
    health.update(archive, sources: [.merged], translationOptions: options, runID: "live")
    #expect(health.translation.waitingSince == newest.queuedAt)
    #expect(health.translation.failure == "暂时不可用")

    newest.state = .succeeded
    archive.translationJobs = [newest, old]
    health.update(archive, sources: [.merged], translationOptions: options, runID: "live")
    #expect(health.translation.waitingSince == nil)
    #expect(health.translation.failure == nil)

    options.targetLanguage = "ja"
    health.update(archive, sources: [.merged], translationOptions: options, runID: "live")
    #expect(health.translation.failure == nil)
}

@Test
func recoveryActionsAreWithdrawnOnceTheRecordingIsRecovered() {
    let alert = InterruptedSessionAlert(sessionID: "synthetic", title: "测试录音", reason: "fixture",
                                        hasCommittedAudio: true, recoveryPath: "/synthetic/capture")
    var pending = PendingRecovery(sessionID: alert.sessionID, recoveryPath: alert.recoveryPath,
                                  startedAt: "", committedSeconds: 3, title: alert.title, status: .failed("fixture"))
    let failed = RecordingPresentation.Recovery(alert: alert, pending: pending, recovered: false)
    #expect(failed.actions == [.retry(pending.id), .reveal(pending.recoveryPath)])

    let recovered = RecordingPresentation.Recovery(alert: alert, pending: pending, recovered: true)
    #expect(recovered.actions.isEmpty)
    #expect(recovered.recovered)

    pending.status = .waitingForRecordingToFinish
    let waiting = RecordingPresentation.Recovery(alert: alert, pending: pending, recovered: false)
    #expect(waiting.actions.isEmpty)
    #expect(!waiting.inProgress)
}
