import Foundation

public enum CaptionObservationClock {
    public static let producerID = UUID().uuidString.lowercased()
}

public struct CaptionRecognitionObservation: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var producerID: String
    public var connectionID: String
    public var segmentID: String
    public var revision: Int
    public var source: TranscriptSource
    public var provider: LiveRecognitionProvider
    public var first: Bool
    public var final: Bool
    public var start: Double
    public var end: Double
    public var audioReadUptime: Double?
    public var receivedUptime: Double
    public var receivedAt: Date
    public var displayedUptime: Double?
    public var displayedAt: Date?

    public var receptionSeconds: Double? { audioReadUptime.flatMap { receivedUptime >= $0 ? receivedUptime - $0 : nil } }
    public var displaySeconds: Double? { displayedUptime.flatMap { shown in audioReadUptime.flatMap { shown >= $0 ? shown - $0 : nil } } }
    public var presentationSeconds: Double? { displayedUptime.flatMap { $0 >= receivedUptime ? $0 - receivedUptime : nil } }
}

extension LiveCaptionStore {
    public func acknowledgeDisplay(_ sessionID: String, segmentID: String, revision: Int, original: Bool, translation: Bool, at date: Date, uptime: Double) throws -> Bool {
        guard uptime.isFinite, uptime >= 0 else { return false }
        return try withSessionLock(sessionID, shared: false, createDirectory: true) {
            guard let entry = try loadEntryLocked(sessionID) else { return false }
            var sidecarRecords: [ObservationSidecarEntry] = []
            var originalIndices: [Int] = []
            var translationMatch: (jobIndex: Int, attemptIndex: Int, jobID: String, attemptID: String)?

            if original, let indices = entry.observationIndicesByKey[ObservationLookupKey(segmentID: segmentID, revision: revision)] {
                for index in indices {
                    let item = entry.archive.recognitionObservations[index]
                    if item.producerID == CaptionObservationClock.producerID,
                       item.displayedUptime == nil, uptime >= item.receivedUptime {
                        originalIndices.append(index)
                    }
                }
                if !originalIndices.isEmpty {
                    sidecarRecords.append(ObservationSidecarEntry(
                        kind: .displayAck,
                        segmentID: segmentID,
                        revision: revision,
                        producerID: CaptionObservationClock.producerID,
                        displayedUptime: uptime,
                        displayedAt: date
                    ))
                }
            }

            if translation,
               let jobIndex = entry.archive.translationJobs.lastIndex(where: { $0.versionID == nil && $0.segmentID == segmentID && $0.revision == revision && $0.state == .succeeded }),
               let attemptIndex = entry.archive.translationJobs[jobIndex].attempts.indices.last {
                let item = entry.archive.translationJobs[jobIndex].attempts[attemptIndex]
                if item.producerID == CaptionObservationClock.producerID,
                   item.displayedUptime == nil, let received = item.receivedUptime, uptime >= received {
                    let jobID = entry.archive.translationJobs[jobIndex].id
                    translationMatch = (jobIndex, attemptIndex, jobID, item.id)
                    sidecarRecords.append(ObservationSidecarEntry(
                        kind: .translationAck,
                        producerID: CaptionObservationClock.producerID,
                        jobID: jobID,
                        attemptID: item.id,
                        displayedUptime: uptime,
                        displayedAt: date
                    ))
                }
            }

            guard !sidecarRecords.isEmpty else { return false }
            try appendSidecarEntriesLocked(sidecarRecords, sessionID: sessionID, entry: entry)

            for index in originalIndices {
                entry.archive.recognitionObservations[index].displayedUptime = uptime
                entry.archive.recognitionObservations[index].displayedAt = date
            }
            if let match = translationMatch {
                entry.archive.translationJobs[match.jobIndex].attempts[match.attemptIndex].displayedUptime = uptime
                entry.archive.translationJobs[match.jobIndex].attempts[match.attemptIndex].displayedAt = date
                entry.recordPending(.translationAck(
                    jobID: match.jobID,
                    attemptID: match.attemptID,
                    producerID: CaptionObservationClock.producerID,
                    uptime: uptime,
                    date: date
                ))
                try markDirtyAndScheduleFlushLocked(sessionID)
            }
            return true
        }
    }
}
