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
            let copiesKey = key + ".unreadableCopies"
            defaults.set((defaults.array(forKey: copiesKey) ?? []) + [saved], forKey: copiesKey)
        }
        defaults.set(data, forKey: key)
        return true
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
