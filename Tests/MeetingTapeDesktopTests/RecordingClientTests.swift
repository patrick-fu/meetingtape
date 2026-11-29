import Foundation
@testable import MeetingTapeTranscription
import XCTest
@testable import MeetingTapeDesktop

final class RecordingClientTests: XCTestCase {
    func testExitedCommandsReleaseClientForTheNextCommand() async {
        let completed = expectation(description: "退出的命令返回结果并允许下一次调用")
        let client = RecordingClient(executable: URL(fileURLWithPath: "/bin/echo"))
        let task = Task {
            do {
                for _ in 0..<10 {
                    let result = try await client.run([#"{"schemaVersion":1,"state":"idle"}"#])
                    XCTAssertNil(result)
                }
            } catch { XCTFail(error.localizedDescription) }
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 5)
        task.cancel()
    }

    func testEmptyFailureAndSignalExitReturnAnExplanation() async {
        let completed = expectation(description: "失败或信号退出都返回可读错误")
        let client = RecordingClient(executable: URL(fileURLWithPath: "/bin/sh"))
        let task = Task {
            for command in ["exit 7", "kill -TERM $$"] {
                do {
                    _ = try await client.run(["-c", command])
                    XCTFail("失败的命令不能返回成功")
                } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
            }
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 5)
        task.cancel()
    }

    func testBothPipesDrainAndLaunchFailureReturns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-client-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let invalid = root.appendingPathComponent("invalid-executable")
        try Data("not an executable\n".utf8).write(to: invalid)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: invalid.path)
        let completed = expectation(description: "大输出和启动失败不会阻塞")
        let task = Task {
            do {
                let client = RecordingClient(executable: URL(fileURLWithPath: "/usr/bin/awk"))
                let result = try await client.run([#"BEGIN { for (i = 0; i < 131072; i++) printf "diagnostic line\n" > "/dev/stderr"; print "{\"schemaVersion\":1,\"state\":\"idle\"}" }"#])
                XCTAssertNil(result)
                do {
                    _ = try await RecordingClient(executable: invalid).run([])
                    XCTFail("无效可执行文件不能启动成功")
                } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
            } catch { XCTFail(error.localizedDescription) }
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 5)
        task.cancel()
    }

    func testTranscriptSectionStatusTextDistinguishesQueuedFromRecordingWait() {
        XCTAssertEqual(TranscriptSection.statusText(for: "waitingForRecording"), "录音优先，转写等待中")
        XCTAssertEqual(TranscriptSection.statusText(for: "queued"), "排队等待转写中")
        XCTAssertEqual(TranscriptSection.statusText(for: "running"), "正在转写")
    }

    func testTranscriptSectionActiveRunScopesAlertsToSelectedModel() {
        var qwen = TranscriptRun(model: .qwen, revision: "r1", sources: [.system, .microphone])
        qwen.sources[0].state = .succeeded; qwen.sources[1].state = .succeeded
        var moss = TranscriptRun(model: .moss, revision: "r2", sources: [.system, .microphone])
        moss.sources[0].state = .partial; moss.sources[0].error = "1 个音频块跳过"
        moss.sources[1].state = .succeeded
        let task = TranscriptionTask(schemaVersion: 2, id: UUID().uuidString.lowercased(), inputPath: "/fixture.m4a", inputSHA256: "hash", duration: 60, createdAt: "2026-11-29T00:00:00Z", primaryModel: .qwen, runs: [qwen, moss], recognitionMode: .separate, nativeSourceMapping: true)

        XCTAssertEqual(TranscriptSection.activeRun(in: task, reading: nil)?.model, .qwen)
        XCTAssertEqual(TranscriptSection.activeRun(in: task, reading: .qwen)?.sources.filter { $0.state == .failed || $0.state == .partial }.count, 0)
        XCTAssertEqual(TranscriptSection.activeRun(in: task, reading: .moss)?.model, .moss)
        XCTAssertEqual(TranscriptSection.activeRun(in: task, reading: .moss)?.sources.filter { $0.state == .failed || $0.state == .partial }.count, 1)
        // Switching to a task that does not contain the previously selected model falls back to primary.
        XCTAssertEqual(TranscriptSection.activeRun(in: task, reading: .doubao)?.model, .qwen)
    }
}
