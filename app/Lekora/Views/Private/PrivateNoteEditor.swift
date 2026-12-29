import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// New Text File and Edit Text File in a private project: the ordinary `ProjectNoteEditor`'s page, but nothing is
// written on the phone (no draft, no temporary file), and a copy made here stays on this iPhone for a minute. So
// what's typed and not saved goes when Private locks.

/// The editor's file: nil for a new one.
struct PrivateNoteTarget: Identifiable {
    let id = UUID()
    let file: PrivateFile?
}

struct PrivateNoteEditor: View {
    @ObservedObject var client: PrivateClient
    let projectId: String
    /// nil: a new one.
    let file: PrivateFile?

    private enum Stage: Equatable {
        case loading
        case ready
        case failed(String, retry: Bool)
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var stage: Stage
    @State private var name: String
    @State private var text = ""
    /// The words as they were when opened.
    @State private var opened = ""
    @State private var saving = false
    @State private var problem: String?
    @State private var asking = false
    /// The file being edited isn't in the project any more: Save keeps the words as a new one.
    @State private var originalGone = false
    /// A new file's Save went unanswered: the files there were before it, to tell whether it arrived.
    @State private var before: Set<String>?
    /// Goes up to put the keyboard in the words.
    @State private var toWords = 0
    @State private var typingWords = false
    /// At very large text: how tall the notices and name above the words are.
    @State private var headerHeight: CGFloat = 0
    @FocusState private var naming: Bool

    init(client: PrivateClient, projectId: String, file: PrivateFile?) {
        self.client = client
        self.projectId = projectId
        self.file = file
        _stage = State(initialValue: file == nil ? .ready : .loading)
        _name = State(initialValue: file?.name ?? "")
    }

    private var savedName: String { ProjectNote.fileName(for: name, replacing: file?.name) }

    private var blank: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var changed: Bool {
        guard stage == .ready else { return false }
        if let file { return text != opened || name != file.name }
        return !blank || !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSave: Bool {
        stage == .ready && !saving && !blank && (file == nil || changed || originalGone)
    }

    var body: some View {
        NavigationStack {
            content
                .background(LK.Canvas.page.ignoresSafeArea())
                .lkBottomBar {
                    if stage == .ready {
                        LKPrimaryButton(saving ? "Saving…" : "Save") { save() }
                            .disabled(!canSave)
                    }
                }
                .navigationTitle(file == nil ? "New Text File" : "Edit Text File")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            if changed { asking = true } else { dismiss() }
                        }
                        .disabled(saving)
                        .confirmationDialog(file == nil ? "Discard what you typed?" : "Discard your changes?",
                                            isPresented: $asking, titleVisibility: .visible) {
                            Button(file == nil ? "Discard" : "Discard Changes", role: .destructive) { dismiss() }
                            Button("Keep Editing", role: .cancel) {}
                        }
                    }
                }
        }
        .privateTyping()
        .interactiveDismissDisabled(changed || saving)
        #if os(iOS)
        // A swipe down that's held back asks the same question as Cancel.
        .background(SwipeDownWatch(held: changed || saving) { if !saving { asking = true } })
        #endif
        .task { await load() }
        .onAppear { if file == nil { toWords += 1 } }
    }

    @ViewBuilder
    private var content: some View {
        switch stage {
        case .loading:
            LKLoading()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let why, let retry):
            ScrollView {
                VStack(spacing: LK.Spacing.lg) {
                    LKNotice(.warning, why)
                    if retry {
                        LKSecondaryButton("Try Again") {
                            stage = .loading
                            Task { await load() }
                        }
                    }
                }
                .padding(LK.Spacing.lg)
            }
        case .ready:
            if typeSize.isAccessibilitySize {
                GeometryReader { space in
                    VStack(spacing: LK.Spacing.sm) {
                        if showsName || problem != nil {
                            ScrollView {
                                VStack(spacing: LK.Spacing.md) { header }
                                    .padding(.horizontal, LK.Spacing.lg)
                                    .padding(.vertical, LK.Spacing.xs)
                                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { headerHeight = $0 }
                            }
                            .scrollBounceBehavior(.basedOnSize)
                            .frame(height: min(headerHeight, space.size.height * 0.6))
                        }
                        editor.padding(.horizontal, LK.Spacing.lg)
                    }
                    .padding(.top, LK.Spacing.xs)
                }
            } else {
                VStack(spacing: LK.Spacing.md) {
                    header
                    editor
                }
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.top, LK.Spacing.sm)
            }
        }
    }

    /// At very large text the name makes way while the words are typed.
    private var showsName: Bool { !typeSize.isAccessibilitySize || !typingWords }

    @ViewBuilder
    private var header: some View {
        if let problem { LKNotice(.warning, problem) }
        if showsName { nameCard }
    }

    private var nameCard: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            TextField(file?.name ?? ProjectNote.defaultName, text: $name, axis: .vertical)
                .font(LK.Typography.title)
                .focused($naming)
                .submitLabel(.next)
                .onSubmit { toWords += 1 }
                // A field that wraps can take a new line (Return, or pasted): a name has none, and Return moves on.
                .onChange(of: name) { old, new in
                    guard new.contains(where: \.isNewline) else { return }
                    let pasted = new.count > old.count + 1
                    name = new.split(whereSeparator: \.isNewline).joined(separator: pasted ? " " : "")
                    if !pasted { toWords += 1 }
                }
                .disabled(saving)
                .accessibilityLabel("Name")
            Text("Saved as \(savedName). Unsaved words are lost if you leave Lekora.")
                .font(LK.Typography.footnote)
                .foregroundStyle(LK.Palette.quietText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .lkSoftCard()
    }

    private var editor: some View {
        words
            .accessibilityHint(text.isEmpty ? "Type or paste here" : "")
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("Type or paste here")
                        .font(LK.Typography.body)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 8)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .padding(LK.Spacing.sm)
            .background(LK.Canvas.card, in: RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
    }

    @ViewBuilder
    private var words: some View {
        #if canImport(UIKit)
        PrivateTextEditor(text: $text, typing: $typingWords, focusRequest: toWords, editable: !saving)
        #else
        TextEditor(text: $text)
            .font(LK.Typography.body)
            .scrollContentBackground(.hidden)
            .disabled(saving)
            .accessibilityLabel("Text")
        #endif
    }

    private func load() async {
        guard let file, stage == .loading else { return }
        let tooLong = Stage.failed("This file is too long to edit on the phone.", retry: false)
        guard file.size <= ProjectNote.maxEditBytes else { return show(tooLong) }
        do {
            let data = try await client.data(for: file)
            guard data.count <= ProjectNote.maxEditBytes else { return show(tooLong) }
            guard let words = ProjectNote.text(from: data) else {
                return show(.failed("This file isn't plain text, so it can't be edited here.", retry: false))
            }
            text = words
            opened = words
            stage = .ready
        } catch {
            guard !Task.isCancelled else { return }
            show(.failed("Couldn't open this file. \(PrivateWords.reason(error))", retry: true))
        }
    }

    private func show(_ failure: Stage) {
        stage = failure
        if case .failed(let why, _) = failure { announce(why) }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        problem = nil
        let saveAs = savedName
        let data = Data(text.utf8)
        var replacing = originalGone ? nil : file?.file_id
        Task {
            defer { saving = false }
            do {
                // An earlier try that did arrive (the answer was lost) is written over, so it isn't added twice.
                if replacing == nil, let before {
                    try await client.openProject(projectId)
                    replacing = client.projectFiles[projectId]?.first {
                        !before.contains($0.file_id) && $0.name == saveAs && $0.isEditableText
                    }?.file_id
                }
                if replacing == nil { before = Set((client.projectFiles[projectId] ?? []).map(\.file_id)) }
                try await client.upload(data, name: saveAs, mime: ProjectNote.mime(for: saveAs), toProject: projectId,
                                        replacing: replacing)
                dismiss()
            } catch {
                var failure = "Couldn't save. \(PrivateWords.reason(error)) Your words are still here."
                if replacing != nil, (error as? PrivateError)?.code == "UNKNOWN_FILE",
                   (try? await client.openProject(projectId)) != nil,
                   client.projectFiles[projectId]?.contains(where: { $0.file_id == replacing }) == false {
                    originalGone = true
                    before = nil
                    failure = "This file was changed or removed since you opened it. "
                        + "Tap Save again to keep your words as a new file."
                }
                problem = failure
                announce(failure)
            }
        }
    }

    private func announce(_ words: String) {
        AccessibilityNotification.Announcement(words).post()
    }
}

#if canImport(UIKit)
/// A plain text view for private words. The keyboard neither corrects nor learns, there are no Writing Tools, Look
/// Up, Translate, Share or dragging out, and Copy and Cut stay on this iPhone for a minute (as in private chats).
final class PrivateTextBox: UITextView {
    var board: UIPasteboard = .general
    private var focusWhenShown = false

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        autocorrectionType = .no
        spellCheckingType = .no
        inlinePredictionType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        writingToolsBehavior = .none
        textDragInteraction?.isEnabled = false
        font = .preferredFont(forTextStyle: .body)
        adjustsFontForContentSizeCategory = true
        backgroundColor = .clear
        keyboardDismissMode = .interactive
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var chosen: String? {
        guard let range = selectedTextRange, !range.isEmpty else { return nil }
        return text(in: range)
    }

    override func copy(_ sender: Any?) {
        if let chosen { LKCopyMenu.copy(chosen, isPrivate: true, to: board) }
    }

    override func cut(_ sender: Any?) {
        guard isEditable, chosen != nil, let range = selectedTextRange else { return }
        copy(sender)
        replace(range, withText: "")
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        let allowed = [#selector(UIResponderStandardEditActions.copy(_:)),
                       #selector(UIResponderStandardEditActions.cut(_:)),
                       #selector(UIResponderStandardEditActions.paste(_:)),
                       #selector(UIResponderStandardEditActions.select(_:)),
                       #selector(UIResponderStandardEditActions.selectAll(_:)),
                       #selector(UIResponderStandardEditActions.delete(_:))]
        return allowed.contains(action) && super.canPerformAction(action, withSender: sender)
    }

    /// The keyboard now, or as soon as the view is on screen.
    func requestFocus() {
        if window != nil {
            DispatchQueue.main.async { [weak self] in _ = self?.becomeFirstResponder() }
        } else {
            focusWhenShown = true
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, focusWhenShown {
            focusWhenShown = false
            requestFocus()
        }
    }
}

struct PrivateTextEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var typing: Bool
    let focusRequest: Int
    let editable: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PrivateTextBox {
        let box = PrivateTextBox(frame: .zero, textContainer: nil)
        box.delegate = context.coordinator
        box.tintColor = UIColor(LK.Palette.accent)
        box.accessibilityLabel = "Text"
        return box
    }

    func updateUIView(_ box: PrivateTextBox, context: Context) {
        context.coordinator.parent = self
        if box.text != text { box.text = text }
        box.isEditable = editable
        if context.coordinator.focused != focusRequest {
            context.coordinator.focused = focusRequest
            box.requestFocus()
        }
    }

    /// Takes the room it's given and scrolls inside it.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PrivateTextBox, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: PrivateTextEditor
        var focused = 0

        init(_ parent: PrivateTextEditor) { self.parent = parent }

        func textViewDidChange(_ textView: UITextView) { parent.text = textView.text }
        func textViewDidBeginEditing(_ textView: UITextView) { parent.typing = true }
        func textViewDidEndEditing(_ textView: UITextView) { parent.typing = false }

        /// Only the plain editing actions: nothing that would send the words elsewhere.
        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            UIMenu(children: suggestedActions.filter { ($0 as? UIMenu)?.identifier == .standardEdit })
        }
    }
}
#endif
