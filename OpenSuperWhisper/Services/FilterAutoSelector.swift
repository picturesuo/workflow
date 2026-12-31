import Foundation

// Auto: lets where a dictation goes and what it says pick its filter. It
// runs on this Mac: no extra provider request. Besides the words it reads
// the app in front and that app's focused window title. The order is fixed,
// so what the person set always beats what Auto guesses:
//
// 1. A filter picked by hand for this dictation is used as-is.
// 2. A saved filter whose Use in rule fits the app and window title the
//    dictation goes to (FilterUseIn). It needs no words, so it is settled as
//    the dictation starts.
// 3. A saved filter at least two of whose different Auto words occur as
//    whole words, when no other filter also reaches two.
// 4. The learner (AutoLearner), when it is at least 60% sure. Only filters
//    it has examples for can win, and a Math & science guess that reads as
//    everyday to SubjectSignals is treated as unsure.
// 5. Otherwise, Auto's When unsure filter.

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
    /// Auto: the learner was not sure enough, so the When unsure filter was used.
    case fallback
    /// Auto: the dictation went to this app, and the rule's title words (not
    /// the window title itself) were in its window title.
    case useIn(app: String, titleWords: String)
    /// Auto, before the learner: the dictation sounded like math or science.
    /// Only rows from earlier versions have it.
    case subject([String])
    /// Auto: the learner picked this filter, this sure, mostly for these cues.
    case learned(filter: String, percent: Int, cues: [String])

    var isAutomatic: Bool { self != .manual }

    /// A short History label, nil for a filter picked by hand.
    var label: String? {
        switch self {
        case .manual: nil
        case .triggers(let phrases): "Auto: mentions \(phrases.joined(separator: ", "))"
        case .fallback: "Auto: unsure"
        case .useIn(let app, let words):
            words.isEmpty ? "Auto: used in \(app)" : "Auto: used in \(app), title has \(words)"
        case .subject(let cues):
            cues.isEmpty ? "Auto: sounds like math" : "Auto: sounds like math: \(cues.prefix(Self.shownCues).joined(separator: ", "))"
        case .learned(let filter, let percent, let cues):
            "Auto: \(filter), \(percent)% sure" + (cues.isEmpty ? "" : ": \(cues.prefix(Self.shownCues).joined(separator: ", "))")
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
            "Auto used its “When unsure” filter: no rule fit, and it was less than \(AutoLearner.thresholdPercent)% sure of any filter."
        case .useIn(let app, let words):
            words.isEmpty
                ? "Auto picked this filter because you dictated into \(app), one of its Use in apps."
                : "Auto picked this filter because you dictated into \(app) in a window whose title has “\(words)”."
        case .subject(let cues):
            "Auto used your math filter because the dictation sounded like math or science"
                + (cues.isEmpty ? "." : ": \(cues.prefix(Self.shownCues).map { "“\($0)”" }.joined(separator: ", ")).")
        case .learned(let filter, let percent, let cues):
            "Auto was \(percent)% sure this is \(filter), from what it learned"
                + (cues.isEmpty ? "." : "; these counted most: \(cues.prefix(Self.shownCues).map { "“\($0)”" }.joined(separator: ", ")).")
        }
    }

    /// The History label stays one line, so only the strongest cues are named.
    static let shownCues = 3
}

extension FilterChoiceReason: Codable {
    private enum CodingKeys: String, CodingKey { case kind, phrases, app, titleWords, filter, percent }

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
        case "learned":
            self = .learned(
                filter: try container.decode(String.self, forKey: .filter),
                percent: try container.decode(Int.self, forKey: .percent),
                cues: try container.decodeIfPresent([String].self, forKey: .phrases) ?? []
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
        case .learned(let filter, let percent, let cues):
            try container.encode("learned", forKey: .kind)
            try container.encode(filter, forKey: .filter)
            try container.encode(percent, forKey: .percent)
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
    /// Saved filters with a Use in rule or enough Auto words to win by rule.
    var candidates: [CustomCleanupFilter]
    var fallback: CapturedFilter
    /// What the saved filters learned about wording, captured with them.
    /// Each one names its filter, so a filter only ever gets its own.
    var filterLearned: [LearnedPreference]
    /// Every filter the learner may pick: the built-ins and the saved filters.
    var learnable: [CapturedFilter]
    /// Where the dictation went, as the learner reads it; nil until known.
    var context: AutoContext?

    init(
        candidates: [CustomCleanupFilter],
        fallback: CapturedFilter,
        filterLearned: [LearnedPreference] = [],
        learnable: [CapturedFilter] = [],
        context: AutoContext? = nil
    ) {
        self.candidates = candidates
        self.fallback = fallback
        self.filterLearned = filterLearned
        self.learnable = learnable
        self.context = context
    }

    private enum CodingKeys: String, CodingKey { case candidates, fallback, filterLearned, learnable, context }

    /// Choices captured before the learner have nothing for it to pick, so
    /// they keep the rules and When unsure they were queued with.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        candidates = try container.decode([CustomCleanupFilter].self, forKey: .candidates)
        fallback = try container.decode(CapturedFilter.self, forKey: .fallback)
        filterLearned = try container.decodeIfPresent([LearnedPreference].self, forKey: .filterLearned) ?? []
        learnable = try container.decodeIfPresent([CapturedFilter].self, forKey: .learnable) ?? []
        context = try container.decodeIfPresent(AutoContext.self, forKey: .context)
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
        func active(_ captured: CapturedFilter) -> CapturedFilter {
            guard case .builtIn(let mode, let learned) = captured else { return captured }
            return .builtIn(mode, learned: LearnedPreferenceStore.stillActive(learned, in: defaults))
        }
        var config = self
        config.fallback = active(fallback)
        config.learnable = learnable.map(active)
        config.filterLearned = LearnedPreferenceStore.stillActive(filterLearned, in: defaults)
        return config
    }
}

extension CapturedFilter {
    /// The same filter's `CleanupFilterSelection.tag`, as the learner names it.
    var tag: String {
        switch self {
        case .builtIn(let mode, _): CleanupFilterSelection.builtIn(mode).tag
        case .custom(let filter): CleanupFilterSelection.custom(filter.id).tag
        }
    }

    var name: String {
        switch self {
        case .builtIn(let mode, _): mode.displayName
        case .custom(let filter): filter.name
        }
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

    /// Settles Auto's Use in check for where the dictation is going, and
    /// keeps the app and title words the learner reads; saved with a
    /// History row, it keeps only the app. Any other plan is unchanged.
    func applying(_ context: DictationContext?) -> CleanupFilterPlan {
        guard case .auto(var config) = self else { return self }
        if let choice = FilterAutoSelector.useInChoice(config, context: context) {
            return .fixed(choice.filter, choice.reason)
        }
        if let context {
            config.context = AutoContext(context)
        }
        return .auto(config)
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
    /// Local: the same captured choices, words and learned counts always give
    /// the same filter, and nothing here leaves this Mac. `context` is for a
    /// dictation whose Use in check is not settled yet, such as Try a sentence.
    static func resolve(
        _ config: FilterAutoConfig,
        text: String,
        context: DictationContext? = nil,
        learner: AutoLearner? = nil
    ) -> FilterChoice {
        if let choice = useInChoice(config, context: context) {
            return choice
        }
        let words = FilterTriggers.words(text)
        let qualifying: [(CustomCleanupFilter, [String])] = config.candidates.compactMap { filter in
            let hits = FilterTriggers.hits(of: filter.triggers, in: words)
            return hits.count >= FilterTriggers.minimumDistinctHits ? (filter, hits) : nil
        }
        if qualifying.count == 1, let (filter, hits) = qualifying.first {
            return FilterChoice(filter: config.snapshot(of: filter), reason: .triggers(hits))
        }
        let place = context.map(AutoContext.init) ?? config.context ?? AutoContext()
        if let (filter, guess) = learnerGuess(config, text: text, context: place, learner: learner ?? AutoLearnedStore.shared.learner()),
           isSwitch(guess, text: text) {
            var snapshot = config.snapshot(of: filter)
            if guess.label == mathLabel {
                snapshot = snapshot.writingEveryQuantityAsDigits(true)
            }
            return FilterChoice(filter: snapshot, reason: .learned(filter: filter.name, percent: guess.percent, cues: guess.cues))
        }
        return FilterChoice(filter: config.fallbackSnapshot, reason: .fallback)
    }

    /// The learner's best filter among those it may pick, sure or not.
    static func learnerGuess(
        _ config: FilterAutoConfig,
        text: String,
        context: AutoContext,
        learner: AutoLearner
    ) -> (filter: CapturedFilter, guess: AutoGuess)? {
        let byTag = Dictionary(config.learnable.map { ($0.tag, $0) }, uniquingKeysWith: { first, _ in first })
        guard let guess = learner.guess(text, context: context, among: Set(byTag.keys)),
              let filter = byTag[guess.label] else { return nil }
        return (filter, guess)
    }

    /// Whether a guess is sure enough to switch: 60% or more, and a Math &
    /// science guess only when the words do not read as everyday, since
    /// everyday text sent to math is the costly mistake.
    static func isSwitch(_ guess: AutoGuess, text: String) -> Bool {
        guard guess.isSure else { return false }
        return guess.label != mathLabel || mathGuard.verdict(text) != .everyday
    }

    static var mathLabel: String { CleanupFilterSelection.custom(CustomCleanupFilterStore.mathStarter.id).tag }

    /// The word lists the guard was measured with on the held-out math set.
    static let mathGuard = SubjectSignals(subjectWords: ["stoichiometry", "eigenvalue"], everydayWords: ["groceries", "carpool"])

    /// Check 2: the saved filter one of whose Use in rules fits the context.
    static func useInChoice(_ config: FilterAutoConfig, context: DictationContext?) -> FilterChoice? {
        guard let (filter, rule) = FilterUseIn.match(among: config.candidates, context: context) else { return nil }
        return FilterChoice(
            filter: config.snapshot(of: filter),
            reason: .useIn(app: rule.appName, titleWords: rule.hasTitleWords ? FilterTriggers.display(rule.titleWords) : "")
        )
    }
}

/// Auto's own preferences. They are separate keys, so the hand-picked mode
/// and saved filter stay exactly as they were and come back when Auto is
/// turned off.
enum FilterAutoSettings {
    static let enabledKey = "cleanupFilterAutoEnabled"
    static let fallbackKey = "cleanupFilterAutoUnsure"
    /// A filter picked by hand while Auto is on, for the next dictation only.
    static let nextPickKey = "cleanupFilterAutoNextPick"
    /// Set once Auto was turned on for the learner, so a later Off stays off.
    static let turnedOnKey = "cleanupFilterAutoLearnerTurnedOn"

    static let defaultEnabled = true

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? defaultEnabled
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
        if enabled {
            saveMathStarterIfMissing(in: defaults)
        } else {
            defaults.removeObject(forKey: nextPickKey)
        }
    }

    /// Turns Auto on once on every install, new or one that had it off, when
    /// the learner arrives. The hand-picked filter stays saved, one switch away.
    static func turnOnOnce(in defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: turnedOnKey) else { return }
        defaults.set(true, forKey: turnedOnKey)
        setEnabled(true, in: defaults)
    }

    // MARK: Picked for the next dictation

    /// The filter picked by hand for the next dictation, while Auto is on.
    static func nextPick(in defaults: UserDefaults = .standard) -> CleanupFilterSelection? {
        guard isEnabled(in: defaults), let tag = defaults.string(forKey: nextPickKey),
              let selection = CleanupFilterSelection(tag: tag) else { return nil }
        if case .custom(let id) = selection, !CustomCleanupFilterStore.load(from: defaults).contains(where: { $0.id == id }) {
            return nil
        }
        return selection
    }

    static func setNextPick(_ selection: CleanupFilterSelection?, in defaults: UserDefaults = .standard) {
        if let selection {
            defaults.set(selection.tag, forKey: nextPickKey)
        } else {
            defaults.removeObject(forKey: nextPickKey)
        }
    }

    /// The next dictation's pick, which it uses up: Auto picks again after it.
    static func takeNextPick(in defaults: UserDefaults = .standard) -> CleanupFilterSelection? {
        let pick = nextPick(in: defaults)
        defaults.removeObject(forKey: nextPickKey)
        return pick
    }

    /// Set once the Math & science starter was saved, so a deleted one is
    /// not saved again.
    static let mathStarterSavedKey = "cleanupFilterMathStarterSaved"

    /// Saves the Math & science starter as an ordinary filter the first time
    /// Auto is turned on, so the filter Auto can pick for math can be seen,
    /// edited and learn like any other. Deleting it stops Auto picking it.
    static func saveMathStarterIfMissing(in defaults: UserDefaults) {
        guard !defaults.bool(forKey: mathStarterSavedKey) else { return }
        if !CustomCleanupFilterStore.load(from: defaults).contains(where: { $0.id == CustomCleanupFilterStore.mathStarter.id }) {
            guard (try? CustomCleanupFilterStore.upsert(CustomCleanupFilterStore.mathStarter, in: defaults)) != nil else { return }
        }
        defaults.set(true, forKey: mathStarterSavedKey)
    }

    // MARK: When unsure

    static func fallback(
        in defaults: UserDefaults = .standard,
        filters: [CustomCleanupFilter]? = nil
    ) -> CleanupFilterSelection {
        fallback(
            tag: defaults.string(forKey: fallbackKey) ?? "",
            filters: filters ?? CustomCleanupFilterStore.load(from: defaults)
        )
    }

    /// Everyday until another is chosen, and when the chosen saved filter was
    /// deleted, so a stale choice never guesses another filter.
    static func fallback(
        tag: String,
        filters: [CustomCleanupFilter]
    ) -> CleanupFilterSelection {
        switch CleanupFilterSelection(tag: tag) {
        case .custom(let id)? where filters.contains(where: { $0.id == id }):
            return .custom(id)
        case .builtIn(let mode)?:
            return .builtIn(mode)
        case .custom?, nil:
            return .builtIn(.everyday)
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

    /// What Auto may choose from for one dictation, or nil when Auto is off
    /// or a filter was picked by hand for it.
    static func currentConfig(
        in defaults: UserDefaults = .standard
    ) -> FilterAutoConfig? {
        guard isEnabled(in: defaults), nextPick(in: defaults) == nil else { return nil }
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
        let learnable = CleanupMode.allCases.map {
            CapturedFilter.builtIn($0, learned: LearnedPreferenceStore.activePreferences(for: $0, in: defaults))
        } + filters.map(CapturedFilter.custom)
        return FilterAutoConfig(
            candidates: filters.filter { $0.triggers.count >= FilterTriggers.minimumDistinctHits || !$0.useIn.isEmpty },
            fallback: fallback,
            filterLearned: filters.flatMap { LearnedPreferenceStore.activePreferences(for: .filter($0), in: defaults) },
            learnable: learnable
        )
    }

    /// Whether a dictation starting now needs its window title: under Auto
    /// the learner reads it, and a hand pick teaches Auto with it.
    static func needsWindowTitle(in defaults: UserDefaults = .standard) -> Bool {
        isEnabled(in: defaults)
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
