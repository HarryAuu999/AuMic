import SwiftUI

struct ContentView: View {
    @StateObject private var recorder = RecorderModel()
    @AppStorage("useBluetoothForCapture") private var useBLEForCapture = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var luminanceReduced
    #if DEBUG
    @State private var previewStopped = false
    #endif
    var body: some View {
        Group {
            #if DEBUG
            if CommandLine.arguments.contains("--layout-check") {
                // Read-only visual QA on the actual display; never starts microphone/network.
                CapturePanel(phase: previewStopped || CommandLine.arguments.contains("--layout-stopped") ? .finishing : .recording,
                             ready: true, level: 0.4, seconds: 12.3, received: 24,
                             message: "", wakeBeforeStopping: false, preview: true,
                             onStop: { previewStopped = true }, onCancel: {}, showsDraftSend: true)
            } else { normalContent }
            #else
            normalContent
            #endif
        }
        #if DEBUG
        .task {
            if CommandLine.arguments.contains("--check-ble-connection") {
                await recorder.probeBluetoothLink()
            } else if !useBLEForCapture && CommandLine.arguments.contains("--check-connection") {
                recorder.probe()
            }
        }
        #endif
        .onChange(of: useBLEForCapture) { _, enabled in
            recorder.resetTransportStatus()
            updateBluetoothStandby(enabled, phase: scenePhase)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            recorder.sceneChanged(phase)
            updateBluetoothStandby(useBLEForCapture, phase: phase)
        }
    }
    private func updateBluetoothStandby(_ enabled: Bool, phase: ScenePhase) {
        #if DEBUG
        if CommandLine.arguments.contains("--layout-check") ||
            CommandLine.arguments.contains("--check-ble-connection") { return }
        #endif
        recorder.setBluetoothStandby(enabled: enabled, phase: phase)
    }
    @ViewBuilder private var normalContent: some View {
        if recorder.captureInProgress {
            CapturePanel(phase: recorder.state, ready: recorder.readyToSpeak, level: recorder.level,
                         seconds: recorder.seconds, received: recorder.received, usesBluetooth: useBLEForCapture,
                         message: recorder.draftSendStatus ?? recorder.message,
                         wakeBeforeStopping: luminanceReduced || scenePhase != .active,
                         onStopPressChanged: { recorder.stopPressChanged($0) },
                         onStop: { recorder.stop() }, onCancel: { recorder.cancel() },
                         showsDraftSend: useBLEForCapture || !recorder.localOnly,
                         onSend: { sendDraft() })
        } else {
            ScrollView {
                VStack(spacing: 9) {
                    Text("AuMic · \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")").font(.headline)
                    Text(recorder.state.rawValue).foregroundStyle(recorder.state == .failed ? .red : .green)
                    Text(recorder.draftSendStatus ??
                         (useBLEForCapture && recorder.state == .idle && recorder.bleReceivedFrames == nil
                          ? "通过蓝牙直连 Mac" : recorder.message))
                        .font(.caption2).fixedSize(horizontal: false, vertical: true)
                    Button(!useBLEForCapture && recorder.localOnly ? "10秒本地检查" : "开始采集") {
                        recorder.start(useBluetooth: useBLEForCapture)
                    }.disabled(recorder.busy)
                    if recorder.showsFinishedDraftAction {
                        DraftSendButton(action: sendDraft)
                    }
                    Toggle("蓝牙传输", isOn: $useBLEForCapture)
                        .disabled(recorder.busy)
                        .accessibilityHint("关闭时使用 Wi-Fi")
                    #if DEBUG
                    if !useBLEForCapture {
                        Button("测试连接") { recorder.probe() }.disabled(recorder.busy)
                        Toggle("只检查麦克风", isOn: $recorder.localOnly).font(.caption2).disabled(recorder.busy)
                        Picker("分片", selection: $recorder.batchMS) {
                            Text("200ms").tag(200)
                            Text("250ms").tag(250); Text("500ms").tag(500); Text("1000ms").tag(1000)
                        }.disabled(recorder.busy)
                        Text(String(format: "%.1f秒 · 已收%d片\n排队%.1fs · RTT%.0fms", recorder.seconds, recorder.received, recorder.queuedSeconds, recorder.rtt)).font(.caption2)
                    }
                    if let ms = recorder.firstAckMS {
                        Text(String(format: "首确认%.0fms · 峰值排队%.1fs", ms, recorder.queueHighWater)).font(.caption2)
                    }
                    #endif
                    if !useBLEForCapture {
                        Text("HTTP未加密 · 仅测试句").font(.caption2).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 6)
            }
        }
    }

    private func sendDraft() {
        recorder.sendDraft(useBluetooth: useBLEForCapture)
    }
}
