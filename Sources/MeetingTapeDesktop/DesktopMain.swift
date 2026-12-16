import AppKit
import Combine
import SwiftUI

@main
struct DesktopMain {
    @MainActor static func main() {
        let application = NSApplication.shared
        let delegate = DesktopDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor
final class DesktopDelegate: NSObject, NSApplicationDelegate {
    private let model = AppModel(
        defaults: ProcessInfo.processInfo.environment["MEETINGTAPE_DEFAULTS_SUITE"]
            .flatMap(UserDefaults.init(suiteName:)) ?? .standard
    )
    private var libraryWindow: NSWindow!
    private var settingsWindow: NSWindow?
    private var recordingPanel: RecordingPanel!
    private var statusItem: NSStatusItem!
    private var recordMenuItem: NSMenuItem!
    private var updateReminder: AnyCancellable?
    private var panelMenuItem: NSMenuItem!
    private var terminationPending = false
    private var hasResignedActive = false
    private var lastWindowState: WindowSyncState?
    private lazy var updater = AppUpdater(model: model)

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppAppearance.saved.apply()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 730), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "MeetingTape"
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 820, height: 600)
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("MeetingTapeLibrary")
        window.contentView = NSHostingView(rootView: LibraryView(model: model, updater: updater))
        window.center()
        libraryWindow = window
        recordingPanel = RecordingPanel(model: model)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "MeetingTape")
        let statusMenu = NSMenu()
        statusMenu.autoenablesItems = false
        statusMenu.addItem(withTitle: "打开资料库", action: #selector(showLibrary), keyEquivalent: "").target = self
        recordMenuItem = statusMenu.addItem(withTitle: "开始录音", action: #selector(toggleRecording), keyEquivalent: "")
        recordMenuItem.target = self
        panelMenuItem = statusMenu.addItem(withTitle: "显示录音悬浮窗", action: #selector(showRecordingPanel), keyEquivalent: "")
        panelMenuItem.target = self
        statusMenu.addItem(.separator())
        let updateItem = statusMenu.addItem(withTitle: "检查更新…", action: #selector(AppUpdater.checkForUpdates(_:)), keyEquivalent: "")
        updateItem.target = updater
        updateReminder = updater.$pendingVersion.combineLatest(updater.$canCheck).sink { [weak self] version, canCheck in
            guard let self else { return }
            updateItem.title = version.map { "查看更新 \($0)…" } ?? "检查更新…"
            updateItem.isEnabled = canCheck
            self.updateStatusTitle(self.lastWindowState?.statusTitle ?? "", showUpdate: version != nil && canCheck)
        }
        statusMenu.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: "").target = self
        statusMenu.addItem(.separator())
        statusMenu.addItem(withTitle: "退出 MeetingTape", action: #selector(quit), keyEquivalent: "").target = self
        statusItem.menu = statusMenu
        model.onChange = { [weak self] in self?.updateWindows() }
        model.onUpdateBusyChange = { [weak self] in self?.updater.updateState() }
        model.liveCaptions.onResize = { [weak self] in self?.updateWindows() }
        model.onOpenLibrary = { [weak self] in self?.showLibrary() }
        model.onShowRecordingPanel = { [weak self] in self?.showRecordingPanel() }
        model.onOpenSettings = { [weak self] in self?.showSettings() }
        model.onOpenMinutesSettings = { [weak self] in self?.model.settingsSection = .minutes; self?.showSettings() }
        configureMenu()
        updater.updateState()
        updateWindows()
        showLibrary()
        model.launch()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showLibrary(); return true }
    func applicationDidResignActive(_ notification: Notification) { hasResignedActive = true }
    func applicationDidBecomeActive(_ notification: Notification) {
        guard hasResignedActive else { return }
        hasResignedActive = false
        model.handleApplicationDidBecomeActive()
    }

    @objc private func showLibrary() {
        libraryWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if model.panelVisible && model.panelPinned { recordingPanel.orderFrontRegardless() }
    }

    @objc private func showRecordingPanel() {
        guard model.panelVisible else { return }
        recordingPanel.orderFrontRegardless()
    }

    @objc private func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 990, height: 710), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "设置"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.minSize = NSSize(width: 800, height: 600)
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("MeetingTapeSettings")
            window.contentView = NSHostingView(rootView: SettingsView(model: model, updater: updater))
            window.center()
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        model.transcription.refreshCredentialStatus()
    }

    private func updateStatusTitle(_ recordingTitle: String, showUpdate: Bool) {
        statusItem.button?.title = recordingTitle.isEmpty && showUpdate ? " 有更新" : recordingTitle
    }

    private func updateWindows() {
        let next = WindowSyncState.capture(from: model)
        statusItem.button?.toolTip = next.statusDescription
        let previous = lastWindowState
        let panelVisibilityMismatch = next.panelVisible != recordingPanel.isVisible
        guard next != previous || panelVisibilityMismatch else { return }
        if previous == nil || previous?.panelExpanded != next.panelExpanded || previous?.compactHeight != next.compactHeight {
            recordingPanel.resize(expanded: next.panelExpanded, compactHeight: next.compactHeight)
        }
        if previous == nil || previous?.panelPinned != next.panelPinned {
            recordingPanel.setPinned(next.panelPinned)
        }
        if previous == nil || previous?.panelVisible != next.panelVisible || panelVisibilityMismatch {
            if next.panelVisible {
                if !recordingPanel.isVisible { recordingPanel.orderFrontRegardless() }
            } else if recordingPanel.isVisible {
                recordingPanel.orderOut(nil)
            }
        }
        if previous == nil || previous?.statusTitle != next.statusTitle {
            updateStatusTitle(next.statusTitle, showUpdate: updater.pendingVersion != nil && updater.canCheck)
        }
        if previous == nil || previous?.recordMenuTitle != next.recordMenuTitle {
            recordMenuItem.title = next.recordMenuTitle
        }
        if previous == nil || previous?.recordMenuEnabled != next.recordMenuEnabled {
            recordMenuItem.isEnabled = next.recordMenuEnabled
        }
        if previous == nil || previous?.panelMenuEnabled != next.panelMenuEnabled {
            panelMenuItem.isEnabled = next.panelMenuEnabled
        }
        lastWindowState = next
    }

    @objc private func toggleRecording() {
        switch model.primaryRecordAction {
        case .start:
            showLibrary()
            NotificationCenter.default.post(name: .prepareMeetingRecording, object: nil)
        case .showPanel:
            let session = model.recordingPresentation.sessionID
            Task { await model.stopRecording(sessionID: session) }
        case .busy:
            break
        }
    }
    @objc private func quit() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationPending { return .terminateCancel }
        if updater.installationPending && model.updateBusy {
            updater.cancelTerminationWhileBusy()
            model.errorMessage = "更新已准备就绪，当前录音或任务完成后即可退出并安装。"
            return .terminateCancel
        }
        if model.operation != nil || model.snapshot?.state == .finalizing || model.snapshot?.state == .stopping {
            let alert = NSAlert()
            alert.messageText = model.statusText
            alert.informativeText = "完成后即可退出。"
            alert.addButton(withTitle: "好")
            alert.runModal()
            return .terminateCancel
        }
        var preserveTranslations = false
        if model.liveCaptions.hasPendingTranslations {
            let alert = NSAlert()
            alert.messageText = "字幕翻译正在收尾"
            alert.addButton(withTitle: "等待完成并退出")
            alert.addButton(withTitle: "立即退出")
            alert.addButton(withTitle: "取消")
            switch alert.runModal() {
            case .alertFirstButtonReturn: break
            case .alertSecondButtonReturn: preserveTranslations = true
            default: return .terminateCancel
            }
        }
        if model.active {
            let alert = NSAlert()
            alert.messageText = "录音仍在进行"
            alert.informativeText = "关闭资料库不会停止录音。"
            alert.addButton(withTitle: "停止并退出")
            alert.addButton(withTitle: "继续录音并退出")
            alert.addButton(withTitle: "取消")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                terminationPending = true
                Task {
                    let stopped = await model.stop()
                    let saved = await model.flush(preserveTranslations: preserveTranslations)
                    if !stopped || !saved { model.resumeAfterCancelledExit() }
                    terminationPending = false
                    sender.reply(toApplicationShouldTerminate: stopped && saved)
                }
                return .terminateLater
            case .alertSecondButtonReturn: break
            default: return .terminateCancel
            }
        }
        terminationPending = true
        Task {
            var ready = await model.flush(preserveTranslations: preserveTranslations)
            if ready, updater.installationPending { ready = await model.readyForUpdateExit() }
            if !ready { model.resumeAfterCancelledExit(); updater.cancelTerminationWhileBusy(); terminationPending = false }
            sender.reply(toApplicationShouldTerminate: ready)
        }
        return .terminateLater
    }

    @objc private func searchLibrary() {
        if libraryWindow?.isKeyWindow != true { showLibrary() }
        NotificationCenter.default.post(name: .focusMeetingSearch, object: nil)
    }

    private func configureMenu() {
        let main = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 MeetingTape", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "检查更新…", action: #selector(AppUpdater.checkForUpdates(_:)), keyEquivalent: "").target = updater
        appMenu.addItem(withTitle: "自动检查更新", action: #selector(AppUpdater.toggleAutomaticChecks(_:)), keyEquivalent: "").target = updater
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 MeetingTape", action: #selector(quit), keyEquivalent: "q").target = self
        let root = NSMenuItem(); root.submenu = appMenu; main.addItem(root)
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(withTitle: "搜索会议", action: #selector(searchLibrary), keyEquivalent: "f").target = self
        let editRoot = NSMenuItem(); editRoot.submenu = edit; main.addItem(editRoot)
        let windows = NSMenu(title: "窗口")
        windows.addItem(withTitle: "资料库", action: #selector(showLibrary), keyEquivalent: "1").target = self
        windows.addItem(withTitle: "录音悬浮窗", action: #selector(showRecordingPanel), keyEquivalent: "2").target = self
        windows.addItem(withTitle: "设置", action: #selector(showSettings), keyEquivalent: "3").target = self
        windows.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        let windowRoot = NSMenuItem(); windowRoot.submenu = windows; main.addItem(windowRoot)
        NSApp.mainMenu = main; NSApp.windowsMenu = windows
    }
}

struct WindowSyncState: Equatable {
    var panelExpanded: Bool
    var compactHeight: CGFloat
    var panelPinned: Bool
    var panelVisible: Bool
    var statusTitle: String
    var statusDescription: String
    var recordMenuTitle: String
    var recordMenuEnabled: Bool
    var panelMenuEnabled: Bool

    @MainActor
    static func capture(from model: AppModel) -> WindowSyncState {
        let action = model.primaryRecordAction
        let statusTitle: String
        if case .showPanel(let elapsed) = action {
            statusTitle = " " + recordingTime(elapsed)
        } else if model.active {
            statusTitle = " " + recordingTime(model.snapshot?.elapsedSeconds ?? 0)
        } else {
            statusTitle = ""
        }
        let presentation = model.recordingPresentation
        return WindowSyncState(
            panelExpanded: presentation.panelExpanded,
            compactHeight: presentation.compactHeight,
            panelPinned: model.panelPinned,
            panelVisible: model.panelVisible,
            statusTitle: statusTitle,
            statusDescription: presentation.statusText,
            recordMenuTitle: action.menuItemTitle,
            recordMenuEnabled: action.menuItemEnabled,
            panelMenuEnabled: model.panelVisible
        )
    }
}
