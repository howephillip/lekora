import SwiftUI
#if os(iOS)
import UIKit
#endif

// A text file you write yourself in a project (docs/projects.md, "Adding your own files").

/// What a text file is called, and what counts as text.
enum ProjectNote {
    static let defaultName = "Note"
    /// Bigger than this is too slow to edit on a phone.
    static let maxEditBytes = 1_000_000
    /// Room left in the 255 bytes a file name can have.
    static let maxNameBytes = 200

    /// Endings a typed name keeps. Anything else is saved as Markdown.
    static let textEndings: Set<String> = [
        "md", "markdown", "txt", "text", "csv", "tsv", "json", "yaml", "yml", "toml", "ini", "conf", "log",
        "xml", "html", "htm", "css", "js", "ts", "py", "rb", "sh", "swift", "sql", "svg",
    ]

    /// The name to save under. `original`: the name of the file being edited, which stays as it is unless changed.
    static func fileName(for typed: String, replacing original: String? = nil) -> String {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if let original, trimmed.isEmpty || trimmed == original { return original }
        // No folders, line breaks or hidden files.
        let joined = trimmed
            .components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters).union(.newlines))
            .joined(separator: "-")
        var stem = joined.trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespaces))
        if stem.isEmpty { stem = defaultName }

        var end = "md"
        let typedEnd = ending(of: stem)
        let originalEnd = original.map { ending(of: $0) } ?? ""
        if !typedEnd.isEmpty,
           textEndings.contains(typedEnd.lowercased()) || typedEnd.lowercased() == originalEnd.lowercased() {
            end = String(stem.suffix(typedEnd.count))
            stem = String(stem.dropLast(typedEnd.count + 1))
        } else if typedEnd.isEmpty, !originalEnd.isEmpty {
            end = originalEnd
        }
        while stem.utf8.count + end.utf8.count + 1 > maxNameBytes, !stem.isEmpty { stem.removeLast() }
        return stem + "." + end
    }

    /// What follows the last dot, or nothing (".env" and "Plan v1. Draft" have no ending).
    private static func ending(of name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        let end = name[name.index(after: dot)...]
        return end.contains(where: \.isWhitespace) ? "" : String(end)
    }

    static func mime(for name: String) -> String {
        ["md", "markdown"].contains(ending(of: name).lowercased()) ? "text/markdown" : "text/plain"
    }

    /// What the next Save takes the place of: an earlier try's file when it did arrive (the answer was lost),
    /// so it isn't added a second time, else the file being edited.
    static func replacing(sent: [String], original: String?, listed: [ProjectFile]) -> String? {
        listed.first { $0.isAdded && sent.contains($0.file_id) }?.file_id ?? original
    }

    /// The file's words, or nil when it isn't text (not UTF-8, or has empty bytes as binary files do).
    static func text(from data: Data) -> String? {
        guard !data.contains(0), let words = String(data: data, encoding: .utf8) else { return nil }
        return words.first == "\u{FEFF}" ? String(words.dropFirst()) : words
    }
}

/// New Text File, or editing one you added. Shown in a sheet; closes itself once saved.
struct ProjectNoteEditor: View {
    @ObservedObject var gateway: GatewayClient
    let projectId: String
    /// nil: a new one.
    let file: ProjectFile?

    private enum Stage: Equatable {
        case loading
        case ready
        case failed(String, retry: Bool)
    }

    private enum Field { case name, words }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var stage: Stage
    @State private var name: String
    @State private var text = ""
    /// The words as they were when opened.
    @State private var opened = ""
    @State private var saving = false
    @State private var problem: String?
    @State private var asking = false
    /// What the last Save that didn't go through wrote: sent again as it is, so it can't be added twice.
    @State private var unsent: URL?
    /// The file being edited isn't in the project any more: Save keeps the words as a new one.
    @State private var originalGone = false
    /// The files earlier tries at saving got to the computer.
    @State private var sent: [String] = []
    /// What was typed last time is back (there may be none): from now on it's written down.
    @State private var restored = false
    /// Saved or discarded: nothing more is kept.
    @State private var finished = false
    /// At very large text: how tall the notices and name above the words are.
    @State private var headerHeight: CGFloat = 0
    @FocusState private var focus: Field?

    init(gateway: GatewayClient, projectId: String, file: ProjectFile?) {
        self.gateway = gateway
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
        stage == .ready && !saving && gateway.isOnline && !blank && (file == nil || changed || originalGone)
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
                            if changed {
                                asking = true
                            } else {
                                forgetDraft()
                                dismiss()
                            }
                        }
                        .disabled(saving)
                        .confirmationDialog(file == nil ? "Discard what you typed?" : "Discard your changes?",
                                            isPresented: $asking, titleVisibility: .visible) {
                            Button(file == nil ? "Discard" : "Discard Changes", role: .destructive) {
                                forgetDraft()
                                dismiss()
                            }
                            Button("Keep Editing", role: .cancel) {}
                        }
                    }
                }
        }
        .interactiveDismissDisabled(changed || saving)
        #if os(iOS)
        // A swipe down that's held back asks the same question as Cancel.
        .background(SwipeDownWatch(held: changed || saving) { if !saving { asking = true } })
        #endif
        .task { await load() }
        // Written down as you type, in case iOS closes the app.
        .task(id: [name, text]) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            if !Task.isCancelled { keepDraft() }
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { keepDraft() } }
        .onDisappear {
            keepDraft()
            discardUnsent()
        }
        .onAppear { if file == nil { focus = .words } }
        .onChange(of: gateway.isOnline) { _, online in
            if !online { announce(offlineWords) }
        }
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
                // Very large text: the words fill what's left above Save and the keyboard, so what's typed stays
                // in sight. What's above them scrolls by itself when it's too tall.
                GeometryReader { space in
                    VStack(spacing: LK.Spacing.sm) {
                        if showsName || !gateway.isOnline || problem != nil {
                            ScrollView {
                                VStack(spacing: LK.Spacing.md) { header }
                                    .padding(.horizontal, LK.Spacing.lg)
                                    .padding(.vertical, LK.Spacing.xs)  // room for the card's shadow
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

    private var offlineWords: String { "You're offline. Your words stay here; save once you're connected again." }

    /// At very large text the name makes way while the words are typed.
    private var showsName: Bool { !typeSize.isAccessibilitySize || focus != .words }

    @ViewBuilder
    private var header: some View {
        if !gateway.isOnline {
            LKNotice(.warning, offlineWords)
        } else if let problem {
            LKNotice(.warning, problem)
        }
        if showsName { nameCard }
    }

    private var nameCard: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            TextField(file?.name ?? ProjectNote.defaultName, text: $name, axis: .vertical)
                .font(LK.Typography.title)
                .focused($focus, equals: .name)
                .submitLabel(.next)
                .onSubmit { focus = .words }
                // A field that wraps can take a new line (Return, or pasted): a name has none, and Return moves on.
                .onChange(of: name) { old, new in
                    guard new.contains(where: \.isNewline) else { return }
                    let pasted = new.count > old.count + 1
                    name = new.split(whereSeparator: \.isNewline).joined(separator: pasted ? " " : "")
                    if !pasted { focus = .words }
                }
                .autocorrectionDisabled()
                .disabled(saving)
                .accessibilityLabel("Name")
            Text("Saved as \(savedName)")
                .font(LK.Typography.footnote)
                .foregroundStyle(LK.Palette.quietText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .lkSoftCard()
    }

    private var editor: some View {
        TextEditor(text: $text)
            .font(LK.Typography.body)
            .focused($focus, equals: .words)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .disabled(saving)
            .accessibilityLabel("Text")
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

    private var instanceId: String { gateway.savedHost?.instanceId ?? "" }

    private func keepDraft() {
        guard restored, !finished, stage == .ready else { return }
        let draft = changed ? ProjectPending.Note(name: name, text: text, opened: opened, sent: sent,
                                                  originalGone: originalGone) : nil
        ProjectPending.standard.keep(draft, instanceId: instanceId, projectId: projectId, fileId: file?.file_id)
    }

    private func forgetDraft() {
        finished = true
        ProjectPending.standard.keep(nil, instanceId: instanceId, projectId: projectId, fileId: file?.file_id)
    }

    private func load() async {
        if !restored, let draft = ProjectPending.standard.note(instanceId: instanceId, projectId: projectId,
                                                               fileId: file?.file_id) {
            name = draft.name
            text = draft.text
            opened = draft.opened
            sent = draft.sent
            originalGone = draft.originalGone
            stage = .ready
        }
        restored = true
        guard let file, stage == .loading else { return }
        let tooLong = Stage.failed("This file is too long to edit on the phone.", retry: false)
        guard file.size <= ProjectNote.maxEditBytes else { return show(tooLong) }
        do {
            let url = try await gateway.fileURL(for: file.file)
            let data = try Data(contentsOf: url)
            guard data.count <= ProjectNote.maxEditBytes else { return show(tooLong) }
            guard let words = ProjectNote.text(from: data) else {
                return show(.failed("This file isn't plain text, so it can't be edited here.", retry: false))
            }
            text = words
            opened = words
            stage = .ready
        } catch is CancellationError {
            return
        } catch {
            let why = gateway.isOnline ? reason(error) : "You're offline."
            show(.failed("Couldn't open this file. \(why)", retry: true))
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
        let words = Data(text.utf8)
        var replacing = originalGone ? nil : file?.file_id
        Task {
            defer { saving = false }
            do {
                if !sent.isEmpty {
                    let listed = try await gateway.projectDetail(projectId).files
                    replacing = ProjectNote.replacing(sent: sent, original: replacing, listed: listed)
                }
                let url = try written(words, as: saveAs)
                _ = try await gateway.addProjectFile(at: url, name: saveAs, mime: ProjectNote.mime(for: saveAs),
                                                     to: projectId, replacing: replacing, uploaded: { fileId in
                    if !sent.contains(fileId) { sent.append(fileId) }
                    keepDraft()
                })
                forgetDraft()
                discardUnsent()
                dismiss()
            } catch {
                var failure = "Couldn't save. \(reason(error)) Your words are still here."
                if await isGone(replacing, after: error) {
                    originalGone = true
                    failure = "This file was changed or removed since you opened it. "
                        + "Tap Save again to keep your words as a new file."
                }
                problem = failure
                announce(failure)
            }
        }
    }

    /// The words as a file to upload: the one from the last try while neither they nor the name changed.
    private func written(_ words: Data, as name: String) throws -> URL {
        if let unsent, unsent.lastPathComponent == name, (try? Data(contentsOf: unsent)) == words { return unsent }
        discardUnsent()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectNote-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try words.write(to: url)
        unsent = url
        return url
    }

    private func discardUnsent() {
        if let unsent { try? FileManager.default.removeItem(at: unsent.deletingLastPathComponent()) }
        unsent = nil
    }

    /// Whether the save was refused because the file it replaces has left the project (edited or removed on
    /// another phone): saving over it would be refused for ever.
    private func isGone(_ replacing: String?, after error: Error) async -> Bool {
        guard let replacing, (error as? HostError)?.code == "UNKNOWN_FILE",
              let detail = try? await gateway.projectDetail(projectId) else { return false }
        return !detail.files.contains { $0.file_id == replacing && $0.isAdded }
    }

    private func reason(_ error: Error) -> String {
        (error as? HostError)?.reason ?? error.localizedDescription
    }

    private func announce(_ words: String) {
        AccessibilityNotification.Announcement(words).post()
    }
}

#if os(iOS)
/// SwiftUI can hold a sheet against a swipe down but not say that one was tried; this does.
/// Only while `held`: otherwise the sheet keeps its own delegate and closes as usual. Private's editor uses it too.
struct SwipeDownWatch: UIViewControllerRepresentable {
    let held: Bool
    let tried: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.tried = tried
        let held = held
        // After SwiftUI has put it in the sheet and set its own delegate.
        Task { @MainActor [weak controller] in
            guard let controller else { return }
            var top = controller
            while let parent = top.parent { top = parent }
            guard let sheet = top.presentationController else { return }
            coordinator.sheet = sheet
            if held, sheet.delegate !== coordinator {
                coordinator.original = sheet.delegate
                sheet.delegate = coordinator
            } else if !held {
                coordinator.restore()
            }
        }
    }

    static func dismantleUIViewController(_ controller: UIViewController, coordinator: Coordinator) {
        coordinator.restore()
    }

    @MainActor
    final class Coordinator: NSObject, UIAdaptivePresentationControllerDelegate {
        var tried: () -> Void = {}
        weak var sheet: UIPresentationController?
        weak var original: UIAdaptivePresentationControllerDelegate?

        func restore() {
            if let sheet, sheet.delegate === self { sheet.delegate = original }
        }

        // Held back here too: SwiftUI's own delegate, set aside for now, may be what was holding it.
        func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool { false }

        func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
            tried()
        }
    }
}
#endif
