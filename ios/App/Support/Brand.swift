import UIKit

/// What a white-label build sets in Config/Brand.xcconfig. Everything that is empty or makes no sense is left out.
nonisolated enum Brand {
    static let name = text("CFBundleDisplayName") ?? ""
    static let source = link("AppSourceURL")
    static let imprint = link("AppImprintURL")
    static let privacy = link("AppPrivacyURL")
    static let light = text("AppColor").flatMap(color)
    static let dark = text("AppColorDark").flatMap(color) ?? light

    static func text(_ key: String) -> String? {
        guard let text = Bundle.main.object(forInfoDictionaryKey: key) as? String, !text.isEmpty else { return nil }
        return text
    }

    private static func link(_ key: String) -> URL? { text(key).flatMap(URL.init(string:)).flatMap { $0.scheme == "https" && $0.host() != nil ? $0 : nil } }

    /// Six digits as on the web, without "#".
    static func color(_ text: String) -> Int? { text.count == 6 ? Int(text, radix: 16) : nil }

    /// Contrast between two colors, from 1 to 21, as WCAG defines it.
    static func contrast(_ one: Int, _ other: Int) -> Double {
        func light(_ color: Int) -> Double {
            func part(_ shift: Int) -> Double {
                let value = Double((color >> shift) & 0xFF) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * part(16) + 0.7152 * part(8) + 0.0722 * part(0)
        }
        let (first, second) = (light(one), light(other))
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    /// White or black, whatever is easier to read on it. One of both always reaches 4.5.
    static func text(on color: Int) -> Int { contrast(color, 0xFFFFFF) >= 4.5 ? 0xFFFFFF : 0 }
}

nonisolated extension Bundle {
    var appVersion: String { object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
}
