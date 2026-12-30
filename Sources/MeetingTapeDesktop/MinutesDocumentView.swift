import MeetingTapeTranscription
import SwiftUI

struct MinutesDocument {
    let lines: [String]
    let sections: [Section]

    struct Section: Identifiable {
        let id: Int
        let heading: String
        let kind: Kind
        var rows: [Row] = []

        enum Kind {
            case overview, decisions, tasks, other
        }

        var taskCount: Int { rows.count(where: \.isTask) }
        var completed: Int { rows.count(where: { $0.completed }) }
    }

    struct Row: Identifiable {
        let id: Int
        let text: String
        let references: [Int]
        let metadata: String
        let bulleted: Bool
        let quote: Bool
        let isTask: Bool
        let completed: Bool

        init(id: Int, line: String, taskSection: Bool) {
            self.id = id
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let item = MinutesListLine(trimmed, taskSection: taskSection)
            bulleted = !item.marker.isEmpty
            quote = trimmed.hasPrefix(">")
            let raw = quote ? String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces) : item.text
            references = MeetingMinutesVersion.citationIndices(in: raw)
            let unlinked = raw.replacingOccurrences(of: #"\[[^\]\n]+\]\(#minutes-ref-[1-9][0-9]*\)"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            isTask = !quote && !trimmed.hasPrefix("#") && !unlinked.isEmpty
                && (taskSection || (bulleted && item.checked != nil))
            completed = isTask && item.checked == true
            if isTask, let marker = unlinked.range(of: #"；(?:负责人|期限)：|; (?:Owner|Due): "#, options: .regularExpression) {
                text = String(unlinked[..<marker.lowerBound])
                metadata = String(unlinked[marker.lowerBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "；; "))
            } else {
                text = unlinked
                metadata = ""
            }
        }
    }

    init(_ text: String) {
        lines = text.components(separatedBy: "\n")
        var blocks: [Section] = []
        var section = Section(id: -1, heading: "", kind: .other)
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "# 会议纪要", trimmed != "# Meeting notes" else { continue }
            if trimmed.hasPrefix("## ") || trimmed.hasPrefix("# ") {
                if !section.heading.isEmpty || !section.rows.isEmpty { blocks.append(section) }
                let title = String(trimmed.drop(while: { $0 == "#" || $0 == " " }))
                let kind: Section.Kind
                let heading: String
                switch title.lowercased() {
                case "概览", "会议摘要", "overview": kind = .overview; heading = title == "概览" ? "会议摘要" : title
                case "决策", "关键决策", "decisions": kind = .decisions; heading = title == "决策" ? "关键决策" : title
                case _ where MinutesListLine.isTaskHeading(title): kind = .tasks; heading = title == "待办" ? "待办事项" : title
                default: kind = .other; heading = title
                }
                section = Section(id: index, heading: heading, kind: kind)
            } else {
                section.rows.append(Row(id: index, line: line, taskSection: section.kind == .tasks))
            }
        }
        if !section.heading.isEmpty || !section.rows.isEmpty { blocks.append(section) }
        sections = blocks
    }

    func settingTask(_ id: Int, completed: Bool) -> String? {
        guard sections.contains(where: { $0.rows.contains(where: { $0.id == id && $0.isTask }) }) else { return nil }
        var updated = lines
        let line = updated[id]
        let item = MinutesListLine(line, taskSection: true)
        let marker = item.marker.isEmpty ? "- " : item.marker
        let indent = String(line.prefix(while: \.isWhitespace))
        updated[id] = indent + marker + (completed ? "[x] " : "[ ] ") + item.text
        return updated.joined(separator: "\n")
    }
}

struct MinutesDocumentView: View {
    let document: MinutesDocument
    let citations: [TranscriptCitation]
    let review: Set<Int>
    let canCheckTasks: Bool
    let onCitation: (Int) -> Void
    let onPlay: ((TranscriptCitation) -> Void)?
    let onTask: (Int, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 25) {
            ForEach(document.sections) { section in
                VStack(alignment: .leading, spacing: 9) {
                    if !section.heading.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: icon(section.kind))
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(MeetingStyle.accent).accessibilityHidden(true)
                            Text(section.heading).accessibilityAddTraits(.isHeader)
                            if section.taskCount > 0 {
                                Text("\(section.completed) / \(section.taskCount)")
                                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }.font(.system(size: 16, weight: .semibold))
                    }
                    ForEach(section.rows) { row in
                        rowView(row, overview: section.kind == .overview)
                    }
                }
                .padding(.vertical, section.kind == .overview ? 14 : 0)
                .padding(.horizontal, section.kind == .overview ? 16 : 0)
                .background(section.kind == .overview ? MeetingStyle.accent.opacity(0.065) : .clear,
                            in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.openURL, OpenURLAction { _ in .discarded })
    }

    private func rowView(_ row: MinutesDocument.Row, overview: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if row.isTask {
                Toggle(isOn: Binding(get: { row.completed }, set: { onTask(row.id, $0) })) {
                    Text(row.text)
                }
                .toggleStyle(.checkbox).labelsHidden().disabled(!canCheckTasks)
            } else if row.bulleted && !overview {
                Text("•").foregroundStyle(MeetingStyle.accent).frame(width: 16).accessibilityHidden(true)
            }
            if !row.text.isEmpty {
                let text = (try? AttributedString(markdown: row.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(row.text)
                Text(text)
                    .lineSpacing(5)
                    .strikethrough(row.completed)
                    .foregroundStyle(row.completed || row.quote ? .secondary : .primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if !row.metadata.isEmpty {
                Text(row.metadata).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !row.references.isEmpty {
                VStack(alignment: .trailing, spacing: 4) { references(row) }.fixedSize()
            }
        }
        .padding(.leading, row.quote ? 16 : 0)
    }

    private func references(_ row: MinutesDocument.Row) -> some View {
        ForEach(Array(row.references.enumerated()), id: \.offset) { _, index in
            if citations.indices.contains(index) {
                let citation = citations[index]
                let time = minutesTime(citation.start)
                let needsReview = review.contains(index)
                HStack(spacing: 0) {
                    Button { onCitation(index) } label: {
                        HStack(spacing: 5) {
                            Image(systemName: needsReview ? "exclamationmark.circle" : "quote.opening")
                            Text(time).monospacedDigit()
                        }.padding(.horizontal, 6).frame(height: 24).contentShape(Rectangle())
                    }
                    .help(needsReview ? "核对引文" : "查看引用原文")
                    .accessibilityLabel((needsReview ? "核对引文 " : "查看引文 ") + time)
                    if let onPlay {
                        Divider().frame(height: 12)
                        Button { onPlay(citation) } label: {
                            Image(systemName: "play.fill").font(.system(size: 9))
                                .frame(width: 25, height: 24).contentShape(Rectangle())
                        }.help("从 \(time) 回听").accessibilityLabel("从 \(time) 回听")
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .buttonStyle(.plain)
                .foregroundStyle(needsReview ? Color.orange : MeetingStyle.accent)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    private func icon(_ kind: MinutesDocument.Section.Kind) -> String {
        switch kind {
        case .overview: "text.quote"
        case .decisions: "checkmark.seal"
        case .tasks: "checklist"
        case .other: "text.alignleft"
        }
    }
}
