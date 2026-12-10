import SwiftUI

/// The top of the Meetings page: a large Start meeting button beside the
/// meeting's name, and, while a meeting records, its clock and Stop and save.
/// One click starts recording; there is no name dialog.
struct MeetingStartHeader: View {
    enum Status: Equatable {
        case ready
        /// Start is off, and the sentence says why.
        case unavailable(reason: String)
        /// Recording was asked for and the microphone has not delivered
        /// audio yet, as a Bluetooth microphone does while it connects.
        case connecting(title: String)
        case recording(title: String, startedAt: Date)
        case saving(title: String)

        static func of(
            meeting: MeetingSessionController.State,
            startedAt: Date?,
            dictationState: RecordingState
        ) -> Status {
            switch meeting {
            case .recording(let title):
                // The meeting's clock starts when audio arrives.
                guard let startedAt else { return .connecting(title: title) }
                return .recording(title: title, startedAt: startedAt)
            case .saving(let title):
                return .saving(title: title)
            case .idle:
                return MoreMenuItem.meetingAvailable(isMeetingBusy: false, dictationState: dictationState)
                    ? .ready
                    : .unavailable(reason: unavailableReason(dictationState))
            }
        }

        static func unavailableReason(_ dictationState: RecordingState) -> String {
            switch dictationState {
            case .connecting, .recording:
                "A dictation is recording. Start the meeting once it ends."
            case .decoding, .busy:
                "A dictation is being transcribed. Start the meeting once it finishes."
            default:
                "A dictation is using the microphone. Start the meeting once it finishes."
            }
        }
    }

    static let startTitle = "Start meeting"
    static let stopTitle = "Stop and save"
    static let note = "Records your microphone until you press Stop. It never pastes."

    let status: Status
    @Binding var title: String
    /// Set by the More menu and the menu bar; the field takes focus and
    /// clears it.
    @Binding var focusRequested: Bool
    let onStart: () -> Void
    let onStop: () -> Void

    @FocusState private var nameFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            switch status {
            case .ready, .unavailable:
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
        .padding(.horizontal, WFSpace.lg)
        .padding(.top, WFSpace.md)
        .padding(.bottom, WFSpace.sm)
        .onAppear(perform: takeFocusRequest)
        .onChange(of: focusRequested) { _, _ in takeFocusRequest() }
    }

    private var isReady: Bool { status == .ready }

    private var idle: some View {
        VStack(alignment: .leading, spacing: WFSpace.sm) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: WFSpace.md) {
                    startButton
                    nameField.frame(width: 260)
                    if isReady {
                        Text(Self.note)
                            .font(WFType.meta)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(minWidth: 180, alignment: .leading)
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: WFSpace.md) {
                    startButton
                    nameField.frame(minWidth: 140, maxWidth: 260)
                }
                VStack(alignment: .leading, spacing: WFSpace.sm) {
                    startButton
                    nameField
                }
            }
            if case .unavailable(let reason) = status {
                Label(reason, systemImage: "exclamationmark.circle")
                    .font(WFType.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(WFSpace.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous)
                .fill(ThemePalette.panelSurface(colorScheme))
        )
    }

    private var startButton: some View {
        Button(action: onStart) {
            HStack(spacing: WFSpace.sm) {
                Circle()
                    .fill(Color.white)
                    .frame(width: 11, height: 11)
                    .accessibilityHidden(true)
                Text(Self.startTitle)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, WFSpace.xl)
            .frame(height: 42)
            .background(Capsule().fill(ThemePalette.signal(colorScheme)))
            .contentShape(Capsule())
        }
        .buttonStyle(MeetingStartButtonStyle())
        .disabled(!isReady)
        .fixedSize()
        .help(helpText)
        .accessibilityHint(helpText)
    }

    private var helpText: String {
        if case .unavailable(let reason) = status { return reason }
        return "Starts recording this meeting under the name beside it"
    }

    private var nameField: some View {
        TextField("Meeting name", text: $title)
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .focused($nameFocused)
            .accessibilityLabel("Meeting name")
            .onSubmit { if isReady { onStart() } }
    }

    private func live<Clock: View>(title: String, @ViewBuilder clock: () -> Clock) -> some View {
        HStack(spacing: WFSpace.md) {
            Circle()
                .fill(ThemePalette.signal(colorScheme))
                .frame(width: 11, height: 11)
                .accessibilityHidden(true)
            // The status stays on one line; the name beside it truncates instead.
            clock().fixedSize()
            Text(title)
                .font(WFType.meta)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: WFSpace.sm)
            Button(action: onStop) {
                Text(Self.stopTitle)
                    .font(WFType.status)
                    .foregroundStyle(ThemePalette.signalText(colorScheme))
                    .padding(.horizontal, WFSpace.xs)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .fixedSize()
        }
        .padding(.horizontal, WFSpace.md)
        .frame(height: 58)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous)
                .fill(ThemePalette.signal(colorScheme).opacity(colorScheme == .dark ? 0.16 : 0.09))
        )
    }

    private func saving(title: String) -> some View {
        HStack(spacing: WFSpace.md) {
            ProgressView().controlSize(.small)
            Text("Saving meeting…").font(WFType.status).fixedSize()
            Text(title)
                .font(WFType.meta)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, WFSpace.md)
        .frame(height: 58)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: WFRadius.panel, style: .continuous)
                .fill(ThemePalette.panelSurface(colorScheme))
        )
    }

    private func takeFocusRequest() {
        guard focusRequested else { return }
        focusRequested = false
        // The field may only now be joining the window, after the page switch.
        DispatchQueue.main.async { nameFocused = true }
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
