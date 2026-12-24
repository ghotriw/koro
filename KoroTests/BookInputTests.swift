import Foundation
import Testing

@testable import Koro
@testable import KoroLibrary

struct BookInputTests {
    @Test(arguments: [BookInput.audio, .text])
    func selectionFindsTheOtherFileAndPreservesOriginals(input: BookInput) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("Глава.1.mp3")
        let text = folder.appendingPathComponent("Глава.1.md")
        try Data([1, 2, 3]).write(to: audio)
        try Data("# Title".utf8).write(to: text)
        let selected = input == .audio ? audio : text
        let files = try input.load([selected], pairing: .eitherFile)
        #expect(files.count == 2)
        for file in files {
            switch file {
            case .audio(let directory, let copy):
                defer { try? FileManager.default.removeItem(at: directory) }
                #expect(copy != audio)
                #expect(try Data(contentsOf: copy) == Data(contentsOf: audio))
            case .text(let name, let contents):
                #expect(name == text.lastPathComponent)
                #expect(contents == "# Title")
            }
        }
    }

    @Test func pairingRespectsSelectionAndDoesNotGuessDifferentNames() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("Chapter.m4a")
        let text = folder.appendingPathComponent("Chapter.txt")
        let other = folder.appendingPathComponent("Other.txt")
        for url in [audio, text, other] { try Data("test".utf8).write(to: url) }
        #expect(try BookInput.text.load([text], pairing: .disabled).count == 1)
        #expect(try BookInput.text.load([other], pairing: .missingFile).count == 1)
        #expect(throws: (any Error).self) { try BookInput.audio.load([audio, other], pairing: .eitherFile) }
        #expect(throws: (any Error).self) { try BookInput.audio.load([audio, text], pairing: .missingFile) }
        let files = try BookInput.audio.load([audio, text], pairing: .eitherFile)
        #expect(files.count == 2)
        for case .audio(let directory, _) in files { try FileManager.default.removeItem(at: directory) }
    }

    @Test func audioPrefersReadablePlainTextThenMarkdown() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("Chapter.wav")
        let text = folder.appendingPathComponent("Chapter.txt")
        let markdown = folder.appendingPathComponent("Chapter.md")
        for url in [audio, text, markdown] { try Data("test".utf8).write(to: url) }

        for expected in [text, markdown] {
            let files = try BookInput.audio.load([audio], pairing: .missingFile)
            defer {
                for case .audio(let directory, _) in files { try? FileManager.default.removeItem(at: directory) }
            }
            guard files.count == 2, case .text(let name, _) = files.last else {
                Issue.record("Missing text companion")
                return
            }
            #expect(name == expected.lastPathComponent)
            try Data([0]).write(to: text)
        }
    }
}
