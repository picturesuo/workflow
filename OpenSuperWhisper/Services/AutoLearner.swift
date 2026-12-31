import Foundation

// Auto's learner: a multinomial naive Bayes over a dictation's words, its
// word pairs, the app it goes to and the words of that app's window title.
// It runs on this Mac from counts alone: every example is kept as a bag of
// counts, never as text, and the model is the sum of the bags.
//
// Its settings were chosen on separate tuning rows, never on the
// held-out set `AutoHeldOutTests` scores: smoothing 0.5, the app worth three
// words, each window-title word worth one and a half, a switch only at 60%
// sure or more, and `learnedWordLimit` below.

/// Where a dictation goes, as the learner reads it.
struct AutoContext: Codable, Equatable, Hashable, Sendable {
    /// The app's bundle identifier, lowercased; nil when unknown.
    var app: String?
    /// The app's name, for the cues shown to the person.
    var appName: String?
    /// The window title's words, once each, in title order.
    var titleWords: [String]

    init(app: String? = nil, appName: String? = nil, titleWords: [String] = []) {
        self.app = app.map { $0.lowercased() }.flatMap { $0.isEmpty ? nil : $0 }
        self.appName = appName.flatMap { $0.isEmpty ? nil : $0 }
        var seen = Set<String>()
        self.titleWords = titleWords.filter { seen.insert($0).inserted }
    }

    init(_ context: DictationContext?) {
        self.init(
            app: context?.bundleID,
            appName: context?.appName,
            titleWords: FilterTriggers.words(context?.windowTitle ?? "")
        )
    }

    var isEmpty: Bool { app == nil && titleWords.isEmpty }

    // Saved without the title words: History keeps where a dictation went,
    // and its title words stay in memory until WorkFlow quits. They are saved
    // only as counts, when the dictation is switched or picked by hand.
    private enum CodingKeys: String, CodingKey { case app, appName }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            app: try container.decodeIfPresent(String.self, forKey: .app),
            appName: try container.decodeIfPresent(String.self, forKey: .appName)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(app, forKey: .app)
        try container.encodeIfPresent(appName, forKey: .appName)
    }

    func withTitleWords(_ words: [String]) -> AutoContext {
        AutoContext(app: app, appName: appName, titleWords: words)
    }
}

/// One example, or many summed: how often each feature occurred.
struct AutoCountBag: Codable, Equatable, Sendable {
    var examples = 0
    /// Words and word pairs ("unit test").
    var terms: [String: Int] = [:]
    var apps: [String: Int] = [:]
    var titles: [String: Int] = [:]

    init() {}

    /// One dictation's words and where it went.
    init(text: String, context: AutoContext) {
        examples = 1
        for term in AutoLearner.terms(text) { terms[term, default: 0] += 1 }
        if let app = context.app { apps[app] = 1 }
        for word in context.titleWords { titles[word, default: 0] += 1 }
    }

    /// Finished writing: each sentence is one example with no app, as a
    /// dictation of that sentence would be.
    init(finishedText text: String) {
        for sentence in AutoLearner.sentences(text) {
            add(AutoCountBag(text: sentence, context: AutoContext()))
        }
    }

    var isEmpty: Bool { examples == 0 }

    mutating func add(_ other: AutoCountBag) {
        examples += other.examples
        terms.merge(other.terms, uniquingKeysWith: +)
        apps.merge(other.apps, uniquingKeysWith: +)
        titles.merge(other.titles, uniquingKeysWith: +)
    }
}

/// What the learner makes of one dictation.
struct AutoGuess: Equatable, Sendable {
    /// The most likely filter, by `CleanupFilterSelection.tag`.
    let label: String
    /// How sure, from 0 to 1, among the filters it knows.
    let probability: Double
    /// What counted most for it over the runner-up, strongest first.
    let cues: [String]

    var percent: Int { Int((probability * 100).rounded(.down)) }
    var isSure: Bool { probability >= AutoLearner.threshold }
}

/// The learner's counts by filter, ready to score.
struct AutoLearner: Sendable {
    static let smoothing = 0.5
    static let appWeight = 3.0
    static let titleWeight = 1.5
    /// The share Auto needs before it switches away from When unsure.
    static let threshold = 0.6
    static var thresholdPercent: Int { Int((threshold * 100).rounded()) }
    static let shownCues = 3

    /// The most examples a filter's share of guesses is counted from, the
    /// starter's own 40, so a long file cannot make one filter the guess
    /// for everything.
    static let priorExamples = 40

    /// What finished files taught a filter counts for at most this many
    /// times the words of its starter examples, so a long file adds to what
    /// the starter taught instead of drowning it out. Switches and picks are
    /// not held to it: each must count in full for the same words and app to
    /// pick that filter again, whatever files came first. Chosen on the 50 tuning rows with
    /// the long writing test fixture taught as Writing: fewest wrong, then
    /// most right, of 0.5, 1, 2, 3, 5, 8, 13 and no limit. No limit left 35
    /// of the 50 right and 6 wrong; 0.5, 40 right and 1 wrong.
    static let learnedWordLimit = 0.5

    /// The starter and what was learned, summed.
    let bags: [String: AutoCountBag]
    private let weightedTerms: [String: [String: Double]]
    private let termTotals: [String: Double]
    private let appTotals: [String: Double]
    private let titleTotals: [String: Double]
    private let termVocabulary: Int
    private let appVocabulary: Int
    private let titleVocabulary: Int

    init(bags: [String: AutoCountBag]) {
        self.init(starter: bags, dictations: [:], files: [:])
    }

    /// `dictations`: what switches and picks taught, each counted in full.
    /// `files`: what finished files taught, held to `learnedWordLimit`.
    init(
        starter: [String: AutoCountBag], dictations: [String: AutoCountBag], files: [String: AutoCountBag],
        learnedWordLimit: Double = Self.learnedWordLimit
    ) {
        var summed = starter
        for (label, bag) in dictations { summed[label, default: AutoCountBag()].add(bag) }
        for (label, bag) in files { summed[label, default: AutoCountBag()].add(bag) }
        bags = summed.filter { !$0.value.isEmpty }
        func total(_ counts: [String: Int]) -> Double { Double(counts.values.reduce(0, +)) }
        var terms: [String: [String: Double]] = [:]
        for label in bags.keys {
            let starterWords = total(starter[label]?.terms ?? [:])
            let fileWords = total(files[label]?.terms ?? [:])
            let scale = starterWords > 0 && fileWords > learnedWordLimit * starterWords
                ? learnedWordLimit * starterWords / fileWords : 1
            var counts: [String: Double] = [:]
            for (term, count) in starter[label]?.terms ?? [:] { counts[term, default: 0] += Double(count) }
            for (term, count) in dictations[label]?.terms ?? [:] { counts[term, default: 0] += Double(count) }
            for (term, count) in files[label]?.terms ?? [:] { counts[term, default: 0] += Double(count) * scale }
            terms[label] = counts
        }
        weightedTerms = terms
        // Words, apps and title words each have their own share, so a file,
        // which has words but no app, never makes the apps that filter was
        // used in count for less.
        termTotals = terms.mapValues { $0.values.reduce(0, +) }
        appTotals = bags.mapValues { total($0.apps) }
        titleTotals = bags.mapValues { total($0.titles) }
        termVocabulary = Set(bags.values.flatMap(\.terms.keys)).count
        appVocabulary = Set(bags.values.flatMap(\.apps.keys)).count
        titleVocabulary = Set(bags.values.flatMap(\.titles.keys)).count
    }

    /// The filters it can pick: those with at least one example.
    var labels: Set<String> { Set(bags.keys) }

    /// The best of `labels` that have examples, or nil when none has. A
    /// filter with no example is never guessed.
    func guess(_ text: String, context: AutoContext, among allowed: Set<String>) -> AutoGuess? {
        let labels = bags.keys.filter(allowed.contains).sorted()
        guard !labels.isEmpty else { return nil }
        let terms = Self.terms(text)
        var termCounts: [String: Int] = [:]
        for term in terms { termCounts[term, default: 0] += 1 }
        let featureCount = terms.count + (context.app == nil ? 0 : 1) + context.titleWords.count

        func priorExamples(_ label: String) -> Double { Double(min(bags[label]!.examples, Self.priorExamples)) }
        let documents = labels.reduce(0.0) { $0 + priorExamples($1) }
        // Long dictations make naive Bayes overconfident; scaling by length
        // keeps one percentage meaning the same for 10 words or 80.
        let scale = 1.0 / max(1.0, Double(featureCount).squareRoot() / 2)
        func logLikelihoods(_ label: String) -> [(feature: Feature, value: Double)] {
            let bag = bags[label]!
            func p(_ count: Double?, total: Double, vocabulary: Int) -> Double {
                log(((count ?? 0) + Self.smoothing) / (total + Self.smoothing * Double(vocabulary + 1)))
            }
            func p(_ count: Int?, total: Double, vocabulary: Int) -> Double {
                p(count.map(Double.init), total: total, vocabulary: vocabulary)
            }
            var values = termCounts.map { term, count in
                (Feature.term(term), Double(count) * p(weightedTerms[label]?[term], total: termTotals[label]!, vocabulary: termVocabulary))
            }
            if let app = context.app {
                values.append((.app, Self.appWeight * p(bag.apps[app], total: appTotals[label]!, vocabulary: appVocabulary)))
            }
            for word in context.titleWords {
                values.append((.title(word), Self.titleWeight * p(bag.titles[word], total: titleTotals[label]!, vocabulary: titleVocabulary)))
            }
            return values
        }
        let scored: [(label: String, score: Double, parts: [(feature: Feature, value: Double)])] = labels.map { label in
            let parts = logLikelihoods(label)
            let prior = log((priorExamples(label) + 1) / (documents + Double(labels.count)))
            return (label, (prior + parts.reduce(0) { $0 + $1.value }) * scale, parts)
        }.sorted { $0.score != $1.score ? $0.score > $1.score : $0.label < $1.label }

        let best = scored[0]
        let total = scored.reduce(0.0) { $0 + exp($1.score - best.score) }
        let probability = 1 / total
        var cues: [String] = []
        if scored.count > 1 {
            let runnerUp = Dictionary(scored[1].parts.map { ($0.feature, $0.value) }, uniquingKeysWith: { first, _ in first })
            cues = best.parts
                .compactMap { part -> (name: String, lead: Double)? in
                    guard let name = part.feature.cue(context), let other = runnerUp[part.feature] else { return nil }
                    let lead = part.value - other
                    return lead > 0 ? (name, lead) : nil
                }
                .reduce(into: [String: Double]()) { $0[$1.name] = max($0[$1.name] ?? 0, $1.lead) }
                .map { (name: $0.key, lead: $0.value) }
                .sorted { $0.lead != $1.lead ? $0.lead > $1.lead : $0.name < $1.name }
                .prefix(Self.shownCues)
                .map(\.name)
        }
        return AutoGuess(label: best.label, probability: probability, cues: cues)
    }

    private enum Feature: Hashable {
        static let windowTitleCue = "window title"

        case term(String)
        case app
        case title(String)

        /// What the person reads; word pairs and everyday words are left
        /// out, since they explain nothing on their own. Title words show as
        /// "window title", never the words: the cues are saved in History,
        /// and title words are saved only when the person switches or picks.
        func cue(_ context: AutoContext) -> String? {
            switch self {
            case .term(let term):
                guard !term.contains(" "), !FilterTriggers.commonWords.contains(term) else { return nil }
                return term
            case .app:
                return context.appName ?? context.app
            case .title(let word):
                return FilterTriggers.commonWords.contains(word) ? nil : Self.windowTitleCue
            }
        }
    }

    /// A dictation's words, then each pair of neighbouring words.
    static func terms(_ text: String) -> [String] {
        let words = FilterTriggers.words(text)
        guard words.count > 1 else { return words }
        return words + (0..<(words.count - 1)).map { words[$0] + " " + words[$0 + 1] }
    }

    /// Finished writing split into sentences, each short enough to read
    /// like one dictation.
    static func sentences(_ text: String) -> [String] {
        var result: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: [.bySentences, .localized]) { sentence, _, _, _ in
            guard let sentence else { return }
            let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            if FilterTriggers.words(trimmed).count >= minimumSentenceWords { result.append(trimmed) }
        }
        return result
    }

    /// Headings and list fragments teach little and outnumber sentences.
    static let minimumSentenceWords = 4
}
