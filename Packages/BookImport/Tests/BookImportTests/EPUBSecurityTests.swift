import Foundation
import Testing
import ZIPFoundation

@testable import BookImport

@Suite struct EPUBSecurityTests {
    @Test func rejectsAnArchiveEntryThatLeavesTheArchive() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>Text.</p>")
        epub.rawEntries = [("../evil.txt", Data("x".utf8))]
        let url = try epub.build()
        #expect(throws: ImportError.unsafePath("../evil.txt")) { try EPUBImporter.importBook(at: url) }
    }

    @Test func rejectsAbsoluteAndNestedTraversalEntries() throws {
        for name in ["/etc/passwd", "OEBPS/../../escape.xhtml", "a/b/../../../c"] {
            var epub = EPUBBuilder()
            epub.chapter("a.xhtml", "<p>Text.</p>")
            epub.rawEntries = [(name, Data("x".utf8))]
            let url = try epub.build()
            #expect(throws: ImportError.unsafePath(name)) { try EPUBImporter.importBook(at: url) }
        }
    }

    @Test func rejectsAManifestPathThatLeavesTheArchive() throws {
        var epub = EPUBBuilder()
        epub.chapter("../../outside.xhtml", "<p>Text.</p>")
        epub.omittedFiles = ["../../outside.xhtml"]
        let url = try epub.build()
        #expect(throws: ImportError.unsafePath("../../outside.xhtml")) { try EPUBImporter.importBook(at: url) }
    }

    @Test func stopsAtTheTotalUnpackedSizeLimit() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>\(String(repeating: "word ", count: 2000))</p>")
        let url = try epub.build()
        let limits = ImportLimits(maxTotalBytes: 4 * 1024)
        #expect {
            try EPUBImporter.importBook(at: url, limits: limits)
        } throws: {
            if case ImportError.archiveTooLarge = $0 { return true }
            return false
        }
    }

    @Test func stopsAtTheSizeLimitOfOneEntry() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>\(String(repeating: "word ", count: 2000))</p>")
        let url = try epub.build()
        let limits = ImportLimits(maxEntryBytes: 4 * 1024)
        #expect {
            try EPUBImporter.importBook(at: url, limits: limits)
        } throws: {
            if case ImportError.archiveTooLarge = $0 { return true }
            return false
        }
    }

    @Test func countsBytesActuallyReadNotOnlyDeclaredOnes() throws {
        // Declared sizes pass the up-front check; the running count must still stop the read.
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>\(String(repeating: "word ", count: 2000))</p>")
        let url = try epub.build()
        let declared = try Archive(url: url, accessMode: .read).reduce(0) { $0 + Int($1.uncompressedSize) }
        let limits = ImportLimits(maxTotalBytes: declared, maxEntryBytes: declared)
        // Reading the same file twice (spine and nav) would exceed the total only through the running count.
        _ = try? EPUBImporter.importBook(at: url, limits: limits)
        let archive = try EPUBArchive(url: url, limits: ImportLimits(maxTotalBytes: declared))
        _ = try archive.read("OEBPS/a.xhtml")
        #expect(throws: ImportError.self) { _ = try archive.read("OEBPS/a.xhtml") }
    }

    @Test func limitsTheNestingOfADocument() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml", String(repeating: "<div>", count: 400) + "<p>deep</p>" + String(repeating: "</div>", count: 400))
        let url = try epub.build()
        #expect {
            try EPUBImporter.importBook(at: url)
        } throws: {
            if case ImportError.unparsableXML(let path, _, _, _) = $0 { return path == "OEBPS/a.xhtml" }
            return false
        }
    }

    @Test func rejectsAFileThatIsNotAnArchive() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("not-a-zip-\(UUID().uuidString).epub")
        try Data("plain text".utf8).write(to: url)
        #expect {
            try EPUBImporter.importBook(at: url)
        } throws: {
            if case ImportError.unreadableArchive = $0 { return true }
            return false
        }
    }

    @Test func obfuscatedFontsAloneAreNotDRM() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>Readable.</p>")
        epub.files["OEBPS/font.otf"] = Data([1, 2, 3])
        epub.encryption = """
            <?xml version="1.0"?>
            <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
            <enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/font.otf"/></enc:CipherData></enc:EncryptedData>
            </encryption>
            """
        let result = try importChecked(epub)
        #expect(try text(result.book.chapters[0]) == "Readable.")
        #expect(result.report.issues.contains { $0.kind == .encryption && $0.severity == .note })
    }

    @Test func reportsDRMWhenTheTextCannotBeRead() throws {
        var epub = EPUBBuilder()
        epub.rawChapter(
            "a.xhtml", String(decoding: [0x8f, 0x13, 0x77, 0x02, 0xff, 0x00, 0x41] as [UInt8], as: UTF8.self))
        epub.encryption = """
            <?xml version="1.0"?>
            <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
            <enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/a.xhtml"/></enc:CipherData></enc:EncryptedData>
            </encryption>
            """
        let url = try epub.build()
        #expect(throws: ImportError.drmProtected(["OEBPS/a.xhtml"])) { try EPUBImporter.importBook(at: url) }
    }

    @Test func aBrokenDocumentWithoutEncryptionIsNotCalledDRM() throws {
        var epub = EPUBBuilder()
        epub.rawChapter("a.xhtml", "<html><body><p>oops</body></html>")
        let url = try epub.build()
        #expect {
            try EPUBImporter.importBook(at: url)
        } throws: {
            if case ImportError.unparsableXML = $0 { return true }
            return false
        }
    }
}
