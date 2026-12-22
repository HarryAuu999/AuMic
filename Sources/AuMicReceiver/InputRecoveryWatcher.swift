import AuMicCore
import Foundation

/// A copy of the same executable watches just this switch. It exits after recovery
/// and never opens a window, posts a shortcut, starts the receiver or relaunches AuMic.
final class InputRecoveryWatcher {
    private let executable: URL
    private let directory: URL
    private var running: (Process, FileHandle)?

    init(executable: URL, directory: URL) {
        self.executable = executable
        self.directory = directory
    }

    func arm(generation: UUID) throws {
        finish()
        let pipe = Pipe()
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--recover-input-on-exit", generation.uuidString]
        // This is private process state. Put the journal path in the environment,
        // so the helper resolves the same location even in a development build.
        var environment = ProcessInfo.processInfo.environment
        environment["AUMIC_RECOVERY_DIRECTORY"] = directory.path
        process.environment = environment
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        running = (process, pipe.fileHandleForWriting)
    }

    func finish() {
        try? running?.1.close()
        running = nil
    }

    static func runOnParentExit(generation: UUID) throws {
        guard let directory = ProcessInfo.processInfo.environment["AUMIC_RECOVERY_DIRECTORY"] else {
            throw ProtocolFailure(400, "没有麦克风恢复目录")
        }
        guard try FileHandle.standardInput.read(upToCount: 1)?.isEmpty != false else { return }
        let journal = ReceiverModel.recoveryJournal(in: URL(fileURLWithPath: directory, isDirectory: true))
        let mode = InputMode(journal: journal, target: InputDevices.inputUID,
                             current: InputDevices.current, select: InputDevices.select)
        try mode.restoreAfterWatchMode(generation: generation)
    }

    deinit { finish() }
}
