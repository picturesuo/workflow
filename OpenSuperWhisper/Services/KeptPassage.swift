import Foundation
import NaturalLanguage

/// Where a pasted dictation sits in its box, followed from one reading to the
/// next. Each reading differs from the one before by one changed span, so the
/// passage's two ends move with the edits around them, and text typed inside
/// it belongs to it. Offsets and lengths are in UTF-16 units, as
/// Accessibility gives them.
struct PastedPlace: Equatable, Sendable {
    /// The box as last read.
    private(set) var box: String
    /// The passage in `box`, with the space WorkFlow pasted after it, so
    /// deleting that space to retype the end is an edit of the passage.
    private(set) var range: NSRange
    /// Where the last edit of the passage left the text, so typing on from
    /// there at either end joins the passage instead of starting new text.
    private var editPoint: Int?
    /// Where typing on from the passage's end began, while it goes on, so
    /// only the first sentence or line typed from there joins the passage.
    private var typedFrom: Int?

    /// The passage as the person left it, without surrounding spaces.
    var passage: String {
        (box as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Finds the pasted text in the box just after the paste. The caret
    /// ends a paste, so the copy ending nearest it is the one pasted; with no
    /// caret only a copy found once counts. Nil when it is not there, as when
    /// the app changed the text while inserting it.
    static func locate(_ pasted: String, in box: String, caret: Int?) -> PastedPlace? {
        let trimmed = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let text = box as NSString
        // Some boxes drop the trailing space a paste ends with.
        for words in pasted == trimmed ? [pasted] : [pasted, trimmed] {
            let found = occurrences(of: words, in: text)
            let chosen = if let caret {
                found.min { abs(NSMaxRange($0) - caret) < abs(NSMaxRange($1) - caret) }
            } else {
                found.count == 1 ? found[0] : nil
            }
            if let chosen { return PastedPlace(box: box, range: chosen) }
        }
        return nil
    }

    /// One change between two readings of a box: `removed` UTF-16 units at
    /// `prefix` in the old text became `inserted` units in the new.
    struct Change: Equatable, Sendable {
        let prefix: Int
        let removed: Int
        let inserted: Int

        /// Nil when the two readings are the same.
        init?(from old: NSString, to new: NSString) {
            let (oldLength, newLength) = (old.length, new.length)
            var prefix = 0
            while prefix < min(oldLength, newLength), old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
            guard prefix < max(oldLength, newLength) else { return nil }
            var suffix = 0
            while suffix < min(oldLength, newLength) - prefix,
                  old.character(at: oldLength - 1 - suffix) == new.character(at: newLength - 1 - suffix) { suffix += 1 }
            (self.prefix, removed, inserted) = (prefix, oldLength - suffix - prefix, newLength - suffix - prefix)
        }
    }

    /// Moves the passage to a new reading of the box, whose caret is where
    /// the person's edit ended. False when one change both crossed an end of
    /// the passage and added text, so the person's version can no longer be
    /// told apart from what was around it.
    mutating func update(to newBox: String, caret: Int? = nil) -> Bool {
        update(to: newBox, change: Change(from: box as NSString, to: newBox as NSString), caret: caret)
    }

    /// As `update(to:caret:)`, with the change from the last reading already
    /// worked out.
    mutating func update(to newBox: String, change: Change?, caret: Int?) -> Bool {
        guard let change else { return true }
        let old = box as NSString, new = newBox as NSString
        var prefix = change.prefix
        let (removed, inserted) = (change.removed, change.inserted)
        // Typing or deleting a letter beside the same letter could have
        // happened at either; the caret says which, so the change is moved
        // back to end there.
        if let caret, removed == 0 || inserted == 0 {
            let (text, length) = removed == 0 ? (new, inserted) : (old, removed)
            while prefix > caret - inserted, prefix > 0,
                  text.character(at: prefix - 1) == text.character(at: prefix - 1 + length) { prefix -= 1 }
        }
        // The change replaced old[prefix..<oldEnd] with new[prefix..<newEnd].
        let (oldEnd, newEnd) = (prefix + removed, prefix + inserted)
        let (start, end) = (range.location, NSMaxRange(range))
        let continues = oldEnd == prefix && prefix == editPoint
        let typingOn = typedFrom
        typedFrom = nil
        box = newBox
        if oldEnd < start || (oldEnd == start && !continues) {
            range.location += newEnd - oldEnd
            editPoint = nil
        } else if prefix > end || (prefix == end && !continues) {
            editPoint = nil
        } else if prefix >= start, oldEnd <= end {
            range.length += newEnd - oldEnd
            editPoint = newEnd
            // Text typed where only spaces follow in the passage is typing on
            // from its end. The first sentence or line from there joins the
            // passage; a second is new text, and the passage stops before it.
            let rest = old.substring(with: NSRange(location: oldEnd, length: end - oldEnd))
            if newEnd > prefix, rest.allSatisfy(\.isWhitespace) {
                let from = removed == 0 && continues ? typingOn ?? prefix : prefix
                if let stop = Self.nextSentenceOrLine(in: new, after: from, before: newEnd, passageStart: start) {
                    range.length = stop - start
                    editPoint = nil
                } else {
                    typedFrom = from
                }
            }
        } else if newEnd == prefix {
            // A deletion across an end keeps what is left of the passage.
            let keptStart = min(start, prefix)
            let keptEnd = end > oldEnd ? end - (oldEnd - prefix) : prefix
            range = NSRange(location: keptStart, length: keptEnd - keptStart)
            editPoint = prefix
        } else {
            return false
        }
        return true
    }

    /// Where the first sentence or line starting after `from` and before
    /// `end` begins. NLTokenizer splits sentences; NSString's own splitting
    /// cuts after abbreviations such as "Dr." and "Mr.".
    private static func nextSentenceOrLine(in text: NSString, after from: Int, before end: Int, passageStart: Int) -> Int? {
        let typed = NSRange(location: from, length: end - from)
        let line = text.rangeOfCharacter(from: .newlines, options: [], range: typed).location
        var stop = line == NSNotFound ? nil : line
        let string = text.substring(with: NSRange(location: passageStart, length: end - passageStart))
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = string
        tokenizer.enumerateTokens(in: string.startIndex..<string.endIndex) { sentence, _ in
            let location = passageStart + NSRange(sentence, in: string).location
            guard location > from else { return true }
            if string[sentence].first?.isWhitespace == false { stop = min(stop ?? location, location) }
            return false
        }
        return stop
    }

    private static func occurrences(of words: String, in text: NSString) -> [NSRange] {
        var found: [NSRange] = []
        var location = 0
        while location < text.length {
            let range = text.range(of: words, options: .literal, range: NSRange(location: location, length: text.length - location))
            guard range.location != NSNotFound else { break }
            found.append(range)
            location = range.location + 1
        }
        return found
    }
}
