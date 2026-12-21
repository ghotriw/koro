import Foundation
import Testing

@testable import BookImport

@Suite struct EPUBNotesAndLinksTests {
    private func noteBook() -> EPUBBuilder {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            """
            <p>Claim<a id="r1" epub:type="noteref" href="#fn1">1</a> and more.</p>
            <aside epub:type="footnote" id="fn1"><p>The note text.</p><p><a href="#r1">back</a></p></aside>
            <aside id="box"><p>A sidebar, not a note.</p></aside>
            """)
        return epub
    }

    @Test func detachesAMarkedNoteThatTheChapterReferences() throws {
        let result = try importChecked(noteBook())
        let document = result.book.chapters[0].document
        #expect(try text(result.book.chapters[0]) == "Claim1 and more.\nA sidebar, not a note.")
        #expect(document.notes.keys.sorted() == ["n1"])
        #expect(try document.projection(of: .note("n1")).text == "The note text.\nback")
        guard case .paragraph(let inlines) = document.blocks[0].content else { return }
        #expect(inlines.contains(.noteRef(NoteRef(label: "1", target: .local("n1")))))
        // The note's fragment leads to the note; the back link leads into the main flow.
        let note = result.book.sourceReferences.first { $0.fragment == "fn1" }
        #expect(note?.note == "n1" && note?.anchor == nil)
        let reference = try #require(result.book.sourceReferences.first { $0.fragment == "r1" }?.anchor)
        guard case .paragraph(let noteInlines) = document.notes["n1"]?[1].content, case .link(let back) = noteInlines[0]
        else {
            Issue.record("expected the back link")
            return
        }
        #expect(back.target == .anchor(reference))
    }

    @Test func linksAndNotesOfASplitFileLeadToTheChapterThatHoldsThem() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            """
            <h1 id="one">One</h1><p>See <a href="#in2">two</a>, <a href="#in1">here</a><a href="#f1">1</a>.</p>
            <p id="in1">Place.</p>
            <h1 id="two">Two</h1><p id="in2">Back to <a href="a.xhtml#in1">one</a><a href="#f1">1</a><a href="#f2">2</a>.</p>
            <aside epub:type="footnote" id="f1"><p>Shared.</p></aside>
            <aside epub:type="footnote" id="f2"><p>Second. <a href="#one">up</a></p></aside>
            """)
        epub.chapter("b.xhtml", "<p><a href=\"a.xhtml#in2\">far</a> <a href=\"a.xhtml\">top</a></p>")
        epub.navXHTML = EPUBBuilder.nav([("One", "a.xhtml#one", []), ("Two", "a.xhtml#two", []), ("B", "b.xhtml", [])])
        let book = try importChecked(epub).book
        try #require(book.chapters.count == 3)
        let (one, two) = (book.chapters[0], book.chapters[1])
        func anchor(_ fragment: String) throws -> String {
            try #require(book.sourceReferences.first { $0.fragment == fragment }?.anchor)
        }
        func links(_ chapter: Chapter) -> [String] {
            var result: [String] = []
            chapter.document.forEachTarget { target in
                switch target {
                case .anchor(let id): result.append(id)
                case .entry(let chapter, let id): result.append("\(chapter)#\(id ?? "")")
                case .local(let id): result.append(id)
                default: break
                }
            }
            return result
        }
        let (in1, in2, top) = (try anchor("in1"), try anchor("in2"), try anchor("one"))
        #expect(links(one) == ["\(two.id)#\(in2)", in1, "n1"])
        #expect(links(two) == ["\(one.id)#\(in1)", "n1", "n2", "\(one.id)#\(top)"])
        #expect(links(book.chapters[2]) == ["\(two.id)#\(in2)", "\(one.id)#"])
        #expect(one.document.notes.keys.sorted() == ["n1"])
        #expect(two.document.notes.keys.sorted() == ["n1", "n2"])
        #expect(book.sourceReferences.first { $0.fragment == "f2" }?.chapter == two.id)
    }

    @Test func unreachableNotesOfASplitFileKeepTheNotesTheyReference() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            """
            <h1 id="one">One</h1><p>Text.</p>
            <h1 id="two">Two</h1><p>See<a href="#c">3</a>.</p>
            <aside epub:type="footnote" id="a"><p>A<a href="#b">2</a><a href="#c">3</a></p></aside>
            <aside epub:type="footnote" id="b"><p>B<a href="#a">1</a></p></aside>
            <aside epub:type="footnote" id="c"><p>C</p></aside>
            """)
        epub.navXHTML = EPUBBuilder.nav([("One", "a.xhtml#one", []), ("Two", "a.xhtml#two", [])])
        let book = try importChecked(epub).book
        #expect(book.chapters.map { $0.document.notes.keys.sorted() } == [["n1", "n2", "n3"], ["n3"]])
    }

    @Test func anUnmarkedAsideStaysInTheMainFlowEvenWhenLinked() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            "<p>See<a href=\"#box\">1</a>.</p><aside id=\"box\"><p>Sidebar.</p></aside>")
        let result = try importChecked(epub)
        #expect(result.book.chapters[0].document.notes.isEmpty)
        #expect(try text(result.book.chapters[0]) == "See1.\nSidebar.")
    }

    @Test func aMarkedNoteWithoutAReferenceStaysInTheMainFlow() throws {
        var epub = EPUBBuilder()
        epub.chapter("a.xhtml", "<p>Text.</p><aside epub:type=\"footnote\" id=\"fn1\"><p>Orphan.</p></aside>")
        let result = try importChecked(epub)
        #expect(result.book.chapters[0].document.notes.isEmpty)
        #expect(try text(result.book.chapters[0]) == "Text.\nOrphan.")
    }

    @Test func detachesNotesWrittenAsListItemsAndByARIARole() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            """
            <p>A<a href="#e1">1</a> B<a href="#e2">2</a> C<a href="#e3">[3]</a> A again<a href="#e1">1</a></p>
            <ol><li id="e1" epub:type="endnote">One.</li><li id="e2" epub:type="rearnote">Two.</li></ol>
            <div role="doc-footnote" id="e3"><p>Three.</p></div>
            """)
        let result = try importChecked(epub)
        let document = result.book.chapters[0].document
        #expect(document.notes.count == 3)
        #expect(try text(result.book.chapters[0]) == "A1 B2 C[3] A again1")
        // A note is stored once however many references use it.
        var references: [NoteTarget] = []
        document.forEachTarget { if case .local(let id) = $0 { references.append(.local(id)) } }
        #expect(references == [.local("n1"), .local("n2"), .local("n3"), .local("n1")])
    }

    @Test func keepsNotesOfAnotherFileInThatFilesChapter() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            """
            <p>Marked<a epub:type="noteref" href="notes.xhtml#n7">7</a> and unmarked<a href="notes.xhtml#n8">8</a>.</p>
            """)
        epub.chapter(
            "notes.xhtml",
            """
            <h1>Notes</h1>
            <aside epub:type="footnote" id="n7"><p>Seven.</p></aside>
            <aside epub:type="footnote" id="n8"><p>Eight <a href="a.xhtml">back</a>.</p></aside>
            """)
        let result = try importChecked(epub)
        let book = result.book
        // The notes chapter is an ordinary chapter with its notes in the main flow.
        #expect(try text(book.chapters[1]) == "Notes\nSeven.\nEight back.")
        #expect(book.chapters[1].document.notes.isEmpty)
        let seven = try #require(book.sourceReferences.first { $0.fragment == "n7" }?.anchor)
        let eight = try #require(book.sourceReferences.first { $0.fragment == "n8" }?.anchor)
        guard case .paragraph(let inlines) = book.chapters[0].document.blocks[0].content else { return }
        #expect(inlines.contains(.noteRef(NoteRef(label: "7", target: .qualified(entry: "c2", anchor: seven)))))
        #expect(
            inlines.contains(.link(Link(target: .entry("c2", anchor: eight), runs: [TextRun("8")]))))
    }

    @Test func resolvesLinksInsideAndBetweenChapters() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            """
            <p id="top">Start. <a href="#top">self</a> <a href="b.xhtml#deep">deep</a> <a href="b.xhtml">file</a>
            <a href="https://example.com/x?y=1#z">web</a> <a href="mailto:a@b.c">mail</a></p>
            """)
        epub.chapter("b.xhtml", "<p>Intro.</p><p id=\"deep\">Deep.</p>")
        let result = try importChecked(epub)
        let book = result.book
        let top = try #require(book.sourceReferences.first { $0.fragment == "top" }?.anchor)
        let deep = try #require(book.sourceReferences.first { $0.fragment == "deep" }?.anchor)
        guard case .paragraph(let inlines) = book.chapters[0].document.blocks[0].content else { return }
        let targets = inlines.compactMap { inline -> LinkTarget? in
            if case .link(let link) = inline { link.target } else { nil }
        }
        #expect(
            targets == [
                .anchor(top), .entry("c2", anchor: deep), .entry("c2", anchor: nil),
                .external(url: "https://example.com/x?y=1#z"), .external(url: "mailto:a@b.c"),
            ])
    }

    @Test func aLinkToMissingPlacesKeepsItsTextAndIsReported() throws {
        var epub = EPUBBuilder()
        epub.chapter(
            "a.xhtml",
            """
            <p><a href="nowhere.xhtml">gone</a> <a href="b.xhtml#none">half</a> <a href="javascript:x()">script</a>
            <a href="../../outside.xhtml">out</a></p>
            """)
        epub.chapter("b.xhtml", "<p>B.</p>")
        let result = try importChecked(epub)
        #expect(try text(result.book.chapters[0]) == "gone half script out")
        let kinds = Set(result.report.issues.map(\.kind))
        #expect(kinds.isSuperset(of: [.brokenLink, .missingAnchor, .unsafeReference]))
        guard case .paragraph(let inlines) = result.book.chapters[0].document.blocks[0].content else { return }
        #expect(inlines.contains(.link(Link(target: .entry("c2", anchor: nil), runs: [TextRun("half")]))))
    }
}
