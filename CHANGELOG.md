# Change Log

## v0.6.1 — 2026-12-31

- Fix recording startup failures when Bluetooth headsets switch from playback (A2DP) to voice (HFP) mode. MeetingTape now detects stopped or reconfigured microphone engines immediately, retries transient device-switch open errors, and drains pre-readiness buffers without overflowing the alignment queue.\
  修复蓝牙耳机在启动录音时从播放模式（A2DP）切到语音模式（HFP）导致的起录失败。现在会立刻感知麦克风引擎停机与配置变更、自动重试切换期的瞬时打开错误，并在双路就绪前持续排空预热缓冲，不再触发对齐队列溢出。

## v0.6.0 — 2026-12-31

- Long recordings finish saving sooner. MeetingTape encodes audio in the background after it has been written to disk. If encoding falls behind, the original audio is still available to finish the export.\
  长会议结束后，录音能更快保存。音频先写入磁盘，再在后台编码。如果编码跟不上，保存时仍可用原始音频完成导出。
- The recording panel shows elapsed time, live levels and the state of each audio source. It distinguishes audio interruptions from caption issues and tells you when the recording is being saved.\
  录音浮窗显示时长、实时电平和两路音源状态，分别提示音源中断和字幕故障，停录时显示正在保存。
- Resize the library sidebar, expand long meeting titles and switch between notes, transcripts and live captions. Click a quote to check the source or the play button to hear it. Hover over the waveform to preview a time.\
  资料库侧栏可调宽，长标题可展开。纪要、转写和实时字幕可快速切换。点引号查看出处，点播放键回听原话，鼠标移到波形上即可预览时间。
- Keep the last part of live captions when temporary audio files are removed at the end of a recording. Long transcripts with translations also update faster.\
  修复停录清理临时音频时可能漏掉末尾字幕的问题，提速长篇双语字幕的更新。

## v0.5.2 — 2026-12-20

- Filter MOSS hallucinations that appear across digital or AAC silence, and isolate sub-budget repetition loops as retryable audio chunks.\
  过滤 MOSS 在数字静音或 AAC 静音中产生的幻觉，并将未耗尽 token 预算的重复循环隔离为可重试音频块。
- Preserve normal repeated phrases and segmented decimal values while removing the first hallucinated segment at a silence boundary.\
  保留正常的重复短句和分段小数，同时清除紧贴静音边界出现的第一条幻觉分段。

## v0.5.1 — 2026-12-16

- MeetingTape now checks for updates every eight hours by default and waits for you to select Install Update before downloading. If you turned off automatic checks, they stay off.\
  MeetingTape 默认每 8 小时检查一次更新，只有在你选择「安装更新」后才下载安装包。如果之前关了自动检查，这个设置会保留。
- Look for “有更新” in the menu bar to review a new version. If recording or another task interrupts a scheduled check, MeetingTape checks again when idle.\
  菜单栏出现「有更新」时，点开即可查看新版本。录音或其他任务期间错过的自动检查，会在空闲后补查。
- Use Remind Me Later or Skip This Version to control reminders. You can still find a skipped release by checking manually.\
  可以选择「稍后提醒我」或「跳过这个版本」。手动检查更新时，仍可看到跳过的版本。

## v0.5.0 — 2026-12-15

- Search recording titles, transcripts and meeting notes together. Filter by open action items, including plain lines and numbered lists under Action items. Restore removed recordings or reconnect missing audio without losing the meeting.\
  在资料库中一起搜索标题、转写和纪要。按待办筛选时，也能找到「待办事项」下的普通段落和编号列表。移出的会议可以恢复，录音文件搬家后可以重新关联。
- Keep drafts across meetings and restarts. Follow a citation to the original words, listen back, and save corrections as a new version. Markdown exports flag older drafts and identify other versions in the appendix.\
  跨会议、重启后保留纪要草稿。从引文跳到原话回听，修订后另存新版本。导出 Markdown 时，旧稿会显示提醒，附录会标明各版来源和核对状态。
- Choose local or cloud speech recognition during setup. Check what translation needs and see when automatic meeting notes still need a model. Settings now group recording, captions, transcription and export options by task.\
  首次使用时可选择本地或云端语音识别，查看翻译所需的配置，并在自动纪要缺少模型时得到提醒。设置按录音、字幕、转写和导出等用途分区。
- See which audio source was interrupted in the floating panel. Read bilingual captions with matching timestamps, review earlier lines, and return to the latest caption.\
  悬浮窗会分开提示麦克风和系统音频中断。可按时间对照双语字幕，回看之前的内容，再回到最新一句。

## v0.4.6 — 2026-12-14

- Improve desktop scrolling and search responsiveness by isolating library, detail, and transcription observation state, caching filtered sidebar rows and date formatting, off-loading transcript comparison and segment lookup to background tasks, and precomputing detail row rendering.\
  优化桌面端滚动与搜索响应性能：拆分资料库、详情页与转写的可观察状态以收敛重绘范围，缓存侧边栏筛选排序结果与日期格式化，将转写对照索引与检索迁至后台线程，并预计算详情行渲染结果。
- Harden playback synchronization and live transcription updates by coalescing progress ticks, guarding stale EOF callbacks and pause state, and preserving active scroll expansion state across external or CLI-driven transcript refreshes.\
  加固音频播放与转写状态的同步可靠性：合并播放进度刷新、拦截过期结束回调并同步暂停位置，同时在外部或 CLI 刷新转写结果时正确同步当前视图并保留无关的阅读状态。
- Isolate application storage paths cleanly across tests and subprocess transcription helpers so automated unit, UI, and end-to-end suites never touch real user library data.\
  完整隔离测试与转写子进程的应用存储路径，确保单元、界面与端到端测试套件在独立临时目录运行，不再触碰真实用户资料库数据。

## v0.4.5 — 2026-12-10

- Decouple interrupted recording recovery from starting new recordings: historical or background recovery now runs automatically at low QoS in the background with sidebar progress and retry/dismiss cards, while zero-frame empty recovery directories are cleaned safely without blocking.\
  将异常中断录音的恢复流程与开始新录音彻底解耦：历史或遗留的未完成录音改为在后台低优先级自动恢复并在侧边栏展示进度、重试与忽略卡片，零帧空恢复目录则安全自动清理，不再阻塞发起新录音。
- Surface non-blocking interruption alerts in both the recording panel and library when an active recording fails mid-session, reconciling recovery state across external CLI completions or session switches while immediately unlocking Start Recording.\
  当前录音意外中断时，在录音面板与资料库同步给出醒目的非阻塞提醒，并在外部恢复完成或切换会话时自动收敛状态，同时立即解锁“开始录音”。
- Harden recovery discovery, lock inspection, and empty-directory cleanup with anchored `O_NOFOLLOW` directory handles and non-blocking FIFO checks, unify the primary record action across the window, menu bar, and onboarding, and guard app updates and exit flush against in-flight background recovery.\
  通过锚定目录与 `O_NOFOLLOW`、非阻塞锁检查加固恢复目录扫描与空目录清理的安全性，统一主窗口、菜单栏与引导页的主录音按钮状态，并在应用更新安装与退出落盘前等待后台恢复完成。

## v0.4.4 — 2026-12-09

- Eliminate live-caption storage write amplification during long recordings using an in-memory session cache, an append-only observation sidecar, throttled flushes, and multi-instance file-locked monotonic merging.\
  通过会话内存缓存、追加式观测日志、节流落盘与多实例文件锁单调合并，消除长录音实时字幕的存储写放大问题。
- Replace idle 500 ms Desktop CLI subprocess polling with in-process host transport, self-healing directory watchers, cached transcript and Keychain reads, and decoupled update checks so the idle app spawns zero subprocesses and avoids unnecessary CPU wakeups.\
  将桌面端空闲时的 500 ms CLI 子进程轮询改为进程内宿主通信、自愈目录监听、转写结果与钥匙串状态缓存及解耦更新检测，空闲状态下不再拉起子进程并显著降低 CPU 唤醒。
- Add `manifest.json` fast-path checks with incremental audio span validation and window-state diffing to reduce redundant disk and UI work.\
  为音频读取增加 `manifest.json` 快速路径与增量片段校验，并为窗口同步增加状态比对，减少冗余磁盘与界面刷新。

## v0.4.3 — 2026-12-03

- Reconnect a disconnected or stalled system audio or microphone source independently, keeping the other source recording and preserving audio already captured.\
  系统音频或麦克风断开或停止送入音频时，单独重连受影响的音源，另一音源继续录制，已采集音频保留。
- Show progress while saving recoverable audio and open the saved recording in the library.\
  保存可恢复的录音时显示进度，保存完成后在资料库中打开该录音。

## v0.4.2 — 2026-11-30

- Short-circuit pure digital-silence chunks (peak <= -80.8 dBFS) before invoking local transcription models, while preserving valid sub-sample tail slices on 48/44.1 kHz recordings and rejecting unexpected zero-frame audio output.\
  本地转写前跳过纯数字静音块（峰值 <= -80.8 dBFS），避免静音触发 MOSS 幻觉循环与误报部分完成；同时正确处理 48/44.1 kHz 短尾块并拒绝异常零帧输出。
- Strip leaked MOSS structural tags and discard tag-only parsed segments while preserving literal bracketed text, recovering unfinished trailing speech at chunk precision, and validating clipped segment ranges.\
  清理 MOSS 泄漏的结构标签并过滤仅含标签的解析段，同时保留正文中的字面方括号内容、在块级精度下恢复未闭合尾句，并校验裁剪后的时间段范围。
- Scope failed and partial model alerts in the transcript view to the currently selected model tab, keeping an orange warning badge on unselected tabs and resetting view state when switching tasks.\
  转写详情页的失败与部分完成告警仅展示当前选中模型，未选中模型保留橙色提示角标，切换任务时自动重置阅读与展开状态。

## v0.4.1 — 2026-11-26

- Skip individual local audio chunks that exhaust the Qwen or MOSS decoder budget so remaining audio still completes as a partial transcript, with skipped intervals reported in status and Markdown export and targeted on retry.\
  本地 Qwen 或 MOSS 单个音频块耗尽生成上限时跳过该块并继续转写其余部分，结果保留为部分完成，状态与 Markdown 导出注明跳过区间，重试仅重跑跳过块。
- Distinguish local inference lock contention from active recording priority so queued transcription tasks show a dedicated queued state instead of the recording-priority notice, and use shared lock probes to reduce contention.\
  区分本地推理锁排队与录音优先让路，排队任务不再误显为“录音优先，转写等待中”，并改用共享锁探测减少并发竞争。

## v0.4.0 — 2026-11-12

- Add SenseVoice on-device live captions, with installation and repair from Settings or CLI.\
  新增 SenseVoice 本地实时字幕，可从设置或 CLI 安装、验证与修复模型。
- Keep translation work across caption reconnects and setting changes; complete missing translations after restart as a separate version.\
  字幕重连或切换设置时保留翻译任务，重启后可补齐缺失译文并保存为独立版本。
- Generate editable meeting notes with version history and citations back to the transcript and audio, using local or BYOK text models.\
  支持用本地或自备 Key 的文字模型生成可编辑会议纪要，保留版本历史，引用可定位到原文与录音。
- Confirm names, terms, aliases, and translations for one recording or the whole library.\
  支持确认人名、术语、别名与译名，可应用于单份录音或整个资料库。
- Show per-source recognition and translation timing, request states, and local runner CPU and memory in the App, CLI, and Markdown export.\
  App、CLI 与 Markdown 导出统一展示分音源识别及翻译耗时、请求状态，以及本地识别进程的 CPU 与内存开销。
- Keep long captions on the latest words in the compact window, preserve full history, and convert Chinese captions to the selected script.\
  小窗长字幕跟随最新文字，保留完整历史，并按所选简繁体显示中文字幕。
- Finish local-caption connections after stopping so exports and normal App shutdown can complete.\
  修复停止录音后本地字幕连接无法收尾、进而阻塞导出或正常退出的问题。
- Report an error when local MOSS decoding exhausts its generation budget instead of publishing repeated text as a successful transcript.\
  本地 MOSS 解码耗尽生成额度时明确报错，不再将重复文本作为成功转写结果。

## v0.3.0 — 2026-11-06

- Start with a guided sample, recording permissions, and model setup. Skip setup when ready, or reopen it from General settings.\
  首次使用可分步体验示例、了解录音权限并配置模型；可稍后设置，也可从通用设置重新进入。
- Keep pending model and recording preferences in sync between onboarding and Settings.\
  首次引导与设置窗共享未保存的模型和录音偏好，切换入口继续编辑。
- Read earlier captions without new content pulling you to the bottom. A new-caption hint takes you back to the latest text and resumes following.\
  回看历史字幕时保留阅读位置；出现新内容时轻提示，点击回到最新并恢复跟随。
- Remember the caption window position for each display and keep restored windows within the visible screen area.\
  按显示器记忆字幕窗位置，重开恢复时保持窗口处于屏幕可见区域。

Local builds, automated checks, and native UI verification are documented in the [first-use](docs/verification/first-use.md) and [caption-window](docs/verification/caption-window.md) records, including remaining hardware checks.\
本地构建、自动化检查和原生界面验收见[首次使用](docs/verification/first-use.md)与[字幕窗](docs/verification/caption-window.md)记录，包含待补的实机检查。

## v0.2.3 — 2026-11-03

- Reduce runaway repetition in local Qwen transcription with a mild repetition penalty and a generation budget based on audio duration.\
  为本地 Qwen 转写加入轻度重复惩罚，并按音频时长限制生成长度，减少异常复读。
- Report an error when Qwen exhausts its generation budget, preserve completed chunks and diagnostics, and let you retry from the unfinished chunk.\
  Qwen 耗尽生成额度时明确报错，保留已完成分块与诊断信息，可从未完成的音频块继续重试。

## v0.2.2 — 2026-11-03

- Blend the library and Settings title bars into their content in dark mode, matching the unified appearance in light mode. Keep native window controls and content spacing when switching appearance or reopening windows.\
  修复资料库与设置窗在深色模式下顶部色带分割的问题，标题栏与正文融合，浅色外观保持一致。切换外观、关闭重开时保留原生窗口按钮和正文间距。

## v0.2.1 — 2026-11-03

- Fix recording startup failing when microphone preparation is slow, including Bluetooth format changes. Audio enters the recording queues after both devices are prepared; preparation time is excluded from the recording start.\
  修复麦克风准备较慢时录音启动溢出的问题，涵盖蓝牙格式切换触发的等待。两路设备准备完成后再接收音频，准备耗时不再计入录音起点。

- Keep the same receiving sequence when capture restarts after sleep, and re-enable replacement streams during device recovery.\
  睡眠后重新启动采集沿用同一接收顺序，设备重建后的音源继续开启接收。

- Hide “Recover Recording” when the committed recovery timeline is empty. Keep the original recording failure visible if a recovery attempt fails, and preserve the recovery materials.\
  已提交恢复时间线为空时隐藏“恢复录音”；恢复失败时保留最初录音错误，恢复材料继续留存。

Runtime device switching, physical sleep/wake, and existing audio-quality and hardware acceptance gaps remain tracked separately. No change to transcription providers or credential storage.\
运行中设备切换、物理睡眠唤醒及既有音质和硬件验收缺口继续单独跟踪。转写服务与凭据存储保持原有行为。

## v0.2.0 — 2026-11-03

- Add an independent global settings window. Open it from the library, menu bar, or ⌘, and navigate General, Recording, Models, Live Captions, Storage & Export, and About.\
  新增独立全局设置窗，可从资料库、菜单栏或 ⌘, 打开，统一管理通用、录音、模型、实时字幕、存储与导出、关于。

- Group live-transcription setup, default post-recording models, and subtitle translation by purpose. Keep independent transcripts from multiple post-recording models and choose a primary transcript.\
  按用途管理实时转写设置、录后默认模型和字幕翻译；录后支持多模型对照及主稿优先顺序。

- Manage Doubao BYOK connections, installed local models, recommended model versions, and translation language packs in one place. A replacement key is tested before it is saved to Keychain; a failed test leaves the existing key unchanged.\
  集中管理豆包 BYOK、本地已安装模型、推荐版本和翻译语言包。更新 Key 时先测试再存入钥匙串，测试失败保留原凭据。

- Add light, dark, and system appearance options, plus a default for including other transcript versions in Markdown exports. Recording, caption, and update preferences use the existing app services.\
  支持浅色、深色和跟随系统外观；新增 Markdown 默认附加其他稿件版本的选项，录音、字幕和更新偏好接入现有功能。

- Fix pending preference edits being lost during background refresh, and allow an unavailable model to be removed from a multi-model selection while keeping at least one model selected.\
  修复后台刷新可能丢失未保存编辑的问题；支持从多选中移除不可用模型，同时保留至少一个所选模型。

Apple Silicon, macOS 14.2 or later. Apple local text translation requires macOS 26 and installed language packs. The connection test checks file-transcription request acceptance; live transcription and text translation need their own service permissions. Existing audio, device, sleep, first-run permission, and window-coverage limitations remain documented in the acceptance records.\
支持 Apple Silicon、macOS 14.2 及以上。Apple 本地文字翻译需要 macOS 26 和已安装的语言包。连接测试只验证文件转写请求被接受，实时转写与文字翻译需分别开通服务。音频、设备、睡眠、首次权限及窗口场景的既有验证边界继续见验收记录。

## v0.1.0

- 新增 Sparkle 自动更新：后台检查与下载，在正常退出时安装；菜单提供检查更新与自动更新开关。
- 录音、保存、模型安装及后台转写未完成时延后安装；手动安装的重试会重新检查任务状态并保护新录音入口。
- 使用 HTTPS 更新源和 Ed25519 签名，下载后先验签再解包；App、内嵌组件和更新制品保留 Developer ID 签名与公证流程。
- 版本按 SemVer 发布，当前为 0.1.0；后续更新保留录音、资料库、模型与 BYOK 设置。独立 CLI 继续手动更新。
- 豆包云端文字翻译已用现有项目 API Key 完成中英互译与目标语言跳过测试；本次账户旧版 Token 路径仍报未授权，不将其解释为接口不支持旧版认证。

旧版未内置更新器，需要手动安装本版一次。现场 AEC、短暂麦克风断档、睡眠/唤醒、全新机器首次权限、最低系统实机及完整窗口矩阵的既有验收缺口继续保留，详见 `docs/feature-acceptance.md`。

## v0.1.0-beta.2

- 保留立体声的两路独立回声参考，修复参考被平均为单路后无法分别建模左右声学路径的问题。

确定性双声源对照的参考相关残留降低约 26 dB，单声道对照结果不变；这不是物理外放 AEC 或真人双讲已通过的结论。既有设备、权限与声学验收边界继续保留，详见 `docs/feature-acceptance.md`。

## v0.1.0-beta.1

- 原生 macOS 录音和资料库；系统音频保留左声道，处理后的麦克风保留右声道，处理失败如实降级。
- 默认分音源转写，可选择合并；Qwen、MOSS 与豆包各自保留正文、失败重试和运行观测。
- 实时转写与基础字幕翻译分别开关，支持 Apple 本地文字翻译及手选豆包 BYOK，保留缺失区间和目标语言变化。
- 196 宽的字幕悬浮窗支持展开、收起和取消置顶；资料库与 CLI 可导出主稿、其他版本和运行明细。
- 新增黑白字幕气泡 App 图标，包含 Retina 与小尺寸资源。
- 修复历史字幕读取失败后的原稿覆盖、单路失败无法重连及迟到重试影响新录音的问题。
- 正文文件缺失时明确标记音源，保留其他可读取正文；修复重叠讲话时小窗停留在旧短句的问题。
- 单路正文损坏时保留其他音源及可恢复的部分稿；缺失旧稿不再阻断独立完好主稿导出，并保留失败任务的状态记录。
- 运行明细的总耗时计入各音源的排队时间；多路统计保持在同一张表中，资源测量范围另列说明。

首版面向 Apple Silicon。Apple 本地文字翻译需要 macOS 26 与系统语言包；豆包文字翻译另需 `volc.speech.mt` 资源权限，当前测试账户尚未完成正向验收。AEC、长录音、设备/睡眠、最低系统实机及跨 Space/全屏缺口见 `docs/local-verification.md` 与 `docs/feature-acceptance.md`；预发布不代表这些检查通过。
