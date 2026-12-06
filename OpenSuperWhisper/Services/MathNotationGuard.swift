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
    }

    private static func pattern(_ value: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: value, options: [.caseInsensitive])
    }

    /// Each symbol may be added at most as many times as the source says it.
    private static let spokenSymbols = [
        SpokenSymbol(written: pattern(#"[%％]"#), spoken: pattern(#"\bper\s?cent\b"#)),
        SpokenSymbol(written: pattern(#"\+"#), spoken: pattern(#"\bplus\b"#)),
        SpokenSymbol(written: pattern(#"="#), spoken: pattern(#"\bequals?\b|\bequal\s+to\b"#)),
        // A minus sign: "−", "-4" with no word before it, or " - " between
        // operands on one line; a "- " list marker is not one.
        SpokenSymbol(
            written: pattern(#"−|(?<![\p{L}\p{N}\-])-(?=\d)|(?<=[\p{N})]|\b[a-z])[ \t]+-[ \t]+(?=[\p{N}(√]|[a-z]\b)"#),
            spoken: pattern(#"\bminus\b|\bnegative\b|\bdash\b"#)
        ),
        SpokenSymbol(
            written: pattern(#"[\^⁰¹²³⁴⁵⁶⁷⁸⁹]+"#),
            spoken: pattern(#"\bsquared\b|\bcubed\b|\b(?:square|cubic)\s+(?!roots?\b)(?=\p{L})|\bto\s+the\s+(?:\w+\s+)?power\b|\bpower\s+of\b|\bexponent\b"#)
        )
    ]

    static func isGrounded(_ cleaned: String, source: String) -> Bool {
        for symbol in spokenSymbols {
            let added = max(0, matches(symbol.written, in: cleaned) - matches(symbol.written, in: source))
            guard added <= matches(symbol.spoken, in: source) else { return false }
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

    private static let spokenDivisionPattern = try! NSRegularExpression(
        pattern: #"([\p{L}\p{N}.)]+)[\s,]+(?:over|divided\s+by|slash)\s+(?:(?:negative|minus)\s+)?([\p{L}\p{N}(][\p{L}\p{N}.]*)"#,
        options: [.caseInsensitive]
    )

    private struct Division: Hashable {
        let left: String
        let right: String
    }

    /// A written "/" or "÷" with the operands on either side of it.
    private struct WrittenDivision {
        let pair: Division
        /// Checked elsewhere or not arithmetic: a compact "3/5" written in
        /// digits keeps the exact date and fraction token checks, and a
        /// common prose slash such as "yes / no" or "and/or" is punctuation.
        let isExempt: Bool
    }

    /// Every division the reply writes must be one the speaker said or wrote
    /// with the same two operands: "three over four" grounds "3 / 4", never
    /// "6 / 7", "x/y" or a sign whose operands cannot be read. A sign before
    /// an operand, as in "3 / −4", belongs to the minus check, not the pair.
    private static func divisionsAreSpoken(_ cleaned: String, source: String) -> Bool {
        var allowed = spokenDivisions(in: source) + spokenUnitRates(in: source)
            + writtenDivisions(in: source).map(\.pair)
        for division in writtenDivisions(in: cleaned) where !division.isExempt {
            guard let index = allowed.firstIndex(of: division.pair) else { return false }
            allowed.remove(at: index)
        }
        return true
    }

    private static let superscripts = CharacterSet(charactersIn: "⁰¹²³⁴⁵⁶⁷⁸⁹")

    private static func isOperandCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "."
            || character.unicodeScalars.allSatisfy { superscripts.contains($0) }
    }

    private static func writtenDivisions(in text: String) -> [WrittenDivision] {
        let characters = Array(text)
        var found: [WrittenDivision] = []
        for (index, sign) in characters.enumerated() where sign == "/" || sign == "÷" {
            var lower = index
            while lower > 0, characters[lower - 1] == " " || characters[lower - 1] == "\t" { lower -= 1 }
            var upper = index + 1
            while upper < characters.count, " \t√−-+".contains(characters[upper]) { upper += 1 }
            let rawLeft = operand(in: characters, endingAt: lower)
            let rawRight = operand(in: characters, startingAt: upper)
            let left = operandValue(rawLeft)
            let right = operandValue(rawRight)
            if left.isEmpty || right.isEmpty {
                // A leading "/usr" or a trailing slash is no division; a bare
                // "÷" still is, and can match nothing the speaker said.
                if sign == "÷" { found.append(WrittenDivision(pair: Division(left: "", right: "÷"), isExempt: false)) }
                continue
            }
            let isCompact = lower == index && upper == index + 1
            // "Choose yes/no." ends the sentence; the period is not the operand.
            let wordLeft = rawLeft.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let wordRight = rawRight.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            // Only whole words: "yes/no" is prose, while a single-letter
            // "a/b" could as well be a formula, so it needs the source.
            let isProse = [wordLeft, wordRight].allSatisfy { $0.count >= 2 && $0.allSatisfy(\.isLetter) }
                && CleanupGuard.proseSlashWords.contains("\(left)/\(right)")
            let isCompactNumber = isCompact && [wordLeft, wordRight].allSatisfy { $0.allSatisfy { $0.isNumber || $0 == "." } }
            found.append(WrittenDivision(
                pair: Division(left: left, right: right),
                isExempt: sign == "/" && (isProse || isCompactNumber)
            ))
        }
        return found
    }

    /// The operand before `end`: a word, or a whole parenthesized group, so
    /// "12 / (4 + 2)" divides by "(4+2)", never by 4.
    private static func operand(in characters: [Character], endingAt end: Int) -> String {
        if end > 0, characters[end - 1] == ")" {
            var depth = 0
            var start = end - 1
            while start >= 0 {
                if characters[start] == ")" { depth += 1 }
                if characters[start] == "(" { depth -= 1; if depth == 0 { return String(characters[start..<end]) } }
                start -= 1
            }
            return ""
        }
        var start = end
        while start > 0, isOperandCharacter(characters[start - 1]) { start -= 1 }
        return String(characters[start..<end])
    }

    /// The operand from `start`, with any power on a group: "(4 + 2)²" and
    /// "(4 + 2)^2" are not "(4 + 2)".
    private static func operand(in characters: [Character], startingAt start: Int) -> String {
        if start < characters.count, characters[start] == "(" {
            var depth = 0
            for close in start..<characters.count {
                if characters[close] == "(" { depth += 1 }
                if characters[close] == ")" { depth -= 1 }
                guard depth == 0 else { continue }
                var end = close + 1
                while end < characters.count, characters[end] == "^" || isOperandCharacter(characters[end]) && characters[end] != "." {
                    end += 1
                }
                return String(characters[start..<end])
            }
            return ""
        }
        var end = start
        while end < characters.count, isOperandCharacter(characters[end]) { end += 1 }
        return String(characters[start..<end])
    }

    /// An operand as its value: "four", "4" and "4." are all 4, "4.5" stays
    /// whole, a power stays on its base, and a group keeps its contents
    /// without spaces.
    private static func operandValue(_ raw: String) -> String {
        if raw.hasPrefix("(") { return raw.filter { !$0.isWhitespace }.lowercased() }
        let token = raw.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if let number = SpokenNumberParser.occurrences(in: token).first,
           token[number.range].count == token.count {
            return number.value
        }
        return token.lowercased()
    }

    /// Unit abbreviations a rate the speaker said may be written with:
    /// "meters per second" grounds "m/s", "meters per second squared" "m/s²"
    /// and "square meters per second" "m²/s", never "x/y".
    private static let unitAbbreviations: [String: [String]] = [
        "meter": ["m"], "meters": ["m"], "metre": ["m"], "metres": ["m"],
        "kilometer": ["km"], "kilometers": ["km"], "centimeter": ["cm"], "centimeters": ["cm"],
        "second": ["s", "sec"], "seconds": ["s", "sec"], "minute": ["min"], "minutes": ["min"],
        "hour": ["h", "hr"], "hours": ["h", "hr"], "mile": ["mi"], "miles": ["mi"],
        "foot": ["ft"], "feet": ["ft"], "gram": ["g"], "grams": ["g"], "kilogram": ["kg"], "kilograms": ["kg"],
        "mole": ["mol"], "moles": ["mol"], "liter": ["l"], "liters": ["l"], "litre": ["l"], "litres": ["l"],
        "milliliter": ["ml"], "milliliters": ["ml"],
    ]
    private static let spokenRatePattern = try! NSRegularExpression(
        pattern: #"\b(?:(square|cubic)\s+)?(\p{L}+)(?:\s+(squared|cubed))?\s+per\s+(\p{L}+)\b(?:\s+(squared|cubed)\b)?"#,
        options: [.caseInsensitive]
    )

    private static func spokenUnitRates(in text: String) -> [Division] {
        spokenRatePattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).flatMap { match -> [Division] in
            guard let left = Range(match.range(at: 2), in: text), let right = Range(match.range(at: 4), in: text),
                  let tops = unitAbbreviations[text[left].lowercased()],
                  let bottoms = unitAbbreviations[text[right].lowercased()] else { return [] }
            // "square meters" is m² and "per second squared" is s²; a power
            // the speaker said is never dropped.
            func power(_ groups: [Int]) -> String {
                for group in groups {
                    guard let range = Range(match.range(at: group), in: text) else { continue }
                    return ["square", "squared"].contains(text[range].lowercased()) ? "²" : "³"
                }
                return ""
            }
            let topPower = power([1, 3])
            let bottomPower = power([5])
            return tops.flatMap { top in bottoms.map { Division(left: top + topPower, right: $0 + bottomPower) } }
        }
    }

    /// Spoken divisions, each side written as its value: "twenty five over
    /// four point five" is 25 and 4.5. Their operands need no other test,
    /// since a written division must match one pair exactly.
    private static func spokenDivisions(in text: String) -> [Division] {
        let numbers = SpokenNumberParser.occurrences(in: text)
        func value(_ range: Range<String.Index>) -> String {
            if let number = numbers.first(where: { $0.range.overlaps(range) }) { return number.value }
            return text[range].trimmingCharacters(in: CharacterSet(charactersIn: ".()√")).lowercased()
        }
        var found: [Division] = []
        var start = 0
        let length = (text as NSString).length
        while start < length,
              let match = spokenDivisionPattern.firstMatch(in: text, range: NSRange(location: start, length: length - start)),
              let left = Range(match.range(at: 1), in: text),
              let right = Range(match.range(at: 2), in: text) {
            found.append(Division(left: value(left), right: value(right)))
            start = match.range(at: 2).location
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
