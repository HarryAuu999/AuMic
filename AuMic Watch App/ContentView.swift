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
                             ready: true, waveform: WaveformHistory(), seconds: 12.3, received: 24,
                             message: "", wakeBeforeStopping: false, preview: true,
                             onStop: { previewStopped = true }, onCancel: {})
            } else { normalContent }
            #else
            normalContent
            #endif
        }
        #if DEBUG
        .task {
            if CommandLine.arguments.contains("--observe-existing-ble") {
                await recorder.observeExistingBluetoothLink()
            } else if CommandLine.arguments.contains("--check-ble-connection") {
                await recorder.probeBluetoothLink()
            } else if !useBLEForCapture && CommandLine.arguments.contains("--check-connection") {
                recorder.probe()
            }
        }
        #endif
        .onOpenURL { url in
            guard url.absoluteString == "aumic://open", !recorder.captureInProgress else { return }
            showPinchTip = false
            diagnostics = false
            settings = false
        }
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
            CommandLine.arguments.contains("--check-ble-connection") ||
            CommandLine.arguments.contains("--observe-existing-ble") { return }
        #endif
        recorder.setBluetoothStandby(enabled: enabled, phase: phase)
    }
    @AppStorage("pinchToStart") private var pinchToRecord = false
    private var pinchEnabled: Bool {
        pinchToRecord && !settings && scenePhase == .active && !luminanceReduced && !recorder.sendingReturn
    }
    @State private var showPinchTip = false
    @State private var settings = false
    @State private var retrying = false
    @State private var diagnostics = false
    private var manual: Bool { recorder.activeChoice == nil && recorder.macMode == ReturnChannel.Action.manual.rawValue }
    private var localCheck: Bool { !useBLEForCapture && recorder.localOnly }
    private var normalContent: some View {
        NavigationStack {
            Group {
                if recorder.captureInProgress {
                    CapturePanel(phase: recorder.state, ready: recorder.readyToSpeak, waveform: recorder.waveform,
                                 seconds: recorder.seconds, received: recorder.received, usesBluetooth: useBLEForCapture,
                                 message: recorder.message, wakeBeforeStopping: luminanceReduced || scenePhase != .active,
                                 pinchToStop: pinchEnabled && !localCheck,
                                 onStopPressChanged: { recorder.stopPressChanged($0) },
                                 onStop: { recorder.stop() }, onCancel: { recorder.cancel() })
                } else if retrying {
                    ConnectingView()
                } else if recorder.state == .failed || (recorder.modeFailed && !localCheck) {
                    failure
                } else if localCheck {
                    Button("10秒本地检查") { recorder.start() }
                } else if recorder.macMode == nil {
                    ConnectingView()
                } else if recorder.macMode == 0 {
                    VStack(spacing: 5) {
                        Image("WaitingMac").resizable().frame(width: 51, height: 51)
                        Text("等待 Mac 开启\n手表收音").font(.system(size: 15, weight: .medium))
                            .multilineTextAlignment(.center)
                    }
                } else { ready }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if !recorder.captureInProgress {
                    WatchNavigationButton(symbol: "gearshape", label: "设置") { settings = true }
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if recorder.captureInProgress && recorder.state != .recording {
                        Button("取消") { recorder.cancel() }.font(.caption2)
                    }
                }
            }
            .navigationDestination(isPresented: $settings) { preferences }
        }
        .task(id: "\(useBLEForCapture)-\(scenePhase)-\(recorder.captureInProgress)-\(retrying)") {
            guard scenePhase == .active, !recorder.captureInProgress, !retrying else { return }
            #if DEBUG
            guard !CommandLine.arguments.contains(where: { $0.hasPrefix("--check-") || $0 == "--observe-existing-ble" }) else { return }
            #endif
            while !Task.isCancelled {
                await recorder.updateMacMode(bluetooth: useBLEForCapture)
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }
    private var readyTitle: String {
        if manual { return "替代 Mac 麦克风" }
        let name = recorder.targetName.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "Codex", "Codex 聊天", "Codex聊天", "Codex 听写": return "Codex听写"
        case "Chatterfly", "Chatterfly 听写": return "Chatterfly听写"
        default: return name.hasSuffix("听写") ? name : name + "听写"
        }
    }

    private var ready: some View {
        GeometryReader { geo in
            let small = geo.size.width < 200
            let x = geo.size.width / 2
            let layout = WatchControlLayout(size: geo.size)
            ZStack {
                Text(readyTitle)
                    .font(.system(size: small ? 12 : 13, weight: .regular))
                    .foregroundStyle(Color(red: 0.65, green: 0.68, blue: 0.72))
                    .lineLimit(1).minimumScaleFactor(0.78)
                    .truncationMode(.middle)
                    .frame(width: geo.size.width - (small ? 102 : 110))
                    .position(x: x, y: layout.titleY)
                Button { recorder.start(useBluetooth: useBLEForCapture) } label: {
                    Image(systemName: "mic").resizable().scaledToFit()
                        .frame(height: layout.start * 0.46)
                        .frame(width: layout.start, height: layout.start)
                        .background(Color(red: 0.21, green: 0.455, blue: 0.85), in: Circle())
                        .contentShape(Circle())
                }.buttonStyle(.plain).fixedSize().accessibilityLabel(manual ? "轻点录音" : "轻点听写")
                    .disabled(recorder.busy || recorder.sendingReturn)
                    .handGestureShortcut(.primaryAction, isEnabled: pinchEnabled && !recorder.busy)
                    .position(x: x, y: layout.startY)
                Text(manual ? "轻点录音" : "轻点听写")
                    .font(.system(size: small ? 14 : 15, weight: .medium))
                    .position(x: x, y: layout.hintY)
                if !manual {
                    Button { recorder.pressReturn(bluetooth: useBLEForCapture) } label: {
                        HStack(spacing: 5) {
                            if recorder.sendingReturn { Text(recorder.returnLabel) }
                            else { Image(systemName: "return"); Text("发送") }
                        }.font(.system(size: small ? 13 : 14))
                            .frame(width: 86, height: 34)
                            .background(Color(red: 0.149, green: 0.459, blue: 0.294), in: Capsule())
                            .frame(height: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).fixedSize().disabled(recorder.sendingReturn)
                        .accessibilityLabel("发送，按下 Mac 回车键").accessibilityIdentifier("remoteReturn")
                        .position(x: x, y: layout.sendY)
                }
            }
        }.ignoresSafeArea()
    }
    private var failure: some View {
        VStack(spacing: 8) {
            Text(recorder.seconds > 0 ? "传输失败" : "连接失败").font(.headline)
            Text(recorder.state == .failed ? recorder.message : "未收到 Mac 状态")
                .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .lineLimit(3).minimumScaleFactor(0.75)
            Button {
                retrying = true
                Task {
                    await recorder.retryMode(bluetooth: useBLEForCapture)
                    retrying = false
                }
            } label: {
                Label("重试连接", systemImage: "arrow.clockwise").font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(red: 0.22, green: 0.15, blue: 0.02)).frame(width: 140, height: 44)
                    .background(Color(red: 1, green: 0.81, blue: 0.39), in: Capsule())
            }.buttonStyle(.plain)
        }
    }
    private var preferences: some View {
        GeometryReader { geo in
            let small = geo.size.width < 200
            let margin: CGFloat = geo.size.width < 180 ? 12 : 17
            let width = geo.size.width - 2 * margin
            let top: CGFloat = min(small ? 67 : 78, geo.size.height - 151)
            let row = Font.system(size: small ? 13 : 14, weight: .medium)
            let caption = Font.system(size: small ? 12 : 13)
            let panel = Color(red: 0.102, green: 0.106, blue: 0.118)
            VStack(alignment: .leading, spacing: 0) {
                Text("设置").font(.system(size: small ? 16 : 17, weight: .semibold))
                    .frame(width: width, height: 30)
                    #if DEBUG
                    .onLongPressGesture { diagnostics = true }
                    #endif
                    .padding(.bottom, max(0, top - 53))
                HStack(spacing: 0) {
                    ForEach([true,false], id: \.self) { ble in
                        Button { useBLEForCapture = ble } label: {
                            Text(ble ? "蓝牙" : "Wi-Fi").font(row)
                                .frame(width: width / 2 - 6, height: 38)
                                .background(useBLEForCapture == ble ? Color(red: 0.15, green: 0.20, blue: 0.29) : .clear, in: RoundedRectangle(cornerRadius: 9))
                                .padding(3).contentShape(Rectangle())
                        }.buttonStyle(.plain).fixedSize().disabled(recorder.busy)
                    }
                }.frame(width: width, height: 44)
                    .background(panel, in: RoundedRectangle(cornerRadius: 12))
                NavigationLink {
                    targetSelection
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("听写应用").font(caption).foregroundStyle(.secondary)
                            Text(recorder.macMode == 0 ? "请先开启收音" : recorder.targetName).font(row)
                                .lineLimit(1).minimumScaleFactor(0.8)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.secondary)
                    }.padding(.horizontal, 11).frame(width: width, height: 44)
                     .background(panel, in: RoundedRectangle(cornerRadius: 12))
                     .contentShape(Rectangle())
                }.buttonStyle(.plain).fixedSize()
                 .disabled(recorder.macMode == nil || recorder.macMode == 0 || recorder.busy)
                 .padding(.top, 4)
                Button {
                    pinchToRecord.toggle()
                    if pinchToRecord { showPinchTip = true }
                } label: {
                    HStack(spacing: 2) {
                        Text("双指捏按启停录音").font(caption).lineLimit(1).minimumScaleFactor(0.77)
                        Spacer(minLength: 1)
                        Capsule().fill(pinchToRecord ? Color.blue : Color.gray.opacity(0.5))
                            .frame(width: 32, height: 18)
                            .overlay(alignment: pinchToRecord ? .trailing : .leading) {
                                Circle().fill(.white).frame(width: 14,height: 14).padding(2)
                            }
                    }.padding(.horizontal, 8).frame(width: width, height: 44)
                        .background(panel, in: RoundedRectangle(cornerRadius: 12)).contentShape(Rectangle())
                }.buttonStyle(.plain).fixedSize().padding(.top, 4)
                    .accessibilityValue(pinchToRecord ? "开启" : "关闭")
                    .alert("捏按仅在手表戴在手腕外侧，水平抬起时能够被识别。", isPresented: $showPinchTip) {
                        Button("知道了", role: .cancel) {}
                    }
            }.frame(width: width, alignment: .leading)
             .position(x: geo.size.width / 2, y: (23 + top + 140) / 2)
        }.ignoresSafeArea()
        .navigationBarBackButtonHidden()
        .overlay { WatchBackButton() }
        #if DEBUG
        .sheet(isPresented: $diagnostics) {
            List {
                Text("AuMic · " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))
                Text(recorder.message).font(.caption2)
                if !useBLEForCapture {
                    Button("测试连接") { recorder.probe() }.disabled(recorder.busy)
                    Toggle("只检查麦克风", isOn: $recorder.localOnly)
                    Picker("分片", selection: $recorder.batchMS) {
                        Text("200ms").tag(200); Text("250ms").tag(250); Text("500ms").tag(500); Text("1000ms").tag(1000)
                    }
                }
            }
        }
        #endif
    }

    private var targetSelection: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                Text("听写应用").font(.headline).padding(.leading, 6)
                ForEach(recorder.choices) { choice in
                    let selected = recorder.activeChoice?.id == choice.id
                    Button { recorder.choose(choice.id, bluetooth: useBLEForCapture) } label: {
                        HStack {
                            Text(choice.name).lineLimit(2).minimumScaleFactor(0.8).multilineTextAlignment(.leading)
                            Spacer(minLength: 2)
                            if selected { Image(systemName: "checkmark").foregroundStyle(.blue) }
                        }.font(.system(size: 14)).padding(.horizontal, 10).frame(minHeight: 44)
                         .background(selected ? Color.blue.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 9))
                         .contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(recorder.sendingReturn)
                }
                if let token = recorder.more {
                    Button("更多配置") { recorder.choose(token, bluetooth: useBLEForCapture) }.disabled(recorder.sendingReturn)
                }
                ForEach(recorder.choices.isEmpty ? [ReturnChannel.Action.codex, .chatterfly, .manual] : [ReturnChannel.Action.manual], id: \.rawValue) { item in
                    let selected = recorder.activeChoice == nil && item.rawValue == recorder.macMode
                    Button { recorder.pressReturn(bluetooth: useBLEForCapture, action: item) } label: {
                        HStack {
                            Text(item == .manual ? "替代 Mac 麦克风" : item == .codex ? "Codex" : "Chatterfly")
                            Spacer()
                            if selected { Image(systemName: "checkmark").foregroundStyle(.blue) }
                        }.font(.system(size: 14)).padding(.horizontal, 10).frame(height: 40)
                         .background(selected ? Color.blue.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 9))
                         .contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(recorder.sendingReturn)
                }
                if !recorder.commandNote.isEmpty { Text(recorder.commandNote).font(.caption2) }
            }.padding(.horizontal, 14)
        }
        .navigationBarBackButtonHidden()
        .safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: 22).allowsHitTesting(false)
        }
        .overlay { WatchBackButton() }
    }
}

private struct WatchBackButton: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        WatchNavigationButton(symbol: "chevron.left", label: "返回") { dismiss() }
    }
}

private struct WatchNavigationButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        GeometryReader { screen in
            let compact = screen.size.width < 200
            Button(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 33, height: 33)
                    .background(Color(white: 0.13), in: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.09)))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .position(x: compact ? 29 : 33, y: compact ? 32 : 35)
        }
        .ignoresSafeArea()
    }
}
