import CryptoKit
import Foundation

// Preference learning compares a finished document the user pastes with the
// dictations WorkFlow produced for it, and keeps only reusable, validated
// style preferences for the built-in mode or saved filter each dictation was
// made with. Nothing here trains a model. Everything is local and
// deterministic except the single classification request the session sends.

/// Which built-in mode or saved filter History recorded for a dictation.
enum CorrectionProvenance: Hashable, Sendable {
    /// A built-in mode recorded with the dictation.
    case mode(CleanupMode)
    /// A saved filter recorded with the dictation.
    case filter(UUID)
    /// A saved filter whose identity History did not record.
    case unknownFilter
    /// Older History that recorded no mode at all.
    case unrecorded
}

/// What a learned preference belongs to: a built-in mode, or a saved filter.
/// Identity is the mode or the filter id; a filter's name, base mode, and
/// digits choice are carried along for prompts and contract checks.
struct LearningTarget: Hashable, Sendable {
    let mode: CleanupMode
    let filterID: UUID?
    let filterName: String?
    let filterWritesDigits: Bool

    static func mode(_ mode: CleanupMode) -> LearningTarget {
        LearningTarget(mode: mode, filterID: nil, filterName: nil, filterWritesDigits: false)
    }

    static func filter(_ filter: CustomCleanupFilter) -> LearningTarget {
        LearningTarget(mode: filter.baseMode, filterID: filter.id, filterName: filter.name, filterWritesDigits: filter.writesDigits)
    }

    var isFilter: Bool { filterID != nil }

    /// Stable key for stored evidence: the mode's raw value for built-ins, so
    /// what earlier versions stored keeps its meaning.
    var storageKey: String { filterID.map { "filter:" + $0.uuidString } ?? mode.rawValue }

    /// "Writing" or "Lab report".
    var displayName: String { filterName ?? mode.displayName }

    /// "Writing mode" or "the Lab report filter".
    var phrase: String { filterName.map { "the \($0) filter" } ?? "\(mode.displayName) mode" }

    static func == (lhs: LearningTarget, rhs: LearningTarget) -> Bool { lhs.storageKey == rhs.storageKey }
    func hash(into hasher: inout Hasher) { hasher.combine(storageKey) }
}

/// One completed dictation that a finished document may contain.
struct CorrectionCandidate: Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    /// The text WorkFlow produced for the dictation.
    let emitted: String
    /// What cleanup received; nil for legacy History, which kept no original.
    let cleanupInput: String?
    let recognizer: String?
    /// The mode or filter the dictation was made with, as recorded.
    let provenance: CorrectionProvenance

    var isLegacy: Bool { cleanupInput == nil }

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        emitted: String,
        cleanupInput: String? = nil,
        recognizer: String? = nil,
        provenance: CorrectionProvenance = .unrecorded
    ) {
        self.id = id
        self.timestamp = timestamp
        self.emitted = emitted
        self.cleanupInput = cleanupInput
        self.recognizer = recognizer
        self.provenance = provenance
    }

    /// New dictations use their first emitted text and original input, even if
    /// History was regenerated since. Rows without evidence are legacy: their
    /// saved text is the only thing known, and no original words are invented.
    init?(recording: Recording, source: DictationSource?) {
        if let source, let emitted = source.emittedText, let recognizer = source.recognizerText {
            let provenance: CorrectionProvenance = if let id = source.filterID {
                .filter(id)
            } else if source.filterName != nil {
                .unknownFilter
            } else {
                .mode(source.selectedMode)
            }
            self.init(
                id: recording.id,
                timestamp: recording.timestamp,
                emitted: emitted,
                cleanupInput: source.cleanupInput,
                recognizer: recognizer,
                provenance: provenance
            )
        } else {
            // Legacy rows name a saved filter but never recorded which one.
            let provenance: CorrectionProvenance = if recording.cleanupFilterName != nil {
                .unknownFilter
            } else if let mode = recording.cleanupMode {
                .mode(mode)
            } else {
                .unrecorded
            }
            self.init(
                id: recording.id,
                timestamp: recording.timestamp,
                emitted: recording.transcription,
                provenance: provenance
            )
        }
        guard !emitted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    }

    /// Words in the dictation, which decides whether it can ever match.
    var wordCount: Int { CorrectionText.words(emitted).count }
}

/// A reusable style preference from a closed set of kinds. Its instruction is
/// a fixed template; only a validated short word or phrase is ever taken from
/// the user's text, so a document can never add free-form model instructions.
struct LearnedPreference: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case spelling
        case removeFiller = "remove_filler"
        case keepWord = "keep_word"
        case semicolonJoin = "semicolon_join"
        case connectedSentences = "connected_sentences"
        case inlineEnumeration = "inline_enumeration"
        case digits
        case percentSign = "percent_sign"
        case numberWords = "number_words"
        case contractions
        case noContractions = "no_contractions"

        var conflicting: Kind? {
            switch self {
            case .digits: .numberWords
            case .numberWords: .digits
            case .contractions: .noContractions
            case .noContractions: .contractions
            case .removeFiller: .keepWord
            case .keepWord: .removeFiller
            default: nil
            }
        }
    }

    /// Where the corrected words came from, so recognition fixes, undone
    /// cleanup changes, and the user's own revisions stay distinguishable.
    enum Origin: String, Codable, Sendable {
        /// The recognizer's words, which cleanup kept and the user corrected.
        case recognition
        /// The user undid a change cleanup made.
        case cleanup
        /// The user's own revision of the emitted text.
        case finalEdit = "final_edit"

        var label: String {
            switch self {
            case .recognition: "Recognition fix"
            case .cleanup: "Undid a cleanup change"
            case .finalEdit: "Your edit"
            }
        }
    }

    var id = UUID()
    /// The built-in mode, or for a saved filter the mode it was based on.
    let mode: CleanupMode
    let kind: Kind
    /// The spelling to replace, or the word for filler kinds.
    let from: String?
    /// The preferred spelling.
    let to: String?
    var isEnabled = true
    var origin: Origin
    /// Fingerprints of the supporting edits; never their text.
    var evidence: [String]
    /// True when every supporting edit came from legacy History.
    var fromLegacyOnly: Bool
    var learnedAt: Date
    var updatedAt: Date
    /// The saved filter this belongs to; nil for a built-in mode.
    var filterID: UUID? = nil
    /// History rows the supporting edits came from; never their text.
    var sourceRecordingIDs: [UUID] = []
    /// Names of the finished documents the supporting edits were found in,
    /// never their paths or text. Empty for pasted writing and for
    /// preferences learned before WorkFlow kept the names.
    var sourceFileNames: [String] = []

    enum CodingKeys: String, CodingKey {
        case id, mode, kind, from, to, isEnabled, origin, evidence, fromLegacyOnly, learnedAt, updatedAt
        case filterID, sourceRecordingIDs, sourceFileNames
    }

    static let maximumSourceFileNames = 5
    static let maximumSourceFileNameLength = 80

    /// A document's name as kept with a preference: its last path
    /// component, on one line and cut to the length limit, or nil.
    static func sourceFileName(_ value: String) -> String? {
        let name = (value as NSString).lastPathComponent
            .split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        return String(name.prefix(maximumSourceFileNameLength))
    }

    /// `current` followed by the new names it lacks, as kept: the newest
    /// `maximumSourceFileNames`.
    static func sourceFileNames(_ current: [String], adding names: [String]) -> [String] {
        var result: [String] = []
        for name in (current + names).compactMap(sourceFileName) where !result.contains(name) {
            result.append(name)
        }
        return Array(result.suffix(maximumSourceFileNames))
    }

    var target: LearningTarget { LearningTarget(mode: mode, filterID: filterID, filterName: nil, filterWritesDigits: false) }

    var formatsNumbers: Bool { kind == .digits || kind == .percentSign }

    var key: String { [kind.rawValue, from?.lowercased() ?? "", to ?? ""].joined(separator: "|") }

    /// Why a kept preference no longer applies under the current contract.
    enum Inactivity: Equatable, Sendable {
        /// A spelling that changes letters, so it may change a word or a name.
        case wordChange
        /// Removing a word that is often content, such as "like" or "right".
        case ambiguousFiller
    }

    /// Preferences learned before the current contract stay listed, but do
    /// not apply, until the person converts or deletes them.
    var inactivity: Inactivity? {
        switch kind {
        case .spelling:
            guard let from, let to else { return nil }
            return CorrectionText.isOrthographicChange(from: from, to: to) ? nil : .wordChange
        case .removeFiller:
            guard let from else { return nil }
            return Self.removableFillers.contains(from.lowercased()) ? nil : .ambiguousFiller
        default:
            return nil
        }
    }

    /// Well formed and within what is learned and applied automatically now.
    var isApplicable: Bool { isWellFormed && inactivity == nil }

    var instruction: String {
        switch kind {
        case .spelling: "Write “\(from ?? "")” as “\(to ?? "")”."
        case .removeFiller: "Remove the filler word “\(from ?? "")”."
        case .keepWord: "Keep the informal word “\(from ?? "")” where the speaker says it."
        case .semicolonJoin: "Join closely related clauses with a semicolon rather than starting a new sentence."
        case .connectedSentences: "Keep long, connected sentences; do not split them into short ones."
        case .inlineEnumeration: "Mark spoken enumerations inline as (1), (2) within the sentence; never make a list."
        case .digits: "Write numerical quantities as digits without changing any value."
        case .percentSign: "Write “percent” after a number as the % sign."
        case .numberWords: "Spell out numbers as words without changing any value."
        case .contractions: "Use contractions such as “don't” and “it's”."
        case .noContractions: "Avoid contractions; write “do not” and “it is”."
        }
    }

    /// A preference the mode's own contract already guarantees, or contradicts.
    static func isRedundant(_ kind: Kind, in mode: CleanupMode) -> Bool {
        switch (mode, kind) {
        case (.homework, .digits), (.homework, .percentSign),
             (.writing, .inlineEnumeration), (.writing, .connectedSentences):
            true
        default:
            false
        }
    }

    /// The same for a target: a saved filter that writes digits already
    /// formats numbers on this Mac.
    static func isRedundant(_ kind: Kind, in target: LearningTarget) -> Bool {
        isRedundant(kind, in: target.mode) || (target.filterWritesDigits && (kind == .digits || kind == .percentSign))
    }

    static func isAllowed(_ kind: Kind, in mode: CleanupMode) -> Bool {
        // Homework writes quantities as digits by request; edits cannot undo that.
        !(mode == .homework && kind == .numberWords)
    }

    static func isAllowed(_ kind: Kind, in target: LearningTarget) -> Bool {
        isAllowed(kind, in: target.mode) && !(target.filterWritesDigits && kind == .numberWords)
    }

    /// Words the filler kinds may name. Anything else is a content edit.
    static let fillerWords: Set<String> = [
        "um", "uh", "erm", "hmm", "like", "basically", "actually", "literally", "just",
        "so", "really", "right", "okay", "ok", "well", "anyway", "you know", "i mean",
        "kind of", "sort of"
    ]

    /// Fillers whose removal is learned automatically. The others ("like",
    /// "right", "just", "so", "well", "actually", ...) are often content
    /// ("I like it", "turn right"), and no check can tell a filler use from a
    /// content use, so removing them is never learned. Restoring any of them
    /// (keep_word) is still learned, since that keeps what the speaker said.
    static let removableFillers: Set<String> = ["um", "uh", "erm", "hmm", "basically", "you know", "i mean"]

    static let maximumPhraseLength = 40
    static let maximumPhraseWords = 4

    /// A short word or phrase safe to place in a fixed template, or nil.
    static func sanitizedPhrase(_ value: String?) -> String? {
        guard let value else { return nil }
        let phrase = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !phrase.isEmpty, phrase.count <= maximumPhraseLength,
              phrase.split(separator: " ").count <= maximumPhraseWords,
              phrase.contains(where: \.isLetter),
              phrase.allSatisfy({ $0.isLetter || $0.isNumber || " -'’".contains($0) }) else { return nil }
        return phrase
    }

    /// Re-checks a stored or proposed preference against the closed contract
    /// for what may be kept. A spelling that trades meaning is never kept;
    /// `isApplicable` decides what applies.
    var isWellFormed: Bool {
        switch kind {
        case .spelling:
            guard let from, let to, Self.sanitizedPhrase(from) == from, Self.sanitizedPhrase(to) == to,
                  from != to else { return false }
            return CorrectionText.isRespelling(from: from, to: to)
        case .removeFiller, .keepWord:
            guard let from, Self.sanitizedPhrase(from) == from, to == nil else { return false }
            return Self.fillerWords.contains(from.lowercased())
        default:
            return from == nil && to == nil
        }
    }
}

extension LearnedPreference {
    /// Preferences saved before saved filters or source tracking existed
    /// decode as built-in preferences with no recorded sources.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        mode = try container.decode(CleanupMode.self, forKey: .mode)
        kind = try container.decode(Kind.self, forKey: .kind)
        from = try container.decodeIfPresent(String.self, forKey: .from)
        to = try container.decodeIfPresent(String.self, forKey: .to)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        origin = try container.decode(Origin.self, forKey: .origin)
        evidence = try container.decode([String].self, forKey: .evidence)
        fromLegacyOnly = try container.decode(Bool.self, forKey: .fromLegacyOnly)
        learnedAt = try container.decode(Date.self, forKey: .learnedAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        filterID = try container.decodeIfPresent(UUID.self, forKey: .filterID)
        sourceRecordingIDs = try container.decodeIfPresent([UUID].self, forKey: .sourceRecordingIDs) ?? []
        sourceFileNames = try container.decodeIfPresent([String].self, forKey: .sourceFileNames) ?? []
    }
}

/// Learned preferences per built-in mode and saved filter, kept in
/// preferences on this Mac.
/// Every write starts from a fresh load, so a cancelled or late request can
/// never overwrite a reset or an edit made meanwhile.
enum LearnedPreferenceStore {
    static let dataKey = "learnedPreferencesData"
    static let enabledKey = "correctionLearningEnabled"
    /// Fingerprints of edits already classified per mode or filter, accepted
    /// or not, so a repeated document is never sent again.
    static let reviewedKey = "learnedPreferencesReviewedEdits"
    static let maximumReviewedPerMode = 500
    static let maximumRulesPerMode = 12
    static let maximumEvidencePerRule = 40

    struct MergeResult: Equatable {
        var added: [LearnedPreference] = []
        var reinforced: [LearnedPreference] = []
        var replaced: [LearnedPreference] = []
        var skippedForLimit = 0
        var skippedForLimitKeys: Set<String> = []
        var unchanged = 0
    }

    static func isLearningEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    static func setLearningEnabled(_ value: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: enabledKey)
    }

    static func load(from defaults: UserDefaults = .standard) -> [LearnedPreference] {
        preferences(from: defaults.data(forKey: dataKey))
    }

    static func preferences(from data: Data?) -> [LearnedPreference] {
        sanitized(SavedList.read(ReadableEntries<LearnedPreference>.self, from: data).list?.values ?? [])
    }

    static func save(_ preferences: [LearnedPreference], to defaults: UserDefaults = .standard) {
        SavedList.save(
            sanitized(preferences), over: ReadableEntries<LearnedPreference>.self, current: load(from: defaults),
            forKey: dataKey, in: defaults
        )
    }

    /// Everything kept for a built-in mode, including preferences that no
    /// longer apply.
    static func preferences(for mode: CleanupMode, in defaults: UserDefaults = .standard) -> [LearnedPreference] {
        preferences(for: .mode(mode), in: defaults)
    }

    static func preferences(for target: LearningTarget, in defaults: UserDefaults = .standard) -> [LearnedPreference] {
        load(from: defaults).filter { $0.target == target }
    }

    /// What cleanup applies for a mode now: nothing while learning is off.
    static func activePreferences(for mode: CleanupMode, in defaults: UserDefaults = .standard) -> [LearnedPreference] {
        activePreferences(for: .mode(mode), in: defaults)
    }

    static func activePreferences(for target: LearningTarget, in defaults: UserDefaults = .standard) -> [LearnedPreference] {
        guard isLearningEnabled(in: defaults) else { return [] }
        return preferences(for: target, in: defaults).filter { $0.isEnabled && $0.isApplicable }
    }

    /// The captured preferences a regeneration may still use: only those the
    /// person has not deleted, switched off, or reset since, and nothing
    /// learned after the dictation.
    static func stillActive(_ captured: [LearnedPreference], in defaults: UserDefaults = .standard) -> [LearnedPreference] {
        guard isLearningEnabled(in: defaults), !captured.isEmpty else { return [] }
        let stored = load(from: defaults)
        let active = Set(stored.filter { $0.isEnabled && $0.isApplicable }.map { "\($0.target.storageKey)|\($0.key)" })
        return captured.filter { active.contains("\($0.target.storageKey)|\($0.key)") }
    }

    static func setEnabled(_ id: UUID, _ isEnabled: Bool, in defaults: UserDefaults = .standard) {
        var values = load(from: defaults)
        guard let index = values.firstIndex(where: { $0.id == id }) else { return }
        values[index].isEnabled = isEnabled
        save(values, to: defaults)
    }

    static func delete(_ id: UUID, in defaults: UserDefaults = .standard) {
        save(load(from: defaults).filter { $0.id != id }, to: defaults)
    }

    static func reset(_ mode: CleanupMode, in defaults: UserDefaults = .standard) {
        reset(.mode(mode), in: defaults)
    }

    static func reset(_ target: LearningTarget, in defaults: UserDefaults = .standard) {
        save(load(from: defaults).filter { $0.target != target }, to: defaults)
        var reviewed = reviewedEdits(in: defaults)
        reviewed[target.storageKey] = nil
        defaults.set(reviewed, forKey: reviewedKey)
    }

    /// A deleted saved filter takes what it learned with it.
    static func removeFilter(_ id: UUID, in defaults: UserDefaults = .standard) {
        let target = LearningTarget(mode: .everyday, filterID: id, filterName: nil, filterWritesDigits: false)
        guard load(from: defaults).contains(where: { $0.filterID == id }) || reviewedEdits(in: defaults)[target.storageKey] != nil else { return }
        reset(target, in: defaults)
    }

    /// Fingerprints of edits already learned from or classified for a target.
    static func knownEvidence(for mode: CleanupMode, in defaults: UserDefaults = .standard) -> Set<String> {
        knownEvidence(for: .mode(mode), in: defaults)
    }

    static func knownEvidence(for target: LearningTarget, in defaults: UserDefaults = .standard) -> Set<String> {
        Set(preferences(for: target, in: defaults).flatMap(\.evidence))
            .union(reviewedEdits(in: defaults)[target.storageKey] ?? [])
    }

    static func markReviewed(_ fingerprints: [String], for mode: CleanupMode, in defaults: UserDefaults = .standard) {
        markReviewed(fingerprints, for: .mode(mode), in: defaults)
    }

    static func markReviewed(_ fingerprints: [String], for target: LearningTarget, in defaults: UserDefaults = .standard) {
        var reviewed = reviewedEdits(in: defaults)
        let current = reviewed[target.storageKey] ?? []
        let fresh = fingerprints.filter { !current.contains($0) }
        reviewed[target.storageKey] = Array((current + fresh).suffix(maximumReviewedPerMode))
        defaults.set(reviewed, forKey: reviewedKey)
    }

    private static func reviewedEdits(in defaults: UserDefaults) -> [String: [String]] {
        defaults.dictionary(forKey: reviewedKey) as? [String: [String]] ?? [:]
    }

    @discardableResult
    static func merge(
        _ learned: [LearnedPreference],
        into mode: CleanupMode,
        now: Date = Date(),
        in defaults: UserDefaults = .standard
    ) -> MergeResult {
        merge(learned, into: .mode(mode), now: now, in: defaults)
    }

    /// Adds or reinforces preferences for one target. Only preferences within
    /// the current contract are added or reinforced.
    @discardableResult
    static func merge(
        _ learned: [LearnedPreference],
        into target: LearningTarget,
        now: Date = Date(),
        in defaults: UserDefaults = .standard
    ) -> MergeResult {
        var values = load(from: defaults)
        var result = MergeResult()
        for preference in learned where preference.target == target && preference.isApplicable {
            if let index = values.firstIndex(where: { $0.target == target && $0.key == preference.key }) {
                let known = Set(values[index].evidence)
                let fresh = preference.evidence.filter { !known.contains($0) }
                guard !fresh.isEmpty else {
                    result.unchanged += 1
                    continue
                }
                values[index].evidence = Array((values[index].evidence + fresh).suffix(maximumEvidencePerRule))
                let sources = values[index].sourceRecordingIDs
                values[index].sourceRecordingIDs = Array((sources + preference.sourceRecordingIDs.filter { !sources.contains($0) })
                    .suffix(maximumEvidencePerRule))
                values[index].sourceFileNames = LearnedPreference.sourceFileNames(
                    values[index].sourceFileNames, adding: preference.sourceFileNames
                )
                values[index].fromLegacyOnly = values[index].fromLegacyOnly && preference.fromLegacyOnly
                values[index].updatedAt = now
                result.reinforced.append(values[index])
                continue
            }
            // The newer habit replaces a contradicting one for the same target.
            let conflicts = values.filter {
                $0.target == target && $0.kind == preference.kind.conflicting
                    && ($0.from?.lowercased() == preference.from?.lowercased())
            }
            if !conflicts.isEmpty {
                let ids = Set(conflicts.map(\.id))
                values.removeAll { ids.contains($0.id) }
                result.replaced.append(contentsOf: conflicts)
            }
            guard values.filter({ $0.target == target }).count < maximumRulesPerMode else {
                result.skippedForLimit += 1
                result.skippedForLimitKeys.insert(preference.key)
                continue
            }
            var added = preference
            added.learnedAt = now
            added.updatedAt = now
            values.append(added)
            result.added.append(added)
        }
        save(values, to: defaults)
        return result
    }

    static func sanitized(_ values: [LearnedPreference]) -> [LearnedPreference] {
        var seen = Set<String>()
        var perTarget: [String: Int] = [:]
        var result: [LearnedPreference] = []
        for var value in values where value.isWellFormed && LearnedPreference.isAllowed(value.kind, in: value.mode) {
            let scope = value.target.storageKey
            guard seen.insert("\(scope)|\(value.key)").inserted,
                  perTarget[scope, default: 0] < maximumRulesPerMode else { continue }
            value.evidence = Array(value.evidence.suffix(maximumEvidencePerRule))
            value.sourceRecordingIDs = Array(value.sourceRecordingIDs.suffix(maximumEvidencePerRule))
            value.sourceFileNames = LearnedPreference.sourceFileNames([], adding: value.sourceFileNames)
            perTarget[scope, default: 0] += 1
            result.append(value)
        }
        return result
    }
}

// MARK: - Text and alignment

struct CorrectionToken: Equatable {
    let text: String
    /// Lowercased, with curly apostrophes and quotes made straight.
    let key: String
    /// The same with case kept, so a capitalization edit is visible.
    var exactKey: String { text.replacingOccurrences(of: "’", with: "'") }
    let isWord: Bool
    let range: Range<String.Index>
}

enum CorrectionText {
    private static let tokenPattern = try! NSRegularExpression(
        pattern: #"[\p{L}\p{N}]+(?:['’][\p{L}]+)*|[^\s\p{L}\p{N}]"#
    )

    static func tokens(_ text: String) -> [CorrectionToken] {
        tokenPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let value = String(text[range])
            let isWord = value.first.map { $0.isLetter || $0.isNumber } ?? false
            return CorrectionToken(text: value, key: normalized(value), isWord: isWord, range: range)
        }
    }

    static func normalized(_ value: String) -> String {
        value.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
    }

    static func words(_ text: String) -> [String] {
        tokens(text).filter(\.isWord).map(\.key)
    }

    /// Letters and digits only, lowercased: "long-term" and "long term" match.
    static func letters(_ text: String) -> String {
        String(normalized(text).filter { $0.isLetter || $0.isNumber })
    }

    /// A respelling rather than a rewording: "key board" → "keyboard",
    /// "recieve" → "receive", "get hub" → "GitHub". It never changes a number,
    /// a negation, or a contraction, and never trades a word for one the
    /// checks know means something else: another weekday or month, a
    /// look-alike ("accept" → "except"), or its counterpart by a polarity
    /// prefix or suffix ("possible" → "impossible", "include" → "exclude",
    /// "careful" → "careless"). Letters alone cannot tell "Smyth" → "Smith"
    /// or "lunch" → "launch" from a misspelling, so only the orthographic
    /// subset is ever learned automatically.
    static func isRespelling(from: String, to: String) -> Bool {
        let source = letters(from)
        let target = letters(to)
        guard !source.isEmpty, !target.isEmpty,
              source.filter(\.isNumber) == target.filter(\.isNumber),
              CleanupGuard.negationCount(in: from) == CleanupGuard.negationCount(in: to),
              apostrophes(in: from) == apostrophes(in: to) else { return false }
        if source == target { return from != to }
        guard min(source.count, target.count) >= 4,
              numberValues(from) == numberValues(to),
              !tradesMeaning(words(from), words(to)) else { return false }
        let distance = editDistance(Array(source), Array(target))
        return Double(distance) / Double(max(source.count, target.count)) <= 0.34
    }

    /// The same letters written another way: spacing, hyphenation, or
    /// capitalization only ("note book" → "notebook", "iphone" → "iPhone").
    /// These are the only spellings learned automatically.
    static func isOrthographicChange(from: String, to: String) -> Bool {
        letters(from) == letters(to) && isRespelling(from: from, to: to)
    }

    /// A respelling that changes letters, so it may change a word or a name
    /// ("lunch" → "launch", "Anna" → "Anne"). Never learned on its own; the
    /// person may add it to Vocabulary.
    static func isWordChange(from: String, to: String) -> Bool {
        letters(from) != letters(to) && isRespelling(from: from, to: to)
    }

    private static func apostrophes(in text: String) -> Int {
        text.filter { $0 == "'" || $0 == "’" }.count
    }

    private static let calendarWords: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december"
    ]

    /// Words close enough in letters to pass for a respelling of each other.
    private static let lookAlikes: Set<Set<String>> = [
        ["accept", "except"], ["affect", "effect"], ["then", "than"], ["loose", "lose"], ["quiet", "quite"],
        ["were", "where"], ["advice", "advise"], ["hire", "fire"], ["later", "latter"], ["weather", "whether"],
        ["desert", "dessert"], ["principal", "principle"], ["complement", "compliment"],
        ["stationary", "stationery"], ["breath", "breathe"], ["elicit", "illicit"], ["eminent", "imminent"],
        ["discreet", "discrete"], ["council", "counsel"], ["personal", "personnel"], ["precede", "proceed"],
        ["formally", "formerly"], ["allusion", "illusion"], ["adverse", "averse"], ["cite", "site"]
    ]

    /// Prefixes and suffixes that turn a word into its opposite or its
    /// counterpart; the empty string stands for the bare word.
    private static let polarityPrefixes: Set<String> = [
        "", "un", "in", "im", "il", "ir", "dis", "non", "a", "anti", "de", "ex", "as", "des",
        "max", "min", "up", "down", "out", "over", "under", "pre", "post"
    ]
    private static let polaritySuffixes: Set<String> = ["", "ful", "less"]

    private static func tradesMeaning(_ from: [String], _ to: [String]) -> Bool {
        guard from.count == to.count else { return false }
        return zip(from, to).contains { a, b in
            a != b && ((calendarWords.contains(a) && calendarWords.contains(b))
                || lookAlikes.contains([a, b])
                || isPolarityCounterpart(a, b))
        }
    }

    private static func isPolarityCounterpart(_ a: String, _ b: String) -> Bool {
        let stem = zip(a.reversed(), b.reversed()).prefix { $0 == $1 }.count
        if stem >= 4, polarityPrefixes.contains(String(a.dropLast(stem))),
           polarityPrefixes.contains(String(b.dropLast(stem))) {
            return true
        }
        let root = zip(a, b).prefix { $0 == $1 }.count
        return root >= 3 && polaritySuffixes.contains(String(a.dropFirst(root)))
            && polaritySuffixes.contains(String(b.dropFirst(root)))
    }

    static func editDistance(_ first: [Character], _ second: [Character]) -> Int {
        guard !first.isEmpty else { return second.count }
        guard !second.isEmpty else { return first.count }
        var previous = Array(0...second.count)
        for (i, a) in first.enumerated() {
            var current = [i + 1] + Array(repeating: 0, count: second.count)
            for (j, b) in second.enumerated() {
                current[j + 1] = min(previous[j + 1] + 1, current[j] + 1, previous[j] + (a == b ? 0 : 1))
            }
            previous = current
        }
        return previous[second.count]
    }

    /// Every numeric value written as digits or as number words.
    static func numberValues(_ text: String) -> Set<String> {
        let spoken = SpokenNumberParser.parse(text)
        let digits = try! NSRegularExpression(pattern: #"\d+(?:[.,:]\d+)*"#)
        let found = digits.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]).replacingOccurrences(of: ",", with: "") }
        }
        return spoken.values.union(spoken.digitSequences).union(found)
    }

    static func joined(_ tokens: ArraySlice<CorrectionToken>, in text: String) -> String {
        guard let first = tokens.first, let last = tokens.last else { return "" }
        return String(text[first.range.lowerBound..<last.range.upperBound])
    }
}

/// One local difference between what WorkFlow emitted and what the user kept.
struct CorrectionEdit: Equatable, Sendable {
    var number = 0
    let candidateID: UUID
    let emitted: String
    let final: String
    let before: String
    let after: String
    let origin: LearnedPreference.Origin
    let isLegacy: Bool
    /// What cleanup received at this spot, for new dictations only.
    let cleanupInput: String?
    let documentPosition: Int

    var fingerprint: String {
        let value = [candidateID.uuidString, CorrectionText.normalized(emitted), CorrectionText.normalized(final)]
            .joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(value.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    fileprivate var matchKey: String {
        "\(documentPosition)|\(CorrectionText.normalized(emitted))|\(CorrectionText.normalized(final))"
    }
}

/// A matched edit that is never sent or learned, and why.
struct CorrectionExclusion: Equatable, Sendable {
    enum Reason: String, Equatable, Sendable {
        /// More than a few words changed: a rewrite, not a habit.
        case tooLong
        /// Inside quotation marks, so not the person's own wording.
        case quoted
        /// Words added across a line break may be a column or heading.
        case crossesLine
        case changesNegation
        case changesValue
        /// A word swapped for another ("lunch" → "launch"): the person may
        /// add it to Vocabulary, but it is never learned on its own.
        case wordChange
        /// Repeated takes made with different modes or filters.
        case mixedScope
    }

    let candidateID: UUID
    let emitted: String
    let final: String
    let before: String
    let after: String
    let documentPosition: Int
    let reason: Reason
}

struct CorrectionAlignment: Equatable {
    struct Passage: Equatable {
        let candidateID: UUID
        let isLegacy: Bool
        let provenance: CorrectionProvenance
        let documentTokens: Range<Int>
        let matchedWords: Int
        let similarity: Double
        var edits: [CorrectionEdit]
        var isAmbiguous = false
    }

    var passages: [Passage] = []
    /// Edits that are never sent or learned, with the reason for each.
    var exclusions: [CorrectionExclusion] = []
    /// Document regions two dictations matched about equally well.
    var ambiguousRegions = 0
    /// Dictations that shared some unique wording with the document but
    /// were rewritten too much to match confidently.
    var nearMisses = 0
    /// Dictations whose wording appears more than once in the document, so
    /// no copy can be told apart.
    var repeatedPassages = 0

    /// Edits too large, numeric, quoted, or reworded to teach a style habit.
    var excludedEdits: Int { exclusions.count }

    var edits: [CorrectionEdit] {
        var numbered: [CorrectionEdit] = []
        for edit in passages.flatMap(\.edits).sorted(by: { $0.documentPosition < $1.documentPosition }) {
            var value = edit
            value.number = numbered.count + 1
            numbered.append(value)
        }
        return numbered
    }

    var matchedDictations: Set<UUID> { Set(passages.map(\.candidateID)) }
}

/// Finds which parts of a finished document came from which dictations, using
/// unique four-word anchors that appear once in each text. Only confident,
/// unambiguous matches produce edits; everything else is left alone.
enum CorrectionAligner {
    static let anchorLength = 4
    static let minimumMatchedWords = 8
    static let minimumCoverage = 0.5
    static let minimumSimilarity = 0.6
    static let maximumEditWords = 5
    static let maximumCandidateTokens = 2_500
    static let maximumDocumentLength = 100_000

    private enum Operation: Equatable {
        case equal(Int, Int)
        case delete(Int)
        case insert(Int)
    }

    static func align(document: String, candidates: [CorrectionCandidate]) -> CorrectionAlignment {
        let documentTokens = CorrectionText.tokens(String(document.prefix(maximumDocumentLength)))
        let text = String(document.prefix(maximumDocumentLength))
        let quoted = quotedTokens(documentTokens)
        let lineEnds = lineEndTokens(documentTokens, in: text)
        let documentWords = documentTokens.indices.filter { documentTokens[$0].isWord }
        let documentAnchors = anchorPositions(documentWords.map { documentTokens[$0].key })

        var alignment = CorrectionAlignment()
        var found: [CorrectionAlignment.Passage] = []
        for candidate in candidates {
            let candidateTokens = Array(CorrectionText.tokens(candidate.emitted).prefix(maximumCandidateTokens))
            let candidateWords = candidateTokens.indices.filter { candidateTokens[$0].isWord }
            guard candidateWords.count >= minimumMatchedWords else { continue }
            let candidateAnchors = anchorPositions(candidateWords.map { candidateTokens[$0].key })
            var anchors: [(candidate: Int, document: Int)] = []
            var repeatedAnchors = 0
            for (shingle, positions) in candidateAnchors where positions.count == 1 {
                if let documentPositions = documentAnchors[shingle] {
                    if documentPositions.count == 1 {
                        anchors.append((positions[0], documentPositions[0]))
                    } else {
                        repeatedAnchors += 1
                    }
                }
            }
            anchors.sort { $0.candidate < $1.candidate }

            let anchorChains = chains(anchors)
            if anchorChains.isEmpty, repeatedAnchors >= 2 { alignment.repeatedPassages += 1 }
            var matchedAny = false
            var rewritten = false
            defer { if rewritten, !matchedAny { alignment.nearMisses += 1 } }
            for chain in anchorChains {
                let candidateRange = candidateTokenRange(
                    chain: chain,
                    chainCount: anchorChains.count,
                    words: candidateWords,
                    tokens: candidateTokens
                )
                let anchorStart = documentWords[chain[0].document]
                let anchorEnd = documentWords[chain[chain.count - 1].document + anchorLength - 1] + 1
                let firstAnchorToken = candidateWords[chain[0].candidate]
                let lastAnchorToken = candidateWords[chain[chain.count - 1].candidate + anchorLength - 1]
                let window = max(0, anchorStart - (firstAnchorToken - candidateRange.lowerBound) - 12)
                    ..< min(documentTokens.count, anchorEnd + (candidateRange.upperBound - lastAnchorToken - 1) + 12)
                if let passage = passage(
                    candidate: candidate,
                    candidateTokens: candidateTokens,
                    candidateRange: candidateRange,
                    documentText: text,
                    documentTokens: documentTokens,
                    window: window,
                    anchored: anchorStart..<anchorEnd,
                    quoted: quoted,
                    lineEnds: lineEnds,
                    excluded: &alignment.exclusions,
                    rewritten: &rewritten
                ) {
                    found.append(passage)
                    matchedAny = true
                }
            }
        }

        // The strongest passage claims a region. A near-equal rival there is a
        // repeated take: only edits both takes show are kept, and none when
        // the takes were made with different modes or filters, since the
        // edits could then belong to either.
        for passage in found.sorted(by: { $0.matchedWords > $1.matchedWords }) {
            if let index = alignment.passages.firstIndex(where: { overlap($0.documentTokens, passage.documentTokens) > 0.3 }) {
                let claimed = alignment.passages[index]
                if Double(passage.matchedWords) >= 0.9 * Double(claimed.matchedWords) {
                    if !alignment.passages[index].isAmbiguous { alignment.ambiguousRegions += 1 }
                    alignment.passages[index].isAmbiguous = true
                    if passage.provenance != claimed.provenance {
                        alignment.exclusions += claimed.edits.map { exclusion($0, .mixedScope) }
                        alignment.passages[index].edits = []
                    } else {
                        let shared = Set(passage.edits.map(\.matchKey))
                        alignment.passages[index].edits = claimed.edits.filter { shared.contains($0.matchKey) }
                    }
                }
                continue
            }
            alignment.passages.append(passage)
        }
        return alignment
    }

    private static func exclusion(_ edit: CorrectionEdit, _ reason: CorrectionExclusion.Reason) -> CorrectionExclusion {
        CorrectionExclusion(
            candidateID: edit.candidateID, emitted: edit.emitted, final: edit.final, before: edit.before, after: edit.after,
            documentPosition: edit.documentPosition, reason: reason
        )
    }

    private static func anchorPositions(_ words: [String]) -> [String: [Int]] {
        guard words.count >= anchorLength else { return [:] }
        var positions: [String: [Int]] = [:]
        for start in 0...(words.count - anchorLength) {
            positions[words[start..<(start + anchorLength)].joined(separator: " "), default: []].append(start)
        }
        return positions
    }

    /// Monotonic anchor chains, longest first, so reordered passages of one
    /// dictation align separately. At most three chains of two or more anchors.
    private static func chains(_ anchors: [(candidate: Int, document: Int)]) -> [[(candidate: Int, document: Int)]] {
        var remaining = anchors
        var result: [[(candidate: Int, document: Int)]] = []
        while result.count < 3, remaining.count >= 2 {
            let chain = longestIncreasing(remaining)
            guard chain.count >= 2 else { break }
            result.append(chain)
            let used = Set(chain.map(\.candidate))
            let span = chain[0].candidate...chain[chain.count - 1].candidate
            remaining.removeAll { used.contains($0.candidate) || span.contains($0.candidate) }
        }
        return result.sorted { $0[0].candidate < $1[0].candidate }
    }

    private static func longestIncreasing(_ anchors: [(candidate: Int, document: Int)]) -> [(candidate: Int, document: Int)] {
        guard !anchors.isEmpty else { return [] }
        var length = Array(repeating: 1, count: anchors.count)
        var previous = Array(repeating: -1, count: anchors.count)
        for i in anchors.indices {
            for j in 0..<i where anchors[j].document < anchors[i].document && length[j] + 1 > length[i] {
                length[i] = length[j] + 1
                previous[i] = j
            }
        }
        var index = length.indices.max { length[$0] < length[$1] } ?? 0
        var chain: [(candidate: Int, document: Int)] = []
        while index >= 0 {
            chain.append(anchors[index])
            index = previous[index]
        }
        return chain.reversed()
    }

    /// The whole dictation for a single chain; otherwise the anchored span
    /// widened to sentence boundaries.
    private static func candidateTokenRange(
        chain: [(candidate: Int, document: Int)],
        chainCount: Int,
        words: [Int],
        tokens: [CorrectionToken]
    ) -> Range<Int> {
        guard chainCount > 1 else { return 0..<tokens.count }
        var start = words[chain[0].candidate]
        var end = words[chain[chain.count - 1].candidate + anchorLength - 1] + 1
        while start > 0, !".!?".contains(tokens[start - 1].text) { start -= 1 }
        while end < tokens.count, !".!?".contains(tokens[end - 1].text) { end += 1 }
        return start..<end
    }

    private static func passage(
        candidate: CorrectionCandidate,
        candidateTokens: [CorrectionToken],
        candidateRange: Range<Int>,
        documentText: String,
        documentTokens: [CorrectionToken],
        window: Range<Int>,
        anchored: Range<Int>,
        quoted: Set<Int>,
        lineEnds: Set<Int>,
        excluded: inout [CorrectionExclusion],
        rewritten: inout Bool
    ) -> CorrectionAlignment.Passage? {
        let left = Array(candidateTokens[candidateRange])
        var window = window
        var operations = diff(left.map(\.exactKey), documentTokens[window].map(\.exactKey))
        if let narrowed = withoutBorrowedSentences(
            operations, left: left, candidateText: candidate.emitted, documentTokens: documentTokens,
            window: window, anchored: anchored, lineEnds: lineEnds
        ) {
            window = narrowed
            operations = diff(left.map(\.exactKey), documentTokens[window].map(\.exactKey))
        }
        let right = Array(documentTokens[window])
        guard let firstEqual = operations.firstIndex(where: { if case .equal = $0 { true } else { false } }),
              let lastEqual = operations.lastIndex(where: { if case .equal = $0 { true } else { false } }) else { return nil }
        // Unmatched text at either edge is kept only when it is short and in
        // the same sentence: anything more is surrounding document content.
        let breaks = Set(right.indices.filter { ".!?".contains(right[$0].text) || lineEnds.contains(window.lowerBound + $0) })
        operations = edge(Array(operations[..<firstEqual]), leading: true, breaks: breaks)
            + Array(operations[firstEqual...lastEqual])
            + edge(Array(operations[(lastEqual + 1)...]), leading: false, breaks: breaks)

        var matched = 0
        var leftWords = 0
        var rightWords = 0
        for operation in operations {
            switch operation {
            case .equal(let a, _):
                if left[a].isWord { matched += 1; leftWords += 1; rightWords += 1 }
            case .delete(let a):
                if left[a].isWord { leftWords += 1 }
            case .insert(let b):
                if right[b].isWord { rightWords += 1 }
            }
        }
        let candidateWords = left.filter(\.isWord).count
        guard matched >= minimumMatchedWords,
              Double(matched) / Double(max(candidateWords, 1)) >= minimumCoverage,
              2 * Double(matched) / Double(max(leftWords + rightWords, 1)) >= minimumSimilarity else {
            // Shared unique wording, but too little of it to be confident.
            rewritten = true
            return nil
        }

        let documentIndices = operations.compactMap { operation -> Int? in
            switch operation {
            case .equal(_, let b), .insert(let b): window.lowerBound + b
            case .delete: nil
            }
        }
        guard let documentStart = documentIndices.min(), let documentEnd = documentIndices.max() else { return nil }
        let documentRange = documentStart..<(documentEnd + 1)
        // A quotation of the dictation is not the user's own writing.
        guard Double(documentRange.filter(quoted.contains).count) <= 0.5 * Double(documentRange.count) else { return nil }

        let cleanupMap = candidate.cleanupInput.map { cleanupAlignment(input: $0, emitted: candidate.emitted) }
        var edits: [CorrectionEdit] = []
        var index = 0
        while index < operations.count {
            guard !isEqual(operations[index]) else { index += 1; continue }
            var end = index
            while end < operations.count, !isEqual(operations[end]) { end += 1 }
            let hunk = operations[index..<end]
            let deleted = hunk.compactMap { if case .delete(let a) = $0 { a } else { nil } }
            let inserted = hunk.compactMap { if case .insert(let b) = $0 { b } else { nil } }
            let leftStart = deleted.first ?? previousLeft(operations, before: index) + 1
            let leftSlice = deleted.isEmpty ? left[leftStart..<leftStart] : left[deleted[0]...deleted[deleted.count - 1]]
            let rightSlice = inserted.isEmpty ? right[0..<0] : right[inserted[0]...inserted[inserted.count - 1]]
            let documentPosition = window.lowerBound + (inserted.first ?? nextRight(operations, after: end - 1, fallback: right.count))
            defer { index = end }

            let emitted = CorrectionText.joined(leftSlice, in: candidate.emitted)
            let final = CorrectionText.joined(rightSlice, in: documentText)
            let isQuoted = rightSlice.indices.contains { quoted.contains(window.lowerBound + $0) }
                || quoted.contains(documentPosition)
            // Added words that span a line break, or fill a line of their
            // own, may be a neighboring column, heading, or footnote of an
            // imported layout rather than the user's edit, so they are too
            // uncertain to learn from.
            let crossesLine = rightSlice.contains(where: \.isWord) && inserted.first.map { first in
                let start = window.lowerBound + first
                let end = window.lowerBound + inserted[inserted.count - 1]
                return (start..<end).contains(where: lineEnds.contains)
                    || (lineEnds.contains(start - 1) && lineEnds.contains(end))
            } ?? false
            let before = context(left, before: leftStart, in: candidate.emitted)
            let after = context(left, after: leftStart + leftSlice.count, in: candidate.emitted)
            // A changed value or a flipped negation is content, not style, and
            // a word swapped for another may be a fact or a name.
            let reason: CorrectionExclusion.Reason? = if leftSlice.filter(\.isWord).count > maximumEditWords
                || rightSlice.filter(\.isWord).count > maximumEditWords {
                .tooLong
            } else if isQuoted {
                .quoted
            } else if crossesLine {
                .crossesLine
            } else if CleanupGuard.negationCount(in: emitted) != CleanupGuard.negationCount(in: final) {
                .changesNegation
            } else if CorrectionText.numberValues(emitted) != CorrectionText.numberValues(final)
                && !isNumberFormatting(emitted, final) {
                .changesValue
            } else if CorrectionText.isWordChange(from: emitted, to: final) {
                .wordChange
            } else {
                nil
            }
            if let reason {
                excluded.append(CorrectionExclusion(
                    candidateID: candidate.id, emitted: emitted, final: final, before: before, after: after,
                    documentPosition: documentPosition, reason: reason
                ))
                continue
            }
            let candidateOffset = candidateRange.lowerBound + leftStart
            let candidateSpan = candidateOffset..<(candidateOffset + leftSlice.count)
            let (origin, cleanupInput) = classify(
                emitted: emitted,
                final: final,
                candidateSpan: candidateSpan,
                candidateTokens: candidateTokens,
                cleanupMap: cleanupMap,
                isLegacy: candidate.isLegacy
            )
            edits.append(CorrectionEdit(
                candidateID: candidate.id,
                emitted: emitted,
                final: final,
                before: before,
                after: after,
                origin: origin,
                isLegacy: candidate.isLegacy,
                cleanupInput: cleanupInput,
                documentPosition: documentPosition
            ))
        }
        return CorrectionAlignment.Passage(
            candidateID: candidate.id,
            isLegacy: candidate.isLegacy,
            provenance: candidate.provenance,
            documentTokens: documentRange,
            matchedWords: matched,
            similarity: 2 * Double(matched) / Double(max(leftWords + rightWords, 1)),
            edits: edits
        )
    }

    /// "ten percent" → "10%": the same values in another notation.
    private static func isNumberFormatting(_ emitted: String, _ final: String) -> Bool {
        let before = CorrectionText.numberValues(emitted)
        let after = CorrectionText.numberValues(final)
        return !after.isEmpty && after.isSubset(of: before)
            && SpokenNumberParser.occurrences(in: emitted).allSatisfy { !$0.values.isDisjoint(with: after) }
    }

    private static func isEqual(_ operation: Operation) -> Bool {
        if case .equal = operation { return true }
        return false
    }

    private static func previousLeft(_ operations: [Operation], before index: Int) -> Int {
        for operation in operations[..<index].reversed() {
            switch operation {
            case .equal(let a, _), .delete(let a): return a
            case .insert: continue
            }
        }
        return -1
    }

    private static func nextRight(_ operations: [Operation], after index: Int, fallback: Int) -> Int {
        for operation in operations.dropFirst(index + 1) {
            switch operation {
            case .equal(_, let b), .insert(let b): return b
            case .delete: continue
            }
        }
        return fallback
    }

    /// The window without the document sentences beside the anchored match
    /// that the diff took a word or two from, or nil when there are none.
    ///
    /// The diff matches as many words as it can anywhere in the window. When
    /// a dictation's opening words were deleted, the common words left over
    /// ("the") also appear in the sentence before it, often another
    /// dictation's. Matching them stretches the passage across a sentence end
    /// the dictation does not have, so it claims its neighbor's text: the
    /// neighbor's words become one long, unlearnable edit, and the two
    /// overlapping passages read as repeated takes, which drops the edits of
    /// both. The same happens after a dictation whose closing words were
    /// deleted.
    ///
    /// A sentence counts as borrowed when it lies past a sentence end the
    /// dictation does not share and the dictation matched something in it,
    /// but fewer than half of its words. A short sentence the person split
    /// off the dictation ("Okay. First, …") keeps most of its words matched
    /// and stays. So does a sentence holding the dictation's own first or
    /// last word, or lying between them: the person kept that word and wrote
    /// more around it ("So, quick update. The …"), and dropping the sentence
    /// would learn the word as deleted.
    private static func withoutBorrowedSentences(
        _ operations: [Operation],
        left: [CorrectionToken],
        candidateText: String,
        documentTokens: [CorrectionToken],
        window: Range<Int>,
        anchored: Range<Int>,
        lineEnds: Set<Int>
    ) -> Range<Int>? {
        var matchedTo: [Int: Int] = [:]
        var matchedAt: [Int: Int] = [:]
        for case .equal(let a, let b) in operations {
            matchedTo[window.lowerBound + b] = a
            matchedAt[a] = window.lowerBound + b
        }
        let firstWordAt = left.firstIndex(where: \.isWord).flatMap { matchedAt[$0] } ?? .max
        let lastWordAt = left.lastIndex(where: \.isWord).flatMap { matchedAt[$0] } ?? .min
        let candidateEnds = Set(left.indices.filter { ".!?".contains(left[$0].text) })
            .union(lineEndTokens(left, in: candidateText))
        let isEnd = { (index: Int) in ".!?".contains(documentTokens[index].text) || lineEnds.contains(index) }
        let isUnsharedEnd = { (index: Int) in
            isEnd(index) && !(matchedTo[index].map { candidateEnds.contains($0) } ?? false)
        }
        // A borrowed comma pulls the passage across just as a word does.
        let borrows = { (sentence: ClosedRange<Int>) -> Bool in
            let words = sentence.filter { documentTokens[$0].isWord }
            return sentence.contains { matchedTo[$0] != nil }
                && 2 * words.filter { matchedTo[$0] != nil }.count < words.count
        }

        var lower = window.lowerBound
        if let cut = (window.lowerBound..<anchored.lowerBound).last(where: isUnsharedEnd) {
            var start = window.lowerBound
            for end in start...cut where isEnd(end) {
                if end < firstWordAt, borrows(start...end) { lower = end + 1 }
                start = end + 1
            }
        }
        var upper = window.upperBound
        if let cut = (anchored.upperBound..<window.upperBound).first(where: isUnsharedEnd) {
            var start = cut + 1
            for end in start..<window.upperBound where isEnd(end) || end == window.upperBound - 1 {
                if start > lastWordAt, borrows(start...end) { upper = start; break }
                start = end + 1
            }
        }
        return lower == window.lowerBound && upper == window.upperBound ? nil : lower..<upper
    }

    /// The edge operations that belong to the dictation: document text only
    /// back to the sentence break before the match (or up to the one after
    /// it), and nothing at all when that leaves more than a few tokens.
    /// `breaks` are document tokens that end a sentence or a line.
    private static func edge(_ operations: [Operation], leading: Bool, breaks: Set<Int>) -> [Operation] {
        let limit = 3
        var kept: [Operation] = []
        var reachedBreak = false
        for operation in leading ? operations.reversed() : operations {
            if case .insert(let b) = operation {
                if leading && breaks.contains(b) { reachedBreak = true }
                if !leading && breaks.contains(b - 1) { reachedBreak = true }
                if reachedBreak { continue }
                if !leading && breaks.contains(b) { reachedBreak = true }
            }
            kept.append(operation)
        }
        if leading { kept.reverse() }
        let deletes = kept.filter { if case .delete = $0 { true } else { false } }.count
        let inserts = kept.count - deletes
        return deletes <= limit && inserts <= limit ? kept : []
    }

    private static func context(_ tokens: [CorrectionToken], before index: Int, in text: String) -> String {
        CorrectionText.joined(tokens[max(0, index - 6)..<max(0, index)], in: text)
    }

    private static func context(_ tokens: [CorrectionToken], after index: Int, in text: String) -> String {
        CorrectionText.joined(tokens[min(tokens.count, index)..<min(tokens.count, index + 6)], in: text)
    }

    /// Which cleanup-input token each emitted token was carried over from,
    /// or nil where cleanup wrote something new.
    private struct CleanupMap {
        let inputTokens: [CorrectionToken]
        let input: String
        let carriedFrom: [Int?]

        /// Cleanup's input around an emitted span, including words cleanup
        /// removed on either side of it.
        func inputRange(for span: Range<Int>) -> Range<Int> {
            let start = carriedFrom[..<min(span.lowerBound, carriedFrom.count)].last(where: { $0 != nil }).flatMap { $0 }.map { $0 + 1 } ?? 0
            let end = carriedFrom[min(span.upperBound, carriedFrom.count)...].first(where: { $0 != nil }).flatMap { $0 } ?? inputTokens.count
            return start..<max(start, end)
        }
    }

    private static func cleanupAlignment(input: String, emitted: String) -> CleanupMap {
        let inputTokens = Array(CorrectionText.tokens(input).prefix(maximumCandidateTokens))
        let emittedTokens = Array(CorrectionText.tokens(emitted).prefix(maximumCandidateTokens))
        var carriedFrom = [Int?](repeating: nil, count: emittedTokens.count)
        for case .equal(let a, let b) in diff(inputTokens.map(\.key), emittedTokens.map(\.key)) {
            carriedFrom[b] = a
        }
        return CleanupMap(inputTokens: inputTokens, input: input, carriedFrom: carriedFrom)
    }

    private static func classify(
        emitted: String,
        final: String,
        candidateSpan: Range<Int>,
        candidateTokens: [CorrectionToken],
        cleanupMap: CleanupMap?,
        isLegacy: Bool
    ) -> (LearnedPreference.Origin, String?) {
        // Legacy History has no original, so its edits are emitted-to-final only.
        guard !isLegacy, let map = cleanupMap,
              candidateSpan.upperBound <= map.carriedFrom.count else { return (.finalEdit, nil) }
        let inputSlice = map.inputTokens[map.inputRange(for: candidateSpan)]
        let inputText = CorrectionText.joined(inputSlice, in: map.input)
        let emittedKeys = candidateTokens[candidateSpan].map(\.key)
        if inputSlice.map(\.key) == emittedKeys, !candidateSpan.isEmpty,
           candidateSpan.allSatisfy({ map.carriedFrom[$0] != nil }) {
            return (CorrectionText.isRespelling(from: emitted, to: final) ? .recognition : .finalEdit, inputText)
        }
        if CorrectionText.words(inputText) == CorrectionText.words(final), inputText != emitted {
            return (.cleanup, inputText)
        }
        return (.finalEdit, inputText)
    }

    /// Indices of document tokens followed by a line break.
    private static func lineEndTokens(_ tokens: [CorrectionToken], in text: String) -> Set<Int> {
        Set(tokens.indices.dropLast().filter { text[tokens[$0].range.upperBound..<tokens[$0 + 1].range.lowerBound].contains(where: \.isNewline) })
    }

    /// Indices of document tokens inside quotation marks.
    private static func quotedTokens(_ tokens: [CorrectionToken]) -> Set<Int> {
        var result = Set<Int>()
        var straightOpen = false
        var curlyDepth = 0
        for (index, token) in tokens.enumerated() {
            switch token.text {
            case "\"": straightOpen.toggle(); continue
            case "“": curlyDepth += 1; continue
            case "”": curlyDepth = max(0, curlyDepth - 1); continue
            default: break
            }
            if straightOpen || curlyDepth > 0 { result.insert(index) }
        }
        return result
    }

    private static func overlap(_ first: Range<Int>, _ second: Range<Int>) -> Double {
        let shared = max(0, min(first.upperBound, second.upperBound) - max(first.lowerBound, second.lowerBound))
        return Double(shared) / Double(max(1, min(first.count, second.count)))
    }

    /// Longest-common-subsequence alignment of two token key lists.
    private static func diff(_ left: [String], _ right: [String]) -> [Operation] {
        let n = left.count
        let m = right.count
        guard n > 0 || m > 0 else { return [] }
        var table = Array(repeating: Array(repeating: Int32(0), count: m + 1), count: n + 1)
        if n > 0, m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    table[i][j] = left[i] == right[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
                }
            }
        }
        var operations: [Operation] = []
        var i = 0
        var j = 0
        while i < n || j < m {
            if i < n, j < m, left[i] == right[j] {
                operations.append(.equal(i, j)); i += 1; j += 1
            } else if j < m, i == n || table[i][j + 1] >= table[i + 1][j] {
                operations.append(.insert(j)); j += 1
            } else {
                operations.append(.delete(i)); i += 1
            }
        }
        return operations
    }
}
