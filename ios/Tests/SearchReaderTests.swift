import Foundation
import Testing
@testable import PhotosApp

struct SearchReaderTests {
    /// The language of the device must not matter.
    @Test(arguments: ["de_DE", "en_US", "ja_JP"]) func understandsGermanAndEnglish(locale: String) {
        for sample in SearchSamples.all { #expect(SearchSamples.describe(sample.text, locale) == sample.meaning, "\(sample.text)") }
    }

    @Test func partsCanBeTakenAway() {
        func rests(_ text: String) -> [String]? { SearchSamples.reader().read(text)?.parts.map(\.rest) }
        #expect(rests("Anna am Strand im Sommer 2025") == ["Strand im Sommer 2025", "Anna am Strand"])
        #expect(rests("Anna and Ben 2024") == ["Ben 2024", "Anna 2024", "Anna and Ben"])
        #expect(rests("Sonnenuntergang in München") == ["Sonnenuntergang"])
        #expect(rests("Hund") == [])
    }

    @Test func withoutKnownPeopleANameIsAWord() {
        var reader = SearchSamples.reader()
        reader.people = []
        #expect(reader.read("Anna am Strand")?.query.meaning == "Anna am Strand")
    }

    @Test func forgivesOneLetter() {
        for (typed, meant) in [("sonnenuntergnag", "sonnenuntergang"), ("straud", "strand"), ("mountians", "mountain"), ("fahrad", "fahrrad"), ("bicylce", "bicycle")] {
            #expect(SearchWords.patterns(typed).contains(" \(meant) "), "\(typed)")
        }
        #expect(!SearchWords.isAlmost("hund", "mund") && !SearchWords.isAlmost("strand", "strand") && !SearchWords.isAlmost("strand", "stand1"))
        #expect(!SearchWords.patterns("kuche").contains(" kuchen "))
    }

    @Test func namesOfPlacesInBothLanguages() throws {
        let place = try #require(Places.shared.words(latitude: 48.137, longitude: 11.575))
        for isGerman in [true, false] {
            let names = Places.shared.names(in: [place: 3], isGerman: isGerman)
            for word in ["munchen", "munich", "bayern", "bavaria", "deutschland", "germany"] { #expect(names.contains { $0.names.contains(word) && $0.ids == [place] }, "\(word)") }
        }
        #expect(Places.shared.towns(in: [place: 3], isGerman: false) == ["Munich"])
    }
}
