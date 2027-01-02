import Foundation

/// A saved filter taken out of use, whole, so Bring back returns the same
/// one. Its waiting suggestions and what Auto learned stay where they are,
/// under its id, unused until then.
struct RemovedFilter: Codable, Equatable, Identifiable {
    let filter: CustomCleanupFilter
    /// Its place among the filters saved when it was removed.
    var index: Int
    let wasPicked: Bool

    var id: UUID { filter.id }
}

enum RemovedFilterStore {
    static let dataKey = "removedCustomCleanupFiltersData"

    static func load(from defaults: UserDefaults = .standard) -> [RemovedFilter] {
        SavedList.read(ReadableEntries<RemovedFilter>.self, from: defaults.data(forKey: dataKey)).list?.values ?? []
    }

    /// Moves a saved filter here. It is saved here before it leaves the
    /// other list, so stopping in between never loses it.
    static func remove(id: UUID, in defaults: UserDefaults = .standard) {
        let filters = CustomCleanupFilterStore.load(from: defaults)
        guard let index = filters.firstIndex(where: { $0.id == id }) else { return }
        let removed = RemovedFilter(
            filter: filters[index], index: index,
            wasPicked: defaults.string(forKey: CustomCleanupFilterStore.selectedIDKey) == id.uuidString
        )
        guard save(load(from: defaults).filter { $0.id != id } + [removed], in: defaults) else { return }
        CustomCleanupFilterStore.save(filters.filter { $0.id != id }, to: defaults)
    }

    /// Puts it back as it was, or throws and changes nothing, such as when
    /// another filter took its name.
    static func bringBack(id: UUID, in defaults: UserDefaults = .standard) throws {
        var removed = load(from: defaults)
        guard let at = removed.firstIndex(where: { $0.id == id }) else { return }
        let entry = removed.remove(at: at)
        // The ones removed after it counted their places without it.
        var place = entry.index
        for later in removed.indices[at...] {
            if removed[later].index < place { place -= 1 } else { removed[later].index += 1 }
        }
        var filters = CustomCleanupFilterStore.load(from: defaults)
        if !filters.contains(where: { $0.id == id }) {
            filters.insert(try CustomCleanupFilterStore.validate(entry.filter, existing: filters), at: min(place, filters.count))
            CustomCleanupFilterStore.save(filters, to: defaults)
            // It was the filter in use, and none was picked since.
            if entry.wasPicked, (defaults.string(forKey: CustomCleanupFilterStore.selectedIDKey) ?? "").isEmpty,
               defaults.string(forKey: CustomCleanupFilterStore.modeKey) == entry.filter.baseMode.rawValue {
                defaults.set(id.uuidString, forKey: CustomCleanupFilterStore.selectedIDKey)
            }
        }
        save(removed, in: defaults)
    }

    @discardableResult
    private static func save(_ removed: [RemovedFilter], in defaults: UserDefaults) -> Bool {
        SavedList.save(removed, over: ReadableEntries<RemovedFilter>.self, current: load(from: defaults), forKey: dataKey, in: defaults)
    }
}
