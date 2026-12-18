import Foundation

/// Replaces the provisional link targets a converter leaves with anchor IDs, once every chapter has its IDs.
/// A target that cannot be resolved degrades to the start of its chapter, or to plain text, and is reported.
struct LinkResolver {
    private let chapters: [ChapterID: ConvertedChapter]
    private let fragments: [ChapterID: [String: FragmentLocation]]

    init(_ chapters: [ConvertedChapter]) {
        self.chapters = Dictionary(uniqueKeysWithValues: chapters.map { ($0.id, $0) })
        var map: [ChapterID: [String: FragmentLocation]] = [:]
        for chapter in chapters {
            map[chapter.id] = Dictionary(chapter.fragments.map { ($0.fragment, $0.location) }) { first, _ in first }
        }
        self.fragments = map
    }

    enum Resolution: Equatable {
        case start
        case anchor(AnchorID)
        /// The fragment names a detached note, which has no place in the main flow.
        case note
        case missing
    }

    func resolve(_ chapter: ChapterID, fragment: String?) -> Resolution {
        guard let fragment, !fragment.isEmpty else { return .start }
        switch fragments[chapter]?[fragment] {
        case .anchor(let id)?: return .anchor(id)
        case .start?: return .start
        case .note?: return .note
        case nil: return .missing
        }
    }

    func resolve(_ converted: ConvertedChapter, report: inout ImportReport) -> ChapterDocument {
        let path = converted.path
        let own = converted.id
        var local = report
        let document = converted.document.mapInlines { inlines in
            inlines.map { inline -> Inline in
                switch inline {
                case .link(let link):
                    guard case .entry(let chapter, let fragment) = link.target else { return inline }
                    var result = link
                    switch resolve(chapter, fragment: fragment) {
                    case .anchor(let id): result.target = chapter == own ? .anchor(id) : .entry(chapter, anchor: id)
                    case .start: result.target = .entry(chapter, anchor: nil)
                    case .note:
                        result.target = .entry(chapter, anchor: nil)
                        local.add(.loss, .detachedNoteLink, path: path, fragment ?? "")
                    case .missing:
                        result.target = .entry(chapter, anchor: nil)
                        local.add(.warning, .missingAnchor, path: path, fragment ?? "")
                    }
                    return .link(result)
                case .noteRef(let ref):
                    guard case .qualified(let chapter, let fragment) = ref.target else { return inline }
                    switch resolve(chapter, fragment: fragment) {
                    case .anchor(let id):
                        return .noteRef(NoteRef(label: ref.label, target: .qualified(entry: chapter, anchor: id)))
                    case .note:
                        local.add(.loss, .detachedNoteLink, path: path, fragment)
                    default:
                        local.add(.warning, .missingAnchor, path: path, fragment)
                    }
                    // The label stays as a link to the start of the chapter.
                    return .link(Link(target: .entry(chapter, anchor: nil), runs: [TextRun(ref.label)]))
                default:
                    return inline
                }
            }
        }
        report = local
        return document
    }
}
