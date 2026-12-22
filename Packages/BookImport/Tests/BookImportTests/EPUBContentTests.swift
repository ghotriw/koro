import Foundation
import Testing

@testable import BookImport

@Suite struct EPUBContentTests {
    @Test func decodesEntitiesOnceAndStoresTextLiterally() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>&amp;amp; &lt;b&gt; &#169; &#x1F600; caf&#233;</p>")
        let book = try importChecked(epub).book
        #expect(try text(book.chapters[0]) == "&amp; <b> © 😀 café")
    }

    @Test func aMalformedDocumentNamesItsFile() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>fine</p>")
        epub.chapter("b.xhtml", "<p>unclosed<div></p>")
        let url = try epub.build()
        #expect {
            try EPUBImporter.importBook(at: url)
        } throws: {
            guard case ImportError.unparsableXML(let path, _, _, _) = $0 else { return false }
            return path == "OEBPS/b.xhtml"
        }
    }

    @Test func keepsNoBreakSpacesAndRemovesSoftHyphens() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml", "<h1>Ti\u{00AD}tle</h1><p>10\u{00A0}km   con\u{00AD}sti\u{00AD}tu\u{00AD}tion\n\t next</p>")
        let result = try importChecked(epub)
        #expect(try text(result.book.chapters[0]) == "Title\n10\u{00A0}km constitution next")
        #expect(result.book.chapters[0].title == "Title")
        let removed = result.report.issues.first { $0.kind == .softHyphen }
        #expect(removed?.severity == .note && removed?.count == 4)
    }

    @Test(arguments: [
        "<!DOCTYPE html PUBLIC \"-//W3C//DTD XHTML 1.1//EN\" \"http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd\">", "",
        "<!DOCTYPE html>", "<!DOCTYPE html [ <!-- <!ENTITY c \"x\"> --> ]>",
    ])
    func resolvesNamedXHTMLEntities(doctype: String) throws {
        var epub = EPUBBuilder()
        let body =
            "<p>one&nbsp;two &mdash; caf&eacute; &hellip; &copy; &amp;amp; &alpha;&lt;</p><!-- &nbsp; --><![CDATA[&nbsp;]]>"
        epub.rawChapter(
            "a.xhtml",
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n\(doctype)\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>t</title></head><body>\(body)</body></html>"
        )
        let result = try importChecked(epub, checkText: false)
        let expected = "one\u{00A0}two — café … © &amp; α<\n&nbsp;"
        #expect(try text(result.book.chapters[0]) == expected)
    }

    @Test func aDocumentThatDeclaresItsOwnEntitiesFailsInsteadOfLosingTheirText() throws {
        var epub = EPUBBuilder()
        epub.rawChapter(
            "a.xhtml",
            "<!DOCTYPE html [ <!ENTITY mine \"own\"> ]>\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><p>&mine;</p></body></html>"
        )
        let url = try epub.build()
        #expect {
            try EPUBImporter.importBook(at: url)
        } throws: {
            guard case ImportError.unparsableXML(let path, _, _, _) = $0 else { return false }
            return path == "OEBPS/a.xhtml"
        }
    }

    @Test func anUnknownEntityIsStillAnErrorWithThePath() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>fine</p>")
        epub.chapter("b.xhtml", "<p>one&notanentity;two</p>")
        let url = try epub.build()
        #expect {
            try EPUBImporter.importBook(at: url)
        } throws: {
            guard case ImportError.unparsableXML(let path, let line, _, _) = $0 else { return false }
            return path == "OEBPS/b.xhtml" && line > 0
        }
    }

    /// With a DOCTYPE, `XMLParser` drops an undeclared entity without an error, so the importer must catch it first.
    @Test func anUnknownEntityUnderADoctypeFailsInsteadOfVanishing() throws {
        var epub = EPUBBuilder()
        epub.rawChapter(
            "a.xhtml",
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<!DOCTYPE html PUBLIC \"-//W3C//DTD XHTML 1.1//EN\" \"http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd\">\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>t</title></head><body>\n<p>a&nbsp;b&bogus;c</p></body></html>"
        )
        let url = try epub.build()
        #expect {
            try EPUBImporter.importBook(at: url)
        } throws: {
            guard case ImportError.unparsableXML(let path, let line, let column, let message) = $0 else { return false }
            return path == "OEBPS/a.xhtml" && line == 4 && column == 12 && message.contains("&bogus;")
        }
    }

    @Test func aNamedEntityInUTF16FailsInsteadOfVanishing() throws {
        var epub = EPUBBuilder()
        let xml =
            "<?xml version=\"1.0\" encoding=\"UTF-16\"?>\n<!DOCTYPE html PUBLIC \"-//W3C//DTD XHTML 1.1//EN\" \"http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd\">\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>t</title></head><body><p>a&nbsp;b</p></body></html>"
        epub.rawChapterData("a.xhtml", xml.data(using: .utf16)!)
        let url = try epub.build()
        #expect {
            try EPUBImporter.importBook(at: url)
        } throws: {
            guard case ImportError.unparsableXML(let path, let line, _, let message) = $0 else { return false }
            return path == "OEBPS/a.xhtml" && line == 3 && message.contains("&nbsp;")
        }
    }

    @Test func anAmpersandThatIsNoReferenceStaysText() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>R&amp;D &amp;bogus; &#38;x;</p>")
        let result = try importChecked(epub, checkText: false)
        #expect(try text(result.book.chapters[0]) == "R&D &bogus; &x;")
    }

    @Test func collapsesSourceWhitespaceAndKeepsBreaks() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            "<div>  loose text <p>  Hello,\n   <em>big</em>   world.  <br/>  Next line <br/></p>   more loose  </div>")
        let book = try importChecked(epub).book
        #expect(try text(book.chapters[0]) == "loose text\nHello, big world.\nNext line\nmore loose")
        let blocks = book.chapters[0].document.blocks
        #expect(blocks.count == 3)
    }

    @Test func omitsHiddenTextAndReportsIt() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            """
            <p>Seen.</p><p hidden="">Secret one.</p><div style="color: red; Display : None"><p>Secret two.</p></div>
            <p>Also <span style="visibility:hidden">invisible</span>seen.</p>
            """)
        let result = try importChecked(epub)
        #expect(try text(result.book.chapters[0]) == "Seen.\nAlso seen.")
        let hidden = result.report.issues.first { $0.kind == .hiddenText }
        #expect(hidden?.count == "Secret one.".count + "Secret two.".count + "invisible".count)
    }

    @Test func issuesAsciiAnchorsAndKeepsSourceFragmentsInReferences() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            """
            <p>Text <a id="глава-1"/>middle <span id="Ünï"></span>end.</p>
            <h2 id="é">Title</h2>
            <p><a href="#%D0%B3%D0%BB%D0%B0%D0%B2%D0%B0-1">back</a></p>
            """)
        let result = try importChecked(epub)
        let document = result.book.chapters[0].document
        #expect(document.issues().isEmpty)
        let projection = try document.projection()
        #expect(projection.anchors.keys.allSatisfy { $0.utf8.allSatisfy { $0 < 0x80 } })
        #expect(projection.anchors.count == 3)
        let references = result.book.sourceReferences.filter { $0.fragment != nil }
        #expect(references.map(\.fragment) == ["глава-1", "Ünï", "é"])
        #expect(references.allSatisfy { $0.chapter == "c1" && $0.anchor != nil })
        // The inline anchors sit where the source put them.
        let first = try #require(references[0].anchor)
        #expect(projection.anchors[first] == "Text ".utf16.count)
        // The link to the first fragment resolved, percent-decoded, to the same chapter.
        guard case .paragraph(let inlines) = document.blocks[2].content, case .link(let link) = inlines[0] else {
            Issue.record("expected a link")
            return
        }
        #expect(link.target == .anchor(first))
    }

    @Test func idsOnEmptyElementsLeadToTheNextBlock() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            "<p>One.</p><div id=\"wrap\"><a id=\"page2\"/><span id=\"page2b\"/></div><p><a id=\"only\"/></p><p>Two.</p>"
        )
        let result = try importChecked(epub)
        let projection = try result.book.chapters[0].document.projection()
        #expect(projection.text == "One.\nTwo.")
        let references = Dictionary(
            uniqueKeysWithValues: result.book.sourceReferences.compactMap { reference in
                reference.fragment.map { ($0, reference.anchor) }
            })
        for fragment in ["wrap", "page2", "page2b", "only"] {
            let anchor = try #require(references[fragment] ?? nil)
            #expect(projection.anchors[anchor] == "One.\n".utf16.count)
        }
    }

    @Test func readsNumberingStyleAndStartOfOrderedLists() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            """
            <ol type="a" start="3"><li>first</li><li>second<ol type="I"><li>deep</li></ol></li></ol>
            <ul><li>bullet</li></ul>
            """)
        let book = try importChecked(epub).book
        #expect(try text(book.chapters[0]) == "c. first\nd. second\nI. deep\nbullet")
        guard case .list(let list) = book.chapters[0].document.blocks[0].content else {
            Issue.record("expected a list")
            return
        }
        #expect(list.ordered && list.start == 3 && list.style == .lowerAlpha)
    }

    @Test func aListStartOutOfRangeIsIgnored() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<ol start=\"9223372036854775807\"><li>first</li><li>second</li></ol>")
        #expect(try text(try importChecked(epub).book.chapters[0]) == "1. first\n2. second")
    }

    @Test func aDocumentWhoseListStartsAtTheLargestNumberIsProjected() throws {
        let items = ["first", "second"].map {
            ListItem(blocks: [Block(content: .paragraph(inlines: [.text(TextRun($0))]))])
        }
        let document = ChapterDocument(blocks: [
            Block(content: .list(List(ordered: true, start: .max, style: .decimal, items: items)))
        ])
        #expect(try document.projection().text.hasPrefix("9223372036854775807. first\n"))
    }

    @Test func aBookWithoutATitleTakesTheNameOfTheUsersFile() throws {
        var epub = EPUBBuilder()
        epub.title = nil
        epub.chapter("a.xhtml", "<p>Text.</p>")
        let url = try epub.build(named: "source-\(UUID().uuidString)")
        #expect(
            try EPUBImporter.importBook(at: url, fileName: "My Novel 1.5.epub").book.metadata.title == "My Novel 1.5")
        #expect(
            try EPUBImporter.importBook(at: url).book.metadata.title == url.deletingPathExtension().lastPathComponent)
    }

    @Test func marksEmphasisAndStrongAndSplitsRunsWhereTheyChange() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>a <em>b <strong>c</strong></em> <b>d</b> e</p>")
        let book = try importChecked(epub).book
        guard case .paragraph(let inlines) = book.chapters[0].document.blocks[0].content else {
            Issue.record("expected a paragraph")
            return
        }
        #expect(
            inlines == [
                t("a "), t("b ", .emphasis), t("c", .emphasis, .strong), t(" "), t("d", .strong), t(" e"),
            ])
    }

    @Test func quotationsAndSceneBreaksBecomeBlocks() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>One.</p><hr/><blockquote><p>Quoted.</p></blockquote><h3>Head</h3>")
        let book = try importChecked(epub).book
        #expect(
            book.chapters[0].document.blocks == [
                para("One."), Block(content: .sceneBreak), quotation(para("Quoted.")), heading(3, "Head"),
            ])
    }

    @Test func tracksLanguagesWhereTheySwitch() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml", "<p>Plain <span lang=\"fr\">bonjour</span>.</p><div lang=\"de\"><p>Hallo</p></div>", lang: "en")
        let book = try importChecked(epub).book
        let document = book.chapters[0].document
        #expect(document.language == "en")
        #expect(document.blocks[0].language == nil)
        guard case .paragraph(let inlines) = document.blocks[0].content else { return }
        #expect(inlines[1] == t("bonjour", language: "fr"))
        #expect(document.blocks[1].language == "de")
    }

    @Test func flattensUnsupportedStructuresToReadableTextAndReportsThem() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            """
            <table><tr><th>Head</th><td>Cell<sup>2</sup></td></tr></table>
            <pre>line one
              line two</pre><p>H<sub>2</sub>O <code>x</code></p>
            """)
        let result = try importChecked(epub)
        #expect(try text(result.book.chapters[0]) == "Head\nCell2\nline one\n  line two\nH2O x")
        let kinds = Set(result.report.losses.map(\.detail))
        #expect(kinds.isSuperset(of: ["table", "sup", "sub", "code", "pre"]))
    }
}
