import ImageIO
import SceneKit
import SwiftUI
import XCTest
@testable import Lekora

/// The 3D model on screen: shading, camera, cut, measuring, pictures and the AR copy (docs/file-viewer.md).
@MainActor
final class ModelCanvasTests: XCTestCase {

    // MARK: Models made here

    /// A closed (radius, height) outline turned around the z axis.
    private func turned(_ outline: [(Float, Float)], _ sides: Int = 72) -> Model3D.Part {
        var part = Model3D.Part(positions: [], indices: [])
        func corner(_ i: Int, _ k: Int) -> UInt32 {
            let (r, z) = outline[i % outline.count], a = 2 * Float.pi * Float(k % sides) / Float(sides)
            part.positions.append(SIMD3(r * cos(a), r * sin(a), z))
            return UInt32(part.positions.count - 1)
        }
        for i in outline.indices {
            for k in 0..<sides {
                if outline[i].0 > 0 { part.indices += [corner(i, k), corner(i, k + 1), corner(i + 1, k + 1)] }
                if outline[(i + 1) % outline.count].0 > 0 { part.indices += [corner(i, k), corner(i + 1, k + 1), corner(i + 1, k)] }
            }
        }
        return part
    }

    /// 54 mm wide, 166 mm tall, hollow, open at the top.
    private var bottle: Model3D {
        Model3D(parts: [turned([(0, 0), (24, 0), (27, 3), (27, 120), (17, 146), (16, 150), (16, 166),
                                (14, 166), (14, 150), (15, 145), (25, 119), (25, 4), (0, 4)])], unit: .millimeters, up: .z)
    }

    private func box(_ size: SIMD3<Float>, at: SIMD3<Float> = .zero, color: SIMD4<Float>? = nil) -> Model3D.Part {
        var part = Model3D.Part(positions: [], indices: [0, 2, 1, 1, 2, 3, 4, 5, 6, 5, 7, 6, 0, 1, 4, 1, 5, 4,
                                                         2, 6, 3, 3, 6, 7, 0, 4, 2, 2, 4, 6, 1, 3, 5, 3, 7, 5], color: color)
        for z in 0...1 { for y in 0...1 { for x in 0...1 { part.positions.append(at + size * SIMD3(Float(x), Float(y), Float(z))) } } }
        return part
    }

    private func stage(_ model: Model3D, _ window: ModelWindow? = nil) async -> ModelStage {
        let stage = ModelStage(model: model, facts: ModelFacts(model))
        stage.reduceMotion = true
        stage.use(window ?? ModelWindow(size: CGSize(width: 390, height: 700), top: 50, bottom: 110))
        await stage.prepare()
        return stage
    }

    // MARK: Shading

    func testFlatFacesStayFlatAndRoundOnesAreSmooth() throws {
        let cube = try XCTUnwrap(ModelMesh.make(Model3D(parts: [box(SIMD3(10, 10, 10))], unit: .millimeters, up: .z)))
        XCTAssertEqual(cube.surfaces[0].pointCount, 24)  // every corner three times, once for each side it's on
        XCTAssertTrue(cube.surfaces[0].solid)

        // A plain cylinder, every triangle with points of its own (like STL): its wall shares them again.
        let cylinder = try XCTUnwrap(ModelMesh.make(Model3D(parts: [turned([(0, 0), (10, 0), (10, 30), (0, 30)])], unit: .millimeters, up: .z)))
        XCTAssertEqual(cylinder.surfaces[0].pointCount, 72 * 4 + 2)
        cylinder.surfaces[0].points.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Float.self)
            for i in 0..<cylinder.surfaces[0].pointCount {
                let point = SIMD3(p[i * 6], 0, p[i * 6 + 2]), normal = SIMD3(p[i * 6 + 3], p[i * 6 + 4], p[i * 6 + 5])
                if abs(normal.y) > 0.5 { XCTAssertEqual(abs(normal.y), 1, accuracy: 0.001) }
                else { XCTAssertGreaterThan(simd_dot(simd_normalize(point), normal), 0.9999) }  // straight out, whichever way it's split
            }
        }
    }

    func testAnInsideOutFileIsTurnedAndAnOpenOneIsNotSolid() throws {
        var part = box(SIMD3(10, 10, 10))
        for t in stride(from: 0, to: part.indices.count, by: 3) { part.indices.swapAt(t + 1, t + 2) }
        let mesh = try XCTUnwrap(ModelMesh.make(Model3D(parts: [part], unit: .millimeters, up: .z)))
        XCTAssertTrue(mesh.surfaces[0].solid)
        for t in 0..<12 {
            let c = mesh.surfaces[0].corners(of: t)
            XCTAssertGreaterThan(simd_dot(simd_cross(c[1] - c[0], c[2] - c[0]), c[0] + c[1] + c[2]), 0)
        }
        part.indices.removeLast(6)
        XCTAssertEqual(ModelMesh.make(Model3D(parts: [part], unit: .millimeters, up: .z))?.surfaces[0].solid, false)
    }

    private func inwards(_ part: Model3D.Part) -> Model3D.Part {
        var part = part
        for t in stride(from: 0, to: part.indices.count, by: 3) { part.indices.swapAt(t + 1, t + 2) }
        return part
    }

    /// Several bodies in one part, as in an STL file.
    private func together(_ parts: Model3D.Part...) -> Model3D {
        var one = Model3D.Part(positions: [], indices: [])
        for part in parts {
            one.indices += part.indices.map { $0 + UInt32(one.positions.count) }
            one.positions += part.positions
        }
        return Model3D(parts: [one], unit: .millimeters, up: .z)
    }

    /// What the triangles with all corners in a box enclose, in cubic file units: below 0 when they face inwards.
    private func volume(_ mesh: ModelMesh, _ low: SIMD3<Float>, _ high: SIMD3<Float>) -> Float {
        let a = mesh.space.toScene(low), b = mesh.space.toScene(high)
        let from = simd_min(a, b) - 1e-4, to = simd_max(a, b) + 1e-4, middle = (a + b) / 2
        var six: Float = 0
        for surface in mesh.surfaces {
            surface.points.withUnsafeBytes { rawPoints in surface.indices.withUnsafeBytes { rawIndices in
                let p = rawPoints.bindMemory(to: Float.self), at = rawIndices.bindMemory(to: UInt32.self)
                for t in 0..<surface.triangles {
                    let c = (0..<3).map { k -> SIMD3<Float> in let i = Int(at[t * 3 + k]) * 6; return SIMD3(p[i], p[i + 1], p[i + 2]) }
                    guard c.allSatisfy({ all($0 .>= from) && all($0 .<= to) }) else { continue }
                    six += simd_dot(c[0] - middle, simd_cross(c[1] - middle, c[2] - middle))
                }
            } }
        }
        return six / 6 / pow(mesh.space.scale, 3)
    }

    /// Each body in a file is judged on its own, and a hollow in one stays a hollow.
    func testEveryBodyFacesOutwardsButHollowsStay() throws {
        let big = box(SIMD3(30, 30, 30)), beside = box(SIMD3(20, 20, 20), at: SIMD3(40, 5, 0)), hollow = box(SIMD3(10, 10, 10), at: SIMD3(8, 9, 11))
        func hollowVolume(_ mesh: ModelMesh) -> Float { volume(mesh, SIMD3(8, 9, 11), SIMD3(18, 19, 21)) }

        var mesh = try XCTUnwrap(ModelMesh.make(together(big, inwards(beside))))
        XCTAssertEqual(mesh.surfaces.map(\.solid), [true])
        XCTAssertEqual(volume(mesh, SIMD3(40, 5, 0), SIMD3(60, 25, 20)), 8_000, accuracy: 20)
        XCTAssertEqual(volume(mesh, .zero, SIMD3(30, 30, 30)), 27_000, accuracy: 50)

        mesh = try XCTUnwrap(ModelMesh.make(together(big, inwards(hollow))))
        XCTAssertEqual(hollowVolume(mesh), -1_000, accuracy: 5)
        XCTAssertEqual(volume(mesh, .zero, SIMD3(30, 30, 30)), 26_000, accuracy: 50)

        // The whole file inside out, hollow and all: both are turned.
        mesh = try XCTUnwrap(ModelMesh.make(together(inwards(big), hollow)))
        XCTAssertEqual(hollowVolume(mesh), -1_000, accuracy: 5)
        XCTAssertEqual(volume(mesh, .zero, SIMD3(30, 30, 30)), 26_000, accuracy: 50)

        // Something loose in the hollow is a body again.
        mesh = try XCTUnwrap(ModelMesh.make(together(big, inwards(hollow), inwards(box(SIMD3(4, 4, 4), at: SIMD3(11, 12, 14))))))
        XCTAssertEqual(volume(mesh, SIMD3(11, 12, 14), SIMD3(15, 16, 18)), 64, accuracy: 1)
    }

    /// One open part among many (or in the same file part) must not take the cut colour from the closed ones.
    func testOneOpenPartDoesNotSpoilTheRest() throws {
        var open = box(SIMD3(8, 8, 8), at: SIMD3(-20, 0, 0))
        open.indices.removeLast(6)
        let many = (0..<30).map { box(SIMD3(8, 8, 8), at: SIMD3(Float($0 % 6) * 10, Float($0 / 6) * 10, 0)) }
        var mesh = try XCTUnwrap(ModelMesh.make(Model3D(parts: many + [open], unit: .millimeters, up: .z)))
        XCTAssertEqual(mesh.surfaces.count, 2)
        XCTAssertEqual(mesh.surfaces.filter(\.solid).map(\.triangles), [360])
        XCTAssertEqual(mesh.surfaces.filter { !$0.solid }.map(\.triangles), [10])

        mesh = try XCTUnwrap(ModelMesh.make(together(many[0], open)))
        XCTAssertEqual(mesh.surfaces.filter(\.solid).map(\.triangles), [12])
        XCTAssertEqual(mesh.surfaces.filter { !$0.solid }.map(\.triangles), [10])
    }

    private func png(_ side: Int, _ shade: Double) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: shade, green: 0.5, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let data = NSMutableData()
        let file = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(file, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(file))
        return data as Data
    }

    private func pictured(_ pictures: [Data]) -> Model3D {
        Model3D(parts: pictures.enumerated().map { n, picture in
            var part = box(SIMD3(8, 8, 8), at: SIMD3(Float(n % 10) * 10, Float(n / 10) * 10, 0))
            part.uvs = part.positions.map { SIMD2($0.x / 100, $0.y / 100) }
            part.texture = picture
            return part
        }, unit: .meters, up: .y)
    }

    /// Sixty parts with the same picture took 2.3 GB: it was unpacked sixty times.
    func testAPictureOnManyPartsIsUnpackedOnce() throws {
        let model = pictured(Array(repeating: try png(2_048, 0.4), count: 60))
        let mesh = try XCTUnwrap(ModelMesh.make(model))
        XCTAssertEqual(mesh.surfaces.count, 60)
        XCTAssertEqual(Set(mesh.surfaces.compactMap(\.texture).map(ObjectIdentifier.init)).count, 1)
        XCTAssertEqual(mesh.surfaces[0].texture?.width, 2_048)
        XCTAssertEqual(ModelMesh.make(model, small: true)?.surfaces[0].texture?.width, 256)
    }

    func testManyDifferentPicturesStayWithinWhatAPhoneHas() throws {
        let model = pictured(try (0..<30).map { try png(1_500, Double($0) / 30) } + [Data("no picture".utf8)])
        for (small, most) in [(false, 24_000_000), (true, 1_000_000)] {
            let mesh = try XCTUnwrap(ModelMesh.make(model, small: small))
            let pictures = mesh.surfaces.compactMap(\.texture)
            XCTAssertEqual(mesh.surfaces.count, 31)
            XCTAssertEqual(pictures.count, 30)  // the broken one is just left out
            XCTAssertLessThanOrEqual(pictures.reduce(0) { $0 + $1.width * $1.height }, most)
            XCTAssertGreaterThan(pictures[0].width, small ? 100 : 700)
        }
    }

    func testBrokenNumbersAndEmptyModels() async {
        var part = box(SIMD3(10, 10, 10))
        part.positions.append(SIMD3(.nan, 0, 0))
        part.positions.append(SIMD3(.infinity, 0, 0))
        part.indices += [0, 1, 8, 0, 1, 9, 0, 1, 4_000_000_000, 5]  // not a number, endless, points nowhere, half a triangle
        let mesh = ModelMesh.make(Model3D(parts: [part], unit: .millimeters, up: .z))
        XCTAssertEqual(mesh?.triangles, 15)
        XCTAssertEqual(mesh?.outline.allSatisfy { simd_length($0) < 1.01 }, true)

        for nothing in [[], [Model3D.Part(positions: [], indices: [])], [Model3D.Part(positions: [SIMD3(1, 1, 1)], indices: [0, 0, 0])],
                        [Model3D.Part(positions: [SIMD3(repeating: .nan)], indices: [0, 0, 0])]] {
            let stage = await stage(Model3D(parts: nothing, unit: .unknown, up: .y))
            XCTAssertTrue(stage.nothingToSee)
            XCTAssertNil(ModelRender.picture(of: stage.model, facts: stage.facts, pixels: 64))
        }
    }

    func testTinyHugeAndFarAwayModelsSitTheSame() throws {
        for (size, at) in [(Float(0.0001), Float(0)), (0.1, 0), (20_000, 0), (50, 100_000)] {
            let part = box(SIMD3(size, size, size * 2), at: SIMD3(at, at, at))
            let mesh = try XCTUnwrap(ModelMesh.make(Model3D(parts: [part], unit: .millimeters, up: .z)))
            XCTAssertEqual(simd_length(mesh.high), 1, accuracy: 0.001)
            XCTAssertEqual(mesh.high.y, 0.8165, accuracy: 0.001)  // the file's z is up
            let corner = part.positions[7]
            XCTAssertLessThan(simd_distance(mesh.space.toFile(mesh.space.toScene(corner)), corner), max(size, at) * 1e-5)
        }
    }

    // MARK: Camera

    func testAllOfItFitsFromEverySideInEveryWindow() async {
        let ruler = Model3D(parts: [box(SIMD3(300, 20, 3))], unit: .millimeters, up: .z)
        let windows = [ModelWindow(size: CGSize(width: 390, height: 700), top: 50, bottom: 110),
                       ModelWindow(size: CGSize(width: 800, height: 390), left: 60, bottom: 110, right: 60),
                       ModelWindow(size: CGSize(width: 390, height: 844), top: 100, bottom: 300),
                       ModelWindow(size: CGSize(width: 1000, height: 1000))]
        for model in [bottle, ruler] {
            for window in windows {
                let stage = await stage(model, window)
                let free = CGRect(x: window.left, y: window.top, width: window.size.width - window.left - window.right,
                                  height: window.size.height - window.top - window.bottom)
                // Every point there is, not the few the camera goes by.
                let all = Array(Set(points(of: stage.scene!.mesh)))
                func bounds() -> CGRect {
                    var low = CGPoint(x: CGFloat.infinity, y: .infinity), high = CGPoint(x: -CGFloat.infinity, y: -.infinity)
                    for point in all {
                        let at = stage.orbit.onScreen(point, window)
                        low = CGPoint(x: min(low.x, at.x), y: min(low.y, at.y))
                        high = CGPoint(x: max(high.x, at.x), y: max(high.y, at.y))
                    }
                    return CGRect(x: low.x, y: low.y, width: high.x - low.x, height: high.y - low.y)
                }
                for side in ModelStage.Side.allCases {
                    stage.look(from: side)
                    XCTAssertTrue(free.contains(bounds()), "\(side) \(window)")
                    if side != .corner {
                        XCTAssertGreaterThan(max(bounds().width / free.width, bounds().height / free.height), 0.75, "\(side) \(window)")
                    }
                    // Turned from there, it stays in sight.
                    for _ in 0..<12 {
                        stage.turn(by: CGSize(width: 40, height: 9))
                        XCTAssertTrue(free.insetBy(dx: -1, dy: -1).contains(bounds()), "\(side) \(window)")
                    }
                }
            }
        }
    }

    private func points(of mesh: ModelMesh) -> [SIMD3<Float>] {
        mesh.surfaces.flatMap { surface in
            surface.points.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: Float.self)
                return (0..<surface.pointCount).map { SIMD3(p[$0 * 6], p[$0 * 6 + 1], p[$0 * 6 + 2]) }
            }
        }
    }

    /// Seen from above, the shoulder of a bottle is closer than its foot, and so it's the widest (it was cut off).
    func testABottleFitsFromAbove() async {
        let window = ModelWindow(size: CGSize(width: 390, height: 844), top: 97, bottom: 185)
        let stage = await stage(bottle, window)
        for cut in [0, 0.5] {
            stage.cut = cut
            stage.look(from: .top)
            let across = points(of: stage.scene!.mesh).map { stage.orbit.onScreen($0, window) }
            XCTAssertGreaterThan(across.map(\.x).min()!, 5)
            XCTAssertLessThan(across.map(\.x).max()!, 385)
            XCTAssertGreaterThan(across.map(\.y).min()!, 97)
            XCTAssertLessThan(across.map(\.y).max()!, 844 - 185)
        }
    }

    /// Only some points of a big model are looked at: they must not all be on one side of it.
    func testABigRoundModelFitsToo() throws {
        var outline: [(Float, Float)] = [(0, 0)]
        for i in 0...1_250 { outline.append((20 + 6 * sin(Float(i) / 200), Float(i) / 12)) }
        outline.append((0, 105))
        let mesh = try XCTUnwrap(ModelMesh.make(Model3D(parts: [turned(outline, 160)], unit: .millimeters, up: .z)))
        let window = ModelWindow(size: CGSize(width: 390, height: 844), top: 97, bottom: 185), all = points(of: mesh)
        XCTAssertGreaterThan(all.count, 150_000)
        XCTAssertLessThan(mesh.outline.count, 1_000)
        for side in ModelStage.Side.allCases {
            let orbit = ModelOrbit(side)
            XCTAssertEqual(orbit.fitted(mesh.outline, window) / orbit.fitted(all, window), 1, accuracy: 0.03, "\(side)")
        }

        // Twelve points a ring and twelve times too many of them: every twelfth would be a single line down one side.
        var pipe: [Float] = []
        for i in 0..<480_000 {
            let turn = Float(i % 12) / 12 * 2 * .pi
            pipe += [cos(turn), Float(i / 12) / 40_000, sin(turn)]
        }
        let found = pipe.withUnsafeBytes { ModelMesher.outermost(Data($0), count: 480_000, stride: 3) }
        XCTAssertGreaterThan(found.map(\.x).max()!, 0.99)
        XCTAssertLessThan(found.map(\.x).min()!, -0.99)
        XCTAssertLessThan(found.map(\.z).min()!, -0.99)
    }

    #if os(iOS)
    private func show(_ stage: ModelStage) throws -> UIWindow {
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(rootView: ModelCanvas(stage: stage))
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    private func wait(_ seconds: Double = 3, until done: () -> Bool) async -> Bool {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end {
            if done() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return done()
    }

    /// Two quick taps are two points: while measuring, no tap waits for a second one.
    func testMeasuringTurnsTheDoubleTapOff() async throws {
        let stage = ModelStage(model: bottle, facts: ModelFacts(bottle))
        let window = try show(stage)
        defer { window.isHidden = true }
        func doubleTap(in view: UIView) -> UIGestureRecognizer? {
            let own = String(describing: type(of: view)).contains("ModelSurface") ? view.gestureRecognizers : nil
            if let found = own?.first(where: { ($0 as? UITapGestureRecognizer)?.numberOfTapsRequired == 2 }) { return found }
            for inner in view.subviews { if let found = doubleTap(in: inner) { return found } }
            return nil
        }
        let before = await wait { doubleTap(in: window)?.isEnabled == true }
        XCTAssertTrue(before)
        stage.measuring = true
        let during = await wait { doubleTap(in: window)?.isEnabled == false }
        XCTAssertTrue(during)
        stage.measuring = false
        let after = await wait { doubleTap(in: window)?.isEnabled == true }
        XCTAssertTrue(after)
    }

    /// Stepping quickly through files: a model that's gone from the screen is gone from memory, not seconds later.
    func testAModelSteppedPastIsLetGoAtOnce() async throws {
        var stage: ModelStage? = ModelStage(model: bottle, facts: ModelFacts(bottle))
        let window = try show(stage!)
        defer { window.isHidden = true }
        let there = await wait { stage?.scene != nil }
        XCTAssertTrue(there)
        weak let scene = stage?.scene
        window.layoutIfNeeded()
        window.rootViewController = UIViewController()
        stage = nil
        let gone = await wait(1.2) { scene == nil }  // it used to be held for 2 seconds
        XCTAssertTrue(gone)
    }
    #endif

    func testTurningKeepsItUprightAndZoomStaysUnderTheFingers() async {
        let stage = await stage(bottle)
        stage.turn(by: CGSize(width: 0, height: 5_000))
        XCTAssertEqual(stage.orbit.pitch, .pi / 2, accuracy: 0.0001)
        XCTAssertEqual(stage.orbit.right.y, 0)
        stage.look(from: .front)

        let finger = CGPoint(x: 210, y: 250)
        let line = stage.orbit.sight(finger, stage.window)
        let spot = stage.scene!.hit(from: line.from, direction: line.direction)!
        XCTAssertEqual(stage.orbit.onScreen(spot, stage.window).x, finger.x, accuracy: 0.1)
        stage.grab(at: finger)
        for _ in 0..<10 { stage.zoom(by: 1.15, at: finger) }
        XCTAssertEqual(stage.orbit.onScreen(spot, stage.window).x, finger.x, accuracy: 1)
        XCTAssertEqual(stage.orbit.onScreen(spot, stage.window).y, finger.y, accuracy: 1)
        stage.move(by: CGSize(width: 30, height: -20))
        XCTAssertEqual(stage.orbit.onScreen(spot, stage.window).x, finger.x + 30, accuracy: 1)
        XCTAssertEqual(stage.orbit.onScreen(spot, stage.window).y, finger.y - 20, accuracy: 1)

        // Never out of reach, never lost.
        stage.zoom(by: 1e9, at: finger)
        XCTAssertGreaterThan(stage.orbit.perPoint, 1e-6)
        stage.zoom(by: 1e-9, at: finger)
        XCTAssertLessThan(stage.orbit.perPoint, 0.05)
        stage.move(by: CGSize(width: 1e7, height: 1e7))
        XCTAssertLessThanOrEqual(simd_length(stage.orbit.target), 1.0001)
    }

    func testMovedIsOnlyTrueAfterFingers() async {
        let stage = await stage(bottle)
        XCTAssertFalse(stage.moved)
        stage.turn(by: CGSize(width: 10, height: 0))
        XCTAssertTrue(stage.moved)
        stage.look(from: .top)
        XCTAssertFalse(stage.moved)
        stage.zoom(by: 1.2, at: CGPoint(x: 100, y: 100))
        XCTAssertTrue(stage.moved)
        stage.reset()
        XCTAssertFalse(stage.moved)
        XCTAssertEqual(stage.orbit.yaw, ModelOrbit(.corner).yaw, accuracy: 0.0001)
    }

    /// Steps until nothing moves any more. Returns how many frames that took.
    private func settle(_ stage: ModelStage) -> Int {
        var frames = 0
        while frames < 1_000, stage.step(1 / 60) { frames += 1 }
        return frames
    }

    func testAnimationsArriveAndStop() async {
        let stage = await stage(bottle)
        stage.reduceMotion = false
        var asked = 0
        stage.onMotion = { asked += 1 }
        stage.look(from: .back)
        XCTAssertEqual(asked, 1)
        XCTAssertNotEqual(stage.orbit.yaw, .pi, accuracy: 0.01)
        XCTAssertTrue((10...60).contains(settle(stage)))
        XCTAssertEqual(stage.orbit.yaw, .pi, accuracy: 0.0001)

        // Let go while turning: it glides on, slower and slower, and stops.
        stage.turn(by: CGSize(width: 10, height: 0))
        let before = stage.orbit.yaw
        stage.letGo(at: CGSize(width: 800, height: 0))
        XCTAssertTrue((10...200).contains(settle(stage)))
        XCTAssertLessThan(stage.orbit.yaw, before - 0.3)

        // See Inside: a jump is animated, a slider isn't.
        stage.cut = 0.5
        XCTAssertNil(stage.scene?.cut)
        XCTAssertGreaterThan(settle(stage), 5)
        let half = stage.scene?.cut?.offset
        stage.cut = 0.55
        XCTAssertNotEqual(stage.scene?.cut?.offset, half)
        XCTAssertFalse(stage.step(1 / 60))

        // Touched halfway: it stops there, and that counts as moved.
        stage.look(from: .front)
        _ = stage.step(1 / 60)
        stage.hold()
        XCTAssertFalse(stage.step(1 / 60))
        XCTAssertTrue(stage.moved)
    }

    func testControlsThatComeAndGo() async {
        let stage = await stage(bottle)
        stage.reduceMotion = false
        stage.onMotion = {}
        var window = stage.window
        window.bottom = 220
        let whole = stage.orbit.perPoint

        // Before the first frame it's simply there.
        stage.use(window)
        XCTAssertEqual(stage.window, window)
        XCTAssertGreaterThan(stage.orbit.perPoint, whole)

        stage.appeared()
        window.bottom = 110
        stage.use(window)
        XCTAssertEqual(stage.window.bottom, 220)
        XCTAssertTrue(stage.step(1 / 60))
        XCTAssertTrue((111...219).contains(stage.window.bottom))
        XCTAssertGreaterThan(settle(stage), 5)
        XCTAssertEqual(stage.window, window)
        XCTAssertEqual(stage.orbit.perPoint, whole, accuracy: 1e-9)

        // Zoomed in: it stays where it is on screen.
        stage.zoom(by: 3, at: CGPoint(x: 200, y: 200))
        let spot = SIMD3<Float>(0.1, 0.5, 0.1), was = stage.orbit.onScreen(spot, stage.window)
        window.bottom = 300
        stage.use(window)
        XCTAssertEqual(stage.orbit.onScreen(spot, stage.window).x, was.x, accuracy: 0.01)
        XCTAssertEqual(stage.orbit.onScreen(spot, stage.window).y, was.y, accuracy: 0.01)
    }

    // MARK: Looking inside and measuring

    func testMeasuring() async throws {
        let stage = await stage(Model3D(parts: [box(SIMD3(40, 20, 60))], unit: .millimeters, up: .z))
        stage.look(from: .front)
        let scene = try XCTUnwrap(stage.scene)
        func at(_ x: Float, _ z: Float) -> CGPoint { stage.orbit.onScreen(scene.mesh.space.toScene(SIMD3(x, 0, z)), stage.window) }

        stage.tap(at(20, 30))
        XCTAssertNil(stage.distance)
        XCTAssertFalse(stage.firstPointSet)  // not measuring: a tap does nothing
        stage.measuring = true
        XCTAssertTrue(stage.tap(at(10, 30)))
        XCTAssertTrue(stage.firstPointSet)
        XCTAssertFalse(stage.tap(CGPoint(x: 5, y: 60)))  // beside the model
        XCTAssertTrue(stage.tap(at(30, 30)))
        XCTAssertFalse(stage.firstPointSet)
        XCTAssertEqual(try XCTUnwrap(stage.distance), 20, accuracy: 0.05)

        // A third starts again; close to a corner means the corner.
        stage.tap(CGPoint(x: at(0, 0).x + 5, y: at(0, 0).y - 5))
        XCTAssertNil(stage.distance)
        XCTAssertTrue(stage.firstPointSet)
        stage.tap(CGPoint(x: at(0, 60).x - 5, y: at(0, 60).y + 4))  // even just beside it
        XCTAssertEqual(try XCTUnwrap(stage.distance), 60, accuracy: 0.05)
        stage.clearMeasure()
        XCTAssertNil(stage.distance)
        XCTAssertTrue(scene.measured.isEmpty)
    }

    /// A point on something the cut takes away would hang in the air.
    func testCuttingPastAMeasuredPointClearsTheMeasurement() async {
        let stage = await stage(Model3D(parts: [box(SIMD3(60, 60, 60))], unit: .millimeters, up: .z))
        stage.look(from: .front)
        stage.cut = 0.2
        stage.measuring = true
        let middle = CGPoint(x: 195, y: 320)
        stage.tap(CGPoint(x: middle.x - 40, y: middle.y))
        stage.tap(CGPoint(x: middle.x + 40, y: middle.y))
        XCTAssertNotNil(stage.distance)
        stage.cut = 0.1  // less is cut away: the points are still on it
        XCTAssertNotNil(stage.distance)
        stage.cut = 0.6
        XCTAssertNil(stage.distance)
        XCTAssertEqual(stage.scene?.measured.count, 0)
        XCTAssertTrue(stage.measuring)

        stage.tap(middle)
        XCTAssertTrue(stage.firstPointSet)
        stage.cut = 0.9
        XCTAssertFalse(stage.firstPointSet)
    }

    func testTheCutTakesTheFrontAwayAndCanBeMeasured() async throws {
        let stage = await stage(bottle)
        let scene = try XCTUnwrap(stage.scene)
        func looking(_ x: Float, _ z: Float) -> Float? {
            let from = scene.mesh.space.toScene(SIMD3(x, -300, z))
            return scene.hit(from: from, direction: SIMD3(0, 0, -1)).map { scene.mesh.space.toFile($0).y }
        }
        XCTAssertEqual(try XCTUnwrap(looking(1, 60)), -27, accuracy: 0.1)
        stage.cut = 0.5
        let plane = scene.mesh.space.toFile(SIMD3(0, 0, try XCTUnwrap(scene.cut).offset)).y
        XCTAssertEqual(plane, -0.8, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(looking(1, 60)), 25, accuracy: 0.1)   // through the hollow, onto the far wall
        XCTAssertEqual(try XCTUnwrap(looking(26, 60)), plane, accuracy: 0.1)  // onto the cut wall itself
        stage.cut = 1
        XCTAssertEqual(try XCTUnwrap(looking(1, 60)), 25.4, accuracy: 0.5)  // a slice is always left
        stage.cut = 0
        XCTAssertNil(scene.cut)
        XCTAssertEqual(try XCTUnwrap(looking(1, 60)), -27, accuracy: 0.1)

        // From behind, it's the back that goes.
        stage.look(from: .back)
        stage.cut = 0.5
        XCTAssertEqual(try XCTUnwrap(scene.cut).normal, SIMD3(0, 0, -1))
    }

    // MARK: Pictures

    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [Int] {
        var data = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &data, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: -x, y: y + 1 - image.height, width: image.width, height: image.height))
        return data.map(Int.init)
    }

    func testTheCutLooksLikeSolidMaterial() async throws {
        let stage = await stage(Model3D(parts: [box(SIMD3(40, 20, 60))], unit: .millimeters, up: .z))
        stage.look(from: .front)
        let size = CGSize(width: 390, height: 700)
        let whole = pixel(try XCTUnwrap(ModelRender.snapshot(stage.scene!, size: size)), 195, 320)
        XCTAssertLessThan(abs(whole[0] - whole[2]), 25)  // grey
        stage.cut = 0.5
        let open = pixel(try XCTUnwrap(ModelRender.snapshot(stage.scene!, size: size)), 195, 320)
        XCTAssertGreaterThan(open[0], open[2] + 80)  // apricot
        XCTAssertEqual(open[3], 255)
    }

    /// Made on another thread, used on this one: what's set later must win (the plate and the page behind were missing).
    func testThePageIsAlwaysBehindIt() async throws {
        for _ in 0..<6 {
            let stage = await stage(bottle)
            let corner = pixel(try XCTUnwrap(ModelRender.snapshot(stage.scene!, size: CGSize(width: 195, height: 350))), 2, 2)
            XCTAssertGreaterThan(corner[0], 200)
            XCTAssertEqual(corner[3], 255)
        }
    }

    func testPictureForARow() async throws {
        let model = Model3D(parts: [box(SIMD3(10, 10, 10), color: SIMD4(0.8, 0.1, 0.1, 1))], unit: .millimeters, up: .z)
        let made = await ModelRender.makePicture(of: model, facts: ModelFacts(model), pixels: 126)
        for picture in [made, ModelRender.picture(of: model, facts: ModelFacts(model), pixels: 126)] {
            let picture = try XCTUnwrap(picture)
            XCTAssertEqual(picture.width, 126)
            XCTAssertEqual(pixel(picture, 1, 1), [0, 0, 0, 0])
            let middle = pixel(picture, 63, 63)
            XCTAssertEqual(middle[3], 255)
            XCTAssertGreaterThan(middle[0], middle[1] + 60)
        }
    }

    // MARK: The AR copy

    func testTheCopyForARIsRealSizeUprightAndNamed() async throws {
        let url = try await ModelRender.usdz(of: bottle, facts: ModelFacts(bottle), name: "My ../bottle: 1")
        XCTAssertEqual(url.pathExtension, "usdz")
        XCTAssertFalse(url.lastPathComponent.contains(":"))
        let box = try SCNScene(url: url, options: nil).rootNode.boundingBox
        XCTAssertEqual(Float(box.max.y - box.min.y), 0.166, accuracy: 0.0005)  // metres, standing up
        XCTAssertEqual(Float(box.max.x - box.min.x), 0.054, accuracy: 0.0005)
        XCTAssertEqual(Float(box.min.y), 0, accuracy: 0.0005)  // on the floor
        ModelRender.discard(url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))

        // Only its own folders: anything else is left alone.
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("keep-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: other)
        ModelRender.discard(other)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        try FileManager.default.removeItem(at: other)
    }

    /// The copy takes far more memory than the model itself: too much of it would close the app.
    func testAVeryDetailedModelIsNotCopiedForAR() async throws {
        var part = box(SIMD3(1, 1, 1))
        part.indices = (0..<1_000_001).flatMap { _ in [0, 2, 1] as [UInt32] }
        let model = Model3D(parts: [part], unit: .meters, up: .y)
        do {
            ModelRender.discard(try await ModelRender.usdz(of: model, facts: ModelFacts(model), name: "big"))
            XCTFail("it should have said no")
        } catch {
            XCTAssertEqual(error as? ModelRender.RoomError, .tooDetailed)
            XCTAssertEqual(error.localizedDescription, "It has more detail than your iPhone can place there.")
        }
    }

    func testOldCopiesForARAreThrownAway() async throws {
        let files = FileManager.default
        func folder(_ name: String, hours: Double) throws -> URL {
            let url = files.temporaryDirectory.appendingPathComponent(name + UUID().uuidString, isDirectory: true)
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            try files.setAttributes([.creationDate: Date(timeIntervalSinceNow: -hours * 3_600)], ofItemAtPath: url.path)
            return url
        }
        let old = try folder("lekora-ar-", hours: 5), inUse = try folder("lekora-ar-", hours: 0), other = try folder("else-", hours: 5)
        defer { for url in [old, inUse, other] { try? files.removeItem(at: url) } }
        ModelRender.discard(try await ModelRender.usdz(of: bottle, facts: ModelFacts(bottle), name: "bottle"))
        XCTAssertFalse(files.fileExists(atPath: old.path))
        XCTAssertTrue(files.fileExists(atPath: inUse.path))
        XCTAssertTrue(files.fileExists(atPath: other.path))
    }

    func testTheCopyForARKeepsColoursPerPoint() async throws {
        var part = box(SIMD3(1, 1, 1))
        part.colors = part.positions.map { _ in SIMD4(0, 1, 0, 1) }
        let model = Model3D(parts: [part], unit: .meters, up: .y)
        let url = try await ModelRender.usdz(of: model, facts: ModelFacts(model), name: "green")
        defer { ModelRender.discard(url) }
        let scene = try SCNScene(url: url, options: nil)
        XCTAssertEqual(Float(scene.rootNode.boundingBox.max.y), 1, accuracy: 0.001)
        var found: SCNGeometry?
        scene.rootNode.enumerateHierarchy { node, _ in if let geometry = node.geometry { found = geometry } }
        XCTAssertNotNil(found?.firstMaterial?.diffuse.contents)
        XCTAssertFalse(try XCTUnwrap(found).sources(for: .texcoord).isEmpty)
    }

    // MARK: The rest

    func testThePlatesSquares() {
        XCTAssertEqual(ModelScene.step(across: 54, .millimeters), 10)
        XCTAssertEqual(ModelScene.step(across: 0.054, .meters), 0.01)
        XCTAssertEqual(ModelScene.step(across: 4, .millimeters), 0.5)
        XCTAssertEqual(ModelScene.step(across: 9_000, .millimeters), 2_000)
        XCTAssertEqual(ModelScene.step(across: 0, .unknown), 10)
    }

    func testTheMemoryComesBack() async {
        let stage = await stage(bottle)
        weak var scene = stage.scene
        XCTAssertNotNil(scene)
        stage.turn(by: CGSize(width: 50, height: 0))
        let view = stage.orbit
        stage.release()
        XCTAssertNil(scene)
        XCTAssertFalse(stage.ready)
        // Shown again: the same view as before.
        await stage.prepare()
        XCTAssertNotNil(stage.scene)
        XCTAssertEqual(stage.orbit.yaw, view.yaw, accuracy: 1e-9)
    }

    func testAMillionTrianglesAreReadyQuickly() async {
        var outline: [(Float, Float)] = [(0, 0)]
        for i in 0...500 { outline.append((20 + 3 * sin(Float(i) / 25), Float(i) / 5)) }
        outline.append((0, 100))
        let part = turned(outline, 1_000), start = Date()
        let mesh = ModelMesh.make(Model3D(parts: [part], unit: .millimeters, up: .z))
        XCTAssertEqual(mesh?.triangles, part.indices.count / 3)
        XCTAssertEqual(mesh?.surfaces[0].solid, true)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)  // about 0.4 s on a Mac without optimisation
    }
}
