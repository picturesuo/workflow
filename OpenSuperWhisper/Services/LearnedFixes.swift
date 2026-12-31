import AppKit
import Foundation

/// A small fix WorkFlow learned from what the person kept after a paste.
struct LearnedFix: Codable, Equatable, Identifiable, Sendable {
    var rule: PlainFixRule
    /// Dictations where this fix was seen, made by the person or by WorkFlow.
    var times: Int
    /// The filter's name when the fix is learned for one filter only.
    var filterName: String?
    /// A few words from the dictation it was learned from, before and after,
    /// emptied when that dictation is deleted.
    var before: String
    var after: String
    /// The recording the example came from.
    var exampleFrom: String?
    /// The plain fix this neighbour-word version narrows, so Undo stops both.
    var near: String?
    /// Switched off because the person changed it back twice.
    var isOff = false
    /// Times the person changed it back so far, counted once per dictation
    /// and kept after those dictations are gone.
    var putBacks: Int?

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
    /// Kept dictations already counted in put-backs and repeatFixesDone, so
    /// learning again after a launch counts only newer ones.
    var counted: [String]?

    /// Empties the example words taken from these recordings and drops
    /// their ids from `counted`; false when neither changed, so there is
    /// nothing to save.
    mutating func forgetExamples(from recordingIDs: Set<String>) -> Bool {
        var changed = false
        for index in fixes.indices where fixes[index].exampleFrom.map(recordingIDs.contains) == true {
            fixes[index].before = ""
            fixes[index].after = ""
            fixes[index].exampleFrom = nil
            changed = true
        }
        if let ids = counted, ids.contains(where: recordingIDs.contains) {
            counted = ids.filter { !recordingIDs.contains($0) }
            changed = true
        }
        return changed
    }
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

    var dictation: PlainFixDictation {
        PlainFixDictation(id: id, filter: filter, pasted: beforeFixes, kept: kept, made: pasted == beforeFixes ? nil : pasted)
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
/// from filters and their learned preferences, and stay until Undo, also
/// when the dictations that taught them are deleted; deleting a dictation
/// empties the example words taken from it.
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

    /// Newest kept dictations learned from.
    static let dictationLimit = 400

    @Published private(set) var state: LearnedFixesState

    private let fileURL: URL
    private let history: () async -> [DictationSource]
    private let isOn: () -> Bool
    private var learning: Task<Void, Never>?
    private var learnsAgain = false
    /// The spelling dictionary's answer for each word asked so far.
    private var spelling: [String: Bool] = [:]
    /// The learner as of the last learning, so a new kept text is added to
    /// it instead of replaying every dictation. Nil after a launch, an Undo, a deletion
    /// or a change to earlier dictations, which replay them all.
    private var replay: Replay?
    /// Recordings deleted while learning runs, whose example words the
    /// learning may have read before they went.
    private var deletedWhileLearning: Set<String> = []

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

    /// Learns from kept dictations not learned from yet. A call while
    /// learning runs once more after it.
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
        let words = Self.words(in: rows.flatMap { [$0.beforeFixes, $0.kept] }).filter { spelling[$0] == nil }.sorted()
        // A few words at a time: the spelling dictionary answers on the main
        // thread, which a recording starting now must not wait for.
        for chunk in stride(from: 0, to: words.count, by: 100).map({ Array(words[$0..<min($0 + 100, words.count)]) }) {
            for (word, answer) in Self.spelling(of: Set(chunk)) { spelling[word] = answer }
            await Task.yield()
        }
        let reused = replay.flatMap { old in old.newRows(in: rows).map { (old, $0) } }
        let current = reused?.0 ?? Replay(state: state)
        let new = reused?.1 ?? rows[...]
        current.known = Set(spelling.filter(\.value).keys)
        let prior = state
        let learned = await Task.detached(priority: .utility) {
            current.learn(new)
            return current.fixes(prior: prior)
        }.value
        // A recording deleted or an Undo pressed while learning ran is still
        // in this learner, so the next learning replays without them.
        replay = deletedWhileLearning.isEmpty && state.undone == prior.undone ? current : nil
        var next = learned
        next.undone = state.undone
        next.fixes.removeAll { Self.stops($0, Set(state.undone)) }
        // Ids stay counted after their rows leave the newest 400, so a row
        // that comes back into them is not counted twice.
        next.counted = Set(state.counted ?? []).union(rows.map(\.id)).sorted()
        _ = next.forgetExamples(from: deletedWhileLearning)
        deletedWhileLearning = []
        save(next)
    }

    nonisolated private static func same(_ a: KeptDictation, _ b: KeptDictation) -> Bool {
        a.id == b.id && a.beforeFixes == b.beforeFixes && a.pasted == b.pasted && a.kept == b.kept && a.filter == b.filter
    }

    /// Whether Undo of these keys stops this fix: the fix itself, any
    /// filter's version of it, or its plain fix.
    nonisolated static func stops(_ fix: LearnedFix, _ undone: Set<String>) -> Bool {
        let wide = Set(undone.map(PlainFixLearner.wide))
        return wide.contains(fix.rule.wideKey) || fix.near.map { wide.contains(PlainFixLearner.wide($0)) } == true
    }

    /// Removes a fix for good, with its neighbour-word and plain versions: it
    /// is never learned again by itself.
    func undo(_ fix: LearnedFix) {
        var next = state
        for key in [fix.id] + (fix.near.map { [$0] } ?? []) where !next.undone.contains(key) { next.undone.append(key) }
        next.fixes.removeAll { $0.id == fix.id || Self.stops($0, Set(next.undone)) }
        replay = nil
        save(next)
    }

    /// Empties the example words taken from these recordings, whatever the
    /// switch says. The fixes stay.
    func forgetExamples(from recordingIDs: Set<String>) {
        if learning != nil { deletedWhileLearning.formUnion(recordingIDs) }
        replay = nil
        var next = state
        guard next.forgetExamples(from: recordingIDs) else { return }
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

    /// Kept dictations learned from so far, in time order, with the count
    /// of repeat fixes WorkFlow made.
    final class Replay: @unchecked Sendable {
        private(set) var rows: [KeptDictation] = []
        /// Words the spelling dictionary knows, set before each learning.
        var known: Set<String> = []
        private(set) var learner: PlainFixLearner!
        private var met: [String: Int] = [:]
        private var done: Int
        /// Rows whose put-backs and repeat fixes are counted.
        private var counted: Set<String>
        private var names: [String: String] = [:]

        /// Starts from the fixes learned before: on ones stay on, off ones
        /// off, undone ones are never learned.
        init(state: LearnedFixesState) {
            func learned(_ fix: LearnedFix) -> PlainFixLearner.Learned {
                PlainFixLearner.Learned(rule: fix.rule, learnedAt: -1, near: fix.near, putBacks: fix.putBacks ?? 0, offAt: fix.isOff ? -1 : nil)
            }
            done = state.repeatFixesDone
            counted = Set(state.counted ?? [])
            // A saved fix was met before, so the next time WorkFlow makes it
            // is a repeat fix done.
            for fix in state.fixes { met[fix.rule.key] = 1 }
            learner = PlainFixLearner(
                known: { [unowned self] in known.contains($0) }, undone: Set(state.undone),
                kept: state.fixes.filter { !$0.isOff }.map(learned), off: state.fixes.filter(\.isOff).map(learned)
            )
        }

        /// The rows not learned yet, when the rows learned before that are
        /// still kept come first, in the same order. The oldest rows leave as
        /// newer ones pass the limit, and what they taught stays.
        func newRows(in rows: [KeptDictation]) -> ArraySlice<KeptDictation>? {
            guard let first = rows.first else { return self.rows.isEmpty ? rows[...] : nil }
            guard let start = self.rows.firstIndex(where: { LearnedFixes.same($0, first) }) ?? (self.rows.isEmpty ? 0 : nil) else {
                return nil
            }
            let still = self.rows[start...]
            guard still.count <= rows.count, zip(still, rows).allSatisfy(LearnedFixes.same) else { return nil }
            return rows.dropFirst(still.count)
        }

        func learn<S: Sequence>(_ new: S) where S.Element == KeptDictation {
            for row in new {
                names[row.filter] = row.filterName
                let fresh = counted.insert(row.id).inserted
                // A fix WorkFlow made is one the person no longer had to make.
                let was = learner.fixKeys(pasted: row.beforeFixes, kept: row.kept, filter: row.filter)
                let now = learner.fixKeys(pasted: row.pasted, kept: row.kept, filter: row.filter)
                for key in was {
                    let before = met[key, default: 0]
                    if fresh, before > 0, !now.contains(key) { done += 1 }
                    met[key] = before + 1
                }
                learner.observe(row.dictation, counts: fresh)
                rows.append(row)
            }
        }

        /// The fixes, newest first and switched-off ones last. A fix learned
        /// before keeps its example and count when its dictations are gone.
        func fixes(prior: LearnedFixesState) -> LearnedFixesState {
            let before = Dictionary(prior.fixes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            func fix(_ learned: PlainFixLearner.Learned, off: Bool) -> LearnedFix {
                let old = before[learned.rule.key]
                var fix = LearnedFix(
                    rule: learned.rule, times: max(learner.timesSeen(learned.rule), old?.times ?? 0),
                    filterName: learned.rule.filter.map { names[$0] ?? old?.filterName ?? $0 },
                    before: old?.before ?? "", after: old?.after ?? "", exampleFrom: old?.exampleFrom, near: learned.near, isOff: off,
                    putBacks: learned.putBacks
                )
                if learned.learnedAt >= 0 {
                    let source = learner.raw(at: learned.learnedAt)
                    (fix.before, fix.after) = LearnedFixes.example(source, learner.apply(learned.rule, source))
                    fix.exampleFrom = learner.dictation(at: learned.learnedAt).id
                }
                return fix
            }
            let on = learner.rules.enumerated().sorted { ($0.element.learnedAt, -$0.offset) > ($1.element.learnedAt, -$1.offset) }.map(\.element)
            let off = learner.off.enumerated().sorted { ($0.element.offAt ?? -1, -$0.offset) > ($1.element.offAt ?? -1, -$1.offset) }.map(\.element)
            return LearnedFixesState(
                fixes: on.map { fix($0, off: false) } + off.map { fix($0, off: true) },
                undone: prior.undone,
                repeatFixesDone: done,
                counted: prior.counted
            )
        }
    }

    /// The first changed place in a text, with three words on each side.
    nonisolated static func example(_ before: String, _ after: String) -> (String, String) {
        let (a, b) = (PlainFixText.tokens(before), PlainFixText.tokens(after))
        guard let hunk = PlainFixText.align(a, b).first else { return (before, after) }
        func cut(_ text: String, _ tokens: [PlainFixText.Token], from: Int, count: Int) -> String {
            let ns = text as NSString
            let first = max(0, from - 3), last = min(tokens.count, from + count + 3)
            let start = first < tokens.count ? tokens[first].i : ns.length
            let end = last > 0 ? max(start, tokens[last - 1].e) : start
            return (first > 0 ? "…" : "") + ns.substring(with: NSRange(location: start, length: end - start)) + (last < tokens.count ? "…" : "")
        }
        return (cut(before, a, from: hunk.i, count: hunk.a.count), cut(after, b, from: hunk.j, count: hunk.b.count))
    }
}
