import Foundation
@testable import PhotosApp
import Testing

@Suite struct NoticeTests {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)

    private func album(_ title: String, _ authors: [String?]) -> NoticeAlbum {
        NoticeAlbum(id: title, title: title, items: authors.enumerated().map { NoticeItem(id: "\($0.offset)", author: $0.element) })
    }

    @Test func manyBecomeOne() throws {
        var memory = NoticeMemory()
        memory.markSeen(.photos, ["a"])
        #expect(memory.news(.photos, ["a"]) == nil)
        #expect(memory.news(.photos, ["a", "b"]) == ["b"])
        #expect(memory.news(.photos, ["a", "b"]) == nil)
        #expect(memory.news(.photos, ["a", "b", "c"]) == ["b", "c"])
        memory.markSeen(.photos, ["a", "b", "c"])
        #expect(memory.news(.photos, ["a", "b", "c"]) == nil)
        #expect(try JSONDecoder().decode(NoticeMemory.self, from: JSONEncoder().encode(memory)) == memory)
    }

    @Test func namesOnlyWhenWanted() throws {
        let albums = [album("Hochzeit", ["Anna", "Anna", "Ben"])]
        let secret = try #require(NoticeText.photos(albums, withNames: false)), open = try #require(NoticeText.photos(albums, withNames: true))
        for word in ["Hochzeit", "Anna", "Ben"] {
            #expect(!(secret.title + secret.body).contains(word))
            #expect((open.title + open.body).contains(word))
        }
        #expect(secret.target == .album("Hochzeit"))
        let comments = try #require(NoticeText.comments(albums, withNames: false))
        #expect(!(comments.title + comments.body).contains("Hochzeit"))
    }

    @Test func severalAlbumsLeadToAll() throws {
        let message = try #require(NoticeText.photos([album("A", ["Anna"]), album("B", ["Ben"]), album("C", [])], withNames: false))
        #expect(message.target == .albums && message.body.contains("2"))
        #expect(NoticeText.photos([album("C", [])], withNames: true) == nil)
        #expect(NoticeText.guests(0) == nil)
    }

    @Test func unknownPeopleAreNotGuessed() throws {
        let message = try #require(NoticeText.photos([album("A", ["Anna", nil])], withNames: true))
        #expect(!message.body.contains("Anna"))
    }

    @Test func targetsSurviveAsText() {
        for target in [NoticeTarget.album("x:y"), .albums, .inbox, .trusted, .backup] { #expect(NoticeTarget(target.text) == target) }
        for text in ["", "album:", "https://example.org", "menu"] { #expect(NoticeTarget(text) == nil) }
    }

    @Test func alarmMovesOnlyWhenTheBackupGetsFurther() {
        let day = 86400.0
        var memory = NoticeMemory()
        #expect(memory.nextAlarm(isFine: true, left: 0, now: now) == now.addingTimeInterval(3 * day))
        #expect(memory.nextAlarm(isFine: false, left: 10, now: now.addingTimeInterval(day)) == nil)
        #expect(memory.nextAlarm(isFine: false, left: 6, now: now.addingTimeInterval(2 * day)) == now.addingTimeInterval(5 * day))
        // It was shown and nothing has changed, so it is not said again.
        #expect(memory.nextAlarm(isFine: false, left: 6, now: now.addingTimeInterval(6 * day)) == nil)
        #expect(memory.nextAlarm(isFine: true, left: 0, now: now.addingTimeInterval(7 * day)) == now.addingTimeInterval(10 * day))
    }
}
