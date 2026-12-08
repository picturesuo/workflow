import AVFoundation
import CoreAudio
import FluidAudio
import GRDB
import XCTest
@testable import OpenSuperWhisper

/// Opt-in benchmark for the stop-tail decision (the plan's faster-stop part:
/// no last-word loss, and stop-to-text measured before and after). It skips
/// unless `WF_BENCH_CORPUS` names a folder of 16 kHz WAV files, and uses the
/// cached Parakeet v3 model and the bundled Silero detector. No microphone,
/// playback, provider, pasteboard or keystroke is used.
///
/// The timing test also compiles against the default branch, with
/// `-D WF_BEFORE`, so its "before" rows come from the code as it was there.
@MainActor
final class StopTailBenchmarkTests: XCTestCase {
    private var corpus: URL!
    private var outFolder: URL!
    private var label = "run"

    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["WF_BENCH_CORPUS"] else { throw XCTSkip("Set TEST_RUNNER_WF_BENCH_CORPUS") }
        corpus = URL(fileURLWithPath: path)
        outFolder = URL(fileURLWithPath: environment["WF_BENCH_OUT"] ?? path)
        label = environment["WF_BENCH_LABEL"] ?? "run"
    }

    /// The WAV files in `folder`, which must number `WF_BENCH_EXPECT_FIXTURES`,
    /// so a missing or emptied corpus fails instead of passing on nothing.
    private func fixtures(in folder: URL) throws -> [URL] {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let expected = try XCTUnwrap(Int(ProcessInfo.processInfo.environment["WF_BENCH_EXPECT_FIXTURES"] ?? ""),
                                     "Set TEST_RUNNER_WF_BENCH_EXPECT_FIXTURES to the corpus's WAV count")
        XCTAssertEqual(files.count, expected, "WAV files in \(folder.lastPathComponent)")
        return files
    }

    private func engine() async throws -> FluidAudioEngine {
        let modelDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models/parakeet-tdt-0.6b-v3")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: modelDirectory.path), "Cached Parakeet v3 is required")
        AppPreferences.shared.selectedEngine = "fluidaudio"
        AppPreferences.shared.fluidAudioModelVersion = "v3"
        AppPreferences.shared.whisperLanguage = "en"
        let engine = FluidAudioEngine()
        try await engine.initialize()
        return engine
    }

    private func output(_ name: String) throws -> FileHandle {
        let url = outFolder.appendingPathComponent("\(name)-\(label).jsonl")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        handle.seekToEndOfFile()
        return handle
    }

    private static func write<T: Encodable>(_ row: T, to handle: FileHandle) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(row)
        data.append(0x0A)
        handle.write(data)
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// The file as 16 kHz mono samples, decoded as recognition decodes it.
    static func load(_ url: URL) async throws -> [Float] {
        let samples = try await WhisperEngine().convertAudioToPCM(fileURL: url)
        return try XCTUnwrap(samples)
    }

    /// Words as the scorer compares them: lowercase letters, digits and
    /// apostrophes, with a whole number spelled out, because the recognizer
    /// writes "4" or "four" for the same audio depending on what follows it,
    /// with either ending (held-out run: the tail wrote digits in two noise
    /// arms and words in the third). Ordinals such as '16th' stay as written.
    static func words(_ text: String) -> [String] {
        text.lowercased()
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }
            .flatMap { token -> [String] in
                guard let number = Int(token), token.allSatisfy(\.isASCII), token == String(number) else { return [String(token)] }
                return spelled(number) ?? [String(token)]
            }
    }

    /// Up to 999,999 in words, as a speaker says it: 2024 is "two thousand
    /// twenty four", with no "and". Larger numbers stay as digits.
    private static func spelled(_ number: Int) -> [String]? {
        let ones = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
                    "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen"]
        let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]
        func below1000(_ n: Int) -> [String] {
            var out: [String] = []
            if n >= 100 { out += [ones[n / 100], "hundred"] }
            let rest = n % 100
            if rest >= 20 { out.append(tens[rest / 10]); if rest % 10 > 0 { out.append(ones[rest % 10]) } }
            else if rest > 0 || out.isEmpty { out.append(ones[rest]) }
            return out
        }
        guard (0..<1_000_000).contains(number) else { return nil }
        if number < 1000 { return below1000(number) }
        let rest = number % 1000
        return below1000(number / 1000) + ["thousand"] + (rest > 0 ? below1000(rest) : [])
    }

    /// Stretches of speech in the whole file, joining gaps under 0.25 s, as
    /// the phrases a speaker would release the key after.
    private static func phrases(in file: URL) async throws -> [SpeechInterval] {
        let detection = try await SileroSpeechDetector().detectSpeech(in: file)
        var merged: [SpeechInterval] = []
        for interval in detection.intervals.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, interval.start - last.end < 0.25 {
                merged[merged.count - 1] = SpeechInterval(start: last.start, end: max(last.end, interval.end))
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    /// One utterance of a gapped dictation, as its builder recorded it in
    /// `utterances.json` (`Scripts/dictation-benchmark/make-librispeech-long.py`,
    /// `join-gapped.py`): its reference text and where its audio starts and
    /// ends, in seconds. The record, not the audio, marks the utterances:
    /// LibriSpeech's own recordings hold runs of exact zeros as long as the
    /// builder's gaps (0.43 s inside an utterance of libri-120s-260), and the
    /// speech detector is what the benchmark tests.
    struct RecordedUtterance: Decodable {
        let text: String
        let start: Double
        let end: Double
    }

    private static func writeWAV(_ samples: ArraySlice<Float>, to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM), AVSampleRateKey: 16_000.0, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(max(samples.count, 1)))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { buffer.floatChannelData![0].update(from: base, count: samples.count) }
        }
        try file.write(from: buffer)
    }

#if !WF_BEFORE
    // MARK: Last words

    private struct ReleaseRow: Encodable {
        let fixture: String
        /// clean; quiet-noise: the same file with steady noise 30 dB below
        /// its speech; edge-noise: 25 dB below, the noisiest room in which
        /// the detector still decides; noise: 10 dB below, a room noisy
        /// enough that the decision keeps the tail.
        let arm: String
        /// finished: after a phrase, nothing said again before the tail ends;
        /// onset: as the next phrase begins; speaking: inside an utterance,
        /// marked from the corpus's construction, not by the detector.
        let kind: String
        let release: Double
        let verdict: String
        /// Recognized with the 250 ms tail, as before this change, and cut
        /// where the decision's audio ended.
        let tailText: String
        let skipText: String
        /// The edge measures from `edge(clean:arm:endingAt:room:)`.
        let edgeRiseDecibels: Float
        let edgeOverRoomDecibels: Float
        let edgeOverNoiseDecibels: Float
        /// Speech the decision saw that it had to keep: a skip here is a cut word.
        let cutWord: Bool
        /// Words of the earlier reference utterances: those that ended, room
        /// tone and all, before the decision's audio, other than the one a
        /// finished release ends. Both cuts hold their audio whole; -1 when
        /// the file has none.
        let referenceWords: Int
        let skipErrors: Int
        let tailErrors: Int
        /// Words of the reference utterance a finished release ends, whose
        /// speech ends at the phrase before the release; -1 for other kinds
        /// and files without references.
        let sentenceWords: Int
        let sentenceSkipErrors: Int
        let sentenceTailErrors: Int
        /// The sentence's last words each text leaves out, as in
        /// `sentenceErrors(_:within:)`.
        let sentenceSkipLost: Int
        let sentenceTailLost: Int
    }

    /// The least speech a skip may not pass over, judged on the clean file
    /// in the last 20 ms the decision saw: that frame at least
    /// `cutRiseDecibels` above the pause before it or above the file's room,
    /// and at least `audibleOverNoiseDecibels` above the noise the arm added
    /// there. That is a word already sounding when the decision's audio
    /// ended, in any kind of release; at every cut on the public set the
    /// word keeps rising through that frame into the release. The room
    /// counts a word that follows another without a pause: on the public
    /// LibriSpeech set, "so" seen at libri-060s-1188 59.37 s rises 8.2 dB
    /// over the end of "ponds" before it but stands 11 dB over the room.
    /// Only the last frame counts because a breath before a phrase can
    /// stand as loud and then fall back: libri-120s-8555 at 110.75 s has a
    /// breath 11 dB over the room 40 ms before the decision's audio ends,
    /// 6 dB in the last 20 ms, and the voiced word starts after the release.
    /// A pause or breath can still stand more than 10 dB over the room in
    /// the last frame (libri-120s-8555 at 105.92 s: 12.5 dB, with the voiced
    /// word starting 150 ms after the edge); it counts only where the rule
    /// skipped and it stands 3 dB above the arm's noise, and the proof read
    /// checks every cut row against the audio. A word's start under the
    /// room's noise is not heard by the decision or the recognizer: on the
    /// public LibriSpeech set, libri-060s-1284 at 25.06 s shows 20 ms of a
    /// word 4.8 dB above the 30 dB arm's noise, which must keep, and 0.4 dB
    /// under the 25 dB arm's, which may skip.
    private static let cutRiseDecibels: Float = 10
    private static let audibleOverNoiseDecibels: Float = 3

    /// How far the clean file's last 20 ms frame before `end` stands above
    /// the pause before it, and above the noise the arm added in that frame.
    /// The pause is the median of the 13 frames before the last two,
    /// leaving out digital silence, which a gapped dictation puts between
    /// utterances and no room has; with fewer than three such frames it is
    /// `room`. Values are floored at 1e-10, so JSON can hold them.
    private static func edge(clean: [Float], arm: [Float], endingAt end: Int, room: Float) -> (rise: Float, overRoom: Float, overNoise: Float) {
        let frame = 320
        func energy(_ samples: [Float], _ start: Int, _ noise: Bool) -> Float {
            (start..<(start + frame)).reduce(Float(0)) { sum, index in
                let value = noise ? arm[index] - clean[index] : samples[index]
                return sum + value * value
            } / Float(frame)
        }
        let starts = stride(from: end - frame, through: max(0, end - 15 * frame), by: -frame).map { $0 }
        guard starts.count >= 3 else { return (.greatestFiniteMagnitude, .greatestFiniteMagnitude, .greatestFiniteMagnitude) }
        let edgeStart = starts[0]
        let speech = max(energy(clean, edgeStart, false), 1e-10)
        let pause = starts.dropFirst(2).map { energy(clean, $0, false) }.filter { $0 > 0 }.sorted()
        let level = max(pause.count >= 3 ? pause[pause.count / 2] : room, 1e-10)
        return (10 * log10f(speech / level), 10 * log10f(speech / max(room, 1e-10)),
                10 * log10f(speech / max(energy(arm, edgeStart, true), 1e-10)))
    }

    /// The quietest tenth of the file's 20 ms frames that are not digital silence.
    private static func roomLevel(_ samples: [Float]) -> Float {
        let energies = stride(from: 0, to: samples.count - 319, by: 320).map { start in
            samples[start..<(start + 320)].reduce(Float(0)) { $0 + $1 * $1 } / 320
        }.filter { $0 > 0 }.sorted()
        return energies.isEmpty ? 1e-10 : energies[energies.count / 10]
    }

    /// Word errors of `hypothesis` against `reference`: the edit distance of
    /// whichever prefix of the hypothesis matches it best, so words after the
    /// reference ends, which only one cut may hold, cost nothing.
    static func errors(_ hypothesis: [String], against reference: [String]) -> Int {
        var previous = Array(0...reference.count)
        var best = previous[reference.count]
        for word in hypothesis {
            var current = [previous[0] + 1]
            for (index, expected) in reference.enumerated() {
                current.append(min(previous[index + 1] + 1, current[index] + 1, previous[index] + (word == expected ? 0 : 1)))
            }
            previous = current
            best = min(best, current[reference.count])
        }
        return best
    }

    /// Word errors of `reference` against the stretch of `hypothesis` that
    /// matches it best, so the words before and after it, which hold other
    /// utterances, cost nothing; and how many of the reference's last words
    /// that best match leaves out. A word read another way at the end
    /// ('16th' for 'sixteenth') counts as an error, not a lost word: of the
    /// alignments that cost the least, the one leaving out the fewest is
    /// taken.
    static func sentenceErrors(_ hypothesis: [String], within reference: [String]) -> (errors: Int, lost: Int) {
        let count = reference.count
        var previous = Array(0...count)
        // The least cost of matching each prefix of the reference against a
        // stretch of the hypothesis whose last word stands for the prefix's
        // last word, matched or read another way; the empty prefix costs 0.
        var aligned = [0] + Array(repeating: Int.max / 2, count: count)
        for word in hypothesis {
            var current = [0]
            for (index, expected) in reference.enumerated() {
                let diagonal = previous[index] + (word == expected ? 0 : 1)
                aligned[index + 1] = min(aligned[index + 1], diagonal)
                current.append(min(previous[index + 1] + 1, current[index] + 1, diagonal))
            }
            previous = current
        }
        // Every best match ends on an aligned word followed by the reference
        // words it leaves out; words read after it are free.
        let costs = (0...count).map { aligned[count - $0] + $0 }
        let errors = costs.min() ?? 0
        return (errors, costs.firstIndex(of: errors) ?? 0)
    }

    /// A finished skip's two texts scored on the sentence the stop ends.
    struct SentenceGate {
        let skip: (errors: Int, lost: Int)
        let tail: (errors: Int, lost: Int)
        /// The skip leaves out more of the sentence's last words than the
        /// tail delivers.
        var lostEnding: Bool { skip.lost > tail.lost }
        /// The skip reads two or more of the sentence's words worse; one word
        /// read another way ('Mainhal', '16th') is printed, not failed.
        var worseByTwo: Bool { skip.errors - tail.errors >= 2 }
        var fails: Bool { lostEnding || worseByTwo }
    }

    static func sentenceGate(skip: [String], tail: [String], sentence: [String]) -> SentenceGate {
        SentenceGate(skip: sentenceErrors(skip, within: sentence), tail: sentenceErrors(tail, within: sentence))
    }

    /// Releases the key at offsets around every phrase end and next-phrase
    /// start, and inside each gapped dictation's utterances where
    /// `WF_BENCH_REFS` places them, on each file as recorded and with steady
    /// noise at three levels. The decision sees the audio up to 479 samples
    /// before each release, just inside the 30 ms the rule lets go unseen.
    /// Each skip fails as a cut word when the clean file shows speech the
    /// decision saw (`cutRiseDecibels`). Each skip is also recognized from
    /// the start of the recording through the production transcription path
    /// twice: cut where the decision's audio ended and followed by its last
    /// 250 ms repeated, as the recorder ends it, and with the 250 ms tail.
    /// Where `WF_BENCH_REFS` gives a gapped dictation's utterance texts, a
    /// finished release's two texts are scored on the utterance it ends, and
    /// a skip fails there if it leaves out more of the ending than its tail
    /// or reads two or more words worse. A single word read another way
    /// ('Mainhal' for 'Mainhall', '16th' for 'sixteenth' on the public set)
    /// is printed, not failed. Earlier utterances, and releases in a pause
    /// before more speech, are scored and printed but not gated: their audio
    /// is the same in both cuts, and the recognizer
    /// reads it differently with what follows, in both directions and
    /// between tails alone ('to day' and 'today', 'colourists' and
    /// 'colorists' on the public set). Whole numbers are spelled out before
    /// scoring, so '10' and 'ten' count as the same word.
    func testSkippedTailsKeepEveryLastWord() async throws {
        let endOffsets = [-0.1, 0, 0.1, 0.2, 0.35]
        let onsetOffsets = [-0.1, 0, 0.1]
        let tail = AudioRecorder.stopTailDuration
        let rate = 16_000.0
        let unseenSamples = Int((StopTailRule.maximumUnwrittenSeconds * rate).rounded()) - 1
        let service = TranscriptionService(engine: try await engine())
        let decider = SileroStopTailDecider()
        let handle = try output("stoptail")
        defer { try? handle.close() }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowStopTail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        func recognize(_ samples: ArraySlice<Float>) async throws -> String {
            let url = scratch.appendingPathComponent(UUID().uuidString + ".wav")
            try Self.writeWAV(samples, to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            return try await service.transcribeAudio(url: url, settings: Settings())
        }

        struct Count {
            var releases = 0, skips = 0, cutWords = 0, unwritten = 0, judged = 0
            var skipErrors = 0, tailErrors = 0, skipWorse = 0, skipBetter = 0
            var sentences = 0, sentenceSkipErrors = 0, sentenceTailErrors = 0
            var lostEndings = 0, worseByTwo = 0
            mutating func add(_ other: Count) {
                releases += other.releases; skips += other.skips; cutWords += other.cutWords; unwritten += other.unwritten
                judged += other.judged; skipErrors += other.skipErrors; tailErrors += other.tailErrors
                skipWorse += other.skipWorse; skipBetter += other.skipBetter
                sentences += other.sentences; sentenceSkipErrors += other.sentenceSkipErrors
                sentenceTailErrors += other.sentenceTailErrors
                lostEndings += other.lostEndings; worseByTwo += other.worseByTwo
            }
            var line: String {
                "releases=\(releases) skips=\(skips) cutWords=\(cutWords) unwritten=\(unwritten) judged=\(judged) skipErrors=\(skipErrors) tailErrors=\(tailErrors) skipWorse=\(skipWorse) skipBetter=\(skipBetter) sentences=\(sentences) sentenceSkipErrors=\(sentenceSkipErrors) sentenceTailErrors=\(sentenceTailErrors) lostEndings=\(lostEndings) worseByTwo=\(worseByTwo)"
            }
        }
        // A shard runs some arms of some files, so a run too long for one
        // machine can be split; `check-stoptail.py` then judges coverage and
        // accuracy over all shards' rows, while every cut word and unwritten
        // keep still fails the shard.
        let environment = ProcessInfo.processInfo.environment
        let armNames = environment["WF_BENCH_ARMS"].map { $0.split(separator: ",").map(String.init) }
        let arms = Self.noiseArms.filter { armNames?.contains($0.0) ?? true }
        XCTAssertEqual(arms.count, armNames?.count ?? Self.noiseArms.count, "Every named arm exists")
        let shard = environment["WF_BENCH_SHARD"] == "1"
        let references = try environment["WF_BENCH_REFS"].map {
            try JSONDecoder().decode([String: [RecordedUtterance]].self, from: Data(contentsOf: URL(fileURLWithPath: $0)))
        }

        var counts: [String: Count] = [:]
        var notable: [String] = []
        for file in try fixtures(in: corpus) {
            let name = file.deletingPathExtension().lastPathComponent
            let clean = try await Self.load(file)
            let duration = Double(clean.count) / rate
            let room = Self.roomLevel(clean)
            // Marks come from the clean file, so the noise arms are judged
            // against the same phrases.
            let phrases = try await Self.phrases(in: file)
            // A finished point carries the end of the phrase it follows.
            var points: [(kind: String, release: Double, ends: Double?)] = []
            for (index, phrase) in phrases.enumerated() {
                let next = index + 1 < phrases.count ? phrases[index + 1].start : .infinity
                for offset in endOffsets {
                    let release = phrase.end + offset
                    guard release + tail <= duration, next > release + tail else { continue }
                    points.append(("finished", release, phrase.end))
                }
                if next.isFinite {
                    for offset in onsetOffsets where next + offset + tail <= duration {
                        points.append(("onset", next + offset, nil))
                    }
                }
            }
            let recorded = references?[name] ?? []
            let utterances = recorded.map { SpeechInterval(start: $0.start, end: $0.end) }
            for utterance in utterances {
                for share in [0.3, 0.5, 0.7] {
                    points.append(("speaking", utterance.start + share * (utterance.end - utterance.start), nil))
                }
            }
            let texts = recorded.isEmpty ? nil : recorded.map(\.text)
            for (arm, speechToNoise, _) in arms {
                let samples = speechToNoise.map { StopTailNoise.mix(clean, speechToNoiseDecibels: $0) } ?? clean
                var fileCounts: [String: Count] = [:]
                for point in points {
                    // Whole samples: 479 unseen, 62 µs inside the 30 ms limit,
                    // so rounding never pushes a release over it.
                    let released = Int((point.release * rate).rounded())
                    let seen = released - unseenSamples
                    let start = max(0, seen - Int(StopTailRule.analyzedSeconds * rate))
                    let audio = StopTailAudio(samples: Array(samples[start..<seen]), totalSeconds: Double(seen) / rate,
                                              releaseSeconds: Double(released) / rate)
                    let verdict = await decider.verdict(for: audio)
                    var count = Count(releases: 1)
                    if verdict == .keep(.unwritten) { count.unwritten = 1 }
                    var row = ReleaseRow(fixture: name, arm: arm, kind: point.kind, release: point.release, verdict: verdict.code,
                                         tailText: "", skipText: "", edgeRiseDecibels: 0, edgeOverRoomDecibels: 0, edgeOverNoiseDecibels: 0,
                                         cutWord: false, referenceWords: -1, skipErrors: 0, tailErrors: 0,
                                         sentenceWords: -1, sentenceSkipErrors: 0, sentenceTailErrors: 0,
                                         sentenceSkipLost: 0, sentenceTailLost: 0)
                    if verdict == .skip {
                        count.skips = 1
                        let edge = Self.edge(clean: clean, arm: samples, endingAt: seen, room: room)
                        let cut = max(edge.rise, edge.overRoom) >= Self.cutRiseDecibels
                            && edge.overNoise >= Self.audibleOverNoiseDecibels
                        if cut { count.cutWords = 1 }
                        let tailText = try await recognize(samples[0..<min(samples.count, released + Int(tail * rate))])
                        // As the recorder ends a skipped recording: the
                        // tail's length of the audio the decision judged,
                        // repeated.
                        let skipText = try await recognize(ArraySlice(Array(samples[0..<seen]) + audio.samples.suffix(Int(tail * rate))))
                        // The utterance a finished release ends is the one
                        // holding the phrase it follows; its room tone may run
                        // past the release.
                        let ended = point.ends.flatMap { end in utterances.lastIndex { $0.start <= end } }
                        var reference: [String]?
                        var sentence: [String]?
                        if let texts {
                            reference = zip(utterances, texts).enumerated()
                                .filter { $0.offset != ended && $0.element.0.end * rate <= Double(seen) }
                                .flatMap { Self.words($0.element.1) }
                            sentence = ended.map { Self.words(texts[$0]) }
                        }
                        let skipErrors = reference.map { Self.errors(Self.words(skipText), against: $0) } ?? 0
                        let tailErrors = reference.map { Self.errors(Self.words(tailText), against: $0) } ?? 0
                        let gate = Self.sentenceGate(skip: Self.words(skipText), tail: Self.words(tailText), sentence: sentence ?? [])
                        let skipSentence = gate.skip, tailSentence = gate.tail
                        let sentenceSkipErrors = skipSentence.errors, sentenceTailErrors = tailSentence.errors
                        let lostEnding = gate.lostEnding, worseByTwo = gate.worseByTwo
                        if reference != nil {
                            count.judged = 1
                            count.skipErrors = skipErrors
                            count.tailErrors = tailErrors
                            count.skipWorse = skipErrors > tailErrors ? 1 : 0
                            count.skipBetter = skipErrors < tailErrors ? 1 : 0
                        }
                        if sentence != nil {
                            count.sentences = 1
                            count.sentenceSkipErrors = sentenceSkipErrors
                            count.sentenceTailErrors = sentenceTailErrors
                            count.lostEndings = lostEnding ? 1 : 0
                            count.worseByTwo = worseByTwo ? 1 : 0
                        }
                        row = ReleaseRow(fixture: name, arm: arm, kind: point.kind, release: point.release, verdict: verdict.code,
                                         tailText: tailText, skipText: skipText, edgeRiseDecibels: edge.rise,
                                         edgeOverRoomDecibels: edge.overRoom, edgeOverNoiseDecibels: edge.overNoise, cutWord: cut,
                                         referenceWords: reference?.count ?? -1, skipErrors: skipErrors, tailErrors: tailErrors,
                                         sentenceWords: sentence?.count ?? -1, sentenceSkipErrors: sentenceSkipErrors,
                                         sentenceTailErrors: sentenceTailErrors,
                                         sentenceSkipLost: skipSentence.lost, sentenceTailLost: tailSentence.lost)
                        // The rule's own keep starts 4 dB above the pause, so
                        // a skip with a larger rise, or one less accurate than
                        // its tail, is printed for the proof read.
                        if cut || edge.rise > StopTailRule.risingMarginDecibels || skipErrors > tailErrors
                            || sentenceSkipErrors > sentenceTailErrors {
                            notable.append("stoptail-read \(name) \(arm) \(point.kind) \(String(format: "%.2f", point.release)) rise=\(String(format: "%.1f", edge.rise)) overRoom=\(String(format: "%.1f", edge.overRoom)) overNoise=\(String(format: "%.1f", edge.overNoise)) cut=\(cut) skipErrors=\(skipErrors) tailErrors=\(tailErrors) sentenceSkipErrors=\(sentenceSkipErrors) sentenceTailErrors=\(sentenceTailErrors) sentenceSkipLost=\(skipSentence.lost) sentenceTailLost=\(tailSentence.lost) | \(skipText.suffix(60)) | \(tailText.suffix(60))")
                        }
                    }
                    try Self.write(row, to: handle)
                    fileCounts[point.kind, default: Count()].add(count)
                }
                for (kind, count) in fileCounts.sorted(by: { $0.key < $1.key }) {
                    print("stoptail-file \(name) \(arm) \(kind): \(count.line)")
                    counts["\(arm) \(kind)", default: Count()].add(count)
                }
            }
        }
        notable.forEach { print($0) }
        for (arm, _, mustSkip) in arms {
            for kind in ["finished", "onset", "speaking"] {
                let count = counts["\(arm) \(kind)"] ?? Count()
                print("stoptail \(arm) \(kind): \(count.line)")
                XCTAssertEqual(count.unwritten, 0, "Every \(arm) \(kind) release reached the detector")
                if !shard { XCTAssertGreaterThan(count.releases, 0, "No \(arm) \(kind) releases were tried") }
                XCTAssertEqual(count.cutWords, 0, "A \(arm) \(kind) release skipped the tail over speech the decision saw")
                XCTAssertEqual(count.lostEndings, 0, "A \(arm) \(kind) skip left out more of the sentence it ends than its tail")
                XCTAssertEqual(count.worseByTwo, 0, "A \(arm) \(kind) skip read two or more words of the sentence it ends worse than its tail")
            }
            if !shard {
                if mustSkip { XCTAssertGreaterThan(counts["\(arm) finished"]?.skips ?? 0, 0, "No \(arm) finished release skipped the tail") }
            }
        }
    }

    /// Each arm's steady noise below the speech, in dB (nil is the file as
    /// recorded), and whether some finished release must skip the tail.
    private static let noiseArms: [(String, Float?, Bool)] = [("clean", nil, true), ("quiet-noise", 30, true),
                                                          ("edge-noise", 25, false), ("noise", 10, false)]
#endif

    // MARK: Stop timing

    private struct TimingRow: Encodable {
        let fixture: String
        let iteration: Int
        /// before: the default branch's fixed tail; adaptive: this change;
        /// stalled: this change with a detector that never answers.
        let arm: String
        /// pause: released 0.5 s after the last phrase; speech: released inside it.
        let release: String
        let stopSeconds: Double
        let stopToTextSeconds: Double
        let text: String
    }

#if WF_BEFORE
    private static let arms = ["before"]
#else
    private static let arms = ["adaptive", "stalled"]
#endif

    private func recorder(_ arm: String, hardware: RecordingHardware, directory: URL) -> AudioRecorder {
#if WF_BEFORE
        AudioRecorder(hardware: hardware, temporaryDirectory: directory)
#else
        AudioRecorder(hardware: hardware, temporaryDirectory: directory,
                      stopTailDecider: arm == "stalled" ? StalledStopTailDecider() : SileroStopTailDecider())
#endif
    }

    private func start(_ recorder: AudioRecorder, sessionID: UUID, started: @escaping (URL) -> Void) -> Bool {
#if WF_BEFORE
        recorder.startRecording(sessionID: sessionID, started: started)
#else
        recorder.startRecording(sessionID: sessionID, adaptiveStopTail: true, started: started)
#endif
    }

    /// The real recorder capturing real speech at real time with live
    /// recognition from capture start, as a hotkey dictation runs, stopped
    /// and finished through the real dictation path with cleanup off. Run it
    /// in a default-branch build and in this change's build, interleaved.
    func testStopToText() async throws {
        let environment = ProcessInfo.processInfo.environment
        let iteration = Int(environment["WF_BENCH_ITERATION"] ?? "") ?? 0
        let engine = try await engine()
        let service = TranscriptionService(engine: engine)
        // Rows are this run's own in-memory database; deleting them takes
        // their audio out of the shared test recordings folder too.
        let store = try RecordingStore(
            database: DatabaseQueue(), recordingsDirectory: Recording.recordingsDirectory,
            cancelQueuedRecording: { _ in }, stopPlayback: { _ in }
        )
        addTeardownBlock { try? await store.deleteAllRecordingsSync() }
        let pipeline = TranscriptCleanupPipeline(
            isEnabled: { false }, providerResolver: { throw CleanupProviderError.missingCredential("none") },
            vocabularyProvider: { [] }, appRuleProvider: { _ in nil }, bedrockBudgetProvider: { nil },
            filterProvider: { .builtIn(.everyday) }, failureRecorder: { _ in }
        )
        let gate = LatestDictationGate()
        let handle = try output("stoptiming")
        defer { try? handle.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WorkFlowStopTiming-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        var classes: Set<String> = []
        var earlyPauseStops = 0
        for file in try fixtures(in: corpus) {
            let samples = try await Self.load(file)
            let phrases = try await Self.phrases(in: file)
            let last = try XCTUnwrap(phrases.last, "\(file.lastPathComponent) has no speech")
            let duration = Double(samples.count) / 16_000
            var releases: [(String, Double)] = [("speech", max(0.5, last.end - 0.4))]
            if last.end + 0.5 + 0.05 <= duration { releases.append(("pause", last.end + 0.5)) }
            for (release, at) in releases {
                for arm in Self.arms {
                    let hardware = StreamingRecordingHardware(samples: samples)
                    let recorder = recorder(arm, hardware: hardware, directory: directory)
                    let id = UUID()
                    var live: LiveTranscription?
                    XCTAssertTrue(start(recorder, sessionID: id) { url in
                        live = service.beginLiveTranscription(audioAt: url, settings: Settings())
                    })
                    let opened = Date().addingTimeInterval(5)
                    while hardware.startedAt == nil, Date() < opened { try await Task.sleep(nanoseconds: 2_000_000) }
                    let started = try XCTUnwrap(hardware.startedAt)
                    try await Task.sleep(until: started + .milliseconds(Int(at * 1000)), clock: .continuous)
                    let released = ContinuousClock.now
                    let stopped = await recorder.stopRecording(sessionID: id)
                    let stopSeconds = Self.seconds(released.duration(to: .now))
                    let url = try XCTUnwrap(stopped, "\(file.lastPathComponent) \(release) \(arm): no recording")
                    var delivered: (text: String, at: ContinuousClock.Instant)?
                    let viewModel = IndicatorViewModel(
                        latestDictationGate: gate, transcriptionService: service, recordingStore: store,
                        cleanupPipeline: pipeline, delivery: { text in
                            delivered = (text, .now)
                            return .pasteSent
                        }
                    )
                    await viewModel.finishDictation(audioAt: url, generation: gate.begin(), recordingStartedAt: Date(),
                                                    stoppedAt: released, live: live)
                    viewModel.cleanup()
                    try await store.deleteAllRecordingsSync()
                    let text = try XCTUnwrap(delivered, "\(file.lastPathComponent) \(release) \(arm): no text delivered")
                    XCTAssertFalse(text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    classes.insert(release)
                    if arm == "stalled" {
                        XCTAssertLessThan(stopSeconds, AudioRecorder.stopTailDuration + 0.15,
                                          "\(file.lastPathComponent) \(release): a detector that never answers still stops at the tail")
                    }
                    if arm == "adaptive", release == "pause", stopSeconds < AudioRecorder.stopTailDuration - 0.1 {
                        earlyPauseStops += 1
                    }
                    try Self.write(TimingRow(fixture: file.deletingPathExtension().lastPathComponent, iteration: iteration,
                                             arm: arm, release: release, stopSeconds: stopSeconds,
                                             stopToTextSeconds: Self.seconds(released.duration(to: text.at)),
                                             text: text.text), to: handle)
                }
            }
        }
        XCTAssertEqual(classes, ["speech", "pause"], "Both release classes were timed")
#if !WF_BEFORE
        // The faster stop this measures: a release half a second into
        // silence ends before the tail on at least one fixture, so a decision
        // that always arrives too late fails here instead of timing the tail.
        XCTAssertGreaterThan(earlyPauseStops, 0, "No release in silence stopped before the tail")
#endif
    }
}

#if !WF_BEFORE
/// A detector that never answers within the tail, as one stuck behind a
/// busy machine would.
final class StalledStopTailDecider: StopTailDeciding {
    func prepare() {}

    func verdict(for audio: StopTailAudio) async -> StopTailVerdict {
        try? await Task.sleep(nanoseconds: 10_000_000_000)
        return .skip
    }
}
#endif

/// A microphone that delivers a fixed recording at real time in 100 ms
/// buffers, like AVAudioRecorder writing behind the device. Its clock runs
/// from the moment it opened, so unwritten audio is up to one buffer.
final class StreamingRecordingHardware: RecordingHardware {
    private let samples: [Float]
    private let lock = NSLock()
    private var opened: ContinuousClock.Instant?

    init(samples: [Float]) {
        self.samples = samples
    }

    var startedAt: ContinuousClock.Instant? { lock.withLock { opened } }

    func activeMicrophone() -> MicrophoneService.AudioDevice? {
        .init(id: "streaming-microphone", name: "Streaming Microphone", manufacturer: nil, isBuiltIn: true)
    }
    func activeMicrophoneRequiresConnection() -> Bool { false }
    func inputChannelCount(for device: MicrophoneService.AudioDevice) -> Int { 1 }
    func deviceID(for device: MicrophoneService.AudioDevice) -> AudioDeviceID? { nil }
    func defaultInputDevice() -> AudioDeviceID? { nil }
    func setDefaultInputDevice(_ deviceID: AudioDeviceID) -> Bool { false }
    func playStartSound() {}
    func makeVoiceEngine() -> VoiceCaptureEngine { ScriptedVoiceEngine() }
    func startPlayback(of url: URL, onFinished: @escaping () -> Void) throws -> RecordingPlayback {
        ScriptedPlayback(url: url, onFinished: onFinished)
    }

    func startStandardCapture(at url: URL, channels: Int, onEnded: @escaping () -> Void) throws -> RecordingCapture {
        let capture = try StreamingCapture(url: url, samples: samples)
        lock.withLock { opened = capture.start }
        return capture
    }
}

final class StreamingCapture: RecordingCapture {
    let start = ContinuousClock.now
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var written = 0
    private let samples: [Float]
    private var thread: Thread?

    init(url: URL, samples: [Float]) throws {
        self.samples = samples
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM), AVSampleRateKey: 16_000.0, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
        ]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let thread = Thread { [weak self] in self?.run() }
        self.thread = thread
        thread.start()
    }

    private func run() {
        let block = 1_600
        var index = 0
        while true {
            let due = start + .milliseconds((index + 1) * 100)
            let wait = ContinuousClock.now.duration(to: due)
            if wait > .zero { Thread.sleep(forTimeInterval: Double(wait.components.attoseconds) / 1e18 + Double(wait.components.seconds)) }
            let open: Bool = lock.withLock {
                guard let file else { return false }
                let from = min(index * block, samples.count)
                let to = min(from + block, samples.count)
                guard to > from,
                      let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(to - from))
                else { return to > from }
                buffer.frameLength = AVAudioFrameCount(to - from)
                samples[from..<to].withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: to - from) }
                try? file.write(from: buffer)
                written = to
                return true
            }
            if !open { return }
            index += 1
        }
    }

    func finish() -> TimeInterval {
        lock.withLock {
            // What the device delivered up to now, including the part of a
            // buffer still on its way, as AVAudioRecorder flushes on stop.
            let due = min(samples.count, Int(Self.seconds(start.duration(to: .now)) * 16_000))
            if due > written, let file,
               let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(due - written)) {
                buffer.frameLength = AVAudioFrameCount(due - written)
                samples[written..<due].withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: due - written) }
                try? file.write(from: buffer)
                written = due
            }
            file = nil
            return Double(written) / 16_000
        }
    }

    func currentLevel() -> CGFloat { 0 }

    func receivedSeconds() -> TimeInterval {
        min(Self.seconds(start.duration(to: .now)), Double(samples.count) / 16_000)
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

#if !WF_BEFORE
/// The finished-skip gate on texts recognized from public LibriSpeech files
/// in the ending comparison: a stop ended with digital silence that lost
/// "day in my life" must fail, and stops ended with the judged room repeated
/// that read one word another way, or write numbers as digits, must pass. Each hypothesis starts at the
/// sentence the stop ends, since words before it cost nothing.
@MainActor
final class StopTailGateTests: XCTestCase {
    private func gate(skip: String, tail: String, sentence: String) -> StopTailBenchmarkTests.SentenceGate {
        StopTailBenchmarkTests.sentenceGate(skip: StopTailBenchmarkTests.words(skip),
                                            tail: StopTailBenchmarkTests.words(tail),
                                            sentence: StopTailBenchmarkTests.words(sentence))
    }

    func testASilenceEndingThatLosesTheLastWordsFails() {
        let result = gate(
            skip: "Madame corrected me with a patronizing air for my pronunciation of the word squevres. which means divided, saying that it ought to be pronounced scura, and she added that I ought to be very glad to have learned so much on the first day of my arrival in Paris, telling me that it would be an important",
            tail: "Madame corrected me with a patronizing air for my pronunciation of the word squevres. which means divided, saying that it ought to be pronounced scura, and she added that I ought to be very glad to have learned so much on the first day of my arrival in Paris, telling me that it would be an important day in my life.",
            sentence: "MADAM CORRECTED ME WITH A PATRONIZING AIR FOR MY PRONUNCIATION OF THE WORD SCEVRA WHICH MEANS DIVIDED SAYING THAT IT OUGHT TO BE PRONOUNCED SCEURA AND SHE ADDED THAT I OUGHT TO BE VERY GLAD TO HAVE LEARNED SO MUCH ON THE FIRST DAY OF MY ARRIVAL IN PARIS TELLING ME THAT IT WOULD BE AN IMPORTANT DAY IN MY LIFE")
        XCTAssertEqual(result.skip.lost, 4, "day in my life")
        XCTAssertEqual(result.tail.lost, 0)
        XCTAssertTrue(result.lostEnding)
        XCTAssertTrue(result.fails)
    }

    func testARepeatEndingWithAMisspelledNamePasses() {
        let result = gate(skip: "Mainhal liked Alexander because he was an engineer.",
                          tail: "Mainhall liked Alexander because he was an engineer.",
                          sentence: "MAINHALL LIKED ALEXANDER BECAUSE HE WAS AN ENGINEER")
        XCTAssertEqual(result.skip.errors - result.tail.errors, 1)
        XCTAssertFalse(result.fails)
    }

    func testARepeatEndingWithANumeralPasses() {
        let result = gate(skip: "Sunday, August 16th.", tail: "Sunday, august sixteenth.", sentence: "SUNDAY AUGUST SIXTEENTH")
        XCTAssertEqual(result.skip.errors - result.tail.errors, 1)
        XCTAssertEqual(result.skip.lost, 0, "16th reads the last word another way; it is not lost")
        XCTAssertFalse(result.fails)
    }

    /// Digits and number words score as the same words. A held-out stop
    /// wrote "4" and "2" where its tail wrote "four" and "two" and failed as
    /// two words worse; those sentences stay private, so this one stands in.
    func testAnEndingThatWritesNumbersAsDigitsReadsLikeWords() {
        let result = gate(skip: "Take 2 of them and leave 25.", tail: "Take two of them and leave twenty five.",
                          sentence: "TAKE TWO OF THEM AND LEAVE TWENTY FIVE")
        XCTAssertEqual(result.skip.errors, 0)
        XCTAssertEqual(result.tail.errors, 0)
        XCTAssertFalse(result.fails)
    }
}
#endif
