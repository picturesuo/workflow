import Foundation

/// Accepts math symbols only where the speaker said the operation. A filter
/// may write "square root of sixteen" as "√16", "five times three" as "5 x 3",
/// "ten percent" as "10%", or "x squared plus one" as "x² + 1", but cleanup
/// must never introduce an operation, a sign, or a percentage, solve anything,
/// or guess how far a radical extends. Anything else falls back to the local
/// transcript.
enum MathNotationGuard {
    private struct SpokenSymbol {
        let written: NSRegularExpression
        let spoken: NSRegularExpression
        /// Phrases in which this symbol's spoken word says another sign, so
        /// it pays for none of this one: the "plus" of "plus or minus" is "±".
        var saysAnotherSign: NSRegularExpression?
    }

    private static func pattern(_ value: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: value, options: [.caseInsensitive])
    }

    private static let plusOrMinus = #"\bplus(?:\s+or\s+|-)minus\b"#
    private static let minusOrPlus = #"\bminus(?:\s+or\s+|-)plus\b"#
    /// Each holds exactly one "plus" and one "minus", so "three plus or minus
    /// four" says "3 ± 4" and never "3 − 4".
    private static let plusAndMinusPairs = pattern(plusOrMinus + "|" + minusOrPlus)

    /// Each symbol may be added at most as many times as the source says it.
    private static let spokenSymbols = [
        SpokenSymbol(written: pattern(#"[%％]"#), spoken: pattern(#"\bper\s?cent\b"#)),
        SpokenSymbol(written: pattern("±"), spoken: pattern(plusOrMinus)),
        SpokenSymbol(written: pattern("∓"), spoken: pattern(minusOrPlus)),
        SpokenSymbol(written: pattern(#"\+"#), spoken: pattern(#"\bplus\b"#), saysAnotherSign: plusAndMinusPairs),
        SpokenSymbol(written: pattern(#"="#), spoken: pattern(#"\bequals?\b|\bequal\s+to\b"#)),
        // A minus sign: "−"; a hyphen or en dash before a number with no word
        // before it, "-4" or "–4"; or one spaced between operands on one
        // line, "5 - 3" or "5 – 3". A "- " list marker and the en dash of a
        // range, "5–10", "5%–10%" or "20°–30°", are not one.
        SpokenSymbol(
            written: pattern(
                #"−|(?<![\p{L}\p{N}\-])-(?=\d)|(?<![\p{L}\p{N}\-–%％°′″])–(?=\d)"#
                    + #"|(?<=[\p{N})]|\b[a-z])[ \t]+[-–][ \t]+(?=[\p{N}(√]|[a-z]\b)"#
            ),
            spoken: pattern(#"\bminus\b|\bnegative\b|\bdash\b"#),
            saysAnotherSign: plusAndMinusPairs
        ),
        SpokenSymbol(
            written: pattern(#"[\^⁰¹²³⁴⁵⁶⁷⁸⁹]+"#),
            spoken: pattern(#"\bsquared\b|\bcubed\b|\bto\s+the\s+(?:\w+\s+)?power\b|\bpower\s+of\b|\bexponent\b"#)
        )
    ]

    static func isGrounded(_ cleaned: String, source: String) -> Bool {
        for (index, symbol) in spokenSymbols.enumerated() {
            let added = max(0, matches(symbol.written, in: cleaned) - matches(symbol.written, in: source))
            let said = matches(symbol.spoken, in: source) - (symbol.saysAnotherSign.map { matches($0, in: source) } ?? 0)
            // "square meters per second" says the power of m²/s only through
            // its unit, so "square" pays only for a rate the reply writes.
            let unitPowers = index == spokenSymbols.count - 1 ? writtenUnitPrefixPowers(cleaned, source: source) : 0
            guard added <= said + unitPowers else { return false }
        }

        let addedRoots = max(0, count("√", in: cleaned) - count("√", in: source))
        guard addedRoots <= spokenSquareRoots(in: source) else { return false }

        let addedProducts = max(0, multiplicationSigns(in: cleaned) - multiplicationSigns(in: source))
        guard addedProducts <= operations(spokenProductPattern, in: source) else { return false }

        guard divisionsAreSpoken(cleaned, source: source) else { return false }

        // "Square root of x plus one" does not say whether the radical covers
        // the sum, so a newly parenthesized radicand is a guessed structure
        // unless the speaker grouped it out loud.
        let addedGroupedRoots = count("√(", in: cleaned) - count("√(", in: source)
        if addedGroupedRoots > 0 {
            let lower = source.lowercased()
            let saysGrouping = ["quantity", "parenthes", "bracket", "open paren"].contains { lower.contains($0) }
            guard saysGrouping else { return false }
        }
        return true
    }

    private static func matches(_ pattern: NSRegularExpression, in text: String) -> Int {
        pattern.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    private static let squareRootPattern = try! NSRegularExpression(
        pattern: #"\bsquare[\s-]+roots?\b"#,
        options: [.caseInsensitive]
    )

    private static func spokenSquareRoots(in source: String) -> Int {
        squareRootPattern.numberOfMatches(in: source, range: NSRange(source.startIndex..., in: source))
    }

    /// "×", or a standalone x between two operands, such as "5 x 3" or "a x b".
    private static let signPattern = try! NSRegularExpression(
        pattern: #"×|(?<=[\p{L}\p{N})\]])\s+[xX]\s+(?=[\p{L}\p{N}(\[√])"#
    )

    private static func multiplicationSigns(in text: String) -> Int {
        signPattern.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static let spokenProductPattern = try! NSRegularExpression(
        pattern: #"([\p{L}\p{N}.)]+)[\s,]+(?:times|multiplied\s+by)\s+([\p{L}\p{N}(]+)"#,
        options: [.caseInsensitive]
    )

    /// A spoken operand, read after its spoken numbers are digits: a number,
    /// a letter, a Greek letter's name or a function's, up to six in a row
    /// ("4 a c", "2 pi", "delta x", "sine x", "G m 1 m 2"), or any one word.
    private static let operandWord = #"\b(?:\d+(?:\.\d+)?|[a-z]|alpha|beta|gamma|delta|epsilon|zeta|eta|theta|iota|kappa|lambda|mu|nu|xi|omicron|pi|rho|sigma|tau|upsilon|phi|chi|psi|omega|sine|cosine|tangent|secant|cosecant|cotangent|sin|cos|tan|sec|csc|cot|log|ln|sub|naught|nought)\b"#
    private static let operandPhrase = operandWord + #"(?:\s+"# + operandWord + #"){0,5}"#
    private static let powerWord =
        #"(?:\d+|[a-z]|(?:negative|minus)\s+\w+|one|two|three|four|five|six|seven|eight|nine|ten|half|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|eleventh|twelfth|nth|\p{L}+ieth)\b"#
    private static let operandPower = #"(?:\s+(squared|cubed)\b|\s+((?:to\s+the|raised\s+to(?:\s+the)?)\s+(?:power\s+of\s+)?"# + powerWord + #"(?:\s+power\b)?))?"#
    private static let saidGroup = #"(?:paren(?:thesis|theses)?|parens|bracket)"#
    /// "[the quantity|open paren …] A [power][ close paren [power]][, all]
    /// over|divided by|slash [the quantity|open paren][the square root of] B
    /// [power]".
    private static let spokenDivisionPattern = try! NSRegularExpression(
        pattern: "(" + operandPhrase + #"|[\p{L}\p{N}.)]+)"# + operandPower + #"(\s+close\s+"# + saidGroup + operandPower + ")?"
            + #"[\s,]+(all\s+)?(?:over|divided\s+by|slash)\s+(?:(?:negative|minus)\s+)?(the\s+quantity\s+|open\s+"# + saidGroup
            + #"\s+)?(?:(?:the\s+)?square\s+root\s+of\s+)?("#
            + operandPhrase + #"|[\p{L}\p{N}(][\p{L}\p{N}.]*)"# + operandPower,
        options: [.caseInsensitive]
    )
    /// A power said after the close of a group opened after the division
    /// sign: "over open paren x plus one close paren squared".
    private static let closingGroupPower = try! NSRegularExpression(
        pattern: #"^[^.;!?]*?\bclose\s+"# + saidGroup + operandPower, options: [.caseInsensitive]
    )
    /// Greek letters and functions as written.
    private static let writtenNames: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε", "zeta": "ζ", "eta": "η",
        "theta": "θ", "iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ",
        "omicron": "ο", "pi": "π", "rho": "ρ", "sigma": "σ", "tau": "τ", "upsilon": "υ", "phi": "φ",
        "chi": "χ", "psi": "ψ", "omega": "ω",
        "sub": "", "naught": "0", "nought": "0",
        "sine": "sin", "cosine": "cos", "tangent": "tan", "secant": "sec", "cosecant": "csc", "cotangent": "cot",
    ]
    private static let clauseStart = try! NSRegularExpression(pattern: #"[.;!?]"#)
    private static let theQuantity = try! NSRegularExpression(
        pattern: #"\b(?:the\s+quantity|open\s+"# + saidGroup + #")\b"#, options: [.caseInsensitive]
    )

    private struct SpokenDivision {
        /// Each operand as written, "2a", "δx" or "sinx", with "^2", "^3" or
        /// "^*" for a power said some other way; a unit word also as its
        /// abbreviations, "grams" as "g".
        let left: [String]
        let right: [String]
        /// A power said after "close paren", which belongs to the group.
        let leftGroupPower: String
        let rightGroupPower: String
        let groupsLeft: Bool
        let groupsRight: Bool
    }

    /// The same operand, with the same power: "x^*" stands for any written
    /// power of x, as "to the fourth" may be written "x⁴".
    private static func operand(_ said: String, matches written: String) -> Bool {
        func split(_ value: String) -> (base: Substring, power: Substring?) {
            guard let caret = value.firstIndex(of: "^") else { return (value[...], nil) }
            return (value[..<caret], value[value.index(after: caret)...])
        }
        let (saidBase, saidPower) = split(said)
        let (writtenBase, writtenPower) = split(written)
        guard saidBase == writtenBase else { return false }
        return saidPower == "*" ? writtenPower != nil : saidPower == writtenPower
    }

    private struct Division: Hashable {
        let left: String
        let right: String
    }

    /// A written "/" or "÷" with the operands on either side of it.
    private struct WrittenDivision {
        /// Nil when an operand is a symbol the reader cannot read, as in
        /// "5! / 3!" or "50% / 2".
        let pair: Division?
        /// The operands' facing ends, compared with a spoken rate: the "1"
        /// of "(x + 1) / 2" and the "x" of "f(x) / g(x)".
        let edges: Division?
        /// The operands read outward from the sign, one entry per word,
        /// dot or group, so a spoken operand may be any run of them next to
        /// the sign: "sin x" or "x" of "sin x / cos x", "1" of "(x + 1) / 2"
        /// and "com" or "github.com" of "github.com/index".
        let leftRun: [String]
        let rightRun: [String]
        /// The power written after a group operand, "^2" of "(x + 1)²".
        let leftGroupPower: String
        let rightGroupPower: String
        /// The parts of a group of several operands on each side, as in
        /// "(x + 1)", which the speaker must have grouped out loud on the
        /// right, and on the left when `leftNeedsGrouping`.
        let leftParts: [String]
        let rightParts: [String]
        let groupHasSum: Bool
        /// A left group holding anything but operands and product signs,
        /// such as a sum, "±" or a dash, must be said grouped; "(sin x)/x"
        /// reads the same as "sin x/x".
        let leftNeedsGrouping: Bool
        /// Checked elsewhere or not arithmetic: a compact "3/5" written in
        /// digits keeps the exact date and fraction token checks, and a
        /// common prose slash such as "yes / no" or "and/or" is punctuation.
        let isExempt: Bool
    }

    /// Every division the reply writes must be one the speaker said or wrote:
    /// a written one with the same two operands, or a spoken one whose
    /// operands, as spoken, are runs of written operands next to the sign:
    /// "three over four" grounds "3 / 4", "pi over two a" "π / 2a" and
    /// "three over four a day" "3/4 a day", never "6 / 7", "x/y" or "1 / 2"
    /// for "one over two a". A sign before an operand, as in "3 / −4",
    /// belongs to the minus check, not the pair. Each entry grounds one written division; a
    /// spoken rate's spellings, "m/s" or "m/sec", are one entry, so a rate
    /// is written at most once. A division beside an operand the reader
    /// cannot read, as in "5! / 3!", needs a spoken division the reply no
    /// longer says and no readable division used, or one the source wrote
    /// the same way.
    private static func divisionsAreSpoken(_ cleaned: String, source: String) -> Bool {
        let sourceDivisions = writtenDivisions(in: source)
        var sourcePairs = sourceDivisions.compactMap(\.pair)
        var spoken = spokenDivisions(in: source)
        var rates = unitRates(in: source).map(\.pairs)
        let unitWords = spokenUnitSpellings(in: source)
        var spokenCuesUsed = 0
        let written = writtenDivisions(in: cleaned).filter { !$0.isExempt }
        for division in written {
            guard let pair = division.pair, let edges = division.edges else { continue }
            if let index = sourcePairs.firstIndex(of: pair) {
                sourcePairs.remove(at: index)
                continue
            }
            spokenCuesUsed += 1
            // "(x + 1) / 2" needs "the quantity" or "all over" on that
            // division's own side; a rate's product of units, "J/(g·°C)",
            // needs each unit said.
            let lefts = [pair.left] + division.leftRun.indices.map { division.leftRun[$0...].joined() }
            let rights = [pair.right] + division.rightRun.indices.map { division.rightRun[...$0].joined() }
            let samePower: (String, String) -> Bool = { said, written in said == "^*" ? !written.isEmpty : said == written }
            if let index = spoken.firstIndex(where: { said in
                said.left.contains { word in lefts.contains { operand(word, matches: $0) } }
                    && said.right.contains { word in rights.contains { operand(word, matches: $0) } }
                    && samePower(said.leftGroupPower, division.leftGroupPower)
                    && samePower(said.rightGroupPower, division.rightGroupPower)
                    && (!division.leftNeedsGrouping || said.groupsLeft) && (division.rightParts.isEmpty || said.groupsRight)
            }) {
                spoken.remove(at: index)
            } else if let index = rates.firstIndex(where: { $0.contains(pair) || $0.contains(edges) }),
                      division.leftParts.isEmpty && division.rightParts.isEmpty
                        || !division.groupHasSum && (division.leftParts + division.rightParts).allSatisfy(unitWords.contains) {
                rates.remove(at: index)
            } else {
                return false
            }
        }
        // A division beside an operand the reader cannot read, as in
        // "5! / 3!", "90°/s" or "https://", uses up a spoken "over",
        // "divided by", "slash" or "per" no readable division used.
        let unreadable = written.filter { $0.pair == nil }.count
        let spokenCues = max(0, matches(spokenDivisionCue, in: source) - matches(spokenDivisionCue, in: cleaned))
        return unreadable <= sourceDivisions.filter { $0.pair == nil && !$0.isExempt }.count + spokenCues - spokenCuesUsed
    }

    private static let spokenDivisionCue = try! NSRegularExpression(
        pattern: #"\b(?:over|divided\s+by|slash|per(?!\s+cent\b))\b"#, options: [.caseInsensitive]
    )

    /// Each word of the source and its unit abbreviations.
    private static func spokenUnitSpellings(in source: String) -> Set<String> {
        var spellings: Set<String> = []
        for word in source.lowercased().split(whereSeparator: { !$0.isLetter }) {
            spellings.insert(String(word))
            spellings.formUnion(unitAbbreviations[String(word)] ?? [])
        }
        return spellings
    }

    private static let superscriptDigits: [Character: Character] = [
        "⁰": "0", "¹": "1", "²": "2", "³": "3", "⁴": "4", "⁵": "5", "⁶": "6", "⁷": "7", "⁸": "8", "⁹": "9",
        "⁻": "-", "⁺": "+",
    ]

    private static let subscriptDigits: [Character: Character] = [
        "₀": "0", "₁": "1", "₂": "2", "₃": "3", "₄": "4", "₅": "5", "₆": "6", "₇": "7", "₈": "8", "₉": "9",
    ]

    /// One operand: a word or number, or a parenthesized group, with any
    /// power written after it, as in "x²", "(4 + 2)^2" or "(4 + 2) ^ 2".
    private struct Atom {
        let range: Range<Int>
        /// "(4+2)^2" for all three spellings of that power.
        let value: String
        /// The bare word without a sentence period, for prose and dates.
        let word: String
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        // "²" is a number to Swift but a power here.
        (character.isLetter || character.isNumber) && superscriptDigits[character] == nil || character == "."
    }

    /// Lowercased, without spaces, and with each run of superscripts as one
    /// power: "x²³" is "x^23", the same as "x^23".
    private static func normalized(_ text: some Collection<Character>) -> String {
        var result = ""
        var inPower = false
        for character in text where !character.isWhitespace {
            if let digit = superscriptDigits[character] {
                if !inPower { result += "^" }
                result.append(digit)
                inPower = true
            } else {
                result.append(character)
                inPower = false
            }
        }
        return result.lowercased()
    }

    /// Groups read as one operand, so "3 / |4|" and "3 / [4 + 2]" are
    /// divisions like "3 / (4 + 2)", while "~/Documents" and "/usr" are not.
    private static let groupClosers: [Character: Character] = ["(": ")", "[": "]", "{": "}", "|": "|"]

    /// A word or group starting at `start`, with its superscripts.
    private static func base(in characters: [Character], at start: Int) -> (end: Int, value: String, word: String)? {
        var end = start
        var value: String
        var word = ""
        if let closer = groupClosers[characters[start]] {
            if closer == characters[start] {
                // "|4|": a bar closes at the next bar.
                guard let close = characters[(start + 1)...].firstIndex(of: closer) else { return nil }
                end = close + 1
            } else {
                var depth = 0
                while end < characters.count {
                    if characters[end] == characters[start] { depth += 1 }
                    if characters[end] == closer { depth -= 1 }
                    end += 1
                    if depth == 0 { break }
                }
                guard depth == 0 else { return nil }
            }
            value = normalized(characters[start..<end])
        } else {
            while end < characters.count, isWordCharacter(characters[end]) { end += 1 }
            // A sentence's final period is punctuation; a leading one is a
            // decimal point: ".5" is 0.5, never 5.
            word = String(String(characters[start..<end]).reversed().drop { $0 == "." }.reversed())
            guard word.contains(where: { $0 != "." }) else { return nil }
            if word.first == ".", word.dropFirst().first?.isNumber == true { word = "0" + word }
            // "y₂" is "y 2" spoken.
            value = operandValue(String(word.map { subscriptDigits[$0] ?? $0 }))
        }
        var power = ""
        while end < characters.count, let digit = superscriptDigits[characters[end]] {
            power.append(digit)
            end += 1
        }
        if !power.isEmpty { value += "^" + power }
        return (end, value, word)
    }

    /// Every operand, including those inside a group, so a sign within
    /// "(3 / 4)" is checked against its own neighbors.
    private static func atoms(in characters: [Character]) -> [Atom] {
        var atoms: [Atom] = []
        var index = 0
        while index < characters.count {
            guard let found = base(in: characters, at: index) else { index += 1; continue }
            func addInner(_ open: Int, _ found: (end: Int, value: String, word: String)) {
                guard let closer = groupClosers[characters[open]] else { return }
                let close = characters[(open + 1)..<found.end].lastIndex(of: closer) ?? found.end
                let inner = Array(characters[(open + 1)..<close])
                atoms += self.atoms(in: inner).map { atom in
                    Atom(range: (atom.range.lowerBound + open + 1)..<(atom.range.upperBound + open + 1),
                         value: atom.value, word: atom.word)
                }
            }
            addInner(index, found)
            var end = found.end
            var value = found.value
            var caret = end
            while caret < characters.count, characters[caret] == " " || characters[caret] == "\t" { caret += 1 }
            if caret < characters.count, characters[caret] == "^" {
                var exponent = caret + 1
                while exponent < characters.count, characters[exponent] == " " || characters[exponent] == "\t" { exponent += 1 }
                var sign = ""
                if exponent < characters.count, "-−+".contains(characters[exponent]) {
                    sign = characters[exponent] == "+" ? "+" : "-"
                    exponent += 1
                }
                if exponent < characters.count, let power = base(in: characters, at: exponent) {
                    addInner(exponent, power)
                    value += "^" + sign + power.value
                    end = power.end
                } else {
                    // A power that cannot be read matches nothing, not even
                    // another unreadable power.
                    value += "^?" + UUID().uuidString
                    end = caret + 1
                }
            }
            atoms.append(Atom(range: index..<end, value: value, word: found.word))
            index = end
        }
        return atoms
    }

    private static func writtenDivisions(in text: String) -> [WrittenDivision] {
        let characters = Array(text)
        let operands = atoms(in: characters)
        let isSpace: (Character) -> Bool = { $0 == " " || $0 == "\t" }
        func next(after end: Int) -> Atom? {
            var index = end
            while index < characters.count, isSpace(characters[index]) { index += 1 }
            return operands.filter { $0.range.lowerBound == index }.max { $0.range.upperBound < $1.range.upperBound }
        }
        func previous(before start: Int) -> Atom? {
            var index = start
            while index > 0, isSpace(characters[index - 1]) { index -= 1 }
            return operands.filter { $0.range.upperBound == index }.min { $0.range.lowerBound < $1.range.lowerBound }
        }
        func tokens(_ atom: Atom) -> [String] {
            // A dotted name, never a decimal: "4.5" stays whole.
            guard !atom.word.isEmpty, atom.value.contains("."), !atom.value.contains("^"), Double(atom.value) == nil
            else { return [atom.value] }
            return atom.value.split(separator: ".", omittingEmptySubsequences: false).enumerated()
                .flatMap { index, piece in (index > 0 ? ["."] : []) + (piece.isEmpty ? [] : [String(piece)]) }
        }
        /// A group's closing sign and the power written after it, "" for none.
        func groupClose(_ atom: Atom) -> (close: Int, power: String)? {
            guard atom.word.isEmpty, groupClosers[characters[atom.range.lowerBound]] != nil,
                  let end = base(in: characters, at: atom.range.lowerBound)?.end,
                  let close = characters[atom.range.lowerBound..<end].lastIndex(where: { groupClosers.values.contains($0) })
            else { return nil }
            return (close, String(atom.value.dropFirst(normalized(characters[atom.range.lowerBound...close]).count)))
        }
        /// The operands inside a group without a power of its own, read from
        /// one edge, and whether they fill it: "x" fills "(x)", while "1"
        /// leaves "x +" of "(x + 1)".
        func inside(_ atom: Atom, forward: Bool) -> (tokens: [String], fills: Bool)? {
            guard let group = groupClose(atom), group.power.isEmpty else { return nil }
            let inner = walk(
                from: forward ? next(after: atom.range.lowerBound + 1) : previous(before: group.close), forward: forward
            )
            guard let last = inner.last else { return ([], false) }
            let fills = forward ? characters[last.range.upperBound..<group.close].allSatisfy(isSpace)
                : characters[(atom.range.lowerBound + 1)..<last.range.lowerBound].allSatisfy(isSpace)
            return (inner.tokens, fills)
        }
        /// Operands separated only by spaces, starting at `start`; a group
        /// its operands fill reads as those operands, so "sin(x)" is "sin x".
        func walk(from start: Atom?, forward: Bool) -> (tokens: [String], last: Atom?) {
            var current = start
            var found: [String] = []
            var last: Atom?
            while let atom = current, found.count < 12 {
                let read = inside(atom, forward: true).flatMap { $0.fills ? $0.tokens : nil } ?? tokens(atom)
                found = forward ? found + read : read + found
                last = atom
                current = forward ? next(after: atom.range.upperBound) : previous(before: atom.range.lowerBound)
            }
            return (found, last)
        }
        /// A group reads on from the operand inside it next to the sign,
        /// through any group there: "1" of "(x + 1)² / 2" and "4ac" of
        /// "(−b ± √(b² − 4ac)) / 2a". Its own power is compared apart.
        func run(from atom: Atom, forward: Bool) -> [String] {
            guard let group = groupClose(atom) else { return walk(from: atom, forward: forward).tokens }
            // A group its operands fill reads on past it: "sin(x) / x".
            if group.power.isEmpty, let inner = inside(atom, forward: forward), inner.fills {
                let outer = walk(
                    from: forward ? next(after: atom.range.upperBound) : previous(before: atom.range.lowerBound), forward: forward
                ).tokens
                return forward ? inner.tokens + outer : outer + inner.tokens
            }
            let edge = forward ? next(after: atom.range.lowerBound + 1) : previous(before: group.close)
            return edge.map { run(from: $0, forward: forward) } ?? []
        }
        var found: [WrittenDivision] = []
        for (index, sign) in characters.enumerated() where sign == "/" || sign == "÷" {
            let left = operands.last { atom in
                atom.range.upperBound <= index
                    && characters[atom.range.upperBound..<index].allSatisfy { $0 == " " || $0 == "\t" }
            }
            let right = operands.first { atom in
                atom.range.lowerBound > index
                    && characters[(index + 1)..<atom.range.lowerBound].allSatisfy { " \t√−-+".contains($0) }
            }
            guard let left, let right else {
                // A path's slash, "/usr", "~/Documents" or "src/", is attached
                // to its path on one side and open on the other; any other
                // slash or "÷" beside an unreadable operand is a division.
                let before = index > 0 ? characters[index - 1] : nil
                let after = index + 1 < characters.count ? characters[index + 1] : nil
                let isOpen: (Character?) -> Bool = { $0 == nil || $0!.isWhitespace }
                let leadsPath = left == nil && (isOpen(before) || before == "~" || before == ".") && !isOpen(after)
                let endsPath = right == nil && (isOpen(after) || ".,;:!?)".contains(after!)) && !isOpen(before)
                found.append(WrittenDivision(
                    pair: nil, edges: nil, leftRun: [], rightRun: [], leftGroupPower: "", rightGroupPower: "", leftParts: [], rightParts: [], groupHasSum: false,
                    leftNeedsGrouping: false,
                    isExempt: sign == "/" && (leadsPath || endsPath)
                ))
                continue
            }
            let plain = !left.value.contains("^") && !right.value.contains("^")
            let isCompact = left.range.upperBound == index && right.range.lowerBound == index + 1
            // Only whole words: "yes/no" is prose, while a single-letter
            // "a/b" could as well be a formula, so it needs the source.
            let isProse = plain && [left.word, right.word].allSatisfy { $0.count >= 2 && $0.allSatisfy(\.isLetter) }
                && CleanupGuard.proseSlashWords.contains("\(left.word.lowercased())/\(right.word.lowercased())")
            let isCompactNumber = plain && isCompact
                && [left.word, right.word].allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isNumber || $0 == "." } }
            func edge(_ atom: Atom, last: Bool) -> (value: String, parts: [Atom]) {
                if !atom.word.isEmpty {
                    let pieces = tokens(atom)
                    return (last ? pieces.last! : pieces.first!, [])
                }
                // A group raised to a power is compared whole.
                guard let close = atom.value.last, groupClosers.values.contains(close) else { return (atom.value, []) }
                let parts = operands.filter {
                    !$0.word.isEmpty && atom.range.contains($0.range.lowerBound) && $0.range.upperBound <= atom.range.upperBound
                }
                guard let end = last ? parts.max(by: { $0.range.upperBound < $1.range.upperBound })
                        : parts.min(by: { $0.range.lowerBound < $1.range.lowerBound }) else { return (atom.value, []) }
                return (end.value, parts.count > 1 ? parts : [])
            }
            let leftEdge = edge(left, last: true)
            let rightEdge = edge(right, last: false)
            let groups = [left, right].filter { $0.word.isEmpty }.map { String(characters[$0.range]) }
            let hasSum: (String) -> Bool = { $0.contains { "+-−/÷".contains($0) } }
            found.append(WrittenDivision(
                pair: Division(left: left.value, right: right.value),
                edges: Division(left: leftEdge.value, right: rightEdge.value),
                leftRun: run(from: left, forward: false),
                rightRun: run(from: right, forward: true),
                leftGroupPower: groupClose(left)?.power ?? "",
                rightGroupPower: groupClose(right)?.power ?? "",
                leftParts: leftEdge.parts.map(\.value),
                rightParts: rightEdge.parts.map(\.value),
                groupHasSum: groups.contains(where: hasSum),
                leftNeedsGrouping: !leftEdge.parts.isEmpty && characters[left.range].contains { character in
                    !(character.isLetter || character.isNumber || character.isWhitespace || ".^·⋅×*()[]{}".contains(character))
                },
                isExempt: sign == "/" && (isProse || isCompactNumber)
            ))
        }
        return found
    }

    /// A word as its value: "four", "4" and "4." are all 4, and "4.5" stays
    /// whole.
    private static func operandValue(_ word: String) -> String {
        if let number = SpokenNumberParser.occurrences(in: word).first,
           word[number.range].count == word.count {
            return number.value
        }
        return word.lowercased()
    }

    /// Abbreviations a spoken rate may also be written with: "meters per
    /// second" grounds "m/s" as well as "meters/second", "meters per second
    /// squared" "m/s²" and "square meters per second" "m²/s". Written
    /// operands are compared lowercased, so "N" is "n".
    private static let unitAbbreviations: [String: [String]] = [
        "meter": ["m"], "meters": ["m"], "metre": ["m"], "metres": ["m"],
        "kilometer": ["km"], "kilometers": ["km"], "centimeter": ["cm"], "centimeters": ["cm"],
        "second": ["s", "sec"], "seconds": ["s", "sec"], "minute": ["min"], "minutes": ["min"],
        "hour": ["h", "hr"], "hours": ["h", "hr"], "mile": ["mi"], "miles": ["mi"],
        "foot": ["ft"], "feet": ["ft"], "gram": ["g"], "grams": ["g"], "kilogram": ["kg"], "kilograms": ["kg"],
        "mole": ["mol"], "moles": ["mol"], "liter": ["l"], "liters": ["l"], "litre": ["l"], "litres": ["l"],
        "milliliter": ["ml"], "milliliters": ["ml"], "milligram": ["mg"], "milligrams": ["mg"],
        "millimeter": ["mm"], "millimeters": ["mm"], "millisecond": ["ms"], "milliseconds": ["ms"],
        "millimole": ["mmol"], "millimoles": ["mmol"],
        "newton": ["n"], "newtons": ["n"], "joule": ["j"], "joules": ["j"], "kilojoule": ["kj"], "kilojoules": ["kj"],
        "watt": ["w"], "watts": ["w"], "kilowatt": ["kw"], "kilowatts": ["kw"], "pascal": ["pa"], "pascals": ["pa"],
        "kilopascal": ["kpa"], "kilopascals": ["kpa"], "volt": ["v"], "volts": ["v"], "amp": ["a"], "amps": ["a"],
        "ampere": ["a"], "amperes": ["a"], "ohm": ["ω"], "ohms": ["ω"], "coulomb": ["c"], "coulombs": ["c"],
        "hertz": ["hz"], "kelvin": ["k"], "calorie": ["cal"], "calories": ["cal"], "kilocalorie": ["kcal"],
        "kilocalories": ["kcal"], "inch": ["in"], "inches": ["in"], "gallon": ["gal"], "gallons": ["gal"],
        "pound": ["lb"], "pounds": ["lb", "lbs"], "ounce": ["oz"], "ounces": ["oz"],
        "celsius": ["c"], "fahrenheit": ["f"], "radian": ["rad"], "radians": ["rad"],
        "day": ["d"], "days": ["d"], "week": ["wk"], "weeks": ["wk"], "year": ["yr"], "years": ["yr"],
    ]
    /// A currency word may be written as its amount: "twenty five dollars per
    /// hour" grounds "$25/hour".
    private static let currencyWords: Set<String> = ["dollar", "dollars", "euro", "euros"]
    /// "[square|cubic] A [squared|cubed] per [square|cubic] B
    /// [squared|cubed]"; "per cent" is a percentage, not a rate.
    private static let spokenRatePattern = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}.])(?:(square|cubic)\s+)?([\p{L}\p{N}.]*[\p{L}\p{N}])(?:\s+(squared|cubed))?\s+per\s+(?!cent\b)(?:(square|cubic)\s+)?(\p{L}+)\b(?:\s+(squared|cubed)\b)?"#,
        options: [.caseInsensitive]
    )
    /// Any other power phrase after a rate, "per second to the power of
    /// two", "to the fourth" or "per second (squared)", is one the table
    /// cannot write; "to the east" is a direction, not a power.
    private static let otherPowerAfter = try! NSRegularExpression(
        pattern: #"^[\s(\[,–—-]*(?:squared|cubed|raised\s+to\b|power\s+of\b|to\s+the\s+(?:(?:power|negative|minus|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|eleventh|twelfth|\p{L}+ieth|nth|n|x)\b|\d))"#,
        options: [.caseInsensitive]
    )

    private struct UnitRate {
        let pairs: [Division]
        let prefixPowers: Int
    }

    private static func unitRates(in text: String) -> [UnitRate] {
        spokenRatePattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let left = Range(match.range(at: 2), in: text), let right = Range(match.range(at: 5), in: text)
            else { return nil }
            let top = text[left].lowercased()
            let bottom = text[right].lowercased()
            var tops = [operandValue(top)] + (unitAbbreviations[top] ?? [])
            let bottoms = [operandValue(bottom)] + (unitAbbreviations[bottom] ?? [])
            if currencyWords.contains(top),
               let amount = SpokenNumberParser.occurrences(in: text).last(where: { number in
                   number.range.upperBound <= left.lowerBound
                       && text[number.range.upperBound..<left.lowerBound].allSatisfy(\.isWhitespace)
               }) {
                tops.append(amount.value)
            }
            let rest = String(text[right.upperBound...])
            if Range(match.range(at: 6), in: text) == nil,
               otherPowerAfter.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)) != nil {
                return nil
            }
            // "square meters" is m² and "per second squared" is s²; a power
            // the speaker said is never dropped.
            func power(_ groups: [Int]) -> String {
                for group in groups {
                    guard let range = Range(match.range(at: group), in: text) else { continue }
                    return ["square", "squared"].contains(text[range].lowercased()) ? "^2" : "^3"
                }
                return ""
            }
            let topPower = power([1, 3])
            let bottomPower = power([4, 6])
            let prefixes = [1, 4].filter { match.range(at: $0).location != NSNotFound }.count
            return UnitRate(
                pairs: tops.flatMap { top in bottoms.map { Division(left: top + topPower, right: $0 + bottomPower) } },
                prefixPowers: prefixes
            )
        }
    }

    /// The "square" and "cubic" powers of the spoken rates the reply newly
    /// writes as units; a rate the source already wrote lends nothing.
    private static func writtenUnitPrefixPowers(_ cleaned: String, source: String) -> Int {
        var written = writtenDivisions(in: cleaned).compactMap(\.pair)
        for pair in writtenDivisions(in: source).compactMap(\.pair) {
            if let index = written.firstIndex(of: pair) { written.remove(at: index) }
        }
        return unitRates(in: source).reduce(0) { total, rate in
            guard let index = written.firstIndex(where: rate.pairs.contains) else { return total }
            written.remove(at: index)
            return total + rate.prefixPowers
        }
    }

    /// Spoken divisions, each side as it would be written: "twenty five over
    /// four point five" is 25 and 4.5, "one over x squared" 1 and x^2, and
    /// "delta x over two pi" δx and 2π. Each spoken number is read whole from
    /// the full text first, so "one over twenty-five" is 1 and 25, never 20.
    private static func spokenDivisions(in source: String) -> [SpokenDivision] {
        var text = source
        for number in SpokenNumberParser.occurrences(in: source).reversed() {
            text.replaceSubrange(number.range, with: " " + number.value + " ")
        }
        func written(_ range: Range<String.Index>) -> String {
            text[range].lowercased().split(whereSeparator: \.isWhitespace)
                .map { writtenNames[String($0)] ?? String($0) }
                .joined()
                .trimmingCharacters(in: CharacterSet(charactersIn: ".()√"))
        }
        func spellings(_ range: Range<String.Index>, _ power: String) -> [String] {
            ([written(range)] + (unitAbbreviations[text[range].lowercased()] ?? [])).map { $0 + power }
        }
        func power(_ match: NSTextCheckingResult, _ named: Int, _ other: Int) -> String {
            if let range = Range(match.range(at: named), in: text) {
                return text[range].lowercased() == "squared" ? "^2" : "^3"
            }
            return match.range(at: other).location == NSNotFound ? "" : "^*"
        }
        var found: [SpokenDivision] = []
        var start = 0
        let length = (text as NSString).length
        while start < length,
              let match = spokenDivisionPattern.firstMatch(in: text, range: NSRange(location: start, length: length - start)),
              let left = Range(match.range(at: 1), in: text),
              let right = Range(match.range(at: 9), in: text) {
            // "the quantity x plus one over two" groups the left side when
            // said earlier in the same clause.
            let before = NSRange(location: 0, length: match.range(at: 1).location)
            let clause = clauseStart.matches(in: text, range: before).last.map { $0.range.upperBound } ?? 0
            let saysQuantity = theQuantity.firstMatch(
                in: text, range: NSRange(location: clause, length: match.range(at: 1).location - clause)
            ) != nil
            var rightGroupPower = ""
            if let opened = Range(match.range(at: 8), in: text), text[opened].lowercased().hasPrefix("open") {
                let after = match.range.upperBound
                if let close = closingGroupPower.firstMatch(in: text, range: NSRange(location: after, length: length - after)) {
                    rightGroupPower = power(close, 1, 2)
                }
            }
            found.append(SpokenDivision(
                left: spellings(left, power(match, 2, 3)),
                right: spellings(right, power(match, 10, 11)),
                leftGroupPower: power(match, 5, 6),
                rightGroupPower: rightGroupPower,
                groupsLeft: [4, 7].contains { match.range(at: $0).location != NSNotFound } || saysQuantity,
                groupsRight: match.range(at: 8).location != NSNotFound
            ))
            start = match.range(at: 9).location
        }
        return found
    }

    /// Spoken multiplications whose both neighbours are numbers or
    /// single-letter variables. "Three times a day" is not arithmetic.
    private static func operations(_ pattern: NSRegularExpression, in source: String) -> Int {
        let range = NSRange(source.startIndex..., in: source)
        var total = 0
        var searchStart = range.location
        while searchStart < range.upperBound,
              let match = pattern.firstMatch(
                  in: source,
                  range: NSRange(location: searchStart, length: range.upperBound - searchStart)
              ),
              let left = Range(match.range(at: 1), in: source),
              let right = Range(match.range(at: 2), in: source) {
            if isOperand(String(source[left])) && isOperand(String(source[right])) {
                total += 1
            }
            // Re-scan from the right operand so "two times three times four" counts twice.
            searchStart = match.range(at: 2).location
        }
        return total
    }

    private static func isOperand(_ raw: String) -> Bool {
        let word = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".()√⁰¹²³⁴⁵⁶⁷⁸⁹"))
        guard !word.isEmpty else { return false }
        if word.allSatisfy({ $0.isNumber || $0 == "." }) { return true }
        if word.count == 1, let letter = word.first, letter.isLetter {
            // Articles and the pronoun are prose, not variables.
            return !["a", "i"].contains(word.lowercased())
        }
        return SpokenNumberParser.isCardinalWord(word)
    }
}
