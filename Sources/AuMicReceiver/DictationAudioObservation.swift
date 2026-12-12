import CoreAudio
import Darwin
import Foundation
import AuMicCore

struct DictationAudioClient: Hashable, Sendable {
    let object: AudioObjectID
    let pid: pid_t
}

struct DictationAudioSnapshot: Sendable {
    let readers: Set<DictationAudioClient>
    let watchReaders: Set<DictationAudioClient>

    func startedReader(since baseline: Self) -> DictationAudioClient? {
        guard baseline.watchReaders.isEmpty, watchReaders.count == 1, let reader = watchReaders.first,
              !baseline.readers.contains(reader) else { return nil }
        return reader
    }

    func hasStopped(_ client: DictationAudioClient) -> Bool {
        watchReaders.isEmpty && !readers.contains(where: { $0.pid == client.pid })
    }

    static func observeCodex(inputUID: String) throws -> Self {
        let target = "com.openai.codex"
        let watchInput = try InputDevices.virtual(inputUID, scope: kAudioObjectPropertyScopeInput)
        let objects = try audioObjects(InputDevices.system, kAudioHardwarePropertyProcessObjectList)
        // An unavailable process list must never be interpreted as "no readers."
        guard !objects.isEmpty else { throw unavailable }
        var readers = Set<DictationAudioClient>()
        var watchReaders = Set<DictationAudioClient>()
        for object in objects {
            var pid = pid_t(0)
            guard read(object, kAudioProcessPropertyPID, into: &pid) else { throw unavailable }
            guard pid > 0, belongsToCodex(object, pid: pid, target: target) else { continue }
            var running = UInt32(0)
            guard read(object, kAudioProcessPropertyIsRunningInput, into: &running) else { throw unavailable }
            if running == 0 { continue }
            let inputs = try audioObjects(object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
            guard !inputs.isEmpty else { throw unavailable }
            let client = DictationAudioClient(object: object, pid: pid)
            readers.insert(client)
            if inputs.contains(watchInput) { watchReaders.insert(client) }
        }
        return Self(readers: readers, watchReaders: watchReaders)
    }

    private static var unavailable: ProtocolFailure { ProtocolFailure(503, "无法确认 Codex 正在使用的麦克风") }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, into value: inout T) -> Bool {
        var property = InputDevices.address(selector)
        let expected = UInt32(MemoryLayout<T>.size)
        var bytes = expected
        return withUnsafeMutableBytes(of: &value) {
            AudioObjectGetPropertyData(object, &property, 0, nil, &bytes, $0.baseAddress!) == noErr
        } && bytes == expected
    }

    private static func audioObjects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> [AudioObjectID] {
        var property = InputDevices.address(selector)
        property.mScope = scope
        let objectSize = UInt32(MemoryLayout<AudioObjectID>.stride)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &property, 0, nil, &bytes) == noErr,
              bytes.isMultiple(of: objectSize) else { throw unavailable }
        if bytes == 0 { return [] }
        var result = [AudioObjectID](repeating: 0, count: Int(bytes / objectSize))
        let status = result.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(object, &property, 0, nil, &bytes, $0.baseAddress!)
        }
        guard status == noErr, bytes.isMultiple(of: objectSize),
              Int(bytes / objectSize) <= result.count else { throw unavailable }
        return Array(result.prefix(Int(bytes / objectSize)))
    }

    private static func belongsToCodex(_ object: AudioObjectID, pid: pid_t, target: String) -> Bool {
        // Helpers can report a generic bundle identifier. Match their enclosing application as well.
        var bundle: Unmanaged<CFString>?
        if read(object, kAudioProcessPropertyBundleID, into: &bundle), let bundle {
            let id = bundle.takeRetainedValue() as String
            if id == target || id.hasPrefix(target + ".") { return true }
        }
        var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = path.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        guard length > 0 else { return false }
        let executable = String(decoding: path.prefix(while: { $0 != 0 }), as: UTF8.self)
        guard let appEnd = executable.range(of: ".app/Contents/") else { return false }
        let app = String(executable[..<appEnd.lowerBound]) + ".app"
        return Bundle(url: URL(fileURLWithPath: app))?.bundleIdentifier == target
    }
}

enum DictationStartObservationError: LocalizedError, Equatable {
    case idle
    case unavailable(String)
    case ambiguous

    var errorDescription: String? {
        switch self {
        case .idle: "Codex 未开始收音，请在手表重试"
        case .unavailable(let reason): "无法查询 Codex 听写状态：\(reason)"
        case .ambiguous: "无法确认 Codex 听写状态，请检查 Codex 是否正在听写"
        }
    }
}

struct DictationEndpoint: Sendable {
    let trusted: @Sendable () -> Bool
    let activate: @MainActor @Sendable () async throws -> Void
    let start: @MainActor @Sendable (String) throws -> pid_t
    let stop: @MainActor @Sendable (String, pid_t) throws -> Void
    let observe: @Sendable () throws -> DictationAudioSnapshot

    static func codex(inputUID: String) -> Self {
        Self(trusted: { DictationShortcut.trusted }, activate: DictationShortcut.activateExistingTarget,
             start: { try DictationShortcut.postToggle(option: $0, phase: .start, inputUID: inputUID) },
             stop: { _ = try DictationShortcut.postToggle(option: $0, phase: .stop, inputUID: inputUID, startedTarget: $1) },
             observe: { try DictationAudioSnapshot.observeCodex(inputUID: inputUID) })
    }

    // Manual dictation can be active even when AuMic has no recording.
    func canSendDraft(until deadline: Date) -> Bool {
        guard !Task.isCancelled, Date.now < deadline,
              let snapshot = try? observe(), snapshot.readers.isEmpty else { return false }
        return !Task.isCancelled && Date.now < deadline
    }

    func waitForReader(since baseline: DictationAudioSnapshot) async throws -> DictationAudioClient {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(1500))
        var queryFailure: String?
        var sawOtherReader = false
        repeat {
            try Task.checkCancellation()
            do {
                let snapshot = try observe()
                if let reader = snapshot.startedReader(since: baseline) { return reader }
                if !snapshot.readers.isEmpty { sawOtherReader = true }
            } catch { queryFailure = error.localizedDescription }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        if let queryFailure { throw DictationStartObservationError.unavailable(queryFailure) }
        if sawOtherReader { throw DictationStartObservationError.ambiguous }
        throw DictationStartObservationError.idle
    }

    /// Only a fully observed idle interval permits one retry. Query errors never do.
    @MainActor
    func startConfirmed(since baseline: DictationAudioSnapshot,
                        post: () throws -> pid_t) async throws -> (pid_t, DictationAudioClient) {
        let pid = try post()
        do { return (pid, try await waitForReader(since: baseline)) }
        catch DictationStartObservationError.idle {
            try Task.checkCancellation()
            let current: DictationAudioSnapshot
            do { current = try observe() }
            catch { throw DictationStartObservationError.unavailable(error.localizedDescription) }
            if let reader = current.startedReader(since: baseline) { return (pid, reader) }
            guard current.readers.isEmpty else { throw DictationStartObservationError.ambiguous }
            let retryPID = try post()
            return (retryPID, try await waitForReader(since: current))
        }
    }

    func waitForStop(_ client: DictationAudioClient) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var idleSamples = 0
        repeat {
            try Task.checkCancellation()
            if (try? observe().hasStopped(client)) == true {
                idleSamples += 1
                if idleSamples == 2 { return }
            } else { idleSamples = 0 }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        throw ProtocolFailure(504, "未确认 Codex 停止听写")
    }
}
