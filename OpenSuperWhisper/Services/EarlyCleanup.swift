import Foundation

/// Cleans up a dictation's finished sentences while the person is still
/// talking, so that when the key is released only the last stretch waits for
/// the AI.
///
/// Live recognition offers the transcript after each piece it hears. Once
/// the sentences after those already sent fill at least half a part, they go
/// out as parts with the dictation's provider, filter and instructions. The
/// last sentence is always held back: a pause can end a piece mid-sentence,
/// and the recognizer then ends it with a period that the next part, holding
/// both halves, lets the AI join. Words sent stay sent, even when the
/// dictation is cancelled.
actor EarlyCleanup {
    /// The provider and settings of a dictation's early parts, read once,
    /// when the first is about to be sent.
    struct Connection {
        let provider: any TranscriptCleanupProviding
        let vocabulary: [VocabularyEntry]
        let plan: CleanupFilterPlan
    }

    /// What `finalize` reuses: the parts sent, in order, and the text after them.
    struct Taken {
        /// The last one's separator is the whitespace before `rest`.
        let chunks: [TranscriptChunk]
        let parts: [Task<TranscriptCleanupPipeline.Part, Never>]
        let rest: String
        /// False after a part failed in a way that would fail every part.
        let sendsRest: Bool
    }

    private let pipeline: TranscriptCleanupPipeline
    private let context: @MainActor () -> DictationContext?
    private var connection: Connection?
    /// Chosen from the first part's words, and kept for the rest.
    private var filter: CleanupFilterSnapshot?
    private var systemPrompt = ""
    /// No more parts are sent once set.
    private var stopped = false
    /// The transcript, after Words, up to the end of the last part sent.
    private var sentText = ""
    private var chunks: [TranscriptChunk] = []
    private var parts: [Task<TranscriptCleanupPipeline.Part, Never>] = []
    private var failedForEveryPart = false

    /// Parts sent so far.
    var partsSent: Int { parts.count }

    init(pipeline: TranscriptCleanupPipeline, context: @escaping @MainActor () -> DictationContext?) {
        self.pipeline = pipeline
        self.context = context
    }

    /// The recognized transcript so far, as the recognizer joined its pieces.
    /// Returns once its parts are on their way, without their replies.
    func offer(_ transcript: String) async {
        guard !stopped else { return }
        await send(from: transcript)
    }

    /// Cancels every part still on its way and sends no more.
    nonisolated func cancel() {
        Task { await self.cancelParts() }
    }

    /// The parts already sent, when they are exactly what `finalize` would
    /// send for the start of `text` with this provider, filter and
    /// instructions. Otherwise nil, and every part is cancelled. No part is
    /// sent after this call.
    func take(
        _ text: String,
        provider: any TranscriptCleanupProviding,
        filter: CleanupFilterSnapshot,
        systemPrompt: String
    ) async -> Taken? {
        stopped = true
        let whole = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !parts.isEmpty, let connection,
              connection.provider.providerID == provider.providerID,
              connection.provider.partCharacterLimit == provider.partCharacterLimit,
              self.filter == filter, self.systemPrompt == systemPrompt,
              whole.hasPrefix(sentText) else {
            cancelParts()
            return nil
        }
        let after = whole.dropFirst(sentText.count)
        let rest = after.drop(while: \.isWhitespace)
        var chunks = self.chunks
        chunks[chunks.count - 1] = TranscriptChunk(
            text: chunks[chunks.count - 1].text, separatorAfter: String(after[..<rest.startIndex])
        )
        return Taken(chunks: chunks, parts: parts, rest: String(rest), sendsRest: !failedForEveryPart)
    }

    private func cancelParts() {
        stopped = true
        for part in parts { part.cancel() }
    }

    private func send(from transcript: String) async {
        if connection == nil {
            // `take` or a cancel can run while this waits; the check after
            // it keeps either from seeing a part sent later.
            guard let found = await pipeline.earlyConnection(context: await context()), !stopped else {
                stopped = true
                return
            }
            connection = found
        }
        guard let connection else { return }
        let text = VocabularyRewriter.apply(transcript, entries: connection.vocabulary)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Words recognized again, or a Words term now spanning the last part
        // sent: what was sent no longer starts the transcript.
        guard text.hasPrefix(sentText) else {
            stopped = true
            return
        }
        let after = text.dropFirst(sentText.count)
        let rest = String(after.drop(while: \.isWhitespace))
        let limit = connection.provider.partCharacterLimit
        guard let end = TranscriptChunker.finishedSentencesEnd(in: rest) else { return }
        let ready = String(rest[..<end])
        // Smaller parts lose what a request holds together, such as
        // paragraph breaks; finalize's own parts are at least about this long.
        guard ready.count >= limit / 2 else { return }

        let filter: CleanupFilterSnapshot
        if let chosen = self.filter {
            filter = chosen
        } else {
            filter = connection.plan.resolve(text: ready).filter
            self.filter = filter
            systemPrompt = pipeline.systemPrompt(filter: filter, vocabulary: connection.vocabulary)
        }
        if let last = chunks.indices.last {
            chunks[last] = TranscriptChunk(text: chunks[last].text, separatorAfter: String(after.prefix { $0.isWhitespace }))
        }
        sentText = sentText.isEmpty ? ready : sentText + String(after.prefix { $0.isWhitespace }) + ready

        let provider = connection.provider
        let systemPrompt = systemPrompt
        let correctedPrompt = CleanupPromptBuilder.correctedPrompt(systemPrompt)
        for chunk in TranscriptChunker.chunks(ready, characterLimit: limit) {
            chunks.append(chunk)
            parts.append(Task {
                let part = await TranscriptCleanupPipeline.cleanPart(
                    chunk.text, with: provider, systemPrompt: systemPrompt,
                    correctedPrompt: correctedPrompt, filter: filter
                )
                self.finished(part)
                return part
            })
        }
    }

    private func finished(_ part: TranscriptCleanupPipeline.Part) {
        guard part.failure?.triesNextChunk == false else { return }
        failedForEveryPart = true
        stopped = true
    }
}
