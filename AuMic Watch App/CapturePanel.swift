import SwiftUI

/// Balanced A. Positions are screen coordinates, converted from text baselines to centers.
struct WatchControlLayout {
    private let compact: Bool
    private let scale: CGFloat
    private let inset: CGFloat

    init(size: CGSize) {
        compact = size.width < 200
        let reference: CGFloat = compact ? 223 : 248
        scale = min(1, size.height / reference)
        inset = max(0, (size.height - reference) / 2)
    }

    private func y(_ small: CGFloat, _ large: CGFloat) -> CGFloat {
        inset + (compact ? small : large) * scale
    }

    var start: CGFloat { (compact ? 72 : 76) * scale }
    var stop: CGFloat { (compact ? 64 : 68) * scale }
    var titleY: CGFloat { y(54, 60) }
    var startY: CGFloat { y(109, 122) }
    var hintY: CGFloat { y(159, 175) }
    var sendY: CGFloat { y(194, 212) }
    var waveY: CGFloat { y(78, 89) }
    var timerY: CGFloat { y(113, 123) }
    var stopY: CGFloat { y(173, 191) }
}

/// Place the controls relative to the physical dial, independent of the toolbar.
struct CapturePanel: View {
    let phase: RecordingLifecycle.Phase
    let ready: Bool
    let waveform: WaveformHistory
    let seconds: Double
    let received: Int
    var usesBluetooth = false
    let message: String
    let wakeBeforeStopping: Bool
    var preview = false
    var pinchToStop = false
    var onStopPressChanged: (Bool) -> Void = { _ in }
    let onStop: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 9) {
            if phase == .finishing {
                TimelineView(.animation(minimumInterval: 0.15)) { time in
                    let active = Int(time.date.timeIntervalSinceReferenceDate * 6) % 3
                    HStack(spacing: 6) {
                        ForEach(0..<3, id: \.self) { i in
                            Rectangle().fill(Color(red: 0.61, green: 0.73, blue: 0.91))
                                .frame(width: 5, height: 5).opacity(i == active ? 1 : 0.38)
                        }
                    }
                }.padding(.bottom, 16)
                Text("等待传输完成").font(.system(size: 15, weight: .medium))
            } else if phase == .connecting {
                ConnectingView()
            } else {
                GeometryReader { geo in
                    let layout = WatchControlLayout(size: geo.size)
                    let x = geo.size.width / 2
                    LiveMeter(history: waveform)
                        .frame(width: 88, height: 30)
                        .position(x: x, y: layout.waveY)
                    Group {
                        if ready {
                            Text(String(format: "%02d:%02d", Int(seconds)/60, Int(seconds)%60))
                                .font(.system(size: geo.size.width < 200 ? 28 : 30)).monospacedDigit()
                        } else { Text("准备收音…").font(.callout) }
                    }.position(x: x, y: layout.timerY)
                    StopControl(diameter: layout.stop, phase: phase, pinchToStop: pinchToStop && ready, onStop: onStop, onPressChanged: onStopPressChanged)
                        .equatable().fixedSize()
                        .position(x: x, y: layout.stopY)
                }
            }
        }.ignoresSafeArea()
    }
}

private struct LiveMeter: View {
    let history: WaveformHistory
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 0.1 : 1.0 / 30, paused: dimmed)) { _ in
            let bars = history.bars(at: .now)
            Canvas { context, size in
                for (i, value) in bars.enumerated() {
                    let x = size.width / 2 + CGFloat(i - 8) * 5.15
                    let half = (1.25 + 23 * CGFloat(value)) / 2
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: size.height / 2 - half))
                    path.addLine(to: CGPoint(x: x, y: size.height / 2 + half))
                    context.opacity = 0.56 + Double(i) * 0.027
                    context.stroke(path, with: .color(Color(red: 0.212, green: 0.455, blue: 0.851)),
                                   style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                }
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Its callbacks capture the same
/// RecorderModel for its entire lifetime, so telemetry updates need not rebuild it.
private struct StopControl: View, Equatable {
    let diameter: CGFloat
    let phase: RecordingLifecycle.Phase
    let pinchToStop: Bool
    let onStop: () -> Void
    let onPressChanged: (Bool) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.diameter == rhs.diameter && lhs.phase == rhs.phase && lhs.pinchToStop == rhs.pinchToStop }

    var body: some View {
        Button(action: onStop) {
            RoundedRectangle(cornerRadius: diameter * 0.052).fill(Color(red: 1, green: 0.615, blue: 0.58))
                .frame(width: diameter * 0.28, height: diameter * 0.28)
                .frame(width: diameter, height: diameter).contentShape(Circle())
        }.accessibilityLabel("停止录音")
        .buttonStyle(StopButtonStyle(enabled: phase == .recording, onPressChanged: onPressChanged))
        .handGestureShortcut(.primaryAction, isEnabled: pinchToStop && phase == .recording)
        .disabled(phase != .recording)
        .accessibilityIdentifier("stopCapture")
    }
}

/// Keep standard Button hit testing and accessibility. The recorder stops on
/// a recognized press-down; the ordinary action remains an idempotent fallback
/// for accessibility activation. No competing tap/drag recognizer is installed.
private struct StopButtonStyle: ButtonStyle {
    let enabled: Bool
    let onPressChanged: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .background(configuration.isPressed ? Color.orange : Color(red: 0.19, green: 0.12, blue: 0.14), in: Circle())
            .contentShape(Circle())
            .onChange(of: configuration.isPressed) { _, pressed in onPressChanged(pressed) }
    }
}
