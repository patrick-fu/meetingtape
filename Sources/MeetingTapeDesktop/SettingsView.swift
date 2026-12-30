import AppKit
import Observation
import MeetingTapeTranscription
import SwiftUI

enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: Self { self }
    var name: String { switch self { case .system: "跟随系统"; case .light: "浅色"; case .dark: "深色" } }
    static var saved: Self { Self(rawValue: UserDefaults.standard.string(forKey: "appAppearance") ?? "system") ?? .system }
    @MainActor func apply() {
        NSApp.appearance = self == .system ? nil : NSAppearance(named: self == .dark ? .darkAqua : .aqua)
    }
}

enum SettingsSection: String, CaseIterable, Identifiable {
    case general, recording, captions, post, minutes, models, terms, storage, about
    var id: Self { self }

    var name: String {
        switch self {
        case .general: "通用"
        case .recording: "录音"
        case .captions: "实时字幕"
        case .post: "录后转写"
        case .minutes: "会议纪要"
        case .models: "模型与连接"
        case .terms: "术语"
        case .storage: "存储与导出"
        case .about: "关于"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .recording: "mic"
        case .captions: "captions.bubble"
        case .post: "waveform"
        case .minutes: "sparkles"
        case .models: "shippingbox"
        case .terms: "book"
        case .storage: "folder"
        case .about: "info.circle"
        }
    }

    func matches(_ query: String) -> Bool {
        let keywords: String
        switch self {
        case .general: keywords = "外观 引导 首次 字号 快捷键"
        case .recording: keywords = "权限 音源 麦克风 系统音频 原始"
        case .captions: keywords = "翻译 原文 译文 语言 置顶 悬浮窗 识别 字号"
        case .post: keywords = "模型 自动 主稿 对照 音源 合并"
        case .minutes: keywords = "API 地址 语言 生成 本地 云端"
        case .models: keywords = "豆包 密钥 API 下载 安装 语言包 SenseVoice Qwen3 ASR MOSS"
        case .terms: keywords = "词库 译名 别名"
        case .storage: keywords = "文件夹 路径 导出 Markdown 恢复"
        case .about: keywords = "版本 更新 GitHub"
        }
        return query.split(whereSeparator: \.isWhitespace).allSatisfy {
            "\(name) \(keywords)".localizedCaseInsensitiveContains(String($0))
        }
    }
}

@Observable @MainActor
final class SettingsPreferences {
    private let transcription: TranscriptionModel
    private var pending: TranscriptionSettings?
    private(set) var error: String?

    init(transcription: TranscriptionModel) { self.transcription = transcription }

    var value: TranscriptionSettings { pending ?? transcription.inventory?.settings ?? TranscriptionSettings() }
    var editable: Bool { pending == nil && transcription.inventory != nil && !transcription.busy && !transcription.updating }

    func set<Value>(_ key: WritableKeyPath<TranscriptionSettings, Value>, to value: Value) {
        guard editable else { return }
        var next = self.value
        next[keyPath: key] = value
        guard next != self.value else { return }
        error = nil
        pending = next
        transcription.save(next) { [weak self] passed in
            guard let self else { return }
            if !passed { error = transcription.message ?? "无法保存转写偏好，请重试。" }
            pending = nil
        }
    }
}

struct SettingsView: View {
    @Bindable private var model: AppModel
    @ObservedObject private var updater: AppUpdater
    private let onFinish: (() -> Void)?
    @AppStorage("appAppearance") private var appearance = AppAppearance.system
    @AppStorage(SettingsTextSize.bodyKey) private var bodySize = SettingsTextSize.standard
    @AppStorage(SettingsTextSize.captionsKey) private var captionSize = SettingsTextSize.standard
    @AppStorage(SettingsExportDefaults.versionsKey) private var exportVersions = false
    @AppStorage(SettingsExportDefaults.termsKey) private var exportTerms = false
    @AppStorage(SettingsExportDefaults.statisticsKey) private var exportStatistics = false
    @State private var query = ""
    @State private var modal: Modal?
    @State private var senseVoice: MeetingSetupStatus = .checking
    @State private var textModel: MeetingSetupStatus = .checking
    @FocusState private var searching: Bool

    private enum Modal: Hashable, Identifiable {
        case setup(MeetingSetupRepair), recording, preview, libraryMaintenance
        var id: Self { self }
    }

    init(model: AppModel, updater: AppUpdater, onFinish: (() -> Void)? = nil) {
        self.model = model
        self.updater = updater
        self.onFinish = onFinish
    }

    private var section: SettingsSection { onFinish == nil ? model.settingsSection : .models }
    private var transcription: TranscriptionModel { model.transcription }
    private var captions: LiveCaptionModel { model.liveCaptions }
    private var preferences: SettingsPreferences { model.settingsPreferences }
    private var matches: [SettingsSection] { SettingsSection.allCases.filter { $0.matches(query) } }
    private var doubao: MeetingSetupStatus {
        MeetingSetup.doubao(inventory: transcription.inventory, verified: transcription.fileConnectionVerified)
    }

    var body: some View {
        HStack(spacing: 0) {
            if onFinish == nil { sidebar; Divider() }
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        switch section {
                        case .general: general
                        case .recording: recording
                        case .models: models
                        case .captions: subtitleSettings
                        case .post: post
                        case .minutes:
                            TextModelSettingsView()
                            SettingsGroup("专有名词") {
                                SettingsRow("人名与术语", detail: "统一项目名称、别名和译名。") { navigate("管理词库", .terms) }
                            }
                        case .terms:
                            ConfirmedTermsView(sessionID: nil)
                            Text("豆包翻译参考已确认译名，Apple 本地翻译采用系统结果。").font(.caption).foregroundStyle(.secondary)
                        case .storage: storage
                        case .about: about
                        }
                    }
                    .padding(.horizontal, 28).padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }.id(section)
                if let onFinish {
                    Divider()
                    HStack { Spacer(); Button("进入资料库", action: onFinish).keyboardShortcut(.defaultAction) }
                        .padding(18)
                }
            }.background(Color(nsColor: .textBackgroundColor))
        }
        .frame(minWidth: onFinish == nil ? 790 : 0, minHeight: onFinish == nil ? 540 : 0)
        .tint(MeetingStyle.accent)
        .onChange(of: appearance) { _, value in value.apply() }
        .onChange(of: section) { _, _ in modal = nil; refreshSetupStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshSetupStatus() }
        .onAppear(perform: refreshSetupStatus)
        .sheet(item: $modal, onDismiss: refreshSetupStatus) { modal in
            switch modal {
            case .setup(let repair): MeetingSetupSheet(model: model, repair: repair)
            case .recording: MeetingSetupRecordingView(model: model)
            case .libraryMaintenance: LibraryMaintenanceView(model: model)
            case .preview:
                VStack(alignment: .leading, spacing: 16) {
                    Text("悬浮窗预览").font(.title2.weight(.semibold))
                    sample
                    HStack { Spacer(); Button("关闭") { self.modal = nil }.keyboardShortcut(.cancelAction) }
                }.padding(24).frame(width: 500)
            }
        }
    }

    private var header: some View {
        HStack {
            Text(section.name).font(.system(size: 24, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Spacer()
            if section == .models, let inventory = transcription.inventory {
                Text("\(inventory.memoryGiB) GB 内存").font(.subheadline).foregroundStyle(.secondary)
            }
            if section == .captions {
                Button { modal = .preview } label: { Label("预览悬浮窗", systemImage: "macwindow") }
            }
        }.padding(.horizontal, 30).padding(.top, 22).padding(.bottom, 22)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("设置").font(.system(size: 17, weight: .semibold)).padding(.leading, 9).padding(.top, 24)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("查找设置", text: $query).textFieldStyle(.plain).focused($searching)
                    .accessibilityLabel("查找设置")
                    .onSubmit { if let first = matches.first { model.settingsSection = first; searching = false } }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清除设置搜索")
                }
            }
            .padding(.horizontal, 9).frame(height: 34).background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(searching ? MeetingStyle.accent : Color.primary.opacity(0.10)))
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(matches) { item in
                        if query.isEmpty && (item == .models || item == .about) { Divider().padding(.vertical, 4) }
                        Button { model.settingsSection = item } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.symbol).font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(section == item ? MeetingStyle.accent : Color.secondary)
                                    .frame(width: 22, height: 22).accessibilityHidden(true)
                                Text(item.name).font(.system(size: 13, weight: section == item ? .semibold : .regular))
                            }
                            .foregroundStyle(section == item ? MeetingStyle.accent : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.vertical, 7)
                            .background(section == item ? MeetingStyle.selection : .clear, in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(section == item ? .isSelected : [])
                    }
                    if matches.isEmpty { Text("没有找到对应设置").font(.caption).foregroundStyle(.secondary).padding(8) }
                }
            }
            Button { returnToLibrary() } label: { Label("返回资料库", systemImage: "chevron.left") }
                .buttonStyle(.plain).foregroundStyle(.secondary).padding(.leading, 8).padding(.bottom, 14)
        }.padding(.horizontal, 13).frame(width: 208).background(MeetingStyle.sidebar)
    }

    private func returnToLibrary() {
        NSApp.keyWindow?.close()
        model.onOpenLibrary?()
    }

    private var general: some View {
        Group {
            SettingsGroup("界面") {
                SettingsRow("外观") {
                    Picker("外观", selection: $appearance) { ForEach(AppAppearance.allCases) { Text($0.name).tag($0) } }
                        .labelsHidden().pickerStyle(.segmented).frame(width: 240)
                }
                Divider()
                SettingsRow("正文字号") { sizePicker("正文字号", selection: $bodySize) }
                Divider()
                SettingsRow("首次使用") {
                    Button("查看引导") { model.showOnboarding(); returnToLibrary() }.disabled(!model.canStart)
                }
            }
            SettingsGroup("键盘快捷键") {
                SettingsRow("打开资料库") { shortcut("⌘ 1") }
                Divider()
                SettingsRow("显示录音悬浮窗") { shortcut("⌘ 2") }
                Divider()
                SettingsRow("打开设置") { shortcut("⌘ 3 / ⌘ ,") }
                Divider()
                SettingsRow("搜索会议") { shortcut("⌘ F") }
            }
        }
    }

    private var recording: some View {
        Group {
            MeetingSetupPermissions()
            SettingsGroup("录音文件") {
                directoryRow
                Divider()
                SettingsRow("保留原始麦克风音轨", detail: "额外保存未经处理的麦克风声音。") {
                    settingToggle("保留原始麦克风音轨", Binding(get: { model.keepRaw }, set: { model.setKeepRaw($0) }))
                        .disabled(model.active || model.operation != nil)
                }
            }
            SettingsGroup("录音结束后") {
                SettingsRow("转写与主稿") { navigate("设置录后转写", .post) }
                Divider()
                SettingsRow("会议纪要") { navigate("设置纪要", .minutes) }
            }
            Button("检查音源并录音") { modal = .recording }.disabled(!model.canStart)
        }
    }

    private var directoryRow: some View {
        SettingsRow("保存位置", detail: model.outputDirectory, symbol: "folder") {
            Button("更改…") { model.chooseDirectory() }.disabled(model.active || model.operation != nil)
        }
    }

    private var models: some View {
        Group {
            SettingsGroup("本地语音模型") {
                SettingsRow("SenseVoice", detail: "实时字幕 · 中文、英语、日语、韩语、粤语", symbol: "captions.bubble") {
                    SettingsStatusLabel(status: senseVoice)
                    setup(senseVoice.usable ? "管理…" : "安装…", .senseVoice)
                }
                ForEach(TranscriptModel.allCases.filter(\.local)) { family in
                    Divider()
                    SettingsRow(family.name, detail: localStatus(family), symbol: "waveform") {
                        let status = MeetingSetup.post(family, inventory: transcription.inventory)
                        if status.usable { SettingsStatusLabel(status: status) }
                        setup(status.usable ? "管理…" : "安装…", .post(family))
                    }
                }
                Divider()
                SettingsRow("Apple 本地翻译", detail: "使用系统语言包 · \(SubtitleLanguage.name(captions.targetLanguage))", symbol: "globe") {
                    setup("管理语言…", .translation(captions.targetLanguage))
                }
            }
            SettingsGroup("连接") {
                SettingsRow("豆包 · 火山引擎", detail: "实时识别、字幕翻译和录后转写", symbol: "bolt") {
                    SettingsStatusLabel(status: doubao)
                    setup("配置…", .doubao)
                }
                if onFinish == nil {
                    Divider()
                    SettingsRow("纪要模型", detail: textModel.label, symbol: "sparkles") { navigate("配置模型", .minutes) }
                }
            }
            Button { transcription.discoverExisting() } label: { Label("查找已有模型…", systemImage: "folder") }
                .disabled(transcription.busy || transcription.updating)
            if let message = transcription.message {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private var post: some View {
        let models = preferences.value.models
        let primary = models.first ?? .qwen
        return Group {
            SettingsGroup("转写方式") {
                SettingsRow("录音结束后自动转写") { settingToggle("自动转写", preference(\.automatic)) }
                Divider()
                SettingsRow("音源识别", detail: preferences.value.recognitionMode == .separate ? "保留系统音频和麦克风的来源。" : "合并处理两路声音，减少资源占用。") {
                    Picker("音源识别", selection: preference(\.recognitionMode)) {
                        Text("分开转写").tag(RecognitionMode.separate)
                        Text("合并转写").tag(RecognitionMode.merged)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 175)
                }
            }.disabled(!preferences.editable)
            SettingsGroup("语音模型") {
                SettingsRow("首选主稿") {
                    readiness(MeetingSetup.post(primary, inventory: transcription.inventory))
                    Picker("首选主稿", selection: Binding(get: { primary }, set: { selected in
                        let alternatives = models.dropFirst().filter { $0 != selected }
                        let previous = models.dropFirst().contains(selected) ? [primary] : []
                        preferences.set(\.models, to: [selected] + previous + alternatives)
                    })) {
                        ForEach(TranscriptModel.allCases) { Text($0.name).tag($0) }
                    }.labelsHidden().frame(width: 140).disabled(!preferences.editable)
                }
                Divider()
                SettingsRow("多模型对照", detail: "为选中的模型保留独立稿件。") {
                    Menu(models.count > 1 ? "已启用" : "选择对照模型") {
                        ForEach(TranscriptModel.allCases.filter { $0 != primary }) { family in
                            Toggle(family.name, isOn: Binding(get: { models.contains(family) }, set: { value in
                                preferences.set(\.models, to: value ? models + [family] : models.filter { $0 != family })
                            }))
                        }
                        if models.count > 1 {
                            Divider()
                            Button("关闭多模型对照") { preferences.set(\.models, to: [primary]) }
                        }
                    }.disabled(!preferences.editable)
                }
                ForEach(models.dropFirst(), id: \.self) { family in
                    Divider()
                    SettingsRow(family.name, detail: "对照稿") { readiness(MeetingSetup.post(family, inventory: transcription.inventory)) }
                }
                Divider()
                SettingsRow("管理模型") { navigate("模型与连接", .models) }
            }
            if models.contains(.doubao) {
                Text("使用豆包转写时会上传录音，按账户用量计费。").font(.caption).foregroundStyle(.secondary)
            }
            if let message = preferences.error {
                Text(message).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            if let error = transcription.inventory?.automaticError {
                Text("上次自动转写未启动：\(error)").font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
        }
    }

    private var subtitleSettings: some View {
        Group {
            sample
            SettingsGroup("语音识别") {
                SettingsRow("显示原文") {
                    settingToggle("显示原文", Binding(get: { captions.enabled }, set: { captions.setEnabled($0) }))
                }
                Divider()
                SettingsRow("识别模型", detail: captions.recognitionProvider == .senseVoice ? "在本机处理，支持中英混合。" : "音频会发送给豆包，按账户用量计费。") {
                    readiness(recognition)
                    Picker("识别模型", selection: Binding(get: { captions.recognitionProvider }, set: { captions.setRecognitionProvider($0) })) {
                        ForEach(LiveRecognitionProvider.allCases) { Text($0.name).tag($0) }
                    }.labelsHidden().frame(width: 178)
                }
            }
            SettingsGroup("字幕翻译") {
                SettingsRow("显示译文") {
                    settingToggle("显示译文", Binding(get: { captions.translationEnabled }, set: { captions.setTranslationEnabled($0) }))
                }
                Divider()
                SettingsRow("目标语言", detail: "原文与目标语言相同时不重复显示。") {
                    Picker("目标语言", selection: Binding(get: { captions.targetLanguage }, set: { captions.setTargetLanguage($0) })) {
                        ForEach(SubtitleLanguage.identifiers, id: \.self) { Text(SubtitleLanguage.name($0)).tag($0) }
                    }.labelsHidden().frame(width: 130)
                }
                Divider()
                SettingsRow("翻译方式", detail: captions.provider == .local ? "按语种准备 Apple 本地语言包。" : "发送字幕文字给豆包，需开通 volc.speech.mt。") {
                    Picker("翻译方式", selection: Binding(get: { captions.provider }, set: { captions.setProvider($0) })) {
                        ForEach(SubtitleTranslationProvider.allCases) { Text($0.name).tag($0) }
                    }.labelsHidden().frame(width: 145)
                    if captions.provider == .local { setup("语言包…", .translation(captions.targetLanguage)) }
                    else { readiness(doubao) }
                }
            }
            SettingsGroup("悬浮窗") {
                SettingsRow("始终置顶") { settingToggle("悬浮窗置顶", $model.panelPinned) }
                Divider()
                SettingsRow("字幕字号") { sizePicker("字幕字号", selection: $captionSize) }
            }
        }
    }

    private var sample: some View {
        let line = SettingsCaptionSample.lines[captions.targetLanguage] ?? SettingsCaptionSample.lines["zh-Hans"]!
        let source = captions.targetLanguage == "en" ? SettingsCaptionSample.lines["zh-Hans"]! : SettingsCaptionSample.lines["en"]!
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("00:32", systemImage: "waveform").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                if model.panelPinned { Image(systemName: "pin.fill").foregroundStyle(MeetingStyle.accent).accessibilityLabel("已置顶") }
                if !captions.anyEnabled { Text("原文和译文均已关闭").font(.callout).foregroundStyle(.secondary) }
            }
            if captions.anyEnabled {
                Text("系统音频").font(.system(size: 10)).foregroundStyle(.secondary)
                if captions.enabled { CompactCaptionLine(text: source, translation: false, size: captionSize) }
                if captions.translationEnabled { CompactCaptionLine(text: line, translation: true, size: captionSize) }
            }
        }
        .padding(.horizontal, 14)
        .frame(width: RecordingPanel.compactWidth, height: captions.compactHeight, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
        .padding(.horizontal, 22).padding(.vertical, 17)
        .frame(maxWidth: .infinity)
        .background { SettingsSampleBackground() }
    }

    private var storage: some View {
        Group {
            SettingsGroup("录音与资料库") {
                directoryRow
                Divider()
                SettingsRow("录音文件夹") {
                    Button("打开文件夹") { NSWorkspace.shared.open(URL(fileURLWithPath: model.outputDirectory)) }
                }
                Divider()
                SettingsRow("最近移出", detail: "\(model.records.filter { $0.removedAt != nil }.count) 场会议") {
                    Button("查看…") { modal = .libraryMaintenance }
                }
                Divider()
                SettingsRow("资料库恢复", detail: "扫描录音文件夹并恢复资料库索引。") {
                    Button("检查与恢复…") { modal = .libraryMaintenance }
                }
                if let ignoredPath = model.latestIgnoredRecoveryPath {
                    Divider()
                    SettingsRow("已忽略的恢复材料") { Button("在 Finder 中查看") { model.revealRecovery(path: ignoredPath) } }
                }
            }
            SettingsGroup("Markdown 导出默认项") {
                SettingsRow("附加其他纪要版本") { settingToggle("附加其他纪要版本", $exportVersions) }
                Divider()
                SettingsRow("附加已确认术语") { settingToggle("附加已确认术语", $exportTerms) }
                Divider()
                SettingsRow("附加运行统计") { settingToggle("附加运行统计", $exportStatistics) }
            }
        }
    }

    private var about: some View {
        Group {
            HStack(spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 63, height: 63)
                VStack(alignment: .leading, spacing: 5) {
                    Text("MeetingTape").font(.title2.weight(.semibold))
                    Text("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")").foregroundStyle(.secondary)
                }
            }.padding(.bottom, 6)
            SettingsGroup("软件更新") {
                SettingsRow("自动检查更新", detail: updater.automaticallyChecks
                    ? "默认每 8 小时检查一次。有新版时提醒，确认后才下载。"
                    : "仅在手动检查时查找新版。") {
                    settingToggle("自动检查更新", Binding(get: { updater.automaticallyChecks }, set: { updater.setAutomaticChecks($0) }))
                        .disabled(!updater.available)
                }
                Divider()
                SettingsRow("版本检查") { Button("检查更新…") { updater.checkForUpdates(nil) }.disabled(!updater.canCheck) }
            }
            SettingsGroup("项目") {
                SettingsRow("开源仓库") { Link("GitHub ↗", destination: URL(string: "https://github.com/patrick-fu/meetingtape")!) }
                Divider()
                SettingsRow("本地数据") { navigate("查看存储位置", .storage) }
            }
        }
    }

    private var recognition: MeetingSetupStatus {
        MeetingSetup.recognition(captions.recognitionProvider, inventory: transcription.inventory, senseVoice: senseVoice)
    }

    private func refreshSetupStatus() {
        senseVoice = MeetingSetup.senseVoice()
        if let settings = try? TextModelConfiguration().load() { textModel = MeetingSetup.minutes(settings) }
        else { textModel = .unavailable("无法读取纪要配置") }
    }

    private func localStatus(_ family: TranscriptModel) -> String {
        if let status = transcription.inventory?.installations.first(where: { $0.model == family }),
           ["installing", "validating", "failed"].contains(status.state) { return status.message }
        guard let installation = transcription.inventory?.settings.installations[family.rawValue], installation.available else {
            return "录后转写 · 4-bit 或 8-bit"
        }
        return installation.profile == "standard" ? "录后转写 · 8-bit" : "录后转写 · 4-bit"
    }

    @ViewBuilder private func readiness(_ status: MeetingSetupStatus) -> some View {
        if let repair = status.repair { setup(repair == .doubao ? "配置连接…" : "安装…", repair) }
        else { SettingsStatusLabel(status: status) }
    }

    private func navigate(_ title: String, _ section: SettingsSection) -> some View {
        Button { model.settingsSection = section } label: { Label(title, systemImage: "chevron.right").labelStyle(.titleAndIcon) }
            .buttonStyle(.link)
    }

    private func setup(_ title: String, _ repair: MeetingSetupRepair) -> some View {
        Button(title) { modal = .setup(repair) }
            .accessibilityLabel("\(title) \(repair.title)")
    }

    private func preference<Value>(_ key: WritableKeyPath<TranscriptionSettings, Value>) -> Binding<Value> {
        Binding(get: { preferences.value[keyPath: key] }, set: { preferences.set(key, to: $0) })
    }

    private func settingToggle(_ title: String, _ binding: Binding<Bool>) -> some View {
        Toggle(title, isOn: binding).labelsHidden().toggleStyle(.switch).controlSize(.small)
    }

    private func sizePicker(_ title: String, selection: Binding<SettingsTextSize>) -> some View {
        Picker(title, selection: selection) { ForEach(SettingsTextSize.allCases) { Text($0.title).tag($0) } }
            .labelsHidden().pickerStyle(.segmented).frame(width: 169)
    }

    private func shortcut(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
            .padding(.horizontal, 7).frame(minWidth: 44, minHeight: 23)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
    }
}

private enum SettingsCaptionSample {
    static let lines = [
        "zh-Hans": "我们会在周五下午三点回顾这次发布。",
        "zh-Hant": "我們會在週五下午三點回顧這次發布。",
        "en": "We’ll review the rollout on Friday at 3 PM.",
        "ja": "金曜日の午後3時にリリースを振り返ります。",
        "ko": "금요일 오후 3시에 출시 결과를 검토합니다.",
        "fr": "Nous ferons le bilan du déploiement vendredi à 15 h.",
        "de": "Wir besprechen die Einführung am Freitag um 15 Uhr.",
        "es": "Revisaremos el lanzamiento el viernes a las 15:00."
    ]
}
