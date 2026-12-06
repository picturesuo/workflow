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

        let addedDivisions = max(
            0, operations(writtenDivisionPattern, in: cleaned) - operations(writtenDivisionPattern, in: source)
        )
        guard addedDivisions <= operations(spokenDivisionPattern, in: source) else { return false }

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

    /// "÷", or a slash with spaces on both sides; an unspaced "3/4" or
    /// "and/or" is a date, path or prose and keeps the exact token checks.
    private static let writtenDivisionPattern = try! NSRegularExpression(
        pattern: #"([\p{L}\p{N}.)⁰¹²³⁴⁵⁶⁷⁸⁹]+)(?:[ \t]*÷[ \t]*|[ \t]+/[ \t]+)([\p{L}\p{N}(√]+)"#
    )

    /// Operations, spoken or written, whose both neighbours are numbers or
    /// single-letter variables. "Three times a day", "the lamp is over the
    /// desk" and "yes / no" are not arithmetic.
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
