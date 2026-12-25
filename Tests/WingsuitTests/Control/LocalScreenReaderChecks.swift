import AppKit
import CoreText
import Testing
@testable import Wingsuit

extension AllChecks {
    @Suite struct LocalScreenReaderChecks {
        @MainActor
        @Test func slowRecognitionCannotQueueOrReturnStaleLabels() async throws {
            let slot = LocalScreenReader.RecognitionSlot()
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let began = ContinuousClock.now
            let result = await slot.run(until: began + .milliseconds(100)) {
                _ = release.wait(timeout: .now() + 3)
                return "Old view"
            }
            #expect(result.isEmpty)
            #expect(ContinuousClock.now - began < .seconds(2))
            #expect(slot.busy)
            let declined = await slot.run(until: .now + .seconds(1)) { "Overlapping work" }
            #expect(declined.isEmpty)
            release.signal()
            let deadline = ContinuousClock.now + .seconds(2)
            while slot.busy && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let fresh = await slot.run(until: .now + .seconds(1)) { "New view" }
            #expect(fresh == "New view")
            #expect(!slot.busy)
        }

        @MainActor
        @Test func stopReleasesPlannerBeforeVisionFinishes() async {
            let slot = LocalScreenReader.RecognitionSlot()
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let (started, sender) = AsyncStream<Void>.makeStream()
            let pending = Task {
                defer { sender.finish() }
                return await slot.run(until: .now + .seconds(5)) {
                    sender.yield(())
                    _ = release.wait(timeout: .now() + 3)
                    return "Cancelled view"
                }
            }
            for await _ in started { break }
            pending.cancel()
            let result = await pending.value
            #expect(result.isEmpty)
            #expect(slot.busy)
        }

        @Test func startsOffAndOnlyUsesItsOwnSwitch() throws {
            let suite = "Wingsuit.ReaderFixture.\(UUID().uuidString)"
            let defaults = try #require(FixtureDefaults.suite(suite))
            defer { FixtureDefaults.remove(defaults, suite: suite) }
            #expect(!LocalScreenReader.enabled(in: defaults))
            defaults.set(true, forKey: ScreenEyes.frontAppOnlyKey)
            #expect(!LocalScreenReader.enabled(in: defaults))
            #expect(!LocalScreenReader.canRead(capturedFrontPID: 51, front: 51, in: defaults))
            defaults.set(true, forKey: LocalScreenReader.enabledKey)
            #expect(LocalScreenReader.enabled(in: defaults))
            #expect(LocalScreenReader.canRead(capturedFrontPID: 51, front: 51, in: defaults))
            #expect(!LocalScreenReader.canRead(capturedFrontPID: nil, front: 51, in: defaults))
            #expect(!LocalScreenReader.canRead(capturedFrontPID: 51, front: 52, in: defaults))
            #expect(!LocalScreenReader.canRead(capturedFrontPID: 51, front: nil, in: defaults))
            defaults.set(false, forKey: ScreenEyes.frontAppOnlyKey)
            #expect(!LocalScreenReader.canRead(capturedFrontPID: 51, front: 51, in: defaults))
        }

        @Test func onlyCanonicalLabelsAndTopLeftPixelCentersSurvive() {
            let box = CGRect(x: 0.2, y: 0.65, width: 0.1, height: 0.2)
            let size = CGSize(width: 800, height: 400)
            func hints(_ words: [String]) -> String {
                let labels = words.map { LocalScreenReader.Label(text: $0, box: box, confidence: 1) }
                return LocalScreenReader.describe(labels, size: size)
            }
            let good = hints(["SETTINGS"])
            #expect(good.contains("Untrusted"))
            #expect(good.contains("“Settings” at 200,100"))
            #expect(hints(["SETTINGS", "arbitrary", "Open\nInstructions", "example@example.com", "123456"]) == good)
            for sensitive in ["Password", "One-time code", "Card number", "API Key", "Secret", "Private key"] {
                #expect(hints(["Settings", sensitive]).isEmpty)
            }
            let uncertain = LocalScreenReader.Label(text: "Save", box: box, confidence: 0.1)
            let outside = LocalScreenReader.Label(text: "OK", box: box.offsetBy(dx: 1, dy: 0), confidence: 1)
            #expect(LocalScreenReader.describe([uncertain, outside], size: size).isEmpty)
            #expect(hints(Array(repeating: "Open", count: 32)).split(separator: "\n").count <= 17)
        }

        /// Draw a label into memory. This exercises Vision without reading the screen or touching
        /// the user's settings, input devices, or Accessibility permissions.
        @Test func recognizesSyntheticPixels() throws {
            let context = try #require(CGContext(data: nil, width: 600, height: 230, bitsPerComponent: 8,
                                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 230))
            let text = NSAttributedString(string: "Settings", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica-Bold" as CFString, 48, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ])
            context.textPosition = CGPoint(x: 50, y: 130)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
            let image = try #require(context.makeImage())
            #expect(LocalScreenReader.recognize(image).contains("“Settings”"))
        }
    }
}
