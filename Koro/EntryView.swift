import SwiftUI
import SwiftData

enum EntryEditMode {
    case create(Folder, onCreate: (Entry) -> Void)
    case edit(Entry)
}

struct EntryEditView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    private let mode: EntryEditMode

    @State private var title: String
    @State private var bodyText: String

    init(folder: Folder, onCreate: @escaping (Entry) -> Void = { _ in }) {
        self.mode = .create(folder, onCreate: onCreate)
        _title = State(initialValue: "")
        _bodyText = State(initialValue: "")
    }

    init(entry: Entry) {
        self.mode = .edit(entry)
        _title = State(initialValue: entry.title)
        _bodyText = State(initialValue: entry.body)
    }

    private var isEditMode: Bool {
        if case .edit = mode { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Title", text: $title)
                .font(.title3)
                .padding(.horizontal)
                .padding(.vertical, 12)

            Divider()

            TextEditor(text: $bodyText)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(UIColor.systemGroupedBackground))
        .navigationTitle(isEditMode ? "Edit Entry" : "New Entry")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isEditMode ? "Save" : "Add") {
                    save()
                    dismiss()
                }
                .disabled(title.isEmpty || bodyText.isEmpty)
            }
        }
    }

    private func save() {
        switch mode {
        case .create(let folder, let onCreate):
            let maxOrder = folder.entries.map { $0.sortOrder }.max() ?? -1
            let newEntry = Entry(title: title, body: bodyText, sortOrder: maxOrder + 1, folder: folder)
            newEntry.bodyHash = FileHashing.sha256(string: bodyText)
            modelContext.insert(newEntry)
            onCreate(newEntry)

        case .edit(let entry):
            let titleChanged = entry.title != title
            let bodyChanged = entry.body != bodyText

            if titleChanged {
                entry.title = title
            }
            if bodyChanged {
                if entry.preservesAudioOnEdit {
                    let old = MarkdownTextHelper.cleanText(from: entry.body)
                    let new = MarkdownTextHelper.cleanText(from: bodyText)
                    if !old.utf16.elementsEqual(new.utf16) {
                        entry.tokens = WordToken.remapped(entry.tokens, from: old, to: new)
                    }
                } else {
                    invalidateAudio(for: entry)
                }
                entry.body = bodyText
                entry.bodyHash = FileHashing.sha256(string: bodyText)
                NoteAnchoring.reanchorNotes(of: entry, in: modelContext)
            }
            if titleChanged || bodyChanged {
                entry.markAsUpdated()
            }
        }
    }

    private func invalidateAudio(for entry: Entry) {
        if let oldURL = entry.audioFileURL {
            let fm = FileManager.default
            let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let resolved = docs.appendingPathComponent(oldURL.lastPathComponent)
            try? fm.removeItem(at: resolved)
        }
        entry.tokens = nil
        entry.audioFileURL = nil
        entry.audioHash = nil
        entry.fileSize = nil
        entry.lastPosition = nil
    }
}

extension WordToken {
    /// Keep timings only for contiguous, unchanged spans of the displayed UTF-16 text.
    nonisolated static func remapped(_ data: Data?, from old: String, to new: String) -> Data {
        let empty = Data("[]".utf8)
        guard let data, let tokens = try? JSONDecoder().decode([WordToken].self, from: data) else {
            return empty
        }
        let before = Array(old.utf16)
        let after = Array(new.utf16)
        let limit = min(before.count, after.count)
        var prefix = 0
        while prefix < limit && before[prefix] == after[prefix] { prefix += 1 }
        // A deletion such as "two three" → "three" shares the first letter.
        // Let the suffix match the entire surviving word.
        if let partial = tokens.first(where: { NSLocationInRange(prefix, $0.nsRange) }) {
            prefix = partial.nsRange.location
        }
        var suffix = 0
        while suffix < limit - prefix && before[before.count - suffix - 1] == after[after.count - suffix - 1] {
            suffix += 1
        }

        let source = before[prefix..<(before.count - suffix)]
        let target = after[prefix..<(after.count - suffix)]
        let spans = matchingSpans(source, target)
        func mapped(_ index: Int) -> Int? {
            if index < prefix { return index }
            if index >= before.count - suffix { return index + after.count - before.count }
            var low = 0
            var high = spans.count
            while low < high {
                let mid = (low + high) / 2
                let span = spans[mid]
                if span.range.contains(index) { return index + span.shift }
                if index < span.range.lowerBound { high = mid } else { low = mid + 1 }
            }
            return nil
        }
        let updated = tokens.compactMap { token -> WordToken? in
            let range = token.nsRange
            guard range.location >= 0, range.length > 0, range.location <= before.count - range.length,
                  let start = mapped(range.location),
                  mapped(NSMaxRange(range) - 1) == start + range.length - 1,
                  before[range.location..<NSMaxRange(range)].elementsEqual(after[start..<(start + range.length)])
            else { return nil }
            return WordToken(word: token.word, nsRange: NSRange(location: start, length: range.length),
                             startTime: token.startTime, endTime: token.endTime)
        }
        return (try? JSONEncoder().encode(updated)) ?? empty
    }

    private typealias Span = (range: Range<Int>, shift: Int)

    /// Myers diff bounded by edit distance, independent of the length of matching passages.
    /// Each diagonal keeps the furthest source position and the matches on that path.
    private nonisolated static func matchingSpans(_ old: ArraySlice<UInt16>, _ new: ArraySlice<UInt16>) -> [Span] {
        let budget = 256
        guard !old.isEmpty, !new.isEmpty else { return [] }
        guard abs(old.count - new.count) <= budget else { return matchingPassages(old, new) }
        typealias Path = (end: Int, spans: [Span])
        var previous: [Int: Path] = [:]
        for distance in 0...budget {
            var next: [Int: Path] = [:]
            for diagonal in stride(from: -distance, through: distance, by: 2) {
                var path: Path
                let deletion = previous[diagonal - 1]
                let insertion = previous[diagonal + 1]
                if distance == 0 {
                    path = (old.startIndex, [])
                } else if let deletion, deletion.end >= (insertion?.end ?? -1) {
                    path = (deletion.end + 1, deletion.spans)
                } else if let insertion {
                    path = insertion
                } else {
                    continue
                }
                let start = path.end
                var j = start - diagonal
                guard start <= old.endIndex, j <= new.endIndex else { continue }
                while path.end < old.endIndex && j < new.endIndex && old[path.end] == new[j] {
                    path.end += 1
                    j += 1
                }
                if start < path.end { path.spans.append((start..<path.end, -diagonal)) }
                if path.end == old.endIndex && j == new.endIndex { return path.spans }
                next[diagonal] = path
            }
            previous = next
        }
        return matchingPassages(old, new)
    }

    /// For large edits, index fixed blocks of the original and scan the edited text
    /// at every offset. Extend exact matches in both directions without reusing text.
    private nonisolated static func matchingPassages(_ old: ArraySlice<UInt16>, _ new: ArraySlice<UInt16>) -> [Span] {
        let width = 16
        guard min(old.count, new.count) >= width else { return [] }
        var blocks: [ArraySlice<UInt16>: [Int]] = [:]
        // Reverse order lets us consume repeated blocks from the earliest occurrence.
        let last = old.startIndex + (old.count / width - 1) * width
        for i in stride(from: last, through: old.startIndex, by: -width) {
            blocks[old[i..<(i + width)], default: []].append(i)
        }

        var spans: [Span] = []
        var oldFloor = old.startIndex
        var newFloor = new.startIndex
        var cursor = newFloor
        while cursor + width <= new.endIndex && oldFloor + width <= old.endIndex {
            let block = new[cursor..<(cursor + width)]
            while let i = blocks[block]?.last, i < oldFloor {
                blocks[block]?.removeLast()
            }
            guard let anchor = blocks[block]?.last else {
                cursor += 1
                continue
            }
            let shift = cursor - anchor
            var start = anchor
            while start > oldFloor && start + shift > newFloor && old[start - 1] == new[start + shift - 1] {
                start -= 1
            }
            var end = anchor + width
            while end < old.endIndex && end + shift < new.endIndex && old[end] == new[end + shift] {
                end += 1
            }
            spans.append((start..<end, shift))
            oldFloor = end
            newFloor = end + shift
            cursor = newFloor
        }
        return spans
    }
}
