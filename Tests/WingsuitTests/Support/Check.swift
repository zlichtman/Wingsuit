import Testing

/// One named check: printed ("check: <name> ok", or FAILED),
/// and recorded as a Swift Testing expectation under the same name, so a failure fails
/// `swift test` and the printed list can be compared with an earlier run name for name.
/// `detail` is added to the printed line only when the check fails. The place is taken from plain
/// literals, so a file calling this needs no `import Testing`.
func check(_ name: String, _ ok: Bool, detail: String? = nil,
           fileID: String = #fileID, filePath: String = #filePath, line: Int = #line, column: Int = #column) {
    print("check: \(name) \(ok ? "ok" : "FAILED" + (detail.map { " (\($0))" } ?? ""))")
    #expect(ok, Comment(rawValue: name),
            sourceLocation: SourceLocation(fileID: fileID, filePath: filePath, line: line, column: column))
}
