import CZstd
import Foundation

/// Reads a provider's session file from start to end, whether it is plain
/// JSONL or was compacted by the provider with Zstandard (`.zst`).
public final class SessionFileReader {
    public static let compactedExtension = "zst"

    private let handle: FileHandle
    private let decoder: Decoder?

    public init(url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ThreadlineError.unavailable("A session file could not be opened.") }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        decoder = Self.isCompacted(url) ? try Decoder() : nil
    }

    public static func isCompacted(_ url: URL) -> Bool { url.pathExtension == compactedExtension }

    /// Size of the session itself, which a compacted file only records inside.
    public static func contentByteCount(of url: URL) throws -> Int64 {
        guard isCompacted(url) else {
            var fresh = url
            fresh.removeAllCachedResourceValues()
            guard let count = try fresh.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                throw ThreadlineError.unavailable("A session file could not be read.")
            }
            return Int64(count)
        }
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        let recorded = data.withUnsafeBytes { ZSTD_findDecompressedSize($0.baseAddress, $0.count) }
        if let count = Int64(exactly: recorded) { return count }
        guard recorded != UInt64.max - 1 else { // ZSTD_CONTENTSIZE_ERROR
            throw ThreadlineError.invalidPayload("A compacted session file is damaged.")
        }
        // The size is optional in the format, so count what comes out.
        let reader = try SessionFileReader(url: url)
        var total: Int64 = 0
        while case let content = try reader.read(upToCount: 1_024 * 1_024), !content.isEmpty {
            total += Int64(content.count)
        }
        return total
    }

    /// Returns fewer bytes than requested only at the end of the session.
    public func read(upToCount count: Int) throws -> Data {
        guard let decoder else { return try handle.read(upToCount: count) ?? Data() }
        return try decoder.read(upToCount: count, from: handle)
    }

    /// Visits complete lines after `offset`, without their line break, until
    /// `body` returns `false`.
    public func forEachLine(after offset: Int64 = 0, _ body: (Data) throws -> Bool) throws {
        let blockByteCount = 1_024 * 1_024
        var remaining = offset
        while remaining > 0 {
            let skipped = try autoreleasepool { try read(upToCount: Int(min(remaining, Int64(blockByteCount)))).count }
            guard skipped > 0 else { return }
            remaining -= Int64(skipped)
        }
        var pending = Data()
        while true {
            let shouldContinue = try autoreleasepool { () -> Bool in
                let block = try read(upToCount: blockByteCount)
                guard !block.isEmpty else { return false }
                var start = block.startIndex
                while let newline = block[start...].firstIndex(of: UInt8(ascii: "\n")) {
                    let line = pending + block[start..<newline]
                    pending = Data()
                    start = newline + 1
                    guard try body(line) else { return false }
                }
                pending.append(block[start...])
                return true
            }
            guard shouldContinue else { return }
        }
    }

    private final class Decoder {
        private static let inputByteCount = 256 * 1_024

        private let context: OpaquePointer
        private var input = Data()
        private var inputOffset = 0
        private var isInsideFrame = false
        /// The last call filled its output, so more may come without new input.
        private var mayHaveMoreOutput = false

        init() throws {
            guard let context = ZSTD_createDCtx() else {
                throw ThreadlineError.unavailable("A compacted session could not be opened.")
            }
            self.context = context
        }

        deinit { ZSTD_freeDCtx(context) }

        func read(upToCount count: Int, from handle: FileHandle) throws -> Data {
            guard count > 0 else { return Data() }
            var output = Data(count: count)
            var written = 0
            while written < count {
                if inputOffset == input.count, !mayHaveMoreOutput {
                    input = try handle.read(upToCount: Self.inputByteCount) ?? Data()
                    inputOffset = 0
                    if input.isEmpty {
                        guard !isInsideFrame else {
                            throw ThreadlineError.invalidPayload("A compacted session file is incomplete.")
                        }
                        break
                    }
                }
                let result = output.withUnsafeMutableBytes { target in
                    input.withUnsafeBytes { source in
                        var outBuffer = ZSTD_outBuffer(dst: target.baseAddress, size: target.count, pos: written)
                        var inBuffer = ZSTD_inBuffer(src: source.baseAddress, size: source.count, pos: inputOffset)
                        let result = ZSTD_decompressStream(context, &outBuffer, &inBuffer)
                        written = outBuffer.pos
                        inputOffset = inBuffer.pos
                        return result
                    }
                }
                guard ZSTD_isError(result) == 0 else {
                    throw ThreadlineError.invalidPayload("A compacted session file is damaged.")
                }
                isInsideFrame = result != 0
                mayHaveMoreOutput = isInsideFrame && written == count
            }
            output.count = written
            return output
        }
    }
}
