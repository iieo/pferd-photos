import AVFoundation
import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import PhotosApp

private let berlin: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
    return calendar
}()

private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12, _ minute: Int = 0) -> Date {
    berlin.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
}

struct TimelineBuilderTests {
    @Test func splitsAtMidnight() {
        let dates: [Date?] = [date(2026, 6, 14, 0, 0), date(2026, 6, 13, 23, 59), date(2026, 6, 13, 1), nil]
        let sections = TimelineBuilder.sections(for: dates, by: .day, calendar: berlin)
        #expect(sections.map(\.range) == [0..<1, 1..<3, 3..<4])
        #expect(sections.last?.start == nil)
    }

    @Test func groupsMonthsPerYear() {
        let dates: [Date?] = [date(2026, 6, 14), date(2026, 6, 1), date(2025, 6, 30)]
        #expect(TimelineBuilder.sections(for: dates, by: .month, calendar: berlin).map(\.range) == [0..<2, 2..<3])
    }

    @Test func handlesClockChange() {
        let dates: [Date?] = [date(2026, 10, 25, 23), date(2026, 10, 25, 1), date(2026, 10, 24, 23)]
        #expect(TimelineBuilder.sections(for: dates, by: .day, calendar: berlin).map(\.range) == [0..<2, 2..<3])
    }

    @Test func emptyLibrary() {
        #expect(TimelineBuilder.sections(for: [], by: .day, calendar: berlin).isEmpty)
        #expect(TimelineBuilder.section(containing: 0, in: []) == nil)
    }

    @Test func findsEverySection() {
        let sections = TimelineBuilder.sections(for: (0..<500).map { date(2026, 6, 14).addingTimeInterval(-7_000 * Double($0)) }, by: .day, calendar: berlin)
        for index in 0..<500 {
            let found = TimelineBuilder.section(containing: index, in: sections)
            #expect(found.map { sections[$0].range.contains(index) } == true)
        }
        #expect(TimelineBuilder.section(containing: 500, in: sections) == nil)
    }

    @Test func largeLibraryIsFast() {
        let start = date(2026, 6, 14)
        let dates: [Date?] = (0..<100_000).map { start.addingTimeInterval(-1_800 * Double($0)) }
        let duration = ContinuousClock().measure { _ = TimelineBuilder.sections(for: dates, by: .day, calendar: berlin) }
        #expect(duration < .seconds(1))
    }
}

struct GridZoomTests {
    @Test(arguments: GridZoom.levels, [320.0, 390.0, 402.0, 440.0, 1024.0])
    func rowsNeverOverflow(columns: Int, width: Double) {
        let side = GridZoom.itemSide(width: width, columns: columns, spacing: 2, scale: 3)
        #expect(side * Double(columns) + 2 * Double(columns - 1) <= width + 0.0001)
        #expect(side > 0)
    }

    @Test func stopsAtBothEnds() {
        #expect(GridZoom.columnsOnScreen(4, width: 320) == 4)
        #expect(GridZoom.columnsOnScreen(4, width: 440) == 4)
        #expect(GridZoom.columnsOnScreen(4, width: 750) == 8)
        #expect(GridZoom.columnsOnScreen(4, width: 820) == 8)
        #expect(GridZoom.larger(than: 2) == nil)
        #expect(GridZoom.smaller(than: 9) == nil)
        #expect(GridZoom.larger(than: 4) == 3)
        #expect(GridZoom.smaller(than: 4) == 6)
    }
}

struct SearchQueryTests {
    private func parse(_ text: String, _ locale: String = "de_DE") -> SearchQuery? {
        SearchQuery.parse(text, years: 2024...2026, calendar: berlin, locale: Locale(identifier: locale))
    }

    @Test func monthAndYear() {
        #expect(parse("Juni 2024")?.dates == [date(2024, 6, 1, 0)..<date(2024, 7, 1, 0)])
        #expect(parse("june 2024", "en_US")?.dates == [date(2024, 6, 1, 0)..<date(2024, 7, 1, 0)])
    }

    @Test func singleDay() {
        #expect(parse("14. Juni 2024")?.dates == [date(2024, 6, 14, 0)..<date(2024, 6, 15, 0)])
    }

    @Test func monthWithoutYearCoversAllYears() {
        #expect(parse("März")?.dates.count == 3)
    }

    @Test func leapDayOnlyWhereItExists() {
        #expect(parse("29. Februar")?.dates.count == 1)
        #expect(parse("31. Februar 2024") == nil)
    }

    @Test func combinesKindAndYear() {
        let query = parse("Videos 2025")
        #expect(query?.kinds == [.videos])
        #expect(query?.dates.count == 1)
    }

    @Test(arguments: ["", "   ", "Fotos im", "31. Februar 2024"])
    func rejectsWhatMeansNothing(text: String) {
        #expect(parse(text) == nil)
    }
}

struct MemoriesTests {
    @Test func skipsYearsWithoutTheDay() {
        let ranges = Memories.ranges(today: date(2024, 2, 29), years: 2019...2024, calendar: berlin)
        #expect(ranges.map(\.yearsAgo) == [4])
    }
}

struct DayTitleTests {
    /// Days of two months can be on screen together, so each heading names its month.
    @Test func dayTitleNamesMonthAndOlderYears() throws {
        let calendar = Calendar.current
        let today = DateText.day(.now)
        #expect(today.contains(Date.now.formatted(.dateTime.month(.wide))))
        #expect(!today.contains(Date.now.formatted(.dateTime.year())))
        let old = try #require(calendar.date(byAdding: .year, value: -3, to: .now))
        #expect(DateText.day(old).contains(old.formatted(.dateTime.year())))
    }
}

struct FontTests {
    @Test(arguments: [UIFont.Weight.regular, .semibold])
    @MainActor func brandFontIsBundled(weight: UIFont.Weight) {
        #expect(UIFont.brand(16, weight: weight, style: .body).familyName == "Bricolage Grotesque")
    }
}

struct BrandTests {
    @Test func textStaysReadableOnEveryColor() {
        for color in stride(from: 0, to: 0xFFFFFF, by: 4099) { #expect(Brand.contrast(color, Brand.text(on: color)) >= 4.5) }
        #expect(abs(Brand.contrast(0, 0xFFFFFF) - 21) < 0.01)
        #expect(Brand.color("1A73E8") == 0x1A73E8 && Brand.color("#1A73E8") == nil && Brand.color("blue") == nil)
    }
}
