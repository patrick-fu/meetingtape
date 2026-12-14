import SwiftUI

struct MinutesBodyEditor: View {
    @Binding var text: String
    @State private var sections: [Section]
    @State private var editingMarkdown = false

    private struct Section: Identifiable {
        let id: Int
        let heading: String?
        var lines: String

        var title: String {
            guard let heading else { return "纪要开头" }
            let title = String(heading.dropFirst(3))
            switch title {
            case "概览": return "会议摘要"
            case "决策": return "关键决策"
            case "待办": return "待办事项"
            default: return title
            }
        }
    }

    init(text: Binding<String>) {
        _text = text
        _sections = State(initialValue: Self.split(text.wrappedValue))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("编辑纪要").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if sections.contains(where: { $0.heading != nil }) || editingMarkdown {
                    Button(editingMarkdown ? "按章节编辑" : "编辑 Markdown") {
                        if editingMarkdown { sections = Self.split(text) }
                        editingMarkdown.toggle()
                    }.controlSize(.small)
                }
            }
            if editingMarkdown || sections.allSatisfy({ $0.heading == nil }) {
                area($text, title: "纪要正文", height: 300)
            } else {
                ForEach(sections) { section in
                    if section.heading != nil || !Self.isTitleOnly(section.lines) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(section.title).font(.headline)
                            area(Binding(
                                get: { sections.indices.contains(section.id) ? sections[section.id].lines : section.lines },
                                set: { update(section.id, lines: $0) }
                            ), title: section.title, height: 76)
                        }
                    }
                }
            }
        }
    }

    private func update(_ index: Int, lines: String) {
        guard !editingMarkdown, sections.indices.contains(index) else { return }
        sections[index].lines = lines
        text = sections.map { section in
            section.heading.map { $0 + "\n" + section.lines } ?? section.lines
        }.joined(separator: "\n")
    }

    private func area(_ value: Binding<String>, title: String, height: CGFloat) -> some View {
        TextEditor(text: value)
            .font(.system(.body, design: .monospaced))
            .frame(minHeight: height)
            .padding(6)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            .accessibilityLabel(title)
    }

    private static func split(_ text: String) -> [Section] {
        var result: [Section] = []
        var heading: String?
        var lines: [String] = []
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("## ") {
                if heading != nil || !lines.isEmpty {
                    result.append(Section(id: result.count, heading: heading, lines: lines.joined(separator: "\n")))
                }
                heading = line
                lines = []
            } else {
                lines.append(line)
            }
        }
        result.append(Section(id: result.count, heading: heading, lines: lines.joined(separator: "\n")))
        return result
    }

    private static func isTitleOnly(_ text: String) -> Bool {
        ["", "# 会议纪要", "# Meeting notes"].contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
