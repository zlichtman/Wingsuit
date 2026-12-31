import Foundation

/// Where things are in this copy of the project, found from this file's own path, so the tests
/// work from any working directory.
enum Project {
    /// The folder with Package.swift: this file is Tests/WingsuitTests/Support/Paths.swift.
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let scripts = root.appending(path: "Scripts", directoryHint: .isDirectory)

    /// A new empty folder for one test's files, in the temporary folder, never in the project.
    static func scratch(_ name: String) -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "wingsuit-tests/\(name)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
