import Foundation

/// IMA ADPCM with a predictor, index and frame count in every BLE block.
public enum BLEADPCM {
    public static let headerSize = 5
    private static let indexDeltas = [-1, -1, -1, -1, 2, 4, 6, 8]
    private static let steps = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230,
        253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963,
        1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327,
        3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442,
        11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]

    public static func frameCapacity(bytes: Int) -> Int {
        guard bytes >= headerSize else { return 0 }
        return min(Int(UInt16.max), (bytes - headerSize) * 2 + 1)
    }

    public struct Encoder: Sendable {
        private var index = 0
        public init() {}

        public mutating func encode(_ pcm: Data) throws -> Data {
            let frames = pcm.count / 2
            guard frames > 0, frames <= Int(UInt16.max), pcm.count.isMultiple(of: 2) else {
                throw ProtocolFailure(400, "蓝牙 ADPCM 输入长度无效")
            }
            return pcm.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                func sample(at frame: Int) -> Int {
                    let offset = frame * 2
                    return Int(Int16(bitPattern: UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8))
                }

                var predictor = sample(at: 0)
                let first = UInt16(bitPattern: Int16(predictor))
                var encoded = Data([UInt8(truncatingIfNeeded: frames), UInt8(frames >> 8),
                                    UInt8(truncatingIfNeeded: first), UInt8(first >> 8), UInt8(index)])
                encoded.reserveCapacity(BLEADPCM.headerSize + frames / 2)
                var packed: UInt8 = 0
                for frame in 1..<frames {
                    let difference = sample(at: frame) - predictor
                    var magnitude = abs(difference)
                    var code = difference < 0 ? 8 : 0
                    let step = BLEADPCM.steps[index]
                    for bit in [4, 2, 1] {
                        let threshold = step * bit / 4
                        if magnitude >= threshold { magnitude -= threshold; code |= bit }
                    }
                    BLEADPCM.apply(code, predictor: &predictor, index: &index)
                    if frame.isMultiple(of: 2) { encoded.append(packed | UInt8(code << 4)) }
                    else { packed = UInt8(code) }
                }
                if frames.isMultiple(of: 2) { encoded.append(packed) }
                return encoded
            }
        }
    }

    public static func decode(_ encoded: Data) throws -> Data {
        try encoded.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard bytes.count >= headerSize else { throw ProtocolFailure(400, "蓝牙 ADPCM 包头不完整") }
            let frames = Int(bytes[0]) | Int(bytes[1]) << 8
            var predictor = Int(Int16(bitPattern: UInt16(bytes[2]) | UInt16(bytes[3]) << 8))
            var index = Int(bytes[4])
            guard frames > 0, bytes.count == headerSize + frames / 2, steps.indices.contains(index) else {
                throw ProtocolFailure(400, "蓝牙 ADPCM 块无效")
            }
            var pcm = Data(capacity: frames * 2)
            func appendSample() {
                pcm.append(UInt8(truncatingIfNeeded: predictor))
                pcm.append(UInt8(truncatingIfNeeded: predictor >> 8))
            }
            appendSample()
            for frame in 1..<frames {
                let packed = Int(bytes[headerSize + (frame - 1) / 2])
                let code = frame.isMultiple(of: 2) ? packed >> 4 : packed & 0xf
                apply(code, predictor: &predictor, index: &index)
                appendSample()
            }
            return pcm
        }
    }

    private static func apply(_ code: Int, predictor: inout Int, index: inout Int) {
        let step = steps[index]
        var delta = step >> 3
        if code & 4 != 0 { delta += step }
        if code & 2 != 0 { delta += step >> 1 }
        if code & 1 != 0 { delta += step >> 2 }
        predictor = min(32767, max(-32768, predictor + (code & 8 == 0 ? delta : -delta)))
        index = min(steps.count - 1, max(0, index + indexDeltas[code & 7]))
    }
}
