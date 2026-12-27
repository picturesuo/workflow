import CryptoKit
import Foundation

// Splits text into words and finds which parts of a finished text came from
// which dictations. Learning from finished files and from what was kept after
// a paste both use it.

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
