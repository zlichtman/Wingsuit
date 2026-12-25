import SwiftUI

/// Names and terms the owner uses that speech recognition may not know, kept on this Mac. Passed to
/// TranscribeKit, which writes a listed word where the sound fits it about as well.
enum DictationWords {
    static let key = "dictationWords"
    static let limit = 2000

    /// One entry per line or comma, without repeats. Answers to an approval and stops are left out:
    /// the list must never make a yes, a no or a stop more likely to be heard.
    static func parse(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split { $0 == "," || $0.isNewline }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { word in
                word.contains(where: \.isLetter) && SpokenTurn.approvalAnswer(word) == nil
                    && !SpokenTurn.isStop(word) && seen.insert(word.lowercased()).inserted
            }
    }

    static func saved(in defaults: UserDefaults = .standard) -> [String] {
        parse(defaults.string(forKey: key) ?? "")
    }
}

/// Settings → Voice → Speech Recognition → Names and Terms.
struct DictationWordsRow: View {
    @AppStorage(DictationWords.key) private var words = ""
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        let saved = DictationWords.parse(words)
        SettingRow("Names and Terms", saved.isEmpty ? "Words to listen for, spelled your way." : saved.joined(separator: ", ")) {
            Button("Edit") { draft = words; editing = true }.accessibilityLabel("Edit names and terms")
        }
        .lineLimit(2)
        .sheet(isPresented: $editing) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Names and Terms").font(.title2.bold())
                TextEditor(text: $draft)
                    .font(.body).scrollContentBackground(.hidden).focused($focused)
                    .frame(height: 158).padding(10)
                    .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.12)))
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text("Ghostty, Supabase, Dr. Nakamura")
                                .foregroundStyle(.secondary).padding(.leading, 15).padding(.top, 10)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .accessibilityLabel("Names and Terms")
                    .onChange(of: draft) { _, text in
                        if text.count > DictationWords.limit { draft = String(text.prefix(DictationWords.limit)) }
                    }
                HStack(alignment: .firstTextBaseline) {
                    Text("Separate with commas or lines. Leave out everyday words. Stays on this Mac.")
                    Spacer()
                    Text("\(draft.count) / \(DictationWords.limit)").monospacedDigit()
                }.foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel") { editing = false }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        words = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        editing = false
                    }.keyboardShortcut(.defaultAction)
                }
            }.padding(24).frame(width: 520).onAppear { focused = true }
        }
    }
}
