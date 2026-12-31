import AppKit
import Foundation

/// A small fix WorkFlow learned from what the person kept after a paste.
struct LearnedFix: Codable, Equatable, Identifiable, Sendable {
    var rule: PlainFixRule
    /// Dictations where the person made this fix.
    var times: Int
    /// The filter's name when the fix is learned for one filter only.
    var filterName: String?
    /// A few words from the dictation it was learned from, before and after.
    var before: String
    var after: String
    /// Switched off because the person changed it back twice.
    var isOff = false

    var id: String { rule.key }

    /// The fix in plain words.
    var summary: String {
        let from = rule.from ?? "", to = rule.to ?? ""
        let what: String = switch rule.kind {
        case .swap: "“\(from)” becomes “\(to)”"
        case .drop: "Leaves out “\(from)”"
        case .long: "Writes out short forms, such as “don’t” as “do not”"
        case .short: "Shortens “do not” to “don’t” and the like"
        case .digits: rule.big == true ? "Writes numbers from 10 up as digits" : "Writes numbers under 10 as digits"
        case .symbol: to.isEmpty ? "Leaves out “\(from)”" : "Writes “\(from)” as “\(to)”"
        case .end: to.isEmpty ? "No “\(from)” at the end" : "Ends with “\(to)” instead of “\(from)”"
        case .listcomma: rule.add == true ? "Adds a comma before “and” or “or” in a list" : "No comma before “and” or “or” in a list"
        case .shape: "Writes \(from)"
        }
        return filterName.map { "\(what), in \($0)" } ?? what
    }
}

struct LearnedFixesState: Codable, Equatable, Sendable {
    var fixes: [LearnedFix] = []
    /// Keys of fixes the person undid. Never learned again by themselves.
    var undone: [String] = []
    /// Fixes WorkFlow made that the person had made by hand before.
    var repeatFixesDone = 0
}

/// One pasted dictation with what the person kept, as the learner reads it.
struct KeptDictation: Sendable {
    let id: String
    /// What WorkFlow would have pasted without learned fixes.
    let beforeFixes: String
    /// What it pasted.
    let pasted: String
    let kept: String
    let filter: String
    let filterName: String

    init(id: String, beforeFixes: String, pasted: String, kept: String, filter: String, filterName: String) {
        (self.id, self.beforeFixes, self.pasted, self.kept, self.filter, self.filterName) = (id, beforeFixes, pasted, kept, filter, filterName)
    }

    /// Nil for a row that was never pasted or has no kept passage.
    init?(_ source: DictationSource) {
        guard let kept = source.keptText, let inserted = source.insertedText else { return nil }
        let pasted = inserted.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(
            id: source.recordingID.uuidString,
            beforeFixes: (source.textBeforeLearnedFixes ?? pasted).trimmingCharacters(in: .whitespacesAndNewlines),
            pasted: pasted,
            kept: kept,
            filter: LearnedFixes.filterKey(mode: source.selectedMode, id: source.filterID),
            filterName: source.filterName ?? source.selectedMode.displayName
        )
    }
}

/// Learns small fixes from kept text with plain logic and makes them in the
/// final text after cleanup, while **Learn from what you change after a
/// paste** is on. Nothing is sent. The fixes live in their own file, apart
/// from filters and their learned preferences; the evidence stays with each
/// dictation in History, so learning again reads it from there and deleting a
/// dictation removes what it taught.
@MainActor
final class LearnedFixes: ObservableObject {
    static let shared = LearnedFixes(
        fileURL: OpenSuperWhisperApp.isRunningTests
            ? FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowTestLearnedFixes-\(ProcessInfo.processInfo.processIdentifier).json")
            : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent(Bundle.main.bundleIdentifier!)
                .appendingPathComponent("learned-fixes.json"),
        history: { await RecordingStore.shared.keptDictations(limit: LearnedFixes.dictationLimit) }
    )

    /// Newest kept dictations learned from. Learning compares each with all
    /// before it, so more costs time on every save.
    static let dictationLimit = 400

    @Published private(set) var state: LearnedFixesState

    private let fileURL: URL
    private let history: () async -> [DictationSource]
    private let isOn: () -> Bool
    private var learning: Task<Void, Never>?
    private var learnsAgain = false
    /// The spelling dictionary's answer for each word asked so far.
    private var spelling: [String: Bool] = [:]

    init(
        fileURL: URL,
        history: @escaping () async -> [DictationSource],
        isOn: @escaping () -> Bool = { AppPreferences.shared.keepsRetypedText }
    ) {
        self.fileURL = fileURL
        self.history = history
        self.isOn = isOn
        state = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(LearnedFixesState.self, from: $0) }
            ?? LearnedFixesState()
    }

    nonisolated static func filterKey(mode: CleanupMode, id: UUID?) -> String {
        id?.uuidString ?? mode.rawValue
    }

    nonisolated static func filterKey(_ filter: CleanupFilterSnapshot) -> String {
        filterKey(mode: filter.mode, id: filter.customID)
    }

    /// The text with every learned fix for this filter made, by plain
    /// replacement. Unchanged while the switch is off.
    func apply(_ text: String, filter: CleanupFilterSnapshot) -> String {
        let rules = state.fixes.filter { !$0.isOff }.map(\.rule)
        guard isOn(), !rules.isEmpty else { return text }
        let fixed = PlainFixLearner(known: { _ in false }).clean(text, filter: Self.filterKey(filter), with: rules, inPaste: true)
        // A dictation that was only a dropped word ("Basically.") would be
        // discarded as empty; it is pasted as it was instead.
        return fixed.contains(where: { $0.isLetter || $0.isNumber }) ? fixed : text
    }

    /// Learns again from every kept dictation. A call while learning runs
    /// once more after it.
    func relearn() async {
        guard isOn() else { return }
        if let learning {
            learnsAgain = true
            await learning.value
            return
        }
        repeat {
            learnsAgain = false
            let task = Task { await learnOnce() }
            learning = task
            await task.value
            learning = nil
        } while learnsAgain
    }

    private func learnOnce() async {
        let rows = await history().compactMap(KeptDictation.init)
        let words = Self.words(in: rows.flatMap { [$0.beforeFixes, $0.kept] })
        for (word, answer) in Self.spelling(of: words.filter { spelling[$0] == nil }) { spelling[word] = answer }
        let known = Set(words.filter { spelling[$0] == true })
        let undone = Set(state.undone)
        let learned = await Task.detached(priority: .utility) {
            Self.learn(from: rows, undone: undone, known: { known.contains($0) })
        }.value
        // An Undo pressed while learning ran stays undone.
        var next = learned
        next.undone = state.undone
        next.fixes.removeAll { Set(state.undone).contains($0.rule.key) }
        save(next)
    }

    /// Removes a fix for good: it is never learned again by itself.
    func undo(_ fix: LearnedFix) {
        var next = state
        next.fixes.removeAll { $0.id == fix.id }
        if !next.undone.contains(fix.id) { next.undone.append(fix.id) }
        save(next)
    }

    private func save(_ next: LearnedFixesState) {
        state = next
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: fileURL, options: .atomic)
        } catch {
            print("Failed to save learned fixes.")
        }
    }

    private static let letterWord = try! NSRegularExpression(pattern: #"\p{L}+(?:['’]\p{L}+)*"#)

    /// The words of letters macOS's own offline spelling dictionary knows,
    /// as written and lowercased.
    static func knownWords(in texts: [String]) -> Set<String> {
        Set(spelling(of: words(in: texts)).filter(\.value).keys)
    }

    /// Each word of letters, as written and lowercased.
    private static func words(in texts: [String]) -> Set<String> {
        var words = Set<String>()
        for text in texts {
            let normalized = PlainFixText.norm(text)
            let ns = normalized as NSString
            for match in letterWord.matches(in: normalized, range: NSRange(location: 0, length: ns.length)) {
                let word = ns.substring(with: match.range)
                words.insert(word)
                words.insert(word.lowercased())
            }
        }
        return words
    }

    private static func spelling(of words: Set<String>) -> [String: Bool] {
        let checker = NSSpellChecker.shared
        return Dictionary(uniqueKeysWithValues: words.map { word in
            (word, checker.checkSpelling(of: word, startingAt: 0, language: "en", wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
                .location == NSNotFound)
        })
    }

    /// Replays the kept dictations in time order. Pure, so the same rows give
    /// the same fixes.
    nonisolated static func learn(from rows: [KeptDictation], undone: Set<String>, known: @escaping (String) -> Bool) -> LearnedFixesState {
        let learner = PlainFixLearner(known: known, undone: undone)
        var met: [String: Int] = [:]
        var done = 0
        var names: [String: String] = [:]
        for row in rows {
            names[row.filter] = row.filterName
            // A fix WorkFlow made is one the person no longer had to make.
            let was = learner.fixKeys(pasted: row.beforeFixes, kept: row.kept, filter: row.filter)
            let now = learner.fixKeys(pasted: row.pasted, kept: row.kept, filter: row.filter)
            for key in was {
                let before = met[key, default: 0]
                if before > 0 && !now.contains(key) { done += 1 }
                met[key] = before + 1
            }
            learner.observe(PlainFixDictation(id: row.id, filter: row.filter, pasted: row.beforeFixes, kept: row.kept))
        }
        func fix(_ learned: PlainFixLearner.Learned, off: Bool) -> LearnedFix {
            let source = learner.dictation(at: learned.learnedAt).pasted
            let (before, after) = example(source, learner.apply(learned.rule, source))
            return LearnedFix(
                rule: learned.rule, times: learner.timesSeen(learned.rule),
                filterName: learned.rule.filter.map { names[$0] ?? $0 }, before: before, after: after, isOff: off
            )
        }
        return LearnedFixesState(
            fixes: learner.rules.map { fix($0, off: false) } + learner.off.map { fix($0, off: true) },
            undone: Array(undone).sorted(),
            repeatFixesDone: done
        )
    }

    /// The changed part of a text with a few words on each side.
    nonisolated static func example(_ before: String, _ after: String) -> (String, String) {
        let (b, a) = (before as NSString, after as NSString)
        var prefix = 0
        while prefix < min(b.length, a.length), b.character(at: prefix) == a.character(at: prefix) { prefix += 1 }
        var suffix = 0
        while suffix < min(b.length, a.length) - prefix,
              b.character(at: b.length - 1 - suffix) == a.character(at: a.length - 1 - suffix) { suffix += 1 }
        let head = b.substring(to: prefix), tail = b.substring(from: b.length - suffix)
        let headWords = head.split(separator: " ", omittingEmptySubsequences: false)
        let tailWords = tail.split(separator: " ", omittingEmptySubsequences: false)
        // Three words on each side, counting the part of a word at the change.
        let left = (headWords.count > 4 ? "…" : "") + headWords.suffix(4).joined(separator: " ")
        let right = tailWords.prefix(4).joined(separator: " ") + (tailWords.count > 4 ? "…" : "")
        func middle(_ s: NSString) -> String { s.substring(with: NSRange(location: prefix, length: s.length - prefix - suffix)) }
        return (left + middle(b) + right, left + middle(a) + right)
    }
}
