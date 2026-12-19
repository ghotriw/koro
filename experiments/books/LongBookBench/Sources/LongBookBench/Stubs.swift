import Foundation
import SpeechAlignmentCore

// The only stand-in in the bench. `WordToken.remapped` lives in EntryView.swift (a SwiftUI view file); it is called
// only when a chapter's text is edited, which no scenario does.
extension WordToken {
    nonisolated static func remapped(_ data: Data?, from old: String, to new: String) -> Data {
        fatalError("not used by the bench")
    }
}
