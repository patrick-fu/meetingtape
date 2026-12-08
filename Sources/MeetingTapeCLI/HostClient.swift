import Darwin
import Foundation
import MeetingTapeCore
import MeetingTapeTranscription

struct CommandServices {
    var start: (RecordingConfiguration) throws -> SessionSnapshot
    var status: () throws -> SessionSnapshot?
    var stop: () throws -> SessionSnapshot?
    var recover: (String, String) throws -> SessionSnapshot
    var stopSession: (String) throws -> SessionSnapshot? = { try HostClient.snapshot(.stopSession($0)) }

    static var live: CommandServices {
        CommandServices(
            start: HostClient.start,
            status: { try HostClient.snapshot(.status) },
            stop: { try HostClient.snapshot(.stop) },
            recover: HostClient.recover
        )
    }
}

enum HostClient {
    static func recover(_ directory: String, _ outputDirectory: String) throws -> SessionSnapshot {
        try HostTransport.recover(directory: directory, outputDirectory: outputDirectory)
    }

    static func start(_ configuration: RecordingConfiguration) throws -> SessionSnapshot {
        let permit = try RecordingPriorityPermit()
        defer { permit.retain() }
        let paths = try HostPaths()
        guard let executable = Bundle.main.executableURL else { throw HostFailure("cannot locate the recording host executable") }
        return try HostTransport.launchHost(executable: executable, configuration: configuration, paths: paths)
    }

    static func snapshot(_ request: HostRequest) throws -> SessionSnapshot? {
        try HostTransport.querySnapshot(request)
    }
}

func snapshotOutput(_ snapshot: SessionSnapshot, json: Bool, prefix: String) throws -> String {
    guard json else { return prefix + snapshotText(snapshot) }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return String(decoding: try encoder.encode(snapshot), as: UTF8.self) + "\n"
}

func snapshotText(_ snapshot: SessionSnapshot) -> String {
    var text = "status: \(snapshot.state.rawValue)\nsession: \(snapshot.sessionID)\nelapsed: \(String(format: "%.2f", snapshot.elapsedSeconds)) seconds\n"
    if let path = snapshot.outputPath { text += "output: \(path)\n" }
    if let path = snapshot.rawOutputPath { text += "raw microphone: \(path)\n" }
    if let reason = snapshot.failureReason { text += "failure: \(reason)\n" }
    if let note = snapshot.recoveryNote { text += "recovery note: \(note)\n" }
    if snapshot.state != .completed { text += "recovery: \(snapshot.recoveryPath)\n" }
    if !snapshot.interruptions.isEmpty { text += "interruptions: \(snapshot.interruptions.count)\n" }
    if !snapshot.degradedIntervals.isEmpty { text += "degraded intervals: \(snapshot.degradedIntervals.count)\n" }
    if snapshot.state == .completed && FileManager.default.fileExists(atPath: snapshot.recoveryPath) {
        text += "warning: temporary materials remain at \(snapshot.recoveryPath)\n"
    }
    return text
}
