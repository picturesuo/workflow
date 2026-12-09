import SwiftUI

/// What the record control shows. Every phase draws in the same frame, so
/// the window never shifts when a dictation starts or ends.
enum RecordButtonPhase: Equatable, CaseIterable {
    /// Press to start.
    case ready
    /// The microphone was asked to start and has not delivered audio yet.
    case connecting
    /// A dictation is recording; press to stop.
    case listening
    /// A meeting is recording; press to stop and save it.
    case meeting
    /// A meeting was started and its microphone has not delivered audio
    /// yet; press to stop it.
    case meetingConnecting
    /// Transcribing or cleaning up; nothing to press.
    case working
    /// No microphone, or the speech model is still loading.
    case unavailable

    /// Recording audio right now.
    var isLive: Bool { self == .listening || self == .meeting }
    /// Pressing stops what was started.
    var showsStop: Bool { isLive || self == .meetingConnecting }
    var isEnabled: Bool { self == .ready || showsStop }
}

enum WFRecordControl {
    /// The control's frame in every phase.
    static let size: CGFloat = 52
    /// The disc inside it; the ring and the live halo use the space around it.
    static let disc: CGFloat = 40
    /// The stop square shown while recording.
    static let stopSquare: CGFloat = 12
    /// One turn of the progress arc.
    static let spinPeriod: TimeInterval = 1.1

    /// The proportions of one size of the control.
    struct Metrics: Equatable {
        var size: CGFloat
        var disc: CGFloat
        var stopSquare: CGFloat
        var glyph: CGFloat
        var ring: CGFloat

        static let standard = Metrics(size: WFRecordControl.size, disc: WFRecordControl.disc,
                                      stopSquare: WFRecordControl.stopSquare, glyph: 16, ring: 1.5)
        /// The main window's toolbar control.
        static let toolbar = Metrics(size: 30, disc: 24, stopSquare: 8, glyph: 11, ring: 1.25)
    }
}

/// The record control: an ink disc inside a hairline ring, like a camera
/// shutter. Listening keeps the same calm disc and swaps the microphone for
/// a small vermilion stop square, the one accent while recording. A faint
/// neutral halo grows with the microphone's real level, so it moves only
/// when the microphone hears you. Working states trace an arc around the
/// ring. Reduce Motion keeps the halo still and replaces the arc with a
/// steady ring.
struct RecordButtonFace: View {
    let phase: RecordButtonPhase
    /// Microphone level, 0...1; read only while live.
    var level: CGFloat = 0
    var metrics: WFRecordControl.Metrics = .standard
    @Environment(\.colorScheme) private var colorScheme
    @WFReduceMotion private var reduceMotion
    @State private var isHovered = false

    private var ink: Color { ThemePalette.ink(colorScheme) }
    private var signal: Color { ThemePalette.signal(colorScheme) }
    private var clampedLevel: CGFloat { min(max(level, 0), 1) }
    private var isLifted: Bool { isHovered && phase.isEnabled }

    var body: some View {
        ZStack {
            if phase.isLive { halo }
            ring
            disc
            glyph
        }
        .frame(width: metrics.size, height: metrics.size)
        .contentShape(Circle())
        .onHover { isHovered = $0 }
        .animation(WFMotion.unlessReduced(WFMotion.snap, reduceMotion), value: phase)
        .animation(WFMotion.unlessReduced(WFMotion.snap, reduceMotion), value: isLifted)
    }

    static func haloDiameter(level: CGFloat, reduceMotion: Bool, metrics: WFRecordControl.Metrics = .standard) -> CGFloat {
        let level = min(max(level, 0), 1)
        let span = metrics.size - metrics.disc
        return reduceMotion ? metrics.size - span / 3 : metrics.disc + span * (0.18 + 0.82 * level)
    }

    static func haloOpacity(level: CGFloat, reduceMotion: Bool) -> Double {
        let level = Double(min(max(level, 0), 1))
        return reduceMotion ? 0.05 + 0.12 * level : 0.06 + 0.10 * level
    }

    // MARK: Layers

    /// A faint ink wash that grows from the disc to the frame edge with the
    /// voice. With Reduce Motion it keeps its size and the level changes only
    /// its strength.
    private var halo: some View {
        let diameter = Self.haloDiameter(level: clampedLevel, reduceMotion: reduceMotion, metrics: metrics)
        return Circle()
            .fill(ink.opacity(Self.haloOpacity(level: clampedLevel, reduceMotion: reduceMotion)))
            .frame(width: diameter, height: diameter)
            .animation(WFMotion.unlessReduced(WFMotion.level, reduceMotion), value: clampedLevel)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var ring: some View {
        let base = Circle().strokeBorder(lineWidth: metrics.ring)
        switch phase {
        case .ready:
            base.foregroundStyle(ink.opacity(isLifted ? 0.34 : 0.18))
        case .listening, .meeting:
            base.foregroundStyle(ink.opacity(0.18))
        case .connecting, .meetingConnecting, .working:
            if reduceMotion {
                base.foregroundStyle(ink.opacity(0.42))
            } else {
                ZStack {
                    base.foregroundStyle(ink.opacity(0.12))
                    ProgressArc(color: ink, lineWidth: metrics.ring + 0.5)
                }
            }
        case .unavailable:
            base.foregroundStyle(ink.opacity(0.10))
        }
    }

    private var disc: some View {
        Circle()
            .fill(ink)
            // A soft top light and a darker foot give the disc some depth;
            // the middle band stays the pure token color.
            .overlay(
                Circle().fill(LinearGradient(
                    stops: [
                        .init(color: Color.white.opacity(colorScheme == .dark ? 0.08 : 0.12), location: 0),
                        .init(color: Color.white.opacity(0), location: 0.4),
                        .init(color: Color.black.opacity(0), location: 0.6),
                        .init(color: Color.black.opacity(0.10), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                ))
            )
            .overlay(
                Circle().strokeBorder(LinearGradient(
                    colors: [Color.white.opacity(0.22), .clear],
                    startPoint: .top, endPoint: .center
                ), lineWidth: 1)
            )
            .frame(width: metrics.disc, height: metrics.disc)
            .shadow(color: shadowColor, radius: isLifted ? 5 : 2, y: isLifted ? 2 : 1)
            .scaleEffect(isLifted && !reduceMotion ? 1.04 : 1)
            .opacity(discOpacity)
    }

    private var shadowColor: Color {
        guard phase.isEnabled else { return .clear }
        return Color.black.opacity(colorScheme == .dark ? 0.0 : 0.22)
    }

    private var discOpacity: Double {
        switch phase {
        case .ready, .listening, .meeting, .meetingConnecting: 1
        case .connecting: 0.85
        case .working: 0.45
        case .unavailable: 0.3
        }
    }

    @ViewBuilder
    private var glyph: some View {
        let onDisc = ThemePalette.onInk(colorScheme)
        Group {
            if phase.showsStop {
                RoundedRectangle(cornerRadius: metrics.stopSquare / 4, style: .continuous)
                    .fill(signal)
                    .frame(width: metrics.stopSquare, height: metrics.stopSquare)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            } else {
                Image(systemName: symbol)
                    .font(.system(size: metrics.glyph, weight: .semibold))
                    .foregroundStyle(onDisc)
                    .contentTransition(.symbolEffect(.replace))
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .accessibilityHidden(true)
    }

    private var symbol: String {
        switch phase {
        case .ready, .connecting, .listening, .meeting, .meetingConnecting: "mic.fill"
        case .working: "waveform"
        case .unavailable: "mic.slash.fill"
        }
    }
}

/// A quarter arc that turns around the ring, driven by the display clock.
/// That clock keeps running in a window that is not on screen, so the arc
/// holds still there instead of redrawing for nobody.
private struct ProgressArc: View {
    let color: Color
    var lineWidth: CGFloat = 2
    @Environment(\.isWindowOnScreen) private var isWindowOnScreen

    var body: some View {
        TimelineView(.animation(paused: !isWindowOnScreen)) { context in
            let turns = context.date.timeIntervalSinceReferenceDate / WFRecordControl.spinPeriod
            Circle()
                .inset(by: lineWidth / 2 - 0.25)
                .trim(from: 0, to: 0.26)
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(turns.truncatingRemainder(dividingBy: 1) * 360))
        }
        .accessibilityHidden(true)
    }
}

/// The face, fed by the shared level meter only while it records in a
/// window that is on screen. The rest of the window never redraws at the
/// meter's rate, and a window that is closed, hidden or covered does not
/// redraw for the meter at all: its halo rests until it is seen again.
struct LiveRecordButtonFace: View {
    let phase: RecordButtonPhase
    var metrics: WFRecordControl.Metrics = .standard
    @StateObject private var feed = InputLevelFeed()
    @Environment(\.isWindowOnScreen) private var isWindowOnScreen

    var body: some View {
        RecordButtonFace(phase: phase, level: phase.isLive ? feed.level : 0, metrics: metrics)
            .onChange(of: phase.isLive && isWindowOnScreen, initial: true) { _, followsMeter in
                feed.isOn = followsMeter
            }
    }
}
