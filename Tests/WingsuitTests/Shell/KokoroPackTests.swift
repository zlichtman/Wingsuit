import Foundation
import Testing
@testable import Wingsuit

extension AllChecks.ShellChecks {
    @Test func kokoroPackRejectsCorruptArchive() async throws {
        let root = Project.scratch("corrupt-pack")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "invalid")
        try Data("invalid".utf8).write(to: file)
        let pack = KokoroPack(directory: root.appending(path: "Kokoro"))
        #expect(!pack.installed && !pack.canRemove && !pack.downloading)
        do {
            _ = try await KokoroPack.unpack(file, beside: pack.directory)
            Issue.record("Accepted a bad archive")
        } catch CocoaError.fileReadCorruptFile {}
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["invalid"])
    }

}
