import Foundation

/// The list History's loader reads. The loader runs on the main actor and
/// reads it at each request, so a new list takes effect from its first page.
@MainActor
final class HistoryScopeBox {
    var scope: HistoryScope = .all
}

/// The dictation this window is recording, shown as History's first row:
/// Listening, then Transcribing, until History shows the saved row.
@MainActor
final class LiveDictation: ObservableObject {
    enum Phase: Equatable {
        case connecting
        case listening(since: Date)
        case transcribing
    }

    /// Published only when it changes, so a repeated recorder update
    /// redraws nothing.
    @Published private(set) var phase: Phase?
    /// The saved recording the row waits for before giving way.
    private(set) var awaitedID: UUID?

    var isAwaiting: Bool { awaitedID != nil }

    func set(_ phase: Phase?) {
        if phase != nil { awaitedID = nil }
        if self.phase != phase { self.phase = phase }
    }

    /// Waits for `id` to appear in History, then clears; clears at once
    /// when History already shows it.
    func await(_ id: UUID, in recordings: [Recording]) {
        guard phase == .transcribing else { return }
        if recordings.contains(where: { $0.id == id }) {
            set(nil)
        } else {
            awaitedID = id
        }
    }

    func historyChanged(_ recordings: [Recording]) {
        guard let awaitedID, recordings.contains(where: { $0.id == awaitedID }) else { return }
        self.awaitedID = nil
        set(nil)
    }

    /// History will not show the awaited row, such as while a search or
    /// another list is shown, so the row stops waiting for it.
    func stopAwaiting() {
        guard awaitedID != nil else { return }
        awaitedID = nil
        set(nil)
    }
}
