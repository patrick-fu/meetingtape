import Observation
import AVFoundation
import Foundation
import MeetingTapeCore

enum ISO8601Timestamp {
    private static let lock = NSLock()
    private nonisolated(unsafe) static let formatter = ISO8601DateFormatter()

    static func date(from value: String) -> Date? {
        if let parsed = try? Date(value, strategy: .iso8601) {
            return parsed
        }
        lock.lock()
        defer { lock.unlock() }
        return formatter.date(from: value)
    }

    static func string(from date: Date) -> String {
        date.formatted(.iso8601)
    }
}

struct RecordingItem: Codable, Identifiable, Equatable, Sendable {
    var snapshot: SessionSnapshot {
        didSet {
            if snapshot.startedAt != oldValue.startedAt {
                cachedDate = ISO8601Timestamp.date(from: snapshot.startedAt) ?? .distantPast
            }
        }
    }
    var title: String
    var starred = false
    private var cachedDate: Date

    private enum CodingKeys: String, CodingKey {
        case snapshot, title, starred
    }

    init(snapshot: SessionSnapshot, title: String, starred: Bool = false) {
        self.snapshot = snapshot
        self.title = title
        self.starred = starred
        self.cachedDate = ISO8601Timestamp.date(from: snapshot.startedAt) ?? .distantPast
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let snapshot = try container.decode(SessionSnapshot.self, forKey: .snapshot)
        let title = try container.decode(String.self, forKey: .title)
        let starred = try container.decodeIfPresent(Bool.self, forKey: .starred) ?? false
        self.init(snapshot: snapshot, title: title, starred: starred)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(snapshot, forKey: .snapshot)
        try container.encode(title, forKey: .title)
        try container.encode(starred, forKey: .starred)
    }

    var id: String { snapshot.outputPath ?? snapshot.sessionID }
    var url: URL { URL(fileURLWithPath: id) }
    var date: Date { cachedDate }
    var exists: Bool { FileManager.default.fileExists(atPath: id) }
}

struct Waveform: Sendable {
    var system: [Double] = []
    var microphone: [Double] = []

    static func read(_ url: URL) throws -> Waveform {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.length > 0, file.processingFormat.channelCount >= 2,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 2048) else {
            throw DesktopFailure(message: "无法读取双声道录音。")
        }
        var result = Waveform()
        for index in 0..<160 {
            try Task.checkCancellation()
            file.framePosition = AVAudioFramePosition(Double(file.length - 1) * Double(index) / 160)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(2048, file.length - file.framePosition)))
            guard let channels = buffer.floatChannelData else { continue }
            var levels = [0.0, 0.0]
            for channel in 0..<2 {
                var peak: Float = 0
                for frame in 0..<Int(buffer.frameLength) { peak = max(peak, abs(channels[channel][frame])) }
                levels[channel] = Double(peak)
            }
            result.system.append(levels[0]); result.microphone.append(levels[1])
        }
        return result
    }
}

actor LibraryFiles {
    let directory: URL

    init(directory: URL? = nil) {
        self.directory = directory ?? AppStoragePaths.defaultLibraryDirectory()
    }

    func load() throws -> [RecordingItem] {
        let file = directory.appendingPathComponent("library.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([RecordingItem].self, from: Data(contentsOf: file))
    }

    func save(_ items: [RecordingItem]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(items).write(to: directory.appendingPathComponent("library.json"), options: .atomic)
    }

    func discover(in directories: [String]) throws -> [SessionSnapshot] {
        var found: [SessionSnapshot] = []
        for directory in Set(directories) {
            let root = URL(fileURLWithPath: directory)
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            let children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles)
            for file in children where file.pathExtension == "json" && file.lastPathComponent.hasPrefix("meetingtape-") {
                guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 8 * 1_048_576,
                      let data = try? Data(contentsOf: file),
                      let snapshot = try? JSONDecoder().decode(SessionSnapshot.self, from: data), snapshot.schemaVersion == 1,
                      snapshot.state == .completed, let path = snapshot.outputPath,
                      URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL == file.deletingPathExtension().appendingPathExtension("m4a").resolvingSymlinksInPath().standardizedFileURL,
                      FileManager.default.fileExists(atPath: path) else { continue }
                found.append(snapshot)
            }
        }
        return found
    }
}

func recordingTime(_ seconds: Double) -> String {
    let value = max(0, Int(seconds.isFinite ? seconds : 0))
    return value >= 3600 ? String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
        : String(format: "%02d:%02d", value / 60, value % 60)
}

func meterHeight(_ level: Double) -> Double {
    guard level > 0, level.isFinite else { return 0.04 }
    return max(0.04, min(1, (20 * log10(level) + 58) / 58))
}


@Observable @MainActor
final class LibraryStore {
    var records: [RecordingItem] = [] { didSet { rebuildVisibleRecords() } }
    var selectedID: String?
    var query = "" { didSet { if query != oldValue { rebuildVisibleRecords() } } }
    var filter = "all" { didSet { if filter != oldValue { rebuildVisibleRecords() } } }
    var readOnly = false
    private(set) var cachedVisibleRecords: [RecordingItem] = []

    @ObservationIgnored private var validFrom: Date = .distantPast
    @ObservationIgnored private var validUntil: Date = .distantFuture
    @ObservationIgnored private var validTimeZone: TimeZone?
    @ObservationIgnored private nonisolated(unsafe) var dayObserver: NSObjectProtocol?

    init() {
        dayObserver = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.filter == "today" else { return }
                self.rebuildVisibleRecords()
            }
        }
    }

    deinit {
        if let dayObserver {
            NotificationCenter.default.removeObserver(dayObserver)
        }
    }

    var selected: RecordingItem? { records.first { $0.id == selectedID } }

    var visibleRecords: [RecordingItem] {
        if filter == "today" {
            let now = Date()
            let currentTimeZone = Calendar.current.timeZone
            if validTimeZone != currentTimeZone || now < validFrom || now >= validUntil {
                rebuildVisibleRecords(now: now)
            }
        }
        return cachedVisibleRecords
    }

    func appendMissing(_ newItems: [RecordingItem]) {
        guard !newItems.isEmpty else { return }
        records.append(contentsOf: newItems)
    }

    func rebuildVisibleRecords(now: Date = Date()) {
        if filter == "today" {
            let calendar = Calendar.current
            let startOfDay = calendar.startOfDay(for: now)
            let nextDay = calendar.date(byAdding: .day, value: 1, to: startOfDay).map { calendar.startOfDay(for: $0) }
                ?? startOfDay.addingTimeInterval(86_400)
            validFrom = startOfDay
            validUntil = nextDay
            validTimeZone = calendar.timeZone
            cachedVisibleRecords = records.filter { record in
                record.date >= startOfDay && record.date < nextDay
                    && (query.isEmpty || record.title.localizedCaseInsensitiveContains(query))
            }.sorted { $0.date > $1.date }
        } else {
            validFrom = .distantPast
            validUntil = .distantFuture
            validTimeZone = nil
            cachedVisibleRecords = records.filter { record in
                (filter != "starred" || record.starred)
                    && (query.isEmpty || record.title.localizedCaseInsensitiveContains(query))
            }.sorted { $0.date > $1.date }
        }
    }
}
