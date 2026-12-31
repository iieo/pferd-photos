import SwiftUI

/// Keeps the last map, so that opening the page again does not arrange everybody from the start. Only in memory.
final class PeopleMapCache {
    struct Key: Hashable {
        let network: PeopleNetwork
        let options: PeopleMapOptions
        /// Larger names need more room.
        let typeSize: DynamicTypeSize
    }

    static let shared = PeopleMapCache()
    private var last: (key: Key, layout: Task<PeopleLayout, any Error>)?

    func layout(_ key: Key) async throws -> PeopleLayout {
        if let last, last.key == key { return try await last.layout.value }
        last?.layout.cancel()
        let labels = PeopleLabels(UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(key.typeSize)))
        let layout = Task { try await PeopleLayout.make(key.network, key.options, labels) }
        last = (key, layout)
        return try await layout.value
    }

    /// Before anybody opens the map, so that it is there right away.
    func prepare(_ source: PeopleMapSource, _ typeSize: DynamicTypeSize) async {
        guard let network = try? await source.network(), !Task.isCancelled, !network.pairs.isEmpty else { return }
        _ = try? await layout(Key(network: network, options: .saved, typeSize: typeSize))
    }

    func forget() {
        last?.layout.cancel()
        last = nil
    }
}

extension PeopleMapOptions {
    enum SettingKey {
        static let closeness = "peopleMapCloseness"
        static let fewestShared = "peopleMapFewestShared"
        static let hidesLonely = "peopleMapHidesLonely"
        static let arrangement = "peopleMapArrangement"
    }

    /// As they were chosen on this device.
    static var saved: PeopleMapOptions {
        let (settings, usual) = (UserDefaults.standard, PeopleMapOptions())
        return PeopleMapOptions(
            closeness: settings.string(forKey: SettingKey.closeness).flatMap(Closeness.init) ?? usual.closeness,
            fewestShared: settings.object(forKey: SettingKey.fewestShared) as? Int ?? usual.fewestShared,
            hidesLonely: settings.object(forKey: SettingKey.hidesLonely) as? Bool ?? usual.hidesLonely,
            arrangement: settings.integer(forKey: SettingKey.arrangement))
    }
}
