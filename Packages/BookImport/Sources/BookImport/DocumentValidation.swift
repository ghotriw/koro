public enum DocumentIssue: Equatable, Sendable {
    /// Two nodes of the chapter, in any scope, share an anchor. The projection keeps the first in reading order.
    case duplicateAnchor(AnchorID)
    /// A note reference points to a note the document does not store.
    case missingNote(String)
    case invalidHeadingLevel(Int)
    /// An anchor or note ID outside ASCII. Swift compares canonically equivalent strings as equal, so such IDs can
    /// merge. The importer issues short ASCII IDs and keeps source fragments in source references.
    case nonASCIIIdentifier(String)
}

extension ChapterDocument {
    /// Structural problems the types cannot rule out. Reading order: main flow, then notes by ID.
    /// A chapter with issues still projects and opens.
    public func issues() -> [DocumentIssue] {
        var issues: [DocumentIssue] = []
        var seen: Set<AnchorID> = []
        var reported: Set<AnchorID> = []
        var reportedNonASCII: Set<String> = []

        func visit(_ blocks: [Block]) {
            for block in blocks {
                note(block.anchor)
                switch block.content {
                case .heading(let level, let inlines):
                    if !(1...6).contains(level) { issues.append(.invalidHeadingLevel(level)) }
                    visit(inlines)
                case .paragraph(let inlines):
                    visit(inlines)
                case .quotation(let blocks):
                    visit(blocks)
                case .list(let list):
                    for item in list.items {
                        note(item.anchor)
                        visit(item.blocks)
                    }
                case .image, .sceneBreak:
                    break
                }
            }
        }

        func visit(_ inlines: [Inline]) {
            for inline in inlines {
                switch inline {
                case .noteRef(let ref):
                    if case .local(let id) = ref.target, notes[id] == nil { issues.append(.missingNote(id)) }
                case .anchor(let id):
                    note(id)
                default:
                    break
                }
            }
        }

        func note(_ anchor: AnchorID?) {
            guard let anchor else { return }
            if !anchor.utf8.allSatisfy({ $0 < 0x80 }), reportedNonASCII.insert(anchor).inserted {
                issues.append(.nonASCIIIdentifier(anchor))
            }
            if !seen.insert(anchor).inserted, reported.insert(anchor).inserted {
                issues.append(.duplicateAnchor(anchor))
            }
        }

        visit(blocks)
        for id in notes.keys.sorted() {
            if !id.utf8.allSatisfy({ $0 < 0x80 }) { issues.append(.nonASCIIIdentifier(id)) }
            visit(notes[id] ?? [])
        }
        return issues
    }
}
