import Foundation
import XCTest
@testable import ConversationCore

final class SessionFileReaderTests: XCTestCase {
    /// 400 synthetic lines, compressed by the reference tool from standard
    /// input, so the frame does not record its size.
    private static let compacted = "KLUv/QBoPRcA5mxbGZApGQ7YCoX14qtX7q7epExJypQMqP1+BThhAE8ATwAVVXTTkFCJNAoquj+X9/weL7o9Ftf0HC66Z0amw9nEFN0yIlKhTEKK7k6lLbtGi24OhSU5BovujazjtljRPVISGDAADYYABRIKCAYKCBYkGA6GggKEwiAgDgYEBAkHBgYBU1It1iqq6KYhoRJpFFR0fy7v+T1edHssruk5XHTPjEyHs4kpumVEpEKZhBTdnUpbdo0W3RwKS3IMFt2byTpuixXdsVgsFovFiu6akmqxFkV3TUm1WKuoopuGhEqkUVDR/bm85/d40e2xuKbncNE9MzIdziam6JYRkQplElJ0dypt2TVadHMoLMkxWHRv1nFbrOgOTlCCDTK4YASL7gp015RUi7WKKrppSKhEGgUV3Z/Le36PF90ei2t6DhfdMyPT4Wxiim4ZEalQJiFFd6fSll2jReJpDoUlOQbp3kzWcVus6I5OVKKNMrpoRAOBmKghUPz6vwHBZ1QyjAESOEEggUAQIBCEACFgCBAChECBWBIFeaRIPq2yRLAQW2VkPmkGCdfGnY/itXF80G2wqh/gEK0FqFqgfOPxZJ58ADKcbgDSDGjPDEfhykPAy3cmoKwRcEOFoTrydxqvCv789+n/r/94e8YYllN+UmVQe2ex+Dz5ADIc3QCkDWiP55k0VzwCeFxsUDGkjvydthQgH8A8KVsKBJXtKqfp38AH6Hkw4TyWD78KPv3/6//f/7ceZgkoLw5aQroMCqr7oUi4Nm4+Eq+N40O3gVX9AEc0LUDVAvUNjyfz5AOI4XQDkDZAe55n0lzhEeBxsWuYgoI2qRU2qbYmlahJrTSpB01pZxybNKRffrDyc8UO8zEJlEvXTjoVAkLq6du/g31HvwP6E5z21KlpfwbBado73Vxg0E9HX/0BdmmgHgM1HfxbgdIE6iNQ/UDtosaA6jC3ktcsK8hrVsnkNYsY8po1OXmNTJGLwwKQVgE="
    private static let content = Data((0..<400).map {
        "{\"line\":\($0),\"text\":\"synthetic \(String(repeating: "ab", count: $0 % 7))\"}\n"
    }.joined().utf8)

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "ThreadlineSessionReaderTests-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testReadsPlainAndCompactedSessionsInPiecesOfAnySize() throws {
        let frame = try XCTUnwrap(Data(base64Encoded: Self.compacted))
        for url in [try write(Self.content, "plain.jsonl"), try write(frame, "session.jsonl.zst")] {
            XCTAssertEqual(try SessionFileReader.contentByteCount(of: url), Int64(Self.content.count))
            for size in [1, 7, 4_096, Self.content.count, Self.content.count * 2] {
                let reader = try SessionFileReader(url: url)
                var output = Data()
                while case let piece = try reader.read(upToCount: size), !piece.isEmpty { output.append(piece) }
                XCTAssertEqual(output, Self.content, "\(url.lastPathComponent) in pieces of \(size)")
            }
        }
    }

    func testReadsSessionsStoredInSeveralFrames() throws {
        let half = Self.content.count / 2
        let url = try write(
            ZstandardFixture.frame(Self.content.prefix(half)) + ZstandardFixture.frame(Self.content.dropFirst(half)),
            "frames.jsonl.zst"
        )
        XCTAssertEqual(try SessionFileReader.contentByteCount(of: url), Int64(Self.content.count))
        XCTAssertEqual(try SessionFileReader(url: url).read(upToCount: 1 << 20), Self.content)
    }

    func testRejectsDamagedIncompleteAndLinkedFiles() throws {
        let frame = try XCTUnwrap(Data(base64Encoded: Self.compacted))
        let incomplete = try write(frame.dropLast(20), "incomplete.jsonl.zst")
        XCTAssertThrowsError(try SessionFileReader(url: incomplete).read(upToCount: 1 << 20))
        let damaged = try write(Data("not compacted at all".utf8), "damaged.jsonl.zst")
        XCTAssertThrowsError(try SessionFileReader(url: damaged).read(upToCount: 1 << 20))
        XCTAssertThrowsError(try SessionFileReader.contentByteCount(of: damaged))
        let link = root.appending(path: "link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try write(Self.content, "target"))
        XCTAssertThrowsError(try SessionFileReader(url: link))
    }

    func testVisitsCompleteLinesAfterAnOffset() throws {
        let url = try write(Data("one\ntwo\nthree\nunfinished".utf8), "lines.jsonl")
        var lines: [String] = []
        try SessionFileReader(url: url).forEachLine(after: 4) {
            lines.append(String(decoding: $0, as: UTF8.self))
            return true
        }
        XCTAssertEqual(lines, ["two", "three"])
        var visited = 0
        try SessionFileReader(url: url).forEachLine { _ in
            visited += 1
            return false
        }
        XCTAssertEqual(visited, 1)
    }

    private func write(_ data: Data, _ name: String) throws -> URL {
        let url = root.appending(path: name)
        try data.write(to: url)
        return url
    }
}

/// Builds valid frames out of uncompressed blocks.
enum ZstandardFixture {
    static func frame(_ content: Data) -> Data {
        var output = Data([0x28, 0xB5, 0x2F, 0xFD, 0xA0])
        withUnsafeBytes(of: UInt32(content.count).littleEndian) { output.append(contentsOf: $0) }
        var rest = Data(content)
        repeat {
            let block = rest.prefix(64 * 1_024)
            rest = Data(rest.dropFirst(block.count))
            let header = UInt32(block.count) << 3 | (rest.isEmpty ? 1 : 0)
            withUnsafeBytes(of: header.littleEndian) { output.append(contentsOf: $0.prefix(3)) }
            output.append(block)
        } while !rest.isEmpty
        return output
    }
}
