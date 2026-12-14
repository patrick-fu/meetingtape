import Foundation
import MeetingTapeTranscription
import Observation

@Observable @MainActor
final class DetailSessionEntry {
    var lastTranscriptTaskID: String?
    var expandedSegmentIDs: Set<Int> = []
    var readingModel: TranscriptModel?
    var selectedTranscribeModels: [TranscriptModel]?
    var minutesSelectedVersionID: String = ""
    var minutesEditing = false
    var minutesDraft: String = ""
    var minutesEditRequest: UUID
    var minutesHandledEditRequest: UUID
    @ObservationIgnored var minutesPresentation: UUID?
    var liveArchiveVersionID: String = "live"

    init() {
        let request = UUID()
        minutesEditRequest = request
        minutesHandledEditRequest = request
    }
}

@Observable @MainActor
final class DetailSessionStore {
    @ObservationIgnored private var entries: [String: DetailSessionEntry] = [:]
    @ObservationIgnored private var order: [String] = []
    @ObservationIgnored private let maxEntries = 24
    @ObservationIgnored let minutesDrafts: MinutesDraftStore

    init(draftDirectory: URL? = nil) {
        minutesDrafts = MinutesDraftStore(directory: draftDirectory)
    }

    var draftError: String? { minutesDrafts.error }

    func flushDrafts() async -> Bool { await minutesDrafts.flush() }

    func entry(for id: String) -> DetailSessionEntry {
        if let existing = entries[id] {
            touch(id)
            return existing
        }
        let created = DetailSessionEntry()
        entries[id] = created
        touch(id)
        while order.count > maxEntries {
            let evicted = order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        return created
    }

    func remove(for id: String) {
        entries.removeValue(forKey: id)
        order.removeAll { $0 == id }
    }

    private func touch(_ id: String) {
        order.removeAll { $0 == id }
        order.append(id)
    }
}
