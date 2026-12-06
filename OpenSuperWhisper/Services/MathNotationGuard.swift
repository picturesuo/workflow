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
            spoken: pattern(#"\bsquared\b|\bcubed\b|\bto\s+the\s+(?:\w+\s+)?power\b|\bpower\s+of\b|\bexponent\b"#)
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
        pattern: #"([\p{L}\p{N}.)]+)[\s,]+(?:over|divided\s+by)\s+([\p{L}\p{N}(]+)"#,
        options: [.caseInsensitive]
    )

    /// "÷", or a slash with spaces on both sides, with its two operands; an
    /// unspaced "3/4" or "and/or" is a date, path or prose and keeps the
    /// exact token checks.
    private static let writtenDivisionPattern = try! NSRegularExpression(
        pattern: #"([\p{L}\p{N}.)⁰¹²³⁴⁵⁶⁷⁸⁹]+)(?:[ \t]*÷[ \t]*|[ \t]+/[ \t]+)\(?[ \t]*([\p{L}\p{N}√]+)"#
    )
    /// The right word sits in a lookahead so "a / b / c" finds both slashes.
    private static let spacedSlashPattern = try! NSRegularExpression(pattern: #"(\S+)[ \t]+/[ \t]+(?=(\S+))"#)

    private struct Division: Hashable {
        let left: String
        let right: String
    }

    /// Every division sign the reply adds must write a division the speaker
    /// said with the same two operands: "three over four" grounds "3 / 4",
    /// never "6 / 7" or a sign whose operands cannot be read.
    private static func divisionsAreSpoken(_ cleaned: String, source: String) -> Bool {
        let added = divisionSigns(in: cleaned) - divisionSigns(in: source)
        guard added > 0 else { return true }
        var spoken = divisions(spokenDivisionPattern, in: source)
        for division in divisions(writtenDivisionPattern, in: source) {
            if let index = spoken.firstIndex(of: division) { spoken.remove(at: index) }
        }
        var grounded = 0
        for division in divisions(writtenDivisionPattern, in: cleaned) {
            guard let index = spoken.firstIndex(of: division) else { continue }
            spoken.remove(at: index)
            grounded += 1
        }
        return added <= grounded
    }

    /// "÷" and spaced slashes, except a slash between two ordinary words
    /// such as "yes / no".
    private static func divisionSigns(in text: String) -> Int {
        let range = NSRange(text.startIndex..., in: text)
        let prose = spacedSlashPattern.matches(in: text, range: range).filter { match in
            [1, 2].allSatisfy { group in
                guard let token = Range(match.range(at: group), in: text) else { return false }
                let word = text[token].filter(\.isLetter)
                return word.count >= 2 && word.count == text[token].count - text[token].filter(\.isPunctuation).count
                    && !SpokenNumberParser.isCardinalWord(String(word))
            }
        }.count
        return count("÷", in: text) + spacedSlashPattern.numberOfMatches(in: text, range: range) - prose
    }

    /// Divisions whose both sides are operands, each written as its value:
    /// "twenty five over four" and "25 / 4" are both 25 and 4.
    private static func divisions(_ pattern: NSRegularExpression, in text: String) -> [Division] {
        let numbers = SpokenNumberParser.occurrences(in: text)
        func value(_ range: Range<String.Index>) -> String {
            if let number = numbers.first(where: { $0.range.overlaps(range) }) { return number.value }
            return text[range].trimmingCharacters(in: CharacterSet(charactersIn: ".()√")).lowercased()
        }
        var found: [Division] = []
        var start = 0
        let length = (text as NSString).length
        while start < length,
              let match = pattern.firstMatch(in: text, range: NSRange(location: start, length: length - start)),
              let left = Range(match.range(at: 1), in: text),
              let right = Range(match.range(at: 2), in: text) {
            if isOperand(String(text[left])) && isOperand(String(text[right])) {
                found.append(Division(left: value(left), right: value(right)))
            }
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
