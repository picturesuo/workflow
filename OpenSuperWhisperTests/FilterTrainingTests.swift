import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

// Train from finished work (the plan's filter-training part, with the
// answer "both"): each filter's page takes many finished files at once,
// runs Learn's matching for that filter only, sends each file once in
// 4,000-character parts for rules the person approves, keeps what each file
// taught and never the file, and removing a file takes back what it taught.

/// Dictations as WorkFlow emitted them and the person's finished copy of each.
private enum Work {
    static let labID = UUID()
    static let lab = CustomCleanupFilter(
        id: labID, name: "Lab report", baseMode: .writing,
        instructions: "Write in the past tense, like a lab notebook."
    )

    /// Made with the Lab report filter; the finished copy drops "Basically".
    static let titrationEmitted = "Basically the titration took about twenty minutes, and the solution turned pink right at the end point."
    static let titrationFinished = "The titration took about twenty minutes, and the solution turned pink right at the end point."
    /// Made with the Lab report filter; the finished copy joins with a semicolon.
    static let rinseEmitted = "We rinsed the burette twice with the base solution, and then we filled it to the zero mark carefully."
    static let rinseFinished = "We rinsed the burette twice with the base solution; and then we filled it to the zero mark carefully."
    /// Made with the Lab report filter; the finished copy drops "Basically".
    static let flaskEmitted = "Basically the second trial needed less base, because the flask was cleaner than the first one we used."
    static let flaskFinished = "The second trial needed less base, because the flask was cleaner than the first one we used."
    /// Made with Everyday mode; the finished copy fixes a spelling.
    static let notebookEmitted = "I tried a new note book for my classes, and it made planning the week much easier than before."
    static let notebookFinished = "I tried a new notebook for my classes, and it made planning the week much easier than before."

    static func candidate(_ emitted: String, provenance: CorrectionProvenance, at seconds: TimeInterval) -> CorrectionCandidate {
        CorrectionCandidate(
            id: UUID(), timestamp: Date(timeIntervalSince1970: seconds), emitted: emitted,
            cleanupInput: emitted, recognizer: emitted, provenance: provenance
        )
    }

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

/// Stands in for the provider. A training request gets the next scripted
/// list of rules; Learn's classification request names a preference for
/// each edit line it recognizes, as a careful provider would.
private final class TrainingChat: CleanupChatCompleting {
    let providerID: CleanupProviderID
    /// The rules each training request answers with, in order; later ones get none.
    var ruleReplies: [[String]]
    /// Runs as each training request arrives, before it is answered.
    var onTrainingRequest: (() -> Void)?
    private(set) var requests: [ProviderChatRequest] = []

    init(providerID: CleanupProviderID = .ollama, ruleReplies: [[String]] = []) {
        self.providerID = providerID
        self.ruleReplies = ruleReplies
    }

    var trainingRequests: [ProviderChatRequest] { requests.filter { $0.systemPrompt == FilterTrainingPrompt.systemPrompt } }
    var learningRequests: [ProviderChatRequest] { requests.filter { $0.systemPrompt != FilterTrainingPrompt.systemPrompt } }
    var learningText: String { learningRequests.flatMap(\.messages).map(\.content).joined(separator: "\n") }

    func complete(_ request: ProviderChatRequest) async throws -> CleanupProviderResult {
        requests.append(request)
        let text: String
        if request.systemPrompt == FilterTrainingPrompt.systemPrompt {
            onTrainingRequest?()
            let index = trainingRequests.count - 1
            let rules = index < ruleReplies.count ? ruleReplies[index] : []
            text = String(decoding: try JSONSerialization.data(withJSONObject: ["rules": rules]), as: UTF8.self)
        } else {
            text = Self.classify(request.messages.last?.content ?? "")
        }
        return CleanupProviderResult(text: text, inputTokens: 40, outputTokens: 20, modelID: "scripted")
    }

    private static func classify(_ message: String) -> String {
        let line = try! NSRegularExpression(pattern: #"^(\d+) \[(\w+)\] ….*«(.*)» → «(.*)»"#, options: [.anchorsMatchLines])
        var preferences: [String] = []
        for match in line.matches(in: message, range: NSRange(message.startIndex..., in: message)) {
            let value = { (i: Int) in String(message[Range(match.range(at: i), in: message)!]) }
            let number = value(1)
            if value(4).contains(";") {
                preferences.append(#"{"kind": "semicolon_join", "edits": [\#(number)]}"#)
            } else if value(3).lowercased() == "note book" {
                preferences.append(#"{"kind": "spelling", "edits": [\#(number)], "from": "note book", "to": "notebook"}"#)
            } else if value(3).lowercased().hasPrefix("basically") {
                preferences.append(#"{"kind": "remove_filler", "edits": [\#(number)], "word": "basically"}"#)
            }
        }
        return #"{"preferences": [\#(preferences.joined(separator: ", "))]}"#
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

    private let labTarget = FilterTrainingTarget(learning: .filter(Work.lab), name: Work.lab.name, written: Work.lab.instructions)

    // MARK: import-many

    /// Many files in one Import: each supported kind is read and listed with
    /// what it taught, an unsupported file says why without stopping the
    /// rest, the same file again is refused, and no file's text is kept.
    func testManyFilesImportAtOnceAndOnlyWhatTheyTaughtIsKept() async throws {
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
            "Put a space between a number and its unit, as in \"12.40 mL\".",
            "Write chemical names in lowercase unless they start a sentence.",
            "Spell out degrees instead of using the symbol.",
            "Use a colon after a short label that opens a line.",
            "Keep measurements as digits with their decimal places.",
            "Start each heading with a pound sign, as Markdown does.",
        ]
        let chat = TrainingChat(ruleReplies: rules.map { [$0] })
        let session = session(chat)
        var urls = bodies.map { folder.appendingPathComponent($0.name) }
        urls.insert(unsupported, at: 3)

        session.importFiles(urls, into: labTarget)
        try await finish(session)

        let files = FilterTrainingStore.files(for: labTarget.learning, in: defaults)
        XCTAssertEqual(files.map(\.name), ["essay.docx", "results.pdf", "notes.odt", "summary.rtf", "log.txt", "draft.md"],
                       "Every supported file, in the order given")
        XCTAssertEqual(session.notices[labTarget.key], [DocumentTextExtractor.ExtractionError.unsupported("slides.key").localizedDescription])
        XCTAssertEqual(files.map(\.partsSent), [1, 1, 1, 1, 1, 1], "Each short file is sent once, as one part")
        XCTAssertEqual(chat.trainingRequests.count, 6, "The unsupported file sends nothing")
        XCTAssertEqual(files.first { $0.name == "log.txt" }?.characters, bodies[4].text.count)
        XCTAssertEqual(files.first { $0.name == "essay.docx" }?.characters, bodies[0].text.count)
        XCTAssertEqual(files.map { $0.proposedRules.map(\.text) }, [
            ["Put a space between a number and its unit, as in “12.40 mL”."],
            [rules[1]], [rules[2]], [rules[3]], [rules[4]], [rules[5]],
        ], "Each file lists the rule its own part proposed, waiting for approval")

        let host = cardHost(session)
        for file in files {
            XCTAssertTrue(hasControl("Remove \(file.name) and what it taught", in: host), "\(file.name) is listed on the card")
        }

        session.importFiles([urls[0]], into: labTarget)
        try await finish(session)
        XCTAssertEqual(session.notices[labTarget.key], [FilterTrainingError.alreadyImported("essay.docx").localizedDescription])
        XCTAssertEqual(FilterTrainingStore.files(for: labTarget.learning, in: defaults).count, 6)
        XCTAssertEqual(chat.trainingRequests.count, 6, "A file already listed is not sent again")

        let kept = storedText()
        XCTAssertTrue(kept.contains("essay.docx") && kept.contains("Use a colon after a short label"),
                      "The search reads the saved files and rules")
        for (name, text) in bodies {
            for line in text.split(separator: "\n") {
                XCTAssertFalse(kept.contains(line), "\(name)'s text is never kept")
            }
        }
        withExtendedLifetime(host) {}
    }

    // MARK: consent-once

    /// Learn's ask-first rule: nothing from a file goes to a provider that
    /// is not on this Mac until the person answers, Only match my
    /// dictations sends no part of the file, and one yes is remembered.
    func testFinishedWorkGoesToARemoteProviderOnlyAfterOneRememberedYes() async throws {
        let destination = CleanupProviderDestination(providerID: .openAI, model: "gpt-5-mini", isOnThisMac: false)
        let chat = TrainingChat(providerID: .openAI, ruleReplies: [["Begin each answer on a new line after its question."]])
        let session = session(chat, destination: destination, history: [
            Work.candidate(Work.titrationEmitted, provenance: .filter(Work.labID), at: 1_000),
        ])
        let first = try write(Work.titrationFinished, "week-1.txt")
        let second = try write("We weighed each sample twice and kept the lower reading.", "week-2.txt")
        let third = try write("The pipette was rinsed with distilled water between samples.", "week-3.txt")
        let host = cardHost(session)

        session.importFiles([first], into: labTarget)
        settle(host)
        XCTAssertNotNil(session.ask, "The card asks before anything is sent")
        XCTAssertTrue(chat.requests.isEmpty, "Nothing is sent before the answer")
        XCTAssertTrue(press("Only match my dictations, sending no file text", in: host))
        try await finish(session)
        XCTAssertEqual(chat.trainingRequests.count, 0, "Only match my dictations sends no part of the file")
        XCTAssertEqual(session.notices[labTarget.key] ?? [], [],
                       "Matching only was the person's choice, so the card does not say the file was held back for want of a yes")
        XCTAssertEqual(chat.learningRequests.count, 1, "Matching sends the dictation's edits, as Learn does")
        XCTAssertEqual(FilterTrainingStore.files(for: labTarget.learning, in: defaults).map(\.partsSent), [0])
        XCTAssertFalse(FilterTrainingStore.isSendApproved(for: destination, in: defaults))

        session.importFiles([second], into: labTarget)
        settle(host)
        XCTAssertNotNil(session.ask, "Only match my dictations is not remembered, so the card asks again")
        XCTAssertEqual(chat.requests.count, 1)
        XCTAssertTrue(press("Send finished work to \(destination.summary) and propose rules", in: host))
        try await finish(session)
        XCTAssertEqual(chat.trainingRequests.count, 1)
        XCTAssertTrue(FilterTrainingStore.isSendApproved(for: destination, in: defaults))

        session.importFiles([third], into: labTarget)
        XCTAssertNil(session.ask, "The yes is remembered for this provider")
        try await finish(session)
        XCTAssertEqual(chat.trainingRequests.count, 2)
        XCTAssertEqual(FilterTrainingStore.files(for: labTarget.learning, in: defaults).map(\.name), ["week-1.txt", "week-2.txt", "week-3.txt"])
        withExtendedLifetime(host) {}
    }

    /// The yes covers the provider it was given for: one switched to while
    /// the ask waits, or in the middle of an import, gets no file text, and
    /// the file still matches dictations and says why it went nowhere
    /// (careful review finding consent-provider-switch).
    func testAProviderChosenAfterTheAskOrMidImportGetsNoFinishedWork() async throws {
        let local = CleanupProviderDestination(providerID: .ollama, model: "llama3.2", isOnThisMac: true)
        let openAI = CleanupProviderDestination(providerID: .openAI, model: "gpt-5-mini", isOnThisMac: false)
        let anthropic = CleanupProviderDestination(providerID: .anthropic, model: "claude-haiku", isOnThisMac: false)
        let chats: [CleanupProviderID: TrainingChat] = [
            .ollama: TrainingChat(providerID: .ollama), .openAI: TrainingChat(providerID: .openAI),
            .anthropic: TrainingChat(providerID: .anthropic),
        ]
        var selected = local
        let session = FilterTrainingSession(
            destinationProvider: { selected }, chatResolver: { chats[selected.providerID]! }, budgetProvider: { nil },
            candidateProvider: { [] }, defaults: defaults, autoStore: AutoLearnedStore(url: nil, starter: [:])
        )
        let host = cardHost(session)

        chats[.ollama]!.onTrainingRequest = { selected = openAI }
        session.importFiles([try write("We weighed each sample twice.", "week-1.txt"),
                             try write("The pipette was rinsed between samples.", "week-2.txt")], into: labTarget)
        try await finish(session)
        XCTAssertEqual(chats[.ollama]!.trainingRequests.count, 1, "The first file went to the provider on this Mac")
        XCTAssertTrue(chats[.openAI]!.trainingRequests.isEmpty, "OpenAI, chosen mid-import, got nothing from week-2.txt")
        XCTAssertEqual(session.notices[labTarget.key], [
            "week-2.txt was not sent to \(openAI.summary), which you haven’t said yes to, so it only matched your dictations. Remove it and import it again to send it.",
        ])
        XCTAssertEqual(FilterTrainingStore.files(for: labTarget.learning, in: defaults).map(\.partsSent), [1, 0])

        session.importFiles([try write("The balance was zeroed before every weighing.", "week-3.txt")], into: labTarget)
        settle(host)
        XCTAssertEqual(session.ask?.destination, openAI)
        selected = anthropic
        XCTAssertTrue(press("Send finished work to \(openAI.summary) and propose rules", in: host))
        try await finish(session)
        XCTAssertTrue(chats[.anthropic]!.trainingRequests.isEmpty, "The yes named OpenAI, so Anthropic gets nothing")
        XCTAssertTrue(chats[.openAI]!.trainingRequests.isEmpty)
        XCTAssertTrue(FilterTrainingStore.isSendApproved(for: openAI, in: defaults))
        XCTAssertFalse(FilterTrainingStore.isSendApproved(for: anthropic, in: defaults))
        XCTAssertEqual(session.notices[labTarget.key], [
            "week-3.txt was not sent to \(anthropic.summary), which you haven’t said yes to, so it only matched your dictations. Remove it and import it again to send it.",
        ])
        withExtendedLifetime(host) {}
    }

    /// A saved filter file's files arrive with no card to turn Import off,
    /// so while another import's question waits they are named, not
    /// silently dropped (WORK-451 part 1, Save filter then trains).
    func testFilesHandedOverWhileAQuestionWaitsAreNamedNotDropped() throws {
        let openAI = CleanupProviderDestination(providerID: .openAI, model: "gpt-5-mini", isOnThisMac: false)
        let session = FilterTrainingSession(
            destinationProvider: { openAI }, chatResolver: { TrainingChat(providerID: .openAI) }, budgetProvider: { nil },
            candidateProvider: { [] }, defaults: defaults
        )
        session.importFiles([try write("We weighed each sample twice.", "week-1.txt")], into: labTarget)
        XCTAssertNotNil(session.ask)

        let bio = CustomCleanupFilter(name: "Bio HW answers", baseMode: .homework, instructions: "Complete sentences.")
        let bioTarget = FilterTrainingTarget(learning: .filter(bio), name: bio.name, written: bio.instructions)
        session.importFiles([try write("Chlorophyll absorbs red and blue light.", "Bio HW 5.txt")], into: bioTarget)
        XCTAssertEqual(session.ask?.target, labTarget, "The waiting question stays")
        XCTAssertEqual(session.notices[bioTarget.key], [
            "WorkFlow didn’t train from Bio HW 5.txt. Choose it again here.",
        ])
    }

    /// A filter saved from a filter file trains on its listed file as Teach
    /// from file does: the Send question, then rules to Keep or Skip
    /// (WORK-451 part 1: "custom filters that train off your finished work").
    func testAFilterSavedFromAFileAsksThenProposesRulesToKeepOrSkip() async throws {
        let openAI = CleanupProviderDestination(providerID: .openAI, model: "gpt-5-mini", isOnThisMac: false)
        let label = "Begin each answer on a new line after its question."
        let complete = "Write each answer as complete sentences."
        let chat = TrainingChat(providerID: .openAI, ruleReplies: [[label, complete]])
        let session = session(chat, destination: openAI)
        let bio = CustomCleanupFilter(name: "Bio HW answers", baseMode: .homework, instructions: "Keep scientific terms exactly as said.")
        try CustomCleanupFilterStore.upsert(bio, in: defaults)
        let bioTarget = FilterTrainingTarget(learning: .filter(bio), name: bio.name, written: bio.instructions)
        let sheet = try write("""
        Q: What do plants need for photosynthesis?
        A: Plants need light, water and carbon dioxide.
        Q: Where does photosynthesis happen?
        A: It happens in the chloroplasts.
        """, "Bio HW 5.txt")
        let host = cardHost(session, target: bioTarget)

        session.train(bio, from: [sheet])
        settle(host)
        XCTAssertNotNil(session.ask, "The card asks before the file is sent")
        XCTAssertTrue(chat.requests.isEmpty)
        XCTAssertTrue(press("Send finished work to \(openAI.summary) and propose rules", in: host))
        try await finish(session)
        XCTAssertEqual(chat.trainingRequests.count, 1)
        XCTAssertTrue(chat.trainingRequests[0].messages.map(\.content).joined().contains("A: It happens in the chloroplasts."))
        XCTAssertEqual(FilterTrainingStore.files(for: bioTarget.learning, in: defaults).first?.proposedRules.map(\.text), [label, complete])

        XCTAssertTrue(press("Keep rule: \(label)", in: host))
        XCTAssertTrue(press("Skip rule: \(complete)", in: host))
        let file = try XCTUnwrap(FilterTrainingStore.files(for: bioTarget.learning, in: defaults).first)
        XCTAssertEqual(file.name, "Bio HW 5.txt")
        XCTAssertEqual(file.approvedRules.map(\.text), [label])
        XCTAssertEqual(file.proposedRules, [])
    }

    /// A yes covers one server of a provider whose address the person types,
    /// and Ask Before Sending on the card takes it back (careful review
    /// finding remembered-yes-irrevocable).
    func testAYesCoversOneServerAndAskBeforeSendingTakesItBack() async throws {
        let school = CleanupProviderDestination(providerID: .openAICompatible, model: "class-model", isOnThisMac: false,
                                                server: "https://llm.example.edu/v1")
        let other = CleanupProviderDestination(providerID: .openAICompatible, model: "class-model", isOnThisMac: false,
                                               server: "https://llm.example.net/v1")
        var selected = school
        let chat = TrainingChat(providerID: .openAICompatible)
        let session = FilterTrainingSession(
            destinationProvider: { selected }, chatResolver: { chat }, budgetProvider: { nil },
            candidateProvider: { [] }, defaults: defaults, autoStore: AutoLearnedStore(url: nil, starter: [:])
        )
        let host = cardHost(session)
        let askBefore = "Ask before sending finished writing to \(school.summary)"

        session.importFiles([try write("We weighed each sample twice.", "week-1.txt")], into: labTarget)
        settle(host)
        XCTAssertFalse(hasControl(askBefore, in: host), "Nothing to take back before a yes")
        XCTAssertTrue(press("Send finished work to \(school.summary) and propose rules", in: host))
        try await finish(session)
        XCTAssertEqual(chat.trainingRequests.count, 1)

        selected = other
        session.importFiles([try write("The pipette was rinsed between samples.", "week-2.txt")], into: labTarget)
        XCTAssertNotNil(session.ask, "The yes for one server does not cover another")
        selected = school
        XCTAssertTrue(press("Don’t import these files", in: host))

        XCTAssertTrue(press(askBefore, in: host))
        XCTAssertFalse(FilterTrainingStore.isSendApproved(for: school, in: defaults))
        session.importFiles([try write("The balance was zeroed before every weighing.", "week-3.txt")], into: labTarget)
        XCTAssertNotNil(session.ask, "After Ask Before Sending, the next import asks again")
        XCTAssertEqual(chat.trainingRequests.count, 1)
        withExtendedLifetime(host) {}
    }

    /// Imports run one at a time: another filter's card says which filter is
    /// waiting for an answer and can cancel it, so an unanswered ask never
    /// leaves every Import greyed out with no reason (careful review finding
    /// other-cards-disabled-silently).
    func testAnotherFiltersCardSaysWhichFilterHoldsImportAndCancelsIt() async throws {
        let session = session(TrainingChat(providerID: .openAI),
                              destination: CleanupProviderDestination(providerID: .openAI, model: "gpt-5-mini", isOnThisMac: false))
        let everyday = FilterTrainingTarget(learning: .mode(.everyday), name: "Everyday", written: nil)
        let host = cardHost(session, target: everyday)

        session.importFiles([try write("We weighed each sample twice.", "week-1.txt")], into: labTarget)
        settle(host)
        XCTAssertNotNil(session.ask)
        XCTAssertTrue(press("Don’t import the files waiting for Lab report", in: host))
        XCTAssertNil(session.ask, "Everyday's page cancels the waiting import")
        XCTAssertTrue(FilterTrainingStore.files(for: labTarget.learning, in: defaults).isEmpty)
        withExtendedLifetime(host) {}
    }

    /// A filter keeps its newest 40 files: the 41st takes the oldest out the
    /// way Remove does, with what it taught, and says so (careful review
    /// finding silent-eviction-at-40-files).
    func testTheFortyFirstFileRemovesTheOldestAndWhatItTaughtAndSaysSo() async throws {
        let rule = "Write each step result after an equals sign."
        LearnedPreferenceStore.merge([LearnedPreference(
            mode: .writing, kind: .semicolonJoin, from: nil, to: nil, origin: .finalEdit, evidence: ["edit-1"],
            fromLegacyOnly: false, learnedAt: Date(), updatedAt: Date(), filterID: Work.labID, sourceFileNames: ["week-1.txt"]
        )], into: .filter(Work.lab), in: defaults)
        LearnedPreferenceStore.markReviewed(["edit-1"], for: .filter(Work.lab), in: defaults)
        let semicolon = try XCTUnwrap(LearnedPreferenceStore.preferences(for: .filter(Work.lab), in: defaults).first)
        var files = [TrainedFile(
            targetKey: labTarget.key, name: "week-1.txt", importedAt: Date(timeIntervalSince1970: 1),
            characters: 40, partsSent: 1, matchedDictations: 1,
            contributions: [TrainedContribution(preferenceKey: semicolon.key, evidence: ["edit-1"], recordingIDs: [],
                                                addedFileName: true)],
            reviewed: ["edit-1"],
            rules: [TrainedRule(text: rule, status: .approved)]
        )]
        for week in 2...40 {
            files.append(TrainedFile(
                targetKey: labTarget.key, name: "week-\(week).txt", importedAt: Date(timeIntervalSince1970: Double(week)),
                characters: 40, partsSent: 1, matchedDictations: 0, contributions: [], reviewed: [], rules: []
            ))
        }
        FilterTrainingStore.save(files, to: defaults)
        XCTAssertTrue(requestInstructions().contains(CleanupInstruction(text: rule, source: .fromFile("week-1.txt"))))
        let session = session(TrainingChat())

        session.importFiles([try write("The balance was zeroed before every weighing.", "week-41.txt")], into: labTarget)
        try await finish(session)

        let kept = FilterTrainingStore.files(for: labTarget.learning, in: defaults)
        XCTAssertEqual(kept.count, 40)
        XCTAssertEqual([kept.first?.name, kept.last?.name], ["week-2.txt", "week-41.txt"])
        XCTAssertEqual(session.notices[labTarget.key], ["A filter keeps 40 files, so week-1.txt and what it taught were removed."])
        XCTAssertTrue(LearnedPreferenceStore.preferences(for: .filter(Work.lab), in: defaults).isEmpty,
                      "The preference only week-1.txt taught went with it")
        XCTAssertFalse(LearnedPreferenceStore.knownEvidence(for: .filter(Work.lab), in: defaults).contains("edit-1"),
                       "Its dictation's edit can teach again")
        XCTAssertFalse(requestInstructions().contains { $0.text == rule })
    }

    // MARK: matching

    /// A finished file holding one dictation made with this filter and one
    /// made with another teaches only this filter, names the file, and
    /// leaves the other dictation's edit for a later Learn.
    func testMatchingTeachesOnlyThisFilterAndNamesTheFile() async throws {
        let chat = TrainingChat()
        let session = session(chat, history: [
            Work.candidate(Work.notebookEmitted, provenance: .mode(.everyday), at: 1_000),
            Work.candidate(Work.titrationEmitted, provenance: .filter(Work.labID), at: 2_000),
        ])
        let url = try write(Work.notebookFinished + "\n\n" + Work.titrationFinished, "lab-week-3.txt")

        session.importFiles([url], into: labTarget)
        try await finish(session)

        XCTAssertNil(session.notices[labTarget.key])
        XCTAssertEqual(chat.learningRequests.count, 1)
        XCTAssertFalse(chat.learningText.contains("note book"), "The Everyday dictation's edit is not sent from Lab report's page")
        let learned = LearnedPreferenceStore.preferences(for: .filter(Work.lab), in: defaults)
        XCTAssertEqual(learned.map(\.kind), [.removeFiller])
        XCTAssertEqual(learned.map(\.sourceFileNames), [["lab-week-3.txt"]])
        XCTAssertTrue(LearnedPreferenceStore.preferences(for: .mode(.everyday), in: defaults).isEmpty)
        XCTAssertTrue(LearnedPreferenceStore.knownEvidence(for: .mode(.everyday), in: defaults).isEmpty,
                      "Everyday's edit stays unreviewed for its own Learn")
        let file = try XCTUnwrap(FilterTrainingStore.files(for: labTarget.learning, in: defaults).first)
        XCTAssertEqual(file.matchedDictations, 1)
        XCTAssertEqual(file.contributions.map(\.preferenceKey), learned.map(\.key))
    }

    /// The approved plan: finished files teach Auto on this Mac, one
    /// example per sentence kept as counts, listed by name, and removing
    /// the file takes exactly that back.
    func testAFileTeachesAutoItsSentencesAndRemovingItTakesThemBack() async throws {
        let auto = AutoLearnedStore(url: nil, starter: [:])
        let session = session(TrainingChat(), autoStore: auto)
        let text = Work.notebookFinished + "\n\n" + Work.titrationFinished
        session.importFiles([try write(text, "lab-week-3.txt")], into: labTarget)
        try await finish(session)

        let label = CleanupFilterSelection.custom(Work.labID).tag
        let learned = auto.sources(for: label)
        XCTAssertEqual(learned.map(\.kind), [.file])
        XCTAssertEqual(learned.first?.name, "lab-week-3.txt")
        XCTAssertEqual(learned.first?.bag, AutoCountBag(finishedText: text))

        let file = try XCTUnwrap(FilterTrainingStore.files(for: labTarget.learning, in: defaults).first)
        session.remove(file)
        XCTAssertTrue(auto.sources(for: label).isEmpty)
        XCTAssertNil(auto.learner().bags[label])
    }

    /// Review finding: a filter's 41st file pushed out its oldest, but what
    /// that file taught Auto stayed. It goes with the file now.
    func testTheFilePushedOutByTheFortyFirstTakesWhatItTaughtAutoAlong() async throws {
        let auto = AutoLearnedStore(url: nil, starter: [:])
        let session = session(TrainingChat(), autoStore: auto)
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        FilterTrainingStore.save((0..<FilterTrainingStore.maximumFilesPerTarget).map { index in
            TrainedFile(
                targetKey: labTarget.key, name: "week-\(index).txt", importedAt: start.addingTimeInterval(Double(index)),
                characters: 400, partsSent: 1, matchedDictations: 0, contributions: [], reviewed: [], rules: []
            )
        }, to: defaults)
        let label = CleanupFilterSelection.custom(Work.labID).tag
        for name in ["week-0.txt", "week-1.txt"] {
            auto.add(AutoLearnedSource(label: label, kind: .file, name: name, date: start, bag: AutoCountBag(finishedText: Work.notebookFinished)))
        }

        session.importFiles([try write(Work.titrationFinished, "week-40.txt")], into: labTarget)
        try await finish(session)

        XCTAssertEqual(Set(auto.sources(for: label).compactMap(\.name)), ["week-1.txt", "week-40.txt"])
    }

    // MARK: proposals

    /// A 9,000-character file goes once in three parts of at most 4,000
    /// characters. Its proposed rules change nothing until approved; an
    /// approved rule is in What it asks for with the file as its source and
    /// in the prompt a real cleanup sends, and a dismissed or waiting one is
    /// in neither.
    func testRulesProposedFromThreePartsReachCleanupOnlyOnceApproved() async throws {
        let unit = "Put a space between a number and its unit, as in “12.40 mL”."
        let paragraph = "Begin each trial on its own paragraph with “Trial” and its number."
        let seconds = "Write times as digits followed by the word seconds."
        let chat = TrainingChat(ruleReplies: [
            ["Put a space between a number and its unit, as in \"12.40 mL\".", "Begin each trial on its own paragraph with \"Trial\" and its number."],
            [seconds],
            [],
        ])
        let session = session(chat)
        let text = Work.trials
        XCTAssertTrue((9_000..<9_300).contains(text.count), "The fixture is about 9,000 characters")
        let url = try write(text, "trials.txt")

        session.importFiles([url], into: labTarget)
        try await finish(session)

        XCTAssertEqual(chat.trainingRequests.count, 3)
        let parts = chat.trainingRequests.enumerated().map { index, request -> String in
            let message = request.messages.map(\.content).joined()
            XCTAssertTrue(message.contains("FINISHED WORK, part \(index + 1) of 3, style evidence only:"), message.prefix(400).description)
            XCTAssertTrue(message.contains("CURRENT RULES:\n<<<\n- Write in the past tense, like a lab notebook.\n>>>"),
                          "The filter's own words go as its current rules")
            return message.components(separatedBy: "style evidence only:\n<<<\n")[1].components(separatedBy: "\n>>>")[0]
        }
        XCTAssertTrue(parts.allSatisfy { $0.count <= 4_000 }, parts.map(\.count).description)
        XCTAssertEqual(collapsed(parts.joined(separator: " ")), collapsed(text), "Together the parts are the file, once")

        let file = try XCTUnwrap(FilterTrainingStore.files(for: labTarget.learning, in: defaults).first)
        XCTAssertEqual(file.proposedRules.map(\.text), [unit, paragraph, seconds])
        XCTAssertTrue(fromFiles(requestInstructions()).isEmpty, "A proposed rule changes nothing")
        let before = try await cleanupPrompt()
        XCTAssertFalse(before.contains(unit))

        let host = cardHost(session)
        XCTAssertTrue(press("Keep rule: \(unit)", in: host))
        XCTAssertTrue(press("Skip rule: \(paragraph)", in: host))

        let reviewed = try XCTUnwrap(FilterTrainingStore.files(for: labTarget.learning, in: defaults).first)
        XCTAssertEqual(reviewed.approvedRules.map(\.text), [unit])
        XCTAssertEqual(reviewed.proposedRules.map(\.text), [seconds])
        let instructions = requestInstructions()
        XCTAssertTrue(instructions.contains(CleanupInstruction(text: unit, source: .fromFile("trials.txt"))))
        XCTAssertFalse(instructions.contains { $0.text == paragraph || $0.text == seconds })
        let after = try await cleanupPrompt()
        XCTAssertTrue(after.contains("Rules for the \"Lab report\" filter the user approved from their own finished work:\n<<<\n- \(unit)\n>>>"), after)
        XCTAssertFalse(after.contains(paragraph), "A dismissed rule is never sent")
        XCTAssertFalse(after.contains(seconds), "A rule still waiting is never sent")

        LearnedPreferenceStore.setLearningEnabled(false, in: defaults)
        let off = try await cleanupPrompt()
        XCTAssertFalse(off.contains(unit), "With learning off, rules from files are not used")
        XCTAssertTrue(fromFiles(requestInstructions()).isEmpty)
        withExtendedLifetime(host) {}
    }

    // MARK: remove-file

    /// Removing a file takes back its rules, the preference only it taught
    /// and its name on a shared one, from the store, What it asks for and
    /// the cleanup prompt; the other file keeps what it taught, and the
    /// removed file can teach again.
    func testRemovingAFileTakesBackWhatItTaughtAndLeavesTheOtherFile() async throws {
        let rinseRule = "Write each step as one sentence in the past tense."
        let flaskRule = "Name the trial before describing what changed in it."
        let chat = TrainingChat(ruleReplies: [[rinseRule], [flaskRule]])
        let session = session(chat, history: [
            Work.candidate(Work.titrationEmitted, provenance: .filter(Work.labID), at: 1_000),
            Work.candidate(Work.rinseEmitted, provenance: .filter(Work.labID), at: 2_000),
            Work.candidate(Work.flaskEmitted, provenance: .filter(Work.labID), at: 3_000),
        ])
        let weekOne = try write(Work.titrationFinished + "\n\n" + Work.rinseFinished, "week-1.txt")
        let weekTwo = try write(Work.flaskFinished, "week-2.txt")

        session.importFiles([weekOne, weekTwo], into: labTarget)
        try await finish(session)
        for file in FilterTrainingStore.files(for: labTarget.learning, in: defaults) {
            for rule in file.proposedRules { session.approve(rule, in: labTarget) }
        }
        let filler = "Remove the filler word “basically”."
        let semicolon = "Join closely related clauses with a semicolon rather than starting a new sentence."
        XCTAssertEqual(Set(requestInstructions().filter { if case .learned = $0.source { return true } else { return false } }), [
            CleanupInstruction(text: filler, source: .learned(files: ["week-1.txt", "week-2.txt"])),
            CleanupInstruction(text: semicolon, source: .learned(files: ["week-1.txt"])),
        ], "Both files taught the filler preference; only week-1.txt taught the semicolon")
        XCTAssertTrue(requestInstructions().contains(CleanupInstruction(text: rinseRule, source: .fromFile("week-1.txt"))))

        let host = cardHost(session)
        XCTAssertTrue(press("Remove week-1.txt and what it taught", in: host))

        XCTAssertEqual(FilterTrainingStore.files(for: labTarget.learning, in: defaults).map(\.name), ["week-2.txt"])
        let learned = LearnedPreferenceStore.preferences(for: .filter(Work.lab), in: defaults)
        XCTAssertEqual(learned.map(\.kind), [.removeFiller], "The semicolon only week-1.txt taught is gone")
        XCTAssertEqual(learned.first?.evidence.count, 1)
        XCTAssertEqual(learned.first?.sourceFileNames, ["week-2.txt"])
        let instructions = requestInstructions()
        XCTAssertTrue(instructions.contains(CleanupInstruction(text: filler, source: .learned(files: ["week-2.txt"]))))
        XCTAssertTrue(instructions.contains(CleanupInstruction(text: flaskRule, source: .fromFile("week-2.txt"))))
        XCTAssertFalse(instructions.contains { $0.text == semicolon || $0.text == rinseRule })
        let prompt = try await cleanupPrompt()
        XCTAssertTrue(prompt.contains(flaskRule))
        XCTAssertFalse(prompt.contains(rinseRule), "A removed file's rule never reaches cleanup")
        XCTAssertFalse(prompt.contains(semicolon))

        let sentBefore = chat.learningRequests.count
        session.importFiles([weekOne], into: labTarget)
        try await finish(session)
        XCTAssertEqual(chat.learningRequests.count, sentBefore + 1, "Its dictations are no longer marked reviewed")
        XCTAssertEqual(Set(LearnedPreferenceStore.preferences(for: .filter(Work.lab), in: defaults).map(\.kind)), [.removeFiller, .semicolonJoin])
        withExtendedLifetime(host) {}
    }

    // MARK: Helpers

    private func session(
        _ chat: TrainingChat,
        destination: CleanupProviderDestination = CleanupProviderDestination(providerID: .ollama, model: "llama3.2", isOnThisMac: true),
        history: [CorrectionCandidate] = [],
        autoStore: AutoLearnedStore = AutoLearnedStore(url: nil, starter: [:])
    ) -> FilterTrainingSession {
        FilterTrainingSession(
            destinationProvider: { destination }, chatResolver: { chat }, budgetProvider: { nil },
            candidateProvider: { history }, defaults: defaults, autoStore: autoStore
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
            guard Date() < deadline else { return XCTFail("Timed out waiting for the import") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func requestInstructions() -> [CleanupInstruction] {
        FilterPage.requestInstructions(for: .custom(Work.labID), in: defaults) ?? []
    }

    private func fromFiles(_ instructions: [CleanupInstruction]) -> [CleanupInstruction] {
        instructions.filter { if case .fromFile = $0.source { return true } else { return false } }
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
            trainedRulesProvider: { FilterTrainingStore.activeRules(for: $0, in: defaults) },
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

    private func cardHost(_ session: FilterTrainingSession, target: FilterTrainingTarget? = nil) -> OffscreenHost<AnyView> {
        let card = FilterTrainingCard(target: target ?? labTarget, session: session).padding(20)
        let host = OffscreenHost(AnyView(card), size: CGSize(width: 560, height: 1_600))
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

    /// An approved rule on a built-in filter may ask for digits or words, so
    /// a mode that keeps numbers as spoken loosens its number rule to the
    /// rules below, while a mode that formats numbers keeps its own (careful
    /// review finding builtin-approved-rules-untested).
    func testApprovedRulesOnABuiltInFilterSetItsNumberRule() {
        let rule = CleanupTrainedRule(text: "Write each step result as digits after an equals sign.", file: "Problem set 4.docx")
        let trainedRule = "- Do not introduce numbered-list markers. Write a number as digits or as words only when the preferences or rules below ask for that style, and never change, drop, or add a value; otherwise keep each number in the form the transcript uses."

        let everyday = CleanupPromptBuilder.systemPrompt(filter: .builtIn(.everyday), trained: [rule])
        XCTAssertTrue(everyday.contains(trainedRule), everyday)
        XCTAssertFalse(everyday.contains("- Do not introduce numbered-list markers or convert spoken numbers into digits unless those digits already appear in the transcript."))
        XCTAssertTrue(everyday.contains("Rules for Everyday mode the user approved from their own finished work:\n<<<\n- \(rule.text)\n>>>"), everyday)

        let homework = CleanupPromptBuilder.systemPrompt(filter: .builtIn(.homework), trained: [rule])
        XCTAssertTrue(homework.contains("- Do not introduce numbered-list markers at the start of lines. Write numbers only in the style the mode below describes, and never change, drop, or add a value."), homework)
        XCTAssertFalse(homework.contains(trainedRule))
        XCTAssertTrue(homework.contains("Rules for Homework mode the user approved from their own finished work:\n<<<\n- \(rule.text)\n>>>"), homework)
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

/// The training request through WorkFlow's production Ollama adapter to a
/// real local model. Opt in with TEST_RUNNER_WF_LIVE_OLLAMA_MODEL naming a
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

    func testARealLocalModelProposesUsableRulesFromFinishedWork() async throws {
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
        let chat = Recording(OpenAIChatCleanupService(
            providerID: .ollama, baseURL: "http://localhost:11434", modelID: model, apiKey: nil, timeout: 600
        ))
        let session = FilterTrainingSession(
            destinationProvider: { CleanupProviderDestination(providerID: .ollama, model: model, isOnThisMac: true) },
            chatResolver: { chat }, budgetProvider: { nil }, candidateProvider: { [] }, defaults: defaults, autoStore: AutoLearnedStore(url: nil, starter: [:])
        )
        let target = FilterTrainingTarget(learning: .filter(lab), name: lab.name, written: lab.instructions)

        session.importFiles([url], into: target)
        let deadline = Date().addingTimeInterval(1_500)
        while session.isBusy, Date() < deadline { try await Task.sleep(nanoseconds: 200_000_000) }

        let file = FilterTrainingStore.files(for: target.learning, in: defaults).first
        let rules = file?.proposedRules.map(\.text) ?? []
        if let directory = environment["WF_LIVE_OUT"] {
            let transcript: [String: Any] = [
                "model": model,
                "characters": Self.homework.count,
                "parts": chat.exchanges.map { ["sent_characters": $0.request.messages.map(\.content).joined().count, "reply": $0.reply] },
                "proposed_rules": rules,
                "notices": session.notices[target.key] ?? [],
            ]
            let data = try JSONSerialization.data(withJSONObject: transcript, options: [.prettyPrinted, .sortedKeys])
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("filter-training-real-model.json"))
        }

        XCTAssertFalse(session.isBusy, "The import finished")
        XCTAssertTrue((5_800..<6_400).contains(Self.homework.count), "The work is about 6,000 characters")
        XCTAssertEqual(chat.exchanges.count, 2, "About 6,000 characters go in two parts")
        for exchange in chat.exchanges {
            let part = exchange.request.messages.map(\.content).joined()
                .components(separatedBy: "style evidence only:\n<<<\n")[1].components(separatedBy: "\n>>>")[0]
            XCTAssertNoThrow(try FilterTrainingPrompt.parse(exchange.reply, part: part), "Each reply parses: \(exchange.reply)")
        }
        XCTAssertNil(session.notices[target.key], "No part went unanswered or unusable")
        XCTAssertFalse(rules.isEmpty, "At least one rule is proposed across the parts")
        for rule in rules {
            XCTAssertFalse(FilterTrainingPrompt.copies(rule, from: Self.homework), "\(rule) carries the work's own words")
        }
    }
}
