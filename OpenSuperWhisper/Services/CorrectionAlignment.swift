import Foundation

// Splits text into words and compares them. Learning from what was kept
// after a paste uses it.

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
}

/// Compares two texts word by word.
enum CorrectionAligner {
    enum Operation: Equatable {
        case equal(Int, Int)
        case delete(Int)
        case insert(Int)
    }

    /// Longest-common-subsequence alignment of two token key lists.
    static func diff(_ left: [String], _ right: [String]) -> [Operation] {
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
