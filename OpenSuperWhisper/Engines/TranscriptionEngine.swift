import Foundation
import AVFoundation

protocol TranscriptionEngine: AnyObject {
    var isModelLoaded: Bool { get }
    var engineName: String { get }
    
    func initialize() async throws
    func transcribeAudio(url: URL, settings: Settings) async throws -> String
    /// Recognizes speech a person is waiting for. It can run while
    /// `transcribeAudio` is still recognizing queued audio, so it shares
    /// none of that call's decoding state, reports no progress, and is not
    /// stopped by `cancelTranscription`.
    func transcribeLiveAudio(url: URL, settings: Settings) async throws -> String
    /// Stops the recognition `transcribeAudio` is running.
    func cancelTranscription()
    func getSupportedLanguages() -> [String]
}

extension TranscriptionEngine {
    /// For an engine whose calls share nothing: both are recognized alike.
    func transcribeLiveAudio(url: URL, settings: Settings) async throws -> String {
        try await transcribeAudio(url: url, settings: settings)
    }
}

