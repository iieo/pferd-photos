import CoreGraphics
import Foundation
import Testing
@testable import PhotosApp

@Suite struct MeaningTests {
    private func meaning(_ parts: [Int: Float]) -> [Float] { (0..<Meaning.width).map { parts[$0] ?? 0 } }

    private func folder() -> URL { URL.temporaryDirectory.appending(path: UUID().uuidString) }

    /// The numbers come from the tokenizer the model was trained with, more sentences were compared while the model was chosen, see README.md.
    @Test(.enabled(if: Meaning.isAvailable)) func splitsTextLikeTheOriginal() throws {
        let tokens = try MeaningTokens(try #require(Meaning.words))
        let file = try #require(Bundle(for: Mark.self).url(forResource: "MeaningSamples", withExtension: "tsv"))
        let samples = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(samples.count > 200)
        for sample in samples {
            let parts = sample.split(separator: "\t")
            let numbers = tokens.numbers(for: String(parts[0]))
            #expect(numbers.count == MeaningTokens.length)
            #expect(numbers.prefix { $0 != 0 }.map(String.init).joined(separator: " ") == parts[1], "\(parts[0])")
        }
    }

    @Test func neverRunsOutOfPieces() {
        let list = (["<pad>", "<eos>", "<bos>", "<unk>"] + (0..<256).map { "<byte \($0)>" } + ["▁h", "h", "u", "n", "d", "un", "hun", "▁hund", "▁"]).joined(separator: "\n")
        let tokens = MeaningTokens(list)
        // "é" is not in the list, so its two bytes stand for it.
        let expected: [Int32] = [266, 264, 268, 199, 173, 1]
        #expect(Array(tokens.numbers(for: "Hund é").prefix(6)) == expected)
        #expect(tokens.numbers(for: "hund\n  HUND") == tokens.numbers(for: "Hund hund"))
        #expect(tokens.numbers(for: String(repeating: "xyz ", count: 5000)).count == MeaningTokens.length)
        #expect(tokens.numbers(for: String(repeating: "x", count: 5000)).last == 1)
        #expect(tokens.numbers(for: "").prefix(2) == [1, 0])
    }

    @Test func findsTheMostSimilarRow() {
        var rows = MeaningRows()
        rows.append(7, meaning([0: 1]))
        rows.append(8, meaning([0: 0.6, 1: 0.8]))
        rows.append(8, meaning([1: 1]))
        rows.append(9, meaning([2: 1]))
        let scores = rows.scores(for: meaning([0: 1]), least: 0.1)
        #expect(Set(scores.keys) == [7, 8])
        #expect(abs((scores[7] ?? 0) - 1) < 0.01 && abs((scores[8] ?? 0) - 0.6) < 0.01)
    }

    @Test func fiftyThousandPhotosAreQuick() {
        var rows = MeaningRows()
        for index in 0..<1000 { rows.append(UInt32(index), (0..<Meaning.width).map { Float(($0 * 31 + index * 17) % 101) - 50 }) }
        var many = MeaningRows()
        for _ in 0..<50 { many.append(rows) }
        #expect(many.count == 50_000)
        let time = ContinuousClock().measure { _ = many.scores(for: meaning([0: 1]), least: 2) }
        #expect(time < .milliseconds(500), "\(time)")
    }

    @Test func rowsAreEncryptedAndBelongToOneModel() throws {
        let folder = folder(), key = Data(repeating: 7, count: 32), url = folder.appending(path: "meanings.bin")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = MeaningFile(url: url, key: key)
        var rows = MeaningRows()
        rows.append(1, meaning([0: 1]))
        rows.append(2, meaning([1: 1]))
        try file.append(rows)
        var more = MeaningRows()
        more.append(3, meaning([0: 1]))
        try file.append(more)
        #expect(file.load([1, 2, 3]).keys == [1, 2, 3])
        #expect(file.load([1, 3]).scores(for: meaning([0: 1]), least: 0.5).keys.sorted() == [1, 3])

        let data = try Data(contentsOf: url)
        #expect(data.range(of: Data(repeating: 0, count: 64)) == nil)
        // The end is missing after a crash.
        try data.dropLast(3).write(to: url)
        #expect(file.load([1, 2, 3]).keys == [1, 2])
        try file.append(more)
        #expect(file.load([1, 2, 3]).keys == [1, 2, 3])
        #expect(MeaningFile(url: url, key: key, model: "other").load([1, 2, 3]).count == 0)
    }

    @Test(.enabled(if: Meaning.isAvailable)) func understandsBothLanguages() async throws {
        func numbers(_ text: String) async throws -> [Float] { try #require(try await TextMeaning.shared.numbers(for: text)) }
        func likeness(_ one: [Float], _ other: [Float]) -> Float { zip(one, other).reduce(0) { $0 + $1.0 * $1.1 } }
        let german = try await numbers("Kind mit rotem Fahrrad"), english = try await numbers("child on a red bike"), other = try await numbers("Rechnung vom Zahnarzt")
        #expect(likeness(german, english) > likeness(german, other) + 0.1)
        #expect(try await numbers("KIND MIT ROTEM FAHRRAD") == german)
        #expect(try await TextMeaning.shared.numbers(for: "2025") == nil)
    }

    private final class Mark {}
}
