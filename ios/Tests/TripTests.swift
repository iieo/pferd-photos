import Foundation
import Photos
@testable import PhotosApp
import Testing

@Suite struct TripTests {
    private var calendar: Calendar { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .gmt; return calendar }
    private let now = Date(timeIntervalSince1970: 1_780_000_000)
    private let munich = (48.137, 11.575), lisbon = (38.722, -9.139), augsburg = (48.366, 10.894)

    private func photos(_ place: (Double, Double), daysAgo: some Sequence<Int>, each: Int = 1) -> [PlacedPhoto] {
        daysAgo.flatMap { day in (0..<each).map { PlacedPhoto(id: "\(place.0) \(day) \($0)", date: now.addingTimeInterval(-Double(day) * 86400 - Double($0) * 60), latitude: place.0, longitude: place.1) } }
    }

    /// Once a week for most of a year.
    private var home: [PlacedPhoto] { photos(munich, daysAgo: stride(from: 21, to: 330, by: 7)) }

    @Test func findsTheLatestTrip() throws {
        let trip = photos(lisbon, daysAgo: 10...15, each: 4)
        let found = try #require(TripFinder.latest((home + trip + photos(munich, daysAgo: [2])).shuffled(), now: now, calendar: calendar))
        #expect(Set(found.map(\.id)) == Set(trip.map(\.id)))
        #expect(found.first?.date == trip.map(\.date).min())
        #expect(TripFinder.name(of: found, isGerman: true) == "Lissabon")
        #expect(TripFinder.name(of: found, isGerman: false) == "Lisbon")
    }

    @Test func waitsUntilItIsOver() {
        let trip = photos(lisbon, daysAgo: 1...6, each: 4)
        #expect(TripFinder.latest(home + trip, now: now, calendar: calendar) == nil)
        #expect(TripFinder.latest(home + trip + photos(munich, daysAgo: [0]), now: now, calendar: calendar) != nil)
        #expect(TripFinder.latest(home + photos(lisbon, daysAgo: 4...8, each: 4), now: now, calendar: calendar) != nil)
    }

    @Test func leavesOutWhatIsNoTrip() {
        for other in [
            photos(augsburg, daysAgo: 10...15, each: 4),
            photos(lisbon, daysAgo: [10], each: 40),
            photos(lisbon, daysAgo: 10...12, each: 2),
            photos(lisbon, daysAgo: 60...70, each: 4),
        ] { #expect(TripFinder.latest(home + other + photos(munich, daysAgo: [2]), now: now, calendar: calendar) == nil) }
    }

    @Test func placesOfEverydayLifeAreNoTrip() {
        let parents = photos((52.52, 13.405), daysAgo: stride(from: 12, to: 300, by: 30).flatMap { [$0, $0 + 1, $0 + 2] }, each: 4)
        #expect(TripFinder.latest(home + parents + photos(munich, daysAgo: [2]), now: now, calendar: calendar) == nil)
    }

    @Test func withoutAHomeNothingIsSuggested() {
        #expect(TripFinder.latest(photos(lisbon, daysAgo: 10...15, each: 4), now: now, calendar: calendar) == nil)
    }

    @Test func tripThroughManyTownsHasTheCountry() {
        let towns = [(38.722, -9.139), (41.15, -8.61), (37.02, -7.93), (40.21, -8.43), (38.57, -7.9)]
        let photos = towns.enumerated().flatMap { photos($0.element, daysAgo: [10 + $0.offset], each: 3) }
        #expect(TripFinder.name(of: photos, isGerman: true) == "Portugal")
    }

    @Test func acrossTheDateLine() {
        let one = PlacedPhoto(id: "a", date: now, latitude: 0, longitude: 179.9), other = PlacedPhoto(id: "b", date: now, latitude: 0, longitude: -179.9)
        #expect(TripFinder.distance(one, other) < 30)
    }

    @Test func answeredTripsStayAnswered() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let trip = Trip(ids: [], start: now.addingTimeInterval(-5 * 86400), end: now, place: nil)
        #expect(!TripAnswers.isAnswered(trip.start, trip.end, defaults))
        TripAnswers.answer(trip, defaults)
        // A photo that arrives later can move its beginning.
        #expect(TripAnswers.isAnswered(trip.start.addingTimeInterval(-86400), trip.end, defaults))
        #expect(!TripAnswers.isAnswered(now.addingTimeInterval(10 * 86400), now.addingTimeInterval(12 * 86400), defaults))
    }
}

/// Nothing may push the photos down once they are visible.
@MainActor @Suite struct TopLineTests {
    private let trip = Trip(ids: ["a"], start: Date(timeIntervalSince1970: 1_780_000_000), end: Date(timeIntervalSince1970: 1_780_100_000))
    private let memory = TodayMemory(source: .all, cover: .device(PHAsset()), count: 3, years: [1])

    private func shown(_ line: TopLine) -> String {
        switch line.shown {
        case .trip: "trip"
        case .memory(let memory, _): "memory \(memory.count)"
        case nil: "nothing"
        }
    }

    @Test func waitsForBothAndPrefersTheTrip() {
        var line = TopLine()
        line.found(memory, day: "1")
        #expect(!line.isReady && shown(line) == "nothing")
        line.found(trip)
        #expect(line.isReady && shown(line) == "trip")
    }

    @Test func whatComesTooLateWaitsUntilNobodyLooks() {
        var line = TopLine()
        line.stopWaiting()
        #expect(line.isReady && shown(line) == "nothing")
        line.found(trip)
        line.found(memory, day: "1")
        #expect(shown(line) == "nothing")
        line.leave()
        #expect(shown(line) == "trip")
    }

    @Test func closingShowsNothingElseInItsPlace() {
        var line = TopLine()
        line.found(trip)
        line.found(memory, day: "1")
        line.close()
        #expect(shown(line) == "nothing")
        line.leave()
        #expect(shown(line) == "memory 3")
    }

    @Test func whatIsShownIsKeptUpToDate() {
        var line = TopLine()
        line.found(nil)
        line.found(memory, day: "1")
        #expect(shown(line) == "memory 3")
        line.found(TodayMemory(source: .all, cover: memory.cover, count: 5, years: [1]), day: "1")
        #expect(shown(line) == "memory 5")
        line.found(nil, day: "2")
        #expect(shown(line) == "memory 5", "Yesterday's line stays until the next opening")
        line.found(nil, day: "2")
        line.leave()
        #expect(shown(line) == "nothing")
    }
}
