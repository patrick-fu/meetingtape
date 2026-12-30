import SwiftUI
import MeetingTapeTranscription

struct LibraryView: View {
    @Bindable var model: AppModel
    var updater: AppUpdater
    @State private var history = ReadingHistory()
    @State private var index = LibraryContent()
    @State private var summary = LibraryContent.Summary()
    @State private var hits: [String: LibraryContent.Hit] = [:]
    @State private var indexVersion = 0
    @State private var sidebarHidden = false
    @State private var searching = false
    @State private var manageLibrary = false
    @State private var preflight = false
    @FocusState private var searchingField: Bool

    var body: some View {
        HSplitView {
            if !sidebarHidden {
                sidebar.frame(minWidth: 233, idealWidth: 266, maxWidth: 292)
            }
            VStack(spacing: 0) {
                if let alert = model.interruptedAlert {
                    interruptedBanner(alert)
                    Divider()
                }
                if model.showingOnboarding {
                    OnboardingView(model: model, updater: updater)
                } else if let item = model.selected {
                    MeetingReader(model: model, item: item, place: history.place(for: item),
                                  hasMinutes: summary.notes.contains(item.id), match: hits[item.id]?.section,
                                  collapsed: $sidebarHidden)
                        .id(model.selectionToken)
                } else {
                    emptyLibrary
                }
                notices
            }
            .frame(minWidth: 535, maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
        }
        .frame(minWidth: 794, minHeight: 528)
        .environment(model.transcription)
        .disabled(model.shuttingDown)
        .tint(MeetingStyle.accent)
        .task(id: LibraryIndexRequest(model)) { await loadContent() }
        .task(id: "\(indexVersion)-\(model.query)") { await search() }
        .onReceive(NotificationCenter.default.publisher(for: .focusMeetingSearch)) { _ in
            sidebarHidden = false
            Task { @MainActor in searchingField = true }
        }
        .background(LibraryKeys(model: model))
        .sheet(isPresented: $preflight) { MeetingSetupRecordingView(model: model) }
        .onReceive(NotificationCenter.default.publisher(for: .prepareMeetingRecording)) { _ in
            if model.canStart { preflight = true }
        }
        .sheet(isPresented: $manageLibrary) { LibraryMaintenanceView(model: model) }
    }

    private func loadContent() async {
        do {
            try await Task.sleep(for: .milliseconds(120))
            let transcription = model.transcription
            let documents = model.records.filter { $0.removedAt == nil }.map { item in
                let task = transcription.task(for: item)
                let results = task.flatMap { transcription.results[$0.id] } ?? [:]
                return LibraryContent.Document(id: item.id, session: item.snapshot.sessionID, results: Array(results.values))
            }
            let update = try await index.rebuild(documents, minutes: model.minutes.store, live: model.liveCaptions.store)
            try Task.checkCancellation()
            summary = update
            model.library.pendingItemIDs = update.pending
            indexVersion &+= 1
        } catch is CancellationError {} catch { model.errorMessage = error.localizedDescription }
    }

    private func search() async {
        let phrase = model.query
        guard !phrase.isEmpty else { hits = [:]; searching = false; return }
        searching = true
        do {
            try await Task.sleep(for: .milliseconds(100))
            let match = try await index.search(phrase)
            try Task.checkCancellation()
            guard model.query == phrase else { return }
            hits = match
            model.library.matchingContentIDs = Set(match.keys)
            searching = false
        } catch is CancellationError {} catch {
            searching = false
            model.errorMessage = error.localizedDescription
        }
    }

    private var emptyLibrary: some View {
        VStack {
            if sidebarHidden {
                HStack { Button("显示侧栏", systemImage: "sidebar.left") { sidebarHidden = false }; Spacer() }.padding()
            }
            Spacer()
            if model.records.allSatisfy({ $0.removedAt != nil }) {
                VStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 80, height: 80).accessibilityHidden(true)
                    Text("还没有会议").font(.system(size: 22, weight: .semibold))
                    Text("录音结束后，可以在这里回听、转写和整理纪要。").foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        Button("开始第一次录音") { preflight = true }.disabled(!model.canStart).buttonStyle(.borderedProminent)
                        Button("选择已有录音目录") { model.chooseDirectory() }.disabled(model.active || model.operation != nil)
                    }.controlSize(.large).padding(.top, 8)
                }
            } else if searching {
                ProgressView("查找会议内容…")
            } else {
                ContentUnavailableView {
                    Label(model.query.isEmpty ? "此分类暂无会议" : "没有找到匹配的会议", systemImage: "magnifyingglass")
                } actions: {
                    Button("返回全部会议") { model.query = ""; model.filter = "all" }
                }
            }
            Spacer()
        }
    }

    @ViewBuilder private var notices: some View {
        if let error = model.detailState.draftError {
            HStack {
                Label(error, systemImage: "exclamationmark.triangle").textSelection(.enabled)
                Spacer()
                Button("重试保存") { Task { _ = await model.detailState.flushDrafts() } }
            }.padding(12).background(.orange.opacity(0.1))
        }
        if let error = model.playbackError {
            HStack {
                Label(error, systemImage: "speaker.slash")
                Spacer()
                Button { model.playbackError = nil } label: { Image(systemName: "xmark") }.accessibilityLabel("关闭播放提示")
            }.padding(12).background(.orange.opacity(0.1))
        }
        if let message = model.errorMessage {
            HStack(alignment: .top) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(message).font(.system(size: 11)).textSelection(.enabled).lineLimit(5)
                Spacer()
                Button { model.errorMessage = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("关闭提示")
            }.padding(14).background(Color.orange.opacity(0.07))
        }
        if model.libraryReadOnly {
            Text("资料库索引无法保存，整理功能暂不可用。录音文件仍保留在保存位置。")
                .font(.system(size: 11)).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading).padding(13)
        }
        if let message = model.savedMessage {
            HStack {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(message).font(.system(size: 11))
                Spacer()
                Button("查看录音") { model.onOpenLibrary?(); model.savedMessage = nil }.buttonStyle(.plain).foregroundStyle(.blue)
                Button { model.savedMessage = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("关闭保存提示")
            }.padding(12).background(Color.green.opacity(0.04))
        }
    }

    private func interruptedBanner(_ alert: InterruptedSessionAlert) -> some View {
        let pending = model.pendingRecoveries.first { $0.sessionID == alert.sessionID }
        let recovered = model.records.contains { $0.snapshot.sessionID == alert.sessionID }
        let detail = alert.bannerDetail(pending: pending, recovered: recovered)
        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: "exclamationmark.octagon.fill").font(.system(size: 15)).foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 3) {
                Text("录音「\(alert.title)」意外中断").font(.system(size: 12, weight: .semibold))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            Button("重新开始录音") { model.start() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!model.canStart)
            Button { model.dismissInterruptedAlert() } label: {
                Image(systemName: "xmark").font(.system(size: 11)).foregroundStyle(.secondary)
            }.buttonStyle(.plain).accessibilityLabel("关闭中断提示")
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(Color.red.opacity(0.08))
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 30, height: 30).accessibilityHidden(true)
                Text("MeetingTape").font(.system(size: 16, weight: .bold, design: .rounded))
                Spacer()
                Button { sidebarHidden = true } label: { Image(systemName: "sidebar.left") }
                    .buttonStyle(QuietButton()).accessibilityLabel("收起侧栏")
                    .disabled(model.showingOnboarding)
            }.padding(.horizontal, 13).frame(height: 56)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                TextField("搜索会议、纪要和原文", text: $model.query)
                    .accessibilityLabel("搜索会议、纪要和原文")
                    .textFieldStyle(.plain).focused($searchingField).foregroundStyle(.primary)
                    .onSubmit { searchingField = false }
                    .onExitCommand {
                        if model.query.isEmpty { searchingField = false } else { model.query = "" }
                    }
                    .onKeyPress(.downArrow) { model.stepSelection(1); return .handled }
                    .onKeyPress(.upArrow) { model.stepSelection(-1); return .handled }
                if model.query.isEmpty { Text("⌘F").font(.caption) }
                else {
                    Button { model.query = ""; searchingField = true } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("清空搜索")
                }
            }
            .foregroundStyle(.secondary).padding(.horizontal, 9).frame(height: 34)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(searchingField ? MeetingStyle.accent : Color.primary.opacity(0.10)))
            .padding(.horizontal, 14)
            Picker("筛选会议", selection: $model.filter) {
                Text("全部").tag("all")
                Text("今天").tag("today")
                Text("星标").tag("starred")
                Text("待办").tag("tasks")
            }.labelsHidden().pickerStyle(.segmented).padding(.horizontal, 14).padding(.vertical, 12)
            if summary.unreadable > 0 && (!model.query.isEmpty || model.filter == "tasks") {
                Label("部分文稿无法搜索", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).padding(.horizontal, 16)
            }
            if model.active {
                Button {
                    model.panelExpanded = true
                    model.onShowRecordingPanel?()
                    model.onChange?()
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(model.activeTitle, systemImage: "record.circle").fontWeight(.medium)
                        Text(model.recordingPresentation.statusText).font(.caption).lineLimit(2)
                    }
                        .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12).background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(.plain).foregroundStyle(.red).padding(.horizontal, 11).accessibilityLabel("打开正在录制的会议")
            }
            meetingList
            if model.libraryReadOnly || model.records.contains(where: { $0.removedAt != nil }) {
                Button(model.libraryReadOnly ? "检查并重建索引…" : "最近移出", systemImage: model.libraryReadOnly ? "externaldrive.badge.exclamationmark" : "tray.and.arrow.down") {
                    manageLibrary = true
                }.buttonStyle(.plain).foregroundStyle(.secondary).padding(14)
            }
            Divider()
            recordingControls
        }.background(MeetingStyle.sidebar)
    }

    private var meetingList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                let records = model.visibleRecords
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(model.pendingRecoveries) { pendingRecoveryRow($0) }
                    ForEach(Array(records.enumerated()), id: \.element.id) { offset, item in
                        if offset == 0 || dayLabel(records[offset-1].date) != dayLabel(item.date) {
                            Text(dayLabel(item.date)).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                                .padding(.top, 10).padding(.bottom, 4).padding(.leading, 13)
                        }
                        meetingRow(item).id(item.id)
                    }
                }.padding(.horizontal, 10).padding(.bottom, 12)
            }
            .onChange(of: model.selectedID) { _, selected in
                if let selected { proxy.scrollTo(selected) }
            }
        }
    }

    private func dayLabel(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "今天" }
        if calendar.isDateInYesterday(date) { return "昨天" }
        if calendar.isDate(date, equalTo: Date(), toGranularity: .weekOfYear) { return "本周早些时候" }
        return date.formatted(.dateTime.year().month())
    }

    private func stateLabel(_ item: RecordingItem) -> String {
        if summary.pending.contains(item.id) { return "待办" }
        if summary.notes.contains(item.id) { return "纪要" }
        if summary.bilingual.contains(item.id) { return "双语" }
        if summary.transcripts.contains(item.id) { return "转写" }
        return ""
    }

    private func meetingRow(_ item: RecordingItem) -> some View {
        let active = model.selectedID == item.id
        let badge = stateLabel(item)
        return Button {
            searchingField = false
            model.select(item.id)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Text(item.title).font(.system(size: 13, weight: active ? .semibold : .medium)).lineLimit(1)
                    Spacer(minLength: 0)
                    if item.starred { Image(systemName: "star.fill").foregroundStyle(.orange).font(.caption) }
                }
                if let hit = hits[item.id], !model.query.isEmpty {
                    Text(hit.section.label + " · " + hit.excerpt).lineLimit(2).font(.callout).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 6) {
                        Text(item.date, format: .dateTime.month().day().hour().minute())
                        Text("·")
                        Text(recordingTime(item.snapshot.elapsedSeconds)).monospacedDigit()
                        Spacer(minLength: 0)
                        if !badge.isEmpty {
                            Text(badge).fontWeight(.medium).fixedSize()
                                .foregroundStyle(summary.pending.contains(item.id) ? MeetingStyle.accent : Color.secondary)
                        }
                    }.font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 13).padding(.vertical, 11).contentShape(Rectangle())
            .background(active ? MeetingStyle.selection : .clear, in: RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .leading) {
                if active { Capsule().fill(MeetingStyle.accent).frame(width: 3, height: 27) }
            }
        }.buttonStyle(.plain).accessibilityLabel(item.title).accessibilityValue(badge).accessibilityAddTraits(active ? .isSelected : [])
            .help(item.title)
            .contextMenu {
                Button(item.starred ? "取消星标" : "添加星标") { model.toggleStar(item.id) }.disabled(model.libraryReadOnly)
                Button("在 Finder 中显示") { model.reveal(item) }
                Divider()
                Button("移出资料库") { model.moveFromLibrary(item) }.disabled(model.libraryReadOnly)
            }
    }

    private var recordingControls: some View {
        let action = model.primaryRecordAction
        return HStack(spacing: 10) {
            Button {
                switch action {
                case .start: preflight = true
                case .showPanel:
                    model.panelExpanded = true
                    model.onShowRecordingPanel?()
                    model.onChange?()
                case .busy: break
                }
            } label: {
                HStack(spacing: 9) {
                    if action.isBusy { ProgressView().controlSize(.small) }
                    else { Image(systemName: action.canStart ? "record.circle.fill" : "pip").font(.system(size: 16)) }
                    Text(action.libraryButtonTitle).fontWeight(.semibold)
                }.frame(maxWidth: .infinity).frame(height: 36)
                    .foregroundStyle(action.isBusy ? Color.secondary : .white)
                    .background(action.isBusy ? Color.secondary.opacity(0.10) : MeetingStyle.record, in: RoundedRectangle(cornerRadius: 9))
            }.buttonStyle(.plain).disabled(action.isBusy)
            Button { model.onOpenSettings?() } label: {
                Image(systemName: "gearshape").font(.system(size: 17)).frame(width: 28, height: 32)
            }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("设置").help("设置  ⌘,")
        }.padding(.horizontal, 15).frame(height: 69)
    }

    @ViewBuilder
    private func pendingRecoveryRow(_ item: PendingRecovery) -> some View {
        switch item.status {
        case .queued, .recovering, .waitingForRecordingToFinish:
            let subtitle: String = {
                switch item.status {
                case .recovering: return "后台自动恢复中 · \(recordingTime(item.committedSeconds))"
                case .waitingForRecordingToFinish: return "录音结束后自动恢复 · \(recordingTime(item.committedSeconds))"
                case .queued: return "等待自动恢复 · \(recordingTime(item.committedSeconds))"
                case .failed: return ""
                }
            }()
            HStack(spacing: 10) {
                ProgressView().controlSize(.small).scaleEffect(0.72).frame(width: 29, height: 31)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Text(subtitle).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 11)
            .background(Color.accentColor.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(item.title)，\(subtitle)")
        case .failed(let message):
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(.orange)
                    Text(item.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Spacer(minLength: 0)
                    if item.committedSeconds > 0 {
                        Text(recordingTime(item.committedSeconds)).font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Text("自动恢复失败：\(message)").font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(3)
                HStack(spacing: 8) {
                    Button("重试") { model.retryRecovery(item.id) }
                        .buttonStyle(.bordered).controlSize(.mini)
                    Button("在 Finder 中显示") { model.revealRecovery(path: item.recoveryPath) }
                        .buttonStyle(.plain).foregroundStyle(.blue)
                    Spacer(minLength: 0)
                    Button("忽略") { model.dismissRecovery(item.id) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }.font(.system(size: 10))
            }
            .padding(10)
            .background(Color.orange.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.orange.opacity(0.24), lineWidth: 0.7))
        }
    }
}

extension Notification.Name {
    static let prepareMeetingRecording = Notification.Name("MeetingTape.prepareMeetingRecording")
    static let focusMeetingSearch = Notification.Name("MeetingTape.focusMeetingSearch")
}

private struct LibraryKeys: NSViewRepresentable {
    let model: AppModel
    func makeNSView(context: Context) -> Monitor { Monitor(model) }
    func updateNSView(_ nsView: Monitor, context: Context) {}
    static func dismantleNSView(_ nsView: Monitor, coordinator: ()) { nsView.stop() }

    final class Monitor: NSView {
        private var handler: Any?
        init(_ model: AppModel) {
            super.init(frame: .zero)
            handler = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak model] e in
                guard let window = self?.window, e.window === window, window.isKeyWindow, window.attachedSheet == nil,
                      let model, !model.showingOnboarding,
                      !(window.firstResponder is NSTextView), !(window.firstResponder is NSControl),
                      e.modifierFlags.intersection([.control, .command, .option, .shift]).isEmpty else { return e }
                switch e.keyCode {
                case 125: model.stepSelection(1)
                case 126: model.stepSelection(-1)
                case 49 where !e.isARepeat: model.togglePlayback()
                default: return e
                }
                return nil
            }
        }
        required init?(coder: NSCoder) { nil }
        func stop() { if let handler { NSEvent.removeMonitor(handler); self.handler = nil } }
    }
}
