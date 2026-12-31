import Foundation

// Learns small fixes from what a person kept after a paste, by plain logic on
// the Mac: no AI and nothing sent. It compares the pasted and kept text word
// by word, counts the dictations where the same fix was made and the places
// it was left alone, and learns a fix that is made in at least 80% of its
// chances: after 1 dictation for a word the spelling dictionary does not know
// or a joined spelling, after 2 for a look-alike or a capital, and after 3
// for anything else. The thresholds and the order of checks were scored on
// made-up sets, so a change to either needs the sets scored again
// (LearnedFixesScoreTests).
//
// Offsets are UTF-16, as NSString and NSRegularExpression count them.

struct PlainFixRule: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// Replace words: "Kessler" → "Kestler".
        case swap
        /// Leave a word out: "basically".
        case drop
        /// Write contractions out: "don't" → "do not".
        case long
        /// Contract: "do not" → "don't".
        case short
        /// Number words as digits, under 10 or from 10 up (`big`).
        case digits
        /// One mark for another: "—" → "-".
        case symbol
        /// The mark that ends the text, in one filter: "." → "".
        case end
        /// The comma before "and" or "or" in a list, added (`add`) or removed.
        case listcomma
        /// A number style with the value unchanged; `from` names it.
        case shape
    }

    var kind: Kind
    var from: String?
    var to: String?
    var big: Bool?
    var add: Bool?
    /// The filter it is learned for; nil for every filter.
    var filter: String?
    /// Only where the text has `from` with exactly these capitals.
    var exact = false

    var key: String { key(filter: filter) }

    /// Lowercased, so one fix made with different capitals counts once;
    /// an `exact` rule keeps its capitals, as "Dad" → "dad" and "dad" → "Dad"
    /// are opposite fixes.
    func key(filter: String?) -> String {
        let words = exact ? [from ?? "", to ?? ""] : [(from ?? "").lowercased(), (to ?? "").lowercased()]
        return ([kind.rawValue.lowercased()] + words + [big.map(String.init) ?? "", add.map(String.init) ?? "", (filter ?? "").lowercased()])
            .joined(separator: "|")
    }

    /// The same fix in every filter.
    var wideKey: String { key(filter: nil) }
}

enum PlainFixText {
    struct Token: Equatable {
        /// The token, with a run of line breaks as one "\n".
        let t: String
        let i: Int
        let e: Int
        /// Starts with a letter or digit.
        let w: Bool
    }

    struct Hunk {
        var i: Int
        var j: Int
        var a: [Int]
        var b: [Int]
    }

    private static let tokenPattern = try! NSRegularExpression(
        pattern: #"\n+|[\p{L}\p{N}]+(?:[.,:](?=[0-9])[0-9]+|['-](?=[\p{L}\p{N}])[\p{L}\p{N}]+)*|[^\s]"#
    )

    static func norm(_ text: String) -> String {
        text.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
    }

    static func tokens(_ text: String) -> [Token] {
        let ns = text as NSString
        return tokenPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            let value = ns.substring(with: match.range)
            let first = value.unicodeScalars.first
            return Token(
                t: value.hasPrefix("\n") ? "\n" : value,
                i: match.range.location,
                e: NSMaxRange(match.range),
                w: first.map { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) } ?? false
            )
        }
    }

    /// Runs of tokens that differ, from the same longest-common-subsequence
    /// diff that matches finished files to dictations.
    static func align(_ a: [Token], _ b: [Token]) -> [Hunk] {
        var hunks: [Hunk] = []
        var current: Hunk?
        var lastI = 0, lastJ = 0
        for operation in CorrectionAligner.diff(a.map(\.t), b.map(\.t)) {
            switch operation {
            case .equal(let i, let j):
                if let hunk = current { hunks.append(hunk); current = nil }
                (lastI, lastJ) = (i + 1, j + 1)
            case .delete(let i):
                if current == nil { current = Hunk(i: lastI, j: lastJ, a: [], b: []) }
                current?.a.append(i)
                lastI = i + 1
            case .insert(let j):
                if current == nil { current = Hunk(i: lastI, j: lastJ, a: [], b: []) }
                current?.b.append(j)
                lastJ = j + 1
            }
        }
        if let hunk = current { hunks.append(hunk) }
        return hunks
    }

    /// Words a person would still have to change: each run of differences
    /// counts its longer side.
    static func distance(_ x: String, _ y: String) -> Int {
        align(tokens(norm(x)), tokens(norm(y))).reduce(0) { $0 + max($1.a.count, $1.b.count) }
    }

    /// Words joined with single spaces, marks against the word before.
    static func join(_ tokens: [Token]) -> String {
        tokens.enumerated().map { k, token in (k > 0 && token.w ? " " : "") + token.t }.joined()
    }

    static func startOf(_ tokens: [Token], _ i: Int) -> Bool {
        i == 0 || [".", "!", "?", "\n"].contains(tokens[i - 1].t)
    }

    /// A capital for the start of a sentence, except on a word with its own
    /// capitals after a small first letter ("iPhone", "eBay"), which keeps them.
    static func capFirst(_ s: String) -> String {
        matches(#"^\p{Ll}+\p{Lu}"#, s) ? s : s.prefix(1).uppercased() + s.dropFirst()
    }
    static func lowFirst(_ s: String) -> String { s.prefix(1).lowercased() + s.dropFirst() }

    static func letters(_ s: String) -> String { CorrectionText.letters(s) }

    /// Close in letters: at most 40% of them differ.
    static func similar(_ a: String, _ b: String) -> Bool {
        let (x, y) = (Array(letters(a)), Array(letters(b)))
        guard max(x.count, y.count) > 0 else { return true }
        return Double(CorrectionText.editDistance(x, y)) / Double(max(x.count, y.count)) <= 0.4
    }

    private static let ones = "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split(separator: " ").map(String.init)
    private static let tens = "twenty thirty forty fifty sixty seventy eighty ninety".split(separator: " ").map(String.init)

    /// The value of one number said in words up to the hundreds ("forty
    /// two", "three hundred and five"), or nil. Words that say more than one
    /// number, such as "twenty twenty six" or "five five five one", are nil:
    /// writing them as one value would change it.
    static func number(_ s: String) -> Int? {
        var words = s.lowercased().split(whereSeparator: { $0 == " " || $0 == "-" || $0.isWhitespace }).map(String.init)
        func below100() -> Int? {
            guard let first = words.first else { return nil }
            if let index = ones.firstIndex(of: first) { words.removeFirst(); return index }
            guard let index = tens.firstIndex(of: first) else { return nil }
            words.removeFirst()
            if let next = words.first, let unit = ones.firstIndex(of: next), (1...9).contains(unit) { words.removeFirst(); return 20 + 10 * index + unit }
            return 20 + 10 * index
        }
        guard var value = below100() else { return nil }
        if words.first == "hundred", (1...9).contains(value) {
            words.removeFirst()
            value *= 100
            if words.first == "and" { words.removeFirst() }
            if !words.isEmpty {
                guard let rest = below100(), rest > 0 else { return nil }
                value += rest
            }
        }
        return words.isEmpty ? value : nil
    }

    private static let amounts: Set<String> = [
        "hundreds", "thousands", "millions", "billions", "dozen", "dozens", "half", "halves", "quarter", "quarters",
        "once", "twice", "thrice", "teens"
    ]

    /// A number: digits, a number word such as "seven", "hundred",
    /// "fifteenth", "nineties" or "twice", or a hyphenated word with one
    /// ("twenty-one"), alone or with 's.
    static func isNumber(_ token: String) -> Bool {
        if token.contains(where: \.isNumber) { return true }
        return stem(token.lowercased()).split(separator: "-").contains { part in
            let word = String(part)
            return SpokenNumberParser.isCardinalWord(word) || SpokenNumberParser.isOrdinalWord(word) || amounts.contains(word)
                || tens.contains { word == $0.dropLast() + "ies" }
        }
    }

    /// Whether the number words in `range` stand alone: no number, and no
    /// "and" or "point" followed or led by one ("three hundred and five",
    /// "three point five"), touches them.
    static func isolated(_ ts: [Token], _ range: Range<Int>) -> Bool {
        func number(_ i: Int) -> Bool { ts.indices.contains(i) && isNumber(ts[i].t) }
        func joins(_ i: Int) -> Bool { ts.indices.contains(i) && ["and", "point"].contains(ts[i].t.lowercased()) }
        let lo = range.lowerBound - 1, hi = range.upperBound
        return !number(lo) && !number(hi) && !(joins(lo) && number(lo - 1)) && !(joins(hi) && number(hi + 1))
    }

    /// The word without a final 's.
    static func stem(_ word: String) -> String { word.hasSuffix("'s") ? String(word.dropLast(2)) : word }

    /// A day, month or time of day, alone, with 's or as part of a
    /// hyphenated word ("mid-March").
    static func isCalendar(_ token: String) -> Bool {
        stem(token).split(separator: "-").contains { test(calendar, String($0)) }
    }

    static func matches(_ pattern: String, _ text: String, options: NSRegularExpression.Options = []) -> Bool {
        (try? NSRegularExpression(pattern: pattern, options: options))
            .map { $0.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil } ?? false
    }

    static let negation = try! NSRegularExpression(pattern: #"^(no|not|never|none|nothing|without|cannot|\w+n't)$"#, options: .caseInsensitive)
    static let calendar = try! NSRegularExpression(
        pattern: #"^(mon|tues|wednes|thurs|fri|satur|sun)days?$|^(mon|tue|tues|wed|thu|thur|thurs|fri|sat|sun|jan|feb|mar|apr|jun|jul|aug|sep|sept|oct|nov|dec)\.?$|^(january|february|march|april|june|july|august|september|october|november|december|today|tomorrow|yesterday|tonight|am|pm|morning|afternoon|evening|night|noon|mid(?:night|day)|weekend|weekday|week|month|year|day|hour|minute|fortnight)s?$"#,
        options: .caseInsensitive
    )
    static let clauseWord = try! NSRegularExpression(
        pattern: #"^(i|we|he|she|they|it|you|then|there|that|this|these|those|so|if|when|please|now|is|are|was|were|has|have|will|can|let)$|'"#,
        options: .caseInsensitive
    )
    /// Opening words of a letter or message. A fix to one depends on who it
    /// is written to, so it is learned only for the filter it was made in.
    static let greeting = try! NSRegularExpression(
        pattern: #"^(hi|hello|hey|dear|greetings|morning|afternoon|evening|good|hiya|yo)$"#, options: .caseInsensitive
    )

    static func test(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    private static let pairs: [(String, String)] = [
        ("do not", "don't"), ("does not", "doesn't"), ("did not", "didn't"), ("is not", "isn't"), ("are not", "aren't"),
        ("was not", "wasn't"), ("were not", "weren't"), ("cannot", "can't"), ("can not", "can't"), ("will not", "won't"),
        ("would not", "wouldn't"), ("should not", "shouldn't"), ("could not", "couldn't"), ("have not", "haven't"),
        ("has not", "hasn't"), ("had not", "hadn't"), ("it is", "it's"), ("that is", "that's"), ("there is", "there's"),
        ("i am", "i'm"), ("i will", "i'll"), ("we are", "we're"), ("we will", "we'll"),
        ("you are", "you're"), ("you will", "you'll"), ("they are", "they're"),
        ("they will", "they'll"), ("she is", "she's"), ("he is", "he's")
    ]
    // "Let us know" and "I have a meeting" do not contract, so "let us",
    // "I have" and "we have" are left out of the pairs above.
    private static let pastForms: Set<String> = [
        "been", "got", "gotten", "had", "done", "gone", "seen", "taken", "made", "come", "become", "sent", "left", "given",
        "written", "known", "shown", "told", "said", "found", "kept", "put", "set", "run", "won", "lost", "paid", "bought",
        "brought", "thought", "taught", "caught", "built", "spent", "held", "met", "read", "heard", "felt", "meant", "sold",
        "chosen", "driven", "eaten", "fallen", "flown", "forgotten", "broken", "spoken", "stolen", "worn", "begun", "sung",
        "drunk", "grown", "hit", "cut", "let", "shut", "hurt", "cost", "quit", "slept", "understood", "risen", "led",
        "thrown", "drawn", "hidden", "stood", "fought", "struck", "laid", "beaten", "proven", "torn", "frozen", "sat",
        "withdrawn", "ridden", "shaken", "woken", "sworn", "dealt", "lent", "bent", "fed", "fled", "slid", "spun", "swum",
        "dug", "hung", "lit", "sought", "bound", "ground", "wound", "forgiven", "mistaken", "overtaken", "undertaken"
    ]

    /// Whether 's before word `i` may mean "has" ("it's been", "she's
    /// really helped"): a past form there or one or two words on. Leaving
    /// 's as it is is right either way.
    static func mayMeanHas(_ ts: [Token], _ i: Int) -> Bool {
        for k in i..<min(i + 3, ts.count) {
            guard ts[k].w else { return false }
            let word = ts[k].t.lowercased()
            if pastForms.contains(word) || (word.count > 3 && word.hasSuffix("ed")) { return true }
        }
        return false
    }
    /// Short form to long form; where two long forms share a short one, the
    /// first listed.
    static let full: [(short: String, long: String)] = {
        var seen = Set<String>()
        return pairs.compactMap { long, short in seen.insert(short).inserted ? (short, long) : nil }
    }()
    static let fullMap = Dictionary(full.map { ($0.short, $0.long) }, uniquingKeysWith: { first, _ in first })
    static let shortList = pairs.map { (long: $0.0, short: $0.1) }
    static let shortMap = Dictionary(shortList.map { ($0.long, $0.short) }, uniquingKeysWith: { first, _ in first })
}

/// Number styles learned as one rule each, with the value unchanged.
enum PlainFixShape {
    struct Shape {
        let name: String
        let regex: NSRegularExpression
        /// The match in this style; groups are nil when they did not take part.
        let write: ([String?]) -> String
    }

    private static let time = try! NSRegularExpression(pattern: #"\b([0-9]{1,2})(?::([0-9]{2}))? ?(AM|PM|am|pm|a\.m\.|p\.m\.)(?!\p{L})"#)
    private static let dollar = try! NSRegularExpression(pattern: #"\$([0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(\.[0-9]{2})?(?![0-9.,]*[0-9])"#)
    private static func pm(_ m: [String?]) -> Bool { m[3]?.lowercased().hasPrefix("p") == true }
    private static func minutes(_ m: [String?]) -> String { (m[2] ?? "00") == "00" ? "" : ":" + m[2]! }

    static let all: [Shape] = [
        Shape(name: "times like 3pm", regex: time) { m in m[1]! + minutes(m) + (pm(m) ? "pm" : "am") },
        Shape(name: "times like 3:00 pm", regex: time) { m in m[1]! + ":" + (m[2] ?? "00") + " " + (pm(m) ? "pm" : "am") },
        Shape(name: "times like 3 p.m.", regex: time) { m in m[1]! + minutes(m) + " " + (pm(m) ? "p.m." : "a.m.") },
        Shape(name: "times like 15:00", regex: time) { m in
            String(format: "%02d", (Int(m[1]!) ?? 0) % 12 + (pm(m) ? 12 : 0)) + ":" + (m[2] ?? "00")
        },
        Shape(name: "prices like $14.00", regex: dollar) { m in m[2] != nil ? m[0]! : m[0]! + ".00" },
        Shape(name: "prices like $14", regex: dollar) { m in m[2] == ".00" ? "$" + m[1]! : m[0]! },
        Shape(name: "% as percent", regex: try! NSRegularExpression(pattern: #"([0-9]) ?%"#)) { m in m[1]! + " percent" },
        Shape(name: "percent as %", regex: try! NSRegularExpression(pattern: #"([0-9]) percent\b"#, options: .caseInsensitive)) { m in
            m[1]! + "%"
        },
        Shape(name: "120 over 80 as 120/80", regex: try! NSRegularExpression(pattern: #"\b([0-9]+) over ([0-9]+)\b"#)) { m in
            m[1]! + "/" + m[2]!
        }
    ]

    static func named(_ name: String) -> Shape? { all.first { $0.name == name } }

    static func groups(_ match: NSTextCheckingResult, in ns: NSString) -> [String?] {
        (0..<match.numberOfRanges).map { k in
            let range = match.range(at: k)
            return range.location == NSNotFound ? nil : ns.substring(with: range)
        }
    }

    static func matches(_ shape: Shape, in text: String) -> [[String?]] {
        let ns = text as NSString
        return shape.regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { groups($0, in: ns) }
    }

    static func rewrite(_ shape: Shape, _ text: String) -> String {
        let ns = text as NSString
        var result = ""
        var last = 0
        for match in shape.regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            result += shape.write(groups(match, in: ns))
            last = NSMaxRange(match.range)
        }
        return result + ns.substring(from: last)
    }

    /// Times `x` stands in `t` on its own, not inside a longer number or word.
    static func count(_ t: String, _ x: String) -> Int {
        let ns = t as NSString
        guard !x.isEmpty else { return 0 }
        var n = 0
        var from = 0
        while from < ns.length {
            let found = ns.range(of: x, range: NSRange(location: from, length: ns.length - from))
            guard found.location != NSNotFound else { break }
            let rest = ns.substring(from: NSMaxRange(found))
            if !PlainFixText.matches(#"^([0-9\p{L}]|[.,][0-9])"#, rest) { n += 1 }
            from = found.location + 1
        }
        return n
    }

    struct Tally: Equatable { var did = 0; var left = 0 }

    /// How often the person wrote this style where the pasted text had
    /// another, and how often they left the other.
    static func tally(_ shape: Shape, pasted: String, kept: String) -> Tally {
        var tally = Tally()
        for m in matches(shape, in: pasted) {
            let to = shape.write(m)
            guard to != m[0] else { continue }
            if count(kept, to) > 0 && count(kept, m[0]!) == 0 { tally.did += 1 }
            else if count(kept, m[0]!) > 0 { tally.left += 1 }
        }
        return tally
    }
}

/// One pasted dictation and what the person kept of it, in time order.
struct PlainFixDictation: Sendable {
    var id: String
    /// The filter it was cleaned up with.
    var filter: String
    /// What WorkFlow would have pasted without learned fixes.
    var pasted: String
    var kept: String
    /// What it pasted with its learned fixes, when it made any.
    var made: String?
}

/// The fixes one edit suggests.
struct PlainFixSuggestion {
    struct Candidate {
        var rule: PlainFixRule
        var sure = false
        var once = false
        /// The plain fix this neighbour-word version narrows.
        var near: String?
        /// The every-filter version of this one-filter rule.
        var wide: String?
        var at: (Int, Int)
    }

    var out: [Candidate] = []
    var changed: Set<Int> = []
    var hunks: [PlainFixText.Hunk] = []
}

/// Learns from dictations fed in time order. A replay of the same dictations
/// gives the same rules. Unchecked Sendable: LearnedFixes hands one learner
/// to one task at a time and never reads it while that task runs.
final class PlainFixLearner: @unchecked Sendable {
    typealias T = PlainFixText

    static let learnAfterUnknownWord = 1
    static let learnAfterLookAlike = 2
    static let learnAfterOrdinary = 3
    static let share = 0.8
    static let maximumWords = 3
    static let rewrittenShare = 0.4
    static let putBacksToSwitchOff = 2

    struct Learned {
        var rule: PlainFixRule
        /// Index of the dictation it was learned from; -1 for a fix learned
        /// before, from dictations this learner was not given.
        var learnedAt: Int
        /// The plain fix this neighbour-word version narrows.
        var near: String?
        var putBacks = 0
        var offAt: Int?
    }

    private struct Seen {
        let dictation: PlainFixDictation
        /// Pasted text with the person's number styles already applied.
        let pasted: String
        let raw: String
        let tallies: [String: PlainFixShape.Tally]
        let shapes: [String]
        let suggestion: PlainFixSuggestion
    }

    private struct CandidateState {
        var candidate: PlainFixSuggestion.Candidate
        var dictations: [Int] = []
        var sure = false
        var once = false
    }

    private let known: (String) -> Bool
    /// Rules the person undid, by key. Never learned again by themselves.
    private let undone: Set<String>
    private var seen: [Seen] = []
    private(set) var rules: [Learned] = []
    private(set) var off: [Learned] = []
    private var candidates: [String: CandidateState] = [:]
    private var candidateOrder: [String] = []
    private var tokenCache: [String: [T.Token]] = [:]
    private var lowerCache: [String: (words: [String], at: [String: [Int]])] = [:]

    /// `known` says whether the spelling dictionary knows a word of letters.
    /// `kept` and `off` are fixes learned before, which stay as they are
    /// when the dictations that taught them are gone.
    init(known: @escaping (String) -> Bool, undone: Set<String> = [], kept: [Learned] = [], off: [Learned] = []) {
        self.known = known
        self.undone = undone
        rules = kept
        self.off = off
    }

    func dictation(at index: Int) -> PlainFixDictation { seen[index].dictation }

    /// The pasted text before the person's number styles were applied.
    func raw(at index: Int) -> String { seen[index].raw }

    /// Dictations where the person made this fix so far.
    func timesSeen(_ rule: PlainFixRule) -> Int { candidates[rule.key]?.dictations.count ?? 0 }

    /// Indexes of the dictations where the person made this fix.
    func dictations(with rule: PlainFixRule) -> [Int] { candidates[rule.key]?.dictations ?? [] }

    private func lowered(_ text: String) -> (words: [String], at: [String: [Int]]) {
        if let cached = lowerCache[text] { return cached }
        let words = tokens(text).map { $0.t.lowercased() }
        var at: [String: [Int]] = [:]
        for (i, word) in words.enumerated() { at[word, default: []].append(i) }
        lowerCache[text] = (words, at)
        return (words, at)
    }

    private func tokens(_ text: String) -> [T.Token] {
        if let cached = tokenCache[text] { return cached }
        let value = T.tokens(text)
        tokenCache[text] = value
        return value
    }

    private static let letterWord = try! NSRegularExpression(pattern: #"^\p{L}+(?:'\p{L}+)*$"#)

    /// A number, or a word of letters the spelling dictionary knows. Words
    /// with a hyphen or digits inside count as unknown.
    func isWord(_ w: String) -> Bool {
        if let first = w.unicodeScalars.first, ("0"..."9").contains(first) { return true }
        return T.test(Self.letterWord, w) && known(w)
    }

    // MARK: Where a rule could apply

    /// Places the rule can apply. A one-word swap to a name also reaches the
    /// name with 's ("Prya's"), marked by a third value of 1.
    func chances(_ rule: PlainFixRule, _ text: String) -> (ts: [T.Token], out: [(Int, Int, Int?)]) {
        if rule.kind == .shape {
            guard let shape = PlainFixShape.named(rule.from ?? "") else { return ([], []) }
            return ([], PlainFixShape.matches(shape, in: text).filter { shape.write($0) != $0[0] }.map { _ in (-1, -1, nil) })
        }
        let ts = tokens(text)
        let low = lowered(text)
        var out: [(Int, Int, Int?)] = []
        // Where `ps` starts in the text, as lowercased words. Every rule's
        // share runs this over every dictation seen, so it looks up the
        // first word's places instead of comparing at every token.
        func starts(_ ps: [String]) -> [Int] {
            guard let first = ps.first else { return [] }
            return (low.at[first] ?? []).filter { i in
                i + ps.count <= ts.count && (1..<ps.count).allSatisfy { low.words[i + $0] == ps[$0] }
            }
        }
        func phrase(_ p: String) {
            let ps = lowered(p).words
            for i in starts(ps) { out.append((i, i + ps.count, nil)) }
        }
        switch rule.kind {
        case .swap:
            let ps = lowered(rule.from ?? "").words
            for i in starts(ps) {
                let seg = Array(ts[i..<(i + ps.count)])
                let got = T.join(seg)
                if got == rule.to { continue }
                if rule.exact && got != rule.from { continue }
                out.append((i, i + ps.count, nil))
            }
            if ps.count == 1, let from = rule.from, let to = rule.to, T.matches(#"^\p{Lu}"#, to) {
                for (i, x) in ts.enumerated() where x.t.lowercased() == from.lowercased() + "'s" && x.t != to + "'s" {
                    if rule.exact && x.t != from + "'s" { continue }
                    out.append((i, i + 1, 1))
                }
            }
        case .drop:
            phrase(rule.from ?? "")
        case .long:
            for pair in T.full { phrase(pair.short) }
            out.removeAll { $0.0 < ts.count && T.norm(ts[$0.0].t).lowercased().hasSuffix("'s") && T.mayMeanHas(ts, $0.1) }
        case .short:
            for pair in T.shortList { phrase(pair.long) }
            out.removeAll { $0.1 >= ts.count || !ts[$0.1].w }
        case .digits:
            var i = 0
            while i < ts.count {
                var best: (Int, Int, Int)?
                for n in stride(from: 4, through: 1, by: -1) where i + n <= ts.count {
                    let s = ts[i..<(i + n)]
                    if s.allSatisfy(\.w), s.last!.t.lowercased() != "and", s.first!.t.lowercased() != "and",
                       let v = T.number(s.map(\.t).joined(separator: " ")) {
                        best = (i, i + n, v)
                        break
                    }
                }
                if let best {
                    if T.isolated(ts, best.0..<best.1), rule.big == true ? best.2 >= 10 : (best.2 < 10 && best.2 != 1) { out.append((best.0, best.1, best.2)) }
                    i = best.1
                } else {
                    i += 1
                }
            }
        case .symbol:
            for (i, x) in ts.enumerated() where x.t == rule.from { out.append((i, i + 1, nil)) }
        case .end:
            if let last = ts.indices.last, ts[last].t == rule.from { out.append((last, last + 1, nil)) }
        case .listcomma:
            let add = rule.add == true
            for (i, x) in ts.enumerated() where ["and", "or"].contains(x.t.lowercased()) {
                let has = i > 0 && ts[i - 1].t == ","
                if has == add { continue }
                let k = has ? i - 1 : i
                var comma = -1
                var q = k - 1
                while q >= 0 && q >= k - 7 {
                    if [".", "!", "?", ";", ":", "\n"].contains(ts[q].t) { break }
                    if ts[q].t == "," { comma = q; break }
                    q -= 1
                }
                if comma < 0 || comma == k - 1 { continue }
                // A clause after "and", not a list item.
                var z = 0
                var clause = false
                q = i + 1
                while q < ts.count && ![".", "!", "?", ";", ":", ",", "\n"].contains(ts[q].t) {
                    if z < 2 && T.test(T.clauseWord, ts[q].t) { clause = true }
                    q += 1
                    z += 1
                }
                if z > 8 || clause { continue }
                out.append(add ? (i, i, nil) : (i - 1, i, nil))
            }
        case .shape:
            break
        }
        return (ts, out)
    }

    // MARK: Applying a rule

    /// The text with the rule applied everywhere it can apply. Learning
    /// reads text with straight quotes. In a paste the places are found in
    /// that straight-quote copy, which has the same UTF-16 offsets, and the
    /// changes made in the text itself, so its curly quotes stay.
    func apply(_ rule: PlainFixRule, _ input: String, inPaste: Bool = false) -> String {
        let text = T.norm(input)
        let target = inPaste ? input : text
        if rule.kind == .shape {
            guard let shape = PlainFixShape.named(rule.from ?? "") else { return target }
            return PlainFixShape.rewrite(shape, target)
        }
        let (ts, all) = chances(rule, text)
        // "it is not" holds "it is" and "is not": only the first of two
        // overlapping places is changed.
        var places: [(Int, Int, Int?)] = []
        for place in all.sorted(by: { $0.0 < $1.0 }) where places.last.map({ place.0 >= $0.1 }) ?? true {
            places.append(place)
        }
        var r = target as NSString
        func slice(_ a: Int, _ b: Int) -> String { r.substring(with: NSRange(location: a, length: max(0, b - a))) }
        func char(_ at: Int) -> String { at >= 0 && at < r.length ? r.substring(with: NSRange(location: at, length: 1)) : "" }
        for (i, j, v) in places.reversed() {
            let a = i < ts.count ? ts[i].i : r.length
            let b = j > i ? ts[j - 1].e : a
            let seg = slice(a, b)
            let st = T.startOf(ts, i)
            var s = a, e = b
            var to: String
            switch rule.kind {
            case .swap:
                to = st ? T.capFirst(rule.to ?? "") : rule.to ?? ""
                if v == 1 { to += String(seg.suffix(2)) }
            case .drop:
                to = ""
                let before = slice(0, s).trimmingCharacters(in: .whitespacesAndNewlines)
                if char(e) == ",", st || before.hasSuffix(",") { e += 1 }
                if char(e) == " " { e += 1 } else if char(s - 1) == " " { s -= 1 }
                if st {
                    r = (slice(0, s) + T.capFirst(r.substring(from: e))) as NSString
                    continue
                }
            case .long:
                guard let x = T.fullMap[T.norm(seg).lowercased()] else { continue }
                to = (T.matches(#"^i\b"#, seg, options: .caseInsensitive) || st) ? T.capFirst(x) : x
            case .short:
                guard let x = T.shortMap[T.norm(seg).lowercased()] else { continue }
                to = (st || T.matches(#"^i\b"#, seg, options: .caseInsensitive)) ? T.capFirst(x) : x
            case .digits:
                to = v.map(String.init) ?? seg
            case .symbol, .end:
                to = rule.to ?? ""
            case .listcomma:
                if rule.add == true {
                    s = (slice(0, a).replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression) as NSString).length
                    e = s
                    to = ","
                } else {
                    to = ""
                }
            case .shape:
                continue
            }
            r = (slice(0, s) + to + r.substring(from: e)) as NSString
            if rule.kind == .drop || rule.kind == .swap { r = Self.fixArticle(r as String, at: s) as NSString }
        }
        return r as String
    }

    private static let articleBefore = try! NSRegularExpression(pattern: #"(^|[^\p{L}\p{N}'’])(an?) ?$"#, options: .caseInsensitive)
    private static let wordAfter = try! NSRegularExpression(pattern: #"^ ?(\p{L}+)"#)

    /// "a really easy" → "an easy" once "really" is gone.
    static func fixArticle(_ r: String, at s: Int) -> String {
        let ns = r as NSString
        let head = ns.substring(to: s), tail = ns.substring(from: s)
        guard let m = articleBefore.firstMatch(in: head, range: NSRange(location: 0, length: (head as NSString).length)),
              let n = wordAfter.firstMatch(in: tail, range: NSRange(location: 0, length: (tail as NSString).length)) else { return r }
        let next = (tail as NSString).substring(with: n.range(at: 1))
        let vowel = (T.matches("^[aeiou]", next, options: .caseInsensitive) && !T.matches("^(uni|use|usu|eu|one)", next, options: .caseInsensitive))
            || T.matches("^(hour|honest|honou?r)", next, options: .caseInsensitive)
        let article = (head as NSString).substring(with: m.range(at: 2))
        let replaced = String(article.prefix(1)) + (vowel ? "n" : "")
        let p = m.range(at: 2).location
        return ns.replacingCharacters(in: NSRange(location: p, length: (article as NSString).length), with: replaced)
    }

    // MARK: What one edit suggests

    func suggest(_ d: PlainFixDictation) -> PlainFixSuggestion {
        let a = tokens(d.pasted), b = tokens(d.kept)
        var hs = T.align(a, b)
        var result = PlainFixSuggestion()
        var sent: [Int] = []
        var sentence = 0
        for x in a {
            sent.append(sentence)
            if [".", "!", "?", "\n"].contains(x.t) { sentence += 1 }
        }
        var size: [Int: Int] = [:], chg: [Int: Int] = [:]
        for (i, x) in a.enumerated() where x.w { size[sent[i], default: 0] += 1 }
        // "Basically, we" → "We": the last word only changed its capital.
        for k in hs.indices {
            let h = hs[k]
            if T.startOf(a, h.i), h.a.count > 1, !h.b.isEmpty, a[h.a.last!].t.lowercased() == b[h.b.last!].t.lowercased() {
                hs[k].a.removeLast()
                hs[k].b.removeLast()
            }
        }
        func isFormat(_ h: T.Hunk) -> Bool {
            let f = T.join(h.a.map { a[$0] }).lowercased(), t = T.join(h.b.map { b[$0] }).lowercased()
            if let n = T.number(f), Int(t) == n { return true }
            return T.shortMap[f] == t || T.fullMap[f] == t
        }
        for h in hs where !isFormat(h) {
            for i in h.a where a[i].w { chg[sent[i], default: 0] += 1 }
        }
        for h in hs {
            let A = h.a.map { a[$0] }, B = h.b.map { b[$0] }
            let f = T.join(A), t = T.join(B)
            let si = a.isEmpty ? 0 : sent[min(h.i, a.count - 1)]
            let st = h.i < a.count ? T.startOf(a, h.i) : a.isEmpty
            func push(_ rule: PlainFixRule, sure: Bool = false, once: Bool = false) {
                result.out.append(.init(rule: rule, sure: sure, once: once, at: (h.i, h.i + A.count)))
            }
            let n1 = T.number(f)
            let aw = A.filter(\.w), bw = B.filter(\.w)
            // Formats first: they are recognised by their shape. Number words
            // next to another number may be part of a longer one.
            let isolated = T.isolated(a, h.i..<(h.i + A.count))
            if !aw.isEmpty, let n1, isolated, T.matches("^[0-9]+$", t), Int(t) == n1 {
                push(PlainFixRule(kind: .digits, big: n1 >= 10))
                continue
            }
            let lowerF = f.lowercased(), lowerT = t.lowercased()
            if T.shortMap[lowerF] == lowerT { push(PlainFixRule(kind: .short)); continue }
            if T.fullMap[lowerF] == lowerT || T.shortMap[lowerT] == lowerF { push(PlainFixRule(kind: .long)); continue }
            if A.isEmpty, t == ",", h.i < a.count, ["and", "or"].contains(a[h.i].t.lowercased()),
               chances(PlainFixRule(kind: .listcomma, add: true), d.pasted).out.contains(where: { $0.0 == h.i }) {
                push(PlainFixRule(kind: .listcomma, add: true))
                continue
            }
            if B.isEmpty, f == ",", chances(PlainFixRule(kind: .listcomma, add: false), d.pasted).out.contains(where: { $0.0 == h.i }) {
                push(PlainFixRule(kind: .listcomma, add: false))
                continue
            }
            if h.i + A.count == a.count, A.count == 1, !A[0].w, B.count <= 1, bw.isEmpty {
                let nearEnd = hs.contains { $0.i != h.i && $0.i + $0.a.count >= a.count - 5 }
                // Near other changes at the end it belongs to a sign-off.
                if !nearEnd { push(PlainFixRule(kind: .end, from: f, to: t, filter: d.filter)) }
                continue
            }
            if A.count == 1, !A[0].w, B.count == 1, !B[0].w, ["—", "–", "\"", "…", "-"].contains(f), t != "\n" {
                push(PlainFixRule(kind: .symbol, from: f, to: t))
                continue
            }
            // Layout, and punctuation that needs the sentence around it.
            if A.contains(where: { $0.t == "\n" }) || B.contains(where: { $0.t == "\n" }) { continue }
            if (aw.isEmpty && bw.isEmpty) || (!aw.isEmpty && bw.isEmpty && !B.isEmpty && t != "," && t != "&") { continue }
            // Never learned: words added, a number whose value or words
            // changed (1.5 → 15, five → six), a day, month or time of day,
            // yes became no, a rewritten sentence, more than 3 words.
            if A.isEmpty { continue }
            func numbers(_ xs: [T.Token]) -> [String] {
                xs.filter { T.isNumber($0.t) }.map { $0.t.lowercased().replacingOccurrences(of: ",", with: "") }
            }
            if numbers(A) != numbers(B) { continue }
            if (A + B).contains(where: { T.isCalendar($0.t) }) && T.letters(f) != T.letters(t) { continue }
            if A.filter({ T.test(T.negation, $0.t) }).count != B.filter({ T.test(T.negation, $0.t) }).count { continue }
            if let changed = chg[si], changed > 3, Double(changed) / Double(size[si] ?? 1) > Self.rewrittenShare { continue }
            if aw.count > Self.maximumWords || bw.count > Self.maximumWords { continue }
            let sentenceLength = size[si] ?? 0
            // A greeting is a short first sentence with a comma; a sign-off
            // a short last one, with or without ("Thanks!").
            let hasComma = a.indices.contains { sent[$0] == si && a[$0].t == "," }
            let lastSentence = sent.last ?? 0
            let signoff = sentenceLength <= 4
                && ((hasComma && (si == 0 || h.i > a.count - 8)) || (si > 0 && si == lastSentence))
            if bw.isEmpty && t != "&" {
                let touchesNumber = (h.i > 0 && T.matches("^[0-9]", a[h.i - 1].t))
                    || (h.i + A.count < a.count && T.matches("^[0-9]", a[h.i + A.count].t))
                if touchesNumber || signoff { continue }
                if A.filter({ !$0.w }).allSatisfy({ $0.t == "," }) {
                    push(PlainFixRule(kind: .drop, from: T.join(aw)))
                }
                continue
            }
            let okB = B.indices.allSatisfy { k in
                B[k].w || B[k].t == "&" || (B[k].t == "." && k > 0 && T.matches(#"^\p{Lu}$"#, B[k - 1].t))
            }
            if A.contains(where: { !$0.w }) || !okB { continue }
            var F = f, Tx = t
            // Whether a word takes 's depends on the sentence, not its
            // spelling: adding or dropping it alone teaches nothing, and
            // "Prya" → "Priya's" is the name's fix. "Macys" → "Macy's" has
            // the same letters and stays a spelling fix.
            if A.count == 1, B.count == 1 {
                let (lf, lt) = (f.lowercased(), t.lowercased())
                if lf + "'s" == lt || lt + "'s" == lf { continue }
                if f.hasSuffix("'s") || t.hasSuffix("'s"), T.matches(#"^\p{Lu}"#, t), T.letters(f) != T.letters(t) {
                    F = T.stem(f)
                    Tx = T.stem(t)
                }
            }
            if st, T.matches(#"^\p{Lu}"#, F), T.matches(#"^\p{Lu}"#, Tx), isWord(aw[0].t.lowercased()), !bw.isEmpty, isWord(bw[0].t.lowercased()) {
                F = T.lowFirst(F)
                Tx = T.lowFirst(Tx)
            }
            // A capital the start of the sentence explains, and typing slips.
            if st, F.lowercased() == Tx.lowercased(), aw.count == 1, F == T.capFirst(Tx) { continue }
            if bw.contains(where: { $0.t.count > 1 && !isWord($0.t) && !isWord($0.t.lowercased()) && !T.matches(#"\p{Lu}|[0-9]"#, $0.t) }),
               aw.allSatisfy({ isWord($0.t) || isWord($0.t.lowercased()) }) {
                continue
            }
            func quotes(_ x: String) -> Int { x.filter { $0 == "'" }.count }
            let same = T.letters(F) == T.letters(Tx) && quotes(F) == quotes(Tx)
            let unknown = aw.contains { !isWord($0.t) && !isWord($0.t.lowercased()) }
            let named = T.matches(#"\p{Lu}"#, Tx) && T.similar(F, Tx) && !(st && !T.matches(#"\p{Lu}"#, String(Tx.dropFirst())))
            let sure = same || unknown || named
            let once = unknown || (same && T.matches(#"\p{Ll}\p{Lu}"#, Tx))
            // A different number of words is a joined spelling ("Flexi loop"
            // → "FlexiLoop") or a close look-alike; anything more is words
            // added ("Prya" → "Priya and Sam").
            if aw.count != bw.count, !same, !T.similar(F, Tx) { continue }
            // A phrase that depends on the next word.
            if !sure, aw.count > 1 || bw.count > 1, T.matches("^(of|to|for|in|on|at|with|by|from)$", aw.last!.t, options: .caseInsensitive) {
                continue
            }
            // "you need" → "try" leaves "to" behind: a rewording that changes
            // how many words there are is part of a longer phrase, which a
            // swap of the words alone would break elsewhere ("if you need to").
            if !sure, aw.count != bw.count { continue }
            if !sure, signoff { continue }
            let isGreeting = st && si == 0 && (T.test(T.greeting, aw[0].t) || bw.first.map { T.test(T.greeting, $0.t) } == true)
            let filter = isGreeting ? d.filter : nil
            var rule = PlainFixRule(kind: .swap, from: F, to: Tx, filter: filter)
            if same && F.lowercased() == Tx.lowercased() { rule.exact = true }
            push(rule, sure: sure, once: once)
            // The same fix tied to a neighbouring word, for ordinary words that
            // are right elsewhere.
            // A capital fix's versions keep its case in their keys, so
            // opposite capital fixes stay apart.
            let near = rule.key
            func tied(_ from: String, _ to: String) -> PlainFixRule {
                var tiedRule = PlainFixRule(kind: .swap, from: from, to: to, filter: filter)
                tiedRule.exact = rule.exact
                return tiedRule
            }
            if h.i > 0, a[h.i - 1].w {
                let l = a[h.i - 1]
                // "The" at a sentence start is "the" elsewhere; "I", "I'm"
                // and names keep their capital.
                let lt = T.startOf(a, h.i - 1) && l.t != "I" && !l.t.hasPrefix("I'") && isWord(l.t.lowercased()) ? T.lowFirst(l.t) : l.t
                result.out.append(.init(
                    rule: tied(l.t.lowercased() + " " + F, lt + " " + Tx),
                    sure: sure, once: once, near: near, at: (h.i - 1, h.i + A.count)
                ))
            }
            if h.i + A.count < a.count, a[h.i + A.count].w {
                let r = a[h.i + A.count]
                result.out.append(.init(
                    rule: tied(F + " " + r.t.lowercased(), Tx + " " + r.t),
                    sure: sure, once: once, near: near, at: (h.i, h.i + A.count + 1)
                ))
            }
        }
        result.changed = Set(hs.flatMap(\.a))
        result.hunks = hs
        return result
    }

    // MARK: Learning

    /// The pasted text with every rule for its filter applied, longest
    /// `from` first.
    func clean(_ text: String, filter: String) -> String {
        clean(text, filter: filter, with: rules.map(\.rule))
    }

    func clean(_ text: String, filter: String, with rules: [PlainFixRule], inPaste: Bool = false) -> String {
        var r = inPaste ? text : T.norm(text)
        let active = rules.filter { $0.filter == nil || $0.filter == filter }
        for rule in active.enumerated().sorted(by: { (lhs, rhs) in
            let (l, r) = ((lhs.element.from as NSString?)?.length ?? 0, (rhs.element.from as NSString?)?.length ?? 0)
            return l != r ? l > r : lhs.offset < rhs.offset
        }).map(\.element) {
            r = apply(rule, r, inPaste: inPaste)
        }
        return r
    }

    /// The person's number styles found in one dictation, one per pattern.
    private func styles(_ pasted: String, _ kept: String) -> (tallies: [String: PlainFixShape.Tally], used: [String]) {
        var tallies: [String: PlainFixShape.Tally] = [:]
        for shape in PlainFixShape.all { tallies[shape.name] = PlainFixShape.tally(shape, pasted: pasted, kept: kept) }
        var best: [String: String] = [:]
        var order: [String] = []
        for shape in PlainFixShape.all {
            let tally = tallies[shape.name]!
            guard tally.did > 0, tally.left == 0 else { continue }
            let pattern = shape.regex.pattern
            if let current = best[pattern] {
                if tally.did > tallies[current]!.did { best[pattern] = shape.name }
            } else {
                best[pattern] = shape.name
                order.append(pattern)
            }
        }
        return (tallies, order.map { best[$0]! })
    }

    /// The fixes the person made in one dictation, as rule keys, for
    /// counting repeat fixes.
    func fixKeys(pasted: String, kept: String, filter: String) -> Set<String> {
        let (p, k) = (T.norm(pasted), T.norm(kept))
        var keys = Set<String>()
        var q = p
        for name in styles(p, k).used {
            keys.insert(PlainFixRule(kind: .shape, from: name).key)
            q = apply(PlainFixRule(kind: .shape, from: name), q)
        }
        for candidate in suggest(PlainFixDictation(id: "", filter: filter, pasted: q, kept: k)).out where candidate.near == nil {
            keys.insert(candidate.rule.key)
        }
        return keys
    }

    /// Learns from one more dictation. With `counts` false its put-backs
    /// are left out, as for a dictation already counted before a launch.
    func observe(_ input: PlainFixDictation, counts: Bool = true) {
        var d = input
        d.pasted = T.norm(d.pasted)
        d.kept = T.norm(d.kept)
        let raw = d.pasted
        let (tallies, used) = styles(d.pasted, d.kept)
        for name in used { d.pasted = apply(PlainFixRule(kind: .shape, from: name), d.pasted) }
        var s = suggest(d)
        let n = seen.count
        seen.append(Seen(dictation: d, pasted: d.pasted, raw: raw, tallies: tallies, shapes: used, suggestion: s))

        // Put back: WorkFlow made the fix in what it pasted and the person
        // kept the original, or changed it to something else.
        let made = d.made.map(T.norm)
        var index = 0
        while index < rules.count {
            var rule = rules[index]
            if let filter = rule.rule.filter, filter != d.filter { index += 1; continue }
            guard counts, let made, chances(rule.rule, made).out.count < chances(rule.rule, rule.rule.kind == .shape ? raw : d.pasted).out.count else {
                index += 1
                continue
            }
            let kept: Int
            if rule.rule.kind == .shape {
                kept = tallies[rule.rule.from ?? ""]?.left ?? 0
            } else if rule.rule.kind == .swap {
                kept = changedBack(rule.rule, raw: raw, made: made, kept: d.kept)
            } else {
                kept = chances(rule.rule, d.pasted).out.filter { spared(s, ($0.0, $0.1), rule.rule) }.count
            }
            if kept > 0 { rule.putBacks += 1 }
            if rule.putBacks >= Self.putBacksToSwitchOff {
                rule.offAt = n
                off.append(rule)
                rules.remove(at: index)
            } else {
                rules[index] = rule
                index += 1
            }
        }

        for name in used { s.out.append(.init(rule: PlainFixRule(kind: .shape, from: name), at: (-1, -1))) }
        for found in s.out {
            var versions = [found]
            if !found.sure && found.rule.filter == nil {
                var narrow = found
                narrow.rule.filter = d.filter
                narrow.wide = found.rule.key
                versions.append(narrow)
            }
            for version in versions {
                let key = version.rule.key
                if candidates[key] == nil {
                    candidates[key] = CandidateState(candidate: version)
                    candidateOrder.append(key)
                }
                if candidates[key]!.dictations.last != n { candidates[key]!.dictations.append(n) }
                if version.sure { candidates[key]!.sure = true }
                if version.once { candidates[key]!.once = true }
            }
        }

        let ruleKeys = { Set(self.rules.map(\.rule.key)) }
        for key in candidateOrder {
            guard let c = candidates[key], c.dictations.last == n else { continue }
            var current = ruleKeys()
            if current.contains(key) || isBlocked(c.candidate) { continue }
            if let near = c.candidate.near, current.contains(near) { continue }
            if let wide = c.candidate.wide {
                if current.contains(wide) { continue }
                if let base = candidates[wide], share(base.candidate.rule) >= Self.share { continue }
            }
            let need = c.once ? Self.learnAfterUnknownWord : c.sure ? Self.learnAfterLookAlike : Self.learnAfterOrdinary
            if c.dictations.count < need { continue }
            if share(c.candidate.rule) < Self.share { continue }
            // The plain rule will do.
            if let near = c.candidate.near, let base = candidates[near], share(base.candidate.rule) >= Self.share { continue }
            let rule = c.candidate.rule
            if rule.kind == .swap, rules.contains(where: { $0.rule.kind == .swap && $0.rule.from?.lowercased() == rule.from?.lowercased() }) {
                continue
            }
            rules.append(Learned(rule: rule, learnedAt: n, near: c.candidate.near))
            current.insert(key)
        }
    }

    /// A rule the person undid or put back twice stays off, with its
    /// one-filter and neighbour-word versions.
    private func isBlocked(_ candidate: PlainFixSuggestion.Candidate) -> Bool {
        let stopped = undone.union(off.map(\.rule.key))
        let wideStopped = Set(undone.map(Self.wide)).union(off.map(\.rule.wideKey)).union(off.compactMap(\.near).map(Self.wide))
        if stopped.contains(candidate.rule.key) || wideStopped.contains(candidate.rule.wideKey) { return true }
        if let near = candidate.near, wideStopped.contains(Self.wide(near)) { return true }
        return false
    }

    /// A key with its filter part removed.
    static func wide(_ key: String) -> String {
        var parts = key.split(separator: "|", omittingEmptySubsequences: false)
        guard let last = parts.indices.last else { return key }
        parts[last] = ""
        return parts.joined(separator: "|")
    }

    /// Places where WorkFlow wrote the swap's words and the person put
    /// other words in their place, the original or another one. Words the
    /// change kept apart from capitals or 's are left out first, so a
    /// deletion ("Hi Priya, thanks" to "Thanks"), a change beside the fix, a
    /// capital the sentence start gave or took, an added 's or a rewrite of
    /// more than 3 words puts nothing back. A capital fix's own word must
    /// match in capitals.
    private func changedBack(_ rule: PlainFixRule, raw: String, made: String, kept: String) -> Int {
        let mt = T.tokens(made), kt = T.tokens(kept)
        let wrote = Set(T.align(T.tokens(raw), mt).flatMap(\.b))
        let hunks = T.align(mt, kt)
        let words = lowered(made).words
        let to = lowered(rule.to ?? "").words
        guard let last = to.last else { return 0 }
        var count = 0
        for i in mt.indices where i + to.count <= mt.count {
            guard Array(words[i..<(i + to.count)]) == to || (to.count == 1 && words[i] == last + "'s") else { continue }
            let mine = Set((i..<(i + to.count)).filter(wrote.contains))
            let replaced = hunks.contains { h in
                guard h.a.contains(where: mine.contains) else { return false }
                var gone = h.a.filter { mt[$0].w }, put = h.b.filter { kt[$0].w }
                for g in gone {
                    let exact = rule.exact && mine.contains(g)
                    let match = put.firstIndex { p in
                        exact ? T.stem(mt[g].t) == T.stem(kt[p].t) : T.stem(mt[g].t.lowercased()) == T.stem(kt[p].t.lowercased())
                    }
                    if let match {
                        put.remove(at: match)
                        gone.removeAll { $0 == g }
                    }
                }
                return gone.contains(where: mine.contains) && !put.isEmpty && gone.count <= 3 && put.count <= 3
            }
            if replaced { count += 1 }
        }
        return count
    }

    private func spared(_ s: PlainFixSuggestion, _ place: (Int, Int), _ rule: PlainFixRule) -> Bool {
        if rule.kind == .listcomma, rule.add == true {
            return !s.out.contains { $0.rule.kind == .listcomma && $0.at.0 == place.0 }
                && !s.hunks.contains { $0.i == place.0 || $0.i + $0.a.count == place.0 }
        }
        for q in place.0..<max(place.0, place.1) where s.changed.contains(q) { return false }
        return true
    }

    /// The part of the rule's chances where the person made the fix.
    func share(_ rule: PlainFixRule) -> Double {
        var did = 0, left = 0
        let key = rule.key
        for seen in seen where rule.filter == nil || rule.filter == seen.dictation.filter {
            if rule.kind == .shape {
                let name = rule.from ?? ""
                did += seen.shapes.contains(name) ? seen.tallies[name]?.did ?? 0 : 0
                left += seen.tallies[name]?.left ?? 0
                continue
            }
            for o in chances(rule, seen.pasted).out {
                if seen.suggestion.out.contains(where: { $0.rule.key(filter: rule.filter) == key && $0.at.0 <= o.0 && $0.at.1 >= o.1 }) {
                    did += 1
                } else if spared(seen.suggestion, (o.0, o.1), rule) {
                    left += 1
                }
            }
        }
        let total = did + left
        return Double(did) / Double(total == 0 ? 1 : total)
    }
}
