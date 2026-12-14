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
            bulleted = trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ")
            quote = trimmed.hasPrefix("> ")
            let content = bulleted || quote ? String(trimmed.dropFirst(2)) : trimmed
            let checked = content.hasPrefix("[x] ") || content.hasPrefix("[X] ")
            let checkbox = bulleted && (checked || content.hasPrefix("[ ] "))
            isTask = !quote && (checkbox || (taskSection && bulleted))
            completed = checkbox && checked
            let raw = checkbox ? String(content.dropFirst(4)) : content
            references = MeetingMinutesVersion.citationIndices(in: raw)
            let unlinked = raw.replacingOccurrences(of: #"\[[^\]\n]+\]\(#minutes-ref-[1-9][0-9]*\)"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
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
                case "待办", "待办事项", "action items": kind = .tasks; heading = title == "待办" ? "待办事项" : title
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
        let start = line.firstIndex(where: { !$0.isWhitespace }) ?? line.endIndex
        let markerEnd = line.index(start, offsetBy: 2)
        let content = line[markerEnd...]
        let hasCheckbox = ["[x] ", "[X] ", "[ ] "].contains(where: { content.hasPrefix($0) })
        updated[id] = String(line[..<markerEnd]) + (completed ? "[x] " : "[ ] ") + content.dropFirst(hasCheckbox ? 4 : 0)
        return updated.joined(separator: "\n")
    }
}

struct MinutesDocumentView: View {
    let document: MinutesDocument
    let citations: [TranscriptCitation]
    let review: Set<Int>
    let canCheckTasks: Bool
    let onCitation: (Int) -> Void
    let onTask: (Int, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            ForEach(document.sections) { section in
                VStack(alignment: .leading, spacing: 12) {
                    if !section.heading.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: icon(section.kind))
                                .foregroundStyle(Color.accentColor).accessibilityHidden(true)
                            Text(section.heading).accessibilityAddTraits(.isHeader)
                            if section.taskCount > 0 {
                                Text("\(section.completed) / \(section.taskCount)")
                                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }.font(.title3.weight(.semibold))
                    }
                    ForEach(section.rows) { row in
                        rowView(row, overview: section.kind == .overview)
                        if row.isTask && row.id != section.rows.last?.id { Divider() }
                    }
                }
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
                Text("•").foregroundStyle(Color.accentColor).accessibilityHidden(true)
            }
            if !row.text.isEmpty {
                let text = (try? AttributedString(markdown: row.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(row.text)
                Text(text)
                    .lineSpacing(4)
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
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) { references(row) }
                    VStack(alignment: .trailing, spacing: 4) { references(row) }
                }
            }
        }
        .padding(.leading, row.quote ? 16 : 0)
        .padding(.vertical, row.isTask ? 3 : 0)
    }

    private func references(_ row: MinutesDocument.Row) -> some View {
        ForEach(Array(row.references.enumerated()), id: \.offset) { _, index in
            if citations.indices.contains(index) {
                Button { onCitation(index) } label: {
                    Label(minutesTime(citations[index].start), systemImage: review.contains(index) ? "exclamationmark.circle" : "play.fill")
                        .font(.caption.weight(.semibold)).monospacedDigit()
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .help(review.contains(index) ? "核对引文" : "查看引文与回听")
                .accessibilityLabel((review.contains(index) ? "核对引文 " : "查看引文 ") + minutesTime(citations[index].start))
            }
        }
    }

    private func icon(_ kind: MinutesDocument.Section.Kind) -> String {
        switch kind {
        case .overview: "sparkles"
        case .decisions: "checkmark.circle"
        case .tasks: "checklist"
        case .other: "text.alignleft"
        }
    }
}
