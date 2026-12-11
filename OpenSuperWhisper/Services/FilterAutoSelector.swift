import Foundation

// Auto: an opt-in way to let where a dictation goes and what it is about
// pick one saved filter. It is deterministic and runs on this Mac: no extra
// provider request and no model. Besides the words it reads only the app in
// front and, when a Use in rule needs it, that app's focused window title,
// which stays in memory. The order is fixed before anything is clever:
//
// 1. A filter picked by hand (a built-in mode or a saved filter) is used
//    as-is; Auto is simply not in play.
// 2. Under Auto, a saved filter whose Use in rule fits the app and window
//    title the dictation goes to (FilterUseIn) is used. It needs no words,
//    so it is settled as the dictation starts.
// 3. Otherwise, with Recognize math and science on, a dictation whose math
//    and science cues clearly outscore its everyday cues (SubjectSignals)
//    uses the math filter.
// 4. Otherwise, a saved filter wins when at least two of its different
//    trigger phrases occur as whole words in the dictation and no other
//    filter also reaches two.
// 5. Otherwise, Auto's fallback filter. One hit, a tie, or no hit never
//    guess.

/// Trigger phrases: what a saved filter listens for under Auto.
enum FilterTriggers {
    static let maximumCount = 8
    static let maximumWords = 3
    static let maximumLength = 30
    /// Two different phrases must occur before Auto switches filters.
    static let minimumDistinctHits = 2

    /// Words that occur in nearly any dictation, so a phrase made only of
    /// them could never mean anything about the subject.
    static let commonWords: Set<String> = [
        "a", "about", "actually", "after", "again", "all", "also", "am", "an", "and", "any", "are", "as", "at",
        "be", "because", "been", "but", "by", "can", "could", "did", "do", "does", "doing", "done", "for", "from",
        "get", "go", "going", "got", "had", "has", "have", "he", "her", "here", "him", "his", "how", "i", "if",
        "im", "in", "into", "is", "it", "its", "just", "know", "like", "me", "more", "my", "no", "not", "now",
        "of", "oh", "ok", "okay", "on", "one", "or", "our", "out", "really", "right", "say", "said", "she", "so",
        "some", "that", "thats", "the", "their", "them", "then", "there", "these", "they", "thing", "things",
        "think", "this", "those", "to", "too", "uh", "um", "up", "us", "very", "want", "was", "we", "well",
        "were", "what", "when", "where", "which", "who", "why", "will", "with", "would", "yeah", "yes", "you",
        "your",
    ]

    /// Lowercased words without accents, apostrophes, or punctuation, so
    /// matching is whole-word and ignores case: “Follow-up” is “follow up”.
    static func words(_ text: String) -> [String] {
        let folded = text
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
        var words: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.append(scalar)
            } else if scalar == "'" || scalar == "\u{2019}" {
                continue
            } else if !current.isEmpty {
                words.append(String(current))
                current = String.UnicodeScalarView()
            }
        }
        if !current.isEmpty { words.append(String(current)) }
        return words
    }

    /// The comparable form of a phrase: its words joined by single spaces.
    static func key(_ phrase: String) -> String {
        words(phrase).joined(separator: " ")
    }

    /// A phrase as the person wrote it, trimmed, with spaces collapsed.
    static func display(_ phrase: String) -> String {
        phrase.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Splits what was typed into the editor's field into phrases.
    static func parse(_ text: String) -> [String] {
        text.split(whereSeparator: { ",;\n".contains($0) })
            .map { display(String($0)) }
            .filter { !$0.isEmpty }
    }

    /// The editor's field text for saved phrases.
    static func joined(_ phrases: [String]) -> String {
        phrases.joined(separator: ", ")
    }

    /// Validates one filter's phrases against every other saved filter.
    static func validated(_ phrases: [String], others: [CustomCleanupFilter]) throws -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for phrase in phrases.map(display) where !phrase.isEmpty {
            let words = words(phrase)
            let key = words.joined(separator: " ")
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            guard words.count <= maximumWords, phrase.count <= maximumLength else {
                throw CustomCleanupFilterValidationError.triggerTooLong(phrase)
            }
            guard !isTooCommon(words) else {
                throw CustomCleanupFilterValidationError.triggerTooCommon(phrase)
            }
            if let other = others.first(where: { $0.triggers.contains { self.key($0) == key } }) {
                throw CustomCleanupFilterValidationError.duplicateTrigger(phrase, otherFilter: other.name)
            }
            result.append(phrase)
        }
        guard result.count <= maximumCount else { throw CustomCleanupFilterValidationError.tooManyTriggers }
        return result
    }

    /// Keeps the valid stored phrases no earlier filter already uses.
    static func sanitized(_ phrases: [String], excluding taken: inout Set<String>) -> [String] {
        var result: [String] = []
        for phrase in phrases.map(display) {
            let words = words(phrase)
            let key = words.joined(separator: " ")
            guard !key.isEmpty, words.count <= maximumWords, phrase.count <= maximumLength,
                  !isTooCommon(words), result.count < maximumCount,
                  taken.insert(key).inserted else { continue }
            result.append(phrase)
        }
        return result
    }

    private static func isTooCommon(_ words: [String]) -> Bool {
        words.allSatisfy { commonWords.contains($0) || $0.count < 2 }
    }

    /// The filter's distinct phrases found in the words, longest first so
    /// one mention can never count twice: “unit test” and “test” in “unit
    /// test” are one hit. Returned in the filter's own phrase order.
    static func hits(of phrases: [String], in words: [String]) -> [String] {
        let ordered = phrases.enumerated()
            .map { (index: $0.offset, phrase: $0.element, words: self.words($0.element)) }
            .filter { !$0.words.isEmpty }
            .sorted { $0.words.count != $1.words.count ? $0.words.count > $1.words.count : $0.index < $1.index }
        var used = Set<Int>()
        var found: [(index: Int, phrase: String)] = []
        for candidate in ordered {
            let length = candidate.words.count
            guard length <= words.count else { continue }
            for start in 0...(words.count - length) {
                let span = start..<(start + length)
                guard Array(words[span]) == candidate.words, used.isDisjoint(with: span) else { continue }
                used.formUnion(span)
                found.append((candidate.index, candidate.phrase))
                break
            }
        }
        return found.sorted { $0.index < $1.index }.map(\.phrase)
    }
}

/// Why one dictation used the filter it did. Kept in History on this Mac.
enum FilterChoiceReason: Equatable, Sendable {
    /// Picked by hand, before the dictation or for a regeneration.
    case manual
    /// Auto: these different trigger phrases of the filter came up.
    case triggers([String])
    /// Auto: nothing was clear enough, so the fallback filter was used.
    case fallback
    /// Auto: the dictation went to this app, and the rule's title words (not
    /// the window title itself) were in its window title.
    case useIn(app: String, titleWords: String)
    /// Auto: the dictation sounded like math or science; these cues counted most.
    case subject([String])

    var isAutomatic: Bool { self != .manual }

    /// A short History label, nil for a filter picked by hand.
    var label: String? {
        switch self {
        case .manual: nil
        case .triggers(let phrases): "Auto: mentions \(phrases.joined(separator: ", "))"
        case .fallback: "Auto: no clear match"
        case .useIn(let app, let words):
            words.isEmpty ? "Auto: used in \(app)" : "Auto: used in \(app), title has \(words)"
        case .subject(let cues):
            cues.isEmpty ? "Auto: sounds like math" : "Auto: sounds like math: \(cues.prefix(Self.shownCues).joined(separator: ", "))"
        }
    }

    /// One sentence explaining the choice.
    var explanation: String {
        switch self {
        case .manual:
            "You picked this filter."
        case .triggers(let phrases):
            "Auto picked this filter because the dictation mentioned \(phrases.map { "“\($0)”" }.joined(separator: " and "))."
        case .fallback:
            "Auto used its “When unsure” filter: no Use in rule fit, the dictation did not go to a math filter, and no single saved filter matched it on two of its phrases."
        case .useIn(let app, let words):
            words.isEmpty
                ? "Auto picked this filter because you dictated into \(app), one of its Use in apps."
                : "Auto picked this filter because you dictated into \(app) in a window whose title has “\(words)”."
        case .subject(let cues):
            "Auto used your math filter because the dictation sounded like math or science"
                + (cues.isEmpty ? "." : ": \(cues.prefix(Self.shownCues).map { "“\($0)”" }.joined(separator: ", ")).")
        }
    }

    /// The History label stays one line, so only the strongest cues are named.
    static let shownCues = 3
}

extension FilterChoiceReason: Codable {
    private enum CodingKeys: String, CodingKey { case kind, phrases, app, titleWords }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "triggers":
            self = .triggers(try container.decode([String].self, forKey: .phrases))
        case "subject":
            self = .subject(try container.decodeIfPresent([String].self, forKey: .phrases) ?? [])
        case "unsure":
            self = .fallback
        case "useIn":
            self = .useIn(
                app: try container.decode(String.self, forKey: .app),
                titleWords: try container.decodeIfPresent(String.self, forKey: .titleWords) ?? ""
            )
        default:
            self = .manual
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .manual:
            try container.encode("manual", forKey: .kind)
        case .triggers(let phrases):
            try container.encode("triggers", forKey: .kind)
            try container.encode(phrases, forKey: .phrases)
        case .fallback:
            try container.encode("unsure", forKey: .kind)
        case .useIn(let app, let words):
            try container.encode("useIn", forKey: .kind)
            try container.encode(app, forKey: .app)
            try container.encode(words, forKey: .titleWords)
        case .subject(let cues):
            try container.encode("subject", forKey: .kind)
            try container.encode(cues, forKey: .phrases)
        }
    }
}

/// A filter captured with everything cleanup needs, so a queued dictation
/// keeps it even if the filter is edited or deleted later.
enum CapturedFilter: Codable, Equatable, Sendable {
    case builtIn(CleanupMode, learned: [LearnedPreference])
    case custom(CustomCleanupFilter)

    var snapshot: CleanupFilterSnapshot {
        switch self {
        case .builtIn(let mode, let learned): CleanupFilterSnapshot(mode: mode, learned: learned)
        case .custom(let filter): CleanupFilterSnapshot(filter: filter)
        }
    }
}

/// Everything Auto may choose from, captured once per dictation: when it
/// stops, or when it is queued.
struct FilterAutoConfig: Codable, Equatable, Sendable {
    /// Saved filters with enough phrases to ever win, or a Use in rule.
    var candidates: [CustomCleanupFilter]
    var fallback: CapturedFilter
    /// What the saved filters above learned, captured with them. Each one
    /// names its filter, so a filter only ever gets its own.
    var filterLearned: [LearnedPreference]
    /// Recognize math and science, when it is on.
    var subject: SubjectAutoConfig?

    init(
        candidates: [CustomCleanupFilter],
        fallback: CapturedFilter,
        filterLearned: [LearnedPreference] = [],
        subject: SubjectAutoConfig? = nil
    ) {
        self.candidates = candidates
        self.fallback = fallback
        self.filterLearned = filterLearned
        self.subject = subject
    }

    private enum CodingKeys: String, CodingKey { case candidates, fallback, filterLearned, subject }

    /// Choices captured before filters learned have none, and choices
    /// captured before Recognize math and science never switch on subject.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        candidates = try container.decode([CustomCleanupFilter].self, forKey: .candidates)
        fallback = try container.decode(CapturedFilter.self, forKey: .fallback)
        filterLearned = try container.decodeIfPresent([LearnedPreference].self, forKey: .filterLearned) ?? []
        subject = try container.decodeIfPresent(SubjectAutoConfig.self, forKey: .subject)
    }

    /// A saved filter as cleanup uses it, with what it learned.
    func snapshot(of filter: CustomCleanupFilter) -> CleanupFilterSnapshot {
        CleanupFilterSnapshot(filter: filter, learned: filterLearned)
    }

    /// The fallback as cleanup uses it.
    var fallbackSnapshot: CleanupFilterSnapshot {
        snapshot(of: fallback)
    }

    /// A built-in mode carries what it learned; a saved filter takes its own
    /// from `filterLearned`.
    func snapshot(of captured: CapturedFilter) -> CleanupFilterSnapshot {
        switch captured {
        case .builtIn: captured.snapshot
        case .custom(let filter): snapshot(of: filter)
        }
    }

    /// The same choices with only the learned preferences still in use, so
    /// a regeneration never brings back one deleted, switched off, or reset.
    func keepingStillActive(in defaults: UserDefaults = .standard) -> FilterAutoConfig {
        var config = self
        if case .builtIn(let mode, let learned) = fallback {
            config.fallback = .builtIn(mode, learned: LearnedPreferenceStore.stillActive(learned, in: defaults))
        }
        if case .builtIn(let mode, let learned)? = subject?.mathFilter {
            config.subject?.mathFilter = .builtIn(mode, learned: LearnedPreferenceStore.stillActive(learned, in: defaults))
        }
        config.filterLearned = LearnedPreferenceStore.stillActive(filterLearned, in: defaults)
        return config
    }
}

/// The filter a dictation will use: fixed, or chosen by Auto from its words.
enum CleanupFilterPlan: Equatable, Sendable {
    case fixed(CleanupFilterSnapshot, FilterChoiceReason)
    case auto(FilterAutoConfig)

    static func manual(_ filter: CleanupFilterSnapshot) -> CleanupFilterPlan {
        .fixed(filter, .manual)
    }

    /// The filter used when no words are known yet: the fixed one, or Auto's fallback.
    var provisionalFilter: CleanupFilterSnapshot {
        switch self {
        case .fixed(let filter, _): filter
        case .auto(let config): config.fallbackSnapshot
        }
    }

    var autoConfig: FilterAutoConfig? {
        if case .auto(let config) = self { return config }
        return nil
    }

    /// Why a fixed plan uses its filter; nil while Auto still has to read the words.
    var fixedReason: FilterChoiceReason? {
        if case .fixed(_, let reason) = self { return reason }
        return nil
    }

    /// Settles Auto's Use in check for where the dictation is going, so the
    /// plan kept with queued or failed work holds the result, never the
    /// window title. Any other plan is unchanged.
    func applying(_ context: DictationContext?) -> CleanupFilterPlan {
        guard case .auto(let config) = self, let choice = FilterAutoSelector.useInChoice(config, context: context) else {
            return self
        }
        return .fixed(choice.filter, choice.reason)
    }

    func resolve(text: String) -> FilterChoice {
        switch self {
        case .fixed(let filter, let reason):
            FilterChoice(filter: filter, reason: reason)
        case .auto(let config):
            FilterAutoSelector.resolve(config, text: text)
        }
    }
}

struct FilterChoice: Equatable, Sendable {
    let filter: CleanupFilterSnapshot
    let reason: FilterChoiceReason
}

enum FilterAutoSelector {
    /// Pure and local: the same captured choices and words always give the
    /// same filter, and nothing here leaves this Mac.
    static func resolve(_ config: FilterAutoConfig, text: String, context: DictationContext? = nil) -> FilterChoice {
        if let choice = useInChoice(config, context: context) {
            return choice
        }
        if let subject = config.subject {
            let signals = subject.signals
            let score = signals.score(text)
            if signals.verdict(for: score, sensitivity: subject.sensitivity) == .math {
                let filter = config.snapshot(of: subject.mathFilter)
                    .writingEveryQuantityAsDigits(subject.everyQuantityAsDigits)
                return FilterChoice(filter: filter, reason: .subject(Array(score.cues.prefix(Self.keptCues))))
            }
        }
        let words = FilterTriggers.words(text)
        let qualifying: [(CustomCleanupFilter, [String])] = config.candidates.compactMap { filter in
            let hits = FilterTriggers.hits(of: filter.triggers, in: words)
            return hits.count >= FilterTriggers.minimumDistinctHits ? (filter, hits) : nil
        }
        if qualifying.count == 1, let (filter, hits) = qualifying.first {
            return FilterChoice(filter: config.snapshot(of: filter), reason: .triggers(hits))
        }
        return FilterChoice(filter: config.fallbackSnapshot, reason: .fallback)
    }

    /// Check 2: the saved filter one of whose Use in rules fits the context.
    static func useInChoice(_ config: FilterAutoConfig, context: DictationContext?) -> FilterChoice? {
        guard let (filter, rule) = FilterUseIn.match(among: config.candidates, context: context) else { return nil }
        return FilterChoice(
            filter: config.snapshot(of: filter),
            reason: .useIn(app: rule.appName, titleWords: rule.hasTitleWords ? FilterTriggers.display(rule.titleWords) : "")
        )
    }

    /// History keeps a few more cues than its label shows.
    static let keptCues = 6
}

/// Recognize math and science, captured with Auto's other choices so a
/// queued dictation keeps the settings it was made with.
struct SubjectAutoConfig: Codable, Equatable, Sendable {
    var mathFilter: CapturedFilter
    /// The margin math cues must reach over everyday cues: 2, 3 or 4.
    var margin: Int
    var subjectWords: [String]
    var everydayWords: [String]
    /// Writes zero to nine as digits too, not only Homework's larger numbers.
    var everyQuantityAsDigits: Bool

    var sensitivity: SubjectSignals.Sensitivity { SubjectSignals.Sensitivity(margin: margin) }
    var signals: SubjectSignals { SubjectSignals(subjectWords: subjectWords, everydayWords: everydayWords) }
}

/// The filter Recognize math and science switches to: the Math & science
/// starter, or any built-in mode or saved filter.
enum MathFilterChoice: Hashable {
    case starter
    case filter(CleanupFilterSelection)

    static let starterTag = "starter"

    var tag: String {
        switch self {
        case .starter: Self.starterTag
        case .filter(let selection): selection.tag
        }
    }

    init(tag: String) {
        if tag != Self.starterTag, let selection = CleanupFilterSelection(tag: tag) {
            self = .filter(selection)
        } else {
            self = .starter
        }
    }
}

/// Auto's own preferences. They are separate keys, so the hand-picked mode
/// and saved filter stay exactly as they were and come back when Auto is
/// turned off, and a build without Auto reads the same selection.
enum FilterAutoSettings {
    static let enabledKey = "cleanupFilterAutoEnabled"
    static let fallbackKey = "cleanupFilterAutoUnsure"
    static let recognizesMathKey = "cleanupFilterAutoRecognizeMath"
    static let mathMarginKey = "cleanupFilterAutoMathMargin"
    static let mathFilterKey = "cleanupFilterAutoMathFilter"
    static let mathDigitsKey = "cleanupFilterAutoMathDigits"
    static let subjectWordsKey = "cleanupFilterAutoSubjectWords"
    static let everydayWordsKey = "cleanupFilterAutoEverydayWords"

    /// Defaults for Recognize math and science. It is part of Auto, which is
    /// itself off until turned on, so these only act once Auto is on.
    static let defaultRecognizesMath = true
    static let defaultSensitivity = SubjectSignals.Sensitivity.balanced
    static let defaultMathDigits = true
    static let defaultSubjectWords = ["stoichiometry", "eigenvalue"]
    static let defaultEverydayWords = ["groceries", "carpool"]
    /// Words per list, so a pasted essay cannot become a word list.
    static let maximumListWords = 40

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    /// Turns Auto on or off. Turning it on the first time makes the filter
    /// in use its fallback.
    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        if enabled, (defaults.string(forKey: fallbackKey) ?? "").isEmpty {
            defaults.set(CustomCleanupFilterStore.currentSelection(in: defaults).tag, forKey: fallbackKey)
        }
        defaults.set(enabled, forKey: enabledKey)
        if enabled { saveMathStarterIfUsed(in: defaults) }
    }

    // MARK: Recognize math and science

    static func recognizesMath(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: recognizesMathKey) as? Bool ?? defaultRecognizesMath
    }

    static func setRecognizesMath(_ on: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: recognizesMathKey)
        if on { saveMathStarterIfUsed(in: defaults) }
    }

    static func sensitivity(in defaults: UserDefaults = .standard) -> SubjectSignals.Sensitivity {
        (defaults.object(forKey: mathMarginKey) as? Int).map(SubjectSignals.Sensitivity.init(margin:)) ?? defaultSensitivity
    }

    static func setSensitivity(_ sensitivity: SubjectSignals.Sensitivity, in defaults: UserDefaults = .standard) {
        defaults.set(sensitivity.rawValue, forKey: mathMarginKey)
    }

    static func mathFilter(in defaults: UserDefaults = .standard) -> MathFilterChoice {
        MathFilterChoice(tag: defaults.string(forKey: mathFilterKey) ?? MathFilterChoice.starterTag)
    }

    static func setMathFilter(_ choice: MathFilterChoice, in defaults: UserDefaults = .standard) {
        defaults.set(choice.tag, forKey: mathFilterKey)
        saveMathStarterIfUsed(in: defaults)
    }

    static func writesEveryQuantityAsDigits(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: mathDigitsKey) as? Bool ?? defaultMathDigits
    }

    static func setWritesEveryQuantityAsDigits(_ on: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: mathDigitsKey)
    }

    static func subjectWords(in defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: subjectWordsKey) ?? defaultSubjectWords
    }

    static func everydayWords(in defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: everydayWordsKey) ?? defaultEverydayWords
    }

    static func setSubjectWords(_ words: [String], in defaults: UserDefaults = .standard) {
        defaults.set(listWords(words), forKey: subjectWordsKey)
    }

    static func setEverydayWords(_ words: [String], in defaults: UserDefaults = .standard) {
        defaults.set(listWords(words), forKey: everydayWordsKey)
    }

    /// A word list as its settings field shows it.
    static func joinedList(_ words: [String]) -> String {
        words.joined(separator: ", ")
    }

    /// Splits a settings field into words or short phrases, as typed.
    static func parseList(_ text: String) -> [String] {
        FilterTriggers.parse(text)
    }

    private static func listWords(_ words: [String]) -> [String] {
        Array(words.map(FilterTriggers.display).filter { !$0.isEmpty }.prefix(maximumListWords))
    }

    /// Saves the Math & science starter as an ordinary filter the first time
    /// Auto would use it, so it can be seen, edited and learn like any other.
    /// A saved filter already named Math & science, or a full list, leaves
    /// the list alone; the starter's own wording is used then.
    static func saveMathStarterIfUsed(in defaults: UserDefaults) {
        guard isEnabled(in: defaults), recognizesMath(in: defaults), mathFilter(in: defaults) == .starter,
              !CustomCleanupFilterStore.load(from: defaults).contains(where: { $0.id == CustomCleanupFilterStore.mathStarter.id })
        else { return }
        _ = try? CustomCleanupFilterStore.upsert(CustomCleanupFilterStore.mathStarter, in: defaults)
    }

    /// The math filter as a capture, or nil when the saved filter picked for
    /// math was deleted, so a stale choice never guesses another filter.
    static func captureMathFilter(
        _ choice: MathFilterChoice,
        filters: [CustomCleanupFilter],
        defaults: UserDefaults = .standard
    ) -> CapturedFilter? {
        switch choice {
        case .starter:
            let starter = filters.first { $0.id == CustomCleanupFilterStore.mathStarter.id } ?? CustomCleanupFilterStore.mathStarter
            return .custom(starter)
        case .filter(let selection):
            return capture(selection, filters: filters, defaults: defaults)
        }
    }

    static func currentSubjectConfig(
        in defaults: UserDefaults = .standard,
        filters: [CustomCleanupFilter]
    ) -> SubjectAutoConfig? {
        guard recognizesMath(in: defaults),
              let mathFilter = captureMathFilter(mathFilter(in: defaults), filters: filters, defaults: defaults) else { return nil }
        return SubjectAutoConfig(
            mathFilter: mathFilter,
            margin: sensitivity(in: defaults).rawValue,
            subjectWords: subjectWords(in: defaults),
            everydayWords: everydayWords(in: defaults),
            everyQuantityAsDigits: writesEveryQuantityAsDigits(in: defaults)
        )
    }

    /// Auto's fallback. A deleted saved filter falls back to Everyday.
    static func fallback(
        in defaults: UserDefaults = .standard,
        filters: [CustomCleanupFilter]? = nil
    ) -> CleanupFilterSelection {
        let filters = filters ?? CustomCleanupFilterStore.load(from: defaults)
        return fallback(
            tag: defaults.string(forKey: fallbackKey) ?? "",
            manual: CustomCleanupFilterStore.currentSelection(in: defaults, filters: filters),
            filters: filters
        )
    }

    /// An unset fallback is the hand-picked filter; a saved filter that was
    /// deleted is Everyday, so a stale choice never guesses another filter.
    static func fallback(
        tag: String,
        manual: CleanupFilterSelection,
        filters: [CustomCleanupFilter]
    ) -> CleanupFilterSelection {
        switch CleanupFilterSelection(tag: tag) {
        case .custom(let id)? where filters.contains(where: { $0.id == id }):
            return .custom(id)
        case .builtIn(let mode)?:
            return .builtIn(mode)
        case .custom?:
            return .builtIn(.everyday)
        case nil:
            return manual
        }
    }

    static func setFallback(_ selection: CleanupFilterSelection, in defaults: UserDefaults = .standard) {
        defaults.set(selection.tag, forKey: fallbackKey)
    }

    /// The filter a selection means right now, with everything it needs, or
    /// nil for a saved filter that no longer exists.
    static func capture(
        _ selection: CleanupFilterSelection,
        filters: [CustomCleanupFilter],
        defaults: UserDefaults = .standard
    ) -> CapturedFilter? {
        switch selection {
        case .builtIn(let mode):
            return .builtIn(mode, learned: LearnedPreferenceStore.activePreferences(for: mode, in: defaults))
        case .custom(let id):
            return filters.first { $0.id == id }.map(CapturedFilter.custom)
        }
    }

    /// What Auto may choose from for one dictation, or nil when a filter was
    /// picked by hand.
    static func currentConfig(
        in defaults: UserDefaults = .standard
    ) -> FilterAutoConfig? {
        guard isEnabled(in: defaults) else { return nil }
        return config(in: defaults)
    }

    /// What Auto would choose from right now, whether or not it is on. It
    /// only reads preferences: Try a sentence uses it while Auto is off.
    static func config(
        in defaults: UserDefaults = .standard
    ) -> FilterAutoConfig {
        let filters = CustomCleanupFilterStore.load(from: defaults)
        let fallback = capture(fallback(in: defaults, filters: filters), filters: filters, defaults: defaults)
            ?? .builtIn(.everyday, learned: LearnedPreferenceStore.activePreferences(for: .everyday, in: defaults))
        let candidates = filters.filter { $0.triggers.count >= FilterTriggers.minimumDistinctHits || !$0.useIn.isEmpty }
        let subject = currentSubjectConfig(in: defaults, filters: filters)
        var learning = candidates
        for case .custom(let filter)? in [fallback, subject?.mathFilter] where !learning.contains(where: { $0.id == filter.id }) {
            learning.append(filter)
        }
        return FilterAutoConfig(
            candidates: candidates,
            fallback: fallback,
            filterLearned: learning.flatMap { LearnedPreferenceStore.activePreferences(for: .filter($0), in: defaults) },
            subject: subject
        )
    }

    /// Whether a dictation starting now needs its window title: only under
    /// Auto with a saved filter whose Use in rule names title words.
    static func needsWindowTitle(in defaults: UserDefaults = .standard) -> Bool {
        isEnabled(in: defaults)
            && CustomCleanupFilterStore.load(from: defaults).contains { $0.useIn.contains(where: \.hasTitleWords) }
    }

    /// The plan for a dictation starting or stopping now.
    static func currentPlan(
        in defaults: UserDefaults = .standard
    ) -> CleanupFilterPlan {
        if let config = currentConfig(in: defaults) {
            return .auto(config)
        }
        return .manual(CustomCleanupFilterStore.currentSnapshot(in: defaults))
    }
}
