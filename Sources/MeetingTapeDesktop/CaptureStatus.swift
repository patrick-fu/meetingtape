import Foundation
import MeetingTapeCore
import MeetingTapeTranscription

struct CaptureStatus {
    enum SourceState {
        case preparing, available, interrupted, stopped

        var label: String {
            switch self {
            case .preparing: "准备中"
            case .available: "正在采集"
            case .interrupted: "中断"
            case .stopped: "已停止"
            }
        }
    }

    var system: SourceState
    var microphone: SourceState
    var bothUnavailable: Bool { system == .interrupted && microphone == .interrupted }
    var sourceInterruption: (title: String, detail: String)? {
        switch (system, microphone) {
        case (.interrupted, .interrupted):
            ("两路音源中断", "系统音频和麦克风均暂不可用，正在自动重连。")
        case (.interrupted, _):
            ("系统音频中断", "麦克风仍在录音，系统音频正在自动重连。")
        case (_, .interrupted):
            ("麦克风中断", "系统音频仍在录音，麦克风正在自动重连。")
        default:
            nil
        }
    }

    init(snapshot: SessionSnapshot?, preparing: Bool) {
        if snapshot?.state == .recording || snapshot?.state == .interrupted, let snapshot {
            system = snapshot.systemAvailable ? .available : .interrupted
            microphone = snapshot.microphoneAvailable ? .available : .interrupted
        } else {
            let state: SourceState = preparing || snapshot?.state == .starting ? .preparing : .stopped
            system = state
            microphone = state
        }
    }
}

struct LiveCaptionHealth {
    struct TranslationProgress {
        var failure: String?
        var waitingSince: Date?
    }

    private(set) var connections: [TranscriptSource: CaptionConnection] = [:]
    private var retired: Set<String> = []
    private var recognitionStart = 0.0
    private var translationStart = Date.distantPast
    private(set) var translation = TranslationProgress()

    var failedSources: Set<TranscriptSource> {
        Set(connections.values.filter { $0.state == "failed" }.map(\.source))
    }

    var recognitionLag: Double {
        connections.values
            .filter { $0.state == "running" }
            .compactMap(\.lagSeconds).filter(\.isFinite).max() ?? 0
    }

    mutating func beginRecognition(at time: Double) {
        recognitionStart = time
        connections = [:]
        retired = []
    }

    mutating func beginTranslation(at time: Date) {
        translationStart = time
        translation = TranslationProgress()
    }

    mutating func retireConnections(_ ids: Set<String>) {
        retired.formUnion(ids)
        connections = connections.filter { !ids.contains($0.value.id) }
    }

    mutating func update(
        _ archive: LiveCaptionArchive,
        sources: [TranscriptSource],
        translationOptions: SubtitleOptions,
        runID: String?
    ) {
        for source in sources {
            connections[source] = archive.connections.last { $0.source == source }.flatMap {
                $0.start < recognitionStart || retired.contains($0.id) ? nil : $0
            }
        }
        guard translationOptions.translation, let runID else {
            translation = TranslationProgress()
            return
        }
        var latestResult: [TranscriptSource: CaptionTranslationJob] = [:]
        var waitingSince: Date?
        for job in archive.translationJobs where job.runID == runID && job.versionID == nil && job.queuedAt >= translationStart
            && job.targetLanguage == translationOptions.targetLanguage && job.provider == translationOptions.provider {
            switch job.state {
            case .queued, .running:
                waitingSince = min(waitingSince ?? job.queuedAt, job.queuedAt)
            case .succeeded, .failed, .interrupted:
                if latestResult[job.source].map({ $0.queuedAt <= job.queuedAt }) ?? true {
                    latestResult[job.source] = job
                }
            case .superseded:
                break
            }
        }
        let failed = latestResult.values.filter { $0.state == .failed || $0.state == .interrupted }
            .max { $0.queuedAt < $1.queuedAt }
        translation = TranslationProgress(
            failure: failed.map { $0.message ?? "部分译文未完成，已保留原文。" },
            waitingSince: waitingSince
        )
    }
}
