import Photos
import UIKit

final class PhotoCell: UICollectionViewCell {
    static let reuseID = "photo"

    private let imageView = UIImageView()
    private let duration = PaddedLabel()
    private let heart = UIImageView(image: UIImage(systemName: "heart.fill"))
    private let check = UIImageView()
    private let unsavedSign = UIImageView(image: UIImage(systemName: "arrow.up.circle"))
    private let stackSign = UIImageView(image: UIImage(systemName: "square.fill.on.square.fill"))
    private var itemID: String?
    private var request: PHImageRequestID?
    private var loading: Task<Void, Never>?
    private var label = ""

    var isUnsaved = false {
        didSet {
            unsavedSign.isHidden = !isUnsaved || showsSelection
            accessibilityLabel = isUnsaved ? "\(label), \(String(localized: "Noch nicht gesichert"))" : label
        }
    }

    var showsSelection = false { didSet { updateSelection() } }
    override var isSelected: Bool { didSet { updateSelection() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.clipsToBounds = true
        contentView.backgroundColor = Theme.uiPale
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.accessibilityIgnoresInvertColors = true
        heart.tintColor = .white
        heart.layer.shadowOpacity = 0.7
        heart.layer.shadowRadius = 2
        heart.layer.shadowOffset = .zero
        check.contentMode = .scaleAspectFit
        unsavedSign.contentMode = .scaleAspectFit
        unsavedSign.tintColor = .white
        unsavedSign.layer.shadowOpacity = 0.7
        unsavedSign.layer.shadowRadius = 2
        unsavedSign.layer.shadowOffset = .zero
        unsavedSign.isHidden = true
        stackSign.contentMode = .scaleAspectFit
        stackSign.tintColor = .white
        stackSign.layer.shadowOpacity = 0.7
        stackSign.layer.shadowRadius = 2
        stackSign.layer.shadowOffset = .zero

        for view in [imageView, duration, heart, stackSign, unsavedSign, check] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            duration.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            duration.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            heart.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 6),
            heart.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
            heart.widthAnchor.constraint(equalToConstant: 15),
            heart.heightAnchor.constraint(equalToConstant: 14),
            unsavedSign.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -6),
            unsavedSign.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            unsavedSign.widthAnchor.constraint(equalToConstant: 15),
            unsavedSign.heightAnchor.constraint(equalToConstant: 15),
            stackSign.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 6),
            stackSign.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            stackSign.widthAnchor.constraint(equalToConstant: 15),
            stackSign.heightAnchor.constraint(equalToConstant: 15),
            check.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -6),
            check.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            check.widthAnchor.constraint(equalToConstant: 24),
            check.heightAnchor.constraint(equalToConstant: 24),
        ])
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelRequest()
        itemID = nil
        imageView.image = nil
    }

    func configure(_ item: PhotoItem, images: PHCachingImageManager, pixels: CGSize, options: PHImageRequestOptions, showsBadges: Bool, isStack: Bool) {
        let isSamePhoto = itemID == item.id
        itemID = item.id
        duration.isHidden = !item.isVideo || !showsBadges
        duration.text = item.isVideo ? DateText.duration(item.duration) : nil
        heart.isHidden = !item.isFavorite || !showsBadges
        stackSign.isHidden = !isStack || !showsBadges
        label = DateText.accessibilityLabel(for: item)
        if isStack { label += ", " + String(localized: "Stapel") }
        accessibilityLabel = label

        if isSamePhoto, item.backup != nil, loading != nil { return }
        cancelRequest()
        if !isSamePhoto { imageView.image = nil }
        switch item {
        case .device(let asset):
            request = images.requestImage(for: asset, targetSize: pixels, contentMode: .aspectFill, options: options) { [weak self] image, _ in
                guard let self, let image, self.itemID == asset.localIdentifier else { return }
                self.imageView.image = image
            }
        case .backup(let photo):
            if imageView.image == nil { imageView.image = BackupMedia.blurred(photo) }
            loading = Task { [weak self] in
                let image = await BackupMedia.image(for: photo, pixels: max(pixels.width, pixels.height))
                guard !Task.isCancelled, let self, self.itemID == item.id, let image else { return }
                self.imageView.image = image
            }
        }
    }

    private func cancelRequest() {
        if let request { PHImageManager.default().cancelImageRequest(request) }
        request = nil
        loading?.cancel()
        loading = nil
    }

    private func updateSelection() {
        accessibilityTraits = showsSelection && isSelected ? [.button, .image, .selected] : [.button, .image]
        check.isHidden = !showsSelection
        unsavedSign.isHidden = !isUnsaved || showsSelection
        guard showsSelection else {
            imageView.alpha = 1
            return
        }
        let size = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        if isSelected {
            let colors = UIImage.SymbolConfiguration(paletteColors: [Theme.uiBackground, Theme.uiInk])
            check.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: size.applying(colors))
        } else {
            check.image = UIImage(systemName: "circle", withConfiguration: size)?.withTintColor(.white, renderingMode: .alwaysOriginal)
        }
        check.layer.shadowOpacity = isSelected ? 0 : 0.6
        check.layer.shadowRadius = 2
        check.layer.shadowOffset = .zero
        imageView.alpha = isSelected ? 0.6 : 1
    }
}

private final class PaddedLabel: UILabel {
    private let padding = UIEdgeInsets(top: 1, left: 6, bottom: 2, right: 6)

    override init(frame: CGRect) {
        super.init(frame: frame)
        font = .brand(12, weight: .semibold, style: .caption1, maximum: 18)
        adjustsFontForContentSizeCategory = true
        textColor = .white
        backgroundColor = UIColor(red: 0.06, green: 0.07, blue: 0.08, alpha: 0.75)
        layer.cornerRadius = 9
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + padding.left + padding.right, height: size.height + padding.top + padding.bottom)
    }

    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: padding)) }
}

final class SectionHeader: UICollectionReusableView {
    static let reuseID = "header"

    private let label = UILabel()
    private let button = UIButton(type: .custom)
    private var onToggle: (() -> Void)?
    private var labelCenter: NSLayoutConstraint?
    var spaceAbove: CGFloat = 0 { didSet { labelCenter?.constant = spaceAbove / 2 } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.adjustsFontForContentSizeCategory = true
        label.accessibilityTraits = .header
        label.numberOfLines = 1
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.6
        button.addAction(UIAction { [weak self] _ in self?.onToggle?() }, for: .primaryActionTriggered)
        let labelCenter = label.centerYAnchor.constraint(equalTo: centerYAnchor)
        self.labelCenter = labelCenter
        for view in [label, button] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            labelCenter,
            label.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -8),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            button.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: 44),
            button.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    func configure(title: String, shown: String, detail: String, isSelected: Bool, spaceAbove: CGFloat, onToggle: @escaping () -> Void) {
        self.spaceAbove = spaceAbove
        self.onToggle = onToggle
        let text = NSMutableAttributedString(string: shown, attributes: [
            .font: UIFont.brand(16, weight: .semibold, style: .headline), .foregroundColor: Theme.uiInk,
        ])
        text.append(NSAttributedString(string: "  " + detail, attributes: [
            .font: UIFont.brand(16, weight: .regular, style: .headline), .foregroundColor: Theme.uiMuted,
        ]))
        label.attributedText = text
        label.accessibilityLabel = "\(title), \(detail)"
        setSelected(isSelected, title: title)
    }

    func setSelected(_ isSelected: Bool, title: String) {
        let size = UIImage.SymbolConfiguration(pointSize: 21, weight: isSelected ? .semibold : .regular)
        button.setImage(UIImage(systemName: isSelected ? "checkmark.circle.fill" : "circle", withConfiguration: size), for: .normal)
        button.tintColor = isSelected ? Theme.uiInk : Theme.uiMuted
        button.accessibilityLabel = isSelected
            ? String(localized: "\(title) abwählen") : String(localized: "\(title) auswählen")
    }
}
