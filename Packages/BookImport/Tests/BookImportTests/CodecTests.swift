import Foundation
import Testing

@testable import BookImport

@Suite struct CodecTests {
    @Test(arguments: Fixtures.all)
    func roundTripKeepsTextRangesAndAnchors(fixture: NamedDocument) throws {
        let data = try DocumentCodec.encode(fixture.document)
        let decoded = try DocumentCodec.decode(data)
        #expect(decoded == fixture.document)
        // Swift treats canonically equivalent strings as equal; the bytes must be identical as well.
        #expect(try DocumentCodec.encode(decoded) == data)

        #expect(decoded.scopes == fixture.document.scopes)
        for scope in fixture.document.scopes {
            let before = try fixture.document.projection(of: scope)
            let after = try decoded.projection(of: scope)
            #expect(Array(after.text.utf16) == Array(before.text.utf16))
            #expect(after.textHash == before.textHash)
            #expect(after.blocks == before.blocks)
            #expect(after.inlines == before.inlines)
            #expect(after.anchors == before.anchors)
        }
    }

    @Test func specificationJSONDecodesToTheExample() throws {
        let decoded = try DocumentCodec.decode(Data(Fixtures.dawnJSON.utf8))
        #expect(decoded == Fixtures.dawn)
        #expect(try decoded.projection().text == "Dawn\n🌅 Bonjour!¹")
    }

    @Test func canonicalBytesAreSortedAndCompact() throws {
        let expected = """
            {"blocks":[{"anchor":"opening","inlines":[{"text":"Dawn"}],"kind":"heading","level":1},\
            {"inlines":[{"text":"🌅 "},{"language":"fr","marks":["emphasis"],"text":"Bonjour"},{"text":"!"},\
            {"kind":"noteRef","label":"¹","target":"n1"}],"kind":"paragraph"}],"language":"en",\
            "notes":{"n1":[{"inlines":[{"text":"A greeting."}],"kind":"paragraph"}]},"version":1}
            """
        #expect(String(decoding: try DocumentCodec.encode(Fixtures.dawn), as: UTF8.self) == expected)
    }

    @Test func equalDocumentsEncodeToEqualBytesWhateverTheInsertionOrder() throws {
        var forward: [String: [Block]] = [:]
        var backward: [String: [Block]] = [:]
        for id in ["a", "b", "c", "d", "e"] { forward[id] = [para(id)] }
        for id in ["e", "d", "c", "b", "a"] { backward[id] = [para(id)] }
        let one = ChapterDocument(blocks: [para(t("x", .strong, .emphasis))], notes: forward)
        let two = ChapterDocument(blocks: [para(t("x", .emphasis, .strong))], notes: backward)
        #expect(try DocumentCodec.encode(one) == DocumentCodec.encode(two))
        let json = String(decoding: try DocumentCodec.encode(one), as: UTF8.self)
        #expect(json.contains("\"marks\":[\"emphasis\",\"strong\"]"))
    }

    @Test func listStoresStartAndKindNotLabels() throws {
        let json = String(decoding: try DocumentCodec.encode(Fixtures.orderedFromThree), as: UTF8.self)
        #expect(json.contains("\"ordered\":true,\"start\":3"))
        #expect(!json.contains("3. "))
        let plain = String(decoding: try DocumentCodec.encode(Fixtures.unorderedList), as: UTF8.self)
        #expect(plain.contains("\"ordered\":false") && !plain.contains("\"start\""))
    }

    @Test func targetsKeepTheirShape() throws {
        let document = ChapterDocument(blocks: [
            para(
                noteRef("¹", .local("n1")),
                noteRef("[2]", .qualified(entry: "notes", anchor: "fn2")),
                .link(Link(target: .anchor("here"), runs: [TextRun("a")])),
                .link(Link(target: .entry("ch2", anchor: nil), runs: [TextRun("b")])),
                .link(Link(target: .entry("ch2", anchor: "x"), runs: [TextRun("c")])),
                .link(Link(target: .external(url: "https://example.com/?a=1&b=2"), runs: [TextRun("d")])))
        ])
        let json = String(decoding: try DocumentCodec.encode(document), as: UTF8.self)
        #expect(json.contains("\"target\":\"n1\""))
        #expect(json.contains("\"target\":{\"anchor\":\"fn2\",\"entry\":\"notes\"}"))
        #expect(try DocumentCodec.decode(Data(json.utf8)) == document)
    }

    @Test func aDocumentOfAnotherVersionIsRefusedBeforeItsFieldsAreRead() {
        let future = Data(#"{"version":2,"blocks":[{"kind":"table"}]}"#.utf8)
        #expect(throws: DocumentError.unsupportedVersion(2)) { try DocumentCodec.decode(future) }
        let past = Data(#"{"version":0,"blocks":[]}"#.utf8)
        #expect(throws: DocumentError.unsupportedVersion(0)) { try DocumentCodec.decode(past) }
    }

    @Test func malformedDocumentsFailInsteadOfGuessing() {
        let cases = [
            #"{"blocks":[]}"#,
            #"{"version":1}"#,
            #"{"version":1,"blocks":[{"kind":"table"}]}"#,
            #"{"version":1,"blocks":[{"kind":"heading","level":7,"inlines":[]}]}"#,
            #"{"version":1,"blocks":[{"kind":"paragraph","inlines":[{"kind":"emoji"}]}]}"#,
            #"{"version":1,"blocks":[{"kind":"paragraph","inlines":[{"text":"a","marks":["blink"]}]}]}"#,
            #"{"version":1,"blocks":[{"kind":"paragraph","inlines":[{"kind":"noteRef","label":"1","target":{"entry":"x"}}]}]}"#,
        ]
        for json in cases {
            #expect(throws: (any Error).self, "\(json)") { try DocumentCodec.decode(Data(json.utf8)) }
        }
    }

    @Test func notesAreOptionalOnInput() throws {
        let decoded = try DocumentCodec.decode(Data(#"{"version":1,"blocks":[]}"#.utf8))
        #expect(decoded == ChapterDocument(blocks: []))
    }

    @Test func issuesNameStructuralProblemsWithoutBlockingProjection() throws {
        let document = ChapterDocument(
            blocks: [
                para(t("a"), noteRef("¹", .local("gone")), anchor: "x"),
                Block(content: .heading(level: 9, inlines: [])),
                list(ordered: true, item(para("i"), anchor: "x")),
            ],
            notes: ["n": [para("n", anchor: "x")]])
        #expect(document.issues() == [.missingNote("gone"), .invalidHeadingLevel(9), .duplicateAnchor("x")])
        #expect(try document.projection().text == "a¹\n\n1. i")
        #expect(Fixtures.all.filter { $0.name != "inlineAnchors" }.allSatisfy { $0.document.issues().isEmpty })
    }
}
