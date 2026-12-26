import Foundation

/// How one dictation's cleanup ended, kept with its History row so the
/// fallback rate can be counted. It holds counts and a reason, never words.
struct CleanupDisposition: Codable, Equatable, Sendable {
    enum Result: String, Codable, Sendable {
        /// Every part came back from the provider.
        case cleaned
        /// Some parts came back; the rest kept the words as spoken.
        case partlyCleaned = "partly_cleaned"
        /// No part came back, so the whole dictation kept the words as spoken.
        case rawFallback = "original_kept"
    }

    let result: Result
    /// The parts the transcript was sent in; long dictations are split.
    let chunks: Int
    /// Parts kept as spoken: those that failed and those not sent after a
    /// failure that would have failed them too.
    let failedChunks: Int
    /// Second tries spent across all parts.
    let retries: Int
    /// Why the first failed part failed; nil when nothing failed.
    let reason: CleanupFailureReason?

    /// How much of the text was kept as spoken, from 0 to 1.
    var failedShare: Double { chunks > 0 ? Double(failedChunks) / Double(chunks) : 0 }

    init(chunks: Int, failedChunks: Int, retries: Int, reason: CleanupFailureReason?) {
        self.chunks = chunks
        self.failedChunks = failedChunks
        self.retries = retries
        self.reason = failedChunks > 0 ? reason : nil
        if failedChunks == 0 {
            result = .cleaned
        } else if failedChunks < chunks {
            result = .partlyCleaned
        } else {
            result = .rawFallback
        }
    }
}

/// The kind of failure, read from the error a provider threw. Provider
/// messages are not kept: they can quote the transcript.
enum CleanupFailureReason: String, Codable, Sendable {
    case rateLimited = "rate_limited"
    case serverError = "server_error"
    case timedOut = "timed_out"
    case network
    /// The provider refused the request itself: a bad key, model or field.
    case rejected
    /// The plan's or account's allowance is used up.
    case usageLimit = "usage_limit"
    /// No key, model, address or sign-in, so nothing was sent.
    case notSetUp = "not_set_up"
    /// A reply came back but could not be used: cut short, refused, empty,
    /// malformed, or a rewrite the guard refused.
    case unusableReply = "unusable_reply"
    case other

    init(_ error: Error) {
        switch error {
        case let error as URLError:
            self = error.code == .timedOut ? .timedOut : .network
        case let error as BedrockCleanupError:
            switch error {
            case .requestFailed(let status, _): self = Self(statusCode: status)
            case .invalidConfiguration: self = .notSetUp
            case .invalidResponse, .emptyResponse, .incompleteResponse, .unsafeRewrite: self = .unusableReply
            }
        case let error as OpenAIChatCleanupError:
            switch error {
            case .requestFailed(let status, _): self = Self(statusCode: status)
            case .invalidConfiguration: self = .notSetUp
            case .invalidResponse, .emptyResponse, .incompleteResponse, .unsafeRewrite, .refused: self = .unusableReply
            }
        case let error as ChatGPTPlanError:
            switch error {
            case .requestFailed(let status, _): self = status == 0 ? .unusableReply : Self(statusCode: status)
            case .temporarilyUnavailable: self = .serverError
            case .usageLimitReached: self = .usageLimit
            case .notSignedIn: self = .notSetUp
            case .signInAgain, .notEligible, .notAllowed, .unsupportedCapability: self = .rejected
            }
        case is CleanupProviderError:
            self = .notSetUp
        case is CleanupGuardError:
            self = .unusableReply
        default:
            self = .other
        }
    }

    init(statusCode: Int) {
        switch statusCode {
        case 429: self = .rateLimited
        case 500...599: self = .serverError
        default: self = .rejected
        }
    }

    /// Whether the next part is still worth sending. A failure that would
    /// fail every part, or one that already used a whole timeout, keeps the
    /// rest as spoken rather than make the person wait again for each.
    var triesNextChunk: Bool {
        switch self {
        case .rateLimited, .serverError, .network, .unusableReply, .other: true
        case .timedOut, .rejected, .usageLimit, .notSetUp: false
        }
    }

    /// A few words for History.
    var label: String {
        switch self {
        case .rateLimited: "the provider was busy (rate limit)"
        case .serverError: "the provider had a server error"
        case .timedOut: "the provider took longer than the timeout"
        case .network: "the network connection failed"
        case .rejected: "the provider rejected the request"
        case .usageLimit: "the plan’s allowance was used up"
        case .notSetUp: "cleanup wasn’t set up"
        case .unusableReply: "the reply couldn’t be used"
        case .other: "cleanup failed"
        }
    }
}
