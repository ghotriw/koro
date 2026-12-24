import Foundation
import Testing

@testable import Koro

@Test func aTitleOfAnyLengthNamesAFile() throws {
    #expect(ChapterExport.fileName(for: "Chapter 1: Начало") == "Chapter_1__Начало")
    #expect(ChapterExport.fileName(for: "") == "Chapter")
    for title in [
        String(repeating: "word ", count: 60), String(repeating: "глава ", count: 60),
        String(repeating: "章", count: 300),
    ] {
        let file = URL.temporaryDirectory.appending(path: ChapterExport.fileName(for: title) + "_tokens.json")
        try Data().write(to: file)
        try FileManager.default.removeItem(at: file)
    }
}
