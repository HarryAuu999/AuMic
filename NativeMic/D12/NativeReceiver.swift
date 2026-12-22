import AppKit
import AuMicCore
import CoreAudio
import Foundation
import Synchronization

enum LabRoute {
    static let uid = "com.aumic.lab.duplex.v1"

    // This receiver owns an explicit route, never the system input selector.
    static func boundInput() throws -> String {
        let input = try InputDevices.virtual(uid, scope: kAudioObjectPropertyScopeInput)
        let output = try InputDevices.virtual(uid, scope: kAudioObjectPropertyScopeOutput)
        guard input == output else { throw ProtocolFailure(503, "原生输入输出不匹配") }
        return uid
    }

    static func receiver(config: LocalSettings, root: URL, queue: DispatchQueue,
                         outputs: LiveOutputs, current: @escaping () throws -> String,
                         update: @escaping @Sendable (ReceiverSnapshot) -> Void) throws -> ReceiverCoordinator {
        guard outputs.deviceUID == uid, try current() == uid else { throw ProtocolFailure(503, "实验设备未就绪") }
        let binding = InputMode(journal: root.appendingPathComponent("binding.json"), target: uid,
                                current: current, select: { _ in throw ProtocolFailure(403, "禁止修改默认输入") })
        return try ReceiverCoordinator(host: config.host, port: config.port, token: config.token,
            directory: root.appendingPathComponent("recordings"), managed: true, saveDiagnostics: false,
            settings: ReceiverDictationSettings(automatic: false), inputUID: uid, inputMode: binding,
            outputs: outputs, postReturn: { false }, queue: queue, update: update)
    }
}

@main enum NativeReceiver {
    static let daily = "com.harry.aumic.mac"
    static func idleConfig() throws -> LocalSettings {
        let data = URL.applicationSupportDirectory.appendingPathComponent("AuMic")
        guard NSRunningApplication.runningApplications(withBundleIdentifier: daily).isEmpty,
              !FileManager.default.fileExists(atPath: data.appendingPathComponent("input-recovery.json").path) else {
            throw ProtocolFailure(409, "日用版正在运行或有待恢复输入，不接管连接")
        }
        let config = try JSONDecoder().decode(LocalSettings.self, from: Data(contentsOf: data.appendingPathComponent("config.json")))
        guard !config.token.isEmpty, !config.host.isEmpty, config.port > 0 else { throw ProtocolFailure(400,"配置无效") }
        return config
    }
    static func main() {
        do { try run() }
        catch { print("D1.2 stopped: \(error.localizedDescription)"); exit(1) }
    }
    static func run() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GoldMic-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        switch Array(CommandLine.arguments.dropFirst()) {
        case ["--offline"]: try Replay.run(root: root, offline: true)
        case ["--replay"]: try Replay.run(root: root, offline: false)
        case ["--preflight"]: _ = try idleConfig(); print("Watch endpoint available")
        case ["--watch"]:
            let config = try idleConfig()
            let queue = DispatchQueue(label: "AuMic.Lab.receiver")
            let last = Mutex<String>("")
            let completed = Mutex<ContinuousClock.Instant?>(nil)
            let server = try LabRoute.receiver(config: config, root: root, queue: queue,
                outputs: LiveOutputs(deviceUID: LabRoute.uid), current: LabRoute.boundInput) { snapshot in
                let summary = snapshot.recordings.map {
                    "\($0.bluetooth == nil ? "WiFi" : "BLE") \($0.session.state) \($0.session.frames) " +
                    "\($0.playback?.state ?? "-") \($0.playback?.playedFrames ?? 0)"
                }.joined(separator: " | ")
                if snapshot.recordings.contains(where: { item in
                    guard let playback = item.playback else { return false }
                    return item.session.state == "complete" && playback.state == "drained" &&
                        playback.deviceUID == LabRoute.uid && playback.playedFrames == item.session.frames &&
                        playback.receivedFrames == item.session.frames && item.session.frames > 0
                }) {
                    completed.withLock { if $0 == nil { $0 = .now } }
                }
                let status = snapshot.route + " " + summary
                last.withLock { value in
                    if status != value { FileHandle.standardOutput.write(Data((status + "\n").utf8)); value = status }
                }
            }
            server.prepareManualInput()
            guard queue.sync(execute: { server.watchMode == Data([ReturnChannel.Action.manual.rawValue]) })
                else { throw ProtocolFailure(503,"无法启动独立供音") }
            server.start()
            defer { server.stop(); queue.sync {} }
            let end = ContinuousClock.now.advanced(by: .seconds(300))
            while ContinuousClock.now < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.25))
                if !NSRunningApplication.runningApplications(withBundleIdentifier: daily).isEmpty { break }
                _ = try LabRoute.boundInput()
                if let done = completed.withLock({ $0 }),
                   done.duration(to: .now) >= .seconds(4) { return }
            }
            throw ProtocolFailure(408,"未完成手表回读或日用版已启动")
        default: throw ProtocolFailure(400,"需要显式指定 --offline / --replay / --watch")
        }
    }
}
