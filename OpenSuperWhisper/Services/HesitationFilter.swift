import Foundation
import NaturalLanguage

/// Deletes standalone hesitation sounds ("um", "uh", "er", "hmm") from the
/// text a dictation ends with, because models often leave them in. No other
/// word changes; only the punctuation, space and capital around the sound do.
enum HesitationFilter {
    /// Sounds in a row, with the punctuation and spaces that belong to them.
    /// Acronyms (ER, UH), joined forms ("uh-huh", "um.txt") and the spaced
    /// "uh huh", "uh oh" and "mm hmm" are words.
    private static let sounds: NSRegularExpression = {
        let sound = #"(?:[Uu]+m+|[Uu]+h+m?(?![ \t]+(?:[Hh]uh|[Oo]h)\b)|[Ee]r+m+|[Ee]r|(?<!\b[Mm]{2,4}[ \t]{1,2})[Hh]+m+)(?!['’\-/@.]?[\p{L}\p{N}_])"#
        let gap = #"[ \t]*[,.!?…]*[ \t]*"#
        return try! NSRegularExpression(
            pattern: #"(?<![\p{L}\p{N}_]['’\-/@]?)(?<![\p{L}\p{N}_/\\@])"# + sound + "(?:" + gap + sound + ")*" + gap
        )
    }()

    /// A plain word, and the capitalized word after it if there is one.
    private static let plainWord = try! NSRegularExpression(
        pattern: #"\G(\p{L}\p{Ll}*)(?:['’]\p{Ll}+)?(?=[,.!?;:…"”)]*(?:\s|$))(?:[ \t]+(\p{Lu}\p{L}+))?"#
    )

    /// Capitalized by the recognizer after a pause, and never a name.
    private static let sentenceOpeners: Set<String> = [
        "a", "also", "an", "and", "are", "as", "at", "basically", "because", "but", "by", "can", "do", "for", "from",
        "he", "her", "his", "how", "if", "in", "is", "it", "just", "let", "like", "maybe", "my", "no", "not", "now",
        "of", "oh", "okay", "on", "or", "our", "she", "so", "some", "that", "the", "their", "then", "there", "these",
        "they", "this", "those", "to", "try", "was", "we", "well", "what", "when", "where", "which", "who", "why",
        "with", "yeah", "yes", "you", "your",
    ]

    /// "um" and "er" are ordinary words in German, Portuguese and others.
    static func applies(toLanguage language: String, text: String) -> Bool {
        language == "en" || (language == "auto" && NLLanguageRecognizer.dominantLanguage(for: text) == .english)
    }

    /// - Parameter spoken: What the recognizer heard. When it holds no
    ///   hesitation sound, one in `text` is something else and stays.
    static func apply(_ text: String, spoken: String) -> String {
        guard sounds.firstMatch(in: spoken, range: NSRange(spoken.startIndex..., in: spoken)) != nil else { return text }
        let saysMicrometers = spoken.range(of: #"\bmicro(?:n|met)"#, options: [.regularExpression, .caseInsensitive]) != nil
        var result = ""
        var cursor = text.startIndex
        for match in sounds.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text), !isQuoted(range, in: text),
                  !(saysMicrometers && isUnit(range, in: text)) else { continue }
            result += text[cursor..<range.lowerBound]
            cursor = range.upperBound

            let hadSpace = result.last == " " || result.last == "\t"
            while result.last == " " || result.last == "\t" { result.removeLast() }

            // "trying to clear um. Then we" keeps the sentence end.
            let marks = text[range].replacingOccurrences(of: "...", with: "").last { ".!?".contains($0) }
            if let marks, needsSentenceEnd(result) {
                if result.last == "," { result.removeLast() }
                result.append(marks)
            }
            // "life - um - then" keeps one dash.
            if let last = result.last, "-–—".contains(last), cursor < text.endIndex, "-–—".contains(text[cursor]) {
                cursor = text[text.index(after: cursor)...].firstIndex { $0 != " " } ?? text.endIndex
            }
            let next = cursor < text.endIndex ? text[cursor] : "\n"
            let nextJoins = !next.isNewline && !",.!?;:)".contains(next)
            if !nextJoins, result.last == "," { result.removeLast() }
            let before = result
            if hadSpace, nextJoins, let last = result.last, !last.isNewline { result.append(" ") }

            if nextJoins, let letter = recased(next, at: cursor, in: text, after: before) {
                result += letter
                cursor = text.index(after: cursor)
            }
        }
        return result + text[cursor...]
    }

    /// A sound in quotes of its own is being talked about: say "um" less.
    private static func isQuoted(_ range: Range<String.Index>, in text: String) -> Bool {
        range.lowerBound > text.startIndex && range.upperBound < text.endIndex
            && "\"“‘'`".contains(text[text.index(before: range.lowerBound)])
            && "\"”’'`".contains(text[range.upperBound])
    }

    /// "5 um", written for five micrometers. "5, um" is the sound.
    private static func isUnit(_ range: Range<String.Index>, in text: String) -> Bool {
        text[range].hasPrefix("um") && text[..<range.lowerBound].last { $0 != " " }?.isNumber == true
    }

    private static func needsSentenceEnd(_ before: String) -> Bool {
        if before.last == "," { return true }
        guard let last = before.last(where: { !closers.contains($0) }) else { return false }
        return last.isLetter || last.isNumber || "%‰°′″+".contains(last)
    }

    private static let closers = ")]\"”’'"

    private static func startsSentence(_ before: String) -> Bool {
        guard let last = before.last(where: { !" \t\"“‘-•*".contains($0) }) else { return true }
        return last.isNewline || (".!?".contains(last) && !before.hasSuffix(".."))
    }

    /// The next word's first letter when its case must change, or nil.
    /// "iPhone", "The Hobbit", a variable x and an answer A keep theirs, and
    /// so does a word after a quote, which may or may not start a sentence.
    private static func recased(
        _ letter: Character, at index: String.Index, in text: String, after before: String
    ) -> String? {
        guard let match = plainWord.firstMatch(in: text, range: NSRange(index..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let word = text[range].lowercased()
        let trimmed = before.trimmingCharacters(in: .whitespaces)
        if startsSentence(before) {
            let quoteEnded = trimmed.last.map { closers.contains($0) } == true
                && trimmed.last { !closers.contains($0) }.map { ".!?".contains($0) } == true
            guard letter.isLowercase, !quoteEnded, word.count > 1 || word == "a" || word == "i" else { return nil }
            return letter.uppercased()
        }
        guard letter.isUppercase, match.range(at: 2).length == 0, sentenceOpeners.contains(word),
              trimmed.last.map({ (closers + "“‘").contains($0) }) != true,
              word != "a" || isArticle(before: text[range.upperBound...]) else { return nil }
        return letter.lowercased()
    }

    /// "A friend", unlike the answer in "A or B", "A is right" and "A."
    private static func isArticle(before rest: Substring) -> Bool {
        let next = rest.drop { $0 == " " }.prefix { $0.isLetter }
        return rest.first == " " && next.first?.isLowercase == true && !sentenceOpeners.contains(String(next))
    }
}
