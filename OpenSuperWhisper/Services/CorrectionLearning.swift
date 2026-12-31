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
    var storageKey: String { filterID.map(Self.storageKey(filter:)) ?? mode.rawValue }

    static func storageKey(filter id: UUID) -> String { "filter:" + id.uuidString }

    /// The same filter as Auto's learner names it: its `CleanupFilterSelection.tag`.
    var autoLabel: String { Self.autoLabel(storageKey: storageKey) }

    static func autoLabel(storageKey key: String) -> String {
        if key.hasPrefix("filter:"), let id = UUID(uuidString: String(key.dropFirst("filter:".count))) {
            return CleanupFilterSelection.custom(id).tag
        }
        return key
    }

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

    /// A copy of a saved filter starts with what the filter learned, and
    /// with the same edits already reviewed.
    static func copyFilter(_ id: UUID, to newID: UUID, in defaults: UserDefaults = .standard) {
        let values = load(from: defaults)
        let copies = values.filter { $0.filterID == id }.map { preference in
            var copy = preference
            copy.id = UUID()
            copy.filterID = newID
            return copy
        }
        if !copies.isEmpty { save(values + copies, to: defaults) }
        var reviewed = reviewedEdits(in: defaults)
        guard let edits = reviewed[LearningTarget.storageKey(filter: id)] else { return }
        reviewed[LearningTarget.storageKey(filter: newID)] = edits
        defaults.set(reviewed, forKey: reviewedKey)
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
