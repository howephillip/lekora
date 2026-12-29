import Foundation

/// One bubble in the chat: either something this phone sent, or a message from the host.
public struct ChatEntry: Identifiable, Equatable, Codable {
    public enum Role: Equatable, Codable {
        case user
        case agent
        /// Hermes' own notices ("Gateway online…", "Background task finished…").
        case system
        /// An approval or question card from the agent (docs/prompts.md).
        case prompt
        /// A Delegated card: work the agent delegated, as a live tree (docs/delegation.md).
        case helpers
    }

    public enum Status: Equatable, Codable {
        case sending
        case sent
        case failed(String)
        /// The connection was lost while it was being sent: it may or may not have arrived
        /// (docs/message-delivery.md).
        case unconfirmed
        /// An agent reply still being written (live text from the host, not saved yet).
        case streaming
    }

    /// The `chat.send` envelope id for messages sent from this phone, or "seq-<n>" for host messages.
    public let id: String
    /// The chat it's in (`ChatKey`): the agent for its main chat. The instance can move a message to another one.
    public var profileId: String
    public var role: Role
    public var text: String
    /// Host sequence number; nil for our own messages until the host reports them back.
    public var seq: Int?
    public var status: Status
    /// When the host saved it (or when it was sent from here); nil for messages cached
    /// before hosts sent times.
    public var date: Date?
    /// For `.prompt` entries.
    public var card: PromptCard?
    /// Photos and files with the message (docs/files.md); nil = none.
    public var files: [ChatFile]?
    /// A voice note (its recording is `files[0]`), and what Hermes heard (docs/voice.md).
    public var voice: VoiceDetails?
    public var transcript: String?
    /// Voice mode: the reply in the agent's Hermes voice (its text is the transcript).
    public var spoken: [ChatFile]?
    /// Voice mode: tts | personality; why its audio couldn't be made.
    public var voicing: String?
    public var voiceProblem: String?
    /// The id its spoken parts arrive under (its own id when it was streamed).
    public var voiceKey: String?
    /// Personality voice: what was said (`text` is what was written).
    public var spokenText: String?
    /// An artifact made or changed (a card); on your own message, the artifact it's about.
    public var artifact: ArtifactCard?
    public var about: ArtifactCard?
    /// Your comments on the artifact's lines (a review).
    public var review: [ReviewComment]?
    /// The Hermes conversation it belongs to (nil: not known, or still live).
    public var session: String?
    /// For `.helpers` entries.
    public var delegation: HelpersTree?
    /// In a group chat: which agent said it (docs/group-chats.md).
    public var speaker: String?
    /// One of Hermes' own notices (`.system`), by group (docs/status-updates.md).
    public var notice: String?
    /// A turn taken in another app on this chat's conversation ("Desktop", …; docs/continuity.md).
    public var fromApp: String?

    public init(id: String, profileId: String, role: Role, text: String, seq: Int? = nil,
                status: Status = .sent, date: Date? = nil, card: PromptCard? = nil, files: [ChatFile]? = nil,
                voice: VoiceDetails? = nil, transcript: String? = nil, spoken: [ChatFile]? = nil,
                voicing: String? = nil, voiceProblem: String? = nil, voiceKey: String? = nil,
                spokenText: String? = nil, artifact: ArtifactCard? = nil, about: ArtifactCard? = nil,
                review: [ReviewComment]? = nil, session: String? = nil, delegation: HelpersTree? = nil,
                speaker: String? = nil, notice: String? = nil, fromApp: String? = nil) {
        self.fromApp = fromApp
        self.notice = notice
        self.speaker = speaker
        self.delegation = delegation
        self.session = session
        self.review = review
        self.artifact = artifact
        self.about = about
        self.voiceKey = voiceKey
        self.spokenText = spokenText
        self.spoken = spoken
        self.voicing = voicing
        self.voiceProblem = voiceProblem
        self.files = files
        self.voice = voice
        self.transcript = transcript
        self.id = id
        self.profileId = profileId
        self.role = role
        self.text = text
        self.seq = seq
        self.status = status
        self.date = date
        self.card = card
    }
}

/// Chat history across all profiles, in host order (`seq`); messages not saved by the host
/// yet (sending, live replies) come after.
///
/// Outgoing messages are added locally straight away. The host sends each one back with its
/// seq and `client_id` (the `chat.send` id); `applyIncoming` matches it to the local copy
/// instead of showing it twice, and updates any seq it has already seen.
public struct ChatTimeline: Equatable {
    public private(set) var entries: [ChatEntry] = []
    /// Chats whose whole history is here (no older page left on the host).
    public private(set) var completeProfiles: Set<String> = []

    public init() {}

    public init(entries: [ChatEntry], completeProfiles: Set<String> = []) {
        self.entries = entries
        self.completeProfiles = completeProfiles
    }

    /// The oldest saved message of an agent held here.
    public func oldestSeq(for profileId: String) -> Int? {
        entries.lazy.filter { $0.profileId == profileId }.compactMap(\.seq).first
    }

    public func newestSeq(for profileId: String) -> Int? {
        entries.reversed().lazy.filter { $0.profileId == profileId }.compactMap(\.seq).first
    }

    /// The host sent each agent's newest messages instead of what changed: drop the saved
    /// messages held here (unsent ones and live replies stay).
    public mutating func replaceSavedWithRecent() {
        entries.removeAll { $0.seq != nil }
        completeProfiles = []
    }

    /// Everything missed is here: what hasn't got to the instance yet goes below it, in the order it was written.
    public mutating func putUnsentLast() {
        let unsent = entries.filter { $0.role == .user && $0.seq == nil }
        guard !unsent.isEmpty else { return }
        entries.removeAll { $0.role == .user && $0.seq == nil }
        entries += unsent
    }

    /// A page of older messages from the host (scrolling up). `moves` false: a past conversation read for its
    /// words (`chat.history`), which says nothing about the chat a message held here is in.
    public mutating func applyPage(profileId: String, messages: [ChatMessageData], hasMore: Bool, moves: Bool = true) {
        for message in messages {
            applyIncoming(seq: message.seq, profileId: profileId, role: message.role,
                          text: message.text, clientId: message.client_id,
                          date: message.date, card: message.card, files: message.files,
                          voice: message.voice, transcript: message.transcript, spoken: message.spoken,
                          voicing: message.voicing, voiceProblem: message.voice_problem,
                          voiceKey: message.voice_key, spokenText: message.spoken_text,
                          artifact: message.artifact, about: message.about, review: message.review,
                          session: message.session, delegation: message.delegation, speaker: message.speaker,
                          notice: message.notice, fromApp: message.from_app, isPage: true, moves: moves)
        }
        if !hasMore { completeProfiles.insert(profileId) }
    }

    /// What the phone keeps between launches: saved messages only, the newest `perProfile` of each chat
    /// (`perExtraChat` of one beside an agent's main chat). A chat trimmed here is no longer complete.
    public func cacheSnapshot(perProfile: Int, perExtraChat: Int? = nil) -> ChatTimeline {
        var kept: [ChatEntry] = []
        var counts: [String: Int] = [:]
        var trimmed: Set<String> = []
        for entry in entries.reversed() where entry.seq != nil && entry.status != .streaming {
            let count = counts[entry.profileId, default: 0]
            if count >= (ChatKey(entry.profileId).isExtra ? perExtraChat ?? perProfile : perProfile) {
                trimmed.insert(entry.profileId)
                continue
            }
            counts[entry.profileId] = count + 1
            kept.append(entry)
        }
        return ChatTimeline(entries: kept.reversed(), completeProfiles: completeProfiles.subtracting(trimmed))
    }

    public func entries(for profileId: String) -> [ChatEntry] {
        entries.filter { $0.profileId == profileId }
    }

    /// Drops one chat's messages: a deleted group's, a removed chat's.
    public mutating func removeEntries(for profileId: String) {
        entries.removeAll { $0.profileId == profileId }
        completeProfiles.remove(profileId)
    }

    /// Drops a deleted agent's messages, of every chat (the host keeps them in its backup).
    public mutating func removeEntries(agent: String) {
        entries.removeAll { ChatKey.agent(of: $0.profileId) == agent }
        completeProfiles = completeProfiles.filter { ChatKey.agent(of: $0) != agent }
    }

    /// Drops a chat's saved messages: what hasn't got to the instance yet stays.
    public mutating func removeSaved(for profileId: String) {
        entries.removeAll { $0.profileId == profileId && $0.seq != nil }
        completeProfiles.remove(profileId)
    }

    /// Drops a deleted conversation's messages, whichever of the agent's chats holds them (the host keeps a copy).
    public mutating func removeEntries(for agent: String, session: String) {
        entries.removeAll { ChatKey.agent(of: $0.profileId) == agent && $0.session == session }
    }

    /// Puts a chat's messages in another one (`unsentOnly`: those the instance doesn't have yet).
    public mutating func move(from old: String, to new: String, unsentOnly: Bool = false) {
        for index in entries.indices where entries[index].profileId == old && (!unsentOnly || entries[index].seq == nil) {
            entries[index].profileId = new
        }
    }

    /// Live text of a reply being written. Empty text drops the bubble.
    public mutating func applyDraft(draftId: String, profileId: String, text: String, speaker: String? = nil) {
        if let index = entries.firstIndex(where: { $0.id == draftId && $0.profileId == profileId }) {
            guard entries[index].status == .streaming else { return }  // already saved: ignore late drafts
            if text.isEmpty {
                entries.remove(at: index)
            } else {
                entries[index].text = text
            }
            return
        }
        guard !text.isEmpty else { return }
        entries.append(ChatEntry(id: draftId, profileId: profileId, role: .agent, text: text,
                                 status: .streaming, date: Date(), speaker: speaker))
    }

    /// Live bubbles are previews: after a reconnect the host's replay is the truth.
    public mutating func dropUnfinishedReplies() {
        entries.removeAll { $0.status == .streaming }
    }

    public mutating func addOutgoing(id: String, profileId: String, text: String, files: [ChatFile]? = nil,
                                     voice: VoiceDetails? = nil, about: ArtifactCard? = nil, review: [ReviewComment]? = nil,
                                     date: Date = Date(), status: ChatEntry.Status = .sending) {
        entries.append(ChatEntry(id: id, profileId: profileId, role: .user, text: text,
                                 status: status, date: date, files: files, voice: voice, about: about, review: review))
    }

    /// One of our messages not on the instance yet: how it's doing, and its files (which get their real ids once uploaded).
    public mutating func updateOutgoing(id: String, status: ChatEntry.Status, files: [ChatFile]?) {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.seq == nil }) else { return }
        if entries[index].status != status { entries[index].status = status }
        if entries[index].files != files { entries[index].files = files }
    }

    /// The user deleted a message that never went out, or it was deleted on the instance since.
    public mutating func removeOutgoing(id: String) {
        entries.removeAll { $0.id == id && $0.seq == nil }
    }

    /// The agent couldn't take a saved message and it's being sent anew: this one is just a message again.
    public mutating func clearFailure(id: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }), case .failed = entries[index].status else { return }
        entries[index].status = .sent
    }

    public mutating func markSent(id: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }),
              entries[index].status == .sending else { return }
        entries[index].status = .sent
    }

    /// Returns false when `id` isn't one of our messages (e.g. an error about something else).
    @discardableResult
    public mutating func markFailed(id: String, reason: String) -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.role == .user }) else { return false }
        entries[index].status = .failed(reason)
        return true
    }

    /// - Parameter isPage: from a page of older messages, which may come before what's here.
    public mutating func applyIncoming(seq: Int, profileId: String, role: String, text: String,
                                       draftId: String? = nil, clientId: String? = nil,
                                       date: Date? = nil, card: PromptCard? = nil, files: [ChatFile]? = nil,
                                       voice: VoiceDetails? = nil, transcript: String? = nil,
                                       spoken: [ChatFile]? = nil, voicing: String? = nil, voiceProblem: String? = nil,
                                       voiceKey: String? = nil, spokenText: String? = nil,
                                       artifact: ArtifactCard? = nil, about: ArtifactCard? = nil,
                                       review: [ReviewComment]? = nil, session: String? = nil,
                                       delegation: HelpersTree? = nil, speaker: String? = nil,
                                       notice: String? = nil, fromApp: String? = nil, isPage: Bool = false,
                                       moves: Bool = true) {
        // Words from another app have numbers below zero, which two agents can both have.
        if let index = entries.firstIndex(where: {
            $0.seq == seq && (seq >= 0 || ChatKey.agent(of: $0.profileId) == ChatKey.agent(of: profileId))
        }) {
            // Seen before (replay) — or a correction the agent made after saving it, or it's in another chat now.
            // Another app's words go with their conversation to the chat it's opened in.
            let sameConversation = seq < 0 && session != nil && entries[index].session == session
            if moves || sameConversation, entries[index].profileId != profileId { entries[index].profileId = profileId }
            if entries[index].text != text { entries[index].text = text }
            if let files, entries[index].files != files { entries[index].files = files }
            if let voice, entries[index].voice != voice { entries[index].voice = voice }
            if let transcript, entries[index].transcript != transcript { entries[index].transcript = transcript }
            if let spoken, entries[index].spoken != spoken { entries[index].spoken = spoken }
            if let voicing, entries[index].voicing != voicing { entries[index].voicing = voicing }
            if let voiceProblem, entries[index].voiceProblem != voiceProblem { entries[index].voiceProblem = voiceProblem }
            if let spokenText, entries[index].spokenText != spokenText { entries[index].spokenText = spokenText }
            if let date, entries[index].date != date { entries[index].date = date }
            if let card, entries[index].card != card { entries[index].card = card }  // a card's new state
            if let artifact, entries[index].artifact != artifact { entries[index].artifact = artifact }
            if let about, entries[index].about != about { entries[index].about = about }
            if let review, entries[index].review == nil { entries[index].review = review }
            if let session, entries[index].session != session { entries[index].session = session }
            if let delegation, entries[index].delegation != delegation { entries[index].delegation = delegation }
            if let speaker, entries[index].speaker != speaker { entries[index].speaker = speaker }
            if let fromApp, entries[index].fromApp != fromApp { entries[index].fromApp = fromApp }
            if let notice, entries[index].notice != notice {
                // Recognised as one of Hermes' notices after it was saved (e.g. a board ping saved
                // as an agent reply before Lekora knew it; docs/status-updates.md).
                entries[index].notice = notice
                if role == "system", entries[index].role == .agent { entries[index].role = .system }
            }
            return
        }

        // The saved version of a live reply: replace the bubble in place.
        if let draftId,
           let index = entries.firstIndex(where: { $0.id == draftId && $0.seq == nil && $0.profileId == profileId }) {
            entries[index].seq = seq
            entries[index].text = text
            if let session { entries[index].session = session }
            if let speaker { entries[index].speaker = speaker }
            if let files { entries[index].files = files }
            if let spoken { entries[index].spoken = spoken }
            if let voicing { entries[index].voicing = voicing }
            if let notice {
                entries[index].notice = notice
                if role == "system" { entries[index].role = .system }
            }
            entries[index].status = .sent
            if let date { entries[index].date = date }
            settle(at: index)
            return
        }

        // Our own message coming back with its seq: by its chat.send id. By its text only when the host is so old
        // that it sends no id (then sent messages count as sent straight away): the same words from another phone
        // or app never pass for one that's still on its way.
        if role == "user", let index = entries.firstIndex(where: {
            guard $0.role == .user, $0.seq == nil else { return false }
            if let clientId { return $0.id == clientId }
            return $0.status == .sent && $0.profileId == profileId && $0.text == text
        }) {
            entries[index].seq = seq
            entries[index].profileId = profileId  // saved in the chat the instance says
            if let files { entries[index].files = files }
            if let about { entries[index].about = about }
            if let review, entries[index].review == nil { entries[index].review = review }
            if let session { entries[index].session = session }
            if let voice { entries[index].voice = voice }
            if let transcript { entries[index].transcript = transcript }
            if entries[index].status != .sent { entries[index].status = .sent }
            if let date { entries[index].date = date }
            settle(at: index)
            return
        }

        // A correction to a message older than what's held for an agent whose earlier
        // history isn't loaded: skip it rather than leave a gap (its page will carry it).
        if !isPage, !completeProfiles.contains(profileId),
           let oldest = oldestSeq(for: profileId), seq < oldest {
            return
        }

        let entry = ChatEntry(
            id: "seq-\(seq)",
            profileId: profileId,
            role: Self.role(role, card: card, delegation: delegation),
            text: text,
            seq: seq,
            date: date,
            card: card,
            files: files,
            voice: voice,
            transcript: transcript,
            spoken: spoken,
            voicing: voicing,
            voiceProblem: voiceProblem,
            voiceKey: voiceKey,
            spokenText: spokenText,
            artifact: artifact,
            about: about,
            review: review,
            session: session,
            delegation: delegation,
            speaker: speaker,
            notice: notice,
            fromApp: fromApp
        )
        entries.insert(entry, at: insertionIndex(for: seq))
    }

    private static func role(_ role: String, card: PromptCard?, delegation: HelpersTree? = nil) -> ChatEntry.Role {
        if card != nil { return .prompt }
        if delegation != nil { return .helpers }
        switch role {
        case "user": return .user
        case "system": return .system
        default: return .agent
        }
    }

    /// A card's status as the host reported it after an answer (before its update arrives).
    public mutating func setCardStatus(cardId: String, status: String) {
        guard let index = entries.firstIndex(where: { $0.card?.id == cardId }),
              entries[index].card?.status != status else { return }
        entries[index].card?.status = status
    }

    /// Where a saved message goes: before the first saved message with a higher seq;
    /// otherwise at the end.
    private func insertionIndex(for seq: Int) -> Int {
        entries.firstIndex(where: { ($0.seq ?? Int.min) > seq }) ?? entries.count
    }

    /// A message that just got its seq moves into host order if it's out of place
    /// (e.g. sent while another agent's reply was already being saved). In place, it stays above
    /// messages written after it that are still on their way.
    private mutating func settle(at index: Int) {
        guard let seq = entries[index].seq else { return }
        let inPlace = entries[..<index].allSatisfy { ($0.seq ?? Int.min) < seq }
            && entries[(index + 1)...].allSatisfy { ($0.seq ?? Int.max) > seq }
        guard !inPlace else { return }
        let entry = entries.remove(at: index)
        entries.insert(entry, at: insertionIndex(for: seq))
    }
}

/// A chat's Status Updates setting (docs/status-updates.md): how many of Hermes' own notices show.
/// The instance keeps every notice, tagged by group; the phone only hides them, so All brings
/// them back.
public enum StatusUpdates {
    public static let minimal = "minimal"
    public static let all = "all"
    /// The group Minimal still shows: failures, and anything that needs the user's decision.
    public static let important = "important"

    /// Hidden in this chat: a tagged notice other than an important one, while the chat is Minimal
    /// (the default, also before the instance has said).
    public static func hides(_ entry: ChatEntry, setting: String?) -> Bool {
        guard entry.role == .system, let notice = entry.notice, notice != important else { return false }
        return setting != all
    }
}
