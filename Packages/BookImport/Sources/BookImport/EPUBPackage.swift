import Foundation

struct ManifestItem {
    var id: String
    /// Normalized path inside the archive.
    var path: String
    var mediaType: String
    var properties: Set<String>
}

struct SpineItem {
    var item: ManifestItem
    var linear: Bool
}

/// A contents entry before its target is resolved against the chapters.
struct RawContentsItem {
    var label: String
    var path: String?
    var fragment: String?
    var children: [RawContentsItem]
}

/// The package document and what `container.xml` points to.
struct EPUBPackage {
    var opfPath: String
    var version: String
    var title: String?
    var credits: [Credit]
    var language: String?
    var manifest: [String: ManifestItem]
    var spine: [SpineItem]
    var ncxID: String?
    var coverItem: ManifestItem?
}

enum EPUBPackageReader {
    static let opf = "http://www.idpf.org/2007/opf"

    static func read(_ archive: EPUBArchive, report: inout ImportReport) throws -> EPUBPackage {
        let containerPath = "META-INF/container.xml"
        let container = try XMLTree.parse(
            try archive.read(containerPath), path: containerPath, maxDepth: archive.limits.maxXMLDepth)
        let rootfile = container.descendants(named: "rootfile").first { $0.attribute("full-path") != nil }
        guard let fullPath = rootfile?.attribute("full-path") else {
            throw ImportError.invalidPackage(path: containerPath, message: "no rootfile with a full-path")
        }
        guard let opfPath = ArchivePath.normalize(fullPath), !opfPath.isEmpty else {
            throw ImportError.unsafePath(fullPath)
        }
        let package = try XMLTree.parse(
            try archive.read(opfPath), path: opfPath, maxDepth: archive.limits.maxXMLDepth)
        guard package.name == "package" else {
            throw ImportError.invalidPackage(path: opfPath, message: "the root element is \(package.name), not package")
        }

        var manifest: [String: ManifestItem] = [:]
        for element in package.firstChild("manifest")?.children(named: "item") ?? [] {
            guard let id = element.attribute("id"), let href = element.attribute("href") else { continue }
            let reference = ArchivePath.resolve(href, from: opfPath)
            guard let path = reference.path, !path.isEmpty else { throw ImportError.unsafePath(href) }
            let properties = Set(
                (element.attribute("properties") ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
            if manifest[id] != nil {
                report.add(.warning, .spine, path: opfPath, "the manifest repeats the id \(id); the first item is used")
                continue
            }
            manifest[id] = ManifestItem(
                id: id, path: path, mediaType: element.attribute("media-type") ?? "", properties: properties)
        }

        var spine: [SpineItem] = []
        let spineElement = package.firstChild("spine")
        for itemref in spineElement?.children(named: "itemref") ?? [] {
            guard let idref = itemref.attribute("idref"), let item = manifest[idref] else {
                report.add(
                    .warning, .spine, path: opfPath,
                    "an itemref names no manifest item: \(itemref.attribute("idref") ?? "")")
                continue
            }
            spine.append(SpineItem(item: item, linear: itemref.attribute("linear")?.lowercased() != "no"))
        }
        if spine.isEmpty { throw ImportError.invalidPackage(path: opfPath, message: "the spine has no readable item") }

        let metadata = package.firstChild("metadata")
        let (title, credits, language) = readMetadata(metadata, report: &report, path: opfPath)

        var cover: ManifestItem?
        cover = manifest.values.sorted { $0.id < $1.id }.first { $0.properties.contains("cover-image") }
        if cover == nil {
            let name = metadata?.children(named: "meta").first { $0.attribute("name") == "cover" }
            if let id = name?.attribute("content"), let item = manifest[id], item.mediaType.hasPrefix("image/") {
                cover = item
            }
        }

        return EPUBPackage(
            opfPath: opfPath, version: package.attribute("version") ?? "", title: title, credits: credits,
            language: language, manifest: manifest, spine: spine, ncxID: spineElement?.attribute("toc"),
            coverItem: cover)
    }

    private static let roles: [String: String] = [
        "aut": "author", "edt": "editor", "trl": "translator", "ill": "illustrator", "nrt": "narrator",
        "pbl": "publisher", "ctb": "contributor",
    ]

    private static func readMetadata(
        _ metadata: XMLTag?, report: inout ImportReport, path: String
    ) -> (String?, [Credit], String?) {
        guard let metadata else { return (nil, [], nil) }
        let metas = metadata.children(named: "meta")
        func refinements(of element: XMLTag, property: String) -> [String] {
            guard let id = element.attribute("id") else { return [] }
            return metas.filter { $0.attribute("refines") == "#" + id && $0.attribute("property") == property }
                .map(\.collapsedText)
        }

        var title: String?
        let titles = metadata.children(named: "title").filter { !$0.collapsedText.isEmpty }
        if let main = titles.first(where: { refinements(of: $0, property: "title-type").contains("main") }) {
            title = main.collapsedText
        } else {
            title = titles.first?.collapsedText
        }

        var credits: [Credit] = []
        for (tag, fallback) in [("creator", "author"), ("contributor", "contributor"), ("publisher", "publisher")] {
            for element in metadata.children(named: tag) {
                let name = element.collapsedText
                guard !name.isEmpty else { continue }
                let code = refinements(of: element, property: "role").first ?? element.attribute("role", in: opf)
                let role = code.map { roles[$0.lowercased()] ?? $0 } ?? fallback
                credits.append(Credit(name: name, role: role))
            }
        }
        let language = metadata.children(named: "language").map(\.collapsedText).first { !$0.isEmpty }
        return (title, credits, language)
    }

    // MARK: Contents

    static func readContents(
        _ archive: EPUBArchive, package: EPUBPackage, report: inout ImportReport
    ) -> [RawContentsItem] {
        // EPUB 3 navigation document first, the NCX second. A damaged one is reported and the other is tried:
        // the contents are navigation, and the spine already holds every chapter.
        let nav = package.manifest.values.sorted { $0.id < $1.id }.first { $0.properties.contains("nav") }
        let ncx =
            package.ncxID.flatMap { package.manifest[$0] }
            ?? package.manifest.values.sorted { $0.id < $1.id }.first { $0.mediaType == "application/x-dtbncx+xml" }
        for (item, parse) in [(nav, parseNav), (ncx, parseNCX)]
            as [(ManifestItem?, (XMLTag, String) -> [RawContentsItem]?)]
        {
            guard let item else { continue }
            do {
                let root = try XMLTree.parse(
                    try archive.read(item.path), path: item.path, maxDepth: archive.limits.maxXMLDepth,
                    xhtmlEntities: true)
                if let items = parse(root, item.path), !items.isEmpty {
                    if let path = damagedTarget(in: items) {
                        report.add(
                            .warning, .contents, path: item.path,
                            "the contents are damaged: \(damagedLimit) or more different items lead to the start of \(path)"
                        )
                        continue
                    }
                    return items
                }
            } catch {
                report.add(
                    .warning, .contents, path: item.path, "the contents cannot be read: \(error.localizedDescription)")
            }
        }
        return []
    }

    /// Items with different labels that lead to the start of one file (no fragment) make the contents damaged
    /// from this many on. Two are common: "Part One" and "Chapter One" can share a start.
    static let damagedLimit = 3

    /// The path that `damagedLimit` or more differently labelled items lead to the start of, if any.
    static func damagedTarget(in items: [RawContentsItem]) -> String? {
        var labels: [String: Set<String>] = [:]
        var order: [String] = []
        func walk(_ items: [RawContentsItem]) {
            for item in items {
                if let path = item.path, item.fragment?.isEmpty ?? true, !item.label.isEmpty {
                    if labels[path] == nil { order.append(path) }
                    labels[path, default: []].insert(item.label)
                }
                walk(item.children)
            }
        }
        walk(items)
        return order.first { (labels[$0]?.count ?? 0) >= damagedLimit }
    }

    private static func tokens(_ value: String?) -> Set<String> {
        Set((value ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
    }

    private static func parseNav(_ root: XMLTag, path: String) -> [RawContentsItem]? {
        let navs = root.descendants(named: "nav")
        guard
            let toc = navs.first(where: { tokens($0.attribute("type", in: XMLNamespace.epub)).contains("toc") })
                ?? navs.first(where: { $0.attribute("type", in: XMLNamespace.epub) == nil })
        else { return nil }
        guard let list = toc.firstChild("ol") ?? toc.firstChild("ul") else { return nil }
        return navItems(list, path: path, depth: 0)
    }

    private static func navItems(_ list: XMLTag, path: String, depth: Int) -> [RawContentsItem] {
        guard depth < 64 else { return [] }
        return list.children(named: "li").map { li in
            let label = li.childElements.first { $0.name == "a" || $0.name == "span" }
            var item = RawContentsItem(label: label?.collapsedText ?? "", path: nil, fragment: nil, children: [])
            if let label, label.name == "a", let href = label.attribute("href") {
                let reference = ArchivePath.resolve(href, from: path)
                item.path = reference.path
                item.fragment = reference.fragment
            }
            if let nested = li.firstChild("ol") ?? li.firstChild("ul") {
                item.children = navItems(nested, path: path, depth: depth + 1)
            }
            return item
        }
    }

    private static func parseNCX(_ root: XMLTag, path: String) -> [RawContentsItem]? {
        guard let map = root.firstChild("navmap") else { return nil }
        return ncxItems(map, path: path, depth: 0)
    }

    private static func ncxItems(_ parent: XMLTag, path: String, depth: Int) -> [RawContentsItem] {
        guard depth < 64 else { return [] }
        return parent.children(named: "navpoint").map { point in
            var item = RawContentsItem(
                label: point.firstChild("navlabel")?.firstChild("text")?.collapsedText ?? "", path: nil, fragment: nil,
                children: ncxItems(point, path: path, depth: depth + 1))
            if let src = point.firstChild("content")?.attribute("src") {
                let reference = ArchivePath.resolve(src, from: path)
                item.path = reference.path
                item.fragment = reference.fragment
            }
            return item
        }
    }

    // MARK: Encryption

    /// The font-obfuscation algorithms change only font bytes. They never make text unreadable.
    static let obfuscation: Set<String> = [
        "http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC",
    ]

    /// Paths listed in `encryption.xml`, with their algorithm.
    static func readEncryption(_ archive: EPUBArchive, report: inout ImportReport) -> [String: String] {
        let path = "META-INF/encryption.xml"
        guard archive.contains(path) else { return [:] }
        do {
            let root = try XMLTree.parse(try archive.read(path), path: path, maxDepth: archive.limits.maxXMLDepth)
            var result: [String: String] = [:]
            for data in root.descendants(named: "encrypteddata") {
                guard let uri = data.firstDescendant("cipherreference")?.attribute("URI") else { continue }
                let reference = ArchivePath.resolve(uri, from: "")
                guard let target = reference.path else { continue }
                result[target] = data.firstDescendant("encryptionmethod")?.attribute("Algorithm") ?? "unknown"
            }
            return result
        } catch {
            report.add(
                .warning, .encryption, path: path, "encryption.xml cannot be read: \(error.localizedDescription)")
            return [:]
        }
    }
}
