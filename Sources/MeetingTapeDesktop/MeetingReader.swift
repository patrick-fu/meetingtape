import SwiftUI
import MeetingTapeTranscription

struct MeetingReader: View {
    let model: AppModel
    let item: RecordingItem
    let place: ReadingHistory.Place
    let hasMinutes: Bool
    let match: ReviewSection?
    @Binding var collapsed: Bool
    @AppStorage(SettingsTextSize.bodyKey) private var textSize = SettingsTextSize.standard
    @State private var repair: MeetingSetupRepair?
    @State private var setupTask: String?
    @State private var chosen: ReviewSection?
    @State private var editedTitle = ""
    @State private var editingTitle = false
    @State private var fullTitle = false
    @FocusState private var titleFocused: Bool
    @State private var live: LiveCaptionArchive?
    @State private var liveError: String?
    @State private var citation: TranscriptCitation?
    @State private var exporting = false
    @State private var showingInfo = false
    @State private var maintenance = false

    private var session: String { item.snapshot.sessionID }
    private var section: ReviewSection {
        if let chosen { return chosen }
        if let match, !model.query.isEmpty, !item.title.localizedCaseInsensitiveContains(model.query) { return match }
        if let restored = place.section { return restored }
        if hasMinutes { return .minutes }
        if model.transcription.task(for: item) != nil { return .transcript }
        return live?.segments.isEmpty == false ? .captions : .minutes
    }

    var body: some View {
        let detail = model.detailState.entry(for: item.reviewID)
        let token = model.selectionToken
        let current = section
        let blocked = model.isRecordingActive || model.operation != nil
        VStack(spacing: 0) {
            tools(detail, current)
            Divider()
            if let citation {
                HStack(spacing: 12) {
                    Button("返回纪要", systemImage: "chevron.left") { navigate(.minutes) }
                        .buttonStyle(.plain).foregroundStyle(MeetingStyle.accent)
                    Text("引用原文 · " + recordingTime(citation.start)).foregroundStyle(.secondary)
                    Spacer()
                }.padding(.horizontal, 24).frame(height: 36).background(MeetingStyle.selection)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        heading
                        if !item.exists {
                            HStack {
                                Label("找不到录音文件，仍可查看文稿。", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                                Spacer()
                                Button("重新关联…") { model.chooseReplacement(for: item) }.disabled(model.libraryReadOnly)
                            }
                        }
                        switch current {
                        case .minutes:
                            MeetingMinutesView(model: model, item: item, detail: detail) { quote in
                                guard token == model.selectionToken, quote.belongs(to: session) else { return }
                                model.locateSegment(quote.start, selectionToken: token)
                                navigate(quote.versionID.hasPrefix("live") ? .captions : .transcript, quote: quote)
                            }
                        case .transcript:
                            TranscriptSection(
                                item: item, detail: detail, recordingActive: model.isRecordingActive,
                                playbackDisabled: blocked,
                                onPlaySegment: { model.playSegment($0, selectionToken: token) },
                                citation: citation,
                                onSetup: { model.settingsSection = .post; model.onOpenSettings?() },
                                onRepair: { issue in
                                    setupTask = model.transcription.task(for: item)?.id
                                    repair = issue
                                }
                            )
                        case .captions:
                            if let live {
                                LiveCaptionArchiveView(
                                    captions: model.liveCaptions, detail: detail, item: item, archive: live,
                                    recordingActive: model.isRecordingActive, playbackDisabled: blocked,
                                    onPlaySegment: { model.playSegment($0, selectionToken: token) }, citation: citation
                                )
                            } else {
                                if let citation {
                                    TranscriptReaderFrozenQuote(citation: citation, playbackDisabled: blocked || !item.exists,
                                        onPlay: { model.playSegment($0, selectionToken: token) },
                                        onDismiss: { navigate(.captions) })
                                }
                                ContentUnavailableView {
                                    Label("暂无实时字幕", systemImage: "captions.bubble")
                                } description: {
                                    Text(liveError ?? "下次录音前可以开启实时字幕，也可以查看本次录音的转写。")
                                } actions: {
                                    Button("查看转写") { navigate(.transcript) }
                                    Button("字幕设置") { model.settingsSection = .captions; model.onOpenSettings?() }
                                }
                            }
                        }
                    }.font(.system(size: 15 + textSize.increase)).padding(.horizontal, 32).padding(.top, 25).padding(.bottom, 40)
                        .frame(maxWidth: 940, alignment: .leading).frame(maxWidth: .infinity)
                        .background(ScrollBookmark(place: place, section: current, restore: citation == nil))
                }.transcriptReaderScrollProxy(proxy)
            }.id(current)
            Divider()
            ReviewTransport(model: model, item: item, token: token, enabled: !blocked && item.exists)
        }
        .task(id: model.liveCaptions.archiveRevision) {
            do {
                let archive = try await model.liveCaptions.store.load(session)
                guard !Task.isCancelled, model.selectionToken == token else { return }
                live = archive
                liveError = nil
            } catch { if !Task.isCancelled { liveError = error.localizedDescription } }
        }
        .sheet(item: $repair) { issue in
            MeetingSetupSheet(model: model, repair: issue, returnTitle: "返回转写", canReturn: {
                token == model.selectionToken && setupTask == model.transcription.task(for: item)?.id
            })
        }
        .sheet(isPresented: $exporting) {
            MeetingExportSheet(item: item, minutesVersionID: detail.minutesSelectedVersionID.isEmpty ? nil : detail.minutesSelectedVersionID,
                               section: current.rawValue, sourceVersionID: sourceVersion(current, detail: detail))
        }
        .sheet(isPresented: $maintenance) { LibraryMaintenanceView(model: model) }
        .sheet(isPresented: $showingInfo) { recordingInfo }
    }

    private func sourceVersion(_ section: ReviewSection, detail: DetailSessionEntry) -> String? {
        if section == .captions { return detail.liveArchiveVersionID == "live" ? "live" : "live:" + detail.liveArchiveVersionID }
        guard section == .transcript else { return nil }
        if let citation { return citation.versionID }
        guard let task = model.transcription.task(for: item) else { return nil }
        let family = detail.lastTranscriptTaskID == task.id ? detail.readingModel ?? task.primaryModel : task.primaryModel
        return task.id + ":" + family.rawValue
    }

    private func navigate(_ next: ReviewSection, quote: TranscriptCitation? = nil) {
        citation = quote
        chosen = next
        place.section = next
    }

    private func tools(_ detail: DetailSessionEntry, _ current: ReviewSection) -> some View {
        HStack(spacing: 6) {
            if collapsed {
                Button { collapsed = false } label: { Image(systemName: "sidebar.left") }.accessibilityLabel("显示侧栏")
            }
            Picker("会议内容", selection: Binding(get: { current }, set: { navigate($0) })) {
                ForEach(ReviewSection.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 239)
            Spacer(minLength: 1)
            Button { model.toggleStar(item.id) } label: {
                Image(systemName: item.starred ? "star.fill" : "star").foregroundStyle(item.starred ? Color.orange : Color.secondary)
            }.accessibilityLabel(item.starred ? "取消星标" : "添加星标").disabled(model.libraryReadOnly)
            Button {
                navigate(.minutes)
                detail.minutesEditRequest = UUID()
            } label: { Image(systemName: "square.and.pencil") }
                .help("编辑纪要").accessibilityLabel("编辑纪要").disabled(!hasMinutes || detail.minutesEditing)
            Button { exporting = true } label: {
                Label("导出", systemImage: "square.and.arrow.up").fixedSize()
            }.accessibilityLabel("导出会议").keyboardShortcut("e", modifiers: .command)
            Menu {
                Button("重命名…") { beginRename() }.disabled(model.libraryReadOnly)
                Button("录音信息…") { showingInfo = true }
                Button("在 Finder 中显示") { model.reveal(item) }.disabled(!item.exists)
                Button("选择录音保存位置…") { model.chooseDirectory() }.disabled(model.active || model.operation != nil)
                Button("资料库恢复与最近移出…") { maintenance = true }
                Divider()
                Button("移出资料库") { model.moveFromLibrary(item) }.disabled(model.libraryReadOnly)
                if collapsed {
                    Divider()
                    Button("设置…") { model.onOpenSettings?() }
                }
            } label: { Image(systemName: "ellipsis").frame(width: 20) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多会议操作").accessibilityIdentifier("meeting.actions")
        }.buttonStyle(QuietButton()).font(.system(size: 13)).frame(height: 56).padding(.horizontal, 22)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 11) {
            if editingTitle {
                TextField("会议标题", text: $editedTitle)
                    .textFieldStyle(.plain).focused($titleFocused)
                    .onSubmit { finishRename(save: true) }
                    .onExitCommand { finishRename(save: false) }
                    .onChange(of: titleFocused) { _, value in if !value { finishRename(save: true) } }
                    .task {
                        await Task.yield()
                        if !Task.isCancelled && editingTitle { titleFocused = true }
                    }
                    .font(.system(size: 25, weight: .bold))
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if fullTitle {
                        titleText
                        disclosure
                    } else {
                        ViewThatFits(in: .vertical) {
                            titleText
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                titleText.lineLimit(2)
                                disclosure
                            }
                        }.frame(maxHeight: 66)
                    }
                    Button { beginRename() } label: { Image(systemName: "pencil").font(.system(size: 14)) }
                        .buttonStyle(QuietButton()).foregroundStyle(.secondary).accessibilityLabel("重命名会议")
                        .keyboardShortcut("r", modifiers: .command).help("重命名会议  ⌘R")
                        .disabled(model.libraryReadOnly)
                }
            }
            HStack(spacing: 15) {
                Label(item.date.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                Label(recordingTime(item.snapshot.elapsedSeconds), systemImage: "clock")
                Label("双轨录音", systemImage: "waveform")
            }.foregroundStyle(.secondary).font(.system(size: 12))
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleText: some View {
        Text(item.title).font(.system(size: 25, weight: .semibold))
            .fixedSize(horizontal: false, vertical: true)
            .onTapGesture(count: 2) { beginRename() }.help(item.title + " · 双击重命名")
            .accessibilityAddTraits(.isHeader)
            .accessibilityAction(named: "重命名") { beginRename() }
    }

    private var disclosure: some View {
        Button { fullTitle.toggle() } label: {
            Image(systemName: fullTitle ? "chevron.up" : "chevron.down")
        }.buttonStyle(QuietButton()).accessibilityLabel(fullTitle ? "收起标题" : "展开标题")
    }

    private func beginRename() {
        guard !model.libraryReadOnly else { return }
        editedTitle = item.title
        editingTitle = true
    }

    private func finishRename(save: Bool) {
        guard editingTitle else { return }
        editingTitle = false
        if save, model.selectedID == item.id, editedTitle != item.title { model.rename(item.id, to: editedTitle) }
    }

    private var recordingInfo: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(item.title).font(.title2.bold())
            Text("双声道 AAC · 48 kHz").foregroundStyle(.secondary)
            Label("左声道 · 系统音频", systemImage: "speaker.wave.2")
            Label("右声道 · 麦克风", systemImage: "mic")
            if item.snapshot.rawOutputPath != nil { Text("已保留原始麦克风音频") }
            if item.snapshot.recoveryNote != nil { Text("此录音已恢复，最后一次保存后的音频可能缺失。") }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(item.snapshot.interruptions.enumerated()), id: \.offset) { _, interval in
                        Text("\(recordingTime(interval.startSeconds))–\(recordingTime(interval.endSeconds))  \(interval.source == .system ? "系统音频" : interval.source == .microphone ? "麦克风" : "音源")中断")
                    }
                    ForEach(Array(item.snapshot.degradedIntervals.enumerated()), id: \.offset) { _, interval in
                        Text("\(recordingTime(interval.startSeconds))–\(recordingTime(interval.endSeconds))  麦克风使用原始音频")
                    }
                    Text(item.id).textSelection(.enabled).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 115)
            HStack {
                Button("在 Finder 中显示") { model.reveal(item) }.disabled(!item.exists)
                Spacer()
                Button("完成") { showingInfo = false }.keyboardShortcut(.defaultAction)
            }
        }.padding(26).frame(width: 450)
    }
}
