import Foundation
import Testing

@testable import BookImport

@Suite struct ProjectionInitializerTests {
    private func range(_ location: Int, _ length: Int) -> UTF16Range { UTF16Range(location: location, length: length) }

    private func block(_ path: NodePath, _ kind: BlockKind, _ location: Int, _ length: Int) -> BlockRange {
        BlockRange(path: path, kind: kind, range: range(location, length))
    }

    @Test func computesTheHashItself() throws {
        let projection = try TextProjection(text: "Dawn\n🌅")
        let document = ChapterDocument(blocks: [
            para("Dawn"),
            para("🌅"),
        ])
        #expect(projection.textHash == (try document.projection()).textHash)
        #expect(projection.scope == .main)
    }

    @Test func acceptsNestedBlocks() throws {
        // "ab\ncd": a quotation holds a list that holds two paragraphs.
        let projection = try TextProjection(
            text: "ab\ncd",
            blocks: [
                block([0], .quotation, 0, 5), block([0, 0], .list, 0, 5),
                block([0, 0, 0], .listItem, 0, 2), block([0, 0, 0, 0], .paragraph, 0, 2),
                block([0, 0, 1], .listItem, 3, 2), block([0, 0, 1, 0], .paragraph, 3, 2),
            ])
        #expect(projection.blocks.count == 6)
    }

    @Test func acceptsEmptyObjectsAndAdjacentBlocks() throws {
        _ = try TextProjection(
            text: "ab\ncd",
            blocks: [
                block([0], .paragraph, 0, 2), block([1], .image, 2, 0), block([2], .paragraph, 3, 2),
                block([3], .sceneBreak, 5, 0),
            ])
    }

    @Test func rejectsRangesOutsideTheText() {
        #expect(throws: TextProjection.ProjectionError.rangeOutOfBounds) {
            try TextProjection(text: "abc", blocks: [block([0], .paragraph, 0, 4)])
        }
        #expect(throws: TextProjection.ProjectionError.rangeOutOfBounds) {
            try TextProjection(text: "abc", inlines: [InlineRange(path: [0, 0], kind: .text, range: range(-1, 2))])
        }
        #expect(throws: TextProjection.ProjectionError.rangeOutOfBounds) {
            try TextProjection(text: "abc", inlines: [InlineRange(path: [0, 0], kind: .text, range: range(1, -1))])
        }
        #expect(throws: TextProjection.ProjectionError.rangeOutOfBounds) {
            try TextProjection(text: "abc", anchors: ["a": 4])
        }
        #expect(throws: TextProjection.ProjectionError.rangeOutOfBounds) {
            try TextProjection(text: "abc", inlines: [InlineRange(path: [0], kind: .text, range: range(1, Int.max))])
        }
    }

    @Test func rejectsRangesInsideASurrogatePair() {
        // The emoji takes UTF-16 units 1 and 2.
        #expect(throws: TextProjection.ProjectionError.rangeSplitsScalar) {
            try TextProjection(text: "a🌅b", blocks: [block([0], .paragraph, 0, 2)])
        }
        #expect(throws: TextProjection.ProjectionError.rangeSplitsScalar) {
            try TextProjection(text: "a🌅b", inlines: [InlineRange(path: [0, 0], kind: .text, range: range(2, 2))])
        }
        #expect(throws: TextProjection.ProjectionError.rangeSplitsScalar) {
            try TextProjection(text: "a🌅b", anchors: ["a": 2])
        }
        // Between scalars of one grapheme is allowed: only scalars are protected.
        #expect(throws: Never.self) {
            try TextProjection(
                text: "e\u{301}x", inlines: [InlineRange(path: [0, 0], kind: .text, range: range(1, 2))])
        }
    }

    @Test func rejectsPartlyOverlappingBlocks() {
        #expect(throws: TextProjection.ProjectionError.blocksOverlap) {
            try TextProjection(
                text: "abcdef", blocks: [block([0], .paragraph, 0, 4), block([1], .paragraph, 2, 4)])
        }
    }

    @Test func rejectsOverlappingSiblingTextBlocks() {
        #expect(throws: TextProjection.ProjectionError.blocksOverlap) {
            try TextProjection(
                text: "abcdef", blocks: [block([0], .paragraph, 0, 6), block([1], .paragraph, 1, 2)])
        }
        #expect(throws: TextProjection.ProjectionError.blocksOverlap) {
            try TextProjection(
                text: "abcdef", blocks: [block([0], .paragraph, 0, 3), block([1], .heading, 0, 3)])
        }
    }

    @Test func rejectsADescendantOutsideItsContainer() {
        #expect(throws: TextProjection.ProjectionError.blockOutsideContainer) {
            try TextProjection(
                text: "abcdef", blocks: [block([0], .quotation, 0, 3), block([0, 0], .paragraph, 2, 3)])
        }
        // An empty container with a descendant that has text.
        #expect(throws: TextProjection.ProjectionError.blockOutsideContainer) {
            try TextProjection(text: "abc", blocks: [block([0], .quotation, 0, 0), block([0, 0], .paragraph, 0, 3)])
        }
    }

    @Test func aDocumentProjectionPassesItsOwnValidation() throws {
        let built = try Fixtures.dawn.projection()
        let rebuilt = try TextProjection(
            scope: built.scope, text: built.text, blocks: built.blocks, inlines: built.inlines, anchors: built.anchors)
        #expect(rebuilt == built)
    }
}
