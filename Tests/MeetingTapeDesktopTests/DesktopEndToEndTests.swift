import AVFoundation
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MeetingTapeCore
@testable import MeetingTapeDesktop
@testable import MeetingTapeTranscription

private func createStereoM4A(at url: URL, durationSeconds: Double = 4.0) throws {
    let sampleRate = 48_000.0
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
    let frameCount = AVAudioFrameCount(sampleRate * durationSeconds)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
    buffer.frameLength = frameCount
    if let channels = buffer.floatChannelData {
        for i in 0..<Int(frameCount) {
            let t = Double(i) / sampleRate
            channels[0][i] = Float(0.08 * sin(2.0 * .pi * 440.0 * t))
            channels[1][i] = Float(0.06 * sin(2.0 * .pi * 660.0 * t))
        }
    }
    let m4aSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 2,
        AVEncoderBitRateKey: 128_000,
    ]
    let audioFile = try AVAudioFile(forWriting: url, settings: m4aSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
    try audioFile.write(from: buffer)
}

@MainActor private func findScrollViews(in view: NSView) -> [NSScrollView] {
    var result: [NSScrollView] = []
    if let sv = view as? NSScrollView { result.append(sv) }
    for sub in view.subviews { result.append(contentsOf: findScrollViews(in: sub)) }
    return result
}

private func percentile(_ values: [Double], _ p: Double) -> Double {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return 0 }
    let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
    return sorted[idx]
}

@Test @MainActor
func endToEndFullDesktopLibraryLaunchScrollPlaybackMinutesCaptionsAndHelper() async throws {
    _ = NSApplication.shared

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-e2e-\(UUID().uuidString)")
    let libDir = root.appendingPathComponent("library")
    let trDir = root.appendingPathComponent("transcription")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(at: trDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let suite = "meetingtape-e2e-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "onboardingCompleted")
    defaults.set(outDir.path, forKey: "outputDirectory")

    // 1. Real playable stereo M4A + 60-recording library.
    let primarySessionID = UUID().uuidString.lowercased()
    let secondSessionID = UUID().uuidString.lowercased()
    let audio0 = outDir.appendingPathComponent("meetingtape-\(primarySessionID)-\(UUID().uuidString.lowercased()).m4a")
    let audio1 = outDir.appendingPathComponent("meetingtape-\(secondSessionID)-\(UUID().uuidString.lowercased()).m4a")
    try createStereoM4A(at: audio0, durationSeconds: 4.0)
    try createStereoM4A(at: audio1, durationSeconds: 2.0)

    let iso = ISO8601DateFormatter()
    let now = Date()
    let startOfToday = Calendar.current.startOfDay(for: now)
    var seededRecords: [RecordingItem] = []
    for index in 0..<60 {
        let sid = index == 0 ? primarySessionID : (index == 1 ? secondSessionID : UUID().uuidString.lowercased())
        let path = index == 0 ? audio0.path : (index == 1 ? audio1.path : outDir.appendingPathComponent("meetingtape-\(sid).m4a").path)
        let timestamp = index == 0 ? startOfToday.addingTimeInterval(3600) : startOfToday.addingTimeInterval(Double(-index * 7200))
        let startedAt = iso.string(from: timestamp)
        var snap = SessionSnapshot(sessionID: sid, processID: Int32(1000 + index), startedAt: startedAt, recoveryPath: root.appendingPathComponent("rec-\(index)").path)
        snap.state = .completed
        snap.elapsedSeconds = index == 0 ? 3600 : 1200
        snap.outputPath = path
        let title = index == 0 ? "架构评审 · 2800段全量压测" : (index == 1 ? "产品周会 · 异步更新验证" : "历史访谈 \(index)")
        seededRecords.append(RecordingItem(snapshot: snap, title: title, starred: index % 4 == 0))
    }
    try await LibraryFiles(directory: libDir).save(seededRecords)

    // 2. Seed TranscriptionStore on disk with 2,800-segment dual-model task + second task.
    let trStore = try TranscriptionStore(root: trDir)
    let task0ID = UUID().uuidString.lowercased()
    let task1ID = UUID().uuidString.lowercased()
    var mossRun0 = TranscriptRun(model: .moss, revision: "r1", sources: [.system, .microphone])
    mossRun0.sources[0].state = .succeeded
    mossRun0.sources[1].state = .succeeded
    var qwenRun0 = TranscriptRun(model: .qwen, revision: "r1", sources: [.system, .microphone])
    qwenRun0.sources[0].state = .succeeded
    qwenRun0.sources[1].state = .succeeded
    let task0 = TranscriptionTask(
        schemaVersion: 2,
        id: task0ID,
        inputPath: audio0.path,
        inputSHA256: "sha0",
        sessionID: primarySessionID,
        duration: 3600,
        createdAt: iso.string(from: now),
        primaryModel: .moss,
        runs: [mossRun0, qwenRun0],
        recognitionMode: .separate,
        nativeSourceMapping: true
    )
    try TranscriptionStore.directory(trStore.taskDirectory(task0ID))
    try trStore.save(task0)

    let mossSystemSegments = (0..<1400).map { i in
        TranscriptSegment(id: i * 2, start: Double(i) * 2.5, end: Double(i) * 2.5 + 2.2, text: "系统音第 \(i) 段：讨论滚动虚拟化与后台索引架构设计。", source: .system)
    }
    let mossMicSegments = (0..<1400).map { i in
        TranscriptSegment(id: i * 2 + 1, start: Double(i) * 2.5 + 1.0, end: Double(i) * 2.5 + 2.4, text: "麦克风第 \(i) 段：确认单层 LazyVStack 与 token 缓存对齐。", source: .microphone)
    }
    let qwenSystemSegments = (0..<125).map { i in
        TranscriptSegment(id: i * 2, start: Double(i) * 28.0, end: Double(i) * 28.0 + 10.0, text: "Qwen 系统对照第 \(i) 段摘要文本。", source: .system)
    }
    let qwenMicSegments = (0..<125).map { i in
        TranscriptSegment(id: i * 2 + 1, start: Double(i) * 28.0 + 12.0, end: Double(i) * 28.0 + 20.0, text: "Qwen 麦克风对照第 \(i) 段摘要文本。", source: .microphone)
    }
    try trStore.write(TranscriptResult(model: .moss, revision: "r1", segments: mossSystemSegments), to: try trStore.resultPath(task0ID, model: .moss, source: .system))
    try trStore.write(TranscriptResult(model: .moss, revision: "r1", segments: mossMicSegments), to: try trStore.resultPath(task0ID, model: .moss, source: .microphone))
    try trStore.write(TranscriptResult(model: .qwen, revision: "r1", segments: qwenSystemSegments), to: try trStore.resultPath(task0ID, model: .qwen, source: .system))
    try trStore.write(TranscriptResult(model: .qwen, revision: "r1", segments: qwenMicSegments), to: try trStore.resultPath(task0ID, model: .qwen, source: .microphone))

    var mossRun1 = TranscriptRun(model: .moss, revision: "r1", sources: [.merged])
    mossRun1.sources[0].state = .succeeded
    var qwenRun1 = TranscriptRun(model: .qwen, revision: "r1", sources: [.merged])
    qwenRun1.sources[0].state = .succeeded
    let task1 = TranscriptionTask(
        schemaVersion: 2,
        id: task1ID,
        inputPath: audio1.path,
        inputSHA256: "sha1",
        sessionID: secondSessionID,
        duration: 1200,
        createdAt: iso.string(from: now.addingTimeInterval(-7200)),
        primaryModel: .qwen,
        runs: [qwenRun1, mossRun1],
        recognitionMode: .merged
    )
    try TranscriptionStore.directory(trStore.taskDirectory(task1ID))
    try trStore.save(task1)
    try trStore.write(TranscriptResult(model: .qwen, revision: "r1", segments: [TranscriptSegment(id: 0, start: 0, end: 2, text: "周会开场")]), to: try trStore.resultPath(task1ID, model: .qwen, source: .merged))
    try trStore.write(TranscriptResult(model: .moss, revision: "r1", segments: [TranscriptSegment(id: 0, start: 0, end: 2, text: "周会开场（旧版）")]), to: try trStore.resultPath(task1ID, model: .moss, source: .merged))

    // 3. Seed LiveCaptions + MeetingMinutes for primarySessionID using isolated stores via MEETINGTAPE_LIBRARY_DIR?
    // MeetingMinutesStore & ConfirmedTermStore read MEETINGTAPE_LIBRARY_DIR or explicit directory;
    // LiveCaptionStore is injected directly into LiveCaptionModel.
    let captionStore = LiveCaptionStore(directory: libDir.appendingPathComponent("LiveCaptions"))
    var archive = LiveCaptionArchive(sessionID: primarySessionID)
    archive.segments = [
        LiveCaptionSegment(id: "seg-1", start: 0.5, end: 3.2, text: "实时字幕第一句：全链路端到端验证启动。", final: true, source: .system),
        LiveCaptionSegment(id: "seg-2", start: 3.5, end: 6.8, text: "实时字幕第二句：验证实时归档滚动与回听跳转。", final: true, source: .microphone),
    ]
    archive.complete = true
    try await captionStore.save(archive)

    // 4. Optional signed release helper CLI smoke via RecordingClient against isolated stateDir.
    if let helperPath = ProcessInfo.processInfo.environment["MEETINGTAPE_RELEASE_HELPER"],
       FileManager.default.isExecutableFile(atPath: helperPath) {
        let helperURL = URL(fileURLWithPath: helperPath)
        let statusSnap = try await RecordingClient.inProcessCommand(["status", "--json"], helperExecutable: helperURL, environment: ["MEETINGTAPE_STATE_DIR": stateDir.path])
        #expect(statusSnap == nil)
    }

    // 5. Boot real AppModel + TranscriptionModel + full LibraryView in NSWindow.
    let transcription = TranscriptionModel(storeRoot: trDir, pollInterval: .milliseconds(100), checkCredentials: { false })
    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: captionStore),
        files: LibraryFiles(directory: libDir),
        defaults: defaults,
        transcription: transcription,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: { args in
            if let helperPath = ProcessInfo.processInfo.environment["MEETINGTAPE_RELEASE_HELPER"],
               FileManager.default.isExecutableFile(atPath: helperPath) {
                return try await RecordingClient.inProcessCommand(args, helperExecutable: URL(fileURLWithPath: helperPath), environment: ["MEETINGTAPE_STATE_DIR": stateDir.path])
            }
            return nil
        }
    )
    defer { model.stopMonitoring() }

    let updater = AppUpdater(model: model)
    model.launch()

    let deadline = ContinuousClock().now.advanced(by: .seconds(5))
    while (model.records.count < 60 || !transcription.stateLoaded) && ContinuousClock().now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(model.records.count == 60)
    #expect(model.selectedID == audio0.path)
    #expect(transcription.tasks.count == 2)

    await transcription.prepareComparison(for: task0ID, activeModel: .moss)
    #expect(transcription.comparisonBuildCount == 1)
    #expect(!transcription.comparison(for: task0ID, activeModel: .moss).differingIDs.isEmpty)

    let rootView = LibraryView(model: model, updater: updater)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 730), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    let hosting = NSHostingView(rootView: rootView)
    hosting.frame = NSRect(x: 0, y: 0, width: 1080, height: 730)
    window.contentView = hosting

    let clock = ContinuousClock()
    let tLayout0 = clock.now
    hosting.layoutSubtreeIfNeeded()
    let initialLayoutDur = tLayout0.duration(to: clock.now)
    let initialLayoutMs = Double(initialLayoutDur.components.seconds) * 1000.0 + Double(initialLayoutDur.components.attoseconds) / 1e15

    // 6. Scroll full LibraryView detail ScrollView across 2,800 segments & check frame times.
    let scrollViews = findScrollViews(in: hosting)
    let detailSV = try #require(scrollViews.max(by: { $0.frame.width < $1.frame.width }))
    var scrollStepsMs: [Double] = []
    if let doc = detailSV.documentView {
        let maxY = max(0, doc.bounds.height - detailSV.contentView.bounds.height)
        #expect(maxY > 5000)
        for step in 1...20 {
            let y = maxY * Double(step) / 20.0
            let s0 = clock.now
            detailSV.contentView.scroll(to: NSPoint(x: 0, y: y))
            detailSV.reflectScrolledClipView(detailSV.contentView)
            hosting.layoutSubtreeIfNeeded()
            let d = s0.duration(to: clock.now)
            scrollStepsMs.append(Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15)
        }
        // Scroll back to top.
        detailSV.contentView.scroll(to: .zero)
        detailSV.reflectScrolledClipView(detailSV.contentView)
        hosting.layoutSubtreeIfNeeded()
    }
    let p50 = percentile(scrollStepsMs, 0.5)
    let p95 = percentile(scrollStepsMs, 0.95)
    print(String(format: "[E2E_LIBRARY_2800] initialLayout=%.2fms scroll_p50=%.2fms p95=%.2fms max=%.2fms",
                 initialLayoutMs, p50, p95, scrollStepsMs.max() ?? 0))
    #expect(p95 < 35.0)

    // 7. Play real stereo M4A, seek, pause synchronously, and verify waveform loaded.
    let wfDeadline = ContinuousClock().now.advanced(by: .seconds(3))
    while model.waveform.system.isEmpty && ContinuousClock().now < wfDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(!model.waveform.system.isEmpty)
    model.playSegment(1.5)
    if model.playing {
        model.togglePlayback()
        #expect(!model.playing)
        #expect(!model.isPlaybackTimerActive)
        #expect(model.playbackSeconds >= 1.5)
    }

    // 8. Filter, search, rename, star, persist & reload round-trip.
    model.filter = "today"
    #expect(model.visibleRecords.count == 1)
    model.filter = "starred"
    #expect(model.visibleRecords.count == 15)
    model.filter = "all"
    model.query = "2800段"
    #expect(model.visibleRecords.map(\.id) == [audio0.path])
    model.query = ""
    model.rename(audio0.path, to: "架构评审 · E2E 已验证")
    await model.flushPersistence()
    let reloadedLib = try await LibraryFiles(directory: libDir).load()
    #expect(reloadedLib.first(where: { $0.id == audio0.path })?.title == "架构评审 · E2E 已验证")

    // 9. External transcription update on task1 wakes DirectoryWatcher & updates slot without stale comparison!
    let detail0 = model.detailState.entry(for: seededRecords[0].reviewID)
    detail0.expandedSegmentIDs = [0, 42]
    detail0.minutesEditing = true
    detail0.minutesDraft = "保留中的纪要草稿"

    try trStore.write(
        TranscriptResult(model: .moss, revision: "r1", segments: [TranscriptSegment(id: 0, start: 0, end: 2, text: "周会开场")]),
        to: try trStore.resultPath(task1ID, model: .moss, source: .merged)
    )
    let wakeDeadline = ContinuousClock().now.advanced(by: .seconds(3))
    while model.transcription.results[task1ID]?[.moss]?.segments.first?.text != "周会开场" && ContinuousClock().now < wakeDeadline {
        try await Task.sleep(for: .milliseconds(30))
    }
    #expect(model.transcription.results[task1ID]?[.moss]?.segments.first?.text == "周会开场")
    model.select(audio1.path)
    await model.transcription.prepareComparison(for: task1ID, activeModel: .qwen)
    #expect(model.transcription.comparison(for: task1ID, activeModel: .qwen).differingIDs.isEmpty)
    model.select(audio0.path)
    #expect(model.detailState.entry(for: seededRecords[0].reviewID).expandedSegmentIDs == [0, 42])
    #expect(model.detailState.entry(for: seededRecords[0].reviewID).minutesDraft == "保留中的纪要草稿")

    // 10. Render Light & Dark LibraryView screenshots if artifacts dir is requested.
    if let artifactsDir = ProcessInfo.processInfo.environment["MEETINGTAPE_E2E_ARTIFACTS_DIR"], !artifactsDir.isEmpty {
        let outArtifacts = URL(fileURLWithPath: artifactsDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outArtifacts, withIntermediateDirectories: true)
        window.backgroundColor = .windowBackgroundColor
        for (name, appName) in [("library-light.png", NSAppearance.Name.aqua), ("library-dark.png", NSAppearance.Name.darkAqua)] {
            let appearance = try #require(NSAppearance(named: appName))
            window.appearance = appearance
            hosting.appearance = appearance
            hosting.layoutSubtreeIfNeeded()
            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: outArtifacts.appendingPathComponent(name))
        }
        if let doc = detailSV.documentView {
            let maxY = max(0, doc.bounds.height - detailSV.contentView.bounds.height)
            let y = doc.isFlipped ? min(1800.0, maxY) : max(0, maxY - 1800.0)
            detailSV.contentView.scroll(to: NSPoint(x: 0, y: y))
            detailSV.reflectScrolledClipView(detailSV.contentView)
            hosting.layoutSubtreeIfNeeded()
            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: outArtifacts.appendingPathComponent("transcript-scrolled-dark.png"))
        }
    }
}
