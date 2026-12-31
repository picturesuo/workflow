import Foundation

/// One thing Auto learned from, kept as counts with no text, so it can be
/// listed on its filter's page and removed.
struct AutoLearnedSource: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// Finished writing dropped on the filter's page.
        case file
        /// Regenerate With in History moved a dictation to this filter.
        case switched
        /// Picked by hand for one dictation while Auto was on.
        case picked
    }

    var id = UUID()
    /// The filter it teaches, by `CleanupFilterSelection.tag`.
    var label: String
    var kind: Kind
    /// The file's name, or the app the dictation went to; nil when unknown.
    var name: String?
    var date: Date
    /// The History dictation it came from, so a second switch of the same
    /// dictation replaces the first.
    var recordingID: UUID?
    var bag: AutoCountBag

    /// A dictation that was switched or picked: its words, app and title words.
    static func dictation(
        _ kind: Kind, label: String, text: String, context: AutoContext?, recordingID: UUID, date: Date = Date()
    ) -> AutoLearnedSource {
        AutoLearnedSource(
            label: label, kind: kind, name: context?.appName, date: date,
            recordingID: recordingID, bag: AutoCountBag(text: text, context: context ?? AutoContext())
        )
    }
}

extension Notification.Name {
    static let autoLearnedChanged = Notification.Name("autoLearnedChanged")
}

/// What Auto learned beyond its starter examples, in one file in
/// Application Support on this Mac. The starter examples ship with the app
/// and are counted at launch, so an update brings its own.
final class AutoLearnedStore: @unchecked Sendable {
    static let shared = AutoLearnedStore(
        url: AutoLearnedStore.defaultURL,
        starter: AutoStarterExamples.load()
    )

    /// Older switches and picks make room past this many sources; files stay
    /// until removed.
    static let maximumSources = 1000

    private let url: URL?
    private let starter: [String: AutoCountBag]
    private let lock = NSLock()
    private var sources: [AutoLearnedSource]
    private var cachedLearner: AutoLearner?

    /// A nil URL keeps everything in memory, as tests do.
    init(url: URL?, starter: [String: AutoCountBag]) {
        self.url = url
        self.starter = starter
        if let url, let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([AutoLearnedSource].self, from: data) {
            sources = saved
        } else {
            sources = []
        }
    }

    static var defaultURL: URL? {
        // Tests run in the app's process under a test identifier of their
        // own; they make their own stores instead of reading this one.
        guard !OpenSuperWhisperApp.isRunningTests, let identifier = Bundle.main.bundleIdentifier else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(identifier, isDirectory: true)
            .appendingPathComponent("auto-learned.json")
    }

    /// The starter examples plus everything learned since, by filter. Summed
    /// again from the sources after each change, so a Remove gives back
    /// exactly the counts from before that source.
    func learner() -> AutoLearner {
        lock.lock()
        defer { lock.unlock() }
        if let cachedLearner { return cachedLearner }
        var bags = starter
        for source in sources { bags[source.label, default: AutoCountBag()].add(source.bag) }
        let learner = AutoLearner(bags: bags)
        cachedLearner = learner
        return learner
    }

    func sources(for label: String) -> [AutoLearnedSource] {
        lock.lock()
        defer { lock.unlock() }
        return sources.filter { $0.label == label }.sorted { $0.date > $1.date }
    }

    /// How many starter examples the filter came with.
    func starterExamples(for label: String) -> Int {
        starter[label]?.examples ?? 0
    }

    /// Adds a source. One from a History dictation replaces any earlier one
    /// from the same dictation; a file replaces one of the same name.
    func add(_ source: AutoLearnedSource) {
        guard !source.bag.isEmpty else { return }
        change { sources in
            sources.removeAll { old in
                if let id = source.recordingID { return old.recordingID == id }
                return source.kind == .file && old.kind == .file && old.label == source.label && old.name == source.name
            }
            sources.append(source)
            while sources.count > Self.maximumSources,
                  let oldest = sources.indices.filter({ sources[$0].kind != .file }).min(by: { sources[$0].date < sources[$1].date }) {
                sources.remove(at: oldest)
            }
        }
    }

    func remove(_ id: UUID) {
        change { $0.removeAll { $0.id == id } }
    }

    /// A deleted filter takes what Auto learned for it along.
    func removeAll(label: String) {
        change { $0.removeAll { $0.label == label } }
    }

    /// Removing finished writing from a filter removes what Auto learned from it.
    func removeFile(named name: String, label: String) {
        change { $0.removeAll { $0.kind == .file && $0.label == label && $0.name == name } }
    }

    private func change(_ update: (inout [AutoLearnedSource]) -> Void) {
        lock.lock()
        let before = sources
        update(&sources)
        let changed = sources != before
        if changed {
            cachedLearner = nil
            save()
        }
        lock.unlock()
        if changed {
            NotificationCenter.default.post(name: .autoLearnedChanged, object: self)
        }
    }

    private func save() {
        guard let url, let data = try? JSONEncoder().encode(sources) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

/// What Auto learned a filter from, in a few words.
enum AutoLearnedSummary {
    static func line(for label: String, store: AutoLearnedStore = .shared) -> String {
        let sources = store.sources(for: label)
        let files = sources.filter { $0.kind == .file }.count
        let dictations = sources.count - files
        let parts = [
            count(store.starterExamples(for: label), "example"),
            count(files, "file"),
            count(dictations, "dictation"),
        ].compactMap { $0 }
        guard !parts.isEmpty else { return "Nothing yet, so Auto never picks it" }
        return ListFormatter.localizedString(byJoining: parts)
    }

    private static func count(_ n: Int, _ noun: String) -> String? {
        n == 0 ? nil : "\(n) \(noun)\(n == 1 ? "" : "s")"
    }
}

/// The made-up examples Auto starts from, 40 for each built-in filter. They
/// were written for WorkFlow by someone who had not read the held-out test
/// set, so that set still measures what Auto does on dictations it never saw.
enum AutoStarterExamples {
    static let resource = "AutoStarterExamples"

    struct Example: Equatable {
        let label: String
        let context: AutoContext
        let text: String
    }

    /// Counts by filter tag; empty if the file is missing.
    static func load(bundle: Bundle = .main) -> [String: AutoCountBag] {
        var bags: [String: AutoCountBag] = [:]
        for example in examples(bundle: bundle) {
            bags[example.label, default: AutoCountBag()].add(AutoCountBag(text: example.text, context: example.context))
        }
        return bags
    }

    static func examples(bundle: Bundle = .main) -> [Example] {
        guard let url = bundle.url(forResource: resource, withExtension: "tsv"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return parse(text)
    }

    /// Columns: filter, bundle ID, app name, window title, text. The math
    /// rows teach the Math & science starter filter.
    static func parse(_ text: String) -> [Example] {
        text.split(separator: "\n").dropFirst().compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 5 else { return nil }
            let label = fields[0] == "math" ? CleanupFilterSelection.custom(CustomCleanupFilterStore.mathStarter.id).tag : fields[0]
            return Example(
                label: label,
                context: AutoContext(app: fields[1], appName: fields[2], titleWords: FilterTriggers.words(fields[3])),
                text: fields[4]
            )
        }
    }
}
