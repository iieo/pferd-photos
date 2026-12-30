import SwiftUI

/// The named weights inside the variable font file. "96ptExtraBold" is part of the family's PostScript name.
nonisolated enum BrandFont {
    static func name(_ weight: Font.Weight) -> String {
        let instance = switch weight {
        case .medium: "Medium"
        case .semibold: "SemiBold"
        case .bold: "Bold"
        default: "Regular"
        }
        return "BricolageGrotesque-96ptExtraBold_\(instance)"
    }
}

extension Font {
    static func brand(_ size: CGFloat, _ weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .body) -> Font {
        .custom(BrandFont.name(weight), size: size, relativeTo: style)
    }
}
