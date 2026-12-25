import AppKit
import WingsuitKernel

/// Ask for two actions against a made-up view. Only inspect the replies. No TaskRunner,
/// screen capture, executor, history or canvas participates in this check.
@MainActor
enum ModelCheck {
    typealias Step = @MainActor @Sendable (String, [AgentTurn], String) -> AsyncThrowingStream<StepEvent, Error>

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// The four sample buttons, in drawing order (left to right, bottom to top). Shuffled for a
    /// real model; the self-test fixes it so its stand-in model knows where Harbor is.
    static let buttons = ["Harbor", "Forest", "Meadow", "Canyon"]

    /// Tests the model with two requests about a sample picture. A model in LM Studio is got ready
    /// first (`LMStudio.ready`), outside the time limit, since a load can take a while. `onLine`
    /// gets what is happening ("Loading", "Testing") and nil at the end.
    static func run(choice: ModelChoice, key: String?, step: Step? = nil,
                    timeout: Duration = .seconds(60), layout: [String]? = nil, includeControls: Bool? = nil,
                    onLine: @escaping @MainActor (String?) -> Void = { _ in }) async throws {
        // LM Studio's own reason comes through as it is (`LMStudio.Problem`), so the picker can
        // offer what to do about it.
        if step == nil, LMStudio.serves(choice) {
            try await LMStudio.ready(model: choice.model, baseURL: choice.baseURL, onLine: onLine)
        } else if step == nil {
            // Restored Ollama choices may predate server-specific capability records.
            try await choice.verifyLocalDestination()
        }
        onLine(choice.provider.onDevice ? "Testing a click with control labels and a visual" : "Testing a sample click and label")
        defer { onLine(nil) }
        let client = ModelClient(choice: choice, key: key)
        let ask: Step = step ?? { system, turns, _ in
            client.step(system: system, turns: turns, allowWebSearch: false)
        }
        let order = layout ?? buttons.shuffled()
        // Match the real planner. Local vision models also get AX centers.
        // This measures tool grounding, not independent visual recognition.
        let useControls = includeControls ?? choice.provider.onDevice
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await probe(step: ask, layout: order, includeControls: useControls) }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw Failure("The model check timed out. Try again when the model is ready.")
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
            try Task.checkCancellation()
        } catch {
            try Task.checkCancellation()
            if error is Failure || error is CancellationError { throw error }
            throw Failure(Conversation.line(for: error, choice: choice))
        }
    }

    private static func probe(step: Step, layout: [String], includeControls: Bool) async throws {
        try Task.checkCancellation()
        let (picture, target, marks) = try sample(layout)

        func ask(_ goal: String, tool: String) async throws -> ActionArguments {
            try Task.checkCancellation()
            let system = "Use exactly one \(tool) tool call. No other actions. The screen is 640 × 384 pixels, origin top left."
                + (includeControls ? " For a named target, copy the matching x and y. Never scale these coordinates." : "")
            let prompt = includeControls ? goal + "\n\n" + Executor.describe(Executor.ranked(marks, limit: marks.count)) : goal
            let turn = AgentTurn.request(text: prompt, image: picture.jpeg)
            var calls: [ToolCall] = []
            var reply: AgentReply?
            for try await event in step(system, [turn], goal) {
                try Task.checkCancellation()
                switch event {
                case .callClosed(let call): calls.append(call)
                case .finished(let result): reply = result
                default: break
                }
            }
            try Task.checkCancellation()
            guard let reply, !reply.truncated, !reply.paused, reply.droppedCalls == 0,
                  calls.count == 1, reply.calls == calls, let call = calls.first,
                  call.name == tool, let arguments = TaskProgress.arguments(for: call)
            else { throw Failure("Expected one complete \(tool) action. Check that the model supports tools.") }
            return arguments
        }

        let click = try await ask("Click the Harbor button once.", tool: "click")
        guard let x = click.x, let y = click.y, target.contains(CGPoint(x: x, y: y)),
              (click.clicks ?? 1) == 1, (click.button ?? "left") == "left"
        else { throw Failure("The model missed the sample button or selected the wrong click. Expected centre (\(Int(target.midX)), \(Int(target.midY))). Received (\(click.x ?? -1), \(click.y ?? -1)), \(click.clicks ?? 1) click(s).") }

        let show = try await ask("Draw an on-screen label with exactly this text: Ready", tool: "show")
        guard show.kind == "label", show.text == "Ready"
        else { throw Failure("The model didn’t return the requested label and text.") }
    }

    /// Draw in AppKit points at 1× and report the target in top-left image coordinates.
    private static func sample(_ layout: [String]) throws -> (Sighting, CGRect, [Executor.Mark]) {
        let problem = Failure("Wingsuit couldn’t prepare the sample image.")
        let frame = CGRect(x: 0, y: 0, width: 640, height: 384)
        guard let context = CGContext(data: nil, width: 640, height: 384, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw problem }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(frame)
        let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 34, weight: .medium),
                                                     .foregroundColor: NSColor.black]
        var target = CGRect.zero
        var marks: [Executor.Mark] = []
        for (index, name) in layout.enumerated() {
            let rect = CGRect(x: 40 + (index % 2) * 320, y: 40 + (index / 2) * 192, width: 240, height: 112)
            NSColor(srgbRed: 0.82, green: 0.89, blue: 1, alpha: 1).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 16, yRadius: 16).fill()
            let label = NSAttributedString(string: name, attributes: style)
            let size = label.size()
            label.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
            let box = CGRect(x: rect.minX, y: frame.height - rect.maxY, width: rect.width, height: rect.height)
            marks.append(.init(role: "button", label: name, center: CGPoint(x: box.midX, y: box.midY)))
            if name == "Harbor" { target = box }
        }
        guard let image = context.makeImage(),
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.9])
        else { throw problem }
        return (Sighting(displayID: 0, frame: frame, scale: 1, image: image, jpeg: jpeg, capturedAt: .now), target, marks)
    }
}
