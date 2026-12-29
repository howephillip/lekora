import SwiftUI
import QuickLook

/// A 3D or CAD file inside the file viewer: the model, its size, and a few controls floating over its lower part
/// (docs/file-viewer.md). Calm at rest: what a control brings (a slider, a distance) shows only while it's on.
struct ModelViewer: View {
    let file: FileToView
    private let from: From

    init(file: FileToView, url: URL) {
        self.file = file
        from = .disk(url)
    }

    /// A model that is only in memory (Private's): nothing of it is written anywhere, so there's no copy for the
    /// iPhone's AR view either.
    init(file: FileToView, memory data: Data) {
        self.file = file
        from = .memory(data)
    }

    /// See It in Your Room writes a copy, and needs a real size to show it at.
    nonisolated static func offersRoom(unit: Model3D.Unit, inMemory: Bool) -> Bool { !inMemory && unit != .unknown }

    private enum From: Sendable {
        case disk(URL)
        case memory(Data)
    }

    private enum Phase {
        case opening
        case failed(String)
        case open(ModelStage)
    }

    private struct Source: Equatable {
        let id: String
        /// nil: in memory.
        let url: URL?
    }

    @State private var phase = Phase.opening
    /// What `phase` is about. Coming back from the iPhone's AR view doesn't read the file again.
    @State private var opened: Source?

    private var source: Source {
        if case .disk(let url) = from { return Source(id: file.id, url: url) }
        return Source(id: file.id, url: nil)
    }

    private var inMemory: Bool { source.url == nil }

    var body: some View {
        ZStack {  // not a Group: that would start the task again each time the phase changes
            switch phase {
            case .opening:
                // A CAD file takes a while: its shapes have to be turned into triangles first.
                LKPage { LKLoading(CADReader.extensions.contains(file.ext) ? "Reading the CAD file…" : "Opening…") }
            case .failed(let why):
                LKPage { LKEmpty("Couldn't Open It", why, symbol: "exclamationmark.triangle", tint: LK.Palette.warning) }
            case .open(let stage):
                ModelOnStage(name: file.name, stage: stage, inMemory: inMemory)
                    .id(ObjectIdentifier(stage))  // another file starts with everything off
            }
        }
        .task(id: source) { await open() }
    }

    /// Reads it off the main thread; closing the viewer or stepping to another file cancels it.
    private func open() async {
        guard opened != source else { return }
        opened = nil
        phase = .opening
        let (from, name, ext) = (self.from, file.name, file.ext)
        let reading = Task.detached(priority: .userInitiated) {
            let model: Model3D
            let cad = CADReader.extensions.contains(ext)
            switch from {
            case .disk(let url): model = cad ? try await CADReader.read(url, ext: ext) : try ModelReader.read(url, name: name)
            case .memory(let data): model = cad ? try await CADReader.read(data, ext: ext) : try ModelReader.read(data, ext: ext)
            }
            try Task.checkCancellation()
            return (model: model, facts: ModelFacts(model))
        }
        let read = await withTaskCancellationHandler { await reading.result } onCancel: { reading.cancel() }
        guard !Task.isCancelled else { return }
        switch read {
        case .success(let (model, facts)): phase = .open(ModelStage(model: model, facts: facts))
        case .failure(let error): phase = .failed(error.localizedDescription)
        }
        opened = source
    }
}

// MARK: - The model and its controls

private struct ModelOnStage: View {
    let name: String
    @ObservedObject var stage: ModelStage
    let inMemory: Bool

    @State private var looksInside = false
    @State private var colour = ModelColour.gray
    @State private var showsDetails = false
    /// The copy for the iPhone's AR view is being made.
    @State private var making: Task<Void, Never>?
    /// That copy, while the AR view shows it.
    @State private var room: URL?
    @State private var toast: LKToast?
    /// How much of the model's space the controls cover: the model moves up when the slider or the distance comes, so
    /// its base is never behind them.
    @State private var covered: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var unit: Model3D.Unit { stage.model.unit }

    var body: some View {
        ModelCanvas(stage: stage, clear: covered)
            .overlay(alignment: .bottom) {
                if !stage.nothingToSee { controls }
            }
            .lkToast($toast, above: covered + LK.Spacing.md)
            .sensoryFeedback(.selection, trigger: looksInside)
            .sensoryFeedback(.selection, trigger: stage.measuring)
            .onChange(of: colour) { _, now in stage.tint = now.color }
            .onChange(of: stage.distance) { _, now in
                if let now { LKSpoken.now(ModelFactsText.spokenLength(now, unit: unit)) }
            }
            .sheet(isPresented: $showsDetails) {
                ModelDetails(model: stage.model, facts: stage.facts).presentationDetents([.medium, .large])
            }
            .quickLookPreview($room)
            .onChange(of: room) { was, now in
                if let was, was != now { ModelRender.discard(was) }  // the AR view closed
            }
            .onDisappear { making?.cancel() }
    }

    private var coming: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity)
    }

    private var controls: some View {
        VStack(spacing: LK.Spacing.sm) {
            if looksInside { cutRow.transition(coming) }
            if stage.measuring { measureRow.transition(coming) }
            VStack(spacing: LK.Spacing.sm) {
                sizeLine
                buttons
            }
            .padding(.bottom, LK.Spacing.xs)
        }
        .padding(.horizontal, LK.Spacing.md)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { covered = $0 }
    }

    // MARK: At rest

    private var sizeLine: some View {
        HStack(spacing: LK.Spacing.sm) {
            if making != nil {
                ProgressView().controlSize(.small)
                Text("Getting it ready for your room…")
            } else {
                Text(ModelFactsText.size(stage.facts.size, unit: unit, up: stage.model.up))
                    .monospacedDigit()
                    .accessibilityLabel("Size: \(ModelFactsText.spokenSize(stage.facts.size, unit: unit, up: stage.model.up))")
            }
        }
        .font(LK.Typography.subheadline.weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(LK.Canvas.card, in: Capsule())
        .overlay { Capsule().strokeBorder(.quaternary, lineWidth: 0.5) }  // set apart from a model behind it
        .accessibilityElement(children: .combine)
    }

    private var buttons: some View {
        HStack(spacing: LK.Spacing.lg) {
            Menu { views } label: { ModelButtonLabel(symbol: "rotate.3d") }
                .menuOrder(.fixed)
                .modelButton("View", symbol: "rotate.3d")
            Button(action: lookInside) { ModelButtonLabel(symbol: "cube.transparent", on: looksInside) }
                .modelButton("See Inside", symbol: "cube.transparent", on: looksInside)
                .accessibilityHint(looksInside ? "Puts it back together" : "Cuts it open")
            Button(action: measure) { ModelButtonLabel(symbol: "ruler", on: stage.measuring) }
                .modelButton("Measure", symbol: "ruler", on: stage.measuring)
                .accessibilityHint(stage.measuring ? "Stops measuring" : "Shows the distance between two points you tap")
            Menu { more } label: { ModelButtonLabel(symbol: "ellipsis") }
                .menuOrder(.fixed)
                .modelButton("More", symbol: "ellipsis")
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)  // like the viewer's own bar
    }

    @ViewBuilder
    private var views: some View {
        Section {
            ForEach(ModelStage.Side.allCases) { side in
                Button(side.title) { stage.look(from: side) }
            }
        }
        Section {
            Button("Show All of It", systemImage: "arrow.up.left.and.arrow.down.right") { stage.reset() }
                .disabled(!stage.moved)
        }
    }

    @ViewBuilder
    private var more: some View {
        Section {
            Button("Details", systemImage: "info.circle") { showsDetails = true }
            if ModelViewer.offersRoom(unit: unit, inMemory: inMemory) {
                Button("See It in Your Room", systemImage: "arkit", action: seeInRoom).disabled(making != nil)
            }
        }
        Section {
            Toggle("Show Mesh", systemImage: "triangle", isOn: $stage.showsMesh)
            Toggle("Plate", systemImage: "squareshape.split.3x3", isOn: $stage.showsPlate)
            if !stage.model.hasColours {
                Picker(selection: $colour) {
                    ForEach(ModelColour.allCases) { colour in
                        Label { Text(colour.name) } icon: { colour.swatch }.tag(colour)
                    }
                } label: {
                    Label("Color", systemImage: "paintpalette")
                }
                .pickerStyle(.menu)
            }
        }
    }

    // MARK: While a control is on

    private var cutRow: some View {
        HStack(spacing: LK.Spacing.md) {
            Image(systemName: "cube.fill").foregroundStyle(.secondary).accessibilityHidden(true)
            Slider(value: $stage.cut, in: 0...1) { Text("How far it's cut open") }
                .tint(LK.Palette.accent)
                .accessibilityValue(ModelFactsText.cut(stage.cut))
            Image(systemName: "cube.transparent").foregroundStyle(.secondary).accessibilityHidden(true)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // the slider keeps its room
        .frame(minHeight: 44)
        .overModel()
    }

    private var measureRow: some View {
        LKHeadRow {
            if let distance = stage.distance {
                Text(ModelFactsText.length(distance, unit: unit))
                    .font(.system(.title, design: .rounded).weight(.bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .accessibilityLabel("Distance: \(ModelFactsText.spokenLength(distance, unit: unit))")
            } else {
                Text(stage.firstPointSet ? "Now tap the second point" : "Tap two points").font(LK.Typography.subheadline.weight(.semibold))
            }
        } button: {
            if stage.distance != nil {
                LKPillButton("Start Over") { animated { stage.clearMeasure() } }
                    .fixedSize()
                    .accessibilityHint("Clears the two points")
            }
        }
        .frame(minHeight: 44)
        .overModel()
    }

    // MARK: What they do

    private func animated(_ change: () -> Void) {
        withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap), change)
    }

    /// Opens it halfway at once, so what the button does is seen before the slider is touched.
    private func lookInside() {
        animated { looksInside.toggle() }
        stage.cut = looksInside ? 0.5 : 0
    }

    private func measure() {
        animated { stage.measuring.toggle() }
        if stage.measuring { LKSpoken.now("Tap two points on the model") }
    }

    /// Makes a copy the iPhone's AR view can open, at its real size.
    private func seeInRoom() {
        guard making == nil, ModelViewer.offersRoom(unit: unit, inMemory: inMemory) else { return }
        LKSpoken.now("Getting it ready for your room")
        let (model, facts, title) = (stage.model, stage.facts, (name as NSString).deletingPathExtension)
        making = Task {
            defer { making = nil }
            do {
                let copy = try await ModelRender.usdz(of: model, facts: facts, name: title)
                guard !Task.isCancelled else { return ModelRender.discard(copy) }  // the viewer closed meanwhile
                room = copy
            } catch {
                guard !Task.isCancelled else { return }
                toast = LKToast(text: "Couldn't get it ready for your room. \(error.localizedDescription)")
            }
        }
    }
}

/// One of the round buttons: washed in the accent colour while what it does is on.
private struct ModelButtonLabel: View {
    let symbol: String
    var on = false

    var body: some View {
        Image(systemName: symbol)
            .font(.body.weight(.medium))
            .foregroundStyle(on ? LK.Palette.onAccent : LK.Palette.accent)
            .frame(width: 48, height: 48)
            .contentShape(Circle())
    }
}

private extension View {
    /// Glass around a `ModelButtonLabel`, and its name: for VoiceOver, and large on a long press at the largest text sizes.
    func modelButton(_ title: String, symbol: String, on: Bool = false) -> some View {
        glassEffect(on ? LK.Glass.control.tint(LK.Palette.accent) : LK.Glass.control, in: Circle())
            .accessibilityLabel(title)
            .accessibilityAddTraits(on ? .isSelected : [])
            .accessibilityShowsLargeContentViewer { Label(title, systemImage: symbol) }
    }

    /// A soft card over the model, set apart from whatever its colour is (as over an artifact).
    func overModel() -> some View {
        dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .lkSoftCard(padding: 10)
            .overlay {
                RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous).strokeBorder(.quaternary, lineWidth: 0.5)
            }
    }
}

// MARK: - Words and colours

extension ModelStage.Side {
    var title: String {
        switch self {
        case .corner: "Corner"
        case .front: "Front"
        case .back: "Back"
        case .left: "Left"
        case .right: "Right"
        case .top: "Top"
        case .bottom: "Bottom"
        }
    }
}

extension Model3D {
    /// The file says what colour it is, so choosing one makes no sense.
    var hasColours: Bool { parts.contains { !$0.colors.isEmpty || $0.color != nil || $0.texture != nil } }
}

/// What a model without colours of its own can be shown in, like the plastic it might be printed in.
enum ModelColour: String, CaseIterable, Identifiable {
    case gray, white, black, teal, orange, blue

    var id: String { rawValue }
    var name: String { rawValue.capitalized }

    /// Nil: the canvas' own grey.
    var color: Color? {
        switch self {
        case .gray: nil
        case .white: Color(red: 0.95, green: 0.95, blue: 0.94)
        case .black: Color(red: 0.14, green: 0.15, blue: 0.16)
        case .teal: LK.Brand.tealMid
        case .orange: LK.Brand.apricot
        case .blue: Color(red: 0.24, green: 0.45, blue: 0.80)
        }
    }

    /// A dot in its colour. Menus draw every symbol in the text's colour, unless it's a picture that brings its own.
    var swatch: Image {
        let tint = UIColor(color ?? Color(red: 0.80, green: 0.81, blue: 0.83))  // the canvas' own grey
        let dot = UIImage(systemName: "circle.fill")?.withTintColor(tint, renderingMode: .alwaysOriginal)
        return dot.map(Image.init(uiImage:)) ?? Image(systemName: "circle.fill")
    }
}

// MARK: - Details

/// What the file says about the model, in soft cards.
struct ModelDetails: View {
    let model: Model3D
    let facts: ModelFacts
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let sides = ModelFactsText.sideLengths(facts.size, unit: model.unit, up: model.up)
        let spoken = ModelFactsText.spokenSideLengths(facts.size, unit: model.unit, up: model.up)
        NavigationStack {
            LKPage {
                LKSectionTitle("Size")
                LKRowsCard {
                    ModelFactRow(title: "Width", value: sides.width, spoken: spoken.width)
                    ModelFactRow(title: "Depth", value: sides.depth, spoken: spoken.depth)
                    ModelFactRow(title: "Height", value: sides.height, spoken: spoken.height)
                }
                if model.unit == .unknown {
                    LKSectionNote("The file doesn't say what unit its numbers are in.")
                }

                LKSectionTitle("Printing")
                LKRowsCard {
                    ready
                    if let volume = ModelFactsText.volume(facts, unit: model.unit) {
                        ModelFactRow(title: "Material", words: "How much plastic it takes when printed solid", value: volume,
                                     spoken: ModelFactsText.spokenVolume(facts, unit: model.unit))
                    }
                }

                LKSectionTitle("Shape")
                LKRowsCard {
                    ModelFactRow(title: "Parts", value: ModelFactsText.number(Double(facts.parts)))
                    ModelFactRow(title: "Detail", words: "The small flat pieces its surface is made of",
                                 value: ModelFactsText.triangles(facts.triangles))
                }
            }
            .navigationTitle("Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private var ready: some View {
        HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
            Image(systemName: facts.closed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(facts.closed ? LK.Palette.success : LK.Palette.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(ModelFactsText.ready(facts))
                if !facts.closed {
                    Text("Its surface isn't closed all the way around, so a printer can't tell the inside from the outside.")
                        .font(LK.Typography.caption).foregroundStyle(LK.Palette.quietText)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// "Width — 54 mm", under each other at the largest text sizes.
private struct ModelFactRow: View {
    let title: String
    var words: String?
    let value: String
    var spoken: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: LK.Spacing.md))
        layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let words { Text(words).font(LK.Typography.caption).foregroundStyle(LK.Palette.quietText) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(value).monospacedDigit().foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
        .frame(minHeight: 48)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(words.map { "\(title). \($0)" } ?? title)
        .accessibilityValue(spoken ?? value)
    }
}
