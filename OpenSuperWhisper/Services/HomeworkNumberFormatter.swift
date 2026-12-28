import Foundation

/// Homework writes spoken quantities as digits: "fifteen percent" → "15%",
/// "twenty twenty six" → "2026", and "one hundred five" → "105". Cleanup
/// models do not reliably follow that rule, so a successful Homework cleanup,
/// or one by a saved filter that writes quantities as digits, is finished on
/// this Mac, as is a short dictation that skipped cleanup, and the cleanup
/// guard checks the result against the original transcript.
///
/// Only plain quantities change: any spoken number with "percent", a spoken
/// year (two two-digit groups, 1900-2099), multi-word numbers and decimals,
/// single numbers of 10 or more, and digits followed by the word "percent".
/// These stay as the model wrote them: zero to nine on their own, ordinals,
/// digit runs such as codes and phone numbers, clock times, back-to-back
/// numbers other than a year, numbers in quotes, capitalized names and
/// titles, hyphenated compounds, decades ("nineteen nineties"), "hundred" or
/// "thousand" without "a" or a number before it ("a few hundred"), two numbers
/// that share one ("ten to twenty thousand"), a number after "between" that
/// may be two ("between one hundred and fifty thousand"), and a million or more.
///
/// With `everyQuantity`, used when Auto heard math, a single spoken zero to
/// nine becomes a digit too, since "three x minus two" is a formula, not
/// prose. Runs of single digits stay words, as codes do; "oh" stays a word,
/// since it is far more often "Oh," than zero; and "one" becomes 1 only as a
/// quantity: beside an operator or a variable, before a unit or noun ("one
/// mole"), or as a point's coordinate ("(two, one, three)"), never as a
/// pronoun ("the one with the larger slope", "One, however, got it").
enum HomeworkNumberFormatter {
    private typealias Edit = (range: Range<String.Index>, replacement: String)

    static func format(_ text: String, everyQuantity: Bool = false) -> String {
        var edits: [Edit] = []
        let occurrences = SpokenNumberParser.occurrences(in: text)
        var groups: [[SpokenNumberOccurrence]] = []
        for occurrence in occurrences {
            if let last = groups.last?.last, isBackToBack(last, occurrence, in: text) {
                groups[groups.count - 1].append(occurrence)
            } else {
                groups.append([occurrence])
            }
        }
        let shared = sharingScale(groups, in: text)
        for (offset, group) in groups.enumerated() where !shared.contains(offset) {
            if group.count == 1 {
                if let edit = edit(for: group[0], in: text, everyQuantity: everyQuantity) { edits.append(edit) }
                continue
            }
            // Back-to-back numbers are a year ("twenty twenty six") or stay
            // as words ("five thirty"), so no two digit groups end up joined.
            var index = 0
            while index + 1 < group.count {
                if let year = spokenYear(group[index], group[index + 1], in: text) {
                    let range = group[index].range.lowerBound..<group[index + 1].range.upperBound
                    if isProse(range, in: text) { edits.append(withPercent(range, year, in: text)) }
                    index += 2
                } else {
                    index += 1
                }
            }
        }
        for match in digitsBeforePercent.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text), let digits = Range(match.range(at: 1), in: text),
                  isProse(digits, in: text) else { continue }
            edits.append((range, String(text[digits]) + "%"))
        }

        var result = ""
        var cursor = text.startIndex
        for edit in edits.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) where edit.range.lowerBound >= cursor {
            result += text[cursor..<edit.range.lowerBound] + edit.replacement
            cursor = edit.range.upperBound
        }
        return result + text[cursor...]
    }

    private static let percentAfter = try! NSRegularExpression(pattern: #"^\s*per\s?cent\b"#, options: [.caseInsensitive])
    private static let digitsBeforePercent = try! NSRegularExpression(
        pattern: #"(?<![\w.,])(\d+(?:\.\d+)?)\s*per\s?cent\b"#,
        options: [.caseInsensitive]
    )

    private static func edit(for occurrence: SpokenNumberOccurrence, in text: String, everyQuantity: Bool) -> Edit? {
        let words = occurrence.words
        let singleDigits = words.allSatisfy({ SpokenNumberParser.digit(forWord: $0) != nil })
        guard occurrence.ends.isEmpty,
              !words.contains(where: SpokenNumberParser.isOrdinalWord),
              !singleDigits || hasPercent(after: occurrence.range, in: text)
                || (everyQuantity && isSpokenQuantity(words, occurrence.range, in: text)),
              !occurrence.values.contains(where: { $0.contains(":") }),
              let digits = digits(for: occurrence.value) else { return nil }
        var range = occurrence.range
        // "a hundred and five" → "105", not "a 105".
        if words.first == "hundred" || words.first == "thousand" {
            guard let article = text[..<range.lowerBound].range(of: #"\b[aA]\s+$"#, options: .regularExpression)
            else { return nil }
            range = article.lowerBound..<range.upperBound
        }
        guard isProse(range, in: text) else { return nil }
        return withPercent(range, digits, in: text)
    }

    /// "twenty twenty six" or "nineteen eighty four": two two-digit groups
    /// that the parser also reads as one year. Before something counted they
    /// are an estimate: "twenty thirty people", "in twenty thirty minutes".
    private static func spokenYear(
        _ first: SpokenNumberOccurrence, _ second: SpokenNumberOccurrence, in text: String
    ) -> String? {
        guard let high = Int(first.value), let low = Int(second.value),
              (10...99).contains(high), (10...99).contains(low) else { return nil }
        let year = String(format: "%d%02d", high, low)
        guard (1900...2099).contains(high * 100 + low),
              first.values.contains(year), second.values.contains(year),
              !second.words.contains(where: SpokenNumberParser.isOrdinalWord),
              !hasPercent(after: second.range, in: text),
              !countedWords.contains(neighbors(of: second.range, in: text).next) else { return nil }
        return year
    }

    private static let countedWords: Set<String> = [
        "people", "persons", "men", "women", "kids", "children", "students", "guys", "friends", "users", "customers",
        "seconds", "minutes", "hours", "days", "weeks", "months", "years", "times", "more",
        "dollars", "bucks", "cents", "euros", "pounds", "grams", "kilograms", "kilos", "ounces", "tons", "liters", "gallons",
        "inches", "feet", "yards", "miles", "millimeters", "centimeters", "meters", "kilometers", "degrees",
        "pages", "words", "lines", "questions", "problems", "points", "items", "things", "pieces", "copies", "steps",
        // Singular before a noun: "a twenty thirty minute drive".
        "minute", "hour", "day", "week", "month", "year", "dollar", "cent", "euro", "pound", "gram", "kilogram", "ounce",
        "ton", "liter", "gallon", "inch", "foot", "yard", "mile", "meter", "kilometer", "degree",
        "page", "word", "line", "question", "point", "item", "piece", "step", "person", "student",
    ]

    private static let sharedScaleGap = try! NSRegularExpression(
        pattern: #"^[\s,-]*(?:(?:up )?(?:and|or|to)\b)?\s*(?:(?:a|about|around|maybe)\b)?\s*$"#,
        options: [.caseInsensitive]
    )

    /// Groups whose first number may borrow the "hundred", "thousand" or
    /// "million" said once after the second: "ten to twenty thousand" is
    /// usually 10,000 to 20,000, so "10 to 20,000" would be a wrong number.
    /// It can borrow only when above zero and smaller than the count before
    /// that word. A second end also stays words beside a first that may be two
    /// numbers, so one range is not half words and half digits.
    private static func sharingScale(_ groups: [[SpokenNumberOccurrence]], in text: String) -> Set<Int> {
        let scales = [("billion", 1e9), ("million", 1e6), ("thousand", 1e3), ("hundred", 1e2)]
        var shared: Set<Int> = []
        var limit: Double?
        for index in groups.indices.reversed() {
            defer {
                // A number that borrows passes the limit on: "ten, twenty or thirty thousand".
                if !shared.contains(index) {
                    limit = groups[index].count == 1 ? count(groups[index][0]) : nil
                }
            }
            guard index + 1 < groups.count, groups[index].count == 1 else { continue }
            let first = groups[index][0]
            let gap = String(text[first.range.upperBound..<groups[index + 1][0].range.lowerBound])
            guard sharedScaleGap.firstMatch(in: gap, range: NSRange(gap.startIndex..., in: gap)) != nil,
                  !first.words.contains(where: SpokenNumberParser.isOrdinalWord) else { continue }
            if !first.ends.isEmpty {
                shared.insert(index + 1)
            } else if let limit, let value = Double(first.value), value > 0, value < limit {
                shared.formUnion([index, index + 1])
            }
        }
        func count(_ number: SpokenNumberOccurrence) -> Double? {
            guard let scale = scales.first(where: { number.words.contains($0.0) }), let value = Double(number.value)
            else { return nil }
            return (value / scale.1).rounded(.down)
        }
        return shared
    }

    /// Plain digits up to 9999 and grouped thousands up to a million.
    private static func digits(for value: String) -> String? {
        if value.contains(".") { return value }
        guard let number = Int(value), number < 1_000_000 else { return nil }
        guard number >= 10_000 else { return value }
        return "\(number / 1_000)," + String(format: "%03d", number % 1_000)
    }

    /// Words and symbols that make a lone "one" part of a formula.
    private static let operatorWords: Set<String> = [
        "plus", "minus", "times", "over", "equals", "equal", "divided", "multiplied", "squared", "cubed", "comma",
        "x", "y", "z", "n", "t",
    ]
    /// One spoken digit word that stands for an amount.
    private static func isSpokenQuantity(_ words: [String], _ range: Range<String.Index>, in text: String) -> Bool {
        guard words.count == 1 else { return false }
        switch listContext(of: range, in: text) {
        case .coordinates: return true
        case .code: return false
        case .none: break
        }
        switch words[0].lowercased() {
        case "oh": return false
        case "one":
            guard !pronounLeaders.contains(neighbors(of: range, in: text).previous) else { return false }
            return isBesideOperator(range, in: text) || isCounting(range, in: text)
        default: return true
        }
    }

    /// The letter words just before and after a number, past spaces and,
    /// when `skippingCommas`, commas.
    private static func neighbors(
        of range: Range<String.Index>, in text: String, skippingCommas: Bool = false
    ) -> (previous: String, next: String) {
        let skipped: (Character) -> Bool = { $0.isWhitespace || (skippingCommas && $0 == ",") }
        let before = text[..<range.lowerBound].reversed().drop(while: skipped)
        let after = text[range.upperBound...].drop(while: skipped)
        return (String(before.prefix(while: \.isLetter).reversed()).lowercased(), String(after.prefix(while: \.isLetter)).lowercased())
    }

    private enum ListContext { case coordinates, code, none }

    /// Words that make what follows them a code, even inside parentheses.
    private static let codeWords: Set<String> = [
        "code", "pin", "passcode", "password", "number", "extension", "id", "zip", "combination",
    ]

    /// Words that name one point, as in "point number two"; "graph number"
    /// names a graph.
    private static let pointWords: Set<String> = ["point", "points", "vertex", "vertices"]
    /// Words that make a parenthesized list a point's coordinates.
    private static let coordinateWords: Set<String> = [
        "point", "points", "coordinate", "coordinates", "vertex", "vertices", "plot", "graph", "vector", "pair",
    ]

    /// "four, seven, two, one": a digit read out beside another digit word,
    /// even across a comma, is part of a code, not a quantity. A
    /// parenthesized list is a point's coordinates, "plot (two, one, three)",
    /// only when the nearest label in its own clause names a point: "the
    /// access code you should enter is (four, seven, two, one)" stays words.
    private static func listContext(of range: Range<String.Index>, in text: String) -> ListContext {
        let (previous, next) = neighbors(of: range, in: text, skippingCommas: true)
        guard SpokenNumberParser.digit(forWord: previous) != nil || SpokenNumberParser.digit(forWord: next) != nil
        else { return .none }
        let before = text[..<range.lowerBound]
        guard before.filter({ $0 == "(" }).count > before.filter({ $0 == ")" }).count,
              let open = before.lastIndex(of: "(") else { return .code }
        let clauseStart = text[..<open].lastIndex(where: { ".!?;".contains($0) }).map(text.index(after:)) ?? text.startIndex
        // The label nearest the list names it: "point number two at (…)" is a
        // point, "the access code you should enter is (…)" a code.
        let clause = text[clauseStart..<open].split { !$0.isLetter }.map { $0.lowercased() }
        guard let label = clause.lastIndex(where: { codeWords.contains($0) || coordinateWords.contains($0) })
        else { return .code }
        if coordinateWords.contains(clause[label]) { return .coordinates }
        // "point number two at (…)" locates a numbered point; "the point
        // number is (…)" gives an identifier.
        let numbersAPoint = clause[label] == "number" && label > 0 && pointWords.contains(clause[label - 1])
            && label + 1 < clause.count && SpokenNumberParser.isCardinalWord(clause[label + 1])
        return numbersAPoint ? .coordinates : .code
    }

    /// Words before "one" that make it a pronoun: "the one", "each one".
    private static let pronounLeaders: Set<String> = [
        "the", "this", "that", "which", "each", "any", "every", "no", "another", "some", "only", "last", "next", "other", "a",
    ]
    /// Words after "one" that are not what it counts: "one of", "one is".
    private static let notCounted: Set<String> = [
        "of", "with", "that", "who", "which", "is", "was", "are", "has", "had", "can", "will", "would", "should", "more",
        "another", "at", "by", "in", "on", "and", "or", "but", "for", "from", "as", "than", "the", "a", "an", "i", "it",
        "you", "we", "they", "he", "she", "way", "thing",
    ]

    /// "one mole", "one meter": a lone "one" counting the word after it.
    private static func isCounting(_ range: Range<String.Index>, in text: String) -> Bool {
        let next = neighbors(of: range, in: text).next
        return !next.isEmpty && !notCounted.contains(next)
    }

    /// Only before the number: "x is one" is a value, "one is enough" is not.
    /// A comma is not among the symbols, so "One, however, got it" stays a
    /// pronoun.
    private static let leadingWords: Set<String> = ["is", "and", "negative", "than", "to"]
    private static let operatorSymbols: Set<Character> = ["+", "−", "-", "=", "×", "÷", "/", "^", "(", ")", "<", ">"]

    private static func isBesideOperator(_ range: Range<String.Index>, in text: String) -> Bool {
        let before = text[..<range.lowerBound].reversed().drop(while: \.isWhitespace)
        let after = text[range.upperBound...].drop(while: \.isWhitespace)
        if let symbol = before.first, operatorSymbols.contains(symbol) { return true }
        if let symbol = after.first, operatorSymbols.contains(symbol) { return true }
        let previous = String(before.prefix(while: \.isLetter).reversed()).lowercased()
        let next = String(after.prefix(while: \.isLetter)).lowercased()
        return operatorWords.contains(previous) || leadingWords.contains(previous) || operatorWords.contains(next)
    }

    private static func hasPercent(after range: Range<String.Index>, in text: String) -> Bool {
        let after = String(text[range.upperBound...].prefix(12))
        return percentAfter.firstMatch(in: after, range: NSRange(after.startIndex..., in: after)) != nil
    }

    /// "fifteen percent" → "15%"; any other number → its digits.
    private static func withPercent(_ range: Range<String.Index>, _ digits: String, in text: String) -> Edit {
        let after = String(text[range.upperBound...].prefix(12))
        guard let match = percentAfter.firstMatch(in: after, range: NSRange(after.startIndex..., in: after)),
              let matched = Range(match.range, in: after) else { return (range, digits) }
        let end = text.index(range.upperBound, offsetBy: after.distance(from: after.startIndex, to: matched.upperBound))
        return (range.lowerBound..<end, digits + "%")
    }

    private static func isBackToBack(_ first: SpokenNumberOccurrence, _ second: SpokenNumberOccurrence, in text: String) -> Bool {
        text[first.range.upperBound..<second.range.lowerBound].allSatisfy { $0.isWhitespace || $0 == "-" }
    }

    /// Ordinary lowercase wording, outside quotes, names, titles, and
    /// hyphenated compounds; only a sentence's first word may be capitalized.
    private static func isProse(_ range: Range<String.Index>, in text: String) -> Bool {
        let before = text[..<range.lowerBound]
        guard before.filter({ $0 == "\"" }).count.isMultiple(of: 2),
              before.filter({ $0 == "“" }).count <= before.filter({ $0 == "”" }).count else { return false }

        let after = text[range.upperBound...]
        if before.last == "-", before.dropLast().last?.isLetter == true { return false }
        if after.first == "-", after.dropFirst().first?.isLetter == true { return false }
        // "Ten Commandments": a capitalized word right after names something.
        if after.drop(while: \.isWhitespace).first?.isUppercase == true { return false }

        let sentenceStart = before.last(where: { !$0.isWhitespace }).map { ".!?…:;\n".contains($0) } ?? true
        for (index, word) in text[range].split(whereSeparator: { !$0.isLetter }).enumerated() where word != word.lowercased() {
            let capitalizedOnly = word.dropFirst() == word.dropFirst().lowercased()
            guard index == 0, sentenceStart, capitalizedOnly else { return false }
        }
        return true
    }
}
