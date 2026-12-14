import AVFoundation
import MeetingTapeCore
import SwiftUI

extension LibraryFiles {
    struct Scan: Sendable {
        let original: [RecordingItem]
        let added: [RecordingItem]
        let skipped: Int
        let index: Data?
    }

    func scan(directories: [String], existing: [RecordingItem]) throws -> Scan {
        let file = directory.appendingPathComponent("library.json")
        let manager = FileManager.default
        let index = manager.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
        var paths = Set(existing.map { $0.url.standardizedFileURL.path })
        var sessions = Set(existing.map { $0.snapshot.sessionID })
        var added: [RecordingItem] = []
        var skipped = 0
        for snapshot in try discover(in: directories) {
            guard let path = snapshot.outputPath, paths.insert(URL(fileURLWithPath: path).standardizedFileURL.path).inserted else { continue }
            guard sessions.insert(snapshot.sessionID).inserted else { skipped += 1; continue }
            added.append(RecordingItem(snapshot: snapshot, title: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent))
        }
        for root in Set(directories) {
            let folder = URL(fileURLWithPath: root)
            guard manager.fileExists(atPath: root) else { continue }
            let files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles)
            for url in files where url.pathExtension.lowercased() == "m4a" && url.lastPathComponent.hasPrefix("meetingtape-") {
                try Task.checkCancellation()
                guard paths.insert(url.standardizedFileURL.path).inserted else { continue }
                let label = url.deletingPathExtension().lastPathComponent
                guard !label.hasSuffix("-raw"), !label.hasSuffix("-mic"),
                      !manager.fileExists(atPath: url.deletingPathExtension().appendingPathExtension("json").path),
                      let duration = try? Self.duration(url) else { skipped += 1; continue }
                let date = try url.resourceValues(forKeys: [.creationDateKey]).creationDate ?? Date()
                var snapshot = SessionSnapshot(sessionID: UUID().uuidString.lowercased(), startedAt: ISO8601Timestamp.string(from: date), recoveryPath: "")
                snapshot.state = .completed
                snapshot.outputPath = url.path
                snapshot.elapsedSeconds = duration
                added.append(RecordingItem(snapshot: snapshot, title: label))
            }
        }
        return Scan(original: existing, added: added, skipped: skipped, index: index)
    }

    func commit(_ scan: Scan) throws -> URL? {
        let file = directory.appendingPathComponent("library.json")
        let current = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
        guard current == scan.index, scan.added.allSatisfy(\.exists) else {
            throw DesktopFailure(message: "扫描后资料库有变化，请重新扫描。")
        }
        var backup: URL?
        if let current {
            let url = directory.appendingPathComponent("library-backup-\(UUID().uuidString).json")
            try current.write(to: url, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            backup = url
        }
        try save(scan.original + scan.added)
        return backup
    }

    private static func duration(_ url: URL) throws -> Double {
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard url.pathExtension.lowercased() == "m4a", values.isSymbolicLink == false, values.isRegularFile == true else {
            throw DesktopFailure(message: "请选择原始 M4A 文件。")
        }
        let file = try AVAudioFile(forReading: url)
        guard file.processingFormat.channelCount == 2, file.length > 0, file.processingFormat.sampleRate > 0 else {
            throw DesktopFailure(message: "请选择可读取的双声道录音。")
        }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    func replacement(for item: RecordingItem, at url: URL) throws -> RecordingItem {
        let duration = try Self.duration(url)
        guard abs(duration - item.snapshot.elapsedSeconds) < 1 else {
            throw DesktopFailure(message: "录音时长与原文件不符，未更改关联。")
        }
        let pair = url.deletingPathExtension().appendingPathExtension("json")
        if FileManager.default.fileExists(atPath: pair.path) {
            guard let data = try? Data(contentsOf: pair), let sidecar = try? JSONDecoder().decode(SessionSnapshot.self, from: data),
                  sidecar.sessionID == item.snapshot.sessionID else {
                throw DesktopFailure(message: "配套的录音信息不属于本场会议。")
            }
        }
        var next = item
        next.snapshot.outputPath = url.path
        return next
    }
}

extension AppModel {
    func moveFromLibrary(_ item: RecordingItem) {
        guard !libraryReadOnly, let i = records.firstIndex(of: item), item.removedAt == nil else { return }
        records[i].removedAt = Date()
        persist()
    }

    func restoreToLibrary(_ item: RecordingItem) {
        guard !libraryReadOnly, let i = records.firstIndex(of: item), item.removedAt != nil else { return }
        records[i].removedAt = nil
        query = ""
        filter = "all"
        select(item.id)
        persist()
    }

    func chooseReplacement(for item: RecordingItem) {
        guard !libraryReadOnly, !item.exists else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mpeg4Audio]
        panel.message = "为「\(item.title)」选择原始录音。原会议时长 \(recordingTime(item.snapshot.elapsedSeconds))。"
        panel.prompt = "核对录音"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                var replacement = try await files.replacement(for: item, at: url)
                let confirm = NSAlert()
                confirm.messageText = "将「\(item.title)」关联到此录音？"
                confirm.informativeText = "时长相符。请确认文件内容属于本场会议，原有纪要和转写会保留。\n\(url.path)"
                confirm.addButton(withTitle: "确认关联")
                confirm.addButton(withTitle: "取消")
                guard confirm.runModal() == .alertFirstButtonReturn else { return }
                guard !libraryReadOnly, !item.exists, records.contains(item),
                      !records.contains(where: { $0.url.resolvingSymlinksInPath() == url.resolvingSymlinksInPath() }) else {
                    throw DesktopFailure(message: "此文件已关联，或资料库已变化。请重新选择。")
                }
                guard transcription.stateLoaded else { throw DesktopFailure(message: "正在读取转写记录，请稍后重试。") }
                let legacy = transcription.tasks.filter { $0.sessionID == nil && $0.inputPath == item.id }
                if !legacy.isEmpty {
                    replacement.legacyTaskIDs = (item.legacyTaskIDs ?? []).union(legacy.map(\.id))
                }
                rememberDirectory(url.deletingLastPathComponent().path)
                library.relink(item, to: replacement)
                persist()
            } catch { errorMessage = error.localizedDescription }
        }
    }
}

struct LibraryMaintenanceView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var scan: LibraryFiles.Scan?
    @State private var working = false
    @State private var error: String?
    @State private var backup: URL?
    @State private var trashCandidate: RecordingItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("资料库恢复").font(.title2.bold())
            HStack {
                Label(model.libraryReadOnly ? "索引只读" : "资料库索引", systemImage: "externaldrive")
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button("扫描录音文件夹") { inspect() }.disabled(working || model.active || model.operation != nil)
            }
            Text("扫描已使用的录音目录。重建前会备份现有索引，未找到配套信息的双声道录音可重新入库，但无法自动找回旧标题和星标。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            if let backup {
                Button("显示原索引备份") { NSWorkspace.shared.activateFileViewerSelecting([backup]) }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    if let scan {
                        Text("现有 \(scan.original.count) 场 · 新增 \(scan.added.count) 场 · 跳过 \(scan.skipped) 个文件").fontWeight(.medium)
                        ForEach(scan.added) { item in
                            Label(item.title + " · " + recordingTime(item.snapshot.elapsedSeconds), systemImage: "waveform")
                        }
                        Button(scan.original.isEmpty && scan.added.isEmpty ? "备份并创建空索引" : "备份并重建索引") { apply(scan) }
                            .disabled(working || model.active || model.operation != nil || (scan.added.isEmpty && !model.libraryReadOnly))
                    }
                    Divider()
                    Text("最近移出").font(.headline)
                    Text("移出只隐藏会议，原文件和文稿保留。").foregroundStyle(.secondary)
                    let removed = model.records.filter { $0.removedAt != nil }.sorted { ($0.removedAt ?? .distantPast) > ($1.removedAt ?? .distantPast) }
                    if removed.isEmpty { Text("暂无移出的会议").foregroundStyle(.secondary) }
                    ForEach(removed) { item in
                        HStack {
                            Text(item.title).lineLimit(2)
                            Spacer()
                            Button("恢复") { model.restoreToLibrary(item); dismiss() }
                            Button("移到废纸篓…") { trashCandidate = item }.disabled(!item.exists || model.active || model.operation != nil)
                        }.disabled(working || model.libraryReadOnly)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack { Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.defaultAction).disabled(working) }
        }.padding(24).frame(width: 515, height: 440).interactiveDismissDisabled(working)
            .alert("将录音文件移到废纸篓？", isPresented: Binding(get: { trashCandidate != nil }, set: { if !$0 { trashCandidate = nil } }), presenting: trashCandidate) { item in
                Button("取消", role: .cancel) {}
                Button("移走录音", role: .destructive) { trash(item) }
            } message: { item in
                Text("仅移走下列音频。保留纪要、转写和索引记录，可恢复条目后重新关联。\n\(item.id)")
            }
    }

    private func trash(_ item: RecordingItem) {
        do {
            guard !model.active, model.operation == nil, !model.libraryReadOnly, model.records.contains(item),
                  item.removedAt != nil, item.snapshot.state == .completed, item.url.pathExtension.lowercased() == "m4a",
                  try item.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile == true,
                  try item.url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
                throw DesktopFailure(message: "录音有变化，未移走文件。")
            }
            try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
            trashCandidate = nil
        } catch { self.error = error.localizedDescription }
    }

    private func inspect() {
        working = true
        error = nil
        scan = nil
        Task {
            defer { working = false }
            await model.flushPersistence()
            do { scan = try await model.files.scan(directories: model.allRecordingDirectories(), existing: model.records) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func apply(_ plan: LibraryFiles.Scan) {
        guard !working, !model.active, model.operation == nil, model.records == plan.original else {
            error = "资料库已变化，请重新扫描。"
            return
        }
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                backup = try await model.files.commit(plan)
                var paths = Set(model.records.map(\.id))
                model.records += plan.added.filter { paths.insert($0.id).inserted }
                model.libraryReadOnly = false
                if model.errorMessage?.hasPrefix("无法读取资料库索引") == true || model.errorMessage?.hasPrefix("资料库变更未保存") == true { model.errorMessage = nil }
                model.persist()
                scan = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}
