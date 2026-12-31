import Foundation
@testable import PhotosApp

/// Typed searches and what they have to be understood as. Today is Wednesday, July 15, 2026, and the oldest photo is from 2024.
nonisolated enum SearchSamples {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }()

    static func reader(_ locale: String = "de_DE") -> SearchReader {
        func name(_ label: String, _ names: String..., id: String) -> SearchName { SearchName(label: label, names: Set(names), ids: [id]) }
        return SearchReader(
            people: [
                name("Anna Meier", "anna meier", "anna", "meier", id: "anna"), name("Ben", "ben", id: "ben"), name("May", "may", id: "may"),
                name("Lukas", "lukas", id: "lukas"), name("Rose", "rose", id: "rose"),
            ],
            places: [
                name("München", "munchen", "munich", id: "munich"), name("Frankfurt am Main", "frankfurt am main", id: "frankfurt"), name("Nizza", "nizza", "nice", id: "nice"),
                name("New York", "new york", id: "newyork"), name("Italien", "italien", "italy", id: "italy"), name("Rom", "rom", "rome", id: "rome"),
            ],
            years: 2024...2026, now: calendar.date(from: DateComponents(year: 2026, month: 7, day: 15, hour: 12))!, calendar: calendar, locale: Locale(identifier: locale))
    }

    /// Short and the same in every language of the device. `~` leads to the other readings.
    static func describe(_ text: String, _ locale: String = "de_DE") -> String {
        guard let query = reader(locale).read(text)?.query else { return "-" }
        return ([query] + query.others).map(describe).joined(separator: " ~ ")
    }

    private static func describe(_ query: SearchQuery) -> String {
        func day(_ date: Date) -> String {
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            return [parts.year! % 100, parts.month!, parts.day!].map { ($0 < 10 ? "0" : "") + String($0) }.joined()
        }
        let days = query.dates.map { range in
            let first = day(range.lowerBound), last = day(range.upperBound.addingTimeInterval(-1))
            return first == last ? first : first + "-" + last
        }
        return [
            days.joined(separator: ","), query.weekdays.sorted().map { "wd\($0)" }.joined(separator: ","), query.kinds.map(\.rawValue).sorted().joined(separator: "/"),
            query.people.map { "@" + $0.sorted().joined(separator: "/") }.joined(separator: " "), query.places.map { "#" + $0.sorted().joined(separator: "/") }.joined(separator: " "),
            query.meaning.isEmpty ? "" : "\"\(query.meaning)\"", query.meaning.isEmpty && !query.terms.isEmpty ? "written" : "",
        ].filter { !$0.isEmpty }.joined(separator: " ")
    }

    static let all: [(text: String, meaning: String)] = [
        (#"Mai"#, #"240501-240531,250501-250531,260501-260531 ~ written"#),
        (#"May"#, #"240501-240531,250501-250531,260501-260531 ~ @may"#),
        (#"march"#, #"240301-240331,250301-250331,260301-260331 ~ written"#),
        (#"march 2025"#, #"250301-250331"#),
        (#"März"#, #"240301-240331,250301-250331,260301-260331"#),
        (#"maerz 2025"#, #"250301-250331"#),
        (#"Januar"#, #"240101-240131,250101-250131,260101-260131"#),
        (#"january"#, #"240101-240131,250101-250131,260101-260131"#),
        (#"juni 2024"#, #"240601-240630"#),
        (#"June 2024"#, #"240601-240630"#),
        (#"14. Juni 2024"#, #"240614"#),
        (#"14.06.2024"#, #"240614"#),
        (#"14.6.24"#, #"240614"#),
        (#"June 14, 2024"#, #"240614"#),
        (#"14th of June"#, #"240614,250614,260614"#),
        (#"3/4/2025"#, #"250304,250403"#),
        (#"2025-03-04"#, #"250304"#),
        (#"06/2024"#, #"240601-240630"#),
        (#"12.-14. Juni 2025"#, #"250612-250614"#),
        (#"Juni bis August 2025"#, #"250601-250831"#),
        (#"2024"#, #"240101-241231"#),
        (#"2024-2025"#, #"240101-251231"#),
        (#"von 2024 bis 2025"#, #"240101-251231"#),
        (#"between 2024 and 2025"#, #"240101-251231"#),
        (#"seit 2025"#, #"250101-261231"#),
        (#"since 2025"#, #"250101-261231"#),
        (#"vor 2025"#, #"000101-241231"#),
        (#"before 2025"#, #"000101-241231"#),
        (#"90er Jahre"#, #"900101-991231"#),
        (#"the 1990s"#, #"900101-991231"#),
        (#"Sommer"#, #"240601-240831,250601-250831,260601-260831"#),
        (#"summer"#, #"240601-240831,250601-250831,260601-260831"#),
        (#"Sommer 2025"#, #"250601-250831"#),
        (#"summer 2025"#, #"250601-250831"#),
        (#"letzten Sommer"#, #"250601-250831"#),
        (#"last summer"#, #"250601-250831"#),
        (#"diesen Sommer"#, #"260601-260831"#),
        (#"letzten Winter"#, #"251201-260228"#),
        (#"last winter"#, #"251201-260228"#),
        (#"Winter 2024"#, #"240101-240229,241201-250228"#),
        (#"Winter 2024/25"#, #"241201-250228"#),
        (#"Herbst 2025"#, #"250901-251130"#),
        (#"fall 2025"#, #"250901-251130"#),
        (#"autumn"#, #"240901-241130,250901-251130,260901-261130"#),
        (#"fall"#, #"240901-241130,250901-251130,260901-261130 ~ written"#),
        (#"spring"#, #"240301-240531,250301-250531,260301-260531 ~ written"#),
        (#"Frühling"#, #"240301-240531,250301-250531,260301-260531"#),
        (#"gestern"#, #"260714"#),
        (#"yesterday"#, #"260714"#),
        (#"vorgestern"#, #"260713"#),
        (#"heute"#, #"260715"#),
        (#"today"#, #"260715"#),
        (#"letzte Woche"#, #"260706-260712"#),
        (#"last week"#, #"260706-260712"#),
        (#"diese Woche"#, #"260713-260719"#),
        (#"this month"#, #"260701-260731"#),
        (#"letzten Monat"#, #"260601-260630"#),
        (#"last month"#, #"260601-260630"#),
        (#"letztes Jahr"#, #"250101-251231"#),
        (#"last year"#, #"250101-251231"#),
        (#"vor zwei Jahren"#, #"240101-241231"#),
        (#"two years ago"#, #"240101-241231"#),
        (#"vor 3 Wochen"#, #"260622-260628"#),
        (#"3 weeks ago"#, #"260622-260628"#),
        (#"vor einem Jahr"#, #"250101-251231"#),
        (#"a year ago today"#, #"250715"#),
        (#"heute vor einem Jahr"#, #"250715"#),
        (#"letzten Freitag"#, #"260710"#),
        (#"last friday"#, #"260710"#),
        (#"letztes Wochenende"#, #"260711-260712"#),
        (#"am Wochenende"#, #"wd1,wd7"#),
        (#"Sonntag"#, #"wd1"#),
        (#"sundays 2025"#, #"250101-251231 wd1"#),
        (#"die letzten 30 Tage"#, #"260615-260715"#),
        (#"last 3 months"#, #"260415-260715"#),
        (#"Weihnachten"#, #"241224-241226,251224-251226,261224-261226 ~ "Weihnachten""#),
        (#"Christmas"#, #"241224-241226,251224-251226,261224-261226 ~ "Christmas""#),
        (#"Weihnachten 2024"#, #"241224-241226 ~ 240101-241231 "Weihnachten""#),
        (#"Christmas 2024"#, #"241224-241226 ~ 240101-241231 "Christmas""#),
        (#"christmas eve 2025"#, #"251224 ~ 250101-251231 "christmas eve""#),
        (#"Silvester"#, #"241231-250101,251231-260101,261231-270101 ~ written"#),
        (#"New Year's Eve 2024"#, #"241231-250101 ~ 240101-241231 written"#),
        (#"Ostern 2025"#, #"250418-250421 ~ 250101-251231 written"#),
        (#"letzte Weihnachten"#, #"251224-251226"#),
        (#"Halloween"#, #"241031,251031,261031 ~ "Halloween""#),
        (#"29. Februar"#, #"240229"#),
        (#"31. Februar 2024"#, #"-"#),
        (#"Videos"#, #"videos"#),
        (#"Clips 2025"#, #"250101-251231 videos"#),
        (#"movies"#, #"videos"#),
        (#"Screenshot"#, #"screenshots"#),
        (#"Bildschirmaufnahme"#, #"screenRecordings/screenshots"#),
        (#"screen recording"#, #"screenRecordings"#),
        (#"Bildschirmfotos letzte Woche"#, #"260706-260712 screenshots"#),
        (#"recording yesterday"#, #"260714 videos"#),
        (#"Live Fotos"#, #"live"#),
        (#"Favoriten 2025"#, #"250101-251231 favorites"#),
        (#"favourites"#, #"favorites"#),
        (#"panorama Italien"#, #"panoramas #italy ~ panoramas written"#),
        (#"Anna"#, #"@anna"#),
        (#"Anna am Strand"#, #"@anna "Strand""#),
        (#"Anna at the beach"#, #"@anna "beach""#),
        (#"Anna and Ben 2024"#, #"240101-241231 @anna @ben"#),
        (#"Anna und Ben"#, #"@anna @ben"#),
        (#"Anna oder Ben"#, #"@anna/ben"#),
        (#"Anna's birthday"#, #"@anna "birthday""#),
        (#"Annas Geburtstag"#, #"@anna "Geburtstag""#),
        (#"Anna Meier"#, #"@anna"#),
        (#"Lukaz"#, #"@lukas ~ "Lukaz""#),
        (#"May am Strand"#, #"240501-240531,250501-250531,260501-260531 "Strand" ~ @may "Strand""#),
        (#"May 2025"#, #"250501-250531 ~ 250101-251231 @may"#),
        (#"Rose"#, #"@rose ~ "Rose""#),
        (#"Anna im Schnee letzten Winter"#, #"251201-260228 @anna "Schnee""#),
        (#"Videos von Anna"#, #"videos @anna"#),
        (#"Sonnenuntergang in München"#, #"#munich "Sonnenuntergang" ~ written"#),
        (#"sunset in Munich"#, #"#munich "sunset" ~ written"#),
        (#"Munich im Sommer"#, #"240601-240831,250601-250831,260601-260831 #munich ~ 240601-240831,250601-250831,260601-260831 written"#),
        (#"Munchen"#, #"#munich ~ written"#),
        (#"Müncehn"#, #"#munich ~ "Müncehn""#),
        (#"Frankfurt"#, #"#frankfurt ~ written"#),
        (#"Nice"#, #"#nice ~ "Nice""#),
        (#"New York 2025"#, #"250101-251231 #newyork ~ 250101-251231 written"#),
        (#"Rom oder Strand"#, #"#rome "Strand" ~ written"#),
        (#"sommer in italy"#, #"240601-240831,250601-250831,260601-260831 #italy ~ 240601-240831,250601-250831,260601-260831 written"#),
        (#"Hund"#, #""Hund""#),
        (#"Hunde am Strand im Juni 2024"#, #"240601-240630 "Hunde am Strand""#),
        (#"dog on the beach"#, #""dog on the beach""#),
        (#"Kind mit rotem Fahrrad"#, #""Kind mit rotem Fahrrad""#),
        (#"Dampflok"#, #""Dampflok""#),
        (#"red car in Rome"#, #"#rome "red car" ~ written"#),
        (#"Sonnenuntergnag"#, #""Sonnenuntergnag""#),
        (#"Rechnung 12"#, #""Rechnung 12""#),
        (#"Rechnung Nr. 4711"#, #""Rechnung Nr. 4711""#),
        (#"IMG_1234"#, #""IMG_1234""#),
        (#"in der"#, #"-"#),
        (#"Fotos im"#, #"-"#),
        (#"all my photos"#, #"-"#),
        (#"Fotos von Anna in Rom im Mai"#, #"240501-240531,250501-250531,260501-260531 @anna #rome ~ 240501-240531,250501-250531,260501-260531 @anna written"#),
        (#"Anna Christmas 2025"#, #"251224-251226 @anna ~ 250101-251231 @anna "Christmas""#),
        (#"beach video last summer"#, #"250601-250831 videos "beach""#),
        (#"schwarzer Hund im Schnee"#, #""schwarzer Hund im Schnee""#),
        (#"Somm"#, #"240601-240831,250601-250831,260601-260831 ~ written"#),
        (#"Anna beach letzten Sommer"#, #"250601-250831 @anna "beach""#),
        (#"Hund last winter"#, #"251201-260228 "Hund""#),
        (#"Sonntag in Munich"#, #"wd1 #munich ~ wd1 written"#),
        (#"video vom Strand"#, #"videos "Strand""#),
        (#"Juli und August 2025"#, #"250701-250831"#),
        (#"Sonntag, 13. Juli 2025"#, #"250713 wd1"#),
        (#"photos from dec 2024"#, #"241201-241231"#),
        (#"Sep 2025"#, #"250901-250930"#),
        (#"in 2024"#, #"240101-241231"#),
        (#"Haus am See"#, #""Haus am See""#),
        (#"Anna und May 2025"#, #"250501-250531 @anna ~ 250101-251231 @anna @may"#),
        (#"Strand Italien 2025"#, #"250101-251231 #italy "Strand" ~ 250101-251231 written"#),
        (#"Frankfurt am Main"#, #"#frankfurt ~ written"#),
        (#"Blumen im Frühling"#, #"240301-240531,250301-250531,260301-260531 "Blumen""#),
        (#"Geburtstag gestern"#, #"260714 "Geburtstag""#),
    ]
}
