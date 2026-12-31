import UIKit

/// The one place where the app uses color, because here it says who belongs together.
nonisolated enum PeopleMapColors {
    static let light = [0x2F6BB5, 0xA8690F, 0x37805A, 0x8A52A6, 0xB4503E, 0x21808C, 0x73761B, 0xB0467A]
    static let dark = [0x86B1EC, 0xE2B25C, 0x7FCBA3, 0xC79FE0, 0xF09A86, 0x6CC8D3, 0xC3C65F, 0xEC93BC]

    /// Small circles beyond the colors stay grey instead of sharing one with somebody else.
    static func ring(_ circle: Int?) -> UIColor {
        guard let circle, circle < light.count else { return Theme.uiMuted }
        return UIColor { color($0.userInterfaceStyle == .dark ? dark[circle] : light[circle]) }
    }

    private static func color(_ hex: Int) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}
