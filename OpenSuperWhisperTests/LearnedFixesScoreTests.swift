import XCTest
@testable import OpenSuperWhisper

/// Intent: "Test on both made-up sets: at least 56% of repeat fixes done on set 2, no
/// rule from its 64 changes of mind, at most 8 dictations worse", and
/// "greetings such as Hi to Dear stay in their filter, and no half phrases".
///
/// Each set is 5 invented people with 24 dictations each, written by a
/// helper that never saw the learning logic. Every difference between pasted
/// and kept text is listed with why: a planted habit or "once", a change of
/// mind. Set 1 was used to tune the prototype, so only set 2's numbers are a
/// fair test; set 1 must still learn nothing from a change of mind.
///
/// Each person's dictations are replayed in order through the real learner:
/// the rules learned so far are applied to the next pasted text, as WorkFlow
/// applies them before pasting, and then that dictation is learned from.
@MainActor
final class LearnedFixesScoreTests: XCTestCase {
    private struct SetFile: Decodable { let people: [Person] }
    private struct Person: Decodable { let role: String; let habits: [Habit]; let dictations: [Dictation] }
    private struct Habit: Decodable { let id: String; let kind: String }
    private struct Dictation: Decodable { let id: String; let `where`: String; let pasted: String; let kept: String; let edits: [Edit] }
    private struct Edit: Decodable { let from: String; let to: String; let why: String }

    struct Score {
        /// A fix the person had already made at least once before.
        var repeatFixes = 0
        /// Of those, fixes the learned rules made before the paste.
        var done = 0
        var worse = 0
        var better = 0
        var wordsBefore = 0
        var wordsAfter = 0
        /// Every rule learned, as "role: rule", with "OFF" when switched off.
        var rules: [String] = []
        /// Rules learned from a dictation with no planted habit behind them.
        var fromChangesOfMind: [String] = []
        var learned: [(role: String, rule: PlainFixRule)] = []
    }

    private func load(_ name: String) throws -> SetFile {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/LearnedFixes/\(name).json")
        return try JSONDecoder().decode(SetFile.self, from: Data(contentsOf: url))
    }

    private func score(_ name: String) throws -> Score {
        let set = try load(name)
        let known = LearnedFixes.knownWords(in: set.people.flatMap { $0.dictations.flatMap { [$0.pasted, $0.kept] } })
        var score = Score()
        for person in set.people {
            let learner = PlainFixLearner(known: { known.contains($0) })
            var met: [String: Int] = [:]
            for d in person.dictations {
                let pasted = learner.clean(d.pasted, filter: d.where, with: learner.rules.map(\.rule), inPaste: true)
                let before = PlainFixText.distance(d.pasted, d.kept), after = PlainFixText.distance(pasted, d.kept)
                score.wordsBefore += before
                score.wordsAfter += after
                if after < before { score.better += 1 }
                if after > before { score.worse += 1 }
                let was = learner.fixKeys(pasted: d.pasted, kept: d.kept, filter: d.where)
                let still = learner.fixKeys(pasted: pasted, kept: d.kept, filter: d.where)
                for key in was {
                    if met[key, default: 0] > 0 {
                        score.repeatFixes += 1
                        if !still.contains(key) { score.done += 1 }
                    }
                    met[key, default: 0] += 1
                }
                learner.observe(PlainFixDictation(id: d.id, filter: d.where, pasted: d.pasted, kept: d.kept, made: pasted == d.pasted ? nil : pasted))
            }
            let habits = Dictionary(uniqueKeysWithValues: person.habits.map { ($0.id, $0.kind) })
            for learned in learner.rules + learner.off {
                let rule = learned.rule
                let label = "\(person.role): \(rule.kind.rawValue) \(rule.from ?? "") > \(rule.to ?? "") \(rule.filter ?? "")"
                    + (learned.offAt == nil ? "" : " OFF")
                score.rules.append(label)
                score.learned.append((person.role, rule))
                let sources = learner.dictations(with: rule).filter { $0 <= learned.learnedAt }.map { person.dictations[$0] }
                if sources.contains(where: { !hasHabit(behind: rule, in: $0, habits: habits) }) {
                    score.fromChangesOfMind.append(label)
                }
            }
        }
        print("\(name): repeat fixes \(score.repeatFixes), done \(score.done); better \(score.better), worse \(score.worse); "
              + "words to change \(score.wordsBefore) -> \(score.wordsAfter)\n  " + score.rules.joined(separator: "\n  "))
        return score
    }

    /// Whether a planted habit, not a change of mind, made the fix in this
    /// dictation: an edit for a habit whose changed words are the rule's
    /// changed words, or for a rule about style, a habit of that kind.
    private func hasHabit(behind rule: PlainFixRule, in d: Dictation, habits: [String: String]) -> Bool {
        let planted = d.edits.filter { $0.why != "once" }
        func words(_ s: String) -> Set<String> {
            Set(PlainFixText.tokens(PlainFixText.norm(s)).filter(\.w).map { PlainFixText.stem($0.t.lowercased()) })
        }
        switch rule.kind {
        case .swap, .drop:
            // A neighbour-word rule carries one unchanged word on each side.
            let (from, to) = (words(rule.from ?? ""), words(rule.to ?? ""))
            let changed = from.symmetricDifference(to).isEmpty ? from : from.symmetricDifference(to)
            return planted.contains { edit in
                let edited = words(edit.from).symmetricDifference(words(edit.to))
                return !edited.isEmpty && !changed.isDisjoint(with: edited)
                    || (!words(edit.from).isEmpty && words(edit.from) == from && words(edit.to) == to)
            }
        case .shape, .digits:
            return planted.contains { ["number", "numbers"].contains(habits[$0.why]) }
        case .end, .listcomma, .symbol:
            return planted.contains { habits[$0.why] == "punctuation" }
        case .long, .short:
            return planted.contains { habits[$0.why] == "contraction" }
        }
    }

    func testSetTwoDoesMostRepeatFixesAndLearnsNoChangeOfMind() throws {
        let score = try score("made-up-set-2")
        XCTAssertGreaterThanOrEqual(Double(score.done) / Double(score.repeatFixes), 0.56, "At least 56% of repeat fixes done")
        XCTAssertLessThanOrEqual(score.worse, 8, "At most 8 dictations made worse")
        XCTAssertEqual(score.fromChangesOfMind, [], "No rule from a change of mind")
    }

    func testSetTwoKeepsGreetingsInTheirFilterAndLearnsNoHalfPhrase() throws {
        let score = try score("made-up-set-2")
        // The landlord opens emails with "Dear" and keeps "Hi" in messages.
        let greetings = score.learned.filter { $0.rule.from?.lowercased().hasPrefix("hi") == true && $0.rule.to?.lowercased().hasPrefix("dear") == true }
        XCTAssertFalse(greetings.isEmpty, "Hi to Dear is learned")
        XCTAssertTrue(greetings.allSatisfy { $0.rule.filter == "email" }, "only for email: \(greetings.map(\.rule))")
        // The physiotherapist softens "you need to" to "try to": "you need"
        // to "try" alone would turn "if you need to call" into "if try to call".
        XCTAssertFalse(score.learned.contains { $0.rule.from?.lowercased().contains("you need") == true }, "No half phrase")
    }

    /// Set 3 was written after the learner was finished and scored once
    /// blind: 37 of 79 repeat fixes done, 3 dictations worse, and two rules
    /// too broad (contractions learned for every filter where the person
    /// changes them in one). It stays as a check that no change of mind is
    /// learned.
    func testSetThreeLearnsNoChangeOfMind() throws {
        let score = try score("made-up-set-3")
        XCTAssertEqual(score.fromChangesOfMind, [], "No rule from a change of mind")
        XCTAssertGreaterThan(score.done, 0)
    }

    func testSetOneLearnsNoChangeOfMind() throws {
        let score = try score("made-up-set-1")
        XCTAssertEqual(score.fromChangesOfMind, [], "No rule from a change of mind")
        XCTAssertGreaterThan(score.done, 0)
    }
}
