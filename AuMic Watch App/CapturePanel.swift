import SwiftUI

/// The stop control is outside scrolling telemetry and has its own stable layout.
struct CapturePanel: View {
    let phase: RecordingLifecycle.Phase
    let ready: Bool
    let level: Float
    let seconds: Double
    let received: Int
    var usesBluetooth = false
    let message: String
    let wakeBeforeStopping: Bool
    var preview = false
    var onStopPressChanged: (Bool) -> Void = { _ in }
    let onStop: () -> Void
    let onCancel: () -> Void
    var showsDraftSend = false
    var onSend: () -> Void = {}

    var body: some View {
        VStack(spacing: 8) {
            ScrollView {
                VStack(spacing: 5) {
                    Text(preview ? "布局预览 · 未录音" : phase == .finishing ? "已停录" : phase == .recording ? (ready ? "可以讲话" : "准备收音…") : phase.rawValue)
                        .font(.headline).foregroundStyle(ready ? .green : .primary)
                    ProgressView(value: level).tint(.green).accessibilityLabel("麦克风电平")
                    Text(usesBluetooth ? String(format: "%.1f秒", seconds) : String(format: "%.1f秒 · 已收%d片", seconds, received))
                        .font(.caption).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                    Text(wakeBeforeStopping && phase == .recording ? "仍在采集 · 抬腕唤醒后点停止" : message)
                        .font(.caption2).fixedSize(horizontal: false, vertical: true)
                    // Recovery is available while connecting or awaiting acknowledgement.
                    if phase != .recording {
                        Button("取消并恢复", action: onCancel)
                            .accessibilityIdentifier("cancelCapture")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            StopControl(phase: phase, onStop: onStop, onPressChanged: onStopPressChanged)
                .equatable()
                .fixedSize(horizontal: false, vertical: true)
            if showsDraftSend && (phase == .recording || phase == .finishing) {
                DraftSendButton(action: onSend)
            }
        }
        .padding(.horizontal, 8)
    }
}

struct DraftSendButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "paperplane")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .background(.quaternary, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("发送")
        .accessibilityHint("点按 Mac 上 Codex 的发送按钮")
    }
}

/// This view intentionally depends only on phase. Its callbacks capture the same
/// RecorderModel for its entire lifetime, so telemetry updates need not rebuild it.
private struct StopControl: View, Equatable {
    let phase: RecordingLifecycle.Phase
    let onStop: () -> Void
    let onPressChanged: (Bool) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.phase == rhs.phase }

    var body: some View {
        Button(action: onStop) {
            Text(phase == .finishing ? "已停录，确认中" : phase == .connecting ? "准备中…" : "停止采集")
                .font(.headline)
                .frame(maxWidth: .infinity).frame(height: 56)
                .contentShape(Rectangle())
        }
        .buttonStyle(StopButtonStyle(enabled: phase == .recording, onPressChanged: onPressChanged))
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
            .background(enabled ? (configuration.isPressed ? Color.orange : Color.red) : Color.gray,
                        in: RoundedRectangle(cornerRadius: 16))
            .contentShape(Rectangle())
            .onChange(of: configuration.isPressed) { _, pressed in onPressChanged(pressed) }
    }
}
