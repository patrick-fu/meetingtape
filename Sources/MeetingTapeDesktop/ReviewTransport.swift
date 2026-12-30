import SwiftUI

struct ReviewTransport: View {
    let model: AppModel
    let item: RecordingItem
    let token: UUID?
    let enabled: Bool
    @State private var tracks = false
    @State private var hover: CGFloat?

    private var playback: PlaybackState { model.playback }
    private var duration: Double { max(0.001, playback.duration > 0 ? playback.duration : item.snapshot.elapsedSeconds) }

    var body: some View {
        VStack(spacing: 9) {
            if tracks {
                Group {
                    HStack {
                        Text("系统音频").frame(width: 60)
                        RecordedWave(levels: playback.waveform.system, color: MeetingStyle.accent)
                    }
                    HStack {
                        Text("麦克风").frame(width: 60)
                        RecordedWave(levels: playback.waveform.microphone, color: .blue)
                    }
                }.font(.caption).frame(height: 21)
            }
            HStack(spacing: 12) {
                Button { move(to: playback.seconds - 10) } label: { Image(systemName: "gobackward.10") }.accessibilityLabel("后退 10 秒")
                Button { model.togglePlayback(selectionToken: token) } label: {
                    Image(systemName: playback.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 16)).foregroundStyle(Color(nsColor: .textBackgroundColor))
                        .frame(width: 39, height: 39).background(MeetingStyle.accent, in: Circle())
                }.accessibilityLabel(playback.playing ? "暂停" : "播放").help("播放或暂停  空格")
                Button { move(to: playback.seconds + 10) } label: { Image(systemName: "goforward.10") }.accessibilityLabel("前进 10 秒")
                Text(recordingTime(playback.seconds)).font(.system(size: 12, weight: .medium).monospacedDigit())
                timeline
                Text(recordingTime(duration)).font(.system(size: 12, weight: .medium).monospacedDigit()).foregroundStyle(.secondary)
                Menu {
                    ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { value in
                        Button { model.playbackRate = value } label: {
                            if model.playbackRate == value { Label(value.formatted() + "×", systemImage: "checkmark") }
                            else { Text(value.formatted() + "×") }
                        }
                    }
                } label: {
                    Text(model.playbackRate.formatted() + "×").font(.system(size: 12, weight: .semibold)).frame(width: 49, height: 27)
                        .background(.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                }.menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize().accessibilityLabel("播放速度")
                Button { tracks.toggle() } label: { Image(systemName: "slider.horizontal.3") }
                    .accessibilityLabel(tracks ? "收起双轨波形" : "展开双轨波形")
            }.font(.system(size: 16)).buttonStyle(.plain).disabled(!enabled)
        }.padding(.horizontal, 22).padding(.vertical, 15)
    }

    private var timeline: some View {
        let wave = playback.waveform
        let values = zip(wave.system, wave.microphone).map { max($0, $1) }
        return GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                if values.isEmpty {
                    Capsule().fill(.tertiary).frame(height: 3)
                } else {
                    RecordedWave(levels: values, color: .secondary.opacity(0.46))
                    RecordedWave(levels: values, color: MeetingStyle.accent)
                        .mask(alignment: .leading) { Rectangle().frame(width: width * min(1, playback.seconds / duration)) }
                }
                Rectangle().fill(MeetingStyle.accent).frame(width: 2).offset(x: width * min(1, playback.seconds / duration))
                if let hover, enabled {
                    let x = min(width, max(0, hover))
                    Rectangle().fill(.secondary).frame(width: 1).offset(x: x)
                    Text(recordingTime(x / max(width, 1) * duration))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Color(nsColor: .textBackgroundColor))
                        .frame(width: 64, height: 22).background(Color.primary, in: Capsule())
                        .offset(x: max(0, min(width - 64, x - 32)), y: -31)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case let .active(location) = phase { hover = location.x }
                else { hover = nil }
            }
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                guard enabled else { return }
                move(to: drag.location.x / max(width, 1) * duration)
            })
        }.frame(height: 28)
            .accessibilityElement(children: .ignore).accessibilityLabel("播放位置")
            .accessibilityValue(recordingTime(playback.seconds) + " / " + recordingTime(duration))
            .accessibilityAdjustableAction { direction in
                move(to: playback.seconds + (direction == .increment ? 5 : -5))
            }
    }

    private func move(to time: Double) {
        guard enabled else { return }
        let clamped = min(duration, max(0, time))
        if playback.duration > 0 { model.seek(clamped, selectionToken: token) }
        else { model.locateSegment(clamped, selectionToken: token) }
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
