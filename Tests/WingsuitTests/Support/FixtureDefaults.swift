import Foundation

/// The UserDefaults suites some checks make for themselves. A suite named the usual way keeps its
/// file in ~/Library/Preferences, and emptying it (`removePersistentDomain`) leaves the file there:
/// that is how hundreds of old test files piled up. Deleting the file afterwards is not enough
/// either, because the preferences daemon writes the empty suite back a few seconds later. So a
/// fixture suite is named by a path in the temporary folder, where the system keeps its file
/// instead, and `remove` empties it and deletes that file.
enum FixtureDefaults {
    /// The temporary folder this run's fixture suites live in.
    static let folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appending(path: "wingsuit-tests/defaults", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    /// A new suite for `name` ("Wingsuit.SettingsFixture.<id>"), kept in `folder`.
    static func suite(_ name: String) -> UserDefaults? {
        UserDefaults(suiteName: folder.appending(path: name).path)
    }

    /// Empties the suite, deletes its file, and checks that nothing of it is in Preferences.
    static func remove(_ defaults: UserDefaults, suite name: String) {
        let path = folder.appending(path: name).path
        defaults.removePersistentDomain(forName: path)
        CFPreferencesAppSynchronize(path as CFString)
        try? FileManager.default.removeItem(atPath: path + ".plist")
        // "Wingsuit.SettingsFixture.<id>" is the SettingsFixture.
        let kind = name.split(separator: ".").dropFirst().first.map(String.init) ?? name
        // The daemon writes an emptied suite back seconds later, so a look in Preferences right
        // now proves little on its own. What keeps Preferences clean is where the suite lives:
        // the check holds the suite to the temporary folder, outside Preferences, as well.
        let preferences = URL.libraryDirectory.appending(path: "Preferences", directoryHint: .isDirectory)
        let leftover = preferences.appending(path: "\(name).plist")
        check("the \(kind) leaves no file in Preferences",
              path.hasPrefix(FileManager.default.temporaryDirectory.path) && !path.hasPrefix(preferences.path)
                && !FileManager.default.fileExists(atPath: leftover.path))
        print("fixture removed: \(name)")
    }
}
