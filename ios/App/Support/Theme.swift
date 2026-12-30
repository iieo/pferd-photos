import SwiftUI
import UIKit

// Nonisolated because SwiftUI also resolves dynamic colors off the main thread.
nonisolated enum Theme {
    static let uiInk = dynamic(0x16181D, 0xF3F4F6)
    static let uiMuted = dynamic(0x5A606B, 0xA6ACB8)
    static let uiBackground = dynamic(0xFFFFFF, 0x0E0F12)
    static let uiPale = dynamic(0xF1F2F4, 0x24262C)

    static let ink = Color(uiColor: uiInk)
    static let muted = Color(uiColor: uiMuted)
    static let background = Color(uiColor: uiBackground)
    static let pale = Color(uiColor: uiPale)
    static let line = Color(uiColor: dynamic(0xE3E5E9, 0x2C2F36))
    static let sheet = Color(uiColor: dynamic(0xFFFFFF, 0x17181C))
    /// Under the white knob of a switch, so it stays dark enough in both appearances.
    static let accent = Color(uiColor: dynamic(switchColor(Brand.light) ?? 0x17181C, switchColor(Brand.dark) ?? 0x7C808A))
    /// The one strong area on a screen, usually its main button.
    static let button = Color(uiColor: dynamic(Brand.light ?? 0x16181D, Brand.dark ?? 0xF3F4F6))
    static let onButton = Color(uiColor: dynamic(Brand.light.map(Brand.text(on:)) ?? 0xFFFFFF, Brand.dark.map(Brand.text(on:)) ?? 0x0E0F12))
    static let danger = Color(uiColor: dynamic(0xB3261E, 0xFF8F85))

    private static func switchColor(_ color: Int?) -> Int? { color.flatMap { Brand.contrast($0, 0xFFFFFF) >= 3 ? $0 : nil } }

    private static func dynamic(_ light: Int, _ dark: Int) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) }
    }
}

private nonisolated extension UIColor {
    convenience init(hex: Int) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1)
    }
}

extension UIFont {
    static func brand(_ size: CGFloat, weight: UIFont.Weight, style: UIFont.TextStyle, maximum: CGFloat? = nil) -> UIFont {
        let font = UIFont(name: BrandFont.name(weight == .semibold ? .semibold : .regular), size: size) ?? .systemFont(ofSize: size, weight: weight)
        let metrics = UIFontMetrics(forTextStyle: style)
        guard let maximum else { return metrics.scaledFont(for: font) }
        return metrics.scaledFont(for: font, maximumPointSize: maximum)
    }
}
