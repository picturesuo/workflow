import XCTest
@testable import OpenSuperWhisper

/// Earlier versions kept a filter's rules in three places: typed on its
/// page, kept from finished files, and learned from matched edits. The first
/// launch of this version copies them into the filter's one list, once.
final class FilterRulesCopyTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private let lab = CustomCleanupFilter(name: "Lab report", baseMode: .homework, instructions: "Past tense.")

    override func setUpWithError() throws {
        suiteName = testSuiteName("FilterRulesCopyTests")
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: As earlier versions stored them

    private func learned(_ kind: String, _ words: String = "", isEnabled: Bool, for target: LearningTarget) -> String {
        let filter = target.filterID.map { #","filterID":"\#($0.uuidString)""# } ?? ""
        return """
        {"id":"\(UUID().uuidString)","mode":"\(target.mode.rawValue)","kind":"\(kind)","isEnabled":\(isEnabled),"origin":"final_edit",\
        "evidence":["a"],"fromLegacyOnly":false,"learnedAt":0,"updatedAt":0\(words)\(filter)}
        """
    }

    private func file(_ rule: String, _ status: String, for target: LearningTarget) -> String {
        #"{"targetKey":"\#(target.storageKey)","name":"Week 1.docx","rules":[{"id":"\#(UUID().uuidString)","text":"\#(rule)","status":"\#(status)"}]}"#
    }

    private func store(typed: [String: [String]] = [:], files: [String] = [], learned: [String] = [], isLearningOn: Bool = true) throws {
        defaults.removePersistentDomain(forName: suiteName)
        CustomCleanupFilterStore.save([lab], to: defaults)
        if !typed.isEmpty { defaults.set(try JSONEncoder().encode(typed), forKey: "filterTypedRulesData") }
        if !files.isEmpty { defaults.set(Data("[\(files.joined(separator: ","))]".utf8), forKey: "filterTrainingFilesData") }
        if !learned.isEmpty { defaults.set(Data("[\(learned.joined(separator: ","))]".utf8), forKey: "learnedPreferencesData") }
        if !isLearningOn { defaults.set(false, forKey: "correctionLearningEnabled") }
    }

    private func list(_ target: LearningTarget) -> [String] { FilterRules.rules(for: target, in: defaults) }
    private func waiting(_ target: LearningTarget) -> [String] { FilterRules.suggestions(for: target, in: defaults) }

    /// Every readable saved rule ends in its own filter's list when it was in
    /// use, or waits for Keep or Skip when it was not, and a second launch
    /// changes nothing: every mix of the three stores, learning on or off,
    /// for a built-in and a saved filter.
    func testEveryMixOfOldRulesIsCopiedOnceWithoutLoss() throws {
        let typedRule = "Never use em dashes", fileRule = "Put the date first."
        let contractions = "Use contractions such as “don't” and “it's”."
        let spelling = "Write “lunch” as “launch”."
        let targets = [LearningTarget.mode(.everyday), .filter(lab)]
        var cases = 0
        for target in targets {
            let other = targets.first { $0 != target }!
            let typed: [[String]] = [[], [typedRule], [typedRule, fileRule]]
            let files: [(text: String, status: String)?] = [nil, (fileRule, "approved"), (fileRule, "proposed"), (typedRule.uppercased(), "approved")]
            let learnt: [(kind: String, words: String, isEnabled: Bool, text: String, applies: Bool)?] = [
                nil, ("contractions", "", true, contractions, true), ("contractions", "", false, contractions, false),
                // A word change, which was listed but never applied.
                ("spelling", #","from":"lunch","to":"launch""#, true, spelling, false),
            ]
            for typedRules in typed {
                for file in files {
                    for preference in learnt {
                        for isLearningOn in [true, false] {
                            let label = "\(target.displayName): \(typedRules), \(String(describing: file)), \(String(describing: preference?.text)), \(isLearningOn)"
                            try store(
                                typed: typedRules.isEmpty ? [:] : [target.storageKey: typedRules],
                                files: file.map { [self.file($0.text, $0.status, for: target)] } ?? [],
                                learned: preference.map { [self.learned($0.kind, $0.words, isEnabled: $0.isEnabled, for: target)] } ?? [],
                                isLearningOn: isLearningOn
                            )
                            FilterRules.adoptOlderRules(in: defaults)

                            func lower(_ rules: [String]) -> Set<String> { Set(rules.map { $0.lowercased() }) }
                            var used = typedRules, unused: [String] = []
                            if let file { if isLearningOn, file.status == "approved" { used.append(file.text) } else { unused.append(file.text) } }
                            if let preference {
                                if isLearningOn, preference.applies { used.append(preference.text) } else { unused.append(preference.text) }
                            }
                            let own = target == .filter(lab) ? [lab.instructions] : []
                            XCTAssertEqual(lower(list(target)), lower(own + used), label)
                            XCTAssertEqual(list(target).count, lower(own + used).count, "\(label): no rule twice")
                            XCTAssertEqual(lower(waiting(target)), lower(unused).subtracting(lower(used)), label)
                            XCTAssertEqual(list(other), other == .filter(lab) ? [lab.instructions] : [], "\(label): only its own filter")
                            XCTAssertEqual(waiting(other), [], label)

                            // A rule deleted after the copy stays deleted.
                            if let last = list(target).last, list(target).count > own.count {
                                let left = list(target).dropLast()
                                try FilterRules.save(left.joined(separator: "\n"), for: target, in: defaults)
                                let suggested = waiting(target)
                                FilterRules.adoptOlderRules(in: defaults)
                                XCTAssertEqual(list(target), Array(left), "\(label): \(last) came back")
                                XCTAssertEqual(waiting(target), suggested, label)
                            }
                            cases += 1
                            guard testRun?.failureCount == 0 else { return }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(cases, 192, "Every mix ran")
    }

    /// The most the three stores could hold fits a list; what a fuller list
    /// has no room for waits instead of going.
    func testARuleThatDoesNotFitWaits() throws {
        let long = (1...60).map { "Rule \($0): " + String(repeating: "x", count: 180) }
        try store(typed: [LearningTarget.mode(.everyday).storageKey: Array(long.prefix(20)), LearningTarget.filter(lab).storageKey: Array(long.prefix(20))],
                  files: long.dropFirst(20).flatMap { [file($0, "approved", for: .mode(.everyday)), file($0, "approved", for: .filter(lab))] })
        FilterRules.adoptOlderRules(in: defaults)
        for target in [LearningTarget.mode(.everyday), .filter(lab)] {
            XCTAssertLessThanOrEqual(list(target).joined(separator: "\n").count, FilterRules.maximumLength)
            XCTAssertEqual(Set(list(target) + waiting(target)).subtracting([lab.instructions]), Set(long), target.displayName)
            XCTAssertFalse(waiting(target).isEmpty)
        }
    }

    /// Numbers written as digits on this Mac came from a learned preference.
    func testALearnedDigitsPreferenceKeepsWorking() throws {
        try store(learned: [learned("digits", isEnabled: true, for: .mode(.everyday)), learned("digits", isEnabled: true, for: .filter(lab))])
        FilterRules.adoptOlderRules(in: defaults)
        XCTAssertEqual(list(.mode(.everyday)), [FilterRules.digitsRule])
        XCTAssertEqual(CustomCleanupFilterStore.load(from: defaults).first?.writesDigits, true)
    }

    /// A saved preference kept its file names and history rows from some
    /// version on; older ones, and both, still read for History.
    func testPreferencesFromEveryVersionDecode() throws {
        let older = learned("semicolon_join", isEnabled: true, for: .mode(.everyday))
        let newer = learned("semicolon_join", #","sourceFileNames":["Essay.pages"],"sourceRecordingIDs":["\#(lab.id.uuidString)"]"#, isEnabled: true, for: .filter(lab))
        let decoded = try JSONDecoder().decode([LearnedPreference].self, from: Data("[\(older),\(newer)]".utf8))
        XCTAssertEqual(decoded.map(\.sourceFileNames), [[], ["Essay.pages"]])
        XCTAssertEqual(decoded.map(\.target), [.mode(.everyday), .filter(lab)])
        XCTAssertEqual(decoded.map(\.sourceRecordingIDs), [[], [lab.id]])
    }
}
