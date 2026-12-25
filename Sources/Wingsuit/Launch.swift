import AppKit
import SwiftUI

/// Writes a line to standard error when WINGSUIT_LOG is set. For checking behaviour from a
/// terminal; silent otherwise.
func debugLog(_ message: @autoclosure () -> String) {
    guard ProcessInfo.processInfo.environment["WINGSUIT_LOG"] != nil else { return }
    FileHandle.standardError.write(Data((message() + "\n").utf8))
}

@main
@MainActor
enum Launch {
    private static var delegate: AppDelegate?
    private static var terminateSource: DispatchSourceSignal?

    static func main() {
        let application = NSApplication.shared
        // A polite request to stop (the install script sends one) quits the ordinary way, so the
        // wings fly home first.
        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminate.setEventHandler { NSApp.terminate(nil) }
        terminate.resume()
        Launch.terminateSource = terminate
        let delegate = AppDelegate()
        Launch.delegate = delegate
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
    }
}
