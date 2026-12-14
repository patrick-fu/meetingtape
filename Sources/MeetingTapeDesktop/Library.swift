import Observation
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
    var removedAt: Date?
    var legacyTaskIDs: Set<String>?
    private var cachedDate: Date

    private enum CodingKeys: String, CodingKey {
        case snapshot, title, starred, removedAt, legacyTaskIDs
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
        legacyTaskIDs = try container.decodeIfPresent(Set<String>.self, forKey: .legacyTaskIDs)
        removedAt = try container.decodeIfPresent(Date.self, forKey: .removedAt)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(snapshot, forKey: .snapshot)
        try container.encode(title, forKey: .title)
        try container.encode(starred, forKey: .starred)
        try container.encodeIfPresent(legacyTaskIDs, forKey: .legacyTaskIDs)
        try container.encodeIfPresent(removedAt, forKey: .removedAt)
    }

    var id: String { snapshot.outputPath ?? snapshot.sessionID }
    var reviewID: String { snapshot.sessionID.lowercased() + "\n" + snapshot.startedAt }
    var url: URL { URL(fileURLWithPath: id) }
    var date: Date { cachedDate }
    var exists: Bool { FileManager.default.fileExists(atPath: id) }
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
    private var storedRecords: [RecordingItem] = []
    var records: [RecordingItem] {
        get { storedRecords }
        set { replaceRecords(newValue) }
    }
    private var selection: LibrarySelection?
    var selectedID: String? {
        get { selection?.id }
        set { select(newValue) }
    }
    var selectionToken: UUID? { selection?.token }
    @ObservationIgnored var onSelectionChange: ((RecordingItem?, UUID?) -> Void)?

    private var contentIDs: Set<String> = []
    var matchingContentIDs: Set<String> {
        get { contentIDs }
        set {
            guard newValue != contentIDs else { return }
            contentIDs = newValue
            if !query.isEmpty { rebuildVisibleRecords() }
        }
    }
    var pendingItemIDs: Set<String> = [] {
        didSet { if filter == "tasks", pendingItemIDs != oldValue { rebuildVisibleRecords() } }
    }
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            contentIDs.removeAll()
            rebuildVisibleRecords()
        }
    }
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

    var selected: RecordingItem? {
        let visible = visibleRecords
        guard let selection else { return nil }
        return visible.first { selection.matches($0) }
    }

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

    func select(_ id: String?) {
        let visible = visibleRecords
        if let item = visible.first(where: { $0.id == id }) {
            setSelection(item)
        } else if selection == nil {
            setSelection(visible.first)
        }
    }

    func stepSelection(_ delta: Int) {
        let visible = visibleRecords
        guard !visible.isEmpty, delta != 0 else { return }
        guard let index = visible.firstIndex(where: { $0.id == selectedID }) else {
            setSelection(visible.first)
            return
        }
        let offset = max(-index, min(delta, visible.count - 1 - index))
        setSelection(visible[index + offset])
    }

    func appendMissing(_ newItems: [RecordingItem], autoSelectIfEmpty: Bool = true) {
        guard !newItems.isEmpty else {
            if autoSelectIfEmpty, selection == nil { setSelection(visibleRecords.first) }
            return
        }
        storedRecords.append(contentsOf: newItems)
        rebuildVisibleRecords(autoSelectIfEmpty: autoSelectIfEmpty)
    }

    func relink(_ original: RecordingItem, to replacement: RecordingItem) {
        guard let index = storedRecords.firstIndex(of: original) else { return }
        let selected = selection?.matches(original) == true
        storedRecords[index] = replacement
        if contentIDs.remove(original.id) != nil { contentIDs.insert(replacement.id) }
        var pending = pendingItemIDs
        if pending.remove(original.id) != nil { pending.insert(replacement.id) }
        if selected { setSelection(replacement) }
        pendingItemIDs = pending
        rebuildVisibleRecords()
    }

    func replaceRecords(_ items: [RecordingItem], autoSelectIfEmpty: Bool = true) {
        storedRecords = items
        rebuildVisibleRecords(autoSelectIfEmpty: autoSelectIfEmpty)
    }

    func rebuildVisibleRecords(now: Date = Date(), autoSelectIfEmpty: Bool = true) {
        if filter == "today" {
            let calendar = Calendar.current
            let startOfDay = calendar.startOfDay(for: now)
            let nextDay = calendar.date(byAdding: .day, value: 1, to: startOfDay).map { calendar.startOfDay(for: $0) }
                ?? startOfDay.addingTimeInterval(86_400)
            validFrom = startOfDay
            validUntil = nextDay
            validTimeZone = calendar.timeZone
        } else {
            validFrom = .distantPast
            validUntil = .distantFuture
            validTimeZone = nil
        }
        cachedVisibleRecords = records.filter { record in
            guard record.removedAt == nil else { return false }
            guard query.isEmpty || contentIDs.contains(record.id) || record.title.localizedCaseInsensitiveContains(query) else {
                return false
            }
            switch filter {
            case "today": return record.date >= validFrom && record.date < validUntil
            case "starred": return record.starred
            case "tasks": return pendingItemIDs.contains(record.id)
            default: return true
            }
        }.sorted { $0.date > $1.date }

        if let selection, cachedVisibleRecords.contains(where: { selection.matches($0) }) { return }
        setSelection(selection != nil || autoSelectIfEmpty ? cachedVisibleRecords.first : nil)
    }

    private func setSelection(_ item: RecordingItem?) {
        if let item, selection?.matches(item) == true { return }
        if item == nil && selection == nil { return }
        selection = item.map(LibrarySelection.init)
        onSelectionChange?(item, selection?.token)
    }
}
