import Foundation

enum DateText {
    static let undated = String(localized: "Ohne Datum")

    static func day(_ date: Date?, isShort: Bool = false) -> String {
        guard let date else { return undated }
        let isThisYear = Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
        let style = isShort ? Date.FormatStyle.dateTime.weekday(.abbreviated).day().month(.abbreviated) : .dateTime.weekday(.wide).day().month(.wide)
        return date.formatted(isThisYear ? style : style.year())
    }

    static func month(_ date: Date?) -> String {
        guard let date else { return undated }
        let isThisYear = Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
        return isThisYear ? date.formatted(.dateTime.month(.wide)) : monthAndYear(date)
    }

    static func monthAndYear(_ date: Date?) -> String {
        date.map { $0.formatted(.dateTime.month(.wide).year()) } ?? undated
    }

    static func year(_ date: Date?) -> String {
        date.map { $0.formatted(.dateTime.year()) } ?? undated
    }

    static func fullDay(_ date: Date?) -> String {
        date.map { $0.formatted(.dateTime.day().month(.wide).year()) } ?? undated
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Duration.seconds(Int(seconds.rounded()))
        return total.formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    static func accessibilityLabel(for item: PhotoItem) -> String {
        var parts = [item.isVideo ? String(localized: "Video") : String(localized: "Foto")]
        if let date = item.date { parts.append(date.formatted(date: .long, time: .shortened)) }
        if item.isVideo {
            parts.append(Duration.seconds(Int(item.duration.rounded())).formatted(.units(width: .wide)))
        }
        if item.isFavorite { parts.append(String(localized: "Favorit")) }
        return parts.joined(separator: ", ")
    }
}
