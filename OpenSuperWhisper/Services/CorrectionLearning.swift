import Foundation

// What matches a finished text with the dictations it came from, and the
// preferences earlier versions learned that way, which History still shows.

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

/// The filter that is taught: a built-in mode, or a saved filter. Identity is
/// the mode or the filter id; a filter's name and base mode are carried along.
struct LearningTarget: Hashable, Sendable {
    let mode: CleanupMode
    let filterID: UUID?
    let filterName: String?

    static func mode(_ mode: CleanupMode) -> LearningTarget {
        LearningTarget(mode: mode, filterID: nil, filterName: nil)
    }

    static func filter(_ filter: CustomCleanupFilter) -> LearningTarget {
        LearningTarget(mode: filter.baseMode, filterID: filter.id, filterName: filter.name)
    }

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

    var target: LearningTarget { LearningTarget(mode: mode, filterID: filterID, filterName: nil) }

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
        case .digits: FilterRules.digitsRule
        case .percentSign: "Write “percent” after a number as the % sign."
        case .numberWords: "Spell out numbers as words without changing any value."
        case .contractions: "Use contractions such as “don't” and “it's”."
        case .noContractions: "Avoid contractions; write “do not” and “it is”."
        }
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
