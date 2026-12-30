import MeetingTapeTranscription
import SwiftUI

struct MeetingMinutesView: View {
    let model: AppModel
    let item: RecordingItem
    @Bindable var detail: DetailSessionEntry
    let onLocate: (TranscriptCitation) -> Void
    private let selectionToken: UUID?
    @State private var versions: [MeetingMinutesVersion] = []
    private var saving: Bool { minutes.savingSessions.contains(sessionID) }
    @State private var setup: MeetingSetupRepair?
    @State private var setupParent: String?
    @State private var sources: MinutesReviewSources?
    @State private var sourceError: String?
    @State private var message: String?
    @State private var run: MinutesRun?
    @State private var panel: Panel?
    @State private var presentation = UUID()
    @State private var confirmDiscard = false

    private enum Panel: Identifiable {
        case versions, terms, citation(String, Int)
        var id: String {
            switch self {
            case .versions: "versions"
            case .terms: "terms"
            case let .citation(version, index): "\(version):\(index)"
            }
        }
    }

    init(model: AppModel, item: RecordingItem, detail: DetailSessionEntry, onLocate: @escaping (TranscriptCitation) -> Void) {
        self.model = model
        self.item = item
        self.detail = detail
        self.onLocate = onLocate
        selectionToken = model.selectionToken
    }

    private var minutes: MeetingMinutesModel { model.minutes }
    private var drafts: MinutesDraftStore { model.detailState.minutesDrafts }
    private var sessionID: String { item.snapshot.sessionID }
    private var version: MeetingMinutesVersion? { versions.first { $0.id == detail.minutesSelectedVersionID } }
    private var draftCount: Int { versions.count(where: { version in
        key(for: version.id).map { drafts.drafts[$0] != nil } ?? false
    }) }
    private var busy: Bool { minutes.busySessionIDs.contains(sessionID) }
    private var editing: Bool { detail.minutesEditing }
    private var draftKey: MinutesDraftKey? { version.flatMap { key(for: $0.id) } }
    private var canPlay: Bool { !model.isRecordingActive && model.operation == nil && item.exists }
    private var hasUniqueIdentity: Bool {
        guard let id = UUID(uuidString: sessionID) else { return false }
        return model.records.lazy.filter { UUID(uuidString: $0.snapshot.sessionID) == id }.prefix(2).count < 2
    }
    private var reviewTask: TranscriptionTask? {
        model.transcription.task(for: item)
    }
    private var sourceRevision: String {
        let task = reviewTask
        return [sessionID, task?.id ?? "", task?.primaryModel.rawValue ?? "",
                String(model.transcription.sessionVersion(for: sessionID, inputPath: item.url.path)),
                String(model.liveCaptions.archiveRevision), String(model.transcription.stateLoaded), String(hasUniqueIdentity)].joined(separator: ":")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !hasUniqueIdentity {
                Label("会议标识无效或重复，无法打开纪要。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            } else {
                toolbar
                status
                if let version {
                    if editing, let draftKey {
                        editor(for: version, key: draftKey)
                    } else {
                        reader(for: version)
                    }
                } else if !busy {
                    ContentUnavailableView {
                        Label("还没有会议纪要", systemImage: "note.text")
                    } description: {
                        Text("根据本场转写生成会议摘要、决策和待办。")
                    } actions: {
                        Button("生成纪要") { generate() }.buttonStyle(.borderedProminent).disabled(saving)
                        Button("纪要设置") { model.onOpenMinutesSettings?() }
                    }.frame(maxWidth: .infinity, minHeight: 220)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            presentation = UUID()
            detail.minutesPresentation = presentation
            handleEditRequest()
        }
        .onDisappear {
            if detail.minutesPresentation == presentation { detail.minutesPresentation = nil }
            panel = nil
        }
        .task(id: "\(sessionID):\(minutes.revision):\(hasUniqueIdentity)") { await reload() }
        .task(id: sourceRevision) { await reloadSources() }
        .task(id: draftKey) {
            if let draftKey, hasUniqueIdentity { await drafts.restore(draftKey) }
        }
        .sheet(item: $setup) { issue in
            MeetingSetupSheet(model: model, repair: issue, returnTitle: "返回纪要", canReturn: {
                isCurrent(presentation) && setupParent == version?.id
            })
        }
        .onChange(of: detail.minutesEditRequest) { _, _ in handleEditRequest() }
        .sheet(item: $panel) { panel in
            switch panel {
            case .versions:
                versionHistory
            case .terms:
                termPanel
            case let .citation(versionID, index):
                if let version, version.id == versionID, version.citations.indices.contains(index) {
                    citationPanel(version: version, index: index)
                }
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            if let version, let number = versions.firstIndex(where: { $0.id == version.id }) {
                Button { panel = .versions } label: {
                    Label(draftCount > 0 ? "版本 \(number + 1) · 草稿 \(draftCount)" : "版本 \(number + 1)", systemImage: "clock.arrow.circlepath")
                }.disabled(saving)
            }
            Button { panel = .terms } label: { Label("人名与术语", systemImage: "book") }
            Spacer(minLength: 0)
            if version != nil {
                Button { generate() } label: { Label("重新生成", systemImage: "arrow.clockwise") }
                    .disabled(busy || editing || saving)
            }
        }
        .buttonStyle(QuietButton()).font(.system(size: 12, weight: .medium))
        .padding(.horizontal, -7)
    }

    @ViewBuilder private var status: some View {
        if let error = message ?? minutes.errors[sessionID] {
            Text(error).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
        }
        if busy {
            HStack {
                ProgressView().controlSize(.small)
                Text("正在生成纪要…").foregroundStyle(.secondary)
                Spacer()
                Button("取消生成") { _ = minutes.cancel(sessionID) }
            }
        } else if let run, ["interrupted", "failed"].contains(run.state) {
            Text(run.state == "interrupted" ? "上次生成已中断，可重新生成。" : "上次生成未完成，可重新生成。")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func key(for versionID: String) -> MinutesDraftKey? {
        MinutesDraftKey(sessionID: sessionID, parentID: versionID)
    }

    private func referencesNeedingReview(_ version: MeetingMinutesVersion) -> Set<Int> {
        let pending = Set(version.reviewCitationIndices ?? [])
        guard sources != nil || sourceError != nil else { return pending }
        return pending.union(MeetingMinutesVersion.citationIndices(in: version.body).filter { index in
            guard version.citations.indices.contains(index) else { return false }
            let citation = version.citations[index]
            return sources?.currentByID[citation.id] != citation
        })
    }

    private func reader(for version: MeetingMinutesVersion) -> some View {
        let document = MinutesDocument(version.body)
        let review = referencesNeedingReview(version)
        return VStack(alignment: .leading, spacing: 22) {
            if let draftKey, drafts.drafts[draftKey] != nil {
                HStack {
                    Label("此版本有未提交的草稿", systemImage: "square.and.pencil")
                    Spacer()
                    Button("继续编辑") { detail.minutesEditing = true }.disabled(saving)
                }.font(.callout).foregroundStyle(.secondary)
            }
            if let draftKey { draftStatus(draftKey) }
            if let first = review.min() {
                HStack {
                    Label("有 \(review.count) 条引文待核对", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("核对引文") { panel = .citation(version.id, first) }
                }.font(.callout)
            }
            MinutesDocumentView(document: document, citations: version.citations, review: review,
                                canCheckTasks: !saving && draftKey.map { drafts.isRestored($0) && drafts.drafts[$0] == nil } == true,
                                onCitation: { panel = .citation(version.id, $0) },
                                onPlay: canPlay ? { play($0) } : nil,
                                onTask: { id, completed in
                if let body = document.settingTask(id, completed: completed) {
                    perform { try await minutes.edit(sessionID: sessionID, body: body, parentID: version.id) }
                }
            })
        }
    }

    private func editor(for version: MeetingMinutesVersion, key: MinutesDraftKey) -> some View {
        let token = presentation
        let binding = Binding(
            get: { drafts.drafts[key]?.body ?? version.body },
            set: { if !model.shuttingDown, isCurrent(token), editing, detail.minutesSelectedVersionID == version.id { drafts.update(key, body: $0) } }
        )
        return VStack(alignment: .leading, spacing: 12) {
            if drafts.isRestored(key) {
                MinutesBodyEditor(text: binding).id(key).disabled(saving)
            }
            draftStatus(key)
            HStack {
                if drafts.drafts[key] != nil {
                    Button("放弃草稿", role: .destructive) { confirmDiscard = true }.disabled(saving)
                }
                Spacer()
                Button("返回纪要") { detail.minutesEditing = false }.disabled(saving)
                Button("保存纪要") { save(version, key: key, body: binding.wrappedValue) }
                    .buttonStyle(.borderedProminent)
                    .disabled(saving || !drafts.isRestored(key) || binding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .confirmationDialog("放弃此版本的草稿？", isPresented: $confirmDiscard) {
            Button("放弃草稿", role: .destructive) {
                if let draft = drafts.drafts[key] { drafts.discard(key, revision: draft.revision) }
                detail.minutesEditing = false
            }
        }
    }

    @ViewBuilder private func draftStatus(_ key: MinutesDraftKey) -> some View {
        if let error = drafts.errors[key] {
            HStack {
                Text(error).foregroundStyle(.orange).textSelection(.enabled)
                Spacer()
                Button("重试") {
                    Task {
                        if drafts.isRestored(key) { _ = await drafts.flush() }
                        else { await drafts.restore(key) }
                    }
                }
            }.font(.callout)
        } else if drafts.restoring.contains(key) {
            ProgressView("正在恢复草稿…").controlSize(.small)
        }
    }

    private var versionHistory: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("纪要版本").font(.title2.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(versions.enumerated().reversed()), id: \.element.id) { number, value in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("版本 \(number + 1) · " + value.originLabel).font(.headline)
                                if let parent = value.parentID, let parentIndex = versions.firstIndex(where: { $0.id == parent }) {
                                    Text("基于版本 \(parentIndex + 1)").font(.caption).foregroundStyle(.secondary)
                                }
                                Text(value.createdAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let draftKey = key(for: value.id), drafts.drafts[draftKey] != nil {
                                Text("有草稿").font(.caption).foregroundStyle(.secondary)
                            }
                            if value.id == detail.minutesSelectedVersionID {
                                Text("正在查看").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Button("查看") {
                                    detail.minutesEditing = false
                                    detail.minutesSelectedVersionID = value.id
                                    panel = nil
                                }
                            }
                        }.padding(.vertical, 10)
                        Divider()
                    }
                }
            }
            HStack {
                if let version, version.id != versions.last?.id {
                    Button("存为最新版本") {
                        panel = nil
                        detail.minutesEditing = false
                        perform { try await minutes.edit(sessionID: sessionID, body: version.body, parentID: version.id) }
                    }
                }
                Spacer()
                Button("完成") { panel = nil }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 460, height: 350)
        .task {
            for version in versions {
                if Task.isCancelled { break }
                if let draftKey = key(for: version.id) { await drafts.restore(draftKey) }
            }
        }
    }

    private var termPanel: some View {
        VStack(alignment: .trailing, spacing: 12) {
            ScrollView {
                ConfirmedTermsView(sessionID: sessionID, candidates: version?.candidateTerms ?? [], onLocate: { value in
                    panel = nil
                    locate(value)
                }, onChange: { minutes.refresh() })
            }
            Button("完成") { panel = nil }.keyboardShortcut(.defaultAction)
        }.padding(22).frame(width: 500, height: 440)
    }

    private func citationPanel(version: MeetingMinutesVersion, index: Int) -> some View {
        let old = version.citations[index]
        let alternatives = sources?.alternatives(for: old) ?? []
        let needsReview = referencesNeedingReview(version).contains(index)
        return VStack(alignment: .leading, spacing: 14) {
            Text("核对引文 · \(minutesTime(old.start))").font(.title2.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(needsReview ? "历史引文" : "引文原话").font(.headline)
                    MinutesCitationView(citation: old, onLocate: {
                        panel = nil
                        locate(old)
                    }, onPlay: canPlay ? { play(old) } : nil)
                    if needsReview || alternatives.contains(where: { $0 != old }) {
                        Divider()
                        Text("当前转写").font(.headline)
                        let count = MeetingMinutesVersion.citationIndices(in: version.body).filter { $0 == index }.count
                        if count > 1 {
                            Text("这段引文在正文中使用了 \(count) 次。重新关联会更新所有这些位置，旧版本保留原话。")
                                .font(.callout).foregroundStyle(.orange)
                        }
                        if alternatives.isEmpty {
                            Text(sourceError ?? "未找到同一音源与时间范围的转写。").foregroundStyle(.secondary)
                        }
                        ForEach(alternatives) { value in
                            MinutesCitationView(citation: value, onLocate: {
                                panel = nil
                                locate(value)
                            }, onPlay: canPlay ? { play(value) } : nil)
                            Button("关联这段原文") { relink(version, index: index, to: value) }
                                .buttonStyle(.borderedProminent).disabled(saving || editing)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("完成") { panel = nil }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 500, height: 360)
    }

    private func handleEditRequest() {
        guard detail.minutesEditRequest != detail.minutesHandledEditRequest, version != nil,
              !saving, isCurrent(presentation) else { return }
        detail.minutesHandledEditRequest = detail.minutesEditRequest
        detail.minutesEditing = true
    }

    private func reload() async {
        guard hasUniqueIdentity else { detail.minutesSelectedVersionID = ""; return }
        do {
            let loaded = try await minutes.store.load(sessionID: sessionID)
            guard !Task.isCancelled, selectionToken == model.selectionToken else { return }
            versions = loaded
            if !versions.contains(where: { $0.id == detail.minutesSelectedVersionID }) {
                detail.minutesSelectedVersionID = versions.last?.id ?? ""
                detail.minutesEditing = false
            }
            run = try minutes.lastRun(sessionID)
            handleEditRequest()
            for version in loaded.reversed() {
                if Task.isCancelled { break }
                if let draftKey = key(for: version.id) { await drafts.restore(draftKey) }
            }
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }

    private func reloadSources() async {
        sources = nil
        sourceError = nil
        guard hasUniqueIdentity, model.transcription.stateLoaded else { return }
        let task = reviewTask
        let recording = item
        do {
            let snapshot = try await Task.detached(priority: .utility) {
                try MinutesReviewSources(item: recording, task: task)
            }.value
            if !Task.isCancelled { sources = snapshot }
        } catch {
            if !Task.isCancelled { sourceError = error.localizedDescription }
        }
    }

    private func generate() {
        do {
            let settings = try TextModelConfiguration().load()
            if let issue = MeetingSetup.minutes(settings).repair {
                setupParent = version?.id
                setup = issue
                return
            }
        } catch { message = error.localizedDescription; return }
        let parent = version?.id
        perform { try await minutes.generate(sessionID: sessionID, parentID: parent) }
    }

    private func save(_ version: MeetingMinutesVersion, key: MinutesDraftKey, body: String) {
        let revision = drafts.drafts[key]?.revision
        perform {
            let result = try await minutes.edit(sessionID: sessionID, body: body, parentID: version.id, draftRevision: revision)
            if let revision { drafts.discard(key, revision: revision) }
            return result
        }
    }

    private func relink(_ version: MeetingMinutesVersion, index: Int, to current: TranscriptCitation) {
        let id = sessionID
        let task = reviewTask
        let recording = item
        let revision = sourceRevision
        let token = presentation
        panel = nil
        perform {
            let latest = try await Task.detached(priority: .utility) {
                try MinutesReviewSources(item: recording, task: task)
            }.value
            guard model.transcription.stateLoaded, revision == sourceRevision, latest.alternatives(for: version.citations[index]).contains(current),
                  isCurrent(token) else {
                throw TranscriptionFailure("转写或会议已切换，请重新核对引文。")
            }
            return try await minutes.relinkCitation(sessionID: id, parentID: version.id, index: index, to: current)
        }
    }

    private func perform(_ operation: @escaping () async throws -> MeetingMinutesVersion) {
        guard !saving, isCurrent(presentation) else { return }
        let token = presentation
        let request = detail.minutesEditRequest
        let selected = detail.minutesSelectedVersionID
        guard !model.shuttingDown, minutes.beginSaving(sessionID) else { return }
        message = nil
        Task {
            defer {
                minutes.endSaving(sessionID)
                if isCurrent(token) { handleEditRequest() }
            }
            do {
                let result = try await operation()
                guard result.sessionID.caseInsensitiveCompare(sessionID) == .orderedSame,
                      detail.minutesEditRequest == request, detail.minutesSelectedVersionID == selected else { return }
                if detail.minutesEditing, let old = key(for: selected), drafts.drafts[old] != nil { return }
                detail.minutesEditing = false
                detail.minutesSelectedVersionID = result.id
                if isCurrent(token), !versions.contains(where: { $0.id == result.id }) { versions.append(result) }
            } catch is CancellationError {
            } catch {
                if isCurrent(token), detail.minutesEditRequest == request, detail.minutesSelectedVersionID == selected {
                    message = error.localizedDescription
                }
            }
        }
    }

    private func isCurrent(_ token: UUID) -> Bool {
        detail.minutesPresentation == token && selectionToken == model.selectionToken && model.selected?.id == item.id
            && model.selected?.snapshot.sessionID == sessionID
            && model.selected?.snapshot.startedAt == item.snapshot.startedAt && hasUniqueIdentity
    }

    private func locate(_ value: TranscriptCitation) {
        if isCurrent(presentation) { onLocate(value) }
    }

    private func play(_ value: TranscriptCitation) {
        if isCurrent(presentation), canPlay { model.playSegment(value.start, selectionToken: selectionToken) }
    }
}

struct MinutesCitationView: View {
    let citation: TranscriptCitation
    var onLocate: (() -> Void)? = nil
    var onPlay: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(citation.model) · \(citation.source.name)").font(.caption.weight(.medium))
                Spacer()
                Text("\(minutesTime(citation.start))–\(minutesTime(citation.end))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(citation.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack {
                if let onLocate { Button("定位原文", action: onLocate) }
                if let onPlay { Button("回听录音", action: onPlay) }
            }.controlSize(.small)
        }
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }
}

func minutesTime(_ value: Double) -> String {
    let seconds = Int(max(0, value))
    if seconds < 3600 { return String(format: "%02d:%02d", seconds / 60, seconds % 60) }
    return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
}
