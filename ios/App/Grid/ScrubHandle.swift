import UIKit

/// The handle on the right edge that jumps through time.
final class ScrubHandle: UIControl {
    private let label = UILabel()
    private let icon = UIImageView(image: UIImage(systemName: "chevron.up.chevron.down"))
    var onStep: ((_ towardsPast: Bool) -> Void)?

    var text = "" {
        didSet {
            guard text != oldValue else { return }
            label.text = text
            accessibilityValue = text
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Theme.uiInk
        layer.cornerRadius = 24
        layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        label.font = .brand(16, weight: .semibold, style: .headline, maximum: 26)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Theme.uiBackground
        icon.tintColor = Theme.uiBackground
        icon.preferredSymbolConfiguration = .init(pointSize: 13, weight: .semibold)
        let stack = UIStackView(arrangedSubviews: [label, icon])
        stack.spacing = 8
        stack.alignment = .center
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 48),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = String(localized: "Durch die Zeit springen")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    override func accessibilityIncrement() { onStep?(false) }
    override func accessibilityDecrement() { onStep?(true) }
}
