import XCTest
import simd
@testable import Lekora

/// Reading STL, OBJ and PLY, and what a model is in numbers (docs/file-viewer.md).
final class ModelReaderTests: XCTestCase {
    // MARK: A box, in every format

    private typealias Triangle = [SIMD3<Float>]
    private static let boxPoints = (0..<8).map { SIMD3<Float>($0 & 1 == 0 ? 0 : 10, $0 & 2 == 0 ? 0 : 20, $0 & 4 == 0 ? 0 : 30) }
    /// Counter-clockwise from outside.
    private static let boxSquares = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]]

    private func box(at offset: SIMD3<Float> = .zero, scale: Float = 1, inwards: Bool = false) -> [Triangle] {
        Self.boxSquares.flatMap { square -> [Triangle] in
            let p = square.map { Self.boxPoints[$0] * scale + offset }
            let two = [[p[0], p[1], p[2]], [p[0], p[2], p[3]]]
            return inwards ? two.map { $0.reversed() } : two
        }
    }

    private func bytes<T>(_ value: T) -> Data { withUnsafeBytes(of: value) { Data($0) } }

    private func binarySTL(_ triangles: [Triangle], header: String = "") -> Data {
        var data = Data(header.utf8.prefix(80))
        data.append(Data(count: 80 - data.count))
        data.append(bytes(UInt32(triangles.count).littleEndian))
        for triangle in triangles {
            data.append(Data(count: 12))
            for p in triangle { data.append(bytes(p.x)); data.append(bytes(p.y)); data.append(bytes(p.z)) }
            data.append(Data(count: 2))
        }
        return data
    }

    private func textSTL(_ triangles: [Triangle], name: String) -> String {
        "solid \(name)\n" + triangles.map { t in
            "facet normal 0 0 0\n outer loop\n" + t.map { "  vertex \($0.x) \($0.y) \($0.z)\n" }.joined() + " endloop\nendfacet\n"
        }.joined() + "endsolid \(name)\n"
    }

    private func read(_ data: Data, _ ext: String) throws -> Model3D { try ModelReader.read(data, ext: ext) }
    private func read(_ text: String, _ ext: String) throws -> Model3D { try read(Data(text.utf8), ext) }

    private func assertIsBox(_ model: Model3D, points: Int = 8, _ note: String = "", line: UInt = #line) {
        let facts = ModelFacts(model)
        XCTAssertEqual(facts.triangles, 12, note, line: line)
        XCTAssertEqual(facts.size, SIMD3(10, 20, 30), note, line: line)
        XCTAssertTrue(facts.closed, note, line: line)
        XCTAssertEqual(facts.volume ?? 0, 6000, accuracy: 0.001, note, line: line)
        XCTAssertEqual(model.parts.map(\.positions.count).reduce(0, +), points, note, line: line)
    }

    private func assertDamaged(_ data: Data, _ ext: String, _ note: String = "", line: UInt = #line) {
        XCTAssertThrowsError(try read(data, ext), note, line: line) {
            guard case .damaged? = $0 as? ModelReadError else { return XCTFail("\(note): \($0)", line: line) }
        }
    }

    // MARK: STL

    func testABinarySTL() throws {
        let model = try read(binarySTL(box()), "stl")
        assertIsBox(model)
        XCTAssertEqual(model.unit, .millimeters)
        XCTAssertEqual(model.up, .z)
        XCTAssertTrue(model.parts[0].normals.isEmpty, "the scene makes them")
        assertIsBox(try read(binarySTL(box(), header: "solid made by a program that says so"), "stl"), "starts like a text file")
        assertIsBox(try read(binarySTL(box()) + Data(count: 7), "stl"), "bytes after the end")
    }

    func testATextSTL() throws {
        let model = try read(textSTL(box(), name: "My Box"), "stl")
        assertIsBox(model)
        XCTAssertEqual(model.parts[0].name, "My Box")
        assertIsBox(try read(textSTL(box(), name: "").replacingOccurrences(of: "\n", with: "\r\n").uppercased(), "stl"))
        let two = try read(textSTL(box(), name: "Body") + textSTL(box(at: SIMD3(100, 0, 0)), name: "Cap"), "stl")
        XCTAssertEqual(two.parts.map(\.name), ["Body", "Cap"])
        XCTAssertEqual(ModelFacts(two).volume ?? 0, 12000, accuracy: 0.001)
    }

    func testATextSTLMustSayItIsWhole() throws {
        let text = textSTL(box(), name: "a")
        let facets = text.components(separatedBy: "facet normal")
        assertDamaged(Data(facets.prefix(6).joined(separator: "facet normal").utf8), "stl", "cut between two triangles")
        assertDamaged(Data(text.replacingOccurrences(of: "endsolid a\n", with: "").utf8), "stl")
        assertDamaged(Data((text + "solid b\n").utf8), "stl")
        let spaced = text.replacingOccurrences(of: "endfacet", with: "end facet").replacingOccurrences(of: "endloop", with: "end loop")
            .replacingOccurrences(of: "endsolid", with: "end solid")
        assertIsBox(try read(spaced, "stl"))
        let many = try read(String(repeating: textSTL([box()[0]], name: "x"), count: 700), "stl")
        XCTAssertEqual(many.parts.count, ModelReader.maxParts)
        XCTAssertEqual(ModelFacts(many).triangles, 700, "the last part has the rest")
    }

    func testABinarySTLWithoutItsCount() throws {
        for never in [UInt32(0), .max] {
            var data = binarySTL(box())
            data.replaceSubrange(80..<84, with: bytes(never))
            assertIsBox(try read(data, "stl"))
        }
        XCTAssertThrowsError(try read(binarySTL([]), "stl")) { XCTAssertEqual($0 as? ModelReadError, .empty) }
    }

    func testNumbersHoweverTheyAreWritten() throws {
        let text = "solid\nfacet normal 0 0 1\nouter loop\nvertex -1.5e+01 +.25 1E2\nvertex 3. 0.000012345 -0\nvertex 123456789012345678901234567890e-29 1e-60 0.1000000000000000000000001\nendloop\nendfacet\nendsolid"
        XCTAssertEqual(try read(text, "stl").parts[0].positions, [SIMD3(-15, 0.25, 100), SIMD3(3, 0.000012345, 0), SIMD3(1.2345679, 0, 0.1)])
    }

    // MARK: OBJ

    private func objPoints() -> String { Self.boxPoints.map { "v \($0.x) \($0.y) \($0.z)\n" }.joined() }

    func testAnOBJ() throws {
        let squares = Self.boxSquares.map { "f " + $0.map { "\($0 + 1)" }.joined(separator: " ") + "\n" }.joined()
        assertIsBox(try read("# a box\n" + objPoints() + squares, "obj"))
        let fromTheEnd = Self.boxSquares.map { "f " + $0.map { "\($0 - 8)" }.joined(separator: " ") + "\n" }.joined()
        assertIsBox(try read(objPoints() + fromTheEnd, "obj"), "counted from the latest")
        let first = Self.boxSquares.map { "f " + $0.map { "\($0 + 1)" }.joined(separator: " \\\n") + " # side\r\n" }.joined()
        assertIsBox(try read(first + objPoints(), "obj"), "points at the end, long lines continued")
    }

    func testAnOBJsPartsColorsAndDirections() throws {
        var text = objPoints().replacingOccurrences(of: "\n", with: " 1 0.5 0\n") + "vt 0 0\nvn 0 0 -2\nvn 0 0 2\nvn 0 1 0\no Box\n"
        for (k, square) in Self.boxSquares.enumerated() {
            text += "usemtl \(k % 2 == 0 ? "red" : "blue")\n"
            text += "f " + square.map { k < 2 ? "\($0 + 1)/1/\(k + 1)" : k < 4 ? "\($0 + 1)//3" : "\($0 + 1)/1/3" }.joined(separator: " ") + "\n"
        }
        let model = try read(text, "obj")
        XCTAssertEqual(model.parts.count, 2, "one per material, however often it changes")
        XCTAssertEqual(model.parts[0].name, "Box")
        for part in model.parts {
            XCTAssertEqual(part.normals.count, part.positions.count)
            XCTAssertEqual(part.colors.count, part.positions.count)
            XCTAssertTrue(part.normals.allSatisfy { abs(simd_length($0) - 1) < 1e-5 })
            XCTAssertEqual(part.colors[0].x, 1)
            XCTAssertEqual(part.colors[0].y, 0.5, accuracy: 0.003)
        }
        let facts = ModelFacts(model)
        XCTAssertTrue(facts.closed, "closed together, though neither part is by itself")
        XCTAssertEqual(facts.volume ?? 0, 6000, accuracy: 0.001)
        XCTAssertEqual(facts.parts, 2)
    }

    func testAnOBJsColorsAreOneKindInTheWholeFile() throws {
        func colors(_ all: [String]) throws -> [SIMD4<Float>] {
            let points = ["0 0 0", "1 0 0", "0 1 0"]
            return try read(zip(points, all).map { "v \($0) \($1)\n" }.joined() + "f 1 2 3\n", "obj").parts[0].colors
        }
        let dark = SIMD3<Float>(repeating: 1 / 255)
        XCTAssertEqual(try colors(["1 1 1", "255 0 0", "0 0 1"]), [SIMD4(dark, 1), SIMD4(1, 0, 0, 1), SIMD4(0, 0, 1 / 255, 1)])
        XCTAssertEqual(try colors(["1 1 1", "1 0 0", "0 0 0.2"]), [SIMD4(1, 1, 1, 1), SIMD4(1, 0, 0, 1), SIMD4(0, 0, 0.2, 1)])
        XCTAssertEqual(try colors(["1 0 0", "", "1 0 0"])[1], SIMD4(1, 1, 1, 1), "white where there's none")
    }

    func testManyComplicatedOutlinesDontTakeForever() throws {
        let count = 5000
        let star = (0..<count).map { k -> String in
            let angle = 2 * Double.pi * Double(k) / Double(count), far = k % 2 == 0 ? 9.99 : 10
            return "v \(cos(angle) * far) \(sin(angle) * far) 0\n"
        }.joined()
        let face = "f " + (1...count).map(String.init).joined(separator: " ") + "\n"
        let start = Date()
        let model = try read(star + (0..<20).map { "g part\($0)\n" + face }.joined(), "obj")
        XCTAssertLessThan(Date().timeIntervalSince(start), 10, "one limit for the whole file, not one per part")
        XCTAssertEqual(model.parts.count, 20)
        XCTAssertEqual(ModelFacts(model).triangles, 20 * (count - 2))
    }

    func testAnOutlineWithABay() throws {
        // A U, 3 × 3 with a 1 × 2 bay from the top: a fan from the first corner would fill the bay.
        let u: [SIMD2<Float>] = [SIMD2(0, 3), SIMD2(0, 0), SIMD2(3, 0), SIMD2(3, 3), SIMD2(2, 3), SIMD2(2, 1), SIMD2(1, 1), SIMD2(1, 3)]
        for turned in 0..<3 {
            for backwards in [false, true] {
                let points = u.map { p -> SIMD3<Float> in turned == 0 ? SIMD3(p.x, p.y, 7) : turned == 1 ? SIMD3(7, p.x, p.y) : SIMD3(p.y, 7, p.x) }
                let order = Array(1...8)
                let text = points.map { "v \($0.x) \($0.y) \($0.z)\n" }.joined()
                    + "f " + (backwards ? order.reversed() : order).map(String.init).joined(separator: " ")
                let part = try XCTUnwrap(try read(text, "obj").parts.first)
                XCTAssertEqual(part.indices.count, 18)
                var area: Float = 0
                for k in stride(from: 0, to: 18, by: 3) {
                    let a = part.positions[Int(part.indices[k])], b = part.positions[Int(part.indices[k + 1])], c = part.positions[Int(part.indices[k + 2])]
                    let normal = simd_cross(b - a, c - a)
                    XCTAssertEqual((normal.x + normal.y + normal.z) > 0, !backwards, "all face the same way")
                    area += simd_length(normal) / 2
                }
                XCTAssertEqual(area, 7, accuracy: 1e-5, "9 without the bay's 2")
            }
        }
    }

    // MARK: PLY

    private func ply(_ format: String, body: Data, extra: String = "") -> Data {
        Data("""
        ply
        format \(format) 1.0
        comment a box
        element vertex 8
        property float x
        property float y
        property double z
        property uchar red
        property uchar green
        property uchar blue
        element edge 1
        property list ushort short other
        element face 6
        property short flags
        property list uchar int vertex_indices
        end_header

        """.utf8) + body
    }

    func testAPLYInItsThreeKinds() throws {
        var text = "", little = Data(), big = Data()
        for p in Self.boxPoints {
            text += "\(p.x) \(p.y) \(p.z) 255 51 0\n"
            little += bytes(p.x) + bytes(p.y) + bytes(Double(p.z)) + Data([255, 51, 0])
            big += bytes(p.x.bitPattern.bigEndian) + bytes(p.y.bitPattern.bigEndian) + bytes(Double(p.z).bitPattern.bigEndian) + Data([255, 51, 0])
        }
        text += "2 -5 6\n"
        little += bytes(UInt16(2)) + bytes(Int16(-5)) + bytes(Int16(6))
        big += bytes(UInt16(2).bigEndian) + bytes(Int16(-5).bigEndian) + bytes(Int16(6).bigEndian)
        for square in Self.boxSquares {
            text += "-1 4 " + square.map(String.init).joined(separator: " ") + "\n"
            little += bytes(Int16(-1)) + Data([4])
            big += bytes(Int16(-1).bigEndian) + Data([4])
            for index in square { little += bytes(Int32(index)); big += bytes(Int32(index).bigEndian) }
        }
        for (format, body) in [("ascii", Data(text.utf8)), ("binary_little_endian", little), ("binary_big_endian", big)] {
            let model = try read(ply(format, body: body), "ply")
            assertIsBox(model, format)
            XCTAssertEqual(model.parts[0].colors.first, SIMD4(1, 0.2, 0, 1), format)
            assertDamaged(ply(format, body: body.dropLast(3)), "ply", format + " cut short")
        }
    }

    func testPLYFacesWithoutAnyArea() throws {
        func ply(_ faces: String, _ count: Int) -> Data {
            Data(("ply\nformat ascii 1.0\nelement vertex 3\nproperty float x\nproperty float y\nproperty float z\nelement face \(count)\n"
                + "property list uchar int vertex_indices\nend_header\n0 0 0\n1 0 0\n0 1 0\n" + faces).utf8)
        }
        XCTAssertEqual(ModelFacts(try read(ply("0\n1 2\n2 0 1\n3 0 1 2\n0\n", 5), "ply")).triangles, 1)
        XCTAssertThrowsError(try read(ply("0\n1 2\n2 0 1\n", 3), "ply")) { XCTAssertEqual($0 as? ModelReadError, .empty) }
        let none = String(repeating: "0\n", count: ModelReader.maxTriangles + 1)
        XCTAssertThrowsError(try read(ply(none, ModelReader.maxTriangles + 1), "ply")) { XCTAssertEqual($0 as? ModelReadError, .tooBig) }
    }

    // MARK: Which format

    func testTheBytesDecideWhenTheNameIsWrong() throws {
        let obj = objPoints() + Self.boxSquares.map { "f " + $0.map { "\($0 + 1)" }.joined(separator: " ") + "\n" }.joined()
        assertIsBox(try read(obj, "stl"))
        assertIsBox(try read(binarySTL(box()), "obj"))
        assertIsBox(try read(textSTL(box(), name: "a"), "ply"))
        assertIsBox(try read(binarySTL(box()), "bin"))
    }

    // MARK: Damaged files

    func testDamagedAndEmptyFiles() throws {
        assertDamaged(binarySTL(box()).dropLast(10), "stl", "cut short")
        assertDamaged(Data(textSTL(box(), name: "a").utf8.prefix(400)), "stl", "cut short")
        assertDamaged(Data("hello, this is not a model".utf8), "stl")
        assertDamaged(Data("hello, this is not a model".utf8), "obj")
        assertDamaged(Data("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 9\n".utf8), "obj", "a point that isn't there")
        assertDamaged(Data("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 -7\n".utf8), "obj")
        assertDamaged(Data("ply\nformat ascii 1.0\nelement vertex 999999999999\nproperty float x\nproperty float y\nproperty float z\nend_header\n1 2 3\n".utf8), "ply", "a count that can't be true")
        assertDamaged(Data("ply\nformat ascii 1.0\nelement vertex 99999999999999999999999999\n".utf8), "ply")
        for nothing in ["", "solid a\nendsolid a\n"] {
            XCTAssertThrowsError(try read(nothing, "stl")) { XCTAssertEqual($0 as? ModelReadError, .empty) }
        }
        XCTAssertThrowsError(try read("v 0 0 0\nv 1 0 0\n", "obj")) { XCTAssertEqual($0 as? ModelReadError, .empty) }
        XCTAssertThrowsError(try ModelReader.read(URL(fileURLWithPath: "/nowhere.stl"), name: "nowhere.stl")) { XCTAssertTrue($0 is ModelReadError) }
    }

    func testCornersThatAreNowhereAreLeftOut() throws {
        let bad: [Triangle] = [[SIMD3(.nan, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)], [SIMD3(0, 0, 0), SIMD3(.infinity, 0, 0), SIMD3(0, 1, 0)],
                               [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, -3e38, 0)]]
        assertIsBox(try read(binarySTL(bad + box()), "stl"))
        assertIsBox(try read(textSTL(box() + bad, name: "a"), "stl"))
        XCTAssertThrowsError(try read(binarySTL(bad), "stl")) { XCTAssertEqual($0 as? ModelReadError, .empty) }
    }

    func testMoreThanAPhoneCanDraw() {
        let count = ModelReader.maxTriangles + 1
        var data = Data(count: 84 + 50 * count)
        data.replaceSubrange(80..<84, with: bytes(UInt32(count)))
        XCTAssertThrowsError(try read(data, "stl")) { XCTAssertEqual($0 as? ModelReadError, .tooBig) }
    }

    /// Whatever the bytes, it ends in a model or a reason, not in a crash.
    func testFilesWithRandomDamage() {
        var random = Seeded(state: 7)
        let obj = objPoints() + "vn 0 0 1\n" + Self.boxSquares.map { "f " + $0.map { "\($0 + 1)//1" }.joined(separator: " ") + "\n" }.joined()
        let text = Self.boxPoints.map { "\($0.x) \($0.y) \($0.z) 1 2 3\n" }.joined() + "1 0\n" + Self.boxSquares.map { "0 4 " + $0.map(String.init).joined(separator: " ") + "\n" }.joined()
        let good: [(Data, String)] = [(binarySTL(box()), "stl"), (Data(textSTL(box(), name: "a").utf8), "stl"), (Data(obj.utf8), "obj"),
                                      (ply("ascii", body: Data(text.utf8)), "ply"), (ply("binary_little_endian", body: Data(count: 400)), "ply")]
        for (data, ext) in good {
            for _ in 0..<300 {
                var broken = data
                for _ in 0..<Int.random(in: 1...6, using: &random) {
                    broken[Int.random(in: 0..<broken.count, using: &random)] = UInt8.random(in: 0...255, using: &random)
                }
                if Bool.random(using: &random) { broken = broken.prefix(Int.random(in: 1...broken.count, using: &random)) }
                do { _ = ModelFacts(try read(broken, ext)) } catch { XCTAssertTrue(error is ModelReadError) }
            }
            let noise = Data((0..<2000).map { _ in UInt8.random(in: 0...255, using: &random) })
            XCTAssertThrowsError(try read(noise, ext))
        }
    }

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state ^ (state >> 29)
        }
    }

    // MARK: Facts

    private func facts(_ triangles: [Triangle]) throws -> ModelFacts { ModelFacts(try read(binarySTL(triangles), "stl")) }

    func testAHoleIsNoticed() throws {
        let open = try facts(Array(box().dropLast()))
        XCTAssertFalse(open.closed)
        XCTAssertNil(open.volume)
        XCTAssertEqual(open.size, SIMD3(10, 20, 30))
        XCTAssertFalse(try facts(Array(box().dropLast()) + [Array(box().last!.reversed())]).closed, "one triangle faces the wrong way")
        XCTAssertFalse(try facts(box() + [[SIMD3(0, 0, 0), SIMD3(10, 20, 0), SIMD3(10, 20, 30)]]).closed, "a wall inside")
        XCTAssertFalse(try facts([box()[0], box()[0].reversed()]).closed, "both sides of nothing")
    }

    func testSeveralShells() throws {
        XCTAssertEqual(try facts(box() + box(at: SIMD3(50, 0, 0))).volume ?? 0, 12000, accuracy: 0.01)
        XCTAssertEqual(try facts(box() + box(at: SIMD3(10, 20, 0))).volume ?? 0, 12000, accuracy: 0.01, "touching along an edge")
        XCTAssertEqual(try facts(box() + box(at: SIMD3(2, 4, 6), scale: 0.5, inwards: true)).volume ?? 0, 5250, accuracy: 0.01, "hollow")
        let wrongWay = try facts(box(inwards: true))
        XCTAssertTrue(wrongWay.closed)
        XCTAssertEqual(wrongWay.volume ?? 0, 6000, accuracy: 0.001)
        XCTAssertEqual(try facts(box(at: SIMD3(5000, 5000, 5000))).volume ?? 0, 6000, accuracy: 0.01, "far from zero")
    }

    func testSmallDifferencesAreNoGaps() throws {
        var random = Seeded(state: 3)
        let shaky = box().map { $0.map { $0 + SIMD3<Float>.random(in: -0.00005...0.00005, using: &random) } }
        let facts = try facts(shaky)
        XCTAssertTrue(facts.closed)
        XCTAssertEqual(facts.volume ?? 0, 6000, accuracy: 0.1)
        let apart = box().map { $0.map { $0 + SIMD3<Float>.random(in: -0.05...0.05, using: &random) } }
        XCTAssertFalse(try self.facts(apart).closed)
        let row = (0..<2000).map { k -> Triangle in [SIMD3(Float(k) * 500, 0, 0), SIMD3(Float(k) * 500, 1, 0), SIMD3(Float(k) * 500, 0, 1)] }
        XCTAssertFalse(try self.facts(row).closed, "single triangles, each smaller than a 100,000th of the whole")
        let line: Triangle = [SIMD3(0, 0, 0), SIMD3(10, 0, 0), SIMD3(5, 0, 0)]
        XCTAssertTrue(try self.facts(box() + [line]).closed, "a triangle without area, on its own")
        XCTAssertTrue(try self.facts(box() + [[line[0], line[0], line[1]]]).closed, "a triangle that is only a line")
    }
}

/// STEP and IGES, through the bundled OpenCascade reader in its web view (docs/file-viewer.md). The inputs are tiny
/// ones written here: a flat plate.
@MainActor
final class CADReaderTests: XCTestCase {
    private func base64<T>(_ values: [T]) -> String { values.withUnsafeBytes { Data($0) }.base64EncodedString() }

    func testWhatTheWebViewHandsBackBecomesAModel() throws {
        var mesh = CADReader.Packed(positions: base64([0, 0, 0, 10, 0, 0, 10, 20, 0, 0, 20, 0] as [Float]),
                                    indices: base64([0, 1, 2, 0, 2, 3] as [UInt32]))
        mesh.name = "plate"
        mesh.color = [0.2, 0.4, 0.6]
        let model = try CADReader.model([mesh])
        XCTAssertEqual(model.unit, .millimeters)
        XCTAssertEqual(model.parts.first?.name, "plate")
        XCTAssertEqual(model.parts.first?.color, SIMD4<Float>(0.2, 0.4, 0.6, 1))
        XCTAssertEqual(ModelFacts(model).size, SIMD3(10, 20, 0))
        // A face with a colour of its own colours its corners, and no others.
        mesh.faces = [[1, 1, 1, 0, 0], [5, 9, 0, 1, 0]]  // the second is past the end: left out
        let colors = try XCTUnwrap(CADReader.model([mesh]).parts.first?.colors)
        XCTAssertEqual(colors.map(\.x), [1, 0.2, 1, 1])
        // Triangles that point outside the corners are no model.
        mesh.indices = base64([0, 1, 9] as [UInt32])
        XCTAssertThrowsError(try CADReader.model([mesh]))
        XCTAssertThrowsError(try CADReader.model([])) { XCTAssertEqual($0 as? ModelReadError, .empty) }
    }

    /// A STEP file with one rectangle in it, `wide` by `high` in the file's own unit.
    private func step(wide: Double, high: Double, inches: Bool = false) -> Data {
        let unit = inches
            ? "#8=(CONVERSION_BASED_UNIT('INCH',#81)LENGTH_UNIT()NAMED_UNIT(#82));\n"
                + "#81=LENGTH_MEASURE_WITH_UNIT(LENGTH_MEASURE(25.4),#83);\n"
                + "#82=DIMENSIONAL_EXPONENTS(1.,0.,0.,0.,0.,0.,0.);\n"
                + "#83=(LENGTH_UNIT()NAMED_UNIT(*)SI_UNIT(.MILLI.,.METRE.));"
            : "#8=(LENGTH_UNIT()NAMED_UNIT(*)SI_UNIT(.MILLI.,.METRE.));"
        let corners = [(0.0, 0.0), (wide, 0.0), (wide, high), (0.0, high)]
        var edges = ""
        for (i, from) in corners.enumerated() {
            let to = corners[(i + 1) % 4]
            let (dx, dy) = (to.0 - from.0, to.1 - from.1)
            let length = (dx * dx + dy * dy).squareRoot()
            edges += """
            #\(20 + i)=CARTESIAN_POINT('',(\(from.0),\(from.1),0.));
            #\(30 + i)=VERTEX_POINT('',#\(20 + i));
            #\(40 + i)=DIRECTION('',(\(dx / length),\(dy / length),0.));
            #\(50 + i)=VECTOR('',#\(40 + i),1.);
            #\(60 + i)=LINE('',#\(20 + i),#\(50 + i));
            #\(70 + i)=EDGE_CURVE('',#\(30 + i),#\(30 + (i + 1) % 4),#\(60 + i),.T.);
            #\(90 + i)=ORIENTED_EDGE('',*,*,#\(70 + i),.T.);

            """
        }
        return Data("""
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION((''),'2;1');
        FILE_NAME('plate.step','2026-01-01T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('AUTOMOTIVE_DESIGN { 1 0 10303 214 1 1 1 1 }'));
        ENDSEC;
        DATA;
        #1=APPLICATION_CONTEXT('automotive design');
        #2=PRODUCT_CONTEXT('',#1,'mechanical');
        #3=PRODUCT('plate','plate','',(#2));
        #4=PRODUCT_DEFINITION_FORMATION('','',#3);
        #5=PRODUCT_DEFINITION_CONTEXT('part definition',#1,'design');
        #6=PRODUCT_DEFINITION('design','',#4,#5);
        #7=PRODUCT_DEFINITION_SHAPE('','',#6);
        \(unit)
        #9=(NAMED_UNIT(*)PLANE_ANGLE_UNIT()SI_UNIT($,.RADIAN.));
        #10=(NAMED_UNIT(*)SI_UNIT($,.STERADIAN.)SOLID_ANGLE_UNIT());
        #11=UNCERTAINTY_MEASURE_WITH_UNIT(LENGTH_MEASURE(1.E-05),#8,'distance_accuracy_value','');
        #12=(GEOMETRIC_REPRESENTATION_CONTEXT(3)GLOBAL_UNCERTAINTY_ASSIGNED_CONTEXT((#11))GLOBAL_UNIT_ASSIGNED_CONTEXT((#8,#9,#10))REPRESENTATION_CONTEXT('',''));
        #13=CARTESIAN_POINT('',(0.,0.,0.));
        #14=DIRECTION('',(0.,0.,1.));
        #15=DIRECTION('',(1.,0.,0.));
        #16=AXIS2_PLACEMENT_3D('',#13,#14,#15);
        #17=PLANE('',#16);
        \(edges)#100=EDGE_LOOP('',(#90,#91,#92,#93));
        #101=FACE_OUTER_BOUND('',#100,.T.);
        #102=ADVANCED_FACE('',(#101),#17,.T.);
        #103=OPEN_SHELL('',(#102));
        #104=SHELL_BASED_SURFACE_MODEL('',(#103));
        #105=MANIFOLD_SURFACE_SHAPE_REPRESENTATION('',(#16,#104),#12);
        #106=SHAPE_DEFINITION_REPRESENTATION(#7,#105);
        #110=COLOUR_RGB('',0.2,0.4,0.6);
        #111=FILL_AREA_STYLE_COLOUR('',#110);
        #112=FILL_AREA_STYLE('',(#111));
        #113=SURFACE_STYLE_FILL_AREA(#112);
        #114=SURFACE_SIDE_STYLE('',(#113));
        #115=SURFACE_STYLE_USAGE(.BOTH.,#114);
        #116=PRESENTATION_STYLE_ASSIGNMENT((#115));
        #117=STYLED_ITEM('color',(#116),#102);
        #118=MECHANICAL_DESIGN_GEOMETRIC_PRESENTATION_REPRESENTATION('',(#117),#12);
        ENDSEC;
        END-ISO-10303-21;

        """.utf8)
    }

    /// An IGES file with one flat surface, 10 by 20 mm. Its lines are 80 columns: the section's letter in the 73rd.
    private var iges: Data {
        func line(_ text: String, _ section: String, _ number: Int) -> String {
            let count = String(number)
            return text.padding(toLength: 72, withPad: " ", startingAt: 0) + section
                + String(repeating: " ", count: 7 - count.count) + count + "\n"
        }
        func fields(_ values: [String]) -> String {
            values.map { String(repeating: " ", count: 8 - $0.count) + $0 }.joined()
        }
        let global = ["1H,,1H;,5Hplate,9Hplate.igs,6HLekora,3H1.0,32,38,6,308,15,5Hplate,", "1.,2,2HMM,1,0.01,15H20260101.000000,1E-07,100.,1HA,1HA,11,0,",
                      "15H20260101.000000;"]
        // A B-spline surface (128) of degree one each way: its knots, weights and four corners.
        let numbers = ["128,1,1,1,1,0,0,1,0,0,", "0.,0.,1.,1.,0.,0.,1.,1.,1.,1.,1.,1.,",
                       "0.,0.,0.,10.,0.,0.,0.,20.,0.,10.,20.,0.,", "0.,1.,0.,1.;"]
        var file = line("A plate", "S", 1)
        for (i, text) in global.enumerated() { file += line(text, "G", i + 1) }
        file += line(fields(["128", "1", "0", "0", "0", "0", "0", "0", "00000000"]), "D", 1)
        file += line(fields(["128", "0", "0", "4", "0", "", "", "", "0"]), "D", 2)
        for (i, text) in numbers.enumerated() {
            file += line(text.padding(toLength: 64, withPad: " ", startingAt: 0) + "       1", "P", i + 1)
        }
        file += line("S      1G      3D      2P      4", "T", 1)
        return Data(file.utf8)
    }

    func testAStepFileOpensAtItsRealSizeWithItsColour() async throws {
        let model = try await CADReader.read(step(wide: 10, high: 20), ext: "step")
        let size = ModelFacts(model).size
        XCTAssertEqual(size.x, 10, accuracy: 0.01)
        XCTAssertEqual(size.y, 20, accuracy: 0.01)
        XCTAssertEqual(model.unit, .millimeters)
        let part = try XCTUnwrap(model.parts.first)
        let color = try XCTUnwrap(part.colors.first ?? part.color)
        XCTAssertEqual(color.x, 0.2, accuracy: 0.03)
        XCTAssertEqual(color.y, 0.4, accuracy: 0.03)
        XCTAssertEqual(color.z, 0.6, accuracy: 0.03)
    }

    func testAStepFileInInchesIsRead() async throws {
        let model = try await CADReader.read(step(wide: 1, high: 2, inches: true), ext: "stp")
        XCTAssertEqual(ModelFacts(model).size.x, 25.4, accuracy: 0.01)
        XCTAssertEqual(ModelFacts(model).size.y, 50.8, accuracy: 0.01)
    }

    func testAnIgesFileIsRead() async throws {
        let model = try await CADReader.read(iges, ext: "igs")
        XCTAssertEqual(ModelFacts(model).size.x, 10, accuracy: 0.01)
        XCTAssertEqual(ModelFacts(model).size.y, 20, accuracy: 0.01)
    }

    func testABrokenOrSlowFileEndsInASentence() async throws {
        do {
            _ = try await CADReader.read(Data("not a CAD file".utf8), ext: "step")
            XCTFail("nothing to read")
        } catch {
            XCTAssertEqual(error as? ModelReadError, CADReader.unreadable)
        }
        do {
            _ = try await CADReader.read(step(wide: 10, high: 20), ext: "step", timeLimit: .milliseconds(1))
            XCTFail("no time to read it")
        } catch {
            XCTAssertEqual(error as? ModelReadError, CADReader.tooSlow)
        }
        do {
            _ = try await CADReader.read(Data(), ext: "step")
            XCTFail("empty")
        } catch {
            XCTAssertEqual(error as? ModelReadError, .empty)
        }
    }
}
