// Codable forms of the document nodes. Field names and node kinds are the JSON of
// docs/books-data-model.md#chapter-document-v1. Optional fields are omitted when nil, empty mark sets are omitted,
// and `DocumentCodec` writes keys in sorted order, so equal documents give equal bytes.

private func corrupted(_ decoder: any Decoder, _ message: String) -> DecodingError {
    DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: message))
}

extension ChapterDocument: Codable {
    private enum CodingKeys: String, CodingKey { case version, language, blocks, notes }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .version)
        guard version == Self.schemaVersion else { throw DocumentError.unsupportedVersion(version) }
        language = try c.decodeIfPresent(String.self, forKey: .language)
        blocks = try c.decode([Block].self, forKey: .blocks)
        notes = try c.decodeIfPresent([String: [Block]].self, forKey: .notes) ?? [:]
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.schemaVersion, forKey: .version)
        try c.encodeIfPresent(language, forKey: .language)
        try c.encode(blocks, forKey: .blocks)
        try c.encode(notes, forKey: .notes)
    }
}

extension Block: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, anchor, language, level, inlines, blocks, ordered, start, style, items, resource, alt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        anchor = try c.decodeIfPresent(String.self, forKey: .anchor)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        switch try c.decode(String.self, forKey: .kind) {
        case "heading":
            let level = try c.decode(Int.self, forKey: .level)
            guard (1...6).contains(level) else {
                throw corrupted(decoder, "Heading level \(level) is not 1 through 6.")
            }
            content = .heading(level: level, inlines: try c.decode([Inline].self, forKey: .inlines))
        case "paragraph":
            content = .paragraph(inlines: try c.decode([Inline].self, forKey: .inlines))
        case "quotation":
            content = .quotation(blocks: try c.decode([Block].self, forKey: .blocks))
        case "list":
            content = .list(
                List(
                    ordered: try c.decode(Bool.self, forKey: .ordered),
                    start: try c.decodeIfPresent(Int.self, forKey: .start),
                    style: try c.decodeIfPresent(ListStyle.self, forKey: .style) ?? .decimal,
                    items: try c.decode([ListItem].self, forKey: .items)))
        case "image":
            content = .image(
                Image(
                    resource: try c.decode(String.self, forKey: .resource),
                    alt: try c.decodeIfPresent(String.self, forKey: .alt)))
        case "sceneBreak":
            content = .sceneBreak
        case let kind:
            throw corrupted(decoder, "Unknown block kind \"\(kind)\".")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch content {
        case .heading(let level, let inlines):
            try c.encode("heading", forKey: .kind)
            try c.encode(level, forKey: .level)
            try c.encode(inlines, forKey: .inlines)
        case .paragraph(let inlines):
            try c.encode("paragraph", forKey: .kind)
            try c.encode(inlines, forKey: .inlines)
        case .quotation(let blocks):
            try c.encode("quotation", forKey: .kind)
            try c.encode(blocks, forKey: .blocks)
        case .list(let list):
            try c.encode("list", forKey: .kind)
            try c.encode(list.ordered, forKey: .ordered)
            try c.encodeIfPresent(list.start, forKey: .start)
            if list.style != .decimal { try c.encode(list.style, forKey: .style) }
            try c.encode(list.items, forKey: .items)
        case .image(let image):
            try c.encode("image", forKey: .kind)
            try c.encode(image.resource, forKey: .resource)
            try c.encodeIfPresent(image.alt, forKey: .alt)
        case .sceneBreak:
            try c.encode("sceneBreak", forKey: .kind)
        }
        try c.encodeIfPresent(anchor, forKey: .anchor)
        try c.encodeIfPresent(language, forKey: .language)
    }
}

extension TextRun: Codable {
    private enum CodingKeys: String, CodingKey { case text, language, marks }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        marks = Set(try c.decodeIfPresent([Mark].self, forKey: .marks) ?? [])
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        try c.encodeIfPresent(language, forKey: .language)
        if !marks.isEmpty { try c.encode(marks.sorted(), forKey: .marks) }
    }
}

extension Inline: Codable {
    private enum CodingKeys: String, CodingKey { case kind, label, target, inlines, id }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard c.contains(.kind) else {
            self = .text(try TextRun(from: decoder))
            return
        }
        switch try c.decode(String.self, forKey: .kind) {
        case "link":
            self = .link(
                Link(
                    target: try c.decode(LinkTarget.self, forKey: .target),
                    runs: try c.decode([TextRun].self, forKey: .inlines)))
        case "noteRef":
            self = .noteRef(
                NoteRef(
                    label: try c.decode(String.self, forKey: .label),
                    target: try c.decode(NoteTarget.self, forKey: .target)))
        case "hardBreak":
            self = .hardBreak
        case "anchor":
            self = .anchor(try c.decode(String.self, forKey: .id))
        case let kind:
            throw corrupted(decoder, "Unknown inline kind \"\(kind)\".")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .text(let run):
            try run.encode(to: encoder)
        case .link(let link):
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode("link", forKey: .kind)
            try c.encode(link.target, forKey: .target)
            try c.encode(link.runs, forKey: .inlines)
        case .noteRef(let ref):
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode("noteRef", forKey: .kind)
            try c.encode(ref.label, forKey: .label)
            try c.encode(ref.target, forKey: .target)
        case .hardBreak:
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode("hardBreak", forKey: .kind)
        case .anchor(let id):
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode("anchor", forKey: .kind)
            try c.encode(id, forKey: .id)
        }
    }
}

extension LinkTarget: Codable {
    private enum CodingKeys: String, CodingKey { case url, entry, anchor }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let url = try c.decodeIfPresent(String.self, forKey: .url) {
            self = .external(url: url)
        } else if let entry = try c.decodeIfPresent(String.self, forKey: .entry) {
            self = .entry(entry, anchor: try c.decodeIfPresent(String.self, forKey: .anchor))
        } else {
            self = .anchor(try c.decode(String.self, forKey: .anchor))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .external(let url):
            try c.encode(url, forKey: .url)
        case .anchor(let anchor):
            try c.encode(anchor, forKey: .anchor)
        case .entry(let entry, let anchor):
            try c.encode(entry, forKey: .entry)
            try c.encodeIfPresent(anchor, forKey: .anchor)
        }
    }
}

/// A local target is a plain string, as in the specification's example. A qualified one is an object.
extension NoteTarget: Codable {
    private enum CodingKeys: String, CodingKey { case entry, anchor }

    public init(from decoder: any Decoder) throws {
        if let id = try? decoder.singleValueContainer().decode(String.self) {
            self = .local(id)
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self = .qualified(
            entry: try c.decode(String.self, forKey: .entry),
            anchor: try c.decode(String.self, forKey: .anchor))
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .local(let id):
            var c = encoder.singleValueContainer()
            try c.encode(id)
        case .qualified(let entry, let anchor):
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(entry, forKey: .entry)
            try c.encode(anchor, forKey: .anchor)
        }
    }
}
