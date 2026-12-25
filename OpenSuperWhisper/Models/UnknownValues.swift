import Foundation
import GRDB

/// Reads a History row that holds a value this version does not know, such as
/// one a newer WorkFlow wrote, by standing in a known value for just that
/// column. The stored value is left as it is.
enum UnknownValues {
    struct Column {
        fileprivate let isKnown: (String) -> Bool
        fileprivate let standIn: String?

        init<T: RawRepresentable>(_: T.Type, else standIn: String? = nil) where T.RawValue == String {
            isKnown = { T(rawValue: $0) != nil }
            self.standIn = standIn
        }

        init<T: Decodable>(json _: T.Type, else standIn: String? = nil) {
            isKnown = { (try? JSONDecoder().decode(T.self, from: Data($0.utf8))) != nil }
            self.standIn = standIn
        }
    }

    static func decode<T: FetchableRecord & Decodable>(_ type: T.Type, from row: Row, _ columns: [String: Column]) throws -> T {
        do {
            return try FetchableRecordDecoder().decode(type, from: row)
        } catch {
            var values = Dictionary(uniqueKeysWithValues: row.map { ($0.0, $0.1 as (any DatabaseValueConvertible)?) })
            for (name, column) in columns {
                guard let value = row[name] as DatabaseValue?, !value.isNull else { continue }
                if String.fromDatabaseValue(value).map(column.isKnown) != true {
                    values[name] = .some(column.standIn)
                }
            }
            return try FetchableRecordDecoder().decode(type, from: Row(values))
        }
    }
}
