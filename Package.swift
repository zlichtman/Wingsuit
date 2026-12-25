// swift-tools-version: 6.2
import PackageDescription

// Package targets:
// - WingsuitKernel: code that needs no window, screen or microphone. Foundation and CoreGraphics
//   only, so it can be tested without launching anything. Shared declarations are `package`.
// - Wingsuit: the app, the only thing installed. Scripts/build-app.sh turns it into Wingsuit.app.
// - WingsuitTests: every check, run by `swift test` (Scripts/test.sh). Nothing in the app is
//   there only for testing.
// - wingsuit-tools: a command-line helper that is never shipped, for jobs that need only the
//   kernel (the table of seconds per step).
let package = Package(
    name: "Wingsuit",
    platforms: [.macOS("26.0")],
    dependencies: [
        // Updates: reads the appcast at SUFeedURL and checks each download against SUPublicEDKey.
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.10.1"),
        // The microphone: Cohere Transcribe on this Mac (the owner's own package).
        .package(url: "https://github.com/zlichtman/TranscribeKit", exact: "0.4.0"),
        .package(url: "https://github.com/Jud/kokoro-coreml.git", exact: "0.11.2"),
        // Only the speech backend. Pocket voices are acquired on request.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.7", traits: ["TTS"]),
    ],
    targets: [
        .target(
            name: "WingsuitKernel",
            path: "Sources/WingsuitKernel"
        ),
        .executableTarget(
            name: "Wingsuit",
            dependencies: [
                "WingsuitKernel",
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "TranscribeKit", package: "TranscribeKit"),
                .product(name: "KokoroCoreML", package: "kokoro-coreml"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/Wingsuit"
        ),
        .executableTarget(
            name: "wingsuit-tools",
            dependencies: ["WingsuitKernel"],
            path: "Sources/wingsuit-tools"
        ),
        // A test target may import an executable target (`@testable import Wingsuit`); an
        // executable may not import another, which is why the picture renderers are tests and
        // not part of wingsuit-tools.
        .testTarget(
            name: "WingsuitTests",
            dependencies: ["Wingsuit", "WingsuitKernel"],
            path: "Tests/WingsuitTests"
        ),
    ]
)
