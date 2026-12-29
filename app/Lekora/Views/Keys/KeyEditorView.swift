import SwiftUI

/// Type or paste a key (docs/keys.md): a new value for one that's listed, or a key of your own. The field is
/// always hidden, and what's in it lives only here: closing, locking or leaving Lekora throws it away.
struct KeyEditorView: View {
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var model: KeysModel
    var said: (String) -> Void = { _ in }

    @State private var value = ""
    /// What you're calling a key of your own: kept here while you type, and put by in the draft for after a lock.
    @State private var typed = ""
    /// Keep what was typed over the computer's tidier name.
    @State private var useTyped = false
    /// The category chosen over the computer's suggestion.
    @State private var picked: String?
    /// Asked when the name is taken: true a second key beside it, false in its place, nil not answered.
    @State private var second: Bool?
    /// Save was tapped before the computer had said what the name is.
    @State private var waiting = false
    /// "This replaces it for every agent": asked before different keys are written over.
    @State private var confirming = false
    /// "Who can use it" opened to the agents.
    @State private var picking = false
    @State private var saving = false
    @State private var problem: String?
    @FocusState private var typingName: Bool
    @FocusState private var typingValue: Bool

    /// Kept while the sheet slides away, so its words don't empty.
    @State private var last: KeyDraft?

    private var draft: KeyDraft { model.draft ?? last ?? KeyDraft() }
    private var isOwnNew: Bool { draft.key == nil }
    private var label: String { KeysText.label(typed) }
    private var naming: KeyNaming {
        KeyNaming(label: label, answer: model.checked(label), useTyped: useTyped, picked: picked)
    }
    /// The computer has said what the name is, or that it can't.
    private var settled: Bool { model.checked(label) != nil || model.nameChecks[label] == .noAnswer }
    /// Why the computer won't have these words as a name.
    private var refusal: String? {
        if case .refused(let why) = model.nameChecks[label] { return why }
        return nil
    }
    /// The agents that already have a key under a new name of your own: replace it, or add a second?
    private var takenFor: [String] {
        guard isOwnNew, settled, let held = model.key(naming.name) else { return [] }
        return KeysList.holders(held, among: allowed(for: held))
    }
    /// What it's saved as, and what your lists call it.
    private var target: (name: String, title: String) {
        if let key = draft.key { return (key.name, key.label) }
        if second == true, !takenFor.isEmpty {
            return KeyNaming.another(naming.name, naming.title) { name in
                model.key(name).map { !KeysList.holders($0, among: model.agents).isEmpty } ?? false
            }
        }
        return (naming.name, naming.title)
    }
    private var name: String { target.name }
    /// Where a key of your own will be listed. Not asked about a name Hermes lists itself: that has its place.
    private var category: String? {
        guard isOwnNew, existing?.isOwn != false else { return nil }
        return naming.category
    }
    /// The key as it is now; for a name of your own, the one that already has it.
    private var existing: HermesKey? { model.key(name) ?? draft.key }
    private var onlyOne: Bool { existing?.one_agent == true }

    /// Every agent is ticked to begin with (a chat app token: one); "Who can use it" unticks.
    private var chosen: [String] {
        model.agents.count > 1 ? model.agents.filter(draft.agents.contains) : model.agents
    }

    /// Those chosen whose `key` can be changed.
    private func allowed(for key: HermesKey?) -> [String] {
        key.map { KeysList.writable($0, among: chosen) } ?? chosen
    }

    private var sending: [String] { allowed(for: existing) }

    private var ready: Bool {
        !KeysText.sent(value).isEmpty && KeysText.valueProblem(value, for: name) == nil
            && (!isOwnNew || (KeysText.labelFits(label) && refusal == nil))
            && (takenFor.isEmpty || second != nil)
            && !sending.isEmpty && (!onlyOne || sending.count == 1)
    }

    private var title: String {
        if isOwnNew { return "Add Your Own" }
        let has = existing.map { !KeysList.holders($0, among: model.agents).isEmpty } ?? false
        return has ? "Replace Key" : "Add Key"
    }

    var body: some View {
        NavigationStack {
            LKPage {
                if let problem { LKNotice(.warning, problem) }
                LKRowsCard {
                    if isOwnNew { nameField }
                    valueField
                }
                if !takenFor.isEmpty, !saving, model.draft != nil { replaceOrAdd }
                if model.agents.count > 1 { who }
                if let existing {
                    let locked = chosen.filter { !sending.contains($0) }
                    if !locked.isEmpty { LKNotice(.info, KeysText.managed(locked.map(gateway.agentName))) }
                }
            }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { close() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving || waiting {
                        ProgressView().accessibilityLabel(saving ? "Saving" : "Checking the name")
                    } else {
                        Button("Save") { save() }
                            .disabled(!ready || !gateway.isOnline)
                    }
                }
            }
        }
        .alert(KeysText.replaceTitle(whom), isPresented: $confirming) {
            Button("Replace") { store(confirmed: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(KeysText.replaces(whom))
        }
        // Only Cancel and Save close it: a swipe could lose a key just pasted.
        .interactiveDismissDisabled()
        .onChange(of: model.draft, initial: true) { _, now in
            if let now { last = now } else { value = "" }
        }
        .onAppear { typed = draft.name }  // the sheet again, after the lock
        .onChange(of: label) { _, _ in
            useTyped = false
            picked = nil
        }
        // Another name: the question is asked afresh.
        .onChange(of: naming.name) { _, _ in second = nil }
        // Leaving the name field, however that happens, asks about it.
        .onChange(of: typingName) { _, typing in
            guard !typing else { return }
            keepName()
            askAboutName()
        }
        .onChange(of: model.isUnlocked) { _, unlocked in if !unlocked { value = "" } }
        .onDisappear {
            keepName()  // the lock takes the sheet: the name is there again, the key isn't
            value = ""
        }
    }

    private var whom: String { KeysText.whom(sending.map(gateway.agentName), of: model.agents.count) }

    private var nameField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Name").font(LK.Typography.subheadline.weight(.semibold))
            Text(KeysText.ownNameWords).font(LK.Typography.footnote).foregroundStyle(.secondary)
            // Nothing is changed as you type: rewriting a field under fast typing loses letters.
            TextField("Hostinger, garage door", text: $typed)
                .focused($typingName)
                .textContentType(.oneTimeCode)  // beside a hidden field it's taken for a username: no Passwords bar
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.next)
                .onSubmit { typingValue = true }
                .accessibilityLabel("Name")
                .padding(.horizontal, 12)
                .frame(minHeight: 48)
                .background(LK.Surface.inset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture { typingName = true }
            if let words = KeysText.labelProblem(typed) ?? refusal { complaint(words) } else { knownAs }
        }
        .padding(.vertical, 12)
    }

    /// What agents will know it as, and the way back to your own words.
    @ViewBuilder
    private var knownAs: some View {
        switch model.nameChecks[label] {
        case .asking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(KeysText.checkingName)
            }
            .font(LK.Typography.footnote)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        case .answered, .noAnswer:
            Text(KeysText.savesAs(target.name, target.title))
                .font(LK.Typography.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let category { categoryPicker(category) }
            if naming.offersTyped {
                Button(useTyped ? "Use \u{201C}\(model.checked(label)?.title ?? "")\u{201D}" : KeysText.useTyped) {
                    useTyped.toggle()
                }
                .font(LK.Typography.footnote.weight(.semibold))
                .foregroundStyle(LK.Palette.accent)
                .buttonStyle(.borderless)
                .frame(minHeight: 32)
                .disabled(saving)
            }
        case .refused, nil:
            EmptyView()
        }
    }

    /// The suggested category, already chosen; a tap changes it. Never something Save waits for.
    private func categoryPicker(_ current: String) -> some View {
        Menu {
            Picker("Category", selection: Binding(get: { current }, set: { picked = $0 })) {
                ForEach(KeysList.categories, id: \.id) { Text($0.title).tag($0.id) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 4) {
                Text("Category: \(KeysList.categoryTitle(current))").multilineTextAlignment(.leading)
                Image(systemName: "chevron.up.chevron.down").imageScale(.small).accessibilityHidden(true)
            }
            .font(LK.Typography.footnote.weight(.semibold))
            .foregroundStyle(LK.Palette.accent)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .disabled(saving)
    }

    @ViewBuilder
    private var replaceOrAdd: some View {
        LKNotice(.warning, KeysText.alreadySaved(naming.title, takenFor.map(gateway.agentName)))
        LKRowsCard {
            choice(KeysText.replaceIt, on: second == false) { second = false }
            choice(KeysText.addSecond, on: second == true) { second = true }
        }
    }

    private func choice(_ words: String, on: Bool, pick: @escaping () -> Void) -> some View {
        Button {
            LKKeyboard.dismiss()
            pick()
        } label: {
            HStack(spacing: LK.Spacing.md) {
                Text(words).foregroundStyle(.primary)
                Spacer()
                mark(on)
            }
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func mark(_ on: Bool) -> some View {
        Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title3)
            .foregroundStyle(on ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(.tertiary))
    }

    private var valueField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(existing?.label ?? "Key").font(LK.Typography.subheadline.weight(.semibold))
            Text("Paste or type it. It isn't shown, here or later.")
                .font(LK.Typography.footnote).foregroundStyle(.secondary)
            HStack(spacing: LK.Spacing.sm) {
                Image(systemName: "key.fill").imageScale(.small).foregroundStyle(.secondary).accessibilityHidden(true)
                SecureField("Key", text: $value)
                    .focused($typingValue)
                    .keyboardType(.asciiCapable)
                    .vaultTyping()  // nothing capitalised or corrected, and no offer to save it in Apple's Passwords
                    .privacySensitive()
                    .accessibilityLabel("Key")
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 48)
            .background(LK.Surface.inset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { typingValue = true }
            if let words = KeysText.valueProblem(value, for: name) { complaint(words) }
        }
        .padding(.vertical, 12)
    }

    private func complaint(_ words: String) -> some View {
        Label(words, systemImage: "exclamationmark.circle.fill").font(LK.Typography.footnote).foregroundStyle(LK.Palette.warning)
    }

    /// Who gets it: one quiet row, never a step you have to take. A chat app token shows its one-of choice.
    @ViewBuilder
    private var who: some View {
        if onlyOne {
            LKSectionTitle("Which Agent")
            LKRowsCard {
                ForEach(gateway.profiles) { profile in
                    let id = profile.profile_id
                    let on = draft.agents == [id]
                    Button { model.draft?.agents = [id] } label: {
                        HStack(spacing: LK.Spacing.md) {
                            LKAgentAvatar(id: id, palette: gateway.avatarPalettes[id], size: 32)
                            Text(profile.name).foregroundStyle(.primary)
                            Spacer()
                            mark(on)
                        }
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            LKSectionNote(KeysText.onePerBot)
        } else {
            LKRowsCard {
                Button {
                    LKKeyboard.dismiss()
                    picking.toggle()
                } label: {
                    LKFactLabel(title: "Who can use it", symbol: "person.2",
                                value: KeysText.whoCan(chosen.map(gateway.agentName), of: model.agents.count),
                                tint: nil,
                                glyph: picking ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(.plain)
                .accessibilityValue(picking ? "Open" : "Closed")
            }
            if picking {
                LKAgentPicker(gateway: gateway, chosen: Binding(get: { draft.agents }, set: { model.draft?.agents = $0 }))
            }
            if chosen.isEmpty { LKSectionNote("Choose at least one agent.") }
        }
    }

    private func close() {
        value = ""
        model.draft = nil
    }

    private func keepName() {
        if isOwnNew, model.draft != nil, model.draft?.name != typed { model.draft?.name = typed }
    }

    private func askAboutName() {
        guard isOwnNew, model.draft != nil else { return }
        let asked = label
        Task { await model.checkName(asked) }
    }

    /// The name is asked about before anything is saved under it. If it turns out to be taken, that's asked first.
    private func save() {
        guard ready, !waiting else { return }
        guard isOwnNew, !settled else { return store() }
        let asked = label, secret = value
        waiting = true
        LKKeyboard.dismiss()
        Task {
            await model.checkName(asked)
            waiting = false
            // Closed, locked or changed meanwhile: nothing is saved until Save is tapped again.
            guard model.draft != nil, model.isUnlocked, label == asked, value == secret, settled else { return }
            store()
        }
    }

    private func store(confirmed: Bool = false) {
        guard ready else { return }
        if !confirmed, !onlyOne, let existing, KeysList.differs(existing, among: sending) {
            LKKeyboard.dismiss()
            confirming = true
            return
        }
        let key = name, secret = KeysText.sent(value), agents = sending
        let called = isOwnNew ? target.title : nil
        let listedUnder = category
        saving = true
        problem = nil
        LKKeyboard.dismiss()
        Task {
            defer { saving = false }
            do {
                let change = try await model.save(key, value: secret, for: agents, label: called, group: listedUnder)
                if (change.changed ?? []).isEmpty, let failure = change.failed?.first {
                    problem = KeysText.failed(change.key.label, gateway.agentName(failure.profile_id), failure.reason)
                    return
                }
                close()
                said(change.restart?.isEmpty == false ? "Saved. Restart Hermes to finish."
                     : change.failed?.isEmpty == false ? "Saved, but not for every agent."
                     : called.map { KeysText.savedAs(key, $0) } ?? "Key saved")
            } catch is KeysModel.Locked {
            } catch {
                problem = OneAdd.replyLost(error) ? KeysText.lostSaving : KeysText.problem(error)
                await model.load()
            }
        }
    }
}
