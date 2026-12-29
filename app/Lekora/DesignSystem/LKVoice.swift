import SwiftUI

/// Voice notes in the chat, and the bar shown while recording one (docs/voice.md).
public enum LKVoiceText {
    /// "0:07", "1:23"
    public static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return "\(total / 60):" + String(format: "%02d", total % 60)
    }
}

/// Waveform bars; the played part in full colour. Drag to pick a position (0…1).
public struct LKWaveform: View {
    private let levels: [Double]
    private let progress: Double
    private let color: Color
    private let onSeek: ((Double) -> Void)?

    public init(_ levels: [Double], progress: Double = 0, color: Color, onSeek: ((Double) -> Void)? = nil) {
        self.levels = levels.isEmpty ? Array(repeating: 0.15, count: 32) : levels
        self.progress = progress
        self.color = color
        self.onSeek = onSeek
    }

    public var body: some View {
        GeometryReader { geometry in
            HStack(alignment: .center, spacing: 2) {
                ForEach(levels.indices, id: \.self) { index in
                    Capsule()
                        .fill(color.opacity(Double(index) / Double(levels.count) < progress ? 1 : 0.3))
                        .frame(height: max(3, geometry.size.height * levels[index]))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard let onSeek, geometry.size.width > 0 else { return }
                onSeek(min(max(value.location.x / geometry.size.width, 0), 1))
            })
        }
    }
}

/// Something that shows how far a voice note has played: drawn again by itself as it plays, not the chat around
/// it. `position`: the player's while it plays this note, nil otherwise.
struct LKVoiceFollowing<Content: View>: View {
    @ObservedObject private var position: VoicePosition
    private let content: (Double) -> Content

    init(_ position: VoicePosition?, @ViewBuilder content: @escaping (Double) -> Content) {
        _position = ObservedObject(wrappedValue: position ?? VoicePosition.still)
        self.content = content
    }

    var body: some View { content(position.value) }
}

/// The recording bar, following the microphone by itself.
struct LKRecordingNow: View {
    @ObservedObject var meter: RecordingMeter
    let onStop: () -> Void

    var body: some View { LKRecordingBar(elapsed: meter.elapsed, levels: meter.levels, onStop: onStop) }
}

/// A voice note: play/pause, waveform (drag to skip around), length; what Hermes heard
/// underneath in small print, like Messages.
public struct LKVoiceBubble: View {
    private let voice: VoiceDetails
    private let fromUser: Bool
    private let transcript: String?
    private let isPlaying: Bool
    private let progress: Double
    private let loading: Bool
    private let onToggle: () -> Void
    private let onSeek: (Double) -> Void
    /// A coloured note (personality voice replies are burnt orange), with light text.
    private let fill: Color?
    /// A small line under it (e.g. why its audio can't play).
    private let note: String?
    /// Still arriving: the waveform shimmers until there's sound.
    private let live: Bool
    /// What was written, when the voice said it differently (personality voice).
    private let written: String?
    @State private var expanded = false
    @State private var showsWritten = false

    public init(_ voice: VoiceDetails, fromUser: Bool, transcript: String?, isPlaying: Bool, progress: Double,
                loading: Bool = false, fill: Color? = nil, note: String? = nil, live: Bool = false,
                written: String? = nil,
                onToggle: @escaping () -> Void, onSeek: @escaping (Double) -> Void) {
        self.written = written
        self.fill = fill
        self.note = note
        self.live = live
        self.voice = voice
        self.fromUser = fromUser
        self.transcript = transcript
        self.isPlaying = isPlaying
        self.progress = progress
        self.loading = loading
        self.onToggle = onToggle
        self.onSeek = onSeek
    }

    private var foreground: Color { fill != nil ? .white : fromUser ? LK.Palette.onAccent : LK.Palette.accent }

    /// Personality voice replies (owner's choice: burnt orange).
    public static let personalityColor = Color(red: 0.80, green: 0.36, blue: 0.13)

    public var body: some View {
        HStack {
            if fromUser { Spacer(minLength: LK.Size.bubbleSideMargin) }
            VStack(alignment: fromUser ? .trailing : .leading, spacing: 3) {
                HStack(spacing: LK.Spacing.sm) {
                    Button(action: onToggle) {
                        ZStack {
                            if loading {
                                ProgressView().tint(foreground)
                            } else {
                                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 17, weight: .semibold))
                                    .contentTransition(.symbolEffect(.replace))
                            }
                        }
                        .frame(width: 30, height: 30)
                        .foregroundStyle(foreground)
                        .padding(7)  // 44 pt to tap
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isPlaying ? "Pause voice note" : "Play voice note")
                    .padding(-7)  // and no more room than it had

                    LKWaveform(voice.waveform, progress: progress, color: foreground, onSeek: onSeek)
                        .frame(width: 150, height: 28)
                        .opacity(live && !isPlaying && progress == 0 ? 0.55 : 1)
                        .phaseAnimator(live && !isPlaying ? [0.6, 1.0] : [1.0]) { view, phase in
                            view.opacity(phase)
                        } animation: { _ in .easeInOut(duration: 0.7) }
                        .accessibilityHidden(true)

                    Text(LKVoiceText.duration(isPlaying || progress > 0 ? voice.duration * (1 - progress) : voice.duration))
                        .font(LK.Typography.caption.monospacedDigit())
                        .foregroundStyle(fill != nil ? Color.white.opacity(0.85) : fromUser ? LK.Palette.onAccent.opacity(0.85) : .secondary)
                        .frame(minWidth: 32, alignment: .trailing)
                }
                .padding(.horizontal, LK.Spacing.md)
                .padding(.vertical, LK.Spacing.sm)
                .background(fromUser ? AnyShapeStyle(LK.Surface.accent) : fill.map { AnyShapeStyle($0) } ?? AnyShapeStyle(LK.Surface.inset),
                            in: RoundedRectangle(cornerRadius: LK.Radius.bubble, style: .continuous))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Voice note, \(LKVoiceText.duration(voice.duration))")

                if let note {
                    Label(note, systemImage: "exclamationmark.triangle.fill")
                        .font(LK.Typography.caption)
                        .foregroundStyle(LK.Palette.warning)
                        .frame(maxWidth: 260, alignment: fromUser ? .trailing : .leading)
                }
                if let transcript, !transcript.isEmpty {
                    transcriptView(transcript)
                }
            }
            if !fromUser { Spacer(minLength: LK.Size.bubbleSideMargin) }
        }
    }
}

/// The mic inside the message bar (a waveform, as in Messages). Hold it briefly to start
/// recording (a ring fills meanwhile), so a stray tap does nothing; then let go and talk.
public struct LKFieldMicButton: View {
    public static let holdDuration: Double = 0.5
    private let label: String
    private let hint: String
    private let action: () -> Void
    @State private var fill: CGFloat = 0
    @State private var presses = 0

    public init(label: String = "Record voice note", hint: String = "Hold briefly to start recording",
                action: @escaping () -> Void) {
        self.label = label
        self.hint = hint
        self.action = action
    }

    public var body: some View {
        ZStack {
            Circle()
                .trim(from: 0, to: fill)
                .stroke(LK.Palette.danger, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .opacity(fill > 0 ? 1 : 0)
            Image(systemName: "waveform")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(fill > 0 ? AnyShapeStyle(LK.Palette.danger) : AnyShapeStyle(.secondary))
                .scaleEffect(1 + 0.15 * fill)
        }
        .frame(width: 32, height: 32)
        .padding(6)  // 44 pt to hold
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: Self.holdDuration, maximumDistance: 40) {
            fill = 0
            action()
        } onPressingChanged: { pressing in
            if pressing { presses += 1 }
            withAnimation(pressing ? .linear(duration: Self.holdDuration) : .spring(duration: 0.25)) {
                fill = pressing ? 1 : 0
            }
        }
        .sensoryFeedback(.selection, trigger: presses)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
        .accessibilityAction { action() }
        .padding(-6)  // and no more room than it had
    }
}

/// The whole message bar while recording: live red waveform, time, and the stop button.
/// No need to hold anything (as in Messages).
public struct LKRecordingBar: View {
    private let elapsed: TimeInterval
    private let levels: [Double]
    private let onStop: () -> Void

    public init(elapsed: TimeInterval, levels: [Double], onStop: @escaping () -> Void) {
        self.elapsed = elapsed
        self.levels = levels
        self.onStop = onStop
    }

    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Its parts at full size: at once with Reduce Motion.
    private var grown: Bool { appeared || reduceMotion }

    public var body: some View {
        HStack(spacing: LK.Spacing.md) {
            LKWaveform(Self.padded(levels), progress: 1, color: LK.Palette.danger)
                .frame(height: 30)
                .scaleEffect(x: 1, y: grown ? 1 : 0.2, anchor: .center)
                .animation(.easeOut(duration: 0.1), value: levels)
                .accessibilityHidden(true)
            Text(LKVoiceText.duration(elapsed))
                .font(LK.Typography.body.monospacedDigit())
                .lineLimit(1)
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)  // stays inside the bar
                .foregroundStyle(LK.Palette.danger)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(reduceMotion ? nil : .snappy, value: Int(elapsed))
            Button(action: onStop) {
                RoundedRectangle(cornerRadius: grown ? 3 : 7, style: .continuous)
                    .fill(LK.Palette.danger)
                    .frame(width: 14, height: 14)
                    .frame(width: 38, height: 38)
                    .background(LK.Palette.danger.opacity(0.25), in: Circle())
                    .scaleEffect(grown ? 1 : 0.4)
                    .padding(3)  // 44 pt to tap
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop recording")
            .padding(-3)  // and no more room than it had
        }
        .onAppear { withAnimation(LK.Motion.respecting(reduceMotion, .spring(duration: 0.45, bounce: 0.35))) { appeared = true } }
        .padding(.leading, LK.Spacing.lg)
        .padding(.trailing, LK.Spacing.xs + 2)
        .frame(height: 50)
        .glassEffect(LK.Glass.control, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording, \(LKVoiceText.duration(elapsed))")
    }

    /// The newest levels on the right, quiet bars before them while the recording is short.
    static func padded(_ levels: [Double], count: Int = 60) -> [Double] {
        let recent = Array(levels.suffix(count))
        return Array(repeating: 0.06, count: max(count - recent.count, 0)) + recent
    }
}

/// A recorded voice note waiting to go: × to throw it away; play it back, see how long it is,
/// "+" to record more onto the end, and Send (as in Messages).
public struct LKVoiceDraftBar: View {
    private let duration: TimeInterval
    private let waveform: [Double]
    private let isPlaying: Bool
    private let progress: Double
    private let busy: Bool
    private let onDiscard: () -> Void
    private let onToggle: () -> Void
    private let onSeek: (Double) -> Void
    private let onRecordMore: () -> Void
    private let onSend: () -> Void

    public init(duration: TimeInterval, waveform: [Double], isPlaying: Bool, progress: Double, busy: Bool = false,
                onDiscard: @escaping () -> Void, onToggle: @escaping () -> Void, onSeek: @escaping (Double) -> Void,
                onRecordMore: @escaping () -> Void, onSend: @escaping () -> Void) {
        self.duration = duration
        self.waveform = waveform
        self.isPlaying = isPlaying
        self.progress = progress
        self.busy = busy
        self.onDiscard = onDiscard
        self.onToggle = onToggle
        self.onSeek = onSeek
        self.onRecordMore = onRecordMore
        self.onSend = onSend
    }

    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Its parts at full size and in place: at once with Reduce Motion, where they only fade in.
    private var grown: Bool { appeared || reduceMotion }

    public var body: some View {
        HStack(spacing: LK.Spacing.sm) {
            Button(action: onDiscard) {
                Image(systemName: "xmark")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 30, height: 30)  // the same size as the + it replaces
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .scaleEffect(grown ? 1 : 0.3)
            .opacity(appeared ? 1 : 0)
            .offset(x: grown ? 0 : 24)
            .accessibilityLabel("Delete voice note")

            HStack(spacing: LK.Spacing.sm) {
                Button(action: onToggle) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 34, height: 34)
                        .background(.quaternary, in: Circle())
                        .padding(5)  // 44 pt to tap
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPlaying ? "Pause" : "Play back")
                .padding(-5)  // and no more room than it had

                LKWaveform(waveform, progress: progress, color: .primary, onSeek: onSeek)
                    .frame(height: 24)
                    .scaleEffect(x: 1, y: grown ? 1 : 0.2)
                    .opacity(appeared ? 1 : 0)
                    .animation(.linear(duration: 0.05), value: progress)
                    .accessibilityHidden(true)

                Button(action: onRecordMore) {
                    HStack(spacing: 3) {
                        Image(systemName: "plus").font(.system(size: 12, weight: .bold))
                        Text(LKVoiceText.duration(duration)).font(LK.Typography.subheadline.monospacedDigit())
                    }
                    .lineLimit(1)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // leaves room for the wave
                    .padding(.horizontal, LK.Spacing.sm + 2)
                    .frame(minHeight: 30)
                    .background(.quaternary, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityLabel("\(LKVoiceText.duration(duration)). Record more")

                Group {
                    if busy {
                        ProgressView().frame(width: 32, height: 32)
                    } else {
                        LKSendArrow(action: onSend)
                    }
                }
                .scaleEffect(grown ? 1 : 0.3)
                .opacity(appeared ? 1 : 0)
            }
            .padding(.leading, LK.Spacing.xs + 2)
            .padding(.trailing, LK.Spacing.xs + 2)
            .frame(height: 50)  // the same height as while recording: the chat doesn't shift
            .glassEffect(LK.Glass.control, in: Capsule())
        }
        // The capsule settles from the recording bar; then its parts spring in, the × last.
        .onAppear {
            withAnimation(LK.Motion.respecting(reduceMotion, .spring(duration: 0.5, bounce: 0.3).delay(0.05))) { appeared = true }
        }
    }
}

/// Under an agent's reply: hear it (or stop). Small, like the actions under a reply in other chat apps.
public struct LKListenButton: View {
    private let speaking: Bool
    private let loading: Bool
    private let action: () -> Void

    public init(speaking: Bool, loading: Bool = false, action: @escaping () -> Void) {
        self.speaking = speaking
        self.loading = loading
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Group {
                if loading {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: speaking ? "stop.circle.fill" : "speaker.wave.2")
                        .symbolEffect(.variableColor.iterative, isActive: speaking)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(speaking ? LK.Palette.accent : .secondary)
            .frame(width: 30, height: 24, alignment: .leading)
            .padding(.horizontal, 7)
            .padding(.vertical, 10)  // 44 pt to tap
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(speaking ? "Stop speaking" : "Listen")
        .padding(.horizontal, -7)
        .padding(.vertical, -10)  // and no more room than it had
    }
}

extension LKVoiceBubble {
    /// What was said, in small print: two lines with a chevron to open it all (as in Messages);
    /// for personality voice, the written reply one tap further.
    @ViewBuilder
    func transcriptView(_ transcript: String) -> some View {
        let alignment: HorizontalAlignment = fromUser ? .trailing : .leading
        VStack(alignment: alignment, spacing: 4) {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(transcript)
                        .lineLimit(expanded ? nil : 2)
                        .multilineTextAlignment(fromUser ? .trailing : .leading)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .font(LK.Typography.footnote)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Transcript: \(transcript)")
            .accessibilityHint(expanded ? "Shows less" : "Shows all of it")
            if expanded, let written, written != transcript {
                Button(showsWritten ? "Hide Written Reply" : "Show Written Reply") {
                    withAnimation(.snappy) { showsWritten.toggle() }
                }
                .font(LK.Typography.caption.weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(LK.Palette.accent)
                if showsWritten {
                    Text(written)
                        .font(LK.Typography.footnote)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .padding(LK.Spacing.sm)
                        .background(LK.Surface.inset, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
        .frame(maxWidth: 280, alignment: fromUser ? .trailing : .leading)
    }
}

// MARK: - The call screen (docs/live-calls.md, "The call screen")

/// What the call screen says: one big word or two, and a line under it. Pure, so it can be tested.
struct LKCallState: Equatable {
    enum Kind: Equatable {
        case connecting, reconnecting, listening, hearing, thinking, speaking, muted, needsYou, microphoneOff, failed
    }

    let kind: Kind
    /// Big, readable at arm's length.
    let title: String
    /// Under it: what the agent is doing, what you can do, or what went wrong.
    let words: String?
    /// How long it's been at it, once that's worth saying.
    var since: Date?
    /// Muted while the agent thinks or talks: said as well, whatever else is going on.
    var alsoMuted = false
    /// Hermes can't be reached, also while the big words say something else (a card, a reply still playing).
    private(set) var offline = false

    /// Working for longer than this: how long is shown.
    static let longWork: TimeInterval = 10

    init(phase: HandsFreeSession.Phase, muted: Bool, connected: Bool, agentName: String, liveVoice: Bool = false,
         activity: String? = nil, workingSince: Date? = nil, prompt: PromptCard? = nil, microphoneOff: Bool = false) {
        let doing = activity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if case .failed(let reason) = phase {
            if microphoneOff {
                self.init(.microphoneOff, "Microphone Is Off", "Allow it for Lekora in Settings, then call \(agentName) again.")
            } else {
                self.init(.failed, reason.hasPrefix("The call ended") ? "Call Ended" : "Call Didn't Start", reason)
            }
        } else if let prompt {
            // The card with the question and its buttons is on screen; the call goes on around it.
            self.init(.needsYou, LKPromptText.attention(for: prompt), Self.meanwhile(phase, muted: muted, connected: connected))
        } else if phase == .starting {
            self.init(.connecting, "Connecting…", nil)
        } else if phase == .speaking {
            let hint = !connected ? "Reconnecting to Hermes…" : liveVoice || muted ? nil : "Talk to interrupt"
            self.init(.speaking, "Speaking", hint, alsoMuted: muted)
        } else if !connected {
            self.init(.reconnecting, "Reconnecting…",
                      liveVoice || muted ? "\(agentName) can't hear you until it's back." : "What you say now goes to \(agentName) once it's back.")
        } else if phase == .thinking {
            self.init(.thinking, doing.isEmpty ? "Thinking" : "Working", doing.isEmpty ? nil : doing,
                      since: workingSince, alsoMuted: muted)
        } else if muted {
            self.init(.muted, "You're Muted", "\(agentName) can't hear you.")
        } else if phase == .hearing {
            self.init(.hearing, "Listening", "Hearing you")
        } else {
            self.init(.listening, "Listening", "Go ahead and talk")
        }
        offline = !connected && kind != .connecting && !isProblem
    }

    private init(_ kind: Kind, _ title: String, _ words: String?, since: Date? = nil, alsoMuted: Bool = false) {
        self.kind = kind
        self.title = title
        self.words = words
        self.since = since
        self.alsoMuted = alsoMuted
    }

    static let waiting = "Waiting for your answer"

    /// With a card waiting: what the call itself is doing.
    private static func meanwhile(_ phase: HandsFreeSession.Phase, muted: Bool, connected: Bool) -> String? {
        if !connected { return "Reconnecting…" }
        let now: String? = switch phase {
        case .starting: "Connecting…"
        case .speaking: "Speaking"
        case .thinking: waiting
        case .listening, .hearing: muted ? nil : "Listening"
        case .failed: nil
        }
        return [now, muted ? "You're muted" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    /// The line under the big words, with how long a longer task has been going.
    func detail(now: Date = Date()) -> String {
        var line = words ?? ""
        if let since, now.timeIntervalSince(since) >= Self.longWork {
            let time = LKVoiceText.duration(now.timeIntervalSince(since))
            line = line.isEmpty ? "For \(time)" : "\(line) \(time)"
        }
        if alsoMuted { line = line.isEmpty ? "You're muted" : "\(line)\nYou're muted" }
        return line
    }

    /// Beside the face, so the state never rests on colour alone.
    var symbol: String {
        switch kind {
        case .connecting: return "phone.fill"
        case .reconnecting: return "wifi.exclamationmark"
        case .listening, .hearing: return "ear.fill"
        case .thinking: return "ellipsis"
        case .speaking: return "speaker.wave.2.fill"
        case .muted, .microphoneOff: return "mic.slash.fill"
        case .needsYou: return "hand.raised.fill"
        case .failed: return "exclamationmark"
        }
    }

    var isProblem: Bool { kind == .failed || kind == .microphoneOff }

    /// How the call itself is doing, whoever is talking.
    enum Standing: Equatable { case connecting, on, reconnecting, microphoneOff, failed }

    var standing: Standing {
        switch kind {
        case .microphoneOff: return .microphoneOff
        case .failed: return .failed
        case .connecting: return .connecting
        default: return offline ? .reconnecting : .on
        }
    }

    /// What VoiceOver says by itself when the call gets here: trouble, and that `trouble` before is over. The
    /// microphone is open, so never "Listening", "Thinking" or "Speaking".
    func news(after trouble: Standing?) -> String? {
        switch standing {
        case .connecting: return nil
        case .on: return trouble.map { $0 == .reconnecting ? "Connected again" : "The call is on" }
        case .reconnecting: return "Reconnecting…"
        case .microphoneOff, .failed: return words.map { "\(title). \($0)" } ?? title
        }
    }
}

/// The agent's face in a call, with what surrounds it showing the state: rings that swell with your voice
/// (listening), an arc going round (thinking, connecting), waves going out (speaking), a dashed ring
/// (muted), a plain one (something wrong). With Reduce Motion the same shapes stand still.
struct LKCallFace: View {
    let id: String
    let palette: Int?
    let state: LKCallState
    /// Your voice. Not observed here: only the rings are drawn again with it (`LKCallRings`).
    let level: CallLevel

    private var tint: Color { LKAgentLook(id: id, palette: palette).top }
    private var working: Bool { state.kind == .thinking || state.kind == .speaking }
    private var away: Bool { state.isProblem || state.kind == .connecting || state.kind == .reconnecting }

    var body: some View {
        GeometryReader { space in
            let side = min(space.size.width, space.size.height, 330)
            let face = side * 0.62
            ZStack {
                around(face)
                LKAgentAvatar(id: id, palette: palette, size: face, working: working)
                    .opacity(away ? 0.55 : 1)
                    .overlay(alignment: .bottomTrailing) { badge(face) }
            }
            .frame(width: space.size.width, height: space.size.height)
        }
        .animation(.easeInOut(duration: 0.25), value: state.kind)
        .accessibilityHidden(true)
    }

    private func badge(_ face: CGFloat) -> some View {
        let size = max(face * 0.24, 24)
        let quiet = state.kind == .muted || away
        return Image(systemName: state.symbol)
            .font(.system(size: size * 0.46, weight: .bold))
            .foregroundStyle(state.isProblem || state.kind == .needsYou || !quiet ? LK.Brand.inkText : .primary)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: size, height: size)
            .background(state.isProblem || state.kind == .needsYou ? LK.Palette.warm : quiet ? LK.Canvas.card : tint, in: Circle())
            .overlay { Circle().strokeBorder(LK.Canvas.page, lineWidth: max(size * 0.07, 2)) }
    }

    @ViewBuilder
    private func around(_ face: CGFloat) -> some View {
        let base = face * 1.22
        switch state.kind {
        case .listening, .hearing:
            LKCallRings(level: level, tint: tint, hearing: state.kind == .hearing, base: base)
        case .thinking, .connecting, .reconnecting:
            Circle().stroke(tint.opacity(0.18), lineWidth: 6).frame(width: base, height: base)
            LKMoving(fps: 30) { time in
                Circle()
                    .trim(from: 0, to: 0.24)
                    .stroke(tint, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                    .rotationEffect(.degrees(time.map { $0.truncatingRemainder(dividingBy: 1.6) / 1.6 * 360 } ?? -133))
            }
            .frame(width: base, height: base)
        case .speaking:
            LKMoving(fps: 30) { time in
                ZStack {
                    ForEach(0..<3, id: \.self) { ring in
                        let out = ((time ?? 0) / 2.1 + Double(ring) / 3).truncatingRemainder(dividingBy: 1)
                        Circle()
                            .fill(tint.opacity(0.34 * (1 - out)))
                            .frame(width: base * (0.92 + out * 0.4), height: base * (0.92 + out * 0.4))
                    }
                }
            }
        case .muted:
            Circle().stroke(Color.secondary.opacity(0.6), style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [2, 10]))
                .frame(width: base, height: base)
        case .needsYou, .microphoneOff, .failed:
            Circle().stroke(LK.Palette.warm.opacity(0.7), lineWidth: 3).frame(width: base, height: base)
        }
    }
}

/// The rings around the face while it listens, swelling with your voice: the only part of the call screen that
/// follows the microphone, which reports up to about 47 times a second.
private struct LKCallRings: View {
    @ObservedObject var level: CallLevel
    let tint: Color
    let hearing: Bool
    let base: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ForEach(0..<3, id: \.self) { ring in
            let reach = CGFloat(ring) * 0.13
            Circle()
                .stroke(tint.opacity((hearing ? 0.9 : 0.55) - Double(ring) * 0.17), lineWidth: 3)
                .frame(width: base * (1 + reach), height: base * (1 + reach))
                .scaleEffect(reduceMotion ? 1 : 1 + CGFloat(level.value) * (0.04 + CGFloat(ring) * 0.04))
                .animation(.easeOut(duration: 0.12), value: level.value)
        }
    }
}

/// One of the call's smaller controls: what it is and what it's set to.
struct LKCallTile: View {
    let title: String
    let symbol: String
    let value: String
    var tint: Color = LK.Palette.accent

    /// `tall`: with room for a value on two lines.
    private func words(_ value: String, tall: Bool = false) -> some View {
        VStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 18, weight: .semibold)).foregroundStyle(tint).frame(height: 24)
            Text(title).font(LK.Typography.caption).foregroundStyle(.secondary).lineLimit(1)
            Text(value).font(LK.Typography.captionStrong).foregroundStyle(.primary)
                .lineLimit(2, reservesSpace: tall)
                .multilineTextAlignment(.center)
        }
    }

    var body: some View {
        ZStack {
            words(" ", tall: true).hidden()  // always this tall, so the screen doesn't jump with a longer name
            words(value)
        }
        .minimumScaleFactor(0.75)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // three side by side; press and hold shows it large
        .padding(.horizontal, 6)
        .padding(.vertical, 10)
        .frame(maxWidth: 150, maxHeight: .infinity)
        .background(LK.Canvas.card, in: RoundedRectangle(cornerRadius: LK.Radius.bubble, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .accessibilityShowsLargeContentViewer { Label("\(title): \(value)", systemImage: symbol) }
    }
}

/// The call screen: who it is, the agent's face, the state in big words, the smaller controls in one row,
/// and Mute and End, always there. A card waiting for your answer takes the middle, the face small above it.
struct LKCallScreen<Controls: View>: View {
    let agentId: String
    let agentName: String
    let palette: Int?
    let state: LKCallState
    let level: CallLevel
    let muted: Bool
    var prompt: PromptCard?
    var promptActions: LKPromptActions = .none
    let mute: () -> Void
    let end: () -> Void
    /// Starts it again, once it failed or ended.
    let callAgain: () -> Void
    @ViewBuilder let controls: Controls
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .largeTitle) private var bigText: CGFloat = 44
    /// The card that takes taps: one that just appeared doesn't yet, so a tap meant for what was there can't allow it.
    @State private var armedCard: String?
    /// The card whose title VoiceOver is on.
    @AccessibilityFocusState(for: .voiceOver) private var readCard: String?
    /// What was wrong with the call, until VoiceOver has said it's over.
    @State private var trouble: LKCallState.Standing?

    var body: some View {
        VStack(spacing: 0) {
            if let prompt, !state.isProblem { asking(prompt) } else { talking }
            bigButtons
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { wash }
        .sensoryFeedback(.warning, trigger: prompt?.id) { _, now in now != nil }
        .onChange(of: state.standing, initial: true) { _, standing in
            if let news = state.news(after: trouble) { LKSpoken.now(news) }
            switch standing {
            case .connecting: break  // trying again: not over yet
            case .on: trouble = nil
            case .reconnecting, .microphoneOff, .failed: trouble = standing
            }
        }
    }

    /// The agent's colour from the top, gone while you're muted or something's wrong.
    private var wash: some View {
        let colored = !(state.kind == .muted || state.isProblem || state.kind == .reconnecting)
        return ZStack {
            LK.Canvas.page
            LinearGradient(colors: [LKAgentLook(id: agentId, palette: palette).top.opacity(colorScheme == .dark ? 0.3 : 0.38), .clear],
                           startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.72))
                .opacity(colored ? 1 : 0.15)
                .animation(.easeInOut(duration: 0.3), value: colored)
        }
        .ignoresSafeArea()
    }

    private var talking: some View {
        VStack(spacing: 0) {
            Text(agentName)
                .font(LK.Typography.title)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, LK.Spacing.lg)
                .padding(.horizontal, LK.Spacing.xl)
            LKCallFace(id: agentId, palette: palette, state: state, level: level)
                .frame(minHeight: 110, maxHeight: .infinity)
                .padding(.vertical, LK.Spacing.sm)
            words
                .layoutPriority(1)
            row
                .padding(.top, LK.Spacing.lg)
        }
    }

    private var words: some View {
        VStack(spacing: LK.Spacing.xs) {
            Text(state.title)
                .font(.system(size: bigText, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.2), value: state.title)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                detail(state.detail(now: context.date))
            }
            if state.kind == .microphoneOff {
                #if canImport(UIKit)
                LKPillButton("Open Settings", systemImage: "gear", filled: true) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                #endif
            }
        }
        .padding(.horizontal, LK.Spacing.xl)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func detail(_ text: String) -> some View {
        let line = Text(text.isEmpty ? " " : text)  // nothing to say keeps its room as well
            .accessibilityHidden(text.isEmpty)
            .font(.title3)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .monospacedDigit()
        if state.isProblem {
            // All of what went wrong, however long.
            ViewThatFits(in: .vertical) {
                line
                ScrollView { line.frame(maxWidth: .infinity).padding(.bottom, LK.Spacing.xl) }
                    .lkFadedBottom()
                    .frame(minHeight: 90)
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        } else {
            line.lineLimit(typeSize.isAccessibilitySize ? 3 : 2, reservesSpace: !typeSize.isAccessibilitySize)  // the face doesn't jump as the words change
                .minimumScaleFactor(0.8)
                .truncationMode(typeSize.isAccessibilitySize ? .middle : .tail)  // how long it's been stays
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        }
    }

    private var row: some View {
        controls
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, LK.Spacing.lg)
    }

    /// The agent needs your answer: its card, whole, with its buttons (as in the chat).
    private func asking(_ card: PromptCard) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: LK.Spacing.md) {
                LKCallFace(id: agentId, palette: palette, state: state, level: level)
                    .frame(width: 92, height: 92)
                VStack(alignment: .leading, spacing: 2) {
                    Text(agentName).font(LK.Typography.subheadline.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                    Text(state.title).font(LK.Typography.title).lineLimit(2).minimumScaleFactor(0.7)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($readCard, equals: card.id)
                        .id(card.id)
                    // At the largest sizes the card needs the room more than words the title already says.
                    if let words = state.words, !words.isEmpty, !(typeSize.isAccessibilitySize && words == LKCallState.waiting) {
                        Text(words).font(LK.Typography.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, LK.Spacing.lg)
            .padding(.top, LK.Spacing.sm)
            ScrollView {
                VStack(spacing: LK.Spacing.lg) {
                    LKPromptCard(card, agentName: agentName, actions: promptActions)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // the answers in sight with the question
                        .allowsHitTesting(armedCard == card.id)
                        .id(card.id)
                        .padding(.trailing, -LK.Spacing.xl)  // without the chat's side margin
                        .padding(.horizontal, LK.Spacing.lg)
                    row
                }
                .padding(.top, LK.Spacing.md)
                .padding(.bottom, typeSize.isAccessibilitySize ? LK.Spacing.xl : LK.Spacing.md)
            }
            .lkFadedBottom(typeSize.isAccessibilitySize)
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
            .task(id: card.id) {
                try? await Task.sleep(nanoseconds: 800_000_000)
                if !Task.isCancelled { armedCard = card.id }
            }
        }
        // VoiceOver goes to what's asked, once it's on screen.
        .task(id: card.id) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if !Task.isCancelled { readCard = card.id }
        }
    }

    private var bigButtons: some View {
        HStack(spacing: 64) {
            if state.isProblem {
                // There's no call to mute or end.
                button("phone.fill", "Call Again", fill: LK.Palette.accent, glyph: LK.Palette.onAccent, action: callAgain)
                button("xmark", "Close", fill: LK.Canvas.card, glyph: .primary, action: end)
            } else {
                button(muted ? "mic.slash.fill" : "mic.fill", muted ? "Unmute" : "Mute",
                       fill: muted ? .primary : LK.Canvas.card, glyph: muted ? LK.Canvas.page : .primary, action: mute)
                button("phone.down.fill", "End", fill: LK.Palette.danger, glyph: .white, action: end)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.top, LK.Spacing.lg)
        .padding(.bottom, LK.Spacing.lg)
    }

    private func button(_ symbol: String, _ title: String, fill: Color, glyph: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: LK.Spacing.xs) {
                Image(systemName: symbol)
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(glyph)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 84, height: 84)
                    .background(fill, in: Circle())
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0 : 0.08), radius: 8, y: 3)
                Text(title).font(LK.Typography.subheadline.weight(.semibold)).foregroundStyle(.primary).fixedSize()
            }
            .frame(minWidth: 84)
            .contentShape(Rectangle())
        }
        .buttonStyle(.lkPressable)
        .accessibilityLabel(title)
    }
}

/// The smaller controls: who answers (the engine), and with your own agent its voice and its call model.
/// Drawn again only when one of them changes, so an open menu isn't disturbed by what goes on in the call.
struct LKCallControls: View, Equatable {
    let engines: LiveEngines?
    let engine: String
    /// "tts" or "personality"; nil without a Hermes voice to choose for.
    let style: String?
    /// The faster model for calls; "" = the agent's main model, nil = not known yet.
    let callModel: String?
    let pickEngine: (String) -> Void
    let pickStyle: (String) -> Void
    let pickModel: () -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.engines == b.engines && a.engine == b.engine && a.style == b.style && a.callModel == b.callModel
    }

    var body: some View {
        HStack(spacing: 10) {
            // Your agent's own voice, GPT-Live or Fish Live 3; switchable during the call (owner, 2026-11-22).
            Menu {
                ForEach(engines?.engines ?? []) { option in
                    Button { pickEngine(option.id) } label: {
                        if option.id == engine { Label(option.name, systemImage: "checkmark") } else { Text(option.name) }
                        if !option.available { Text(option.reason ?? "Not available") }
                    }
                    .disabled(!option.available)
                }
            } label: {
                LKCallTile(title: "Who Answers", symbol: "waveform.circle.fill", value: engines?.engines.first { $0.id == engine }?.name ?? "Your agent")
            }
            .buttonStyle(.plain)
            .accessibilityHint("Who you talk with: your agent itself, or a live voice that asks it")
            if engine == "agent" {
                if let style {
                    Menu {
                        Picker("Voice", selection: Binding(get: { style }, set: pickStyle)) {
                            Text("Plain Voice").tag("tts")
                            Text("Personality Voice").tag("personality")
                        }
                        .pickerStyle(.inline)
                    } label: {
                        LKCallTile(title: "Voice", symbol: "person.wave.2.fill", value: style == "personality" ? "Personality" : "Plain",
                                   tint: style == "personality" ? LK.Palette.warm : LK.Palette.accent)
                    }
                    .buttonStyle(.plain)
                }
                Button(action: pickModel) {
                    LKCallTile(title: "Call Model", symbol: "bolt.fill", value: callModel.map { $0.isEmpty ? "Main model" : LKCallModelSheet.short($0) } ?? "…")
                }
                .buttonStyle(.lkPressable)
                .accessibilityHint("The faster model this agent answers calls with")
            }
        }
    }
}
