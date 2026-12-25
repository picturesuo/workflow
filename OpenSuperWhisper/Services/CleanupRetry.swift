import Foundation

/// One more try for a cleanup request that failed in a way that often
/// passes a moment later (HTTP 429, a 5xx or a dropped connection) or whose
/// reply could not be used, which is asked for again in other words. The
/// second try runs only inside the same deadline the first one had, so a
/// retry never makes a dictation wait longer than the provider's timeout
/// setting already allowed. A timed-out request has spent that whole
/// deadline, so it is never tried again.
enum CleanupRetry {
    /// The wait before the second try when the server names none. Random
    /// within the range, so dictations that failed together do not return
    /// together.
    private static let wait: ClosedRange<TimeInterval> = 0.1...0.3
    /// The second try is skipped unless at least this long is left of the
    /// deadline after the wait; the services already give a request no less
    /// than 0.5 s.
    private static let minimumAttempt: TimeInterval = 0.5

    enum Decision: Equatable {
        /// Try again, after the server's Retry-After when it sent one.
        case retry(serverWait: TimeInterval?)
        case stop
    }

    /// Counts the retries spent while it is bound, so the pipeline can
    /// record them without each provider reporting back.
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var retries: Int { lock.withLock { count } }

        func recordRetry() {
            lock.withLock { count += 1 }
        }
    }

    @TaskLocal static var log: Log?

    /// Set while a part's second try runs, so a 429 there is not tried a
    /// third time.
    @TaskLocal static var isSecondTry = false

    /// Cleans one part, and once more with `correctedPrompt` when the reply
    /// could not be used. Providers answer the same request the same way, so
    /// only a changed request is worth sending. Both tries share the one
    /// timeout, and a part that already spent its second try gets no other.
    static func clean(
        _ transcript: String,
        with provider: any TranscriptCleanupProviding,
        systemPrompt: String,
        correctedPrompt: String,
        filter: CleanupFilterSnapshot
    ) async throws -> CleanupProviderResult {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(provider.timeout))
        let retriesBefore = log?.retries
        do {
            return try await provider.clean(transcript: transcript, systemPrompt: systemPrompt, filter: filter)
        } catch {
            let left = clock.now.duration(to: deadline).seconds
            guard CleanupFailureReason(error) == .unusableReply, !Task.isCancelled,
                  log?.retries == retriesBefore, left >= minimumAttempt else { throw error }
            log?.recordRetry()
            let second = try? await $isSecondTry.withValue(true) {
                try await CleanupDeadline.run(seconds: left) {
                    try await provider.clean(transcript: transcript, systemPrompt: correctedPrompt, filter: filter)
                }
            }
            // The first reply is why this part failed: a second try that ran
            // out of time must not read as a timeout, which would keep the
            // parts after it as spoken too.
            guard let second else { throw error }
            return second
        }
    }

    /// Runs `operation` under a deadline of `seconds`, and once more if
    /// `decide` asks for it and enough of that same deadline is left.
    static func run<Value: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> Value,
        decide: (Result<Value, Error>) -> Decision
    ) async throws -> Value {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(seconds))
        var retried = false
        while true {
            let remaining = clock.now.duration(to: deadline).seconds
            let outcome: Result<Value, Error>
            do {
                outcome = .success(try await CleanupDeadline.run(seconds: remaining, operation: operation))
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                outcome = .failure(error)
            }
            guard !retried, !isSecondTry, case .retry(let serverWait) = decide(outcome) else {
                return try outcome.get()
            }
            let wait = serverWait ?? Double.random(in: Self.wait)
            let left = clock.now.duration(to: deadline).seconds
            guard wait + minimumAttempt <= left else {
                return try outcome.get()
            }
            try await Task.sleep(for: .seconds(wait))
            retried = true
            log?.recordRetry()
        }
    }

    /// Sends `request` and returns the reply, retrying once on 429, a 5xx
    /// or a transient network failure. A failed status on the final reply is
    /// returned, not thrown, so each service reads its own error body.
    static func data(
        for request: URLRequest,
        session: URLSession,
        seconds: TimeInterval,
        delegate: (any URLSessionTaskDelegate)? = nil
    ) async throws -> CleanupHTTPResponse {
        try await run(
            seconds: seconds,
            operation: {
                let (data, response) = try await session.data(for: request, delegate: delegate)
                return CleanupHTTPResponse(data: data, response: response)
            },
            decide: { outcome in
                switch outcome {
                case .success(let reply):
                    guard let http = reply.response as? HTTPURLResponse,
                          isRetryable(statusCode: http.statusCode) else { return .stop }
                    return .retry(serverWait: retryAfter(http))
                case .failure(let error):
                    return isTransient(error) ? .retry(serverWait: nil) : .stop
                }
            }
        )
    }

    static func isRetryable(statusCode: Int) -> Bool {
        statusCode == 429 || (500...599).contains(statusCode)
    }

    /// A connection that dropped, often a kept connection the server had
    /// already closed. A missing network or an unknown host will not be back
    /// in a few hundred milliseconds, and a timeout has no time left.
    static func isTransient(_ error: Error) -> Bool {
        (error as? URLError)?.code == .networkConnectionLost
    }

    /// Retry-After in whole seconds; the HTTP-date form is not used by the
    /// cleanup providers and reads as absent.
    static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespaces),
              let seconds = TimeInterval(value), seconds >= 0 else { return nil }
        return seconds
    }
}

private extension Duration {
    var seconds: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
