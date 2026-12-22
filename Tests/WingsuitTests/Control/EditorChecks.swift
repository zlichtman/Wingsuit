import Foundation
@testable import Wingsuit

/// Synthetic AX evidence and editor readback. Does not open Mail or post events.
@MainActor
enum EditorChecks {
    static func run() {
        func check(_ name: String, _ passed: Bool) {
            WingsuitTests.check(name, passed)
        }
        func editor(_ role: String, editable: Bool? = true, settable: Bool = false,
                    valueWritable: Bool = false, focused: Bool = true, protected: Bool = false,
                    sameProcess: Bool = false, attached: Bool = true, contentEditable: Bool = false,
                    evidence more: TextEvidence = TextEvidence()) -> EditorKind? {
            var evidence = more
            evidence.role = role
            evidence.editable = editable ?? more.editable
            evidence.selectedTextSettable = settable || more.selectedTextSettable
            evidence.valueSettable = valueWritable || more.valueSettable
            evidence.contentEditable = contentEditable ? true : more.contentEditable
            return EditorKind.resolve(role: role, evidence: evidence, focused: focused, protected: protected,
                                      sameProcess: sameProcess, attachedToFrontWindow: attached)
        }
        check("Mail-like helper editor bound to the compose window", editor("AXWebArea") == .richText)
        check("helper text area needs editing evidence",
              editor("AXTextArea") == .richText && editor("AXTextArea", editable: nil) == nil
                && editor("AXTextArea", editable: nil, valueWritable: true) == .richText)
        // The same test as the key-by-key fallback's (`TextEvidence`), so rich editors are written
        // through Accessibility where they allow it, in any app.
        check("a web area whose whole document is editable (its value can be set) is a rich editor",
              editor("AXWebArea", editable: nil, valueWritable: true) == .richText)
        check("an editor named as the caret's editable ancestor is a rich editor",
              editor("AXGroup", editable: nil, evidence: TextEvidence(editableAncestor: true)) == .richText
                && editor("AXGroup", editable: nil, evidence: TextEvidence(highestEditableAncestor: true)) == .richText)
        check("a caret line or a movable selection range marks an editor",
              editor("AXWebArea", editable: nil, evidence: TextEvidence(insertionPoint: true)) == .richText
                && editor("AXTextArea", editable: nil, evidence: TextEvidence(rangeSettable: true)) == .richText)
        check("an element marked not editable is no editor, whatever else it says",
              editor("AXWebArea", editable: false, valueWritable: true) == nil
                && editor("AXGroup", editable: nil, evidence: TextEvidence(editableAncestor: true, contentEditable: false)) == nil)
        check("a value that is not text (a slider's, a grid cell's, a list's) says nothing about typing",
              !TextEvidence(role: "AXSlider", valueSettable: true).takesText
                && !TextEvidence(role: "AXCell", valueSettable: true).takesText
                && !TextEvidence(role: "AXList", valueSettable: true).takesText
                && !TextEvidence(valueSettable: true).takesText
                && TextEvidence(role: "AXWebArea", valueSettable: true).takesText)
        check("group supports writing through selected text", editor("AXGroup", editable: nil, settable: true) == .richText)
        check("content-editable host", editor("AXWebArea", editable: nil, contentEditable: true) == .richText)
        check("a document viewer cannot permit writing", editor("AXWebArea", editable: nil) == nil)
        check("read-only outweighs selection support", editor("AXGroup", editable: false, settable: true) == nil)
        check("protected or stale editor refused", editor("AXWebArea", protected: true) == nil &&
              editor("AXWebArea", focused: false) == nil && editor("AXWebArea", attached: false) == nil)
        check("wrong window refused even for in-process web content",
              editor("AXWebArea", sameProcess: true, attached: false) == nil)
        check("unrelated and non-text elements refused", editor("AXTextField") == nil &&
              editor("AXButton", sameProcess: true) == nil && editor("AXStaticText") == nil)
        check("writable native roles accepted", editor("AXTextField", sameProcess: true) == .singleLine &&
              editor("AXTextArea", editable: nil, valueWritable: true, sameProcess: true) == .multiline)
        check("native viewer needs evidence of editability", editor("AXTextArea", editable: nil, sameProcess: true) == nil)
        check("content-editable text area stays rich",
              editor("AXTextArea", sameProcess: true, contentEditable: true) == .richText)
        let signature = "\n\nSam 🌤️"
        let body = "Hi Jo,\nThursday works."
        check("opaque caret preserves existing signature",
              EditorKind.inserted(body, before: signature, after: body + signature))
        check("partial or duplicate body cannot verify",
              !EditorKind.inserted(body, before: signature, after: "Hi" + signature) &&
              !EditorKind.inserted(body, before: signature, after: body + body + signature))
        check("same-sized replacement outside inserted range refused",
              !EditorKind.inserted("abc", before: "xyz", after: "abcyxz"))
        check("overlapping prefix verifies exact insertion",
              EditorKind.inserted("xy", before: "xx", after: "xxyx"))
    }
}
