/// The backup stores one file per name. A photo on this device can consist of several files, the
/// visible one carries the name of the photo and the others a name derived from it.
nonisolated enum AssetPart: String, CaseIterable, Sendable {
    /// The moving half of a Live Photo.
    case video
    /// What the camera took, if the photo was edited later.
    case original
    case originalVideo
    /// The raw file next to a JPEG or HEIC.
    case raw

    func name(of photo: String) -> String { "\(photo)#\(rawValue)" }
    static func isPart(_ name: String) -> Bool { name.contains("#") }
    static func photo(of name: String) -> String { String(name.prefix { $0 != "#" }) }
    static func part(of name: String) -> AssetPart? { AssetPart(rawValue: String(name.drop { $0 != "#" }.dropFirst())) }
    var isMovingHalf: Bool { self == .video || self == .originalVideo }
}
