import Foundation

struct VocabularyEntry: Identifiable, Codable, Equatable {
    var id = UUID()
    var spoken: String
    var replacement: String
    var isEnabled = true
}

enum VocabularyStore {
    static let dataKey = "personalVocabularyData"
    static let maximumEntries = 500

    static func load() -> [VocabularyEntry] {
        let saved = SavedList.read(ReadableEntries<VocabularyEntry>.self, from: AppPreferences.shared.personalVocabularyData)
        return Array((saved.list?.values ?? []).prefix(maximumEntries))
    }

    static func save(_ entries: [VocabularyEntry]) {
        SavedList.save(
            Array(entries.prefix(maximumEntries)), over: ReadableEntries<VocabularyEntry>.self, current: load(),
            forKey: dataKey, in: .standard
        )
    }

    /// The list with the entry last, where the newest go; nil when it is
    /// full. An entry in use for the same spoken words goes: only one can
    /// apply, and cleanup would still be told to prefer the old spelling.
    static func adding(_ entry: VocabularyEntry, to entries: [VocabularyEntry]) -> [VocabularyEntry]? {
        let spoken = VocabularyRewriter.key(entry.spoken)
        var kept = entries
        kept.removeAll {
            VocabularyRewriter.key($0.spoken) == spoken
                && ($0.replacement == entry.replacement || (!spoken.isEmpty && $0.isEnabled))
        }
        return kept.count < maximumEntries ? kept + [entry] : nil
    }

    /// Adds one entry, chosen on Learn or found by a name lookup, and tells
    /// open editors to reload. False when Vocabulary is full.
    @discardableResult
    static func add(_ entry: VocabularyEntry) -> Bool {
        guard let entries = adding(entry, to: load()) else { return false }
        save(entries)
        NotificationCenter.default.post(name: .vocabularyDidChange, object: nil)
        return true
    }
}

/// Words deleted on the Words page, so Undo can put each back in its place.
struct DeletedWords {
    private var deletions: [(entry: VocabularyEntry, index: Int, twins: Set<UUID>)] = []

    /// The word Undo brings back next.
    var last: VocabularyEntry? { deletions.last?.entry }

    mutating func delete(_ id: UUID, from words: inout [VocabularyEntry]) {
        guard let index = words.firstIndex(where: { $0.id == id }) else { return }
        let entry = words.remove(at: index)
        deletions.append((entry, index, Self.inUse(like: entry, in: words)))
    }

    /// A word put in use for the same spoken words since the deletion stays
    /// the one in use, as when adding, so the deleted one comes back switched
    /// off. The page's switch and Heard as field can put two in use: a pair
    /// from before the deletion comes back as it was.
    mutating func undo(in words: inout [VocabularyEntry]) {
        guard words.count < VocabularyStore.maximumEntries,
              var (entry, index, twins) = deletions.popLast() else { return }
        if !Self.inUse(like: entry, in: words).isSubset(of: twins) { entry.isEnabled = false }
        words.insert(entry, at: min(index, words.count))
    }

    private static func inUse(like entry: VocabularyEntry, in words: [VocabularyEntry]) -> Set<UUID> {
        let spoken = VocabularyRewriter.key(entry.spoken)
        guard !spoken.isEmpty else { return [] }
        return Set(words.filter { $0.isEnabled && VocabularyRewriter.key($0.spoken) == spoken }.map(\.id))
    }
}

extension Notification.Name {
    /// Posted when Vocabulary changed outside its editor.
    static let vocabularyDidChange = Notification.Name("WorkFlowVocabularyDidChange")
}

enum VocabularyRewriter {
    /// Entries whose spoken words have the same key replace the same phrase.
    static func key(_ spoken: String) -> String {
        spoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func apply(_ text: String, entries: [VocabularyEntry]) -> String {
        let usable = entries
            .filter(\.isEnabled)
            .map { (spoken: $0.spoken.trimmingCharacters(in: .whitespacesAndNewlines), replacement: $0.replacement.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.spoken.isEmpty && !$0.replacement.isEmpty }

        guard !usable.isEmpty else { return text }
        let alternatives = usable
            .sorted {
                if $0.spoken.count == $1.spoken.count {
                    return $0.spoken.localizedCaseInsensitiveCompare($1.spoken) == .orderedAscending
                }
                return $0.spoken.count > $1.spoken.count
            }
            .map { NSRegularExpression.escapedPattern(for: $0.spoken) }
        let pattern = "(?<![\\p{L}\\p{N}])(?:\(alternatives.joined(separator: "|")))(?![\\p{L}\\p{N}])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }

        let lookup = Dictionary(usable.map { (key($0.spoken), $0.replacement) }, uniquingKeysWith: { _, newest in newest })
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        var result = text
        for match in matches.reversed() {
            let matched = nsText.substring(with: match.range).lowercased()
            guard let replacement = lookup[matched],
                  let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: replacement)
        }
        return result
    }
}

/// The spellings Vocabulary asks for, as cleanup and the recognizer receive
/// them: each enabled entry's "Write as" text, newest entry first, without
/// repeats. Entries are appended as they are added, so the newest is last in
/// the store.
enum VocabularyTerms {
    /// At most this many spellings reach the cleanup prompt or the
    /// recognizer. A longer list makes every cleanup request larger, and a
    /// larger list of terms gives the recognizer more words it could put in
    /// place of one heard correctly.
    static let limit = 50
    /// Longer spellings are cut to this many characters.
    static let maximumLength = 80

    /// At most this many "Heard as" phrases are kept for one spelling.
    static let maximumHeardAs = 5

    struct Term: Equatable {
        /// The spelling to write.
        let text: String
        /// The "Heard as" words of every enabled entry with this spelling,
        /// newest first, leaving out those that differ from the spelling
        /// only in letter case.
        let heardAs: [String]
    }

    static func preferred(_ entries: [VocabularyEntry], limit: Int = limit) -> [Term] {
        var order: [String] = []
        var texts: [String: String] = [:]
        var heard: [String: [String]] = [:]
        for entry in entries.reversed() where entry.isEnabled {
            let text = clean(entry.replacement)
            guard !text.isEmpty else { continue }
            let key = text.lowercased()
            if texts[key] == nil {
                guard order.count < limit else { continue }
                order.append(key)
                texts[key] = text
                heard[key] = []
            }
            let spoken = clean(entry.spoken)
            if !spoken.isEmpty, spoken.caseInsensitiveCompare(text) != .orderedSame,
               heard[key]!.count < maximumHeardAs,
               !heard[key]!.contains(where: { $0.caseInsensitiveCompare(spoken) == .orderedSame }) {
                heard[key]!.append(spoken)
            }
        }
        return order.map { Term(text: texts[$0]!, heardAs: heard[$0]!) }
    }

    private static func clean(_ value: String) -> String {
        String(
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(maximumLength)
        )
    }
}
