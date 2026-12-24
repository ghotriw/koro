import BookImport
import Foundation

@testable import KoroLibrary

/// Builds small EPUB files in a temporary folder with a stored (uncompressed) ZIP writer, so the tests need no
/// binary fixture and no extra dependency.
struct TestEPUB {
    var chapters: [(name: String, body: String, linear: Bool)] = []
    var images: [(name: String, bytes: [UInt8])] = []
    var cover: String?
    var title = "Test Book"

    mutating func chapter(_ name: String, _ body: String, linear: Bool = true) {
        chapters.append((name, body, linear))
    }

    /// Two chapters, a note of the second chapter referenced from the first, an image with alternative text and a
    /// link between the chapters.
    static func standard() -> TestEPUB {
        var epub = TestEPUB()
        epub.images = [("pic.png", [1, 2, 3, 4, 5])]
        epub.cover = "pic.png"
        epub.chapter(
            "one.xhtml",
            """
            <h1 id="start">One</h1>
            <p>Local<a id="r1" epub:type="noteref" href="#fn1">1</a> and far<a epub:type="noteref" href="two.xhtml#n7">7</a>.</p>
            <p>Go to <a href="two.xhtml">chapter two</a>. <img src="pic.png" alt="A picture"/></p>
            <aside epub:type="footnote" id="fn1"><p>The local note.</p></aside>
            """)
        epub.chapter(
            "two.xhtml",
            """
            <h1>Two</h1>
            <p>Second chapter text.</p>
            <aside epub:type="footnote" id="n7"><p>Seven is here.</p></aside>
            """)
        return epub
    }

    func write() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).epub")
        var zip = StoredZip()
        zip.add("mimetype", Data("application/epub+zip".utf8))
        zip.add(
            "META-INF/container.xml",
            Data(
                """
                <?xml version="1.0"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
                </container>
                """.utf8))
        var manifest = chapters.map {
            "<item id=\"\($0.name.replacingOccurrences(of: ".", with: "-"))\" href=\"\($0.name)\" media-type=\"application/xhtml+xml\"/>"
        }
        manifest += images.map {
            "<item id=\"\($0.name.replacingOccurrences(of: ".", with: "-"))\" href=\"\($0.name)\" media-type=\"image/png\"/>"
        }
        let spine = chapters.map {
            "<itemref idref=\"\($0.name.replacingOccurrences(of: ".", with: "-"))\"\($0.linear ? "" : " linear=\"no\"")/>"
        }
        let coverMeta =
            cover.map { "<meta name=\"cover\" content=\"\($0.replacingOccurrences(of: ".", with: "-"))\"/>" } ?? ""
        zip.add(
            "OEBPS/content.opf",
            Data(
                """
                <?xml version="1.0" encoding="utf-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
                <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="id">urn:uuid:1</dc:identifier><dc:title>\(title)</dc:title><dc:language>en</dc:language>
                <dc:creator>Ann Author</dc:creator>\(coverMeta)
                </metadata>
                <manifest>\(manifest.joined())</manifest>
                <spine>\(spine.joined())</spine>
                </package>
                """.utf8))
        for chapter in chapters {
            zip.add(
                "OEBPS/\(chapter.name)",
                Data(
                    """
                    <?xml version="1.0" encoding="utf-8"?>
                    <!DOCTYPE html>
                    <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
                    <head><title>t</title></head><body>\(chapter.body)</body></html>
                    """.utf8))
        }
        for image in images { zip.add("OEBPS/\(image.name)", Data(image.bytes)) }
        try zip.data().write(to: url)
        return url
    }
}

/// A ZIP archive of stored entries.
struct StoredZip {
    private var body = Data()
    private var directory = Data()
    private var count: UInt16 = 0

    mutating func add(_ path: String, _ data: Data) {
        let name = Data(path.utf8)
        let crc = Self.crc32(data)
        let offset = UInt32(body.count)
        body += Self.local(name: name, crc: crc, size: UInt32(data.count))
        body += name
        body += data
        directory += Self.central(name: name, crc: crc, size: UInt32(data.count), offset: offset)
        directory += name
        count += 1
    }

    func data() -> Data {
        var result = body
        result.append(directory)
        result.append(le32(0x0605_4B50))
        result.append(le16(0))
        result.append(le16(0))
        result.append(le16(count))
        result.append(le16(count))
        result.append(le32(UInt32(directory.count)))
        result.append(le32(UInt32(body.count)))
        result.append(le16(0))
        return result
    }

    private static func local(name: Data, crc: UInt32, size: UInt32) -> Data {
        var header = Data()
        header.append(le32(0x0403_4B50))
        header.append(le16(20))
        header.append(le16(0))
        header.append(le16(0))
        header.append(le16(0))
        header.append(le16(0x21))
        header.append(le32(crc))
        header.append(le32(size))
        header.append(le32(size))
        header.append(le16(UInt16(name.count)))
        header.append(le16(0))
        return header
    }

    private static func central(name: Data, crc: UInt32, size: UInt32, offset: UInt32) -> Data {
        var header = Data()
        header.append(le32(0x0201_4B50))
        header.append(le16(20))
        header.append(le16(20))
        header.append(le16(0))
        header.append(le16(0))
        header.append(le16(0))
        header.append(le16(0x21))
        header.append(le32(crc))
        header.append(le32(size))
        header.append(le32(size))
        header.append(le16(UInt16(name.count)))
        header.append(le16(0))
        header.append(le16(0))
        header.append(le16(0))
        header.append(le16(0))
        header.append(le32(0))
        header.append(le32(offset))
        return header
    }

    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}

private func le16(_ value: UInt16) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
private func le32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }

extension ChapterDocument {
    /// Link and note-reference targets as short strings, in reading order, with chapter IDs as they are.
    func forEachTargetForTests(_ body: (String) -> Void) {
        func visit(_ blocks: [Block]) {
            for block in blocks {
                switch block.content {
                case .heading(_, let inlines), .paragraph(let inlines):
                    for inline in inlines {
                        switch inline {
                        case .link(let link):
                            if case .entry(let id, _) = link.target { body("entry \(id)") }
                        case .noteRef(let ref):
                            if case .qualified(let id, _) = ref.target { body("qualified \(id)") }
                        default: break
                        }
                    }
                case .quotation(let inner): visit(inner)
                case .list(let list): list.items.forEach { visit($0.blocks) }
                case .image, .sceneBreak: break
                }
            }
        }
        visit(blocks)
        for id in notes.keys.sorted() { visit(notes[id] ?? []) }
    }
}
