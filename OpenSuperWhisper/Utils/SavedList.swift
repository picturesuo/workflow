import Foundation

/// The lists WorkFlow keeps as JSON in preferences. A version that cannot
/// read an entry, such as one a newer version wrote, still reads the others,
/// and the list is copied as it was before it is saved without that entry.
enum SavedList {
    /// The list, and whether every part of it could be read.
    static func read<List: Decodable>(_ type: List.Type, from data: Data?) -> (list: List?, isWhole: Bool) {
        guard let data, !data.isEmpty else { return (nil, true) }
        let losses = ReadingLosses()
        let decoder = JSONDecoder()
        decoder.userInfo[ReadingLosses.key] = losses
        let list = try? decoder.decode(type, from: data)
        return (list, list != nil && !losses.found)
    }

    /// Saves the list; false when it was left alone, because an empty list
    /// would have replaced one of which nothing can be read. `current` is
    /// what can be read of the saved list now.
    @discardableResult
    static func save<Stored: Decodable>(
        _ list: some Encodable & Collection,
        over type: Stored.Type,
        current: @autoclosure () -> some Collection,
        forKey key: String,
        in defaults: UserDefaults
    ) -> Bool {
        guard let data = try? JSONEncoder().encode(list) else { return false }
        // A saved value that is not even data cannot be read either.
        if let saved = defaults.object(forKey: key),
           !((saved as? Data).map { read(type, from: $0).isWhole } ?? false) {
            if list.isEmpty, current().isEmpty { return false }
            setAside(key, in: defaults)
        }
        defaults.set(data, forKey: key)
        return true
    }

    /// Copies a list as it is, before it is replaced or removed.
    static func setAside(_ key: String, in defaults: UserDefaults) {
        guard let saved = defaults.object(forKey: key) else { return }
        let copiesKey = SetAsideCopies.key(of: key)
        defaults.set((defaults.array(forKey: copiesKey) ?? []) + [saved], forKey: copiesKey)
    }
}

/// The entries of a JSON array that can be read, in order.
struct ReadableEntries<Element: Decodable>: Decodable {
    let values: [Element]

    init(from decoder: Decoder) throws {
        values = (decoder.readable { try [Entry](from: decoder) } ?? []).compactMap(\.value)
    }

    private struct Entry: Decodable {
        let value: Element?

        init(from decoder: Decoder) throws {
            value = decoder.readable { try Element(from: decoder) }
        }
    }
}

extension Decoder {
    /// Nil for a part that cannot be read, which `SavedList.read` then reports.
    func readable<Value>(_ read: () throws -> Value) -> Value? {
        do {
            return try read()
        } catch {
            (userInfo[ReadingLosses.key] as? ReadingLosses)?.found = true
            return nil
        }
    }
}

/// Used by one `SavedList.read` on one thread.
private final class ReadingLosses: @unchecked Sendable {
    static let key = CodingUserInfoKey(rawValue: "readingLosses")!
    var found = false
}

/// The copies `SavedList.save` set aside of some lists, as they were when
/// read. They hold every entry of the list, so also the ones the person
/// deletes from it later.
struct SetAsideCopies {
    private let defaults: UserDefaults
    private let copies: [String: [Any]]

    /// Nil while there is none.
    init?(of listKeys: [String], in defaults: UserDefaults) {
        self.defaults = defaults
        copies = listKeys.reduce(into: [:]) { found, key in
            found[key] = defaults.array(forKey: Self.key(of: key))
        }.filter { !$0.value.isEmpty }
        if copies.isEmpty { return nil }
    }

    static func key(of listKey: String) -> String { listKey + ".unreadableCopies" }

    /// The copies as one JSON file, under each list's name in preferences.
    func file() throws -> Data {
        try JSONSerialization.data(
            withJSONObject: copies.mapValues { $0.map(Self.json) },
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
    }

    private static func json(_ copy: Any) -> Any {
        guard let data = copy as? Data else {
            return JSONSerialization.isValidJSONObject([copy]) ? copy : String(describing: copy)
        }
        // A copy that is not JSON is kept as its text, or else its bytes.
        return (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed))
            ?? String(data: data, encoding: .utf8) ?? data.base64EncodedString()
    }

    /// Deletes these copies, and not one set aside since they were read.
    func delete() {
        for (listKey, shown) in copies {
            let key = Self.key(of: listKey)
            let later = Array((defaults.array(forKey: key) ?? []).dropFirst(shown.count))
            if later.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(later, forKey: key) }
        }
    }
}
