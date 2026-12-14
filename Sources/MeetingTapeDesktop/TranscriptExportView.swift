import AppKit
import MeetingTapeTranscription
import SwiftUI
import UniformTypeIdentifiers

struct TranscriptExportButton: View {
    let item: RecordingItem
    let primary: String
    @State private var showing = false

    var body: some View {
        Button("导出 Markdown") { showing = true }
            .font(.system(size: 11))
            .sheet(isPresented: $showing) {
                MeetingExportSheet(item: item, minutesVersionID: nil, section: section, sourceVersionID: primary)
            }
    }

    private var section: String {
        if primary.hasPrefix("minutes:") { return "minutes" }
        return primary == "live" || primary.hasPrefix("live:") ? "captions" : "transcript"
    }
}

struct MeetingExportSheet: View {
    private struct Request: Equatable {
        let primary: String
        let options: MeetingMarkdownOptions
    }

    private struct Document {
        let request: Request
        let markdown: String
        let preview: String
        let truncated: Bool
    }

    @Environment(\.dismiss) private var dismiss
    let item: RecordingItem
    let minutesVersionID: String?
    let section: String
    var sourceVersionID: String? = nil

    @FocusState private var focused: ExportField?
    private enum ExportField: Hashable { case primary, edition }
    @State private var snapshot: TranscriptExportSnapshot?
    @State private var kind: TranscriptExportVersion.Kind = .minutes
    @State private var selections: [TranscriptExportVersion.Kind: String] = [:]
    @State private var options = SettingsExportDefaults.options()
    @State private var document: Document?
    @State private var message: String?
    @State private var loading = true
    @State private var saving = false
    @State private var copied = false

    private var versions: [TranscriptExportVersion] { snapshot?.versions.filter { $0.kind == kind } ?? [] }

    var body: some View {
        let primary = selections[kind] ?? ""
        let selected = versions.first { $0.id == primary }
        let request = selected?.hasReadableBody == true ? Request(primary: primary, options: options) : nil
        let ready = document.flatMap { $0.request == request ? $0 : nil }

        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("导出 Markdown").font(.title2.weight(.semibold))
                Text(item.title).foregroundStyle(.secondary)
            }
            if let snapshot {
                exportSelection(primary: primary, selected: selected)
                if !snapshot.loadWarnings.isEmpty {
                    Text(snapshot.loadWarnings.joined(separator: " ")).font(.caption).foregroundStyle(.secondary)
                }
                let warnings = snapshot.minutesWarnings(primary: primary, includeOtherMinutes: options.includeOtherMinutes)
                if request != nil && !warnings.isEmpty {
                    HStack {
                        Label(warnings.joined(separator: " "), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        if kind == .minutes, let latest = versions.last, primary != latest.id {
                            Button("切换到最新") { selections[.minutes] = latest.id }.disabled(saving)
                        }
                    }.font(.callout)
                }
                if let count = selected?.unreviewedCount, count > 0 {
                    Label("有 \(count) 条引文待核对。导出前可返回纪要核对原话。", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                }
                preview(ready, waiting: request != nil)
            } else if loading {
                ProgressView("正在读取稿本…")
                    .frame(maxWidth: .infinity, minHeight: 180)
            }
            if let message { Text(message).foregroundStyle(.orange).textSelection(.enabled) }
            HStack {
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Spacer()
                if copied { Text("已复制").font(.caption).foregroundStyle(.secondary) }
                Button("复制") {
                    guard let ready else { return }
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(ready.markdown, forType: .string)
                }.disabled(saving || ready == nil)
                Button("保存 Markdown…") {
                    if let ready { save(ready.markdown) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(saving || ready == nil)
            }
        }
        .padding(24)
        .frame(width: 550)
        .interactiveDismissDisabled(saving)
        .task { await load() }
        .task(id: request) {
            document = nil
            copied = false
            guard let request, let snapshot else { return }
            await render(request, snapshot: snapshot)
        }
    }

    private func exportSelection(primary: String, selected: TranscriptExportVersion?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("主稿", selection: $kind) {
                ForEach(TranscriptExportVersion.Kind.allCases) { Text($0.title).tag($0) }
            }
            .accessibilityLabel("导出主稿类型")
            .accessibilityIdentifier("export.primary")
            .focused($focused, equals: .primary)
            if !versions.isEmpty {
                Picker("稿本版本", selection: Binding(get: { primary }, set: { selections[kind] = $0 })) {
                    if selected == nil { Text("请选择版本").tag(primary) }
                    ForEach(Array(versions.enumerated()), id: \.element.id) { index, version in
                        let name = version.editionLabel.map { "版本 \(index + 1) · " + $0 } ?? version.title
                        let latest = version.kind == .minutes && index + 1 == versions.count ? " · 最新" : ""
                        Text(name + latest + (version.hasReadableBody ? "" : "（暂无可读正文）")).tag(version.id)
                    }
                }
                .accessibilityLabel("导出稿本版本")
                .accessibilityIdentifier("export.edition")
                .focused($focused, equals: .edition)
            }
            if kind == .minutes || options.includeOtherMinutes {
                Toggle("引用原文与时间戳", isOn: $options.includeCitations)
            }
            let all = snapshot?.versions ?? []
            let otherMinutes = all.filter { $0.kind == .minutes && $0.id != primary }
            if !otherMinutes.isEmpty {
                Toggle("其他纪要版本", isOn: $options.includeOtherMinutes)
            }
            if snapshot?.confirmedTerms.isEmpty == false {
                Toggle("已确认术语", isOn: $options.includeConfirmedTerms)
            }
            if selected?.hasCandidateTerms == true || options.includeOtherMinutes && otherMinutes.contains(where: \.hasCandidateTerms) {
                Toggle("待确认术语", isOn: $options.includeCandidateTerms)
            }
            Toggle("运行统计", isOn: $options.includeStatistics)
        }
        .disabled(saving)
    }

    @ViewBuilder private func preview(_ ready: Document?, waiting: Bool) -> some View {
        if let ready {
            ScrollView {
                Text(verbatim: ready.preview)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(minHeight: 90, idealHeight: 160, maxHeight: 180)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.secondary.opacity(0.25)))
            .accessibilityLabel("Markdown 预览")
            if ready.truncated {
                Text("预览显示开头部分，复制和保存包含全文。").font(.caption).foregroundStyle(.secondary)
            }
        } else if waiting && message == nil {
            ProgressView("正在生成预览…").frame(maxWidth: .infinity, minHeight: 180)
        } else if !waiting {
            Text("所选主稿暂无可导出的正文。").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 100)
        }
    }

    private func load() async {
        guard snapshot == nil else { return }
        let item = item
        do {
            let loaded = try await Task.detached {
                try TranscriptExportSnapshot.loadMeeting(item.snapshot.sessionID, title: item.title, recordingPath: item.url.path, legacyTaskIDs: item.legacyTaskIDs ?? [])
            }.value
            guard !Task.isCancelled else { return }
            let minutes = loaded.versions.filter { $0.kind == .minutes }
            let transcript = loaded.versions.filter { $0.kind == .transcript }
            if let minutesVersionID {
                guard minutes.contains(where: { $0.id == "minutes:" + minutesVersionID }) else {
                    throw TranscriptionFailure("所选纪要版本已变化，请返回资料库重新选择。")
                }
                selections[.minutes] = "minutes:" + minutesVersionID
            } else {
                selections[.minutes] = minutes.last?.id
            }
            if let newestTask = transcript.first?.id.split(separator: ":").first {
                selections[.transcript] = transcript.first { $0.isPrimaryRun && $0.id.split(separator: ":").first == newestTask }?.id
            }
            selections[.captions] = loaded.versions.first { $0.id == "live" }?.id
            kind = TranscriptExportVersion.Kind(rawValue: section) ?? .minutes
            if let sourceVersionID { selections[kind] = sourceVersionID }
            snapshot = loaded
            await Task.yield()
            focused = .primary
        } catch {
            guard !Task.isCancelled else { return }
            message = error.localizedDescription
        }
        loading = false
    }

    private func render(_ request: Request, snapshot: TranscriptExportSnapshot) async {
        message = nil
        do {
            let rendered = try await Task.detached {
                let markdown = try snapshot.markdown(primary: request.primary, options: request.options)
                let limit = markdown.index(markdown.startIndex, offsetBy: 12_000, limitedBy: markdown.endIndex) ?? markdown.endIndex
                return Document(request: request, markdown: markdown, preview: String(markdown[..<limit]), truncated: limit != markdown.endIndex)
            }.value
            guard !Task.isCancelled else { return }
            document = rendered
        } catch {
            guard !Task.isCancelled else { return }
            message = error.localizedDescription
        }
    }

    private func save(_ markdown: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = item.title.replacingOccurrences(of: "/", with: "-") + ".md"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        saving = true
        message = nil
        Task {
            defer { saving = false }
            do {
                try await Task.detached { try Data(markdown.utf8).write(to: destination, options: .atomic) }.value
                dismiss()
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
