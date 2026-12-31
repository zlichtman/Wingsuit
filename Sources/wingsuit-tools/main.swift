import Foundation
import WingsuitKernel

// wingsuit-tools: helpers that are never shipped and need only the kernel.
//
//   wingsuit-tools steps [steps.jsonl…]    seconds per step for each model, from the timing log
//                                          (by default the app's, beside its History)
//   wingsuit-tools compare <before> <after>  picture sheets or flight strips, pixel for pixel

let usage = """
usage: wingsuit-tools steps [steps.jsonl…]
       wingsuit-tools compare <before folder> <after folder>
"""

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "steps":
    let given = arguments.dropFirst().map { URL(fileURLWithPath: $0) }
    let files = given.isEmpty
        ? [URL.applicationSupportDirectory.appending(path: "Wingsuit/steps.jsonl")]
        : given
    for file in files where !FileManager.default.fileExists(atPath: file.path) {
        FileHandle.standardError.write(Data("no timing log at \(file.path)\n".utf8))
        exit(1)
    }
    print(StepTable.render(files.flatMap { StepLog(file: $0).read() }))
case "compare" where arguments.count == 3:
    exit(ComparePictures.run(before: URL(fileURLWithPath: arguments[1]), after: URL(fileURLWithPath: arguments[2])))
default:
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(2)
}
