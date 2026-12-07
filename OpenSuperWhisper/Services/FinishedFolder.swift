import CoreServices
import CryptoKit
import Foundation

// The Finished folder: one folder the person saves finished work into. New
// or changed files there are read and matched against History on this Mac;
// Learn then teaches from all of them at once. Files are never copied and
// their text is never saved: for each checked file only a stamp is kept (its
// path in the folder, date, size and a short digest of its text), so an
// unchanged file is not read or offered again.

/// The Finished folder's saved choices.
enum FinishedFolderSettings {
    static let bookmarkKey = "finishedFolderBookmark"
    /// Off: a badge, and Learn waits for a click. On: Learn runs by itself
    /// once the folder has been quiet.
    static let learnAutomaticallyKey = "finishedFolderLearnAutomatically"
    static let suggestAutoWordsKey = "finishedFolderSuggestAutoWords"
    static let stampsKey = "finishedFolderStamps"
    /// Stamps of files that matched no dictation, so they are not read and
    /// aligned again until they change.
    static let unmatchedStampsKey = "finishedFolderUnmatchedStamps"
    /// Dictations each saved filter matched in learned finished files, by
    /// filter id, newest last; what suggested Auto words are drawn from.
    static let matchedDictationsKey = "finishedFolderMatchedDictations"
    static let dismissedAutoWordsKey = "finishedFolderDismissedAutoWords"

    static let maximumMatchedPerFilter = 300

    static func learnsAutomatically(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: learnAutomaticallyKey)
    }

    static func suggestsAutoWords(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: suggestAutoWordsKey) as? Bool ?? true
    }

    static func stamps(in defaults: UserDefaults, key: String = stampsKey) -> [String: FinishedFileStamp] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: FinishedFileStamp].self, from: data)) ?? [:]
    }

    static func saveStamps(_ stamps: [String: FinishedFileStamp], in defaults: UserDefaults, key: String = stampsKey) {
        defaults.set(try? JSONEncoder().encode(stamps), forKey: key)
    }

    static func matchedDictations(in defaults: UserDefaults) -> [UUID: [UUID]] {
        let raw = defaults.dictionary(forKey: matchedDictationsKey) as? [String: [String]] ?? [:]
        var result: [UUID: [UUID]] = [:]
        for (key, values) in raw {
            guard let filter = UUID(uuidString: key) else { continue }
            result[filter] = values.compactMap(UUID.init(uuidString:))
        }
        return result
    }

    /// Adds dictations a filter matched, keeping the newest few hundred.
    static func recordMatched(_ matched: [UUID: [UUID]], in defaults: UserDefaults) {
        var all = matchedDictations(in: defaults)
        for (filter, ids) in matched {
            var list = (all[filter] ?? []).filter { !ids.contains($0) } + ids
            if list.count > maximumMatchedPerFilter { list.removeFirst(list.count - maximumMatchedPerFilter) }
            all[filter] = list
        }
        defaults.set(
            Dictionary(uniqueKeysWithValues: all.map { ($0.key.uuidString, $0.value.map(\.uuidString)) }),
            forKey: matchedDictationsKey
        )
    }

    static func dismissedAutoWords(in defaults: UserDefaults) -> [UUID: Set<String>] {
        let raw = defaults.dictionary(forKey: dismissedAutoWordsKey) as? [String: [String]] ?? [:]
        var result: [UUID: Set<String>] = [:]
        for (key, words) in raw {
            if let filter = UUID(uuidString: key) { result[filter] = Set(words) }
        }
        return result
    }

    static func dismissAutoWord(_ word: String, for filter: UUID, in defaults: UserDefaults) {
        var raw = defaults.dictionary(forKey: dismissedAutoWordsKey) as? [String: [String]] ?? [:]
        let key = FilterTriggers.key(word)
        var words = raw[filter.uuidString] ?? []
        if !words.contains(key) { words.append(key) }
        raw[filter.uuidString] = words
        defaults.set(raw, forKey: dismissedAutoWordsKey)
    }
}

/// What was learned from a file: enough to tell whether it changed since.
struct FinishedFileStamp: Codable, Equatable, Sendable {
    var modified: Date
    var size: Int
    /// A digest of the file's text, so saving a file without changing its
    /// words does not offer it again.
    var digest: String
}

/// One supported file in the folder, as found by a scan.
struct FinishedFile: Equatable, Sendable, Identifiable {
    let url: URL
    /// The path below the folder; the stamp's key.
    let relativePath: String
    let modified: Date
    let size: Int

    var id: String { relativePath }
    var name: String { url.lastPathComponent }

    func stamp(digest: String) -> FinishedFileStamp {
        FinishedFileStamp(modified: modified, size: size, digest: digest)
    }

    func isUnchanged(since stamp: FinishedFileStamp?) -> Bool {
        guard let stamp else { return false }
        return stamp.size == size && abs(stamp.modified.timeIntervalSince(modified)) < 0.001
    }
}

enum FinishedFolderScanner {
    /// At most this many files are considered, the most recently changed.
    static let maximumFiles = 200
    static let maximumDepth = 3

    /// The folder's supported documents, newest first. Hidden files,
    /// packages' insides, editors' lock files and deep folders are skipped.
    static func scan(_ folder: URL) throws -> [FinishedFile] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey, .isDirectoryKey]
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { throw CocoaError(.fileReadNoSuchFile) }
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        var files: [FinishedFile] = []
        for case let url as URL in enumerator {
            if enumerator.level > maximumDepth { enumerator.skipDescendants(); continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            // Word and other editors write "~$name" lock files beside an open document.
            guard !url.lastPathComponent.hasPrefix("~$"), DocumentTextExtractor.isSupported(url) else { continue }
            let size = values.fileSize ?? 0
            guard size > 0, size <= DocumentTextExtractor.maximumFileBytes else { continue }
            let parts = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            let relative = parts.count > base.count && Array(parts.prefix(base.count)) == base
                ? parts.dropFirst(base.count).joined(separator: "/")
                : url.lastPathComponent
            files.append(FinishedFile(url: url, relativePath: relative, modified: values.contentModificationDate ?? .distantPast, size: size))
        }
        return Array(newestFirst(files).prefix(maximumFiles))
    }

    /// Newest first; files saved in the same instant go by path, so the
    /// order never depends on the scan.
    static func newestFirst(_ files: [FinishedFile]) -> [FinishedFile] {
        files.sorted { ($0.modified, $1.relativePath) > ($1.modified, $0.relativePath) }
    }

    /// Whether a change at this path can alter what a scan finds: a supported
    /// document, or a folder that may hold some. Hidden files such as
    /// .DS_Store, lock files and other files are ignored.
    static func mayMatter(_ path: String, below folder: URL) -> Bool {
        let url = URL(fileURLWithPath: path)
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let parts = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let inside = parts.count > base.count && Array(parts.prefix(base.count)) == base ? Array(parts.dropFirst(base.count)) : []
        if inside.contains(where: { $0.hasPrefix(".") }) || url.lastPathComponent.hasPrefix("~$") { return false }
        if DocumentTextExtractor.isSupported(url) { return true }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        // A path that is gone may have been a folder of documents.
        return !exists || isDirectory.boolValue
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// A finished file's text, held in memory only while it is pending.
struct FinishedDocument: Equatable, Sendable {
    let file: FinishedFile
    let text: String
}

/// Several finished files matched against History as one: each dictation
/// belongs to the newest file that contains it, so when the same dictation
/// was finished twice, the newer edits are the ones learned.
struct FinishedFolderMatch: Equatable {
    struct FileResult: Equatable, Sendable {
        /// Dictations this file teaches.
        var dictations = 0
        /// Dictations this file also contains that a newer file teaches.
        var supersededDictations = 0
        /// Matched edits from this file's dictations.
        var edits = 0
    }

    var alignment = CorrectionAlignment()
    var files: [String: FileResult] = [:]
    /// Each file's own alignment, before files are joined, so a later match
    /// can reuse it for a file that did not change.
    var fileAlignments: [String: CorrectionAlignment] = [:]
    /// Each matched dictation and the file that teaches it.
    var owners: [UUID: String] = [:]

    var matchedDictations: Int { owners.count }

    /// - Parameter aligned: alignments of unchanged files against the same
    ///   History, used instead of aligning those files again.
    static func match(
        _ documents: [FinishedDocument], candidates: [CorrectionCandidate], aligned: [String: CorrectionAlignment] = [:]
    ) -> FinishedFolderMatch {
        var result = FinishedFolderMatch()
        var offset = 0
        let byPath = Dictionary(documents.map { ($0.file.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        for file in FinishedFolderScanner.newestFirst(documents.map(\.file)) {
            guard let document = byPath[file.relativePath] else { continue }
            let alignment = aligned[file.relativePath] ?? CorrectionAligner.align(document: document.text, candidates: candidates)
            result.fileAlignments[file.relativePath] = alignment
            let found = alignment.matchedDictations
            let superseded = found.filter { result.owners[$0] != nil }
            let owned = found.subtracting(superseded)
            for id in owned { result.owners[id] = file.relativePath }

            // Joined end to end, newest first; positions shift past every
            // earlier file so edits keep one order across all of them.
            let passages = alignment.passages.filter { owned.contains($0.candidateID) }.map { $0.shifted(by: offset) }
            result.alignment.passages += passages
            result.alignment.exclusions += alignment.exclusions
                .filter { owned.contains($0.candidateID) }
                .map { $0.shifted(by: offset) }
            result.alignment.ambiguousRegions += alignment.ambiguousRegions
            result.alignment.nearMisses += alignment.nearMisses
            result.alignment.repeatedPassages += alignment.repeatedPassages
            result.files[file.relativePath] = FileResult(
                dictations: owned.count,
                supersededDictations: superseded.count,
                edits: passages.reduce(0) { $0 + $1.edits.count }
            )
            // Token positions never exceed the character count.
            offset += min(document.text.count, CorrectionAligner.maximumDocumentLength) + 1
        }
        return result
    }
}

extension FinishedFolderMatch {
    /// Changes whenever a dictation is added, removed or its text changes,
    /// so an alignment is reused only against the same History.
    static func historySignature(_ candidates: [CorrectionCandidate]) -> Int {
        var hasher = Hasher()
        for candidate in candidates {
            hasher.combine(candidate.id)
            hasher.combine(candidate.emitted)
            hasher.combine(candidate.cleanupInput)
        }
        return hasher.finalize()
    }
}

extension CorrectionAlignment.Passage {
    func shifted(by offset: Int) -> CorrectionAlignment.Passage {
        var value = CorrectionAlignment.Passage(
            candidateID: candidateID, isLegacy: isLegacy, provenance: provenance,
            documentTokens: (documentTokens.lowerBound + offset)..<(documentTokens.upperBound + offset),
            matchedWords: matchedWords, similarity: similarity, edits: edits.map { $0.shifted(by: offset) }
        )
        value.isAmbiguous = isAmbiguous
        return value
    }
}

extension CorrectionEdit {
    func shifted(by offset: Int) -> CorrectionEdit {
        CorrectionEdit(
            number: number, candidateID: candidateID, emitted: emitted, final: final, before: before, after: after,
            origin: origin, isLegacy: isLegacy, cleanupInput: cleanupInput, documentPosition: documentPosition + offset
        )
    }
}

extension CorrectionExclusion {
    func shifted(by offset: Int) -> CorrectionExclusion {
        CorrectionExclusion(
            candidateID: candidateID, emitted: emitted, final: final, before: before, after: after,
            documentPosition: documentPosition + offset, reason: reason
        )
    }
}

/// A word offered as an Auto phrase for a saved filter.
struct AutoWordSuggestion: Equatable, Hashable, Sendable, Identifiable {
    let filterID: UUID
    let filterName: String
    let word: String
    /// Matched dictations of the filter that use the word, and how many
    /// matched dictations the filter has.
    let inFilter: Int
    let filterDictations: Int
    /// The share of all other History that uses the word.
    let elsewhereShare: Double

    var id: String { filterID.uuidString + "|" + word }
}

/// Finds words a saved filter's matched dictations use far more often than
/// the rest of History. Everything is counted on this Mac; a word becomes an
/// Auto phrase only when the person adds it.
enum AutoWordSuggester {
    static let minimumFilterDictations = 3
    static let minimumUses = 2
    /// The word must appear in at least this share of the filter's dictations.
    static let minimumShare = 0.2
    /// And be this many times as common there as in the rest of History.
    static let minimumRatio = 4.0
    static let maximumPerFilter = 3
    static let minimumLetters = 4

    static func suggestions(
        filters: [CustomCleanupFilter],
        matched: [UUID: [UUID]],
        history: [CorrectionCandidate],
        dismissed: [UUID: Set<String>]
    ) -> [AutoWordSuggestion] {
        guard !history.isEmpty else { return [] }
        // Auto matches trigger phrases against the transcript before cleanup,
        // so words are counted there; each dictation counts a word once.
        var wordsByID: [UUID: Set<String>] = [:]
        var everywhere: [String: Int] = [:]
        for candidate in history {
            let words = Set(FilterTriggers.words(heard(candidate)).filter(isEligible))
            wordsByID[candidate.id] = words
            for word in words { everywhere[word, default: 0] += 1 }
        }
        let heardByID = Dictionary(history.map { ($0.id, heard($0)) }, uniquingKeysWith: { first, _ in first })
        let taken = Set(filters.flatMap(\.triggers).map(FilterTriggers.key))

        var result: [AutoWordSuggestion] = []
        for filter in filters {
            let open = FilterTriggers.maximumCount - filter.triggers.count
            guard open > 0 else { continue }
            let ids = Array(Set(matched[filter.id] ?? [])).filter { wordsByID[$0] != nil }
            guard ids.count >= minimumFilterDictations else { continue }
            var inFilter: [String: Int] = [:]
            for id in ids { for word in wordsByID[id] ?? [] { inFilter[word, default: 0] += 1 } }
            let rest = history.count - ids.count
            let skip = taken.union(dismissed[filter.id] ?? [])
            var ranked: [(AutoWordSuggestion, Double)] = []
            for (word, uses) in inFilter where uses >= minimumUses && !skip.contains(word) {
                let share = Double(uses) / Double(ids.count)
                guard share >= minimumShare else { continue }
                let elsewhere = everywhere[word, default: 0] - uses
                // Add-one smoothing keeps a word never seen elsewhere finite.
                let elsewhereShare = Double(elsewhere) / Double(max(rest, 1))
                let ratio = share / (Double(elsewhere + 1) / Double(rest + 2))
                guard ratio >= minimumRatio,
                      !isName(word, in: ids.compactMap { heardByID[$0] }) else { continue }
                ranked.append((AutoWordSuggestion(
                    filterID: filter.id, filterName: filter.name, word: word, inFilter: uses,
                    filterDictations: ids.count, elsewhereShare: elsewhereShare
                ), share - elsewhereShare))
            }
            ranked.sort { ($0.1, $0.0.inFilter, $1.0.word) > ($1.1, $1.0.inFilter, $0.0.word) }
            result += ranked.prefix(min(maximumPerFilter, open)).map(\.0)
        }
        return result
    }

    /// The words Auto reads: the transcript cleanup was given, or the saved
    /// text for older History that kept no transcript.
    private static func heard(_ candidate: CorrectionCandidate) -> String {
        candidate.cleanupInput ?? candidate.emitted
    }

    /// Letters only, long enough to mean something, and not a word that
    /// occurs in nearly any dictation. Numbers are values, never learned,
    /// so spelled-out ones ("twelve", "hundred", "second") are left out too.
    static func isEligible(_ word: String) -> Bool {
        word.count >= minimumLetters
            && word.unicodeScalars.allSatisfy(CharacterSet.letters.contains)
            && !FilterTriggers.commonWords.contains(word)
            && !LearnedPreference.fillerWords.contains(word)
            && !SpokenNumberParser.isCardinalWord(word)
            && !SpokenNumberParser.isOrdinalWord(word)
    }

    /// A word written capitalized every time it appears mid-sentence is a
    /// name, and names are never learned.
    static func isName(_ word: String, in texts: [String]) -> Bool {
        var midSentence = 0
        var capitalized = 0
        for text in texts {
            let tokens = CorrectionText.tokens(text)
            for (index, token) in tokens.enumerated() where token.isWord && FilterTriggers.key(token.text) == word {
                let startsSentence = index == 0 || [".", "!", "?", ":"].contains(tokens[index - 1].text)
                guard !startsSentence else { continue }
                midSentence += 1
                if token.text.first?.isUppercase == true { capitalized += 1 }
            }
        }
        return midSentence > 0 && capitalized == midSentence
    }
}

/// Watches one folder and everything below it for changes. Events are
/// coalesced by FSEvents and delivered on the main queue.
final class FinishedFolderWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: ([String]) -> Void

    /// - Parameter onChange: receives the changed paths.
    init?(folder: URL, latency: TimeInterval = 1.0, onChange: @escaping ([String]) -> Void) {
        self.onChange = onChange
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            guard let info else { return }
            // With kFSEventStreamCreateFlagUseCFTypes the paths are a CFArray of CFString.
            let changed = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            Unmanaged<FinishedFolderWatcher>.fromOpaque(info).takeUnretainedValue().onChange(changed)
        }
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, [folder.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
        ) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            return nil
        }
    }

    /// Must run before the watcher is released, since the stream holds an
    /// unretained pointer to it.
    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit { stop() }
}
