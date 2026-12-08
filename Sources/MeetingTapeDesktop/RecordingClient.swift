import Foundation
import MeetingTapeCore
import MeetingTapeTranscription

struct DesktopFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

actor RecordingClient {
    private let executable: URL

    init(executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/meetingtape")) {
        self.executable = executable
    }

    static func inProcessCommand(
        _ arguments: [String],
        helperExecutable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/meetingtape"),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> SessionSnapshot? {
        guard let command = arguments.first else {
            throw DesktopFailure(message: "缺少录音命令。")
        }
        switch command {
        case "status":
            return try await Task.detached(priority: .userInitiated) {
                let paths = try HostPaths(environment: environment)
                return try HostTransport.querySnapshot(.status, paths: paths)
            }.value
        case "stop":
            let rest = Array(arguments.dropFirst())
            let sessionID: String?
            if let index = rest.firstIndex(of: "--session"), index + 1 < rest.count {
                sessionID = rest[index + 1]
            } else {
                sessionID = nil
            }
            let request: HostRequest = sessionID.map { .stopSession($0) } ?? .stop
            return try await Task.detached(priority: .userInitiated) {
                let paths = try HostPaths(environment: environment)
                return try HostTransport.querySnapshot(request, paths: paths)
            }.value
        case "recover":
            let rest = Array(arguments.dropFirst()).filter { $0 != "--json" }
            guard rest.count == 3, rest[1] == "--out" else {
                throw DesktopFailure(message: "录音恢复参数无效。")
            }
            let source = rest[0], destination = rest[2]
            return try await Task.detached(priority: .userInitiated) {
                let paths = try HostPaths(environment: environment)
                return try HostTransport.recover(directory: source, outputDirectory: destination, paths: paths)
            }.value
        case "start":
            let rest = Array(arguments.dropFirst())
            guard let outIndex = rest.firstIndex(of: "--out"), outIndex + 1 < rest.count else {
                throw DesktopFailure(message: "缺少录音输出目录。")
            }
            let outputDirectory = URL(fileURLWithPath: rest[outIndex + 1]).standardizedFileURL.path
            let keepRaw = rest.contains("--keep-raw")
            guard FileManager.default.isExecutableFile(atPath: helperExecutable.path) else {
                throw DesktopFailure(message: "找不到录音组件，请重新构建 MeetingTape.app。")
            }
            let configuration = RecordingConfiguration(outputDirectory: outputDirectory, keepRawMicrophone: keepRaw)
            return try await Task.detached(priority: .userInitiated) {
                let permit = try RecordingPriorityPermit()
                defer { permit.retain() }
                let paths = try HostPaths(environment: environment)
                return try HostTransport.launchHost(executable: helperExecutable, configuration: configuration, paths: paths)
            }.value
        default:
            return try await RecordingClient(executable: helperExecutable).run(arguments)
        }
    }

    static func defaultCommand(_ arguments: [String]) async throws -> SessionSnapshot? {
        try await inProcessCommand(arguments)
    }

    func run(_ arguments: [String]) async throws -> SessionSnapshot? {
        let data = try await data(arguments)
        struct State: Decodable { let state: String; let schemaVersion: Int }
        let state = try JSONDecoder().decode(State.self, from: data)
        guard state.schemaVersion == 1 else { throw DesktopFailure(message: "录音组件版本不兼容。") }
        if state.state == "idle" { return nil }
        return try JSONDecoder().decode(SessionSnapshot.self, from: data)
    }

    func data(_ arguments: [String], input: Data? = nil) async throws -> Data {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw DesktopFailure(message: "找不到录音组件，请重新构建 MeetingTape.app。")
        }
        let process = Process()
        defer { withExtendedLifetime(process) {} }
        let pipe = Pipe()
        let errors = Pipe()
        let standardInput = input.map { _ in Pipe() }
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = (standardInput as Any?) ?? FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = errors
        async let exitStatus: Int32 = withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { child in
                continuation.resume(returning: child.terminationStatus)
            }
            defer {
                try? pipe.fileHandleForWriting.close()
                try? errors.fileHandleForWriting.close()
            }
            do { try process.run() }
            catch { continuation.resume(throwing: error); return }
            if let standardInput, let input {
                try? standardInput.fileHandleForWriting.write(contentsOf: input)
                try? standardInput.fileHandleForWriting.close()
            }
        }
        async let output = Task.detached { pipe.fileHandleForReading.readDataToEndOfFile() }.value
        async let errorOutput = Task.detached { errors.fileHandleForReading.readDataToEndOfFile() }.value
        let (data, errorData, status) = try await (output, errorOutput, exitStatus)
        guard status == 0 else {
            let message = String(decoding: errorData.isEmpty ? data : errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw DesktopFailure(message: message.isEmpty ? "录音组件异常退出（状态 \(status)）。" : message)
        }
        return data
    }
}
