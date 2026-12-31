import Foundation

// Auto's learner: a multinomial naive Bayes over a dictation's words, its
// word pairs, the app it goes to and the words of that app's window title.
// It runs on this Mac from counts alone: every example is kept as a bag of
// counts, never as text, and the model is the sum of the bags.
//
// Its settings were chosen on separate tuning rows, never on the
// held-out set `AutoHeldOutTests` scores: smoothing 0.5, the app worth three
// words, each window-title word worth one and a half, and a switch only at
// 60% sure or more.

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

    let bags: [String: AutoCountBag]
    private let totals: [String: Double]
    private let vocabularySize: Int

    init(bags: [String: AutoCountBag]) {
        self.bags = bags.filter { !$0.value.isEmpty }
        var totals: [String: Double] = [:]
        var vocabulary = Set<String>()
        for (label, bag) in self.bags {
            totals[label] = Double(bag.terms.values.reduce(0, +))
                + Self.appWeight * Double(bag.apps.values.reduce(0, +))
                + Self.titleWeight * Double(bag.titles.values.reduce(0, +))
            vocabulary.formUnion(bag.terms.keys)
            vocabulary.formUnion(bag.apps.keys.map { "app:" + $0 })
            vocabulary.formUnion(bag.titles.keys.map { "title:" + $0 })
        }
        self.totals = totals
        self.vocabularySize = vocabulary.count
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

        let documents = labels.reduce(0.0) { $0 + Double(bags[$1]!.examples) }
        let v = Double(vocabularySize) + 1
        // Long dictations make naive Bayes overconfident; scaling by length
        // keeps one percentage meaning the same for 10 words or 80.
        let scale = 1.0 / max(1.0, Double(featureCount).squareRoot() / 2)
        func logLikelihoods(_ label: String) -> [(feature: Feature, value: Double)] {
            let bag = bags[label]!
            let denominator = totals[label]! + Self.smoothing * v
            func p(_ count: Int?) -> Double { log((Double(count ?? 0) + Self.smoothing) / denominator) }
            var values = termCounts.map { (Feature.term($0.key), Double($0.value) * p(bag.terms[$0.key])) }
            if let app = context.app {
                values.append((.app, Self.appWeight * p(bag.apps[app])))
            }
            for word in context.titleWords {
                values.append((.title(word), Self.titleWeight * p(bag.titles[word])))
            }
            return values
        }
        let scored: [(label: String, score: Double, parts: [(feature: Feature, value: Double)])] = labels.map { label in
            let parts = logLikelihoods(label)
            let prior = log((Double(bags[label]!.examples) + 1) / (documents + Double(labels.count)))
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
                .sorted { $0.lead != $1.lead ? $0.lead > $1.lead : $0.name < $1.name }
                .prefix(Self.shownCues)
                .map(\.name)
        }
        return AutoGuess(label: best.label, probability: probability, cues: cues)
    }

    private enum Feature: Hashable {
        case term(String)
        case app
        case title(String)

        /// What the person reads; word pairs and everyday words are left
        /// out, since they explain nothing on their own.
        func cue(_ context: AutoContext) -> String? {
            switch self {
            case .term(let term):
                guard !term.contains(" "), !FilterTriggers.commonWords.contains(term) else { return nil }
                return term
            case .app:
                return context.appName ?? context.app
            case .title(let word):
                return FilterTriggers.commonWords.contains(word) ? nil : word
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
