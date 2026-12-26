import os
import SceneKit
import SwiftUI
import simd
#if canImport(UIKit)
import UIKit
#endif

/// The model on screen: turn it, zoom, move it, and what the controls change. (Owner: agent "canvas".)
///
/// It holds where the camera is and what's shown; `ModelScene` does the drawing. It works without a screen too (tests).
@MainActor
final class ModelStage: ObservableObject {
    enum Side: String, CaseIterable, Identifiable, Sendable {
        case corner, front, back, left, right, top, bottom
        var id: String { rawValue }
    }

    let model: Model3D
    let facts: ModelFacts

    /// The triangles as lines over the surface.
    @Published var showsMesh = false { didSet { scene?.showsMesh = showsMesh } }
    /// A plate with a grid (10 mm squares, or a fitting step) under it.
    @Published var showsPlate = true { didSet { scene?.showsPlate = showsPlate } }
    /// 0…1: cut away from the side you're looking at, to see inside; 0 is whole, at 1 a thin slice is left.
    /// Small steps (a slider) show at once, a jump is animated.
    @Published var cut: Double = 0 { didSet { cutChanged() } }
    /// The colour of parts without one of their own; nil: the standard grey.
    @Published var tint: Color? { didSet { applyColors() } }
    /// Measuring: taps on the model set two points; `distance` is in the file's own numbers.
    @Published var measuring = false { didSet { if !measuring, oldValue { clearMeasure() } } }
    @Published private(set) var distance: Double?
    /// The first point is there, the second isn't yet.
    @Published private(set) var firstPointSet = false
    /// The view was turned, zoomed or moved: Reset makes sense.
    @Published private(set) var moved = false
    /// The model is on screen (until then the canvas shows that it's busy).
    @Published private(set) var ready = false
    /// There turned out to be nothing to draw.
    @Published private(set) var nothingToSee = false
    /// Everything that's drawn; made when the canvas appears, gone when it leaves.
    @Published private(set) var scene: ModelScene?

    /// The length of one square of the plate, in the file's own numbers.
    var plateStep: Double? { scene?.plateStep }

    private(set) var orbit = ModelOrbit(.corner)
    private(set) var window = ModelWindow(size: .zero)
    /// Something moves by itself now: call `step` for every frame until it says it's done.
    var onMotion: (() -> Void)?
    var reduceMotion = false
    var dark = false { didSet { if dark != oldValue { applyColors() } } }

    /// Only turned so far, not zoomed or moved: all of the model stays in sight.
    private var fits = true
    private var side = Side.corner
    /// How much closer than the middle of the model the spot under two fingers is (1: just as far).
    private var grip = 1.0
    /// The controls cover more or less than before: the model glides to its new place.
    private struct Slide { var from: ModelWindow; var to: ModelWindow; var perPoint: (from: Double, to: Double)?; var time = 0.0 }
    private var slide: Slide?
    private struct Flight { var from: ModelOrbit; var to: ModelOrbit; var time = 0.0 }
    private var flight: Flight?
    /// Points per second, after the finger let go.
    private var glide = CGSize.zero
    private var shownCut = 0.0
    private var cutMoves = false
    private var cutSide = SIMD3<Float>(0, 0, 1)

    init(model: Model3D, facts: ModelFacts) {
        self.model = model
        self.facts = facts
    }

    // MARK: Getting ready

    /// Works out the drawing, away from the main thread. Big models take a moment.
    func prepare() async {
        guard scene == nil, !nothingToSee else { return }
        let model = model
        let work = Task.detached(priority: .userInitiated) { () -> ModelScene? in
            ModelMesh.make(model).map { ModelScene($0, unit: model.unit) }
        }
        let made = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, scene == nil else { return }
        guard let made else { nothingToSee = true; return }
        made.showsMesh = showsMesh
        made.showsPlate = showsPlate
        scene = made
        applyColors()
        shownCut = cut
        made.setCut(shownCut, from: cutSide)
        if fits { fit() }
        show()
    }

    /// The first picture of it is on screen.
    func appeared() {
        if scene != nil { ready = true }
    }

    /// The canvas has gone: give the memory back. Where the camera was stays, for when it returns.
    func release() {
        clearMeasure()
        scene = nil
        ready = false
        flight = nil
        glide = .zero
        if let slide { window = slide.to }
        slide = nil
    }

    /// The space the canvas has, and what of it is covered. When only the covered part changes, the model glides to its
    /// new place; one that was zoomed or moved stays where it is.
    func use(_ new: ModelWindow) {
        guard new != (slide?.to ?? window), new.size.width > 1, new.size.height > 1 else { return }
        if fits, new.size == window.size, ready, !reduceMotion, let onMotion {
            var next = Slide(from: window, to: new)
            if let to = flight?.to { flight?.to = fitted(to, in: new) }
            else { next.perPoint = (orbit.perPoint, fitted(orbit, in: new).perPoint) }
            slide = next
            onMotion()
            return
        }
        slide = nil
        if fits || new.size != window.size { window = new } else { stay(new) }
        if fits { fit() }
        show()
    }

    /// The covered part changed, but nothing moves on screen.
    private func stay(_ new: ModelWindow) {
        let by = (new.shift - window.shift) * orbit.perPoint
        orbit.target += orbit.right * by.x + orbit.up * by.y
        window = new
    }

    /// Fingers take over from a glide to a new place.
    private func settle() {
        guard let to = slide?.to else { return }
        slide = nil
        stay(to)
    }

    // MARK: Looking

    /// Turns to this side, with an animation (none with Reduce Motion), and shows all of it.
    func look(from side: Side) {
        self.side = side
        fits = true
        glide = .zero
        if moved { moved = false }
        let to = fitted(ModelOrbit(side), in: slide?.to)
        slide?.perPoint = nil
        if reduceMotion || scene == nil {
            flight = nil
            if let slide { window = slide.to }
            slide = nil
            orbit = to
            show()
        } else {
            flight = Flight(from: orbit, to: to)
            onMotion?()
        }
    }

    /// All of it again, from the corner.
    func reset() { look(from: .corner) }

    func turn(by points: CGSize) {
        hold()
        orbit.turn(points, window)
        keepInSight()
        touched()
    }

    /// The finger let go while turning, at this speed (points per second): it glides on a little.
    func letGo(at speed: CGSize) {
        guard !reduceMotion, hypot(speed.width, speed.height) > 60 else { return }
        glide = CGSize(width: max(-3_000, min(3_000, speed.width)), height: max(-3_000, min(3_000, speed.height)))
        onMotion?()
    }

    /// A finger touches: whatever moves by itself stops.
    func hold() {
        glide = .zero
        if flight != nil {
            // Stopped halfway: it's not that view.
            flight = nil
            fits = false
            if !moved { moved = true }
        }
    }

    func move(by points: CGSize) {
        hold()
        settle()
        fits = false
        orbit.move(points, grip: grip)
        touched()
    }

    func zoom(by factor: Double, at point: CGPoint) {
        hold()
        settle()
        fits = false
        let whole = whole
        orbit.zoom(by: factor, at: point, window, limits: whole / 80...whole * 3, grip: grip)
        touched()
    }

    /// The zoom that shows all of it from the corner; worked out once per window.
    private var whole: Double {
        if let known, known.window == window { return known.perPoint }
        let perPoint = fitted(ModelOrbit(.corner), around: true).perPoint
        if scene != nil { known = (window, perPoint) }
        return perPoint
    }
    private var known: (window: ModelWindow, perPoint: Double)?

    /// Two fingers are put down here: what's under them stays under them while they zoom and move.
    func grab(at point: CGPoint) {
        hold()
        settle()
        grip = 1
        // Looking for the exact spot takes too long in huge models; there the middle of the model has to do.
        guard let scene, scene.mesh.triangles < 1_000_000 else { return }
        let line = orbit.sight(point, window)
        guard let spot = scene.hit(from: line.from, direction: line.direction) else { return }
        grip = orbit.closeness(spot)
    }

    private func touched() {
        if !moved { moved = true }
        show()
    }

    private func fitted(_ to: ModelOrbit, in window: ModelWindow? = nil, around: Bool = false) -> ModelOrbit {
        let window = window ?? self.window
        guard let scene, window.size.width > 1 else { return to }
        var to = to
        // The corner is where people start turning: from there it fits all the way round.
        to.perPoint = around || side == .corner
            ? to.fittedAround(scene.mesh.outline, window) : to.fitted(scene.mesh.outline, window)
        return to
    }

    /// The window changed, and the model should still fill it.
    private func fit() {
        if let to = flight?.to { flight?.to = fitted(to) }
        orbit = fitted(orbit)
    }

    /// A long part turned from its narrow side: steps back just enough.
    private func keepInSight() {
        guard fits, let scene else { return }
        orbit.perPoint = max(orbit.perPoint, orbit.fitted(scene.mesh.outline, window))
    }

    private func show() {
        guard window.size.width > 1 else { return }
        scene?.show(orbit, window)
    }

    // MARK: Moving by itself

    /// The next frame, this much later. False when nothing moves any more.
    func step(_ seconds: Double) -> Bool {
        let seconds = min(max(seconds, 0), 0.1)
        if var now = flight {
            now.time += seconds / 0.45
            let t = min(1, now.time), eased = 1 - pow(1 - t, 3)
            orbit = t < 1 ? now.from.mixed(now.to, eased) : now.to
            flight = t < 1 ? now : nil
            show()
        }
        if var now = slide {
            now.time += seconds / 0.45
            let t = min(1, now.time), eased = 1 - pow(1 - t, 3)
            window = t < 1 ? now.from.mixed(now.to, eased) : now.to
            if let zoom = now.perPoint { orbit.perPoint = zoom.from + (zoom.to - zoom.from) * eased }
            slide = t < 1 ? now : nil
            show()
        }
        if glide != .zero {
            orbit.turn(CGSize(width: glide.width * seconds, height: glide.height * seconds), window)
            keepInSight()
            let slower = exp(-seconds / 0.22)
            glide = CGSize(width: glide.width * slower, height: glide.height * slower)
            if hypot(glide.width, glide.height) < 12 { glide = .zero }
            show()
        }
        if cutMoves {
            shownCut += (cut - shownCut) * (1 - exp(-seconds / 0.10))
            if abs(cut - shownCut) < 0.003 { shownCut = cut; cutMoves = false }
            applyCut()
        }
        return flight != nil || slide != nil || glide != .zero || cutMoves
    }

    // MARK: Looking inside

    private func cutChanged() {
        guard cut != shownCut else { return }
        if shownCut == 0 {
            // Always the side you're looking at, straight across the model: that's the easiest to understand, and it
            // stays put while you turn around it.
            let look = SIMD3<Float>((flight?.to ?? orbit).toCamera), size = abs(look)
            if size.y > max(size.x, size.z) { cutSide = SIMD3(0, look.y < 0 ? -1 : 1, 0) }
            else if size.x > size.z { cutSide = SIMD3(look.x < 0 ? -1 : 1, 0, 0) }
            else { cutSide = SIMD3(0, 0, look.z < 0 ? -1 : 1) }
        }
        if !reduceMotion, scene != nil, onMotion != nil, cutMoves || abs(cut - shownCut) > 0.2 {
            cutMoves = true
            onMotion?()
        } else {
            shownCut = cut
            applyCut()
        }
    }

    private func applyCut() {
        scene?.setCut(shownCut, from: cutSide)
        // A point on something that's now cut away would hang in the air.
        if let scene, let cut = scene.cut, scene.measured.contains(where: { !cut.keeps($0, slack: 1e-4) }) { clearMeasure() }
    }

    // MARK: Measuring

    /// A tap on the canvas. While measuring it sets the first point, then the second; a third starts again.
    @discardableResult
    func tap(_ point: CGPoint) -> Bool {
        guard measuring, let scene, let spot = spot(point, scene) else { return false }
        scene.measured = scene.measured.count >= 2 ? [spot] : scene.measured + [spot]
        distance = scene.measured.count == 2
            ? Double(simd_distance(scene.measured[0], scene.measured[1])) / Double(scene.mesh.space.scale) : nil
        firstPointSet = scene.measured.count == 1
        return true
    }

    func clearMeasure() {
        scene?.measured = []
        if distance != nil { distance = nil }
        if firstPointSet { firstPointSet = false }
    }

    private func spot(_ point: CGPoint, _ scene: ModelScene) -> SIMD3<Float>? {
        func look(_ point: CGPoint) -> SIMD3<Float>? {
            let line = orbit.sight(point, window)
            return scene.hit(from: line.from, direction: line.direction, snap: Float(12 * orbit.perPoint))
        }
        if let spot = look(point) { return spot }
        // Fingers are wide: just beside an edge means the edge. Fewer tries for huge models, where looking takes longer.
        for k in 0..<(scene.mesh.triangles < 300_000 ? 16 : 4) {
            let angle = Double(k) * .pi / (k < 4 ? 2 : 4) + 0.1, away = k < 4 ? 4.0 : k < 8 ? 8 : 12
            if let spot = look(CGPoint(x: point.x + cos(angle) * away, y: point.y + sin(angle) * away)) { return spot }
        }
        return nil
    }

    // MARK: Colours

    private func applyColors() {
        guard let scene else { return }
        var colors = ModelScene.Colors()
        var environment = EnvironmentValues()
        environment.colorScheme = dark ? .dark : .light
        func plain(_ color: Color) -> SIMD3<Float> {
            let c = color.resolve(in: environment)
            return SIMD3(c.red, c.green, c.blue)
        }
        colors.cut = plain(LK.Palette.warm)
        colors.backdrop = ModelScene.Backdrop(middle: plain(LK.Canvas.card), edge: plain(LK.Canvas.page))
        if dark {
            colors.model = SIMD3(0.85, 0.86, 0.88)
            colors.plate = SIMD3(0.62, 0.67, 0.72)
            colors.plateStrength = 0.3
        }
        if let tint { colors.model = plain(tint) }
        scene.colors = colors
    }
}

/// Fills the space it gets. Drag turns, pinch zooms, two fingers move, a double tap shows all of it again
/// (not while measuring: then every tap is a point).
struct ModelCanvas: View {
    @ObservedObject var stage: ModelStage
    /// Points at the bottom that controls cover: the model is centred in the part above them.
    var clear: CGFloat = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { space in
            ZStack {
                #if os(iOS)
                ModelSurface(stage: stage, scene: stage.scene, measuring: stage.measuring, insets: insets(space),
                             reduceMotion: reduceMotion, dark: colorScheme == .dark)
                #endif
                // The same page as the drawing has behind the model. It covers the drawing until the model is there;
                // hiding the drawing instead would keep it from ever starting.
                RadialGradient(colors: [LK.Canvas.card, LK.Canvas.page], center: .center,
                               startRadius: 0, endRadius: max(space.size.width, space.size.height) * 0.7)
                    .opacity(stage.ready ? 0 : 1)
                    .animation(.easeOut(duration: 0.25), value: stage.ready)
                    .allowsHitTesting(false)
                if stage.nothingToSee {
                    Text(ModelReadError.empty.localizedDescription)
                        .font(LK.Typography.callout)
                        .foregroundStyle(LK.Palette.quietText)
                        .multilineTextAlignment(.center)
                        .padding(LK.Spacing.xxl)
                } else if !stage.ready {
                    ProgressView()
                }
            }
            .ignoresSafeArea()
        }
        .task(id: ObjectIdentifier(stage)) { await stage.prepare() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isImage)
        .accessibilityAction(named: "Turn Left") { turn(-45, 0) }
        .accessibilityAction(named: "Turn Right") { turn(45, 0) }
        .accessibilityAction(named: "Tilt Up") { turn(0, 30) }
        .accessibilityAction(named: "Tilt Down") { turn(0, -30) }
        .accessibilityAction(named: "Show All of It") { stage.reset() }
    }

    private var label: String {
        if stage.nothingToSee { return ModelReadError.empty.localizedDescription }
        return "3D model, \(ModelFactsText.spokenSize(stage.facts.size, unit: stage.model.unit, up: stage.model.up))"
    }

    private func insets(_ space: GeometryProxy) -> EdgeInsets {
        var insets = space.safeAreaInsets
        insets.bottom += clear
        return insets
    }

    /// Degrees to the right and up around the model.
    private func turn(_ right: Double, _ up: Double) { stage.turn(degreesRight: right, up: up) }
}

extension ModelStage {
    /// For VoiceOver: a clear step around the model.
    func turn(degreesRight: Double, up: Double) {
        hold()
        let speed = 180 / min(520, max(300, Double(min(window.size.width, window.size.height))))
        turn(by: CGSize(width: -degreesRight / speed, height: up / speed))
    }
}

#if os(iOS)
/// The drawing itself and the fingers on it.
private struct ModelSurface: UIViewRepresentable {
    let stage: ModelStage
    /// Handed in on its own: SwiftUI only updates the view when one of these is different.
    let scene: ModelScene?
    let measuring: Bool
    let insets: EdgeInsets
    let reduceMotion: Bool
    let dark: Bool

    func makeUIView(context: Context) -> ModelSurfaceView { ModelSurfaceView(stage) }

    func updateUIView(_ view: ModelSurfaceView, context: Context) {
        stage.reduceMotion = reduceMotion
        stage.dark = dark
        view.insets = insets
        view.measuring = measuring
        view.show(scene)
    }

    static func dismantleUIView(_ view: ModelSurfaceView, coordinator: ()) { view.stop() }
}

@MainActor
private final class ModelSurfaceView: UIView, UIGestureRecognizerDelegate {
    var insets = EdgeInsets() { didSet { if insets != oldValue { setNeedsLayout() } } }
    /// While measuring every tap sets a point at once: none waits to see whether it becomes a double tap.
    var measuring = false { didSet { twice.isEnabled = !measuring } }

    private let stage: ModelStage
    private let drawing = SCNView(frame: .zero, options: nil)
    private var shown: ModelScene?
    private var firstFrame: FirstFrame?
    private var clock: CADisplayLink?
    private var last: CFTimeInterval = 0
    private let touch = UISelectionFeedbackGenerator()
    private let twice = UITapGestureRecognizer()

    init(_ stage: ModelStage) {
        self.stage = stage
        super.init(frame: .zero)
        // It draws only when something changes.
        drawing.rendersContinuously = false
        drawing.antialiasingMode = .multisampling4X
        drawing.autoenablesDefaultLighting = false
        drawing.isUserInteractionEnabled = false
        addSubview(drawing)
        stage.onMotion = { [weak self] in self?.start() }
        addGestures()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ scene: ModelScene?) {
        guard scene !== shown else { return }
        shown = scene
        firstFrame = nil
        drawing.scene = scene?.scene
        drawing.pointOfView = scene?.camera
        guard let scene else { return }
        let first = FirstFrame { [weak self, weak scene] in self?.drawn(scene) }
        firstFrame = first
        drawing.delegate = first
        drawing.setNeedsDisplay()
        // Whatever happens to that first frame: never a spinner for good.
        // (It must not hold on to the model: stepping quickly through files would keep them all.)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak scene] in self?.drawn(scene) }
    }

    /// The first frame of this model is on screen.
    private func drawn(_ scene: ModelScene?) {
        guard let scene, shown === scene, firstFrame != nil else { return }
        drawing.delegate = nil
        firstFrame = nil
        stage.appeared()
    }

    /// Says once that something was drawn. The drawing has a thread of its own.
    private final class FirstFrame: NSObject, SCNSceneRendererDelegate, @unchecked Sendable {
        private let done: @MainActor () -> Void
        init(_ done: @escaping @MainActor () -> Void) { self.done = done }
        nonisolated func renderer(_ renderer: SCNSceneRenderer, didRenderScene scene: SCNScene, atTime time: TimeInterval) {
            DispatchQueue.main.async { self.done() }
        }
    }

    func stop() {
        clock?.invalidate()
        clock = nil
        stage.onMotion = nil
        drawing.delegate = nil
        firstFrame = nil
        drawing.scene = nil
        shown = nil
        stage.release()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        drawing.frame = bounds
        stage.use(ModelWindow(size: bounds.size, top: insets.top, left: insets.leading, bottom: insets.bottom, right: insets.trailing))
    }

    // MARK: Moving by itself

    private func start() {
        guard clock == nil else { clock?.isPaused = false; return }
        let clock = CADisplayLink(target: Ticker(self), selector: #selector(Ticker.tick))
        clock.add(to: .main, forMode: .common)
        self.clock = clock
        last = 0
    }

    fileprivate func tick(_ clock: CADisplayLink) {
        let seconds = last == 0 ? clock.duration : clock.timestamp - last
        last = clock.timestamp
        if !stage.step(seconds) {
            clock.isPaused = true
            last = 0
        }
    }

    /// The clock holds on to what it calls; this keeps it from holding on to the view.
    private final class Ticker: NSObject {
        weak var view: ModelSurfaceView?
        init(_ view: ModelSurfaceView) { self.view = view }
        @objc @MainActor func tick(_ clock: CADisplayLink) {
            guard let view else { return clock.invalidate() }
            view.tick(clock)
        }
    }

    // MARK: Fingers

    private func addGestures() {
        let turn = UIPanGestureRecognizer(target: self, action: #selector(turned))
        turn.maximumNumberOfTouches = 1
        let move = UIPanGestureRecognizer(target: self, action: #selector(slid))
        move.minimumNumberOfTouches = 2
        move.maximumNumberOfTouches = 2
        let zoom = UIPinchGestureRecognizer(target: self, action: #selector(zoomed))
        twice.addTarget(self, action: #selector(tappedTwice))
        twice.numberOfTapsRequired = 2
        let once = UITapGestureRecognizer(target: self, action: #selector(tapped))
        once.require(toFail: twice)
        for gesture in [turn, move, zoom, twice, once] {
            gesture.delegate = self
            addGestureRecognizer(gesture)
        }
    }

    func gestureRecognizer(_ one: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Zooming and moving with the same two fingers.
        one.view === self && other.view === self && !(one is UITapGestureRecognizer) && !(other is UITapGestureRecognizer)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        stage.hold()
        super.touchesBegan(touches, with: event)
    }

    @objc private func turned(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .changed:
            let by = pan.translation(in: self)
            pan.setTranslation(.zero, in: self)
            stage.turn(by: CGSize(width: by.x, height: by.y))
        case .ended:
            let speed = pan.velocity(in: self)
            stage.letGo(at: CGSize(width: speed.x, height: speed.y))
        default: break
        }
    }

    @objc private func slid(_ pan: UIPanGestureRecognizer) {
        if pan.state == .began { stage.grab(at: pan.location(in: self)) }
        guard pan.state == .changed else { return }
        let by = pan.translation(in: self)
        pan.setTranslation(.zero, in: self)
        stage.move(by: CGSize(width: by.x, height: by.y))
    }

    @objc private func zoomed(_ pinch: UIPinchGestureRecognizer) {
        if pinch.state == .began { stage.grab(at: pinch.location(in: self)) }
        guard pinch.state == .changed, pinch.numberOfTouches > 1 else { return }
        stage.zoom(by: Double(pinch.scale), at: pinch.location(in: self))
        pinch.scale = 1
    }

    @objc private func tappedTwice() { stage.reset() }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        if stage.tap(tap.location(in: self)) { touch.selectionChanged() }
    }
}
#endif

/// Pictures and copies of a model without a screen. (Owner: agent "canvas".)
enum ModelRender {
    /// A picture from the corner on a clear background, for rows and cards.
    /// For big models use `makePicture`, which does the work off the main thread.
    @MainActor static func picture(of model: Model3D, facts: ModelFacts, pixels: Int) -> CGImage? {
        draw(model, pixels: pixels)
    }

    /// The same picture, made off the main thread.
    static func makePicture(of model: Model3D, facts: ModelFacts, pixels: Int) async -> CGImage? {
        await Task.detached(priority: .utility) { draw(model, pixels: pixels) }.value
    }

    private static func draw(_ model: Model3D, pixels: Int) -> CGImage? {
        guard pixels > 0, let mesh = ModelMesh.make(model, small: pixels <= 512) else { return nil }
        let scene = ModelScene(mesh, unit: model.unit)
        let side = min(pixels, 2048)
        // Drawn as if on a small square, so nothing depends on how many pixels it gets.
        let window = ModelWindow(size: CGSize(width: 100, height: 100))
        var orbit = ModelOrbit(.corner)
        orbit.perPoint = orbit.fitted(mesh.outline, window, air: 0.04)
        // A middle grey: it has to stand out from a white card and from a nearly black one.
        scene.colors.model = SIMD3(0.70, 0.73, 0.77)
        scene.show(orbit, window)
        return snapshot(scene, size: CGSize(width: side, height: side)).flatMap(cleanEdges)
    }

    /// Half-covered pixels at the model's edge come out too bright (mixed as light, not as they're shown): on a dark card
    /// that would be a bright rim. This puts them right.
    private static func cleanEdges(_ image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let pixels = context.data?.bindMemory(to: UInt8.self, capacity: width * height * 4) else { return nil }
        for at in stride(from: 0, to: width * height * 4, by: 4) where pixels[at + 3] > 0 && pixels[at + 3] < 255 {
            let alpha = Float(pixels[at + 3]) / 255
            for k in at..<at + 3 {
                let light = min(1, ModelMesher.light(Float(pixels[k]) / 255) / alpha)
                let shown = light <= 0.0031308 ? light * 12.92 : 1.055 * powf(light, 1 / 2.4) - 0.055
                pixels[k] = UInt8(max(0, min(255, shown * alpha * 255)))
            }
        }
        return context.makeImage()
    }

    /// What the scene looks like now, on a clear background.
    static func snapshot(_ scene: ModelScene, size: CGSize) -> CGImage? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene.scene
        renderer.pointOfView = scene.camera
        renderer.autoenablesDefaultLighting = false
        let image = renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
        #if canImport(UIKit)
        return image.cgImage
        #else
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
    }

    /// A .usdz at its real size, for the iPhone's own AR view ("See It in Your Room"). Throws if it can't be made.
    /// It gets a folder of its own, so it can have the model's name: give it to `discard` when it's no longer needed.
    /// A file that doesn't say its unit is taken as millimetres.
    static func usdz(of model: Model3D, facts: ModelFacts, name: String) async throws -> URL {
        let work = Task.detached(priority: .userInitiated) {
            clearOldCopies()
            guard fitsRoom(model) else { throw RoomError.tooDetailed }
            guard let mesh = ModelMesh.make(model) else { throw ModelReadError.empty }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(copyFolder + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(fileName(name)).appendingPathExtension("usdz")
            let scene = ModelCopy.scene(of: mesh, metersPerUnit: model.unit == .meters ? 1 : 0.001)
            guard !Task.isCancelled, scene.write(to: url, options: nil, delegate: nil, progressHandler: nil),
                  FileManager.default.fileExists(atPath: url.path) else {
                discard(url)
                if Task.isCancelled { throw CancellationError() }
                throw RoomError.failed
            }
            return url
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Why there's no copy, to follow "Couldn't get it ready for your room."
    enum RoomError: LocalizedError, Equatable {
        case tooDetailed, failed

        var errorDescription: String? {
            switch self {
            case .tooDetailed: "It has more detail than your iPhone can place there."
            case .failed: "Something went wrong while copying it."
            }
        }
    }

    /// Making the copy takes far more memory than showing the model, and running out would close the app.
    static func fitsRoom(_ model: Model3D) -> Bool {
        let triangles = model.parts.reduce(0) { $0 + $1.indices.count / 3 }
        guard triangles <= 1_000_000 else { return false }
        #if os(iOS)
        // As measured: about 300 bytes a triangle, three times that with colours per point.
        let need = 60_000_000 + model.parts.reduce(0) { $0 + $1.indices.count / 3 * ($1.colors.isEmpty ? 300 : 900) }
        let free = os_proc_available_memory()
        if free > 0, free < need { return false }  // 0: it doesn't say
        #endif
        return true
    }

    /// Copies from before that were never thrown away (the app was closed while the AR view was open).
    private static func clearOldCopies() {
        let files = FileManager.default
        let found = try? files.contentsOfDirectory(at: files.temporaryDirectory, includingPropertiesForKeys: [.creationDateKey])
        for folder in found ?? [] where folder.lastPathComponent.hasPrefix(copyFolder) {
            guard let made = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  made < Date(timeIntervalSinceNow: -3_600) else { continue }
            try? files.removeItem(at: folder)
        }
    }

    /// The model's name as a file name: nothing in it that means something in a path.
    private static func fileName(_ name: String) -> String {
        let kept = name.components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters).union(.newlines)).joined(separator: " ")
        let trimmed = String(kept.trimmingCharacters(in: CharacterSet(charactersIn: " .")).prefix(60))
        return trimmed.isEmpty ? "Model" : trimmed
    }

    /// Throws away a copy that `usdz` made, with the folder it has to itself.
    static func discard(_ url: URL) {
        let folder = url.deletingLastPathComponent()
        guard folder.lastPathComponent.hasPrefix(copyFolder) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    private static let copyFolder = "lekora-ar-"
}
