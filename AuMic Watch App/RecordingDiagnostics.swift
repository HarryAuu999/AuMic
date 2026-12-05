import Darwin
import Foundation
import OSLog

/// Sparse control events only. File I/O runs on this actor, never the UI/audio tap.
actor RecordingDiagnostics {
    static let shared = RecordingDiagnostics()
    private static let segmentBytes: UInt64 = 1_048_576
    private let directory: URL?

    init(directory: URL? = nil) { self.directory = directory }

    struct Entry: Encodable, Sendable {
        let time: Date
        let monotonicSeconds: TimeInterval
        let sequence: UInt64
        let event: String
        let runID: String?
        let state: String
        let capturedSeconds: Double
        let scene: String
        let details: [String: String]
    }
    func append(_ entry: Entry) {
        #if DEBUG
        do {
            let files = FileManager.default
            let directory = try directory ?? files.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("AuMicDiagnostics", isDirectory: true)
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("controls.jsonl")
            let data = try JSONEncoder().encode(entry) + Data([10])
            let bytes = UInt64(data.count)
            guard bytes <= Self.segmentBytes else { return }
            if entry.event == "failed", entry.details["connectionStage"] != nil {
                // Keep the latest BLE failure after the rolling journal rotates.
                try data.write(to: directory.appendingPathComponent("latest-ble-failure.json"), options: .atomic)
            }
            if files.fileExists(atPath: file.path) {
                let attributes = try files.attributesOfItem(atPath: file.path)
                let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
                if size > Self.segmentBytes - bytes {
                    let previous = directory.appendingPathComponent("controls.previous.jsonl")
                    // Rename atomically so a failed rotation leaves the current segment readable.
                    guard rename(file.path, previous.path) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
            }
            if !files.fileExists(atPath: file.path) {
                try data.write(to: file, options: .atomic)
                return
            }
            let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: data)
        } catch {
            Logger(subsystem: "com.harry.watchmic.AuMic", category: "diagnostics").error("Unable to append local control diagnostics")
        }
        #endif
    }
}
