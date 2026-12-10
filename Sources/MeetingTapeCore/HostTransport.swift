import CryptoKit
import Darwin
import Foundation

public struct HostFailure: Error, LocalizedError, CustomStringConvertible, Sendable {
    public let description: String
    public var errorDescription: String? { description }
    public init(_ description: String) { self.description = description }
}

public struct HostResponse: Codable, Sendable {
    public var snapshot: SessionSnapshot?
    public var error: String?

    public init(snapshot: SessionSnapshot? = nil, error: String? = nil) {
        self.snapshot = snapshot
        self.error = error
    }
}

public enum HostRequest: Codable, Equatable, Sendable {
    case status
    case stop
    case stopSession(String)

    public var isStop: Bool { self != .status }

    private enum CodingKeys: String, CodingKey { case command, sessionID }

    public init(from decoder: any Decoder) throws {
        if let command = try? decoder.singleValueContainer().decode(String.self) {
            switch command {
            case "status": self = .status
            case "stop": self = .stop
            default: throw HostFailure("unknown host request")
            }
        } else {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard try container.decode(String.self, forKey: .command) == "stop" else { throw HostFailure("unknown host request") }
            self = .stopSession(try container.decode(String.self, forKey: .sessionID))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        if case .stopSession(let id) = self {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("stop", forKey: .command)
            try container.encode(id, forKey: .sessionID)
        } else {
            var container = encoder.singleValueContainer()
            try container.encode(self == .status ? "status" : "stop")
        }
    }
}

public struct HostPaths: Sendable {
    public let directory: URL
    public let transportDirectory: URL
    public let socketPath: String

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        let root = environment["MEETINGTAPE_STATE_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("MeetingTape", isDirectory: true)
        directory = root.standardizedFileURL.resolvingSymlinksInPath()
        try Self.privateDirectory(directory)
        let digest = SHA256.hash(data: Data(directory.path.utf8)).map { String(format: "%02x", $0) }.joined().prefix(24)
        let transport = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("meetingtape-\(getuid())-\(digest)", isDirectory: true)
        try Self.privateDirectory(transport)
        transportDirectory = transport
        socketPath = transport.appendingPathComponent("host.sock").path
    }

    private static func privateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw HostFailure("state directory must be owned by the current user and have mode 700: \(url.path)")
        }
    }
}

public final class SessionLock: @unchecked Sendable {
    private let descriptor: Int32

    public init(directory: URL, name: String, wait: Bool = false) throws {
        descriptor = open(directory.appendingPathComponent(name).path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw HostFailure("cannot open the session lock") }
        let mode = LOCK_EX | (wait ? 0 : LOCK_NB)
        var result = flock(descriptor, mode)
        while result != 0 && errno == EINTR { result = flock(descriptor, mode) }
        guard result == 0 else {
            throw HostFailure("another recording session is starting or active")
        }
    }

    deinit { close(descriptor) }
}

public enum SessionCache {
    public static func store(_ snapshot: SessionSnapshot, paths: HostPaths, replacing sessionID: String? = nil) throws {
        let lock = try SessionLock(directory: paths.directory, name: "snapshot.lock", wait: true)
        defer { withExtendedLifetime(lock) {} }
        let file = paths.directory.appendingPathComponent("last-session.json")
        let previous = (try? Data(contentsOf: file)).flatMap {
            try? JSONDecoder().decode(SessionSnapshot.self, from: $0)
        }
        if let sessionID {
            guard previous?.sessionID == sessionID else { return }
        }
        if previous?.sessionID == snapshot.sessionID, previous?.state == .completed, snapshot.state != .completed {
            return
        }
        try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    public static func clear(sessionID: String, paths: HostPaths) throws {
        let lock = try SessionLock(directory: paths.directory, name: "snapshot.lock", wait: true)
        defer { withExtendedLifetime(lock) {} }
        let file = paths.directory.appendingPathComponent("last-session.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return
        }
        guard let previous = try? JSONDecoder().decode(SessionSnapshot.self, from: data),
              previous.sessionID == sessionID,
              previous.state != .completed else { return }
        do {
            try FileManager.default.removeItem(at: file)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
            return
        }
    }
}

public enum HostTransport {
    public static func address(_ path: String) throws -> sockaddr_un {
        var value = sockaddr_un()
        value.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: value.sun_path) else {
            throw HostFailure("local socket path is too long")
        }
        value.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &value.sun_path) { target in target.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        return value
    }

    public static func socket() throws -> Int32 {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw HostFailure("cannot create the local session socket") }
        var enabled: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
        var timeout = timeval(tv_sec: 600, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        return descriptor
    }

    public static func request(_ request: HostRequest, paths: HostPaths) throws -> HostResponse? {
        let descriptor = try socket()
        defer { close(descriptor) }
        var responseTimeout = timeval(tv_sec: request.isStop ? 0 : 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &responseTimeout, socklen_t(MemoryLayout.size(ofValue: responseTimeout)))
        var target = try address(paths.socketPath)
        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            if errno == ENOENT || errno == ECONNREFUSED { return nil }
            throw HostFailure("cannot connect to the recording host: \(String(cString: strerror(errno)))")
        }
        try write(request, to: descriptor)
        return try read(HostResponse.self, from: descriptor)
    }

    public static func write<T: Encodable>(_ value: T, to descriptor: Int32) throws {
        var data = try JSONEncoder().encode(value)
        data.append(0x0A)
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw HostFailure("local session socket write failed") }
                offset += count
            }
        }
    }

    public static func read<T: Decodable>(_ type: T.Type, from descriptor: Int32) throws -> T {
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while data.count < 8 * 1_048_576 {
            let count = Darwin.read(descriptor, &bytes, bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw HostFailure("recording host disconnected or timed out before replying") }
            if let newline = bytes.prefix(count).firstIndex(of: 0x0A) {
                data.append(contentsOf: bytes[..<newline])
                return try JSONDecoder().decode(type, from: data)
            }
            data.append(contentsOf: bytes.prefix(count))
        }
        throw HostFailure("recording host response exceeds the size limit")
    }

    public static func querySnapshot(_ request: HostRequest, paths: HostPaths? = nil) throws -> SessionSnapshot? {
        let paths = try paths ?? HostPaths()
        guard let response = try HostTransport.request(request, paths: paths) else {
            guard request == .status,
                  let data = try? Data(contentsOf: paths.directory.appendingPathComponent("last-session.json")),
                  var previous = try? JSONDecoder().decode(SessionSnapshot.self, from: data) else { return nil }
            if previous.state == .completed { return nil }
            if previous.state != .failed {
                previous.state = .failed
                previous.failureReason = "recording host exited unexpectedly; use 'meetingtape help recover' to preserve available audio"
            }
            return previous
        }
        if let error = response.error {
            let recovery = response.snapshot.map { "; recovery materials: \($0.recoveryPath)" } ?? ""
            throw HostFailure(error + recovery)
        }
        guard let snapshot = response.snapshot else { throw HostFailure("recording host returned no session state") }
        return snapshot
    }

    public static func recover(directory: String, outputDirectory: String, paths: HostPaths? = nil) throws -> SessionSnapshot {
        let snapshot = try RecordingRecovery.recover(directory: directory, outputDirectory: outputDirectory)
        if let resolved = try? paths ?? HostPaths() {
            try? SessionCache.store(snapshot, paths: resolved, replacing: snapshot.sessionID)
        }
        return snapshot
    }

    public struct EmptyRecoveryCleanupResult: Sendable, Equatable {
        public var removedDirectory: Bool
        public var sessionID: String?
        public var cacheClearError: String?

        public init(removedDirectory: Bool, sessionID: String?, cacheClearError: String? = nil) {
            self.removedDirectory = removedDirectory
            self.sessionID = sessionID
            self.cacheClearError = cacheClearError
        }
    }

    public static func removeEmptyRecoveryDetailed(directory: String, paths: HostPaths? = nil) throws -> EmptyRecoveryCleanupResult {
        guard let sessionID = try RecordingRecovery.removeEmptyIfUnused(directory: directory) else {
            return EmptyRecoveryCleanupResult(removedDirectory: false, sessionID: nil, cacheClearError: nil)
        }
        var cacheError: String?
        do {
            let resolved = try paths ?? HostPaths()
            try SessionCache.clear(sessionID: sessionID, paths: resolved)
        } catch {
            cacheError = error.localizedDescription
        }
        return EmptyRecoveryCleanupResult(removedDirectory: true, sessionID: sessionID, cacheClearError: cacheError)
    }

    @discardableResult
    public static func removeEmptyRecovery(directory: String, paths: HostPaths? = nil) throws -> Bool {
        let result = try removeEmptyRecoveryDetailed(directory: directory, paths: paths)
        if let cacheError = result.cacheClearError {
            throw HostFailure("failed to clear session cache: \(cacheError)")
        }
        return result.removedDirectory
    }

    public static func clearFailedCache(sessionID: String, paths: HostPaths? = nil) throws {
        let resolved = try paths ?? HostPaths()
        try SessionCache.clear(sessionID: sessionID, paths: resolved)
    }

    public static func launchHost(executable: URL, configuration: RecordingConfiguration, paths: HostPaths) throws -> SessionSnapshot {
        let startup = try SessionLock(directory: paths.directory, name: "startup.lock")
        defer { withExtendedLifetime(startup) {} }
        do {
            let available = try SessionLock(directory: paths.directory, name: "session.lock")
            withExtendedLifetime(available) {}
        }
        let ready = paths.directory.appendingPathComponent("ready-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: ready) }
        let child = Process()
        child.executableURL = executable.resolvingSymlinksInPath()
        child.arguments = ["__host", "--out", configuration.outputDirectory, "--ready-file", ready.path]
            + (configuration.keepRawMicrophone ? ["--keep-raw"] : [])
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        var confirmed = false
        defer {
            if !confirmed && child.isRunning {
                child.terminate()
                let shutdownDeadline = ProcessInfo.processInfo.systemUptime + 1
                while child.isRunning && ProcessInfo.processInfo.systemUptime < shutdownDeadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
                child.waitUntilExit()
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let data = try? Data(contentsOf: ready) {
                let response = try JSONDecoder().decode(HostResponse.self, from: data)
                if let error = response.error { throw HostFailure(error) }
                guard let snapshot = response.snapshot, snapshot.state == .recording,
                      snapshot.systemAvailable, snapshot.microphoneAvailable, child.isRunning else {
                    throw HostFailure("recording host failed its readiness check")
                }
                confirmed = true
                return snapshot
            }
            guard child.isRunning else { throw HostFailure("recording host exited before audio capture became ready") }
            Thread.sleep(forTimeInterval: 0.025)
        }
        throw HostFailure("audio capture did not become ready within 30 seconds; the host was stopped")
    }
}
