import AppKit
import SwiftUI
import MeetingTapeTranscription

final class RecordingPanel: NSPanel, NSWindowDelegate {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    static let compactWidth: CGFloat = 356
    fileprivate static let expandedWidth: CGFloat = 460
    fileprivate static let expandedHeight: CGFloat = 416
    private var currentDisplayID: String?
    private var restoringPosition = false

    init(model: AppModel) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.compactWidth, height: 54), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "MeetingTape 录音悬浮窗"
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false; isFloatingPanel = true; becomesKeyOnlyIfNeeded = true
        isOpaque = false; backgroundColor = .clear; hasShadow = true
        isMovableByWindowBackground = true; isReleasedWhenClosed = false
        animationBehavior = .utilityWindow
        contentView = PanelHostingView(rootView: RecordingPanelView(model: model, captions: model.liveCaptions))
        setPinned(model.panelPinned)
        delegate = self
        restorePosition()
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func windowDidMove(_ notification: Notification) {
        if NSEvent.pressedMouseButtons != 0 { savePosition() }
    }

    fileprivate func savePosition() {
        guard !restoringPosition, let screen else { return }
        let id = displayID(screen)
        var positions = UserDefaults.standard.dictionary(forKey: "recordingPanelPositions") as? [String: [String: Double]] ?? [:]
        positions[id] = ["right": screen.visibleFrame.maxX - frame.maxX, "top": screen.visibleFrame.maxY - frame.maxY]
        UserDefaults.standard.set(positions, forKey: "recordingPanelPositions")
        UserDefaults.standard.set(id, forKey: "recordingPanelScreen")
        currentDisplayID = id
    }

    @objc private func screenParametersChanged() {
        restorePosition()
    }

    private func displayID(_ screen: NSScreen) -> String {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return screen.localizedName
        }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue(),
              let identifier = CFUUIDCreateString(nil, uuid) else { return number.stringValue }
        return identifier as String
    }

    private func restorePosition() {
        let preferred = currentDisplayID ?? UserDefaults.standard.string(forKey: "recordingPanelScreen")
        guard let target = NSScreen.screens.first(where: { displayID($0) == preferred }) ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let id = displayID(target)
        let positions = UserDefaults.standard.dictionary(forKey: "recordingPanelPositions") as? [String: [String: Double]]
        let saved = positions?[id]
        let right = saved?["right"].flatMap { $0.isFinite ? $0 : nil } ?? 32
        let top = saved?["top"].flatMap { $0.isFinite ? $0 : nil } ?? 32
        let origin = NSPoint(x: target.visibleFrame.maxX - frame.width - right,
                             y: target.visibleFrame.maxY - frame.height - top)
        restoringPosition = true
        setFrameOrigin(Self.confinedOrigin(origin, size: frame.size, visibleFrame: target.visibleFrame))
        restoringPosition = false
        currentDisplayID = id
        UserDefaults.standard.set(id, forKey: "recordingPanelScreen")
    }

    static func confinedOrigin(_ origin: NSPoint, size: NSSize, visibleFrame: NSRect) -> NSPoint {
        NSPoint(x: max(visibleFrame.minX + 10, min(origin.x, visibleFrame.maxX - size.width - 10)),
                y: max(visibleFrame.minY + 10, min(origin.y, visibleFrame.maxY - size.height - 10)))
    }

    func setPinned(_ pinned: Bool) {
        let target: NSWindow.Level = pinned ? .floating : .normal
        guard level != target || isFloatingPanel != pinned else { return }
        level = target; isFloatingPanel = pinned
        collectionBehavior = pinned ? [.canJoinAllSpaces, .fullScreenAuxiliary] : []
        if pinned && isVisible { orderFrontRegardless() }
    }

    func resize(expanded: Bool, compactHeight: CGFloat) {
        let size = NSSize(width: expanded ? Self.expandedWidth : Self.compactWidth,
                          height: expanded ? Self.expandedHeight : compactHeight)
        guard frame.size != size else { return }
        let origin = NSPoint(x: frame.maxX - size.width, y: frame.maxY - size.height)
        let visible = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? frame
        restoringPosition = true
        setFrame(NSRect(origin: Self.confinedOrigin(origin, size: size, visibleFrame: visible), size: size), display: true, animate: false)
        restoringPosition = false
    }
}

private final class PanelHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct PanelDragRegion: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            guard let panel = window as? RecordingPanel else { return }
            let origin = panel.frame.origin
            panel.performDrag(with: event)
            if panel.frame.origin != origin { panel.savePosition() }
        }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}
}

private struct RecordingPanelView: View {
    @Bindable var model: AppModel
    var captions: LiveCaptionModel
    @State private var following = true
    @State private var hasNewCaptions = false
    @AppStorage(SettingsTextSize.captionsKey) private var captionSize = SettingsTextSize.standard

    var body: some View {
        let presentation = model.recordingPresentation
        let expanded = presentation.panelExpanded
        Group {
            if let recovery = presentation.recovery {
                interruptedFailure(recovery)
            } else if expanded {
                expandedPanel(presentation)
            } else {
                compactPanel(presentation)
            }
        }
        .tint(MeetingStyle.accent)
        .onChange(of: captionSize) { _, _ in model.onChange?() }
        .frame(width: expanded ? RecordingPanel.expandedWidth : RecordingPanel.compactWidth,
               height: expanded ? RecordingPanel.expandedHeight : presentation.compactHeight)
        .background(.background, in: RoundedRectangle(cornerRadius: expanded ? 17 : 14))
        .overlay {
            RoundedRectangle(cornerRadius: expanded ? 17 : 14)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: expanded ? 17 : 14))
    }

    private func compactPanel(_ presentation: RecordingPresentation) -> some View {
        let ownsCaptions = presentation.sessionID != nil && presentation.sessionID == captions.sessionID
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                recordIndicator(presentation, waveWidth: 63)
                Spacer(minLength: 0)
                sourceLabel("系统音频", icon: "display", state: presentation.capture.system, iconOnly: true)
                sourceLabel("麦克风", icon: "mic", state: presentation.capture.microphone, iconOnly: true)
                pinButton
                resizeButton(expanded: true)
                stopButton(presentation, compact: true)
            }.padding(.horizontal, 12).frame(height: !captions.anyEnabled && presentation.issues.isEmpty ? 54 : 46)
            ForEach(presentation.issues) { issue in
                issueRow(issue, presentation: presentation, compact: true) {
                    model.panelExpanded = true
                    model.onChange?()
                }.padding(.horizontal, 10).padding(.bottom, 4).frame(height: 32)
            }
            if ownsCaptions && captions.anyEnabled {
                VStack(alignment: .leading, spacing: 6) {
                    if let latest = captions.latest {
                        Text(latest.source.name).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    if captions.compactShowsOriginal {
                        compactLine(captions.enabled ? captions.currentLine : captions.latest?.text ?? "",
                                    translation: false, sessionID: presentation.sessionID)
                    }
                    if captions.translationEnabled {
                        compactLine(captions.translationLine, translation: true, sessionID: presentation.sessionID)
                    }
                }.padding(.horizontal, 14).padding(.top, 3)
            }
            Spacer(minLength: 0)
        }
    }

    private func compactLine(_ text: String, translation: Bool, sessionID: String?) -> some View {
        CompactCaptionLine(text: text, translation: translation, size: captionSize,
                           pending: captions.latest?.translation?.state == .pending)
            .background(alignment: .topLeading) {
                if let sessionID, let segment = captions.latest,
                   translation ? (segment.translation?.state == .translated || segment.translation?.state == .sameLanguage) : !segment.text.isEmpty {
                    let token = "\(sessionID):\(segment.id):\(segment.revision):\(translation):\(translation ? segment.translation?.state.rawValue ?? "" : "")"
                    CaptionDisplayAcknowledgement(token: token) { date, uptime in
                        captions.acknowledgeDisplay(segment, sessionID: sessionID, original: !translation, translation: translation, at: date, uptime: uptime)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityHidden(true)
                }
            }
    }

    private func expandedPanel(_ presentation: RecordingPresentation) -> some View {
        let audioOnly = !captions.anyEnabled && presentation.issues.allSatisfy { $0.kind == .capture }
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    TextField("新录音", text: $model.activeTitle)
                        .font(.system(size: 16, weight: .semibold)).textFieldStyle(.plain)
                        .disabled(presentation.busy).accessibilityLabel("正在录制的标题").id(presentation.sessionID)
                    PanelDragRegion().frame(width: 26, height: 28).accessibilityHidden(true)
                    pinButton
                    resizeButton(expanded: false)
                }
                if !audioOnly {
                    HStack(spacing: 13) {
                        recordIndicator(presentation, waveWidth: 90)
                        Spacer(minLength: 0)
                        sources(presentation)
                    }
                }
            }.padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 11)
            if audioOnly {
                audioMonitor(presentation)
            } else {
                Divider()
                transcript(presentation)
            }
            Divider()
            HStack(spacing: 10) {
                Button { captions.setEnabled(!captions.enabled) } label: {
                    Label("原文", systemImage: "captions.bubble")
                }.buttonStyle(QuietButton(selected: captions.enabled)).accessibilityLabel(captions.enabled ? "关闭实时原文" : "开启实时原文")
                Button { captions.setTranslationEnabled(!captions.translationEnabled) } label: {
                    Label("译文", systemImage: "globe")
                }.buttonStyle(QuietButton(selected: captions.translationEnabled)).accessibilityLabel(captions.translationEnabled ? "关闭字幕翻译" : "开启字幕翻译")
                Button {
                    guard let sessionID = presentation.sessionID, model.snapshot?.sessionID == sessionID,
                          captions.sessionID == sessionID else { return }
                    let text = captions.finalText
                    guard !text.isEmpty else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } label: { Image(systemName: "doc.on.doc").frame(width: 26, height: 26) }
                    .buttonStyle(.plain).disabled(presentation.sessionID == nil || captions.sessionID != presentation.sessionID || !captions.hasFinalText)
                    .accessibilityLabel("复制已定稿字幕").help("复制已定稿字幕")
                Button { model.onOpenLibrary?() } label: {
                    Image(systemName: "book").frame(width: 26, height: 26)
                }.buttonStyle(.plain).accessibilityLabel("打开资料库").help("打开资料库")
                Menu {
                    Button("字幕设置") {
                        model.performRecordingIssueAction(.configureCaptions, sessionID: presentation.sessionID)
                    }
                    Button("重连字幕") {
                        model.performRecordingIssueAction(.reconnectCaptions, sessionID: presentation.sessionID)
                    }.disabled(!captions.canRetry)
                } label: {
                    Image(systemName: "ellipsis")
                }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("悬浮窗选项")
                Spacer(minLength: 0)
                stopButton(presentation, compact: false)
            }.font(.system(size: 13)).padding(.horizontal, 14).padding(.vertical, 12)
        }
    }

    private func sources(_ presentation: RecordingPresentation) -> some View {
        Group {
            sourceLabel("系统音频", icon: "display", state: presentation.capture.system)
            sourceLabel("麦克风", icon: "mic", state: presentation.capture.microphone)
        }
    }

    private func audioMonitor(_ presentation: RecordingPresentation) -> some View {
        let interrupted = presentation.capture.bothUnavailable
        return VStack(spacing: 17) {
            HStack(spacing: 7) {
                if !presentation.busy {
                    Circle().fill(presentation.issues.isEmpty ? MeetingStyle.record : Color.orange).frame(width: 8, height: 8)
                }
                Text(presentation.statusText).font(.system(size: 13, weight: .medium))
            }
            Text(recordingTime(presentation.elapsed))
                .font(.system(size: 48, weight: .medium, design: .rounded)).monospacedDigit()
                .accessibilityLabel("录音时长").accessibilityValue(recordingTime(presentation.elapsed))
            if !presentation.busy && !interrupted {
                LiveWave(levels: model.liveLevels)
                    .frame(width: 244, height: 52).accessibilityHidden(true)
            }
            HStack(spacing: 22) { sources(presentation) }
            if let issue = presentation.issues.first {
                Text(issue.detail).font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay { PanelDragRegion().accessibilityHidden(true) }
    }

    private func recordIndicator(_ presentation: RecordingPresentation, waveWidth: CGFloat) -> some View {
        HStack(spacing: 8) {
            Circle().fill(presentation.busy ? Color.secondary : presentation.capture.bothUnavailable ? .orange : MeetingStyle.record).frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(recordingTime(presentation.elapsed)).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            if presentation.busy {
                Text(presentation.statusText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else if !presentation.capture.bothUnavailable {
                LiveWave(levels: Array(model.liveLevels.suffix(12)))
                    .frame(minWidth: 20, idealWidth: waveWidth, maxWidth: waveWidth, minHeight: 16, maxHeight: 16)
                    .layoutPriority(-1)
                    .accessibilityHidden(true)
            }
        }
        .overlay { PanelDragRegion().accessibilityHidden(true) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(presentation.busy ? presentation.statusText : "录音时长")
        .accessibilityValue(recordingTime(presentation.elapsed))
    }

    private func sourceLabel(_ name: String, icon: String, state: CaptureStatus.SourceState, iconOnly: Bool = false) -> some View {
        let color: Color = switch state {
        case .available: MeetingStyle.accent
        case .interrupted: .orange
        default: .secondary
        }
        return HStack(spacing: 4) {
            Image(systemName: icon).foregroundStyle(color)
            if !iconOnly { Text(state == .interrupted ? "\(name)中断" : name).foregroundStyle(.secondary) }
        }.font(.system(size: 12)).accessibilityElement(children: .ignore)
            .accessibilityLabel(name).accessibilityValue(state.label).help("\(name) · \(state.label)")
    }

    private func issueRow(
        _ issue: RecordingPresentation.Issue,
        presentation: RecordingPresentation,
        compact: Bool,
        latest: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                Label(issue.title, systemImage: issue.kind == .capture ? "exclamationmark.triangle.fill" : "captions.bubble")
                    .fontWeight(.semibold).foregroundStyle(issue.kind == .capture ? Color.orange : .primary)
                Spacer(minLength: 4)
                if let action = issue.action {
                    Button(action.label) {
                        if action == .latest { latest() }
                        else { model.performRecordingIssueAction(action, sessionID: presentation.sessionID) }
                    }.buttonStyle(.plain).foregroundStyle(MeetingStyle.accent)
                        .disabled(action == .reconnectCaptions && !captions.canRetry)
                } else if issue.kind == .capture {
                    Text("自动重连中").foregroundStyle(.secondary)
                }
            }
            if !compact && !issue.detail.isEmpty {
                Text(issue.detail).foregroundStyle(.secondary).lineLimit(2).help(issue.detail)
            }
        }.font(.system(size: compact ? 11 : 12))
            .padding(.horizontal, 10).padding(.vertical, compact ? 5 : 6)
            .background(issue.kind == .capture ? Color.orange.opacity(0.13) : Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            .help(issue.detail.isEmpty ? issue.title : issue.detail)
    }

    private enum ScrollTarget: Hashable { case tail }

    private func transcript(_ presentation: RecordingPresentation) -> some View {
        let ownsCaptions = presentation.sessionID != nil && presentation.sessionID == captions.sessionID
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if !presentation.issues.isEmpty {
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(presentation.issues) { issue in
                                issueRow(issue, presentation: presentation, compact: false) { jumpToLatest(proxy) }
                            }
                        }.padding(.horizontal, 12).padding(.vertical, 6)
                    }.frame(height: min(128, CGFloat(presentation.issues.reduce(12) { $0 + ($1.detail.isEmpty ? 32 : 52) })))
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(ownsCaptions ? captions.segments : []) { segment in
                            if captions.enabled && !segment.text.isEmpty || captions.translationEnabled && segment.translation != nil {
                                HStack(alignment: .top, spacing: 9) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(recordingTime(segment.start)).monospacedDigit()
                                        Text(segment.source.name)
                                    }.font(.system(size: 10)).foregroundStyle(.secondary)
                                        .frame(width: 51, alignment: .leading).padding(.top, 3)
                                    CaptionTextView(
                                        segment: segment, showsOriginal: captions.enabled, showsTranslation: captions.translationEnabled,
                                        displaySessionID: presentation.sessionID,
                                        onDisplay: { translation, date, uptime in
                                            guard let sessionID = presentation.sessionID else { return }
                                            captions.acknowledgeDisplay(segment, sessionID: sessionID, original: !translation, translation: translation, at: date, uptime: uptime)
                                        }
                                    ).frame(maxWidth: .infinity, alignment: .leading)
                                }.padding(.vertical, 11)
                                    .id(segment.id)
                            }
                        }
                        if ownsCaptions && captions.anyEnabled {
                            if captions.segments.isEmpty {
                                Text(captions.currentLine).font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 14)
                            }
                        } else if presentation.issues.isEmpty {
                            Text(presentation.statusText).font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 14)
                        }
                        Color.clear.frame(height: 1).id(ScrollTarget.tail)
                    }.padding(.horizontal, 16).padding(.bottom, 8)
                        .background(ScrollReadingObserver(following: $following))
                }
                if !following {
                    Button(hasNewCaptions ? "有新字幕 · 回到最新" : "回到最新") { jumpToLatest(proxy) }
                        .font(.system(size: 11)).buttonStyle(.bordered).padding(.vertical, 4)
                }
            }
            .onChange(of: captions.segments) { _, _ in
                if following { scrollToLatest(proxy) }
                else { hasNewCaptions = true }
            }
            .onChange(of: captions.anyEnabled) { _, _ in if following { scrollToLatest(proxy) } }
            .onChange(of: following) { _, value in if value { hasNewCaptions = false } }
            .onAppear { jumpToLatest(proxy) }
            .onChange(of: presentation.sessionID) { _, _ in jumpToLatest(proxy) }
        }.frame(maxHeight: .infinity)
    }

    private func jumpToLatest(_ proxy: ScrollViewProxy) {
        hasNewCaptions = false
        following = true
        scrollToLatest(proxy)
    }

    private func scrollToLatest(_ proxy: ScrollViewProxy) {
        if let latest = captions.latest,
           captions.enabled && !latest.text.isEmpty || captions.translationEnabled && latest.translation != nil {
            proxy.scrollTo(latest.id, anchor: .bottom)
        } else {
            proxy.scrollTo(ScrollTarget.tail, anchor: .bottom)
        }
    }

    private func interruptedFailure(_ recovery: RecordingPresentation.Recovery) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("录音意外中断", systemImage: "exclamationmark.octagon.fill")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.red)
                PanelDragRegion().frame(maxWidth: .infinity).frame(height: 28).accessibilityHidden(true)
                pinButton
                Button { model.dismissInterruptedAlert() } label: {
                    Image(systemName: "xmark").frame(width: 28, height: 28)
                }.buttonStyle(.plain).accessibilityLabel("关闭中断提示")
            }
            Divider()
            Text("「\(recovery.alert.title)」已停止采集。").font(.system(size: 14, weight: .medium))
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(recovery.alert.reason).foregroundStyle(.secondary).textSelection(.enabled)
                    HStack(spacing: 7) {
                        if recovery.inProgress { ProgressView().controlSize(.small).accessibilityHidden(true) }
                        if recovery.recovered { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                        Text(recovery.detail)
                    }
                    if let note = recovery.alert.cleanupNote {
                        Text(note).foregroundStyle(.orange).textSelection(.enabled)
                    }
                    HStack(spacing: 10) {
                        ForEach(recovery.actions, id: \.self) { action in
                            Button(action.label) {
                                model.performRecordingRecovery(action, sessionID: recovery.alert.sessionID)
                            }.buttonStyle(.bordered)
                        }
                    }
                }.font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Button("重新开始录音") { model.start() }.buttonStyle(.borderedProminent).disabled(!model.canStart)
                Button("打开资料库") { model.onOpenLibrary?() }.buttonStyle(.bordered)
            }
        }.padding(16)
    }

    private var pinButton: some View {
        let title = model.panelPinned ? "取消置顶" : "置顶"
        return Button { model.panelPinned.toggle() } label: {
            Image(systemName: model.panelPinned ? "pin.fill" : "pin").font(.system(size: 12))
                .foregroundStyle(model.panelPinned ? MeetingStyle.accent : .secondary)
                .frame(width: 28, height: 28)
                .background(model.panelPinned ? MeetingStyle.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain).accessibilityLabel(title).help(title)
    }

    private func resizeButton(expanded: Bool) -> some View {
        let title = expanded ? "展开字幕窗" : "收起字幕窗"
        return Button { model.panelExpanded = expanded; model.onChange?() } label: {
            Image(systemName: expanded ? "chevron.down" : "chevron.up").font(.system(size: 11))
                .foregroundStyle(.secondary).frame(width: 28, height: 28)
        }.buttonStyle(.plain).accessibilityLabel(title).help(title)
    }

    private func stopButton(_ presentation: RecordingPresentation, compact: Bool) -> some View {
        Button { Task { await model.stopRecording(sessionID: presentation.sessionID) } } label: {
            HStack(spacing: 6) {
                if presentation.busy && !presentation.canStop {
                    ProgressView().controlSize(.small).scaleEffect(0.65).frame(width: 14, height: 14)
                } else {
                    RoundedRectangle(cornerRadius: 2).fill(.white).frame(width: 9, height: 9)
                    if !compact { Text("停止").font(.system(size: 12, weight: .semibold)) }
                }
            }.frame(minWidth: compact ? 30 : 74, minHeight: compact ? 30 : 32)
                .foregroundStyle(.white)
                .background(presentation.canStop ? MeetingStyle.record : Color.secondary,
                            in: RoundedRectangle(cornerRadius: compact ? 15 : 8))
        }.buttonStyle(.plain).disabled(!presentation.canStop)
            .accessibilityLabel(presentation.canStop ? "停止录音" : presentation.statusText)
            .help(presentation.canStop ? "停止录音并保存" : presentation.statusText)
    }
}

private struct ScrollReadingObserver: NSViewRepresentable {
    @Binding var following: Bool
    final class ObserverView: NSView {
        var changed: ((Bool) -> Void)?
        var isFollowing: (() -> Bool)?
        var monitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            if let clip = enclosingScrollView?.contentView {
                clip.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
                    name: NSView.boundsDidChangeNotification, object: clip)
            }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown]) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, event.window === self.window,
                          let scroll = self.enclosingScrollView else { return }
                    if event.type == .keyDown {
                        guard [115, 116, 119, 121, 125, 126].contains(event.keyCode),
                              let responder = self.window?.firstResponder as? NSView,
                              responder.isDescendant(of: scroll) else { return }
                    } else {
                        guard scroll.bounds.contains(scroll.convert(event.locationInWindow, from: nil)) else { return }
                    }
                    self.changed?(false)
                    DispatchQueue.main.async { [weak self, weak scroll] in
                        guard let scroll, let document = scroll.documentView else { return }
                        self?.changed?(scroll.contentView.bounds.maxY >= document.bounds.maxY - 24)
                    }
                }
                return event
            }
        }
        @objc private func boundsChanged() {
            guard let scroll = enclosingScrollView, let document = scroll.documentView else { return }
            guard isFollowing?() == false || NSEvent.pressedMouseButtons != 0 else { return }
            changed?(scroll.contentView.bounds.maxY >= document.bounds.maxY - 24)
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        }
    }
    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.changed = { following = $0 }
        view.isFollowing = { following }
        return view
    }
    func updateNSView(_ view: ObserverView, context: Context) {
        view.changed = { following = $0 }
        view.isFollowing = { following }
    }
    static func dismantleNSView(_ view: ObserverView, coordinator: ()) { view.stop() }
}

private struct LiveWave: View {
    let levels: [Double]
    var body: some View {
        Canvas { context, size in
            guard !levels.isEmpty else { return }
            let step = size.width / Double(levels.count)
            for (index, level) in levels.enumerated() {
                let height = max(2, level * size.height)
                let rect = CGRect(x: Double(index) * step, y: (size.height - height) / 2, width: min(3, step - 1), height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(MeetingStyle.accent.opacity(0.85)))
            }
        }.animation(.easeOut(duration: 0.25), value: levels)
    }
}
