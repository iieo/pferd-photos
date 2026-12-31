import Foundation

/// Finds points in time in a search, in German and in English, whatever the language of the device is.
nonisolated struct SearchTime {
    /// What comes back every year.
    enum Recurring: Hashable {
        case months(Int, Int)
        case days(month: Int, Int, Int)
        case season(Season)
        case holiday(Holiday)
    }

    enum Season: Int, CaseIterable { case spring, summer, autumn, winter }

    enum Holiday: CaseIterable { case christmasEve, christmas, newYearsEve, newYear, easter, pentecost, halloween, valentine, nicholas }

    enum Found: Hashable {
        case years(ClosedRange<Int>)
        case recurring(Recurring)
        /// Winter lies in two years.
        case winter(Int)
        case fixed([Range<Date>], label: String?)
        case weekdays([Int])
    }

    struct Match {
        let count: Int
        let found: Found
        /// Could just as well be a name or another word.
        var isLoose = false
    }

    let calendar: Calendar
    let locale: Locale
    let now: Date

    private var thisYear: Int { calendar.component(.year, from: now) }

    // MARK: Words

    private static func table<Value>(_ lines: [(Value, String)]) -> [String: Value] {
        Dictionary(lines.flatMap { value, words in words.split(separator: " ").map { (String($0), value) } }) { first, _ in first }
    }

    private static let months: [String: Int] = table([
        (1, "januar january jan janner"), (2, "februar february feb"), (3, "marz maerz march mrz"), (4, "april apr"), (5, "mai may"), (6, "juni june jun"),
        (7, "juli july jul"), (8, "august aug"), (9, "september sept sep"), (10, "oktober october okt oct"), (11, "november nov"), (12, "dezember december dez dec"),
    ])
    /// Also names or everyday words, so alone they are not certain.
    private static let looseMonths: Set<String> = ["mai", "may", "march", "april", "august", "june", "jan", "sep"]
    private static let seasons: [String: Season] = table([(.spring, "fruhling fruehling fruhjahr fruehjahr spring"), (.summer, "sommer summer"), (.autumn, "herbst autumn fall"), (.winter, "winter")])
    private static let looseSeasons: Set<String> = ["spring", "fall"]
    private static let weekdays: [String: [Int]] = table([
        ([1], "sonntag sonntags sunday sundays"), ([2], "montag montags monday mondays"), ([3], "dienstag dienstags tuesday tuesdays"), ([4], "mittwoch mittwochs wednesday wednesdays"),
        ([5], "donnerstag donnerstags thursday thursdays"), ([6], "freitag freitags friday fridays"), ([7], "samstag samstags sonnabend sonnabends saturday saturdays"),
        ([7, 1], "wochenende wochenenden weekend weekends"),
    ])
    private static let numbers: [String: Int] = table([
        (1, "ein eine einem einen einer a an one"), (2, "zwei two"), (3, "drei three"), (4, "vier four"), (5, "funf fuenf five"), (6, "sechs six"), (7, "sieben seven"),
        (8, "acht eight"), (9, "neun nine"), (10, "zehn ten"), (11, "elf eleven"), (12, "zwolf zwoelf twelve"),
    ])
    private static let units: [String: Calendar.Component] = table([
        (.day, "tag tage tagen day days"), (.weekOfYear, "woche wochen week weeks"), (.month, "monat monate monaten months month"), (.year, "jahr jahre jahren year years"),
    ])
    private static let last: Set<String> = ["letzte", "letzten", "letzter", "letztes", "letztem", "vorige", "vorigen", "voriges", "voriger", "vergangene", "vergangenen", "vergangenes", "vergangener", "last", "previous", "past"]
    private static let this: Set<String> = ["diese", "diesen", "dieser", "dieses", "diesem", "this"]
    private static let until: Set<String> = ["bis", "to", "until", "till", "through"]
    private static let introducing: Set<String> = ["in", "im", "seit", "since", "during", "wahrend", "of", "vom", "ab"]
    private static let holidays: [(words: [String], holiday: Holiday)] = [
        (["christmas", "eve"], .christmasEve), (["heiligabend"], .christmasEve), (["heilig", "abend"], .christmasEve), (["heiliger", "abend"], .christmasEve),
        (["weihnachten"], .christmas), (["christmas"], .christmas), (["xmas"], .christmas), (["weihnachtstag"], .christmas), (["christmas", "day"], .christmas),
        (["silvester"], .newYearsEve), (["sylvester"], .newYearsEve), (["new", "years", "eve"], .newYearsEve), (["new", "year", "eve"], .newYearsEve),
        (["neujahr"], .newYear), (["new", "years", "day"], .newYear), (["new", "year"], .newYear), (["new", "years"], .newYear),
        (["ostern"], .easter), (["easter"], .easter), (["pfingsten"], .pentecost), (["pentecost"], .pentecost), (["halloween"], .halloween),
        (["valentinstag"], .valentine), (["valentines", "day"], .valentine), (["valentine", "day"], .valentine), (["nikolaus"], .nicholas), (["nikolaustag"], .nicholas),
    ]

    /// Whether it means a time, so that a typing error is not suspected in it.
    static func knows(_ word: String) -> Bool {
        months[word] != nil || seasons[word] != nil || weekdays[word] != nil || last.contains(word) || this.contains(word) || units[word] != nil || holidays.contains { $0.words == [word] }
    }

    // MARK: Matching

    func match(_ words: [SearchReader.Word], at index: Int) -> Match? {
        let part = words[index...]
        return relative(part) ?? numeric(part) ?? spans(part) ?? named(part, isIntroduced: index > 0 && Self.introducing.contains(words[index - 1].folded))
    }

    private func relative(_ words: ArraySlice<SearchReader.Word>) -> Match? {
        let text = words.prefix(6).map(\.folded)
        func day(_ days: Int) -> Found { .fixed([interval(.day, back: days)], label: nil) }
        // "heute vor einem Jahr", "a year ago today"
        if text.first == "heute", text.count > 1, let (count, number, unit) = ago(Array(text.dropFirst())), let date = calendar.date(byAdding: unit, value: -number, to: now) {
            return Match(count: count + 1, found: .fixed([range(.day, date)], label: nil))
        }
        if let (count, number, unit) = ago(text) {
            if text.count > count, text[count] == "today", let date = calendar.date(byAdding: unit, value: -number, to: now) { return Match(count: count + 1, found: .fixed([range(.day, date)], label: nil)) }
            if unit == .year { return Match(count: count, found: .years(thisYear - number...thisYear - number)) }
            return Match(count: count, found: .fixed([interval(unit, back: number)], label: nil))
        }
        switch text.first {
        case "heute", "today": return Match(count: 1, found: day(0))
        case "gestern", "yesterday": return Match(count: 1, found: day(1))
        case "vorgestern": return Match(count: 1, found: day(2))
        case "day" where text.starts(with: ["day", "before", "yesterday"]): return Match(count: 3, found: day(2))
        default: break
        }
        guard let first = text.first, text.count > 1, Self.last.contains(first) || Self.this.contains(first) else { return nil }
        let isLast = Self.last.contains(first)
        if isLast, text.count > 2, let number = number(text[1]), let unit = Self.units[text[2]], let start = calendar.date(byAdding: unit, value: -number, to: now) {
            return Match(count: 3, found: .fixed([calendar.startOfDay(for: start)..<interval(.day, back: 0).upperBound], label: nil))
        }
        let next = text[1]
        if let unit = Self.units[next], unit != .day {
            let back = isLast ? 1 : 0
            return Match(count: 2, found: unit == .year ? .years(thisYear - back...thisYear - back) : .fixed([interval(unit, back: back)], label: nil))
        }
        if let days = Self.weekdays[next] { return Match(count: 2, found: .fixed(latest(days, isLast: isLast), label: nil)) }
        let recurring: (count: Int, what: Recurring)? = if let month = Self.months[next] { (2, .months(month, month)) } else if let season = Self.seasons[next] { (2, .season(season)) } else { holiday(words.dropFirst()).map { ($0.count + 1, .holiday($0.holiday)) } }
        guard let recurring else { return nil }
        // The last one that is over, or with "this" the last one that has begun.
        let candidates = [thisYear - 2, thisYear - 1, thisYear].compactMap { year in ranges(recurring.what, year).last.map { (year, $0) } }
        guard let found = candidates.last(where: { isLast ? $0.1.upperBound <= now : $0.1.lowerBound <= now }) else { return nil }
        return Match(count: recurring.count, found: .fixed([found.1], label: recurring.what == .season(.winter) ? winter(found.0) : label(recurring.what, years: found.0...found.0)))
    }

    /// "vor zwei Jahren", "two years ago", "zwei Jahre her"
    private func ago(_ text: [String]) -> (Int, Int, Calendar.Component)? {
        func amount(_ start: Int) -> (Int, Calendar.Component)? {
            guard text.count > start + 1, let number = number(text[start]), number < 200, let unit = Self.units[text[start + 1]] else { return nil }
            return (number, unit)
        }
        if text.first == "vor", let (number, unit) = amount(1) { return (3, number, unit) }
        if text.count > 2, ["ago", "her"].contains(text[2]), let (number, unit) = amount(0) { return (3, number, unit) }
        return nil
    }

    /// 14.06.2024, 6/14/2024, 2024-06-14, 06/2024, 2023-2025
    private func numeric(_ words: ArraySlice<SearchReader.Word>) -> Match? {
        let part = Array(words.prefix(3))
        guard part.count > 1, let one = part[0].number, let two = part[1].number, let mark = part[1].before.first, "./-–".contains(mark), part[1].before.trimmingCharacters(in: .whitespaces).count == 1 else { return nil }
        let three = part.count > 2 && part[2].before.trimmingCharacters(in: .whitespaces) == String(mark == "–" ? "-" : mark) ? part[2].number : nil
        func days(_ pairs: [(Int, Int)], _ year: Int) -> Found? {
            let found = pairs.compactMap { day, month in date(year, month, day).map { range(.day, $0) } }
            return found.isEmpty ? nil : .fixed(Array(Set(found)).sorted { $0.lowerBound < $1.lowerBound }, label: nil)
        }
        if part[0].folded.count == 4, mark == "-", let three, let found = days([(three, two)], one) { return Match(count: 3, found: found) }
        if isYear(one), isYear(two), one <= two, "-–".contains(mark) { return Match(count: 2, found: .years(one...two)) }
        if let three, mark != "–", part[2].folded.count == 4 || part[2].folded.count == 2 {
            let year = three >= 100 ? three : three + (2000 + three > thisYear ? 1900 : 2000)
            // 3/4/2024 is a day in March for some and in April for others.
            if let found = days(mark == "/" ? [(one, two), (two, one)] : [(one, two)], year) { return Match(count: 3, found: found) }
        }
        if (1...12).contains(one), isYear(two), mark == "/" || mark == ".", let date = date(two, one, 1) { return Match(count: 2, found: .fixed([range(.month, date)], label: nil)) }
        if mark == ".", (1...31).contains(one), (1...12).contains(two), part[0].folded.count <= 2 { return Match(count: 2, found: .recurring(.days(month: two, one, one)), isLoose: true) }
        return nil
    }

    /// 2020 bis 2022, since 2020, before 2015, the nineties
    private func spans(_ words: ArraySlice<SearchReader.Word>) -> Match? {
        let part = Array(words.prefix(5)), text = part.map(\.folded)
        guard let first = text.first else { return nil }
        func year(_ index: Int) -> Int? { index < part.count ? part[index].number.flatMap { isYear($0) ? $0 : nil } : nil }
        if first == "zwischen" || first == "between", let from = year(1), text.count > 3, ["und", "and"].contains(text[2]), let to = year(3), from <= to { return Match(count: 4, found: .years(from...to)) }
        let lead = ["von", "from"].contains(first) ? 1 : 0
        if let from = year(lead), text.count > lead + 2, Self.until.contains(text[lead + 1]), let to = year(lead + 2), from <= to { return Match(count: lead + 3, found: .years(from...to)) }
        if let limit = year(1) {
            switch first {
            case "vor", "before": return Match(count: 2, found: .years(1800...limit - 1))
            case "bis", "until", "till": return Match(count: 2, found: .years(1800...limit))
            case "nach" where limit < thisYear, "after" where limit < thisYear: return Match(count: 2, found: .years(limit + 1...thisYear))
            case "seit", "since", "ab": return Match(count: 2, found: .years(min(limit, thisYear)...thisYear))
            default: break
            }
        }
        // 90er, 1990s, 2010er
        for ending in ["er", "ern", "s"] where first.hasSuffix(ending) {
            guard let number = Int(first.dropLast(ending.count)), number % 10 == 0, number >= 1900 && number <= thisYear || (10...90).contains(number) && first.count - ending.count == 2 else { continue }
            let start = number > 100 ? number : number + (2000 + number > thisYear ? 1900 : 2000)
            let count = text.count > 1 && ["jahre", "jahren"].contains(text[1]) ? 2 : 1
            return Match(count: count, found: .years(start...start + 9))
        }
        return year(0).map { Match(count: 1, found: .years($0...$0)) }
    }

    private func named(_ words: ArraySlice<SearchReader.Word>, isIntroduced: Bool) -> Match? {
        let part = Array(words.prefix(5)), text = part.map(\.folded)
        guard let first = text.first else { return nil }
        func isDash(_ index: Int) -> Bool { index < part.count && ["-", "–", ".-", ".–"].contains(part[index].before.replacing(" ", with: "")) }

        // 14. Juni, 12.-14. Juni, 14th of June
        if let day = part[0].day {
            var next = 1, end = day
            if text.count > 2, isDash(1), let other = part[1].day, other > day { (next, end) = (2, other) } else if text.count > 3, Self.until.contains(text[1]), let other = part[2].day, other > day { (next, end) = (3, other) }
            if next < text.count, text[next] == "of" { next += 1 }
            if next < text.count, let month = Self.months[text[next]] { return Match(count: next + 1, found: .recurring(.days(month: month, day, end))) }
            return nil
        }
        if let month = Self.months[first] {
            // June 14, June 12-14
            if text.count > 1, let day = part[1].day {
                if isDash(2), let end = part[2].day, end > day { return Match(count: 3, found: .recurring(.days(month: month, day, end))) }
                return Match(count: 2, found: .recurring(.days(month: month, day, day)))
            }
            if text.count > 2, Self.until.contains(text[1]), let end = Self.months[text[2]] { return Match(count: 3, found: .recurring(.months(month, end))) }
            if isDash(1), let end = Self.months[text[1]] { return Match(count: 2, found: .recurring(.months(month, end))) }
            return Match(count: 1, found: .recurring(.months(month, month)), isLoose: Self.looseMonths.contains(first) && !isIntroduced)
        }
        if let season = Self.seasons[first] {
            if season == .winter, part.count > 2, let year = part[1].number, isYear(year), part[2].before == "/", let next = part[2].number, next == year + 1 || next == (year + 1) % 100 { return Match(count: 3, found: .winter(year)) }
            return Match(count: 1, found: .recurring(.season(season)), isLoose: Self.looseSeasons.contains(first) && !isIntroduced)
        }
        if let days = Self.weekdays[first] { return Match(count: 1, found: .weekdays(days)) }
        // A tree from the week before is also meant, so pictures of the feast are looked for as well.
        return holiday(words).map { Match(count: $0.count, found: .recurring(.holiday($0.holiday)), isLoose: true) }
    }

    private func holiday(_ words: ArraySlice<SearchReader.Word>) -> (count: Int, holiday: Holiday)? {
        let text = words.prefix(3).map(\.folded)
        return Self.holidays.filter { text.starts(with: $0.words) }.max { $0.words.count < $1.words.count }.map { ($0.words.count, $0.holiday) }
    }

    /// The beginning of the name of a month or a season, while somebody is still typing it.
    static func completes(_ word: String) -> Recurring? {
        guard word.count >= 4 else { return nil }
        let found = Set(months.filter { $0.key.hasPrefix(word) }.map { Recurring.months($0.value, $0.value) } + seasons.filter { $0.key.hasPrefix(word) }.map { .season($0.value) })
        return found.count == 1 ? found.first : nil
    }

    private func number(_ word: String) -> Int? { Self.numbers[word] ?? Int(word).flatMap { $0 > 0 ? $0 : nil } }
    private func isYear(_ number: Int) -> Bool { (1900...thisYear).contains(number) }

    // MARK: Dates

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date? {
        let components = DateComponents(year: year, month: month, day: day)
        return components.isValidDate(in: calendar) ? calendar.date(from: components) : nil
    }

    private func range(_ unit: Calendar.Component, _ date: Date) -> Range<Date> { calendar.dateInterval(of: unit, for: date).map { $0.start..<$0.end } ?? date..<date }

    private func interval(_ unit: Calendar.Component, back: Int) -> Range<Date> { range(unit, calendar.date(byAdding: unit, value: -back, to: now) ?? now) }

    /// The last day or weekend of this kind.
    private func latest(_ days: [Int], isLast: Bool) -> [Range<Date>] {
        for back in (isLast ? 1 : 0)...14 {
            let day = interval(.day, back: back)
            guard calendar.component(.weekday, from: day.lowerBound) == days.last else { continue }
            guard days.count > 1, let start = calendar.date(byAdding: .day, value: 1 - days.count, to: day.lowerBound) else { return [day] }
            return [start..<day.upperBound]
        }
        return []
    }

    private func span(_ year: Int, _ from: (Int, Int), _ to: (Int, Int), endsNextYear: Bool = false) -> Range<Date>? {
        guard let start = date(year, from.0, from.1), let end = date(endsNextYear ? year + 1 : year, to.0, to.1), start <= end else { return nil }
        return start..<range(.day, end).upperBound
    }

    private func lastDay(_ year: Int, _ month: Int) -> Int { date(year, month, 1).flatMap { calendar.range(of: .day, in: .month, for: $0)?.count } ?? 28 }

    func ranges(_ what: Recurring, _ year: Int) -> [Range<Date>] {
        switch what {
        case .months(let from, let to):
            let wraps = to < from
            return [span(year, (from, 1), (to, lastDay(wraps ? year + 1 : year, to)), endsNextYear: wraps)].compactMap(\.self)
        case .days(let month, let from, let to): return [span(year, (month, from), (month, to))].compactMap(\.self)
        case .season(.spring): return ranges(.months(3, 5), year)
        case .season(.summer): return ranges(.months(6, 8), year)
        case .season(.autumn): return ranges(.months(9, 11), year)
        case .season(.winter): return ranges(.months(12, 2), year)
        case .holiday(let holiday):
            func around(_ days: ClosedRange<Int>) -> Range<Date>? {
                guard let sunday = easter(year), let start = calendar.date(byAdding: .day, value: days.lowerBound, to: sunday), let end = calendar.date(byAdding: .day, value: days.upperBound, to: sunday) else { return nil }
                return start..<range(.day, end).upperBound
            }
            let found = switch holiday {
            case .christmasEve: span(year, (12, 24), (12, 24))
            case .christmas: span(year, (12, 24), (12, 26))
            case .newYearsEve: span(year, (12, 31), (1, 1), endsNextYear: true)
            case .newYear: span(year, (1, 1), (1, 1))
            case .easter: around(-2...1)
            case .pentecost: around(48...50)
            case .halloween: span(year, (10, 31), (10, 31))
            case .valentine: span(year, (2, 14), (2, 14))
            case .nicholas: span(year, (12, 5), (12, 6))
            }
            return [found].compactMap(\.self)
        }
    }

    private func easter(_ year: Int) -> Date? {
        let a = year % 19, b = year / 100, c = year % 100, d = b / 4, e = b % 4, f = (b + 8) / 25, g = (b - f + 1) / 3
        let h = (19 * a + b - d - g + 15) % 30, i = c / 4, k = c % 4, l = (32 + 2 * e + 2 * i - h - k) % 7, m = (a + 11 * h + 22 * l) / 451
        return date(year, (h + l - 7 * m + 114) / 31, (h + l - 7 * m + 114) % 31 + 1)
    }

    /// All times of one search together. `nil` when none of them exists, such as February 31.
    func resolve(_ found: [Found], years: ClosedRange<Int>) -> (ranges: [Range<Date>], label: String)? {
        var named: [ClosedRange<Int>] = [], recurring: [Recurring] = [], result: [Range<Date>] = [], labels: [String] = []
        for one in found {
            switch one {
            case .years(let span): named.append(span)
            case .recurring(let what): recurring.append(what)
            case .winter(let year): result += ranges(.season(.winter), year); labels.append(winter(year))
            case .fixed(let ranges, let label): result += ranges; labels.append(label ?? self.label(ranges))
            case .weekdays: break
            }
        }
        if recurring.isEmpty {
            for span in named {
                guard let start = date(span.lowerBound, 1, 1), let end = date(span.upperBound, 1, 1) else { continue }
                result.append(start..<range(.year, end).upperBound)
                labels.append(label(span))
            }
        }
        let spans = named.isEmpty ? [years] : named
        for what in recurring {
            for span in spans {
                for year in max(span.lowerBound, years.lowerBound - 1)...max(span.upperBound, max(span.lowerBound, years.lowerBound - 1)) {
                    result += ranges(what, year)
                    // "Winter 2024" can be its beginning or its end.
                    if what == .season(.winter), !named.isEmpty, year == span.lowerBound, let end = span_(year) { result.append(end) }
                }
                labels.append(label(what, years: named.isEmpty ? nil : span))
            }
        }
        guard !result.isEmpty else { return nil }
        return (Self.joined(result), labels.formatted(.list(type: .and, width: .narrow).locale(locale)))
    }

    private func span_(_ year: Int) -> Range<Date>? { span(year, (1, 1), (2, lastDay(year, 2))) }

    /// Fewer and longer ranges are faster to look for.
    private static func joined(_ ranges: [Range<Date>]) -> [Range<Date>] {
        ranges.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { result, next in
            if let last = result.last, next.lowerBound <= last.upperBound { result[result.count - 1] = last.lowerBound..<max(last.upperBound, next.upperBound) } else { result.append(next) }
        }
    }

    // MARK: Labels

    private func text(_ date: Date, _ style: Date.FormatStyle) -> String {
        var style = style.locale(locale)
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }

    private func label(_ span: ClosedRange<Int>) -> String {
        if span.lowerBound == span.upperBound { return String(span.lowerBound) }
        if span.lowerBound <= 1800 { return String(localized: "bis \(String(span.upperBound))") }
        return "\(span.lowerBound)–\(span.upperBound)"
    }

    private func label(_ ranges: [Range<Date>]) -> String {
        ranges.map { range in
            let last = range.upperBound.addingTimeInterval(-1)
            if range == self.range(.month, range.lowerBound) { return text(range.lowerBound, .dateTime.month(.wide).year()) }
            if calendar.isDate(range.lowerBound, inSameDayAs: last) { return text(range.lowerBound, .dateTime.day().month(.wide).year()) }
            return "\(text(range.lowerBound, .dateTime.day().month(.abbreviated))) – \(text(last, .dateTime.day().month(.abbreviated).year()))"
        }.joined(separator: ", ")
    }

    /// Winter 2025/26
    private func winter(_ year: Int) -> String { "\(label(.season(.winter), years: year...year))/\(String(year + 1).suffix(2))" }

    private func label(_ what: Recurring, years: ClosedRange<Int>?) -> String {
        func month(_ month: Int) -> String { date(2024, month, 1).map { text($0, .dateTime.month(.wide)) } ?? "" }
        let name = switch what {
        case .months(let from, let to): from == to ? month(from) : "\(month(from)) – \(month(to))"
        case .days(let number, let from, let to):
            from == to ? date(2024, number, from).map { text($0, .dateTime.day().month(.wide)) } ?? "" : [from, to].compactMap { date(2024, number, $0) }.map { text($0, .dateTime.day().month(.wide)) }.joined(separator: " – ")
        case .season(.spring): String(localized: "Frühling")
        case .season(.summer): String(localized: "Sommer")
        case .season(.autumn): String(localized: "Herbst")
        case .season(.winter): String(localized: "Winter")
        case .holiday(let holiday): Self.name(holiday)
        }
        return years.map { "\(name) \(label($0))" } ?? name
    }

    private static func name(_ holiday: Holiday) -> String {
        switch holiday {
        case .christmasEve: String(localized: "Heiligabend")
        case .christmas: String(localized: "Weihnachten")
        case .newYearsEve: String(localized: "Silvester")
        case .newYear: String(localized: "Neujahr")
        case .easter: String(localized: "Ostern")
        case .pentecost: String(localized: "Pfingsten")
        case .halloween: String(localized: "Halloween")
        case .valentine: String(localized: "Valentinstag")
        case .nicholas: String(localized: "Nikolaus")
        }
    }

    func label(weekdays: [Int]) -> String {
        if weekdays.count > 1 { return String(localized: "Wochenende") }
        var calendar = calendar
        calendar.locale = locale
        return weekdays.first.map { calendar.standaloneWeekdaySymbols[$0 - 1] } ?? ""
    }
}
