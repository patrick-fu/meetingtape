import AppKit
import Combine
import Sparkle

@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate, NSMenuItemValidation {
    private let model: AppModel
    private let startUpdaterController: Bool
    private lazy var controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
    private var started = false
    private var checkAvailability: AnyCancellable?
    private var deferredBackgroundCheck = false
    private var installHandler: (() -> Void)?
    private var invokingInstall = false
    private var updateOnQuitReady = false
    private var pendingStateTask: Task<Void, Never>?
    private(set) var installationPending = false
    @Published private(set) var automaticallyChecks = true
    @Published private(set) var pendingVersion: String?
    @Published private(set) var canCheck = false
    @Published private(set) var available = false

    init(model: AppModel, startUpdaterController: Bool = true) {
        self.model = model
        self.startUpdaterController = startUpdaterController
    }

    deinit {
        pendingStateTask?.cancel()
    }

    func updateState() {
        defer {
            if startUpdaterController {
                let enabled = started && controller.updater.automaticallyChecksForUpdates
                if automaticallyChecks != enabled { automaticallyChecks = enabled }
                let canCheck = started && !model.updateBusy && controller.updater.canCheckForUpdates
                if self.canCheck != canCheck { self.canCheck = canCheck }
            }
            if available != started { available = started }
        }
        guard !model.updateBusy else { return }
        if !started {
            started = true
            if startUpdaterController {
                controller.startUpdater()
                checkAvailability = controller.updater.publisher(for: \.canCheckForUpdates, options: [.new])
                    .sink { [weak self] _ in self?.scheduleUpdateState() }
            }
        }
        if let installHandler, !invokingInstall {
            invokingInstall = true
            setInstalling(true)
            installHandler()
        } else if deferredBackgroundCheck, startUpdaterController, !installationPending,
                  controller.updater.automaticallyChecksForUpdates, !controller.updater.sessionInProgress {
            deferredBackgroundCheck = false
            controller.updater.checkForUpdatesInBackground()
        }
    }

    @objc func checkForUpdates(_ sender: Any?) {
        guard started, !model.updateBusy, controller.updater.canCheckForUpdates else { return }
        controller.checkForUpdates(sender)
    }

    @objc func toggleAutomaticChecks(_ sender: Any?) {
        let enabled = !controller.updater.automaticallyChecksForUpdates
        setAutomaticChecks(enabled)
    }

    func setAutomaticChecks(_ enabled: Bool) {
        guard started else { return }
        if !enabled { deferredBackgroundCheck = false }
        controller.updater.automaticallyChecksForUpdates = enabled
        automaticallyChecks = enabled
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleAutomaticChecks(_:)) {
            menuItem.state = controller.updater.automaticallyChecksForUpdates ? .on : .off
            return started
        }
        return started && !model.updateBusy && controller.updater.canCheckForUpdates
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !state.userInitiated { pendingVersion = update.displayVersionString }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        pendingVersion = nil
    }

    func standardUserDriverWillFinishUpdateSession() {
        pendingVersion = nil
    }

    private func requireIdle(_ check: SPUUpdateCheck) throws {
        if model.updateBusy {
            if check == .updatesInBackground && automaticallyChecks { deferredBackgroundCheck = true }
            throw NSError(domain: "MeetingTape.Update", code: 1, userInfo: [NSLocalizedDescriptionKey: "录音或任务仍在进行，完成后即可更新。"])
        }
        deferredBackgroundCheck = false
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws { try requireIdle(updateCheck) }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate updateItem: SUAppcastItem, updateCheck: SPUUpdateCheck) throws { try requireIdle(updateCheck) }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        installationPending = true
        setInstalling(true)
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        queue(installHandler)
        return true
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        updateOnQuitReady = true
        installationPending = true
        return false
    }

    private func queue(_ handler: @escaping () -> Void) {
        installationPending = true
        installHandler = handler
        invokingInstall = false
        setInstalling(false)
        scheduleUpdateState()
    }

    private func scheduleUpdateState() {
        pendingStateTask?.cancel()
        pendingStateTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            self?.updateState()
        }
    }

    func cancelTerminationWhileBusy() {
        invokingInstall = false
        setInstalling(false)
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        clearInstallation()
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate updateItem: SUAppcastItem, state: SPUUserUpdateState) {
        if choice == .skip && state.stage == .installing {
            updateOnQuitReady = false
            clearInstallation()
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        clearInstallation()
    }

    private func setInstalling(_ value: Bool) {
        model.installingUpdate = value
        model.transcription.updating = value
    }

    private func clearInstallation() {
        pendingStateTask?.cancel()
        pendingStateTask = nil
        installHandler = nil
        invokingInstall = false
        installationPending = updateOnQuitReady
        setInstalling(false)
        updateState()
    }
}
