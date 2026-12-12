import SwiftUI

/// The top of the Meetings page: a large Start meeting button beside the
/// meeting's name, and, while a meeting records, its clock and Stop and save.
/// One click starts recording; there is no name dialog. A meeting records in
/// its own lane, so dictation keeps working before, during and after it.
struct MeetingStartHeader: View {
    enum Status: Equatable {
        case ready
        /// Recording was asked for and the microphone has not delivered
        /// audio yet, as a Bluetooth microphone does while it connects.
        case connecting(title: String)
        case recording(title: String, startedAt: Date)
        case saving(title: String)

        static func of(meeting: MeetingSessionController.State, startedAt: Date?) -> Status {
            switch meeting {
            case .recording(let title):
                // The meeting's clock starts when audio arrives.
                guard let startedAt else { return .connecting(title: title) }
                return .recording(title: title, startedAt: startedAt)
            case .saving(let title):
                return .saving(title: title)
            case .idle:
                return .ready
            }
        }
    }

    static let startTitle = "Start meeting"
    static let stopTitle = "Stop and save"
    static let dictationNote = "Dictation keeps working."
    static let dictatingNote = "You’re dictating. The meeting keeps recording."
    /// Start meeting, Stop and save and the name field share this height, so
    /// the row keeps its place as a meeting starts and ends.
    private static let rowHeight: CGFloat = 36

    let status: Status
    @Binding var title: String
    /// Set by the More menu and the menu bar; the field takes focus and
    /// clears it.
    @Binding var focusRequested: Bool
    let onStart: () -> Void
    let onStop: () -> Void
    /// Read for whether a dictation records beside the meeting.
    var recorder: AudioRecorder = .shared

    @FocusState private var nameFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            switch status {
            case .ready:
                idle
            case .connecting(let title):
                live(title: title) {
                    Text("Starting the microphone…").font(WFType.status)
                }
            case .recording(let title, let startedAt):
                live(title: title) {
                    TimelineView(.periodic(from: startedAt, by: 1)) { context in
                        Text("Recording \(WFTime.clock(context.date.timeIntervalSince(startedAt)))")
                            .font(WFType.status)
                            .monospacedDigit()
                    }
                }
            case .saving(let title):
                saving(title: title)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, WFSpace.lg)
        .padding(.vertical, WFSpace.md)
        .onAppear(perform: takeFocusRequest)
        .onChange(of: focusRequested) { _, _ in takeFocusRequest() }
    }

    private var isReady: Bool { status == .ready }

    private var idle: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: WFSpace.md) {
                startButton
                nameField.frame(width: 280)
                Spacer(minLength: WFSpace.md)
                dictationNote
            }
            VStack(alignment: .leading, spacing: WFSpace.sm) {
                HStack(spacing: WFSpace.md) {
                    startButton
                    nameField
                }
                dictationNote
            }
            VStack(alignment: .leading, spacing: WFSpace.sm) {
                startButton
                nameField
                dictationNote
            }
        }
    }

    private var dictationNote: some View {
        Text(Self.dictationNote)
            .font(WFType.meta)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
    }

    private var startButton: some View {
        Button(action: onStart) {
            HStack(spacing: WFSpace.sm) {
                Circle()
                    .fill(Color.white)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(Self.startTitle)
                    .font(WFType.status)
                    .lineLimit(1)
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, WFSpace.lg + WFSpace.xs)
            .frame(height: Self.rowHeight)
            .background(Capsule().fill(ThemePalette.signal(colorScheme)))
            .contentShape(Capsule())
        }
        .buttonStyle(MeetingStartButtonStyle())
        .disabled(!isReady)
        .fixedSize()
        .help(Self.startHelp)
        .accessibilityHint(Self.startHelp)
    }

    private static let startHelp = "Starts recording this meeting under the name beside it"

    private var nameField: some View {
        TextField("Meeting name", text: $title)
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .focused($nameFocused)
            .accessibilityLabel("Meeting name")
            .onSubmit { if isReady { onStart() } }
    }

    private func live<Clock: View>(title: String, @ViewBuilder clock: () -> Clock) -> some View {
        VStack(alignment: .leading, spacing: WFSpace.xs) {
            liveRow(title: title, clock: clock)
            MeetingDictatingNote(recorder: recorder)
        }
    }

    private func liveRow<Clock: View>(title: String, @ViewBuilder clock: () -> Clock) -> some View {
        HStack(spacing: WFSpace.sm) {
            Circle()
                .fill(ThemePalette.signal(colorScheme))
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            // The status stays on one line; the name beside it truncates instead.
            clock().fixedSize()
            Text(title)
                .font(WFType.meta)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, WFSpace.xs)
            Spacer(minLength: WFSpace.md)
            Button(Self.stopTitle, action: onStop)
                .controlSize(.large)
                .fixedSize()
        }
        .frame(height: Self.rowHeight)
    }

    private func saving(title: String) -> some View {
        HStack(spacing: WFSpace.sm) {
            ProgressView().controlSize(.small)
            Text("Saving meeting…").font(WFType.status).fixedSize()
            Text(title)
                .font(WFType.meta)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, WFSpace.xs)
            Spacer(minLength: 0)
        }
        .frame(height: Self.rowHeight)
    }

    private func takeFocusRequest() {
        guard focusRequested else { return }
        focusRequested = false
        // The field may only now be joining the window, after the page switch.
        DispatchQueue.main.async { nameFocused = true }
    }
}

/// Says, while a meeting records, that a dictation is recording beside it.
/// Only this view observes the recorder, so the page does not redraw with it.
private struct MeetingDictatingNote: View {
    @ObservedObject var recorder: AudioRecorder

    var body: some View {
        if recorder.isRecording || recorder.isConnecting {
            Text(MeetingStartHeader.dictatingNote)
                .font(WFType.meta)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

/// Dims the red button while pressed and when it cannot start.
private struct MeetingStartButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}
