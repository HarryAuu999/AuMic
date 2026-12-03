import Foundation
import AVFoundation

/// A value representation of PCM input for clients without an AVAudioPCMBuffer.
public struct AudioPacket: Sendable {
    public let channels: [[Float]]
    public let sampleRate: Double
    public init(channels: [[Float]], sampleRate: Double) { self.channels = channels; self.sampleRate = sampleRate }
}
public actor PCMConverter {
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    public init() {}
    public func convert(_ packet: AudioPacket) throws -> Data {
        guard !packet.channels.isEmpty, let count = packet.channels.first?.count, count > 0,
              packet.channels.allSatisfy({ $0.count == count }), packet.sampleRate > 0 else { throw ProtocolFailure(500, "无效麦克风格式") }
        let format = inputFormat ?? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: packet.sampleRate,
                                                  channels: AVAudioChannelCount(packet.channels.count), interleaved: false)!
        guard format.sampleRate == packet.sampleRate, format.channelCount == packet.channels.count else {
            throw ProtocolFailure(500, "输入格式变化，请重新开始")
        }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for channel in 0..<packet.channels.count {
            packet.channels[channel].withUnsafeBufferPointer { source in
                buffer.floatChannelData![channel].update(from: source.baseAddress!, count: count)
            }
        }
        return try convertBuffer(buffer)
    }
    @available(macOS 27, watchOS 27, *)
    public func convertCapture(_ buffer: AVReadOnlyAudioPCMBuffer) throws -> (pcm: Data, peakDB: Double) {
        guard buffer.format.channelCount > 0, buffer.frameLength > 0, !buffer.format.isInterleaved,
              case .float(let samples) = buffer.channelData(0) else {
            throw ProtocolFailure(500, "麦克风缓冲格式变化")
        }
        var energy: Float = 0
        for index in 0..<buffer.frameLength { energy += samples[index] * samples[index] }
        let rms = sqrt(energy / Float(buffer.frameLength))
        let db = 20 * log10(max(Double(rms), 0.000001))
        return (try convertBuffer(AVAudioPCMBuffer(copying: buffer)), db)
    }
    private func convertBuffer(_ buffer: AVAudioPCMBuffer) throws -> Data {
        if inputFormat == nil {
            inputFormat = buffer.format
            converter = AVAudioConverter(from: buffer.format, to: outputFormat)
        }
        guard let inputFormat, let converter, inputFormat == buffer.format else {
            throw ProtocolFailure(500, "输入格式变化，请重新开始")
        }
        return try pull(converter, input: buffer, end: false)
    }
    public func drain() throws -> Data {
        guard let converter else { return Data() }
        return try pull(converter, input: nil, end: true)
    }
    private func pull(_ converter: AVAudioConverter, input: AVAudioPCMBuffer?, end: Bool) throws -> Data {
        var supplied = false
        var pcm = Data()
        for _ in 0..<100 {
            let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 4096)!
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, status in
                if !supplied, let input { supplied = true; status.pointee = .haveData; return input }
                status.pointee = end ? .endOfStream : .noDataNow; return nil
            }
            if let error { throw error }
            if output.frameLength > 0 { pcm.append(Data(bytes: output.int16ChannelData![0], count: Int(output.frameLength) * 2)) }
            switch status {
            case .error: throw ProtocolFailure(500, "音频转换失败")
            case .endOfStream, .inputRanDry: return pcm
            case .haveData: continue
            @unknown default: throw ProtocolFailure(500, "未知转换状态")
            }
        }
        throw ProtocolFailure(500, "音频转换未收敛")
    }
}
