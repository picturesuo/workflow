import Foundation

/// Where a pasted dictation sat in its box, told by the text around it, so a
/// later reading finds the same passage however much of it was retyped.
/// Offsets and lengths are in UTF-16 units, as Accessibility gives them.
struct PastedPlace: Equatable, Sendable {
    /// Characters of context kept on each side. Long enough to be found only
    /// once in a document, short enough that an edit far away leaves it alone.
    static let contextLength = 40

    /// The pasted words as they appear in the box, without surrounding spaces.
    let pasted: String
    /// Up to `contextLength` characters just before the passage.
    let before: String
    /// Up to `contextLength` characters just after the passage.
    let after: String
    /// `before` is everything before the passage, from the box's start.
    let beforeIsBoxStart: Bool
    /// `after` is everything after the passage, to the box's end.
    let afterIsBoxEnd: Bool
    /// Where the passage started when it was pasted.
    let offset: Int

    /// Finds the pasted text in the box just after the paste. The caret
    /// ends a paste, so the copy ending nearest it is the one pasted; with no
    /// caret only a copy found once counts. Nil when it is not there, as when
    /// the app changed the text while inserting it.
    static func locate(_ pasted: String, in box: String, caret: Int?) -> PastedPlace? {
        let words = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return nil }
        let text = box as NSString
        var found: [NSRange] = []
        var searchFrom = 0
        while searchFrom < text.length {
            let range = text.range(of: words, options: .literal, range: NSRange(location: searchFrom, length: text.length - searchFrom))
            guard range.location != NSNotFound else { break }
            found.append(range)
            searchFrom = range.location + 1
        }
        let chosen: NSRange?
        if let caret {
            chosen = found.min { abs(NSMaxRange($0) - caret) < abs(NSMaxRange($1) - caret) }
        } else {
            chosen = found.count == 1 ? found[0] : nil
        }
        guard let range = chosen else { return nil }
        let beforeStart = max(0, range.location - contextLength)
        let afterEnd = min(text.length, NSMaxRange(range) + contextLength)
        return PastedPlace(
            pasted: words,
            before: text.substring(with: NSRange(location: beforeStart, length: range.location - beforeStart)),
            after: text.substring(with: NSRange(location: NSMaxRange(range), length: afterEnd - NSMaxRange(range))),
            beforeIsBoxStart: beforeStart == 0,
            afterIsBoxEnd: afterEnd == text.length,
            offset: range.location
        )
    }

    /// What a later reading of the box shows in the passage's place.
    enum Reading: Equatable {
        /// The passage as the person left it, without surrounding spaces.
        case kept(String)
        /// The context is there, with nothing between it.
        case emptied
        /// The text around the passage changed, so its place is unknown.
        case lost
    }

    /// The text between the passage's two sides of context, trimmed to the
    /// sentences that came from the dictation. Never returns text that was
    /// outside the passage when it was pasted.
    func reading(of box: String) -> Reading {
        let text = box as NSString
        let start: Int
        if beforeIsBoxStart {
            guard box.hasPrefix(before) else { return .lost }
            start = (before as NSString).length
        } else {
            // Several copies: the one ending nearest where the passage began.
            guard let range = occurrences(of: before, in: text, from: 0)
                .min(by: { abs(NSMaxRange($0) - offset) < abs(NSMaxRange($1) - offset) }) else { return .lost }
            start = NSMaxRange(range)
        }
        let end: Int
        if afterIsBoxEnd {
            guard box.hasSuffix(after) else { return .lost }
            end = text.length - (after as NSString).length
        } else {
            guard let range = occurrences(of: after, in: text, from: start).first else { return .lost }
            end = range.location
        }
        guard start <= end else { return .lost }
        let between = text.substring(with: NSRange(location: start, length: end - start))
        let passage = Self.fromDictation(between, pasted: pasted)
        return passage.isEmpty ? .emptied : .kept(passage)
    }

    private func occurrences(of context: String, in text: NSString, from start: Int) -> [NSRange] {
        var found: [NSRange] = []
        var location = start
        while location <= text.length {
            let range = text.range(of: context, options: .literal, range: NSRange(location: location, length: text.length - location))
            guard range.location != NSNotFound else { break }
            found.append(range)
            location = range.location + 1
        }
        return found
    }

    /// Words too common to tie a sentence to the dictation.
    private static let commonWords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "but", "by", "for", "from", "i", "if", "in", "is", "it",
        "me", "my", "of", "on", "or", "so", "that", "the", "this", "to", "we", "with", "you", "your"
    ]

    /// Drops sentences or lines at either end of `text` that share no word
    /// with the pasted text, such as a reply typed after it. When none
    /// shares a word, as in a short message said again in other words,
    /// all of it is the person's version.
    static func fromDictation(_ text: String, pasted: String) -> String {
        let pieces = sentences(text)
        let words = Set(CorrectionText.words(pasted))
        let telling = words.subtracting(commonWords)
        let ties = telling.isEmpty ? words : telling
        let tied = pieces.indices.filter { !ties.isDisjoint(with: CorrectionText.words(String(text[pieces[$0]]))) }
        let span = if let first = tied.first, let last = tied.last {
            pieces[first].lowerBound..<pieces[last].upperBound
        } else {
            text.startIndex..<text.endIndex
        }
        return String(text[span]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Ranges of sentences and lines, each ending after its . ! ? or line break.
    static func sentences(_ text: String) -> [Range<String.Index>] {
        var pieces: [Range<String.Index>] = []
        var start = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            let ends = character.isNewline
                || (".!?".contains(character) && (next == text.endIndex || text[next].isWhitespace))
            if ends {
                pieces.append(start..<next)
                start = next
            }
            index = next
        }
        if start < text.endIndex { pieces.append(start..<text.endIndex) }
        return pieces
    }
}
