import SwiftUI
import MeetingTapeTranscription

struct LibraryView: View {
    @Bindable var model: AppModel
    var updater: AppUpdater

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 258)
            Divider()
            VStack(spacing: 0) {
                toolbar
                Divider()
                if let alert = model.interruptedAlert {
                    interruptedBanner(alert)
                    Divider()
                }
                if model.showingOnboarding {
                    OnboardingView(model: model, updater: updater)
                } else if let item = model.selected {
                    RecordingDetail(model: model, item: item).id(item.id)
                } else {
                    Spacer()
                    Image(systemName: "waveform").font(.system(size: 42, weight: .ultraLight)).foregroundStyle(.tertiary)
                    Text(model.records.isEmpty ? "还没有录音" : "选择一段录音").font(.system(size: 18, weight: .medium)).padding(.top, 12)
                    Spacer()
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
            }.background(Color(nsColor: .textBackgroundColor))
        }
        .frame(minWidth: 800, minHeight: 540)
        .environment(model.transcription)
    }

    private var toolbar: some View {
        let action = model.primaryRecordAction
        return HStack {
            Text("资料库").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            Spacer()
            if case .showPanel(let elapsed) = action {
                Circle().fill(.red.opacity(0.75)).frame(width: 5, height: 5)
                Text(recordingTime(elapsed)).monospacedDigit().font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Button {
                switch action {
                case .start:
                    model.start()
                case .showPanel:
                    model.panelExpanded = true; model.onShowRecordingPanel?(); model.onChange?()
                case .busy:
                    break
                }
            } label: {
                HStack(spacing: 7) {
                    switch action {
                    case .start:
                        Image(systemName: "record.circle")
                    case .showPanel:
                        Image(systemName: "pip")
                    case .busy:
                        ProgressView().controlSize(.small).scaleEffect(0.7).accessibilityHidden(true)
                    }
                    Text(action.libraryButtonTitle)
                }
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 13).padding(.vertical, 8)
                .background(toolbarButtonBackground(for: action))
                .foregroundStyle(toolbarButtonForeground(for: action))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .opacity(action.isBusy ? 0.6 : 1)
            }
            .buttonStyle(.plain)
            .disabled(action.isBusy)
            .accessibilityLabel(action.libraryButtonTitle)
            Button { model.onOpenSettings?() } label: { Image(systemName: "slider.horizontal.3").frame(width: 28, height: 30) }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("设置")
        }.padding(.horizontal, 24).frame(height: 58)
    }

    private func toolbarButtonBackground(for action: PrimaryRecordAction) -> Color {
        switch action {
        case .start: return Color.accentColor
        case .showPanel: return Color.primary.opacity(0.05)
        case .busy: return Color.primary.opacity(0.08)
        }
    }

    private func toolbarButtonForeground(for action: PrimaryRecordAction) -> Color {
        switch action {
        case .start: return .white
        case .showPanel: return .primary
        case .busy: return .secondary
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
            Text("MeetingTape").font(.system(size: 15, weight: .semibold)).padding(.top, 24).padding(.horizontal, 23)
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                TextField("搜索录音", text: $model.query).textFieldStyle(.plain).font(.system(size: 12)).accessibilityLabel("搜索录音")
            }.padding(9).background(.background.opacity(0.9), in: RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).stroke(.primary.opacity(0.04))).padding(17)
            VStack(spacing: 3) {
                filterButton("all", "所有录音", "tray.full")
                filterButton("starred", "已标记", "star")
                filterButton("today", "今天", "calendar")
            }.padding(.horizontal, 12).padding(.bottom, 15)
            Divider()
            if model.active {
                Button { model.panelExpanded = true; model.onShowRecordingPanel?(); model.onChange?() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "waveform").foregroundStyle(.red.opacity(0.75))
                        VStack(alignment: .leading, spacing: 5) {
                            Text(model.activeTitle).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            Text(model.statusText).font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }.padding(13).background(Color.red.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(.plain).padding(.horizontal, 10).padding(.top, 10).accessibilityLabel("显示正在录制的录音")
            }
            ScrollView {
                let visibleRecords = model.visibleRecords
                LazyVStack(spacing: 3) {
                    ForEach(model.pendingRecoveries) { pending in
                        pendingRecoveryRow(pending)
                    }
                    ForEach(visibleRecords) { item in
                        Button { model.select(item.id) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "waveform").font(.system(size: 14)).foregroundStyle(.blue.opacity(0.65)).frame(width: 29, height: 31).background(Color.blue.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(item.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                    HStack(spacing: 6) {
                                        Text(item.date, format: .dateTime.month().day())
                                        Text("·")
                                        Text(recordingTime(item.snapshot.elapsedSeconds))
                                    }.font(.system(size: 10)).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                if item.starred { Image(systemName: "star.fill").font(.system(size: 9)).foregroundStyle(.orange.opacity(0.65)) }
                            }.padding(.horizontal, 10).padding(.vertical, 12).contentShape(Rectangle())
                                .background(model.selectedID == item.id ? Color.accentColor.opacity(0.11) : .clear, in: RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(.plain).accessibilityLabel(item.title)
                    }
                    if visibleRecords.isEmpty, !model.records.isEmpty { Text("没有找到录音").font(.system(size: 11)).foregroundStyle(.tertiary).padding(.top, 35) }
                }.padding(9)
            }
            Divider()
            Button { model.chooseDirectory() } label: {
                HStack(spacing: 8) { Image(systemName: "folder"); Text(URL(fileURLWithPath: model.outputDirectory).lastPathComponent).lineLimit(1); Spacer(); Image(systemName: "chevron.up.chevron.down").font(.system(size: 8)) }.font(.system(size: 11)).foregroundStyle(.secondary).padding(17)
            }.buttonStyle(.plain).disabled(model.active || model.operation != nil).accessibilityLabel("选择录音保存位置")
        }.background(Color(nsColor: .controlBackgroundColor).opacity(0.75))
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

    private func filterButton(_ key: String, _ title: String, _ symbol: String) -> some View {
        Button { model.filter = key } label: {
            HStack(spacing: 11) { Image(systemName: symbol).frame(width: 17); Text(title); Spacer() }.font(.system(size: 12, weight: model.filter == key ? .medium : .regular)).padding(.horizontal, 12).padding(.vertical, 9)
                .foregroundStyle(model.filter == key ? Color.accentColor : .secondary)
                .background(model.filter == key ? Color.accentColor.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain)
    }
}

private struct RecordingDetail: View {
    var model: AppModel
    private var captions: LiveCaptionModel
    let item: RecordingItem
    @State private var editedTitle = ""
    @State private var liveArchive: LiveCaptionArchive?
    @State private var liveArchiveError: String?
    @FocusState private var editing: Bool

    init(model: AppModel, item: RecordingItem) {
        self.model = model; self.item = item; captions = model.liveCaptions
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 25) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("录音标题", text: $editedTitle).font(.system(size: 24, weight: .semibold)).textFieldStyle(.plain).focused($editing).onSubmit { commitTitle() }.disabled(model.libraryReadOnly).accessibilityLabel("录音标题")
                        Text(item.date.formatted(date: .abbreviated, time: .shortened) + "  ·  " + recordingTime(item.snapshot.elapsedSeconds)).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { model.toggleStar(item.id) } label: { Image(systemName: item.starred ? "star.fill" : "star").foregroundStyle(item.starred ? .orange.opacity(0.75) : .secondary).frame(width: 30, height: 30) }.buttonStyle(.plain).disabled(model.libraryReadOnly).accessibilityLabel(item.starred ? "取消标记" : "标记录音")
                }
                let detail = model.detailState.entry(for: item.id)
                let playbackBusy = model.isRecordingActive || model.operation != nil
                WaveformPanelView(
                    playback: model.playback,
                    item: item,
                    playbackDisabled: !item.exists || playbackBusy,
                    onTogglePlayback: { model.togglePlayback() },
                    onSeek: { model.seek($0) }
                )
                MeetingMinutesView(model: model, item: item, detail: detail)
                if let liveArchive {
                    LiveCaptionArchiveView(
                        captions: captions,
                        detail: detail,
                        item: item,
                        archive: liveArchive,
                        recordingActive: model.isRecordingActive,
                        playbackDisabled: playbackBusy,
                        onPlaySegment: { model.playSegment($0) }
                    )
                }
                if let liveArchive { CaptionStatisticsView(archive: liveArchive) }
                if let liveArchiveError { Text(liveArchiveError).font(.system(size: 11)).foregroundStyle(.orange) }
                TranscriptSection(
                    item: item,
                    detail: detail,
                    recordingActive: model.isRecordingActive,
                    playbackDisabled: playbackBusy,
                    onPlaySegment: { model.playSegment($0) }
                )
                HStack(alignment: .top, spacing: 35) {
                    VStack(alignment: .leading, spacing: 15) {
                        Text("录音来源").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                        sourceRow("系统音频", "左声道", "speaker.wave.2", .blue)
                        sourceRow("麦克风", "右声道", "mic", .teal)
                    }
                    Spacer()
                    VStack(alignment: .leading, spacing: 15) {
                        Text("保存位置").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                        Button { model.reveal(item) } label: { Label(item.url.deletingLastPathComponent().lastPathComponent, systemImage: "folder").font(.system(size: 12)) }.buttonStyle(.plain).foregroundStyle(.secondary)
                        if item.snapshot.rawOutputPath != nil { Text("已保留原始麦克风").font(.system(size: 10)).foregroundStyle(.secondary) }
                    }
                }
                if !item.snapshot.degradedIntervals.isEmpty || !item.snapshot.interruptions.isEmpty || item.snapshot.recoveryNote != nil {
                    DisclosureGroup("录音状态记录") {
                        VStack(alignment: .leading, spacing: 8) {
                            if item.snapshot.recoveryNote != nil { Text("此录音从最后一次安全保存的位置恢复，此后的音频可能缺失。") }
                            ForEach(Array(item.snapshot.interruptions.enumerated()), id: \.offset) { _, interval in Text("\(recordingTime(interval.startSeconds))–\(recordingTime(interval.endSeconds))  \(interval.source == .system ? "系统音频" : interval.source == .microphone ? "麦克风音频" : "音源")中断") }
                            ForEach(Array(item.snapshot.degradedIntervals.enumerated()), id: \.offset) { _, interval in Text("\(recordingTime(interval.startSeconds))–\(recordingTime(interval.endSeconds))  麦克风使用原始音频") }
                        }.font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                    }.font(.system(size: 11)).foregroundStyle(.secondary)
                }
                HStack {
                    Text(item.exists ? "双声道 AAC · 48 kHz" : "文件已移动或丢失").font(.system(size: 10)).foregroundStyle(.tertiary)
                    Spacer()
                    Button("在 Finder 中显示") { model.reveal(item) }.font(.system(size: 11)).buttonStyle(.plain).foregroundStyle(.blue)
                }
            }.padding(31)
        }.onAppear { editedTitle = item.title }.onChange(of: editing) { _, focused in if !focused { commitTitle() } }
            .task(id: "\(item.snapshot.sessionID)-\(captions.archiveRevision)") {
                do { liveArchive = try await captions.store.load(item.snapshot.sessionID); liveArchiveError = nil }
                catch { liveArchiveError = "实时字幕无法读取：\(error.localizedDescription)" }
            }
    }

    private func commitTitle() { if editedTitle != item.title { model.rename(item.id, to: editedTitle) } }

    private func sourceRow(_ title: String, _ description: String, _ symbol: String, _ color: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(color.opacity(0.7)).frame(width: 30, height: 32).background(color.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 5) { Text(title).font(.system(size: 12)); Text(description).font(.system(size: 10)).foregroundStyle(.tertiary) }
        }
    }
}

private struct WaveformPanelView: View {
    var playback: PlaybackState
    let item: RecordingItem
    let playbackDisabled: Bool
    let onTogglePlayback: () -> Void
    let onSeek: (Double) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Label("系统音频", systemImage: "circle.fill").foregroundStyle(.blue.opacity(0.6))
                Label("麦克风", systemImage: "circle.fill").foregroundStyle(.teal.opacity(0.65))
                Spacer()
            }.font(.system(size: 9)).padding(16)
            Divider().opacity(0.45)
            VStack(spacing: 16) {
                RecordedWave(levels: playback.waveform.system, color: .blue.opacity(0.45)).frame(height: 48)
                RecordedWave(levels: playback.waveform.microphone, color: .teal.opacity(0.5)).frame(height: 48)
                HStack { Text("00:00"); Spacer(); Text(recordingTime(item.snapshot.elapsedSeconds / 2)); Spacer(); Text(recordingTime(item.snapshot.elapsedSeconds)) }.font(.system(size: 9, design: .monospaced)).foregroundStyle(.tertiary)
            }.padding(18)
            Divider().opacity(0.45)
            HStack(spacing: 12) {
                Button { onTogglePlayback() } label: { Image(systemName: playback.playing ? "pause.fill" : "play.fill").font(.system(size: 13)).foregroundStyle(.white).frame(width: 33, height: 33).background(Color.accentColor, in: Circle()) }.buttonStyle(.plain).disabled(!playback.playing && playbackDisabled).accessibilityLabel(playback.playing ? "暂停播放" : "播放录音")
                Text(recordingTime(playback.seconds)).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).frame(width: 42)
                Slider(value: Binding(get: { playback.seconds }, set: { onSeek($0) }), in: 0...max(playback.duration, 1)).controlSize(.mini).disabled(playback.duration == 0).accessibilityLabel("播放进度")
                Text(recordingTime(playback.duration > 0 ? playback.duration : item.snapshot.elapsedSeconds)).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }.padding(15)
        }.background(Color.blue.opacity(0.022), in: RoundedRectangle(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.045)))
    }
}

struct RecordedWave: View {
    let levels: [Double]
    let color: Color
    var body: some View {
        Canvas { context, size in
            guard !levels.isEmpty else { return }
            let step = size.width / Double(levels.count)
            for (index, level) in levels.enumerated() {
                let height = max(2, meterHeight(level) * size.height)
                let rect = CGRect(x: Double(index) * step, y: (size.height - height) / 2, width: max(1, step - 1.5), height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(color))
            }
        }.accessibilityLabel("录音波形")
    }
}
