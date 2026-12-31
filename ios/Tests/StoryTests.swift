import Foundation
import PhotoClient
@testable import PhotosApp
import Testing

@Suite struct StoryTests {
    private func chapter(_ yearsAgo: Int, _ ids: [String]) -> StoryChapter {
        StoryChapter(yearsAgo: yearsAgo, source: .all, items: ids.map { id in
            .backup(BackupPhoto(TimelineItem(id: id, kind: .photo, takenAt: 0, tzOffsetMin: nil, width: 4, height: 3, durationMs: nil, isOwn: true, isFavorite: false, liveVideoId: nil, stackId: nil, stackCount: 0, tiny: nil)))
        })
    }

    private var chapters: [StoryChapter] { [chapter(1, ["a", "b"]), chapter(3, ["c"]), chapter(10, ["d", "e"])] }
    private func shown(_ place: StoryPlace?) -> String? { place?.item.backup?.fileID }

    @Test func goesThroughAllYearsAndEnds() throws {
        var place = try #require(StoryPlace(chapters, yearsAgo: nil))
        var seen = [shown(place)]
        while place.forward() { seen.append(shown(place)) }
        #expect(seen == ["a", "b", "c", "d", "e"])
        #expect(place.following == nil)
        #expect(shown(place) == "e")
    }

    @Test func goesBackToTheLastPhotoOfTheYearBefore() throws {
        var place = try #require(StoryPlace(chapters, yearsAgo: 3))
        #expect(shown(place) == "c")
        place.back()
        #expect(shown(place) == "b")
        place.back()
        place.back()
        #expect(shown(place) == "a")
    }

    @Test func swipesBetweenYears() throws {
        var place = try #require(StoryPlace(chapters, yearsAgo: 1))
        let moved = (place.nextChapter(), place.nextChapter())
        #expect(moved == (true, true))
        #expect(shown(place) == "d")
        let isOver = !place.nextChapter()
        #expect(isOver)
        place.previousChapter()
        #expect(shown(place) == "c")
    }

    @Test func staysAtThePhotoWhenOthersGo() throws {
        var place = try #require(StoryPlace(chapters, yearsAgo: 10))
        _ = place.forward()
        #expect(shown(place.moved(to: [chapter(10, ["e"])])) == "e")
        #expect(shown(place.moved(to: [chapter(1, ["a"]), chapter(10, ["d"])])) == "d")
        #expect(shown(place.moved(to: [chapter(1, ["a"])])) == "a")
        #expect(place.moved(to: []) == nil)
    }

    @Test func nothingToShow() {
        #expect(StoryPlace([], yearsAgo: nil) == nil)
        #expect(StoryPlace([chapter(1, [])], yearsAgo: 1) == nil)
    }
}
