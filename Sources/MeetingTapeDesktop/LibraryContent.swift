import Foundation
import MeetingTapeTranscription
import SwiftUI

enum ReviewSection: String, CaseIterable, Identifiable {
    case minutes, transcript, captions
    var id: Self { self }
    var label: String {
        switch self { case .minutes: "纪要"; case .transcript: "转写"; case .captions: "实时字幕" }
    }
    var icon: String {
        switch self { case .minutes: "doc.text"; case .transcript: "waveform"; case .captions: "captions.bubble" }
    }
}

struct LibraryIndexRequest: Equatable {
    let records: [String]
    let minutes: Int
    let archive: Int
    let tasks: UInt64
    let transcripts: [String: UInt64]

    @MainActor init(_ model: AppModel) {
        records = model.records.filter { $0.removedAt == nil }.map { $0.reviewID + "\n" + $0.id }
        minutes = model.minutes.revision
        archive = model.active ? -1 : model.liveCaptions.archiveRevision
        tasks = model.transcription.taskLookupRevision
        transcripts = model.transcription.sessionVersions
    }
}

actor LibraryContent {
    struct Document: Sendable {
        let id: String
        let session: String
        let results: [TranscriptResult]
    }

    struct Summary: Sendable {
        var notes: Set<String> = []
        var transcripts: Set<String> = []
        var bilingual: Set<String> = []
        var pending: Set<String> = []
        var unreadable = 0
    }

    struct Hit: Sendable {
        let section: ReviewSection
        let excerpt: String
    }

    private var content: [String: [(ReviewSection, String)]] = [:]
    private var generation = 0

    func rebuild(_ records: [Document], minutes: MeetingMinutesStore, live: LiveCaptionStore) async throws -> Summary {
        generation &+= 1
        let job = generation
        var next: [String: [(ReviewSection, String)]] = [:]
        var summary = Summary()
        for row in records {
            try Task.checkCancellation()
            var entries: [(ReviewSection, String)] = []
            if UUID(uuidString: row.session) != nil {
                do {
                    if let note = try await minutes.load(sessionID: row.session).last {
                        summary.notes.insert(row.id)
                        let prose = note.body
                            .replacingOccurrences(of: #"\[\d+\]\(#minutes-ref-\d+\)"#, with: "", options: .regularExpression)
                            .replacingOccurrences(of: #"(?m)^#+\s*|\*\*"#, with: "", options: .regularExpression)
                        entries.append((.minutes, prose))
                        if MinutesDocument(note.body).sections.contains(where: { $0.taskCount > $0.completed }) { summary.pending.insert(row.id) }
                    }
                } catch { summary.unreadable += 1 }
                do {
                    if let archive = try await live.load(row.session) {
                        if archive.segments.contains(where: { $0.translation?.text?.isEmpty == false }) {
                            summary.bilingual.insert(row.id)
                        }
                        entries.append((.captions, archive.segments.map { $0.text + "\n" + ($0.translation?.text ?? "") }.joined(separator: "\n")))
                    }
                } catch { summary.unreadable += 1 }
            }
            if !row.results.isEmpty { summary.transcripts.insert(row.id) }
            for result in row.results {
                entries.append((.transcript, result.segments.map(\.text).joined(separator: "\n")))
            }
            next[row.id] = entries
        }
        try Task.checkCancellation()
        guard job == generation else { throw CancellationError() }
        content = next
        return summary
    }

    func search(_ phrase: String) throws -> [String: Hit] {
        var matches: [String: Hit] = [:]
        for (id, entries) in content {
            try Task.checkCancellation()
            for (section, text) in entries {
                guard let span = text.range(of: phrase, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
                let a = text.index(span.lowerBound, offsetBy: -9, limitedBy: text.startIndex) ?? text.startIndex
                let b = text.index(span.upperBound, offsetBy: 27, limitedBy: text.endIndex) ?? text.endIndex
                matches[id] = Hit(section: section, excerpt: (a == text.startIndex ? "" : "…") + text[a..<b].replacingOccurrences(of: "\n", with: " "))
                break
            }
        }
        return matches
    }
}

@Observable @MainActor
final class ReadingHistory {
    final class Place {
        var section: ReviewSection?
        var offsets: [ReviewSection: CGFloat] = [:]
    }
    @ObservationIgnored private var places: [String: Place] = [:]

    func place(for item: RecordingItem) -> Place {
        let key = item.reviewID
        if let place = places[key] { return place }
        let place = Place()
        places[key] = place
        return place
    }
}

struct ScrollBookmark: NSViewRepresentable {
    let place: ReadingHistory.Place
    let section: ReviewSection
    let restore: Bool

    func makeNSView(context: Context) -> Marker {
        Marker(place: place, section: section, restore: restore)
    }
    func updateNSView(_ nsView: Marker, context: Context) {}

    final class Marker: NSView {
        private let place: ReadingHistory.Place
        private let section: ReviewSection
        private var target: CGFloat
        private weak var clip: NSClipView?

        init(place: ReadingHistory.Place, section: ReviewSection, restore: Bool) {
            self.place = place
            self.section = section
            target = restore ? place.offsets[section] ?? 0 : 0
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let scroll = enclosingScrollView, let doc = scroll.documentView else { return }
            clip = scroll.contentView
            let center = NotificationCenter.default
            scroll.contentView.postsBoundsChangedNotifications = true
            doc.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(changed), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            center.addObserver(self, selector: #selector(restorePosition), name: NSView.frameDidChangeNotification, object: doc)
            center.addObserver(self, selector: #selector(userScroll), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            DispatchQueue.main.async { [weak self] in self?.restorePosition() }
        }

        @objc private func userScroll() { target = 0 }
        @objc private func changed() {
            guard let clip, window != nil, target == 0 else { return }
            place.offsets[section] = max(0, clip.bounds.minY)
        }
        @objc private func restorePosition() {
            guard target > 0, let clip, window != nil, let doc = clip.documentView,
                  doc.frame.height >= target + clip.bounds.height - 1 else { return }
            let point = NSPoint(x: 0, y: target)
            target = 0
            clip.scroll(to: point)
            clip.enclosingScrollView?.reflectScrolledClipView(clip)
        }
    }
}
