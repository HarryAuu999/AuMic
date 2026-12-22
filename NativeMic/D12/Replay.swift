import AVFoundation
import AuMicCore
import Foundation

// Only the playback hardware is substituted in --offline. --replay uses
// the production CoreAudioPlaybackDevice and expects an external HAL reader.
private final class Samples: PlaybackDevice {
    var values: [Float] = []
    func validate() throws {}
    func play() {}
    func stopPlayback() {}
    func schedule(_ buffer: AVAudioPCMBuffer, played: @escaping @Sendable () -> Void) {
        values.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        played()
    }
}

enum Replay {
    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw ProtocolFailure(500, message) }
    }

    static func run(root: URL, offline: Bool) throws {
        let samples = Samples()
        let outputs = offline ? LiveOutputs(deviceUID: LabRoute.uid, makeDevice: { uid, format in
            try require(uid == LabRoute.uid && format.sampleRate == 16000 && format.channelCount == 1, "wrong playback format")
            return samples
        }) : LiveOutputs(deviceUID: LabRoute.uid)
        let queue = DispatchQueue(label: "AuMic.Lab.replay")
        let config = LocalSettings(host: "127.0.0.1", port: 18766, token: "fixture", inputDeviceUID: nil, outputDeviceUID: nil)
        let current: () throws -> String = { try offline ? LabRoute.uid : LabRoute.boundInput() }
        let receiver = try LabRoute.receiver(config: config, root: root, queue: queue,
            outputs: outputs, current: current, update: { _ in })
        // No listener, Bluetooth advertisement, real token or shortcut during replay.
        receiver.prepareManualInput()
        try queue.sync {
            try require(receiver.watchMode == Data([ReturnChannel.Action.manual.rawValue]), "manual gate closed")
            try require(receiver.returnChallenge(UUID()) == nil, "unexpected remote key")
            if offline {
                let failed = try receiver.beginBLE(lowLatencyRequested: true)
                do {
                    try failed.recording.append(offset: 1, payload: Data([0,0]))
                    throw ProtocolFailure(500,"gap accepted")
                } catch let error as ProtocolFailure where error.status == 409 {
                    failed.recording.fail("fixture gap")
                }
                try require(outputs.snapshots.last?.state == "failed", "failed transfer retained")
            }
        }
        for frequency in [800,1200,1600] {
            let ble = frequency != 1200
            let pcm = (0..<8000).map { Int16(8192 * cos(Double($0) * 2 * Double.pi * Double(frequency) / 16000)) }
            let data = pcm.withUnsafeBytes { Data($0) }
            samples.values.removeAll()
            let id = try queue.sync {
                try ble ? bluetooth(receiver, data) : wifi(receiver, data)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while true {
                let item = queue.sync { outputs.snapshots.first { $0.sessionID == id } }
                guard let item, item.state != "failed", ContinuousClock.now < deadline else {
                    throw ProtocolFailure(503, item?.error ?? "playback did not drain")
                }
                if item.state == "drained" {
                    try require(item.deviceUID == LabRoute.uid && item.receivedFrames == 8000 && item.playedFrames == 8000,
                                "unexpected device or frame count")
                    break
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            if offline {
                try require(samples.values.count == pcm.count, "truncated playback")
                let error = zip(samples.values, pcm).map { abs($0 - Float($1) / 32768) }
                try require(error.first == 0 && error.last! < 0.06 && error.reduce(0,+) / 8000 < (ble ? 0.025 : 0.000001),
                            "decoded waveform mismatch")
            }
            print("\(ble ? "BLE ADPCM" : "WiFi PCM") \(frequency) Hz: received=8000 played=8000 drained")
            if !offline { Thread.sleep(forTimeInterval: 0.55) }
        }
        receiver.exitMode()
        queue.sync {}
        try require(!FileManager.default.fileExists(atPath: root.appendingPathComponent("binding.json").path), "binding not released")
    }

    private static func bluetooth(_ receiver: ReceiverCoordinator, _ data: Data) throws -> String {
        let transfer = try receiver.beginBLE(lowLatencyRequested: true)
        var encoder = BLEADPCM.Encoder()
        let size = BLEADPCM.frameCapacity(bytes: 177) * 2
        for i in stride(from: 0, to: data.count, by: size) {
            if i + size >= data.count { try transfer.recording.markStopped(offset: i/2) }
            let bytes = try encoder.encode(data[i..<min(i+size,data.count)])
            let packet = try BLEAudioWire.read(BLEAudioWire.packet(.adpcm, i/2, payload: bytes))
            try transfer.recording.append(offset: packet.value, payload: packet.payload, compressed: true)
        }
        try transfer.recording.finish(expectedFrames: data.count/2, peakQueueFrames: 0, watchElapsedMS: 0)
        receiver.uploadedBLE(id: transfer.id)
        return transfer.id
    }

    private static func wifi(_ receiver: ReceiverCoordinator, _ data: Data) throws -> String {
        func post(_ path: String, _ body: Data, _ headers: String) throws -> Data {
            var parser = HTTPRequestParser()
            let request = "POST /v1/sessions\(path) HTTP/1.1\r\nAuthorization: Bearer fixture\r\nContent-Length: \(body.count)\r\n\(headers)\r\n\r\n"
            guard let decoded = try parser.append(Data(request.utf8) + body) else { throw ProtocolFailure(400,"HTTP parse") }
            return try receiver.route(decoded)
        }
        let key = "Idempotency-Key: " + UUID().uuidString
        let spec = try JSONEncoder().encode(AudioSpec())
        let created = try post("",spec,key)
        try require(try post("",spec,key) == created, "duplicate creation")
        let id = try JSONDecoder().decode(SessionCreated.self, from: created).sessionID
        var chunker = PCMChunker(milliseconds: 200)
        for chunk in try chunker.append(data, final: true) {
            let path = "/\(id)/chunks/\(chunk.sequence)"
            let headers = "X-Start-Frame: \(chunk.startFrame)\r\nX-Frame-Count: \(chunk.frames)"
            _ = try post(path,chunk.data,headers)
            if chunk.sequence == 0 { _ = try post(path,chunk.data,headers) }
        }
        let stop = StopRequest(finalSequence: chunker.finalSequence, totalFrames: chunker.totalFrames)
        _ = try post("/\(id)/stop",JSONEncoder().encode(stop),"X-Wait-For-Playback: 1")
        return id
    }
}
