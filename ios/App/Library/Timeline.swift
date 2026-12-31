import Foundation

nonisolated enum TimelineGrouping: Sendable {
    case day, month
}

nonisolated struct TimelineSection: Sendable, Equatable {
    /// Start of the day or month. `nil` when the photos carry no date.
    let start: Date?
    let range: Range<Int>
    /// Instead of the date.
    var title: String?
}

nonisolated enum TimelineBuilder {
    /// `dates` must be sorted newest first. Undated items end up in their own section.
    static func sections(for dates: [Date?], by grouping: TimelineGrouping, calendar: Calendar) -> [TimelineSection] {
        var result: [TimelineSection] = []
        var interval: DateInterval?
        var sectionStart = 0

        func close(at end: Int) {
            guard end > sectionStart else { return }
            result.append(TimelineSection(start: interval?.start, range: sectionStart..<end))
            sectionStart = end
        }

        for (index, date) in dates.enumerated() {
            let isSameSection: Bool = switch (date, interval) {
            // DateInterval.contains also accepts its end, which already belongs to the next day.
            case let (date?, current?): date >= current.start && date < current.end
            case (nil, nil): true
            default: false
            }
            if isSameSection { continue }
            close(at: index)
            interval = date.flatMap { calendar.dateInterval(of: grouping == .day ? .day : .month, for: $0) }
        }
        close(at: dates.count)
        return result
    }

    static func section(containing index: Int, in sections: [TimelineSection]) -> Int? {
        var low = 0
        var high = sections.count - 1
        while low <= high {
            let middle = (low + high) / 2
            if sections[middle].range.contains(index) { return middle }
            if index < sections[middle].range.lowerBound { high = middle - 1 } else { low = middle + 1 }
        }
        return nil
    }
}

nonisolated enum GridZoom {
    static let levels = [2, 3, 4, 6, 9]
    static let standard = 4

    static func grouping(for columns: Int) -> TimelineGrouping { columns >= 6 ? .month : .day }

    static func larger(than columns: Int) -> Int? { levels.last { $0 < columns } }
    static func smaller(than columns: Int) -> Int? { levels.first { $0 > columns } }

    /// A setting looks about the same on every screen, so wide screens get more photos per row.
    static func columnsOnScreen(_ columns: Int, width: CGFloat) -> Int { columns * max(1, Int(width / 340)) }

    static func itemSide(width: CGFloat, columns: Int, spacing: CGFloat, scale: CGFloat) -> CGFloat {
        guard columns > 0, width > 0 else { return 0 }
        let available = width - spacing * CGFloat(columns - 1)
        return max(0, (available / CGFloat(columns) * scale).rounded(.down) / scale)
    }
}
