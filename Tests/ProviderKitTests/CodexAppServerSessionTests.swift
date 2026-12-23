import Foundation
import Testing
@testable import ProviderKit

@Test("JSON-RPC lines survive any chunking and oversized messages are skipped once")
func jsonRPCLineSplitting() {
    let stream = Data("one\n\ntwo\n".utf8) + Data(repeating: 0x61, count: 40) + Data("\nthree\npart".utf8)
    let expected: [JSONRPCLineSplitter.Output] = [
        .line(Data("one".utf8)), .line(Data("two".utf8)), .oversized, .line(Data("three".utf8)),
    ]
    for size in [1, 3, 7, 16, 64, stream.count] {
        var splitter = JSONRPCLineSplitter(maximumMessageBytes: 16)
        var output: [JSONRPCLineSplitter.Output] = []
        for start in stride(from: 0, to: stream.count, by: size) {
            output += splitter.append(Data(stream[start..<min(start + size, stream.count)]))
        }
        #expect(output == expected, "chunk size \(size)")
        #expect(splitter.append(Data("ial\n".utf8)) == [.line(Data("partial".utf8))])
    }
}

@Test("JSON values keep their type whatever the decoding order")
func jsonValueDecodingTypes() throws {
    let json = #"{"s":"1","t":true,"f":false,"n":null,"i":1,"z":0,"d":-2.5e3,"a":[1,"x",[],{}],"o":{"k":[null]},"e":""}"#
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    #expect(value == .object([
        "s": .string("1"), "t": .bool(true), "f": .bool(false), "n": .null, "i": .number(1), "z": .number(0),
        "d": .number(-2_500), "a": .array([.number(1), .string("x"), .array([]), .object([:])]),
        "o": .object(["k": .array([.null])]), "e": .string(""),
    ]))
}

@Test("A real child process is read past notifications, server requests, and stale answers")
func codexSessionIgnoresUnrelatedMessages() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "threadline-appserver-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appending(path: "codex")
    try Data(#"""
    #!/bin/sh
    while IFS= read -r line; do
      id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
      [ -n "$id" ] || continue
      echo '{"method":"thread/updated","params":{"text":"noise"}}'
      echo "{\"id\":$id,\"method\":\"server/request\",\"params\":{}}"
      echo '{"id":9999,"result":{"thread":{"id":"stale"}}}'
      case "$line" in
        *includeTurns*) echo "{\"id\":$id,\"result\":{\"thread\":{\"id\":\"thread-$id\"}}}" ;;
        *sortKey*) echo "{\"id\":$id,\"result\":{\"data\":[{\"id\":\"a$id\"},{\"id\":\"b$id\"}],\"nextCursor\":null}}" ;;
        *) echo "{\"id\":$id,\"result\":{}}" ;;
      esac
    done
    """#.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

    let threads = try await CodexStdioAppServer(executableURL: executable).fetchThreads(since: nil)
    #expect(threads.map { $0.value["id"]?.stringValue } == ["thread-4", "thread-5", "thread-6", "thread-7"])

    // An excluded session is never requested from the child process.
    let remaining = try await CodexStdioAppServer(executableURL: executable).fetchThreads(since: nil, excluding: ["a2", "b3"])
    #expect(remaining.map { $0.value["id"]?.stringValue } == ["thread-4", "thread-5"])
}
