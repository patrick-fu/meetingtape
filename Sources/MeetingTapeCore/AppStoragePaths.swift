import Foundation

public enum AppStoragePaths {
    public static func isRunningUnderTestRunner(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        processName: String = ProcessInfo.processInfo.processName
    ) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil {
            return true
        }
        if processName == "xctest" || processName == "swiftpm-testing-helper" || processName.hasSuffix("PackageTests") {
            return true
        }
        if NSClassFromString("XCTestCase") != nil {
            return true
        }
        return Bundle.allBundles.contains { $0.bundleURL.pathExtension == "xctest" }
    }

    public static func defaultLibraryDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["MEETINGTAPE_LIBRARY_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        if isRunningUnderTestRunner(environment: environment) {
            return isolatedTestRoot()
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MeetingTape", isDirectory: true)
    }

    public static func defaultTranscriptionDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["MEETINGTAPE_TRANSCRIPTION_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        if isRunningUnderTestRunner(environment: environment) {
            return isolatedTestRoot().appendingPathComponent("transcription", isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MeetingTape/transcription", isDirectory: true)
    }

    public static func subprocessEnvironment(
        transcriptionRoot: URL?,
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String]? {
        guard let transcriptionRoot else { return nil }
        var env = base
        env["MEETINGTAPE_TRANSCRIPTION_DIR"] = transcriptionRoot.path
        if isRunningUnderTestRunner(environment: base), env["MEETINGTAPE_LIBRARY_DIR"] == nil {
            env["MEETINGTAPE_LIBRARY_DIR"] = defaultLibraryDirectory(environment: base).path
        }
        return env
    }

    private static func isolatedTestRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("meetingtape-test-isolated-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }
}
