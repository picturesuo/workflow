import Foundation

/// Whether a dictation sounds like math or science homework, scored on this
/// Mac from its words alone: spoken operations and subject words count for
/// math, money, clock times, dates and errands count against it.
///
/// The patterns, weights and caps are a straight port of a prototype that
/// was tuned on a 30-sentence development set and then frozen before it was
/// scored on 50 held-out sentences, so they are not to be tuned against the
/// held-out set. `SubjectSignalsTests` holds both sets and the prototype's own
/// scores, and fails if this port drifts from it. Matching quirks are kept on
/// purpose: number words inside operand patterns have no word boundaries
/// ("someone plus two" counts), and "am" is a clock cue.
///
/// Auto uses only the everyday verdict, as a guard: when the learner guesses
/// Math & science but this reads the text as everyday, the pick becomes
/// unsure. Everyday text sent to the math filter is the costly error.
struct SubjectSignals: Sendable {
    enum Verdict: String, Equatable, Sendable {
        case math, unsure, everyday
    }

    struct Score: Equatable, Sendable {
        let math: Double
        let everyday: Double
        /// Short names of what counted for math, strongest first.
        let cues: [String]

        var margin: Double { math - everyday }
    }

    /// How far math must outscore everyday cues before Auto switches.
    enum Sensitivity: Int, CaseIterable, Identifiable, Sendable {
        case careful = 4
        case balanced = 3
        case eager = 2

        var id: Int { rawValue }
        var margin: Double { Double(rawValue) }

        var displayName: String {
            switch self {
            case .careful: "Careful"
            case .balanced: "Balanced"
            case .eager: "Eager"
            }
        }

        init(margin: Int) {
            self = Sensitivity(rawValue: margin) ?? .balanced
        }
    }

    /// At or below this margin a dictation is everyday; the prototype's value.
    static let everydayMargin = 0.5
    /// Subject words add one each, up to this many.
    static let maximumSubjectWords = 4

    /// The person's own subject words and phrases, each as whole tokens.
    let subjectEntries: [[String]]
    /// The person's own everyday words, counted together like the built-in
    /// errand words: one each, at most two.
    let everydayEntries: [[String]]

    /// Entries and transcripts are split into the same whole tokens of
    /// letters and digits, so "H2O" and "x-axis" match as they were typed.
    init(subjectWords: [String] = [], everydayWords: [String] = []) {
        subjectEntries = Self.normalized(subjectWords).map { $0.split(separator: " ").map(String.init) }
        everydayEntries = Self.normalized(everydayWords).map { $0.split(separator: " ").map(String.init) }
    }

    func score(_ text: String) -> Score {
        let t = text.lowercased()
        let whole = NSRange(t.startIndex..., in: t)
        var math = 0.0
        var everyday = 0.0
        var cues: [(weight: Double, name: String)] = []

        for rule in Self.strong {
            let matches = rule.regex.matches(in: t, range: whole)
            guard let first = matches.first else { continue }
            let gained = rule.weight * Double(min(matches.count, 2))
            math += gained
            let name = rule.name ?? Range(first.range, in: t).map { String(t[$0]) } ?? ""
            cues.append((gained, name))
        }

        let words = Self.letterRuns.matches(in: t, range: whole).compactMap { Range($0.range, in: t).map { String(t[$0]) } }
        let tokens = Self.tokens(t)
        var found = Set(words.filter { Self.vocabulary.contains($0) })
        for entry in subjectEntries where Self.occurrences(of: entry, in: tokens) > 0 {
            found.insert(entry.joined(separator: " "))
        }
        var vocabulary = found.sorted()
        // The prototype looks for this one phrase anywhere, even inside longer words.
        if t.contains("expected value") { vocabulary.append("expected value") }
        if !vocabulary.isEmpty {
            math += Double(min(vocabulary.count, Self.maximumSubjectWords))
            // A subject word next to a quantity reads as a stated measurement or result.
            if Self.number.firstMatch(in: t, range: whole) != nil { math += 1 }
        }

        for (regex, weight) in Self.everyday {
            let count = regex.numberOfMatches(in: t, range: whole)
            if count > 0 { everyday += weight * Double(min(count, 2)) }
        }
        let ownEveryday = everydayEntries.reduce(0) { $0 + Self.occurrences(of: $1, in: tokens) }
        everyday += Double(min(ownEveryday, 2))

        let ordered = cues.enumerated()
            .sorted { $0.element.weight != $1.element.weight ? $0.element.weight > $1.element.weight : $0.offset < $1.offset }
            .map(\.element.name)
        return Score(math: math, everyday: everyday, cues: Self.unique(ordered + vocabulary))
    }

    func verdict(for score: Score, sensitivity: Sensitivity) -> Verdict {
        if score.margin >= sensitivity.margin { return .math }
        if score.margin <= Self.everydayMargin { return .everyday }
        return .unsure
    }

    func verdict(_ text: String, sensitivity: Sensitivity = .balanced) -> Verdict {
        verdict(for: score(text), sensitivity: sensitivity)
    }

    // MARK: - Frozen prototype rules

    private struct Rule {
        let regex: NSRegularExpression
        let weight: Double
        /// The cue's name in History; nil uses the words that matched.
        let name: String?
    }

    private static let numberWords = """
        zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen \
        sixteen seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety hundred \
        thousand million half third quarter point negative
        """.split(separator: " ").joined(separator: "|")
    private static let num = #"(?:\d+(?:[.,]\d+)?|"# + numberWords + ")"
    private static let variable = #"(?:\b[xyznbkmtv]\b)"#
    private static let operand = "(?:\(num)|\(variable))"

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    private static let strong: [Rule] = [
        Rule(regex: regex(#"\b(?:equals?|equal to)\b|="#), weight: 2, name: "equals"),
        Rule(regex: regex(#"\bsquared\b|\bcubed\b|[²³]|\^"#), weight: 2, name: "squared"),
        Rule(regex: regex(#"\bto the (?:\w+ )?power\b|\bpower of\b"#), weight: 2, name: "power"),
        Rule(regex: regex(#"\bsquare roots?\b|√"#), weight: 2, name: "square root"),
        Rule(regex: regex(#"\bfactorial\b"#), weight: 2, name: "factorial"),
        Rule(regex: regex(#"\bdivided by\b|\bmultiplied by\b|\bdivide (?:both sides )?by\b|\bmultiply\b"#), weight: 1.5, name: "divided by"),
        Rule(regex: regex("\(operand)\\s+(?:times|x|×)\\s+\(operand)"), weight: 1.5, name: "times"),
        Rule(regex: regex("\(operand)\\s+(?:plus|minus|\\+|−)\\s+\(operand)"), weight: 1.5, name: "plus or minus"),
        Rule(regex: regex("\(operand)\\s+over\\s+\(operand)"), weight: 1.5, name: "over"),
        Rule(regex: regex("\(num)\\s+choose\\s+\(num)"), weight: 2, name: "choose"),
        Rule(regex: regex(#"\blog(?:arithm)?\b(?: base)?"#), weight: 2, name: "log"),
        Rule(regex: regex(#"\bderivative\b|\bintegra(?:l|te)\b|\blimit as\b|\bapproaches\b"#), weight: 2, name: nil),
        Rule(regex: regex(#"\bf of x\b|\bf\(x\)|\bdx\b"#), weight: 2, name: "f of x"),
    ]

    static let vocabulary: Set<String> = Set("""
        equation equations function functions solve simplify factor expand prove theorem slope intercept vector
        matrix determinant magnitude probability variance deviation median hypotenuse triangle circle radius
        angle angles sine cosine tangent pi polynomial fraction ratio integer coefficient exponent velocity
        acceleration accelerates force mass energy kinetic momentum newtons joules watts volts amps ohms
        resistance resistor voltage wavelength frequency hertz nanometers molar mole moles molecule atom atoms
        reaction react oxygen hydrogen acid ph density celsius kelvin fahrenheit formula grams kilogram kilograms
        cubic centimeters interior hexagon perimeter area volume sum quotient intercept pythagorean
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static let everyday: [(NSRegularExpression, Double)] = [
        (regex(#"\$|\bdollars?\b|\bbucks\b|\bcents\b"#), 2),
        (regex(#"\bpercent off\b|% off\b"#), 2),
        (regex(#"\b\d{1,2}:\d{2}\b|\ba\.?m\.?\b|\bp\.?m\.?\b|\bo'?clock\b"#), 1.5),
        (regex(#"\b(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|weekend|tonight|tomorrow|tuesdays)\b"#), 1),
        (regex(#"\b(?:january|february|march|april|may|june|july|august|september|october|november|december)\b"#), 1),
        (regex(#"\b(?:dinner|lunch|party|flight|meeting|tickets?|store|sale|rent|appointment|birthday|anniversary|"#
            + #"pizzas?|concert|hotel|gas|milk|eggs|sugar|bagels|recipe|guests|chairs|relatives|kids|mom|baby|"#
            + #"traffic|movie|address|street|grade|essay|semester|gpa|stadium|game|team|package|battery)\b"#), 1),
        (regex(#"\b(?:call|text) me\b|\bpick up\b|\bremind me\b"#), 1),
    ]

    private static let number = regex(num)
    private static let letterRuns = regex("[a-z]+")

    // MARK: - Helpers

    /// Lowercased runs of letters and digits.
    static func tokens(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !(("a"..."z").contains($0) || ("0"..."9").contains($0)) }).map(String.init)
    }

    /// Each entry as its tokens joined by single spaces, so "Eigen-value "
    /// is "eigen value" and "H2O" is "h2o".
    static func normalized(_ words: [String]) -> [String] {
        var seen = Set<String>()
        return words.compactMap { word in
            let key = tokens(word).joined(separator: " ")
            return key.isEmpty || !seen.insert(key).inserted ? nil : key
        }
    }

    /// How often an entry's tokens appear in a row among the transcript's.
    private static func occurrences(of entry: [String], in tokens: [String]) -> Int {
        guard !entry.isEmpty, tokens.count >= entry.count else { return 0 }
        return (0...(tokens.count - entry.count)).filter { Array(tokens[$0..<($0 + entry.count)]) == entry }.count
    }

    private static func unique(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }
}
