import Foundation
import OSLog

/// Sparse control events only. File I/O runs on this actor, never the UI/audio tap.
actor RecordingDiagnostics {
    static let shared = RecordingDiagnostics()
    struct Entry: Encodable, Sendable {
        let time: Date
        let sequence: UInt64
        let event: String
        let runID: String?
        let state: String
        let capturedSeconds: Double
        let scene: String
        let details: [String: String]
    }
    func append(_ entry: Entry) {
        do {
            let directory = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("AuMicDiagnostics", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("controls.jsonl")
            if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
            let data = try JSONEncoder().encode(entry) + Data([10])
            let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: data)
        } catch {
            Logger(subsystem: "com.harry.watchmic.AuMic", category: "diagnostics").error("Unable to append local control diagnostics")
        }
    }
}
