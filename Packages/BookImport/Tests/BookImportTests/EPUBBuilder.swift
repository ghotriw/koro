import Foundation
import ZIPFoundation

@testable import BookImport

/// Builds small EPUB files in a temporary folder, so no binary fixture lives in the repository.
struct EPUBBuilder {
    struct Item {
        var id: String
        var href: String
        var mediaType: String = "application/xhtml+xml"
        var properties: String?
        var linear = true
        var inSpine = true
        var data: Data
    }

    var title: String? = "Test Book"
    var language: String? = "en"
    var creators: [String] = ["Ann Author"]
    var extraMetadata = ""
    var items: [Item] = []
    var files: [String: Data] = [:]
    /// Extra entries written as given, even when their names are unsafe.
    var rawEntries: [(String, Data)] = []
    var navXHTML: String?
    var ncx: String?
    var opfDirectory = "OEBPS"
    var encryption: String?
    var coverImageID: String?
    /// Item hrefs whose file is left out of the archive.
    var omittedFiles: Set<String> = []

    static func xhtml(_ body: String, lang: String? = nil, head: String = "") -> String {
        let language = lang.map { " xml:lang=\"\($0)\" lang=\"\($0)\"" } ?? ""
        return """
            <?xml version="1.0" encoding="utf-8"?>
            <!DOCTYPE html>
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"\(language)>
            <head><title>t</title>\(head)</head>
            <body>\(body)</body>
            </html>
            """
    }

    mutating func chapter(
        _ name: String, _ body: String, linear: Bool = true, lang: String? = nil, inSpine: Bool = true
    ) {
        items.append(
            Item(
                id: name.replacingOccurrences(of: ".", with: "-"), href: name, linear: linear, inSpine: inSpine,
                data: Data(Self.xhtml(body, lang: lang).utf8)))
    }

    mutating func rawChapter(_ name: String, _ document: String) {
        rawChapterData(name, Data(document.utf8))
    }

    mutating func rawChapterData(_ name: String, _ data: Data) {
        items.append(Item(id: name.replacingOccurrences(of: ".", with: "-"), href: name, data: data))
    }

    mutating func image(_ name: String, bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47], type: String = "image/png") {
        items.append(
            Item(
                id: name.replacingOccurrences(of: ".", with: "-"), href: name, mediaType: type, inSpine: false,
                data: Data(bytes)))
    }

    /// An EPUB 3 navigation document from nested `(label, href, children)` entries.
    static func nav(_ entries: [(String, String?, [Any])]) -> String {
        func list(_ entries: [(String, String?, [Any])]) -> String {
            let items = entries.map { label, href, children -> String in
                let head = href.map { "<a href=\"\($0)\">\(label)</a>" } ?? "<span>\(label)</span>"
                let nested = children.compactMap { $0 as? (String, String?, [Any]) }
                return "<li>\(head)\(nested.isEmpty ? "" : list(nested))</li>"
            }
            return "<ol>\(items.joined())</ol>"
        }
        return xhtml("<nav epub:type=\"toc\">\(list(entries))</nav>")
    }

    func build(named name: String = UUID().uuidString) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "BookImportTests", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(name).epub")
        try? FileManager.default.removeItem(at: url)
        let archive = try Archive(url: url, accessMode: .create)

        func add(_ path: String, _ data: Data, method: CompressionMethod = .deflate) throws {
            try archive.addEntry(
                with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: method,
                provider: { position, size in data.subdata(in: Int(position)..<Int(position) + size) })
        }

        try add("mimetype", Data("application/epub+zip".utf8), method: .none)
        let prefix = opfDirectory.isEmpty ? "" : opfDirectory + "/"
        try add(
            "META-INF/container.xml",
            Data(
                """
                <?xml version="1.0"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                <rootfiles><rootfile full-path="\(prefix)content.opf" media-type="application/oebps-package+xml"/></rootfiles>
                </container>
                """.utf8))
        if let encryption { try add("META-INF/encryption.xml", Data(encryption.utf8)) }

        var manifest = items.map { item -> String in
            let properties = item.properties.map { " properties=\"\($0)\"" } ?? ""
            return "<item id=\"\(item.id)\" href=\"\(item.href)\" media-type=\"\(item.mediaType)\"\(properties)/>"
        }
        if navXHTML != nil {
            manifest.append(
                "<item id=\"nav\" href=\"nav.xhtml\" media-type=\"application/xhtml+xml\" properties=\"nav\"/>")
        }
        if ncx != nil {
            manifest.append("<item id=\"ncx\" href=\"toc.ncx\" media-type=\"application/x-dtbncx+xml\"/>")
        }
        let spine = items.filter(\.inSpine).map { "<itemref idref=\"\($0.id)\"\($0.linear ? "" : " linear=\"no\"")/>" }
        let creatorXML = creators.map { "<dc:creator>\($0)</dc:creator>" }.joined()
        let titleXML = title.map { "<dc:title>\($0)</dc:title>" } ?? ""
        let languageXML = language.map { "<dc:language>\($0)</dc:language>" } ?? ""
        let cover = coverImageID.map { "<meta name=\"cover\" content=\"\($0)\"/>" } ?? ""
        try add(
            prefix + "content.opf",
            Data(
                """
                <?xml version="1.0" encoding="utf-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
                <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
                <dc:identifier id="id">urn:uuid:1</dc:identifier>\(titleXML)\(languageXML)\(creatorXML)\(cover)\(extraMetadata)
                </metadata>
                <manifest>\(manifest.joined())</manifest>
                <spine\(ncx != nil ? " toc=\"ncx\"" : "")>\(spine.joined())</spine>
                </package>
                """.utf8))
        for item in items where !omittedFiles.contains(item.href) { try add(prefix + item.href, item.data) }
        if let navXHTML { try add(prefix + "nav.xhtml", Data(navXHTML.utf8)) }
        if let ncx { try add(prefix + "toc.ncx", Data(ncx.utf8)) }
        for (path, data) in files.sorted(by: { $0.key < $1.key }) { try add(path, data) }
        for (path, data) in rawEntries { try add(path, data) }
        return url
    }
}
