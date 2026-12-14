import Foundation
import MeetingTapeCore

struct RecordingPresentation {
    struct Issue: Identifiable, Equatable {
        enum Kind: String {
            case capture, recognition, translation, recognitionLag, translationLag, storage
        }

        enum Action: Equatable {
            case reconnectCaptions, configureCaptions, configureModels, latest

            var label: String {
                switch self {
                case .reconnectCaptions: "重连字幕"
                case .configureCaptions: "字幕设置"
                case .configureModels: "配置连接"
                case .latest: "回到最新"
                }
            }
        }

        let kind: Kind
        let title: String
        let detail: String
        var action: Action? = nil
        var id: Kind { kind }
    }

    struct Recovery {
        enum Action: Hashable {
            case retry(String)
            case reveal(String)

            var label: String {
                switch self {
                case .retry: "重试恢复"
                case .reveal: "在 Finder 中显示"
                }
            }
        }

        let alert: InterruptedSessionAlert
        let detail: String
        let inProgress: Bool
        let recovered: Bool
        let actions: [Action]

        init(alert: InterruptedSessionAlert, pending: PendingRecovery?, recovered: Bool) {
            self.alert = alert
            self.recovered = recovered
            var actions: [Action] = []
            switch alert.disposition {
            case .checking:
                detail = alert.panelEmptyMessage
                inProgress = true
            case .emptyCleaned, .materialsMissing:
                detail = alert.panelEmptyMessage
                inProgress = false
            case .emptyRetained:
                detail = alert.panelEmptyMessage
                inProgress = false
                if !alert.recoveryPath.isEmpty { actions.append(.reveal(alert.recoveryPath)) }
            case .hasCommittedAudio:
                if recovered {
                    detail = "已录音频已自动恢复到资料库。"
                    inProgress = false
                } else if let pending {
                    switch pending.status {
                    case .queued, .recovering:
                        detail = "已录音频正在后台自动恢复到资料库…"
                        inProgress = true
                    case .waitingForRecordingToFinish:
                        detail = "当前录音结束后将自动恢复。"
                        inProgress = false
                    case .failed(let message):
                        detail = "后台自动恢复失败：\(message)"
                        inProgress = false
                        actions.append(.retry(pending.id))
                        if !pending.recoveryPath.isEmpty { actions.append(.reveal(pending.recoveryPath)) }
                    }
                } else {
                    detail = alert.panelEmptyMessage
                    inProgress = false
                    if !alert.recoveryPath.isEmpty { actions.append(.reveal(alert.recoveryPath)) }
                }
            }
            self.actions = actions
        }
    }

    let sessionID: String?
    let elapsed: Double
    let capture: CaptureStatus
    let statusText: String
    let issues: [Issue]
    let recovery: Recovery?
    let panelExpanded: Bool
    let compactHeight: CGFloat
    let canStop: Bool
    let busy: Bool
}

extension AppModel {
    var recordingPresentation: RecordingPresentation {
        let captions = liveCaptions
        let starting = snapshot?.state == .starting || (!active && operation != nil)
        let saving = snapshot?.state == .stopping || snapshot?.state == .finalizing
        let capturing = snapshot?.state == .recording || snapshot?.state == .interrupted
        let capture = CaptureStatus(snapshot: snapshot, preparing: starting)
        let recovery: RecordingPresentation.Recovery?
        if !active, operation == nil, let alert = interruptedAlert {
            let recovered = records.contains { $0.snapshot.sessionID == alert.sessionID }
            let pending = pendingRecoveries.first { $0.sessionID == alert.sessionID }
            recovery = .init(alert: alert, pending: pending, recovered: recovered)
        } else {
            recovery = nil
        }

        var issues: [RecordingPresentation.Issue] = []
        if capturing, let interruption = capture.sourceInterruption {
            issues.append(.init(kind: .capture, title: interruption.title, detail: interruption.detail))
        }
        if capturing, captions.sessionID == snapshot?.sessionID {
            issues.append(contentsOf: captionIssues(
                recordingContinues: !capture.bothUnavailable,
                credentialConfigured: transcription.inventory?.credentialConfigured
            ))
        }

        let statusText: String
        if let operation { statusText = operation }
        else if saving { statusText = "正在保存录音" }
        else if starting { statusText = "正在准备录音" }
        else if let recovery {
            if recovery.recovered { statusText = "中断录音已恢复" }
            else if recovery.inProgress { statusText = "正在恢复中断录音" }
            else { statusText = "录音意外中断" }
        }
        else if !issues.isEmpty { statusText = issues.map(\.title).joined(separator: " · ") }
        else { statusText = active ? "正在录音" : "准备就绪" }

        return RecordingPresentation(
            sessionID: snapshot?.sessionID, elapsed: snapshot?.elapsedSeconds ?? 0,
            capture: capture, statusText: statusText, issues: issues, recovery: recovery,
            panelExpanded: panelExpanded || recovery != nil,
            compactHeight: captions.compactHeight + CGFloat(issues.count * 32),
            canStop: canStop, busy: operation != nil || saving || starting
        )
    }

    private func captionIssues(recordingContinues: Bool, credentialConfigured: Bool?) -> [RecordingPresentation.Issue] {
        let captions = liveCaptions
        var issues: [RecordingPresentation.Issue] = []
        let audioDetail = recordingContinues ? "录音仍在继续。" : ""
        if !captions.anyEnabled, let detail = captions.recognitionMessage {
            issues.append(.init(kind: .recognition, title: "本地字幕未就绪", detail: detail, action: .configureCaptions))
        } else if captions.anyEnabled {
            if captions.reconnecting {
                issues.append(.init(kind: .recognition, title: "正在重连字幕", detail: audioDetail))
            } else if captions.hasRecognitionFailure {
                let missing = captions.recognitionProvider == .doubao && (
                    credentialConfigured == false || captions.recognitionMessage?.contains("配置豆包凭据") == true
                )
                let sources = captions.health.failedSources
                let source = sources.count == 1 ? sources.first : nil
                let title = missing ? "字幕未连接" : (source == .system || source == .microphone)
                    ? "\(source?.name ?? "")字幕中断" : "字幕连接中断"
                let detail = missing ? "请配置豆包凭据，再重连字幕。" : (captions.recognitionMessage ?? "")
                issues.append(.init(kind: .recognition, title: title, detail: detail + audioDetail,
                                    action: missing ? .configureModels : .reconnectCaptions))
            }
            if captions.lagSeconds >= 2 {
                let seconds = Int(min(86_400, captions.lagSeconds))
                issues.append(.init(kind: .recognitionLag, title: "字幕落后 \(seconds) 秒", detail: audioDetail, action: .latest))
            }
        }
        if captions.translationEnabled {
            if let failure = captions.health.translation.failure {
                let missing = captions.provider == .doubao && (credentialConfigured == false || failure.contains("配置豆包凭据"))
                let originalDetail = captions.enabled ? "原文仍可使用。" : "开启原文可显示后续字幕。"
                let detail = missing ? "豆包译文缺少凭据。" + originalDetail : failure + " 停止录音后可补齐译文。"
                issues.append(.init(kind: .translation, title: missing ? "译文未连接" : "译文暂不可用",
                                    detail: detail, action: missing ? .configureModels : .configureCaptions))
            }
            if let since = captions.health.translation.waitingSince {
                let waiting = Date().timeIntervalSince(since)
                if waiting >= 3 {
                    issues.append(.init(kind: .translationLag, title: "译文等待 \(Int(min(86_400, waiting))) 秒",
                                        detail: captions.enabled ? "原文先显示，译文完成后会自动更新。" : "译文完成后会自动更新。"))
                }
            }
        }
        if let storage = captions.presentationStorageMessage {
            issues.append(.init(kind: .storage, title: "实时字幕保存异常", detail: storage))
        }
        return issues
    }

    func performRecordingRecovery(_ action: RecordingPresentation.Recovery.Action, sessionID: String) {
        guard let recovery = recordingPresentation.recovery, recovery.alert.sessionID == sessionID,
              recovery.actions.contains(action) else { return }
        switch action {
        case .retry(let id): retryRecovery(id)
        case .reveal(let path): revealRecovery(path: path)
        }
    }

    func performRecordingIssueAction(_ action: RecordingPresentation.Issue.Action, sessionID: String?) {
        guard let sessionID, snapshot?.sessionID == sessionID, active, operation == nil else { return }
        switch action {
        case .reconnectCaptions:
            guard liveCaptions.sessionID == sessionID else { return }
            liveCaptions.retry()
        case .configureCaptions, .configureModels:
            settingsSection = action == .configureModels ? .models : .captions
            onOpenSettings?()
        case .latest:
            break
        }
    }

    func stopRecording(sessionID: String?) async {
        guard let sessionID, snapshot?.sessionID == sessionID else { return }
        _ = await stop()
    }
}
