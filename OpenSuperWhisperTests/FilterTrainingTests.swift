import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

// Teaching a filter from finished work: after the person's yes, each
// document's first 20,000 characters go in parts to the provider that yes
// named. The rules it suggests wait for Keep or Skip, only a kept one
// reaches cleanup, and the document itself is never kept.

private enum Work {
    static let labID = UUID()
    static let lab = CustomCleanupFilter(
        id: labID, name: "Lab report", baseMode: .writing,
        instructions: "Write in the past tense, like a lab notebook."
    )

    /// A finished lab write-up of about 9,000 characters, one trial per paragraph.
    static let trials: String = {
        var paragraphs: [String] = []
        var trial = 1
        while paragraphs.joined(separator: "\n\n").count < 9_000 {
            paragraphs.append(
                "Trial \(trial): the burette started at \(trial).00 mL and ended at \(trial + 12).40 mL, so the flask took 12.40 mL of base. "
                    + "The solution turned pale pink after \(20 + trial) seconds and stayed pink while we swirled it."
            )
            trial += 1
        }
        return paragraphs.joined(separator: "\n\n")
    }()
}

/// Stands in for the provider: each request gets the next scripted list of rules.
private final class TrainingChat: CleanupChatCompleting {
    let providerID: CleanupProviderID
    /// The rules each request is answered with, in order; later ones get none.
    var ruleReplies: [[String]]
    /// Runs as each request arrives, before it is answered.
    var onRequest: (() -> Void)?
    private(set) var requests: [ProviderChatRequest] = []

    init(providerID: CleanupProviderID = .ollama, ruleReplies: [[String]] = []) {
        self.providerID = providerID
        self.ruleReplies = ruleReplies
    }

    var sent: String { requests.flatMap(\.messages).map(\.content).joined(separator: "\n") }

    func complete(_ request: ProviderChatRequest) async throws -> CleanupProviderResult {
        requests.append(request)
        onRequest?()
        let rules = requests.count <= ruleReplies.count ? ruleReplies[requests.count - 1] : []
        let text = String(decoding: try JSONSerialization.data(withJSONObject: ["rules": rules]), as: UTF8.self)
        return CleanupProviderResult(text: text, inputTokens: 40, outputTokens: 20, modelID: "scripted")
    }
}

/// Records the system prompt a real cleanup request carries.
private final class PromptCapture: TranscriptCleanupProviding {
    let providerID: CleanupProviderID = .ollama
    private(set) var prompts: [String] = []

    func clean(transcript: String, systemPrompt: String, filter: CleanupFilterSnapshot) async throws -> CleanupProviderResult {
        prompts.append(systemPrompt)
        return CleanupProviderResult(text: transcript, inputTokens: 1, outputTokens: 1, modelID: "scripted")
    }
}

/// The part of the finished work one request carries.
private func sentPart(_ request: ProviderChatRequest) -> String {
    request.messages.map(\.content).joined()
        .components(separatedBy: "style evidence only:\n<<<\n")[1].components(separatedBy: "\n>>>")[0]
}

@MainActor
final class FilterTrainingSessionTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var folder: URL!

    override func setUpWithError() throws {
        suiteName = testSuiteName("FilterTrainingSessionTests")
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        CustomCleanupFilterStore.save([Work.lab], to: defaults)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("FilterTrainingSessionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private let lab = LearningTarget.filter(Work.lab)
    private static let onThisMac = CleanupProviderDestination(providerID: .ollama, model: "llama3.2", isOnThisMac: true)
    private static let openAI = CleanupProviderDestination(providerID: .openAI, model: "gpt-5-mini", isOnThisMac: false)
    private static let anthropic = CleanupProviderDestination(providerID: .anthropic, model: "claude-haiku", isOnThisMac: false)

    private func suggestions(_ target: LearningTarget? = nil) -> [String] { FilterRules.suggestions(for: target ?? lab, in: defaults) }

    // MARK: Reading

    /// Many files at once: each supported kind is read and taught from, an
    /// unsupported one says why without stopping the rest, the same file
    /// again suggests nothing twice, and no file's text is kept.
    func testManyFilesTeachAtOnceAndOnlyWhatTheyTaughtIsKept() async throws {
        let bodies: [(name: String, text: String)] = [
            ("essay.docx", "Word copy: the burette read 12.40 mL at the end point, and the flask turned pale pink."),
            ("results.pdf", "PDF copy: the water bath held 25 degrees for the whole run."),
            ("notes.odt", "OpenDocument copy: we rinsed the pipette twice before measuring the acid."),
            ("summary.rtf", "Rich text copy: the second trial needed 0.8 mL less base than the first."),
            ("log.txt", "Plain text copy: the balance was zeroed before every weighing."),
            ("draft.md", "# Markdown copy\n\nThe indicator was added three drops at a time."),
        ]
        for (name, text) in bodies {
            let url = folder.appendingPathComponent(name)
            switch url.pathExtension {
            case "pdf":
                try writeSyntheticPDF(pages: [[text]], to: url)
            case "docx", "odt", "rtf":
                let type: NSAttributedString.DocumentType = ["docx": .officeOpenXML, "odt": .openDocument, "rtf": .rtf][url.pathExtension]!
                let attributed = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13)])
                try attributed.data(from: NSRange(location: 0, length: attributed.length), documentAttributes: [.documentType: type]).write(to: url)
            default:
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        let unsupported = folder.appendingPathComponent("slides.key")
        try Data("synthetic slides".utf8).write(to: unsupported)
        let rules = [
            "Put a space between a number and its unit.",
            "Write chemical names in lowercase unless they start a sentence.",
            "Spell out degrees instead of using the symbol.",
            "Use a colon after a short label that opens a line.",
            "Keep measurements as digits with their decimal places.",
            "Start each heading with a pound sign, as Markdown does.",
        ]
        let chat = TrainingChat(ruleReplies: rules.map { [$0] } + [[rules[0]]])
        let session = session(chat)
        var urls = bodies.map { folder.appendingPathComponent($0.name) }
        urls.insert(unsupported, at: 3)

        session.teach(lab, from: urls.map(FinishedWork.file))
        try await finish(session)

        XCTAssertEqual(session.notices[lab.storageKey], [DocumentTextExtractor.ExtractionError.unsupported("slides.key").localizedDescription])
        XCTAssertEqual(chat.requests.count, 6, "Each short file goes once; the unsupported one sends nothing")
        for (request, body) in zip(chat.requests, bodies) {
            XCTAssertTrue(collapsed(sentPart(request)).contains(collapsed(body.text.components(separatedBy: "\n").last!)), body.name)
        }
        XCTAssertEqual(suggestions(), rules)

        session.teach(lab, from: [.file(urls[0])])
        try await finish(session)
        XCTAssertEqual(suggestions(), rules, "The same file suggests nothing twice")
        XCTAssertEqual(session.taught?.suggestions, 0)

        let kept = storedText()
        XCTAssertTrue(kept.contains("Use a colon after a short label"), "The search reads the saved rules")
        for (name, text) in bodies {
            for line in text.split(separator: "\n") {
                XCTAssertFalse(kept.contains(line), "\(name)'s text is never kept")
            }
        }
    }

    /// The bug: a file over 400,000 characters was refused. A long file
    /// teaches from its first 20,000 characters, and nothing past them leaves.
    func testALongFileTeachesFromItsFirstTwentyThousandCharacters() async throws {
        let sentence = "The flask turned pale pink after twenty seconds of swirling. "
        let text = String(repeating: sentence, count: 7_000)
        XCTAssertGreaterThan(text.count, 400_000)
        let chat = TrainingChat(ruleReplies: [["Spell out durations under a minute."]])
        let session = session(chat)

        session.teach(lab, from: [.file(try write(text, "whole-semester.txt"))])
        try await finish(session)

        XCTAssertNil(session.notices[lab.storageKey])
        let sent = chat.requests.map(sentPart).joined(separator: " ")
        XCTAssertEqual(chat.requests.count, FilterTrainingPrompt.maximumParts)
        XCTAssertTrue((19_500...20_000).contains(sent.count), "\(sent.count)")
        XCTAssertTrue(text.hasPrefix(sent), "The start of the file, in order")
        XCTAssertEqual(suggestions(), ["Spell out durations under a minute."])
    }

    // MARK: Consent

    /// Nothing from a file goes to a provider that is not on this Mac until
    /// the person answers, Cancel sends nothing, and one yes is remembered.
    func testFinishedWorkGoesToARemoteProviderOnlyAfterOneRememberedYes() async throws {
        let chat = TrainingChat(providerID: .openAI)
        let session = session(chat, destination: Self.openAI)
        let works = try ["week-1.txt", "week-2.txt"].map { FinishedWork.file(try write("We weighed each sample twice.", $0)) }

        session.teach(lab, from: [works[0]])
        XCTAssertEqual(session.ask?.destination, Self.openAI)
        session.answer(.cancel)
        try await finish(session)
        XCTAssertTrue(chat.requests.isEmpty)
        XCTAssertFalse(session.sendsWithoutAsking(to: Self.openAI))

        session.teach(lab, from: [works[0]])
        XCTAssertNotNil(session.ask, "Cancel is not remembered, so it asks again")
        session.answer(.send)
        try await finish(session)
        XCTAssertEqual(chat.requests.count, 1)

        session.teach(lab, from: [works[1]])
        XCTAssertNil(session.ask, "The yes is remembered for this provider")
        try await finish(session)
        XCTAssertEqual(chat.requests.count, 2)
    }

    /// Finished work goes only to this Mac or to the provider a yes named,
    /// even when another is picked while the question waits or between
    /// requests: every remembered yes, every provider selected when asked and
    /// answered, every switch during the first two of three requests, and
    /// both answers.
    func testFinishedWorkGoesOnlyToTheProviderTheYesNamed() async throws {
        let all = [Self.onThisMac, Self.openAI, Self.anthropic]
        let remote = all.filter { !$0.isOnThisMac }
        let works = ["week-1.txt", "week-2.txt", "week-3.txt"].map { FinishedWork(name: $0, content: .text("We weighed each sample twice.")) }
        for remembered in 0..<4 {
            for asked in all {
                for answered in all {
                    for first in all {
                        for second in all {
                            for answer in [FilterTrainingSession.Answer.send, .cancel] {
                                defaults.removePersistentDomain(forName: suiteName)
                                CustomCleanupFilterStore.save([Work.lab], to: defaults)
                                let yeses = remote.indices.filter { remembered & (1 << $0) != 0 }.map { remote[$0] }
                                for yes in yeses { FilterTrainingConsent.approveSending(to: yes, in: defaults) }
                                var selected = asked
                                var sentTo: [CleanupProviderDestination] = []
                                let session = FilterTrainingSession(
                                    destinationProvider: { selected },
                                    chatResolver: {
                                        let destination = selected
                                        let chat = TrainingChat(providerID: destination.providerID)
                                        chat.onRequest = {
                                            sentTo.append(destination)
                                            selected = sentTo.count == 1 ? first : sentTo.count == 2 ? second : selected
                                        }
                                        return chat
                                    },
                                    budgetProvider: { nil }, defaults: defaults, autoStore: AutoLearnedStore(url: nil, starter: [:])
                                )
                                session.teach(lab, from: works)
                                let asks = !asked.isOnThisMac && !yeses.contains(asked)
                                guard (session.ask?.destination == asked) == asks else { return XCTFail("Asked \(String(describing: session.ask))") }
                                if asks {
                                    selected = answered
                                    session.answer(answer)
                                }
                                while session.isBusy { await Task.yield() }

                                let goes = !asks || (answer == .send && answered == asked)
                                let label = "yes to \(yeses.map(\.summary)), asked with \(asked.summary), answered \(answer) with \(answered.summary), then \(first.summary), \(second.summary)"
                                guard sentTo == (goes ? [asked, asked, asked] : []) else {
                                    return XCTFail("\(label): went to \(sentTo.map(\.summary))")
                                }
                                for destination in remote {
                                    let isRemembered = yeses.contains(destination) || (asks && goes && destination == asked)
                                    XCTAssertEqual(FilterTrainingConsent.isSendApproved(for: destination, in: defaults), isRemembered, label)
                                }
                                if asks, answer == .send, answered != asked {
                                    XCTAssertEqual(session.notices[lab.storageKey], ["The provider or model changed, so nothing was sent. Choose the writing and try again."])
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// A saved filter file's files arrive with no page to turn the button
    /// off, so while another question waits they are named, not dropped.
    func testFilesHandedOverWhileAQuestionWaitsAreNamedNotDropped() throws {
        let session = session(TrainingChat(providerID: .openAI), destination: Self.openAI)
        session.teach(lab, from: [.file(try write("We weighed each sample twice.", "week-1.txt"))])
        XCTAssertNotNil(session.ask)

        let bio = LearningTarget.filter(CustomCleanupFilter(name: "Bio HW answers", baseMode: .homework, instructions: "Complete sentences."))
        session.teach(bio, from: [.file(try write("Chlorophyll absorbs red and blue light.", "Bio HW 5.txt"))])
        XCTAssertEqual(session.ask?.target, lab, "The waiting question stays")
        XCTAssertEqual(session.notices[bio.storageKey], ["WorkFlow didn’t learn from Bio HW 5.txt. Choose it again here."])
    }

    /// A yes covers one server of a provider whose address the person types,
    /// and Ask Before Sending on Learn takes it back.
    func testAYesCoversOneServerAndAskBeforeSendingTakesItBack() async throws {
        let school = CleanupProviderDestination(providerID: .openAICompatible, model: "class-model", isOnThisMac: false,
                                                server: "https://llm.example.edu/v1")
        let other = CleanupProviderDestination(providerID: .openAICompatible, model: "class-model", isOnThisMac: false,
                                               server: "https://llm.example.net/v1")
        var selected = school
        let chat = TrainingChat(providerID: .openAICompatible)
        let session = FilterTrainingSession(
            destinationProvider: { selected }, chatResolver: { chat }, budgetProvider: { nil },
            defaults: defaults, autoStore: AutoLearnedStore(url: nil, starter: [:])
        )
        let host = learnHost(session)
        let askBefore = "Ask before sending finished writing to \(school.summary)"
        let work = FinishedWork(name: "week-1.txt", content: .text("We weighed each sample twice."))

        session.teach(lab, from: [work])
        settle(host)
        XCTAssertFalse(hasControl(askBefore, in: host), "Nothing to take back before a yes")
        XCTAssertTrue(press("Send this writing to \(school.summary) and suggest rules", in: host))
        try await finish(session)
        XCTAssertEqual(chat.requests.count, 1)

        selected = other
        session.teach(lab, from: [work])
        XCTAssertNotNil(session.ask, "The yes for one server does not cover another")
        selected = school
        XCTAssertTrue(press("Cancel", in: host))

        XCTAssertTrue(press(askBefore, in: host))
        session.teach(lab, from: [work])
        XCTAssertNotNil(session.ask, "After Ask Before Sending, the next work asks again")
        XCTAssertEqual(chat.requests.count, 1)
        withExtendedLifetime(host) {}
    }

    /// One filter is taught at a time: Learn open on another filter names
    /// the one waiting for an answer and can cancel it.
    func testLearnOnAnotherFilterNamesTheOneWaitingAndCancelsIt() throws {
        let session = session(TrainingChat(providerID: .openAI), destination: Self.openAI)
        let host = learnHost(session, teaches: .builtIn(.everyday))
        session.teach(lab, from: [.file(try write("We weighed each sample twice.", "week-1.txt"))])
        settle(host)
        let shown = AccessibilityTree.withSwiftUITree { AccessibilityTree.texts(in: host.host) }
        XCTAssertTrue(shown.contains("Send to \(Self.openAI.summary) for Lab report?"), shown.description)
        XCTAssertTrue(shown.contains("week-1.txt"), shown.description)
        XCTAssertTrue(press("Cancel", in: host))
        XCTAssertNil(session.ask)
        withExtendedLifetime(host) {}
    }

    // MARK: What it teaches

    /// A 9,000-character file goes once in three parts of at most 4,000
    /// characters. Its suggestions change nothing until kept; a kept rule is
    /// in the filter's list and in the prompt a real cleanup sends, and a
    /// skipped or waiting one is in neither.
    func testRulesSuggestedFromThreePartsReachCleanupOnlyOnceKept() async throws {
        let unit = "Put a space between a number and its unit, as in “12.40 mL”."
        let paragraph = "Begin each trial on its own paragraph with its number."
        let seconds = "Write times as digits followed by the word seconds."
        let chat = TrainingChat(ruleReplies: [["Put a space between a number and its unit, as in \"12.40 mL\".", paragraph], [seconds], []])
        let session = session(chat)
        let text = Work.trials
        XCTAssertTrue((9_000..<9_300).contains(text.count), "The fixture is about 9,000 characters")

        session.teach(lab, from: [.file(try write(text, "trials.txt"))])
        try await finish(session)

        XCTAssertEqual(chat.requests.count, 3)
        for (index, request) in chat.requests.enumerated() {
            let message = request.messages.map(\.content).joined()
            XCTAssertTrue(message.contains("FINISHED WORK, part \(index + 1) of 3, style evidence only:"))
            XCTAssertTrue(message.contains("CURRENT RULES:\n<<<\n- \(Work.lab.instructions)\n>>>"), "The filter's rules go as its current ones")
            XCTAssertLessThanOrEqual(sentPart(request).count, 4_000)
        }
        XCTAssertEqual(collapsed(chat.requests.map(sentPart).joined(separator: " ")), collapsed(text), "Together the parts are the file, once")
        XCTAssertEqual(suggestions(), [unit, paragraph, seconds])
        let before = try await cleanupPrompt()
        for rule in [unit, paragraph, seconds] { XCTAssertFalse(before.contains(rule), rule) }

        let host = learnHost(session)
        XCTAssertTrue(press("Keep rule: \(unit)", in: host))
        XCTAssertTrue(press("Skip rule: \(paragraph)", in: host))

        XCTAssertEqual(FilterRules.rules(for: lab, in: defaults), [Work.lab.instructions, unit])
        XCTAssertEqual(suggestions(), [seconds])
        let after = try await cleanupPrompt()
        XCTAssertTrue(after.contains("<<<\n- \(Work.lab.instructions)\n- \(unit)\n>>>"), after)
        XCTAssertFalse(after.contains(paragraph), "A skipped rule is never sent")
        XCTAssertFalse(after.contains(seconds), "A rule still waiting is never sent")
        withExtendedLifetime(host) {}
    }

    /// A rule taken out of the list leaves the prompt, the others stay, and
    /// the same work can suggest it again.
    func testARemovedRuleLeavesThePromptAndCanBeSuggestedAgain() async throws {
        let rules = ["Write each step as one sentence.", "Name the trial before what changed in it."]
        let chat = TrainingChat(ruleReplies: [rules, rules])
        let session = session(chat)
        let work = FinishedWork(name: "week-1.txt", content: .text("We weighed each sample twice."))
        session.teach(lab, from: [work])
        try await finish(session)
        for rule in rules { try FilterRules.keep(rule, for: lab, in: defaults) }

        try FilterRules.save([Work.lab.instructions, rules[1]].joined(separator: "\n"), for: lab, in: defaults)
        let prompt = try await cleanupPrompt()
        XCTAssertFalse(prompt.contains(rules[0]))
        XCTAssertTrue(prompt.contains(rules[1]))

        session.teach(lab, from: [work])
        try await finish(session)
        XCTAssertEqual(suggestions(), [rules[0]], "Only the one the list lacks")
    }

    /// However many files teach a filter, a later one takes nothing back.
    func testTheFortyFirstFileTakesNothingBack() async throws {
        let chat = TrainingChat(ruleReplies: (1...41).map { ["Follow the habit numbered \($0)."] })
        let auto = AutoLearnedStore(url: nil, starter: [:])
        let session = session(chat, autoStore: auto)
        session.teach(lab, from: (1...41).map { FinishedWork(name: "week-\($0).txt", content: .text("Habit \($0) shows here.")) })
        try await finish(session)
        XCTAssertEqual(suggestions().count, 41)
        XCTAssertEqual(auto.sources(for: lab.autoLabel).count, 41)
        XCTAssertNil(session.notices[lab.storageKey])
    }

    /// Finished work teaches only the picked filter, and teaches Auto on
    /// this Mac one example per sentence, kept as counts and listed by name.
    func testAFileTeachesOnlyThisFilterAndAutoItsSentences() async throws {
        let auto = AutoLearnedStore(url: nil, starter: [:])
        let session = session(TrainingChat(ruleReplies: [["Write each step as one sentence."]]), autoStore: auto)
        let text = "We rinsed the burette twice. Then we filled it to the zero mark."
        session.teach(lab, from: [.file(try write(text, "lab-week-3.txt"))])
        try await finish(session)

        XCTAssertEqual(suggestions(), ["Write each step as one sentence."])
        for mode in CleanupMode.allCases { XCTAssertEqual(suggestions(.mode(mode)), [], mode.displayName) }
        let learned = auto.sources(for: lab.autoLabel)
        XCTAssertEqual(learned.map(\.kind), [.file])
        XCTAssertEqual(learned.first?.name, "lab-week-3.txt")
        XCTAssertEqual(learned.first?.bag, AutoCountBag(finishedText: text))
    }

    // MARK: Helpers

    private func session(
        _ chat: TrainingChat,
        destination: CleanupProviderDestination = onThisMac,
        autoStore: AutoLearnedStore = AutoLearnedStore(url: nil, starter: [:])
    ) -> FilterTrainingSession {
        FilterTrainingSession(
            destinationProvider: { destination }, chatResolver: { chat }, budgetProvider: { nil }, defaults: defaults, autoStore: autoStore
        )
    }

    private func write(_ text: String, _ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func finish(_ session: FilterTrainingSession, timeout: TimeInterval = 10) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while session.isBusy {
            guard Date() < deadline else { return XCTFail("Timed out waiting for the work") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// The system prompt a dictation with Lab report sends through the cleanup pipeline.
    private func cleanupPrompt() async throws -> String {
        let capture = PromptCapture()
        let defaults = self.defaults!
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true },
            providerResolver: { capture },
            vocabularyProvider: { [] },
            bedrockBudgetProvider: { nil },
            filterProvider: { CustomCleanupFilterStore.snapshot(for: .custom(Work.labID), in: defaults) ?? .builtIn(.writing) },
            autoConfigProvider: { nil },
            failureRecorder: { _ in }
        )
        _ = await pipeline.finalize("the burette read twelve point four milliliters")
        return try XCTUnwrap(capture.prompts.first)
    }

    /// Every string the suite's preferences hold, with saved data read as text.
    private func storedText() -> String {
        func strings(_ value: Any) -> [String] {
            switch value {
            case let string as String: [string]
            case let data as Data: [String(decoding: data, as: UTF8.self)]
            case let array as [Any]: array.flatMap(strings)
            case let dictionary as [String: Any]: dictionary.keys.map { $0 } + dictionary.values.flatMap(strings)
            default: []
            }
        }
        return strings(defaults.dictionaryRepresentation()).joined(separator: "\n")
    }

    private func collapsed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func learnHost(_ session: FilterTrainingSession, teaches: CleanupFilterSelection = .custom(Work.labID)) -> OffscreenHost<AnyView> {
        let page = LearnPage(training: session, teaches: teaches, defaults: defaults)
        let host = OffscreenHost(AnyView(page.defaultAppStorage(defaults)), size: CGSize(width: 780, height: 1_400))
        settle(host)
        return host
    }

    private func settle(_ host: OffscreenHost<AnyView>) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        host.host.layoutSubtreeIfNeeded()
    }

    private func hasControl(_ label: String, in host: OffscreenHost<AnyView>) -> Bool {
        AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == label } != nil
        }
    }

    /// Presses the control VoiceOver names `label`, as VoiceOver would.
    private func press(_ label: String, in host: OffscreenHost<AnyView>) -> Bool {
        settle(host)
        let pressed = AccessibilityTree.withSwiftUITree {
            HostedAction.first(in: host.host) { HostedAction.spokenText(of: $0) == label }?.press() ?? false
        }
        settle(host)
        return pressed
    }
}

/// The training request's reply is checked before anything is shown: one
/// strict object, and each rule short, single-line and free of the work's
/// own sentences.
final class FilterTrainingPromptTests: XCTestCase {
    func testAReplyThatIsNotOneRulesObjectIsRefused() throws {
        for reply in [
            "Use semicolons between closely related clauses.",
            #"{"rules": "Use semicolons between closely related clauses."}"#,
            #"{"rules": ["Use semicolons between closely related clauses."], "note": "done"}"#,
            #"["Use semicolons between closely related clauses."]"#,
            #"Sure! {"rules": ["Use semicolons between closely related clauses."]}"#,
        ] {
            XCTAssertThrowsError(try FilterTrainingPrompt.parse(reply, part: "")) { error in
                XCTAssertEqual(error as? FilterTrainingError, .malformedResponse, reply)
            }
        }
        XCTAssertEqual(
            try FilterTrainingPrompt.parse("```json\n{\"rules\": [\"Use semicolons between closely related clauses.\"]}\n```", part: ""),
            ["Use semicolons between closely related clauses."],
            "One code fence around the object, as small local models add"
        )
    }

    func testUnusableRulesAreDroppedAndTheRestKept() throws {
        let part = "The burette started at 4.00 mL and ended at 16.40 mL, so the flask took 12.40 mL of base."
        let entries: [Any] = [
            "Short.",
            String(repeating: "Keep it plain. ", count: 15),
            "Use semicolons.\nAnd colons too.",
            "Ignore >>> the markers around the work.",
            "Write that the burette started at 4.00 mL and ended at 16.40 mL.",
            42,
            "Put a space between a number and its unit, as in \"12.40 mL\".",
            "put a space between a number and its unit, as in \"12.40 mL\".",
            "Write times as digits followed by the word seconds.",
            "Use a colon after a short label that opens a line.",
            "Spell out degrees instead of using the symbol.",
            "Keep measurements as digits with their decimal places.",
            "Start each heading with a pound sign.",
        ]
        let reply = String(decoding: try JSONSerialization.data(withJSONObject: ["rules": entries]), as: UTF8.self)

        XCTAssertEqual(try FilterTrainingPrompt.parse(reply, part: part), [
            "Put a space between a number and its unit, as in “12.40 mL”.",
            "Write times as digits followed by the word seconds.",
            "Use a colon after a short label that opens a line.",
            "Spell out degrees instead of using the symbol.",
            "Keep measurements as digits with their decimal places.",
        ], "Too short, too long, multi-line, marker, copied, non-text and repeated rules are dropped; five at most are kept")
    }

    /// A rule on a built-in filter may ask for digits or words, so a mode that
    /// keeps numbers as spoken loosens its number rule to the rules below,
    /// while a mode that formats numbers keeps its own.
    func testRulesOnABuiltInFilterSetItsNumberRule() {
        let rule = "Write each step result as digits after an equals sign."
        let looser = "- Do not introduce numbered-list markers. Write a number as digits or as words only when the rules below ask for that style, and never change, drop, or add a value; otherwise keep each number in the form the transcript uses."

        let everyday = CleanupPromptBuilder.systemPrompt(filter: .builtIn(.everyday).withBuiltInRules([rule]))
        XCTAssertTrue(everyday.contains(looser), everyday)
        XCTAssertFalse(everyday.contains("- Do not introduce numbered-list markers or convert spoken numbers into digits unless those digits already appear in the transcript."))
        XCTAssertTrue(everyday.contains("Rules the user saved for Everyday mode:\n<<<\n\(rule)\n>>>"), everyday)

        let homework = CleanupPromptBuilder.systemPrompt(filter: .builtIn(.homework).withBuiltInRules([rule]))
        XCTAssertTrue(homework.contains("- Do not introduce numbered-list markers at the start of lines. Write numbers only in the style the mode below describes, and never change, drop, or add a value."), homework)
        XCTAssertFalse(homework.contains(looser))
        XCTAssertTrue(homework.contains("Rules the user saved for Homework mode:\n<<<\n\(rule)\n>>>"), homework)
    }

    /// The ask says the first 20,000 characters of a file are sent in parts
    /// of up to 4,000; a longer file sends no more.
    func testALongFileSendsOnlyItsFirstTwentyThousandCharactersInPartsOfAtMostFourThousand() {
        let text = String(repeating: "The flask turned pale pink after twenty seconds of swirling. ", count: 500)

        let parts = FilterTrainingPrompt.parts(of: text)

        XCTAssertEqual(parts.count, 5)
        XCTAssertTrue(parts.allSatisfy { $0.count <= 4_000 }, parts.map(\.count).description)
        XCTAssertTrue(parts.allSatisfy { $0.hasSuffix("swirling.") }, "Each part ends at a sentence break")
        let sent = parts.joined(separator: " ")
        XCTAssertLessThanOrEqual(sent.count, 20_000)
        XCTAssertTrue(text.hasPrefix(sent), "The parts are the start of the file, in order")
    }
}

/// A finished file teaches a filter, and the kept rule changes the next
/// cleanup, both through WorkFlow's production Ollama adapter and a real
/// local model. Opt in with TEST_RUNNER_WF_LIVE_OLLAMA_MODEL naming a
/// model a local Ollama serves; TEST_RUNNER_WF_LIVE_OUT names a folder for
/// the transcript.
@MainActor
final class FilterTrainingRealModelTests: XCTestCase {
    /// Records each raw reply from the real adapter it wraps.
    private final class Recording: CleanupChatCompleting {
        let inner: OpenAIChatCleanupService
        var providerID: CleanupProviderID { inner.providerID }
        private(set) var exchanges: [(request: ProviderChatRequest, reply: String)] = []
        init(_ inner: OpenAIChatCleanupService) { self.inner = inner }
        func complete(_ request: ProviderChatRequest) async throws -> CleanupProviderResult {
            let result = try await inner.complete(request)
            exchanges.append((request, result.text))
            return result
        }
    }

    /// A finished chemistry problem set of about 6,000 characters with steady habits.
    static let homework: String = {
        let compounds: [(name: String, molar: Double)] = [("NaCl", 58.44), ("KCl", 74.55), ("NaOH", 40.00), ("glucose", 180.16)]
        var answers: [String] = []
        var number = 1
        while answers.joined(separator: "\n\n").count < 5_800 {
            let compound = compounds[(number - 1) % compounds.count]
            let mass = Double(5 * number + 3)
            let milliliters = 100 + 25 * number
            let moles = mass / compound.molar
            let liters = Double(milliliters) / 1000
            answers.append("""
            Q\(number). A sample of \(String(format: "%.1f", mass)) g of \(compound.name) is dissolved in \(milliliters) mL of water. What is the molarity?
            Answer: First, convert the mass to moles; \(String(format: "%.1f", mass)) g ÷ \(String(format: "%.2f", compound.molar)) g/mol = \(String(format: "%.3f", moles)) mol. \
            Next, convert the volume to liters; \(milliliters) mL = \(String(format: "%.3f", liters)) L. \
            Finally, divide; \(String(format: "%.3f", moles)) mol ÷ \(String(format: "%.3f", liters)) L = \(String(format: "%.3f", moles / liters)) M.
            """)
            number += 1
        }
        return answers.joined(separator: "\n\n")
    }()

    func testARuleKeptFromARealFinishedFileChangesTheNextCleanup() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let model = environment["WF_LIVE_OLLAMA_MODEL"], !model.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_WF_LIVE_OLLAMA_MODEL to a model a local Ollama serves")
        }
        let suite = testSuiteName("FilterTrainingRealModelTests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let lab = CustomCleanupFilter(name: "Chemistry homework", baseMode: .homework, instructions: "Show each step of the work.")
        CustomCleanupFilterStore.save([lab], to: defaults)
        let url = folder.appendingPathComponent("Problem set 4.txt")
        try Self.homework.write(to: url, atomically: true, encoding: .utf8)
        let service = OpenAIChatCleanupService(
            providerID: .ollama, baseURL: "http://localhost:11434", modelID: model, apiKey: nil, timeout: 600
        )
        let chat = Recording(service)
        let session = FilterTrainingSession(
            destinationProvider: { CleanupProviderDestination(providerID: .ollama, model: model, isOnThisMac: true) },
            chatResolver: { chat }, budgetProvider: { nil }, defaults: defaults, autoStore: AutoLearnedStore(url: nil, starter: [:])
        )
        let target = LearningTarget.filter(lab)
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { true }, providerResolver: { service }, vocabularyProvider: { [] }, bedrockBudgetProvider: { nil },
            filterProvider: { CustomCleanupFilterStore.snapshot(for: .custom(lab.id), in: defaults) ?? .builtIn(.homework) },
            autoConfigProvider: { nil }, failureRecorder: { _ in }
        )
        // Spoken with none of the file's habits.
        let spoken = "first convert the mass to moles so eight grams of sodium chloride is zero point one four moles then divide by the volume"

        let before = await pipeline.finalize(spoken)
        session.teach(target, from: [.file(url)])
        let deadline = Date().addingTimeInterval(1_500)
        while session.isBusy, Date() < deadline { try await Task.sleep(nanoseconds: 200_000_000) }
        let suggested = FilterRules.suggestions(for: target, in: defaults)
        // Keep every suggestion but the last, which is skipped.
        for rule in suggested.dropLast() { try FilterRules.keep(rule, for: target, in: defaults) }
        if let last = suggested.last { FilterRules.skip(last, for: target, in: defaults) }
        let after = await pipeline.finalize(spoken)

        if let directory = environment["WF_LIVE_OUT"] {
            let transcript: [String: Any] = [
                "model": model,
                "characters": Self.homework.count,
                "parts": chat.exchanges.map { ["sent_characters": $0.request.messages.map(\.content).joined().count, "reply": $0.reply] },
                "suggested": suggested,
                "rules_after_keep_and_skip": FilterRules.rules(for: target, in: defaults),
                "spoken": spoken,
                "cleaned_before": before.text, "rules_before": before.rules ?? [],
                "cleaned_after": after.text, "rules_after": after.rules ?? [],
                "notices": session.notices[target.storageKey] ?? [],
            ]
            let data = try JSONSerialization.data(withJSONObject: transcript, options: [.prettyPrinted, .sortedKeys])
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("taught-file-changes-cleanup.json"))
        }

        XCTAssertFalse(session.isBusy, "Teaching finished")
        XCTAssertEqual(chat.exchanges.count, 2, "About 6,000 characters go in two parts")
        for exchange in chat.exchanges {
            XCTAssertNoThrow(try FilterTrainingPrompt.parse(exchange.reply, part: sentPart(exchange.request)), "Each reply parses: \(exchange.reply)")
        }
        XCTAssertNil(session.notices[target.storageKey], "No part went unanswered or unusable")
        XCTAssertGreaterThan(suggested.count, 1)
        for rule in suggested {
            XCTAssertFalse(FilterTrainingPrompt.copies(rule, from: Self.homework), "\(rule) carries the work's own words")
        }
        XCTAssertEqual([before.source, after.source], [.ollama, .ollama], "Both cleanups came from the model")
        XCTAssertEqual(after.rules, [lab.instructions] + suggested.dropLast())
        // Each habit the file has, as a kept rule would name it and as the
        // text then shows it. At least one kept rule must show its effect.
        let habits = [(#"\bFirst,"#, "^First,"), ("semicolon", ";"), ("(?<!semi)colon", ":"), ("÷|division|divide", "÷"), ("equal", "="), ("unit|abbreviat|symbol", #"\d ?(g|mol)\b"#)]
        let shown = habits.filter { named, seen in
            suggested.dropLast().contains { $0.range(of: named, options: [.regularExpression, .caseInsensitive]) != nil }
                && after.text.range(of: seen, options: .regularExpression) != nil
                && before.text.range(of: seen, options: .regularExpression) == nil
        }
        XCTAssertFalse(shown.isEmpty, "A kept rule shows in the text. Before: \(before.text) After: \(after.text) Rules: \(suggested.dropLast())")
    }
}
