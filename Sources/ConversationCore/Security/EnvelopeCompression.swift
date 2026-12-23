import Compression
import Foundation

/// Bounded, lossless compression applied to a conversation snapshot before it
/// is encrypted. Ciphertext is incompressible, so this must run first.
///
/// Layout: one algorithm byte, the uncompressed length as a big-endian UInt64,
/// then the body. The whole frame is authenticated by AES-GCM, but the declared
/// length is still checked against the caller's ceiling before allocating.
enum EnvelopeCompression {
    private enum Algorithm: UInt8 {
        case stored = 0
        case lzfse = 1
    }

    private static let headerByteCount = 9

    static func compress(_ data: Data) -> Data {
        guard let body = lzfse(data), body.count < data.count else {
            return frame(.stored, uncompressedByteCount: data.count, body: data)
        }
        return frame(.lzfse, uncompressedByteCount: data.count, body: body)
    }

    static func decompress(_ framed: Data, maximumByteCount: Int) throws -> Data {
        guard framed.count >= headerByteCount,
              let algorithm = framed.first.flatMap(Algorithm.init(rawValue:)) else {
            throw ThreadlineError.invalidPayload("A compressed sync payload has an invalid header")
        }
        let declared = framed.dropFirst().prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard declared <= UInt64(max(0, maximumByteCount)) else {
            throw ThreadlineError.invalidPayload("A compressed sync payload exceeds the safe expanded size")
        }
        let expected = Int(declared)
        let body = Data(framed.dropFirst(headerByteCount))
        switch algorithm {
        case .stored:
            guard body.count == expected else { throw lengthMismatch }
            return body
        case .lzfse:
            // One spare byte distinguishes an exact fit from a stream that
            // would expand past its authenticated length.
            var output = Data(count: expected + 1)
            let written = output.withUnsafeMutableBytes { destination in
                body.withUnsafeBytes { source -> Int in
                    guard let target = destination.bindMemory(to: UInt8.self).baseAddress,
                          let input = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(
                        target, expected + 1, input, body.count, nil, COMPRESSION_LZFSE
                    )
                }
            }
            guard written == expected else { throw lengthMismatch }
            output.removeLast()
            return output
        }
    }

    private static var lengthMismatch: ThreadlineError {
        .invalidPayload("A compressed sync payload does not match its declared size")
    }

    private static func lzfse(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        // Output that does not fit in the input size is not worth keeping, so
        // the destination never needs to be larger than the source.
        var output = Data(count: data.count)
        let written = output.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source -> Int in
                guard let target = destination.bindMemory(to: UInt8.self).baseAddress,
                      let input = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(
                    target, data.count, input, data.count, nil, COMPRESSION_LZFSE
                )
            }
        }
        return written > 0 ? output.prefix(written) : nil
    }

    private static func frame(_ algorithm: Algorithm, uncompressedByteCount: Int, body: Data) -> Data {
        var output = Data(capacity: headerByteCount + body.count)
        output.append(algorithm.rawValue)
        withUnsafeBytes(of: UInt64(uncompressedByteCount).bigEndian) { output.append(contentsOf: $0) }
        output.append(body)
        return output
    }
}
