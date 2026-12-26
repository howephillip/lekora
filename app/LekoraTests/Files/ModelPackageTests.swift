import Compression
import simd
import XCTest
@testable import Lekora

/// 3MF, glTF and the zip reader (docs/file-viewer.md): right sizes and colours, and nothing a broken file can break.
final class ModelPackageTests: XCTestCase {
    // MARK: 3MF

    func test3MFInInchesWithColoursAndPlaces() throws {
        let sides = { (triangle: Int) in triangle < 8 ? " pid=\"2\" p1=\"\(triangle / 2 % 2)\"" : "" }
        let model = try ModelReader3MF.read(zip([("3D/3dmodel.model", """
            <?xml version="1.0" encoding="UTF-8"?>
            <model unit="inch" xmlns="\(core)" xmlns:m="material"><!-- <vertices> not one --><resources>
            <basematerials id="1"><base name="Red" displaycolor="#FF0000"/><base name="Blue" displaycolor="#0000FFFF"/></basematerials>
            <m:colorgroup id="2"><m:color color="#00FF00FF"/><m:color color="#ffff00"/></m:colorgroup>
            <object id="3" name="Tall &amp; red" pid="1" pindex="0">\(box(1, 1, 2))</object>
            <object id="4" pid="1" pindex="1">\(box(1, 1, 1, sides))</object></resources>
            <build><item objectid="3"/><item objectid="4" transform="1 0 0 0 -1 0 0 0 1 2 1 0"/></build></model>
            """)], packed: true))
        XCTAssertEqual(model.unit, .millimeters)
        XCTAssertEqual(model.up, .z)
        XCTAssertEqual(model.parts.map(\.name), ["Tall & red", nil])
        XCTAssertEqual(triangles(model), 24)
        let (low, high) = bounds(model)
        XCTAssertEqual(simd_distance(low, .zero), 0, accuracy: 0.001)
        XCTAssertEqual(simd_distance(high, SIMD3(76.2, 25.4, 50.8)), 0, accuracy: 0.001)
        // The second box is mirrored: only with its triangles turned round does its volume add up.
        XCTAssertEqual(volume(model), 3 * 25.4 * 25.4 * 25.4, accuracy: 0.1)

        XCTAssertEqual(model.parts[0].color, SIMD4(1, 0, 0, 1))
        XCTAssertTrue(model.parts[0].colors.isEmpty)
        let colored = model.parts[1]
        XCTAssertEqual(colored.colors.count, colored.positions.count)
        XCTAssertEqual(Set(colored.colors), [SIMD4(0, 1, 0, 1), SIMD4(1, 1, 0, 1), SIMD4(0, 0, 1, 1)])
        for at in stride(from: 0, to: colored.indices.count, by: 3) {
            let corners = (0..<3).map { colored.colors[Int(colored.indices[at + $0])] }
            XCTAssertEqual(Set(corners).count, 1, "Each triangle has the one colour the file gave it")
        }
    }

    /// Bambu Studio and PrusaSlicer keep the shapes in files of their own; "other" marks areas that aren't part of the thing.
    func test3MFInSeveralFiles() throws {
        let files = [("_rels/.rels", "<Relationships><Relationship Target=\"/3D/main.model\" Type=\"http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel\"/></Relationships>"),
                     ("3D/main.model", """
                        <model unit="millimeter" xmlns="\(core)" xmlns:p="production"><resources><object id="8"><components>
                        <component p:path="/3D/Objects/object_1.model" objectid="1"/>
                        <component p:path="/3D/Objects/object_1.model" objectid="1" transform="2 0 0 0 2 0 0 0 2 20 0 0"/>
                        <component p:path="/3D/Objects/object_1.model" objectid="2" transform="1 0 0 0 1 0 0 0 1 500 0 0"/>
                        </components></object></resources><build><item objectid="8" transform="0 1 0 -1 0 0 0 0 1 100 100 10"/></build></model>
                        """),
                     ("3D/Objects/object_1.model", """
                        <model unit="centimeter" xmlns="\(core)"><resources><object id="1">\(box(0.5, 0.5, 0.5))</object>
                        <object id="2" type="other">\(box(1, 1, 1))</object></resources><build/></model>
                        """)]
        let model = try ModelReader3MF.read(zip(files, packed: true))
        XCTAssertEqual(model.parts.count, 2)
        let (low, high) = bounds(model)
        XCTAssertEqual(simd_distance(low, SIMD3(90, 100, 10)), 0, accuracy: 0.001)
        XCTAssertEqual(simd_distance(high, SIMD3(100, 130, 20)), 0, accuracy: 0.001)
        XCTAssertEqual(volume(model), 125 + 1000, accuracy: 0.01)
    }

    func test3MFWithPrefixesNothingOnThePlateAndUTF16() throws {
        let plain = "<model unit=\"centimeter\" xmlns=\"\(core)\"><resources><object id=\"7\">\(box(1, 2, 3))</object></resources><build/></model>"
        let prefixed = plain.replacingOccurrences(of: "xmlns=", with: "xmlns:c=").replacingOccurrences(of: "</", with: "</c:")
            .replacingOccurrences(of: "<([a-z])", with: "<c:$1", options: .regularExpression)
        let wide = Data([0xFF, 0xFE]) + ("<?xml version=\"1.0\" encoding=\"UTF-16\"?>" + plain).data(using: .utf16LittleEndian)!
        for text in [Data(plain.utf8), Data(prefixed.utf8), wide] {
            let model = try ModelReader3MF.read(zip([("3D/3dmodel.model", text)], packed: false))
            XCTAssertEqual(simd_distance(bounds(model).high, SIMD3(10, 20, 30)), 0, accuracy: 0.001)
            XCTAssertEqual(triangles(model), 12)
        }
    }

    func test3MFThatWouldNeverEnd() throws {
        func model(_ objects: String, item: Int) -> Data {
            zip([("3D/3dmodel.model", "<model xmlns=\"\(core)\"><resources>\(objects)</resources><build><item objectid=\"\(item)\"/></build></model>")], packed: true)
        }
        // Two objects inside each other: what else is there is shown.
        let circle = """
            <object id="1"><components><component objectid="2"/></components></object>
            <object id="2"><components><component objectid="1"/><component objectid="3"/></components></object><object id="3">\(box(1, 1, 1))</object>
            """
        XCTAssertEqual(try ModelReader3MF.read(model(circle, item: 1)).parts.count, 1)
        // Ten of ten of ten…: a small file for ten billion boxes, or ten billion times nothing.
        for leaf in [box(1, 1, 1), "<mesh><vertices/><triangles/></mesh>"] {
            let tower = "<object id=\"1\">\(leaf)</object>" + (2...11).map {
                "<object id=\"\($0)\"><components>" + String(repeating: "<component objectid=\"\($0 - 1)\"/>", count: 10) + "</components></object>"
            }.joined()
            XCTAssertThrowsError(try ModelReader3MF.read(model(tower, item: 11))) { XCTAssertEqual($0 as? ModelReadError, .tooBig) }
        }
        // Deep, on the small stack of a background thread.
        let deep = "<object id=\"1\">\(box(1, 1, 1))</object>" + (2...60).map { "<object id=\"\($0)\"><components><component objectid=\"\($0 - 1)\"/></components></object>" }.joined()
        let done = expectation(description: "read")
        DispatchQueue.global().async {
            XCTAssertEqual(try? ModelReader3MF.read(model(deep, item: 60)).parts.count, 1)
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
    }

    func test3MFWithBadNumbersOrWords() {
        let good = "<model xmlns=\"\(core)\"><resources><object id=\"1\">\(box(1, 1, 1))</object></resources><build><item objectid=\"1\"/></build></model>"
        let swaps = [("x=\"1\"", "x=\"nan\""), ("x=\"1\"", "x=\"1e300\""), ("x=\"1\"", "x=\"1,5\""), ("x=\"1\"", "x=\"\""), ("v1=\"4\"", "v1=\"8\""),
                     ("v1=\"4\"", "v1=\"-1\""), ("v1=\"4\"", "v1=\"99999999999999999999\""), ("item objectid=\"1\"", "item objectid=\"5\""),
                     ("item objectid=\"1\"", "item objectid=\"1\" transform=\"1 0 0\""), ("</vertices>", ""), ("<model", "<!DOCTYPE a [<!ENTITY b \"c\">]><model")]
        for (from, to) in swaps {
            let text = good.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(text, good)
            XCTAssertThrowsError(try ModelReader3MF.read(zip([("3D/3dmodel.model", text)], packed: false)), to) { assertDamaged($0, to) }
        }
        let empty = "<model xmlns=\"\(core)\"><resources/><build/></model>"
        XCTAssertThrowsError(try ModelReader3MF.read(zip([("3D/3dmodel.model", empty)], packed: false))) { XCTAssertEqual($0 as? ModelReadError, .empty) }
    }

    /// A small zip can hold hundreds of megabytes of tags with nothing in them.
    func test3MFFullOfNothing() {
        for (nothing, count) in [("<vertices></vertices>", 600_000), ("<object id=\"1\"/>", 1_100_000), ("<!---->", 1_100_000),
                                 ("<a " + (0..<500).map { "a\($0)=\"\"" }.joined(separator: " ") + "/>", 9_000)] {
            let text = "<model xmlns=\"\(core)\"><resources>" + String(repeating: nothing, count: count) + "</resources></model>"
            let data = zip([("3D/3dmodel.model", text)], packed: true)
            let start = Date()
            XCTAssertThrowsError(try ModelReader3MF.read(data), nothing) { XCTAssertEqual($0 as? ModelReadError, .tooBig) }
            XCTAssertLessThan(-start.timeIntervalSinceNow, 5, nothing)
        }
        let crowded = "<model xmlns=\"\(core)\"><resources " + (0...1_000).map { "a\($0)=\"\"" }.joined(separator: " ") + "/></model>"
        XCTAssertThrowsError(try ModelReader3MF.read(zip([("3D/3dmodel.model", crowded)], packed: true))) { assertDamaged($0, "attributes") }
    }

    /// Slicers save where a setting changes or a support may not stand as shapes; they aren't part of the thing.
    func test3MFWithoutTheSlicersMarks() throws {
        // PrusaSlicer: one mesh of a small box and a large one. The first triangle has no area, and counts all the same.
        let small = box(1, 1, 1), large = box(5, 5, 5)
        func inside(_ mesh: String, _ list: String) -> String {
            String(mesh.components(separatedBy: "<\(list)>")[1].components(separatedBy: "</\(list)>")[0])
        }
        var second = inside(large, "triangles")
        for number in (0..<8).reversed() { second = second.replacingOccurrences(of: "=\"\(number)\"", with: "=\"\(number + 8)\"") }
        let both = "<mesh><vertices>\(inside(small, "vertices"))\(inside(large, "vertices"))</vertices><triangles><triangle v1=\"0\" v2=\"0\" v3=\"1\"/>"
            + inside(small, "triangles") + second + "</triangles></mesh>"
        let model = "<model xmlns=\"\(core)\"><resources><object id=\"1\">\(both)</object></resources><build><item objectid=\"1\"/></build></model>"
        func prusa(_ first: String, _ last: String) -> Data {
            zip([("3D/3dmodel.model", model), ("Metadata/Slic3r_PE_model.config", """
                <config><object id="1"><metadata type="object" key="name" value="box"/>
                <volume firstid="0" lastid="12">\(first)</volume><volume firstid="13" lastid="24">\(last)</volume></object></config>
                """)], packed: true)
        }
        let part = "<metadata type=\"volume\" key=\"volume_type\" value=\"ModelPart\"/>"
        for mark in ["key=\"volume_type\" value=\"ParameterModifier\"", "key=\"volume_type\" value=\"SupportBlocker\"", "key=\"modifier\" value=\"1\""] {
            let model = try ModelReader3MF.read(prusa(part, "<metadata type=\"volume\" \(mark)/>"))
            XCTAssertEqual(triangles(model), 12, mark)
            XCTAssertEqual(bounds(model).high, SIMD3(1, 1, 1), mark)
            XCTAssertEqual(volume(model), 1, accuracy: 0.001, mark)
        }
        XCTAssertEqual(triangles(try ModelReader3MF.read(prusa(part, part))), 24)
        XCTAssertEqual(triangles(try ModelReader3MF.read(prusa("", ""))), 24)
        let onlyMark = "<metadata key=\"volume_type\" value=\"SupportEnforcer\"/>"
        XCTAssertEqual(triangles(try ModelReader3MF.read(prusa(onlyMark, onlyMark))), 24, "Never a blank screen")

        // Bambu Studio and OrcaSlicer: each a piece of its own.
        for (kind, count) in [("normal_part", 24), ("modifier_part", 12), ("negative_part", 12), ("support_blocker", 12), ("support_enforcer", 12)] {
            let model = try ModelReader3MF.read(zip([("3D/3dmodel.model", """
                <model xmlns="\(core)"><resources><object id="1">\(small)</object><object id="2">\(large)</object>
                <object id="3"><components><component objectid="1"/><component objectid="2"/></components></object></resources>
                <build><item objectid="3"/></build></model>
                """), ("Metadata/model_settings.config", """
                <config><object id="3"><metadata key="name" value="Box"/><part id="1" subtype="normal_part"/><part id="2" subtype="\(kind)"/></object>
                <object id="4"><part id="1" subtype="modifier_part"/></object></config>
                """)], packed: true))
            XCTAssertEqual(triangles(model), count, kind)
        }
    }

    // MARK: Zip

    func testZipBombStopsEarly() throws {
        let bomb = zip([("a", Data(count: 30_000_000)), ("b", Data(count: 30_000_000))], packed: true)
        XCTAssertLessThan(bomb.count, 200_000)
        var one = try ZipReader(bomb, mostUnpacked: 20_000_000)
        XCTAssertThrowsError(try one.file("a")) { XCTAssertEqual($0 as? ModelReadError, .tooBig) }
        // Each fits, both don't.
        var both = try ZipReader(bomb, mostUnpacked: 50_000_000)
        XCTAssertEqual(try both.file("a")?.count, 30_000_000)
        XCTAssertThrowsError(try both.file("b")) { XCTAssertEqual($0 as? ModelReadError, .tooBig) }
        XCTAssertNil(try both.file("c"))
    }

    // MARK: glTF

    func testGLBWithPlacesAndColours() throws {
        var file = Binary()
        let points = file.list(floats: square.flatMap { [$0.x, $0.y, $0.z, 0, 0, 1] }, width: 3, stride: 24)
        let normals = file.list(sameAs: points, offset: 12)
        let colors = file.list(bytes: [255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 55, 55, 55, 0], type: "VEC4", count: 4)
        let corners = file.list(bytes: [0, 1, 2, 0, 2, 3], type: "SCALAR", count: 6)
        file.json["meshes"] = [["name": "Tile", "primitives": [["attributes": ["POSITION": points, "NORMAL": normals, "COLOR_0": colors], "indices": corners]]]]
        file.json["nodes"] = [["children": [1], "translation": [0, 5, 0]], ["mesh": 0, "scale": [-2, 1, 1]]]
        file.json["scenes"] = [["nodes": [0]]]
        let model = try ModelReaderGLTF.read(file.glb)
        XCTAssertEqual(model.unit, .meters)
        XCTAssertEqual(model.up, .y)
        let part = try XCTUnwrap(model.parts.first)
        XCTAssertEqual(part.name, "Tile")
        XCTAssertEqual(bounds(model).low, SIMD3(-2, 5, 0))
        XCTAssertEqual(bounds(model).high, SIMD3(0, 6, 0))
        XCTAssertEqual(part.normals, Array(repeating: SIMD3(0, 0, 1), count: 4))
        // Mirrored, and still seen from the side the normals point to.
        let a = part.positions[Int(part.indices[0])], b = part.positions[Int(part.indices[1])], c = part.positions[Int(part.indices[2])]
        XCTAssertGreaterThan(simd_cross(b - a, c - a).z, 0)
        XCTAssertEqual(part.colors[0], SIMD4(1, 0, 0, 1))
        // Linear in the file, as on screen here; and solid, because the material doesn't say it's see-through.
        XCTAssertEqual(part.colors[3].x, 0.5019, accuracy: 0.002)
        XCTAssertEqual(part.colors[3].w, 1)
    }

    func testGLTFWithAPictureStripsFansAndNumbersInside() throws {
        var file = Binary()
        let strip = file.list(floats: [0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 1, 0], width: 3)
        let fan = file.list(floats: square.flatMap { [$0.x, $0.y, $0.z + 1] }, width: 3)
        let uvs = file.list(floats: [0, 1, 1, 1, 0, 0, 1, 0], width: 2)
        let picture = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        file.json["images"] = [["uri": "data:image/png;base64," + picture.base64EncodedString()], ["uri": "https://example.com/a.png"]]
        file.json["textures"] = [["source": 0], ["source": 1]]
        file.json["materials"] = [
            ["pbrMetallicRoughness": ["baseColorTexture": ["index": 0, "extensions": ["KHR_texture_transform": ["offset": [0.5, 0], "scale": [0.5, 1]]]]]],
            ["pbrMetallicRoughness": ["baseColorTexture": ["index": 1], "baseColorFactor": [0.2140411, 0, 1, 0.5]]],
        ]
        file.json["meshes"] = [["primitives": [["attributes": ["POSITION": strip, "TEXCOORD_0": uvs], "mode": 5, "material": 0],
                                               ["attributes": ["POSITION": fan, "TEXCOORD_0": uvs], "mode": 6, "material": 1],
                                               ["attributes": ["POSITION": fan], "mode": 1]]]]
        file.json["nodes"] = [["mesh": 0]]
        for data in [file.glb, file.gltf(uri: nil)] {
            let model = try ModelReaderGLTF.read(data)
            XCTAssertEqual(model.parts.count, 2, "Lines aren't a shape")
            XCTAssertEqual(triangles(model), 4)
            for part in model.parts {
                for at in stride(from: 0, to: part.indices.count, by: 3) {
                    let a = part.positions[Int(part.indices[at])], b = part.positions[Int(part.indices[at + 1])], c = part.positions[Int(part.indices[at + 2])]
                    XCTAssertGreaterThan(simd_cross(b - a, c - a).z, 0)
                }
            }
            XCTAssertEqual(model.parts[0].texture, picture)
            XCTAssertEqual(model.parts[0].uvs.count, 4)
            XCTAssertEqual(model.parts[0].uvs[1], SIMD2(1, 1))
            XCTAssertNil(model.parts[1].texture, "Nothing is fetched from the internet")
            let color = try XCTUnwrap(model.parts[1].color)
            XCTAssertEqual(simd_distance(color, SIMD4(0.5, 0, 1, 1)), 0, accuracy: 0.002)
        }
    }

    func testGLTFThatCanNotBeShown() {
        var file = Binary()
        let points = file.list(floats: square.flatMap { [$0.x, $0.y, $0.z] }, width: 3)
        file.json["meshes"] = [["primitives": [["attributes": ["POSITION": points], "mode": 5]]]]
        file.json["nodes"] = [["mesh": 0]]
        XCTAssertNoThrow(try ModelReaderGLTF.read(file.glb))

        XCTAssertThrowsError(try ModelReaderGLTF.read(file.gltf(uri: "box.bin"))) {
            XCTAssertTrue($0.localizedDescription.hasPrefix("This model keeps its shape in another file that didn't come with it."))
        }
        var squeezed = file
        squeezed.json["extensionsRequired"] = ["KHR_draco_mesh_compression"]
        XCTAssertThrowsError(try ModelReaderGLTF.read(squeezed.glb)) { XCTAssertTrue($0.localizedDescription.contains("squeezed")) }

        // A list longer than its bytes, one that starts outside, one that counts to the moon.
        for (key, value) in [("count", 5), ("byteOffset", 1_000), ("count", 1_000_000_000_000), ("bufferView", 9), ("componentType", 1)] {
            var broken = file
            broken.lists[points][key] = value
            XCTAssertThrowsError(try ModelReaderGLTF.read(broken.glb), key) { XCTAssertNotNil($0 as? ModelReadError) }
        }
        // A node inside itself.
        var circle = file
        circle.json["nodes"] = [["mesh": 0, "children": [0, 1]], ["children": [0]]]
        circle.json["scenes"] = [["nodes": [0]]]
        XCTAssertEqual(try ModelReaderGLTF.read(circle.glb).parts.count, 1)
        // One mesh stood there a million times over.
        var crowd = file
        crowd.json["nodes"] = Array(repeating: ["mesh": 0], count: 100_001)
        XCTAssertThrowsError(try ModelReaderGLTF.read(crowd.glb)) { XCTAssertEqual($0 as? ModelReadError, .tooBig) }
    }

    /// Many pieces can share one list of points: each takes its own few, and all of it is counted before any is built.
    func testGLTFPiecesThatShareTheirPoints() throws {
        var file = Binary()
        let points = file.list(floats: (0..<300).flatMap { [Float($0), Float($0 % 2), 0] }, width: 3)
        let corners = file.list(bytes: [200, 201, 202, 201, 203, 202], type: "SCALAR", count: 6)
        file.json["meshes"] = [["primitives": Array(repeating: ["attributes": ["POSITION": points], "indices": corners], count: 50)]]
        file.json["nodes"] = [["mesh": 0]]
        let model = try ModelReaderGLTF.read(file.glb)
        XCTAssertEqual(model.parts.count, 50)
        XCTAssertTrue(model.parts.allSatisfy { $0.positions.map(\.x) == [200, 201, 202, 203] && $0.indices == [0, 1, 2, 1, 3, 2] })

        // Twelve million points written in a few bytes ("sparse"), a dozen times.
        var tiny = Binary()
        let few = tiny.list(floats: [1, 2, 3], width: 3), one = tiny.list(bytes: [0], type: "SCALAR", count: 1)
        tiny.lists.append(["componentType": 5126, "type": "VEC3", "count": 12_000_000,
                           "sparse": ["count": 1, "indices": ["bufferView": one, "componentType": 5121], "values": ["bufferView": few]]])
        tiny.json["meshes"] = [["primitives": Array(repeating: ["attributes": ["POSITION": 2]], count: 12)]]
        tiny.json["nodes"] = [["mesh": 0]]
        let start = Date()
        XCTAssertThrowsError(try ModelReaderGLTF.read(tiny.glb)) { XCTAssertEqual($0 as? ModelReadError, .tooBig) }
        XCTAssertLessThan(-start.timeIntervalSinceNow, 0.5, "Refused before anything is built")
    }

    func testGLTFAsProgramsReallyWriteIt() throws {
        var file = Binary()
        let points = file.list(floats: square.flatMap { [$0.x, $0.y, $0.z] }, width: 3)
        file.json["meshes"] = [["primitives": [["attributes": ["POSITION": points], "mode": 5]]]]
        file.json["nodes"] = [["mesh": 0]]
        // The scene to show is empty, and another one has it all.
        var scenes = file
        scenes.json["scene"] = 0
        scenes.json["scenes"] = [["name": "Empty"], ["nodes": [0]]]
        XCTAssertEqual(try ModelReaderGLTF.read(scenes.glb).parts.count, 1)
        // Zeros behind the JSON instead of spaces.
        for name in ["a", "ab", "abc", "abcd"] {
            var padded = file
            padded.json["extras"] = name
            XCTAssertEqual(try ModelReaderGLTF.read(padded.glb(filler: 0)).parts.count, 1)
        }
        // trimesh writes its numbers as they were: what they measure isn't known, and z is up.
        var trimesh = file
        trimesh.json["asset"] = ["version": "2.0", "generator": "https://github.com/mikedh/trimesh"]
        let model = try ModelReaderGLTF.read(trimesh.glb)
        XCTAssertEqual(model.unit, .unknown)
        XCTAssertEqual(model.up, .z)
        XCTAssertEqual(try ModelReaderGLTF.read(file.glb).unit, .meters)
    }

    // MARK: Broken files

    /// Cut off anywhere, or with any bytes changed: a model or a ModelReadError, never a crash.
    func testBrokenFilesNeverCrash() throws {
        var file = Binary()
        let points = file.list(floats: square.flatMap { [$0.x, $0.y, $0.z] }, width: 3)
        let corners = file.list(bytes: [0, 1, 2, 0, 2, 3], type: "SCALAR", count: 6)
        file.json["meshes"] = [["primitives": [["attributes": ["POSITION": points], "indices": corners]]]]
        file.json["nodes"] = [["mesh": 0]]
        let model = "<model xmlns=\"\(core)\"><resources><object id=\"1\">\(box(1, 1, 1))</object></resources><build><item objectid=\"1\"/></build></model>"
        let files = [(zip([("3D/3dmodel.model", model)], packed: true), ModelReader3MF.read), (zip([("3D/3dmodel.model", model)], packed: false), ModelReader3MF.read),
                     (file.glb, ModelReaderGLTF.read), (file.gltf(uri: nil), ModelReaderGLTF.read)]
        var random = Repeatable()
        func attempt(_ data: Data, _ read: (Data) throws -> Model3D) {
            do {
                let model = try read(data)
                for part in model.parts { XCTAssertTrue(part.indices.allSatisfy { Int($0) < part.positions.count }) }
            } catch { XCTAssertNotNil(error as? ModelReadError, "\(error)") }
        }
        for (data, read) in files {
            for _ in 0..<150 {
                attempt(data.prefix(Int.random(in: 0..<data.count, using: &random)), read)
                var changed = data
                for _ in 0..<Int.random(in: 1...6, using: &random) {
                    changed[Int.random(in: 0..<changed.count, using: &random)] = [0, 0x30, 0x39, 0x7F, 0xFF].randomElement(using: &random)!
                }
                attempt(changed, read)
                attempt(Data((0..<200).map { _ in UInt8.random(in: 0...255, using: &random) }), read)
            }
        }
    }

    // MARK: Helpers

    private let core = "http://schemas.microsoft.com/3dmanufacturing/core/2015/02"
    private let square: [SIMD3<Float>] = [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0)]

    private func triangles(_ model: Model3D) -> Int { model.parts.reduce(0) { $0 + $1.indices.count / 3 } }

    private func bounds(_ model: Model3D) -> (low: SIMD3<Float>, high: SIMD3<Float>) {
        let points = model.parts.flatMap(\.positions)
        return (points.reduce(SIMD3(repeating: .infinity), simd_min), points.reduce(SIMD3(repeating: -.infinity), simd_max))
    }

    private func volume(_ model: Model3D) -> Double {
        model.parts.reduce(0) { sum, part in
            sum + stride(from: 0, to: part.indices.count, by: 3).reduce(0) { sum, at in
                let a = part.positions[Int(part.indices[at])], b = part.positions[Int(part.indices[at + 1])], c = part.positions[Int(part.indices[at + 2])]
                return sum + Double(simd_dot(a, simd_cross(b, c))) / 6
            }
        }
    }

    private func assertDamaged(_ error: Error, _ what: String) {
        guard case .damaged? = error as? ModelReadError else { return XCTFail("\(what): \(error)") }
    }

    private func box(_ w: Double, _ d: Double, _ h: Double, _ extra: (Int) -> String = { _ in "" }) -> String {
        let points = (0..<8).map { "<vertex x=\"\(plain(w, $0 & 1))\" y=\"\(plain(d, $0 >> 1 & 1))\" z=\"\(plain(h, $0 >> 2))\"/>" }
        let sides = [(0, 2, 3, 1), (4, 5, 7, 6), (0, 1, 5, 4), (1, 3, 7, 5), (3, 2, 6, 7), (2, 0, 4, 6)].flatMap { [($0.0, $0.1, $0.2), ($0.0, $0.2, $0.3)] }
        let triangles = sides.enumerated().map { "<triangle v1=\"\($1.0)\" v2=\"\($1.1)\" v3=\"\($1.2)\"\(extra($0))/>" }
        return "<mesh><vertices>\(points.joined())</vertices><triangles>\(triangles.joined())</triangles></mesh>"
    }

    private func plain(_ size: Double, _ on: Int) -> String {
        let value = size * Double(on)
        return value == value.rounded() ? "\(Int(value))" : "\(value)"
    }

    private func zip(_ files: [(String, String)], packed: Bool) -> Data { zip(files.map { ($0.0, Data($0.1.utf8)) }, packed: packed) }

    private func zip(_ files: [(String, Data)], packed: Bool) -> Data {
        var out = Data(), list = Data()
        for (name, content) in files {
            let start = out.count, name = Data(name.utf8)
            let body = packed ? deflated(content) : content
            let fields = number(0, 2) + number(packed ? 8 : 0, 2) + number(0, 8) + number(body.count, 4) + number(content.count, 4) + number(name.count, 2) + number(0, 2)
            out += number(0x0403_4b50, 4) + number(20, 2) + fields + name + body
            list += number(0x0201_4b50, 4) + number(20, 2) + number(20, 2) + fields + number(0, 10) + number(start, 4) + name
        }
        return out + list + number(0x0605_4b50, 4) + number(0, 4) + number(files.count, 2) + number(files.count, 2) + number(list.count, 4)
            + number(out.count, 4) + number(0, 2)
    }

    private func deflated(_ data: Data) -> Data {
        var out = Data(count: data.count + 1_000)
        let count = out.withUnsafeMutableBytes { to in
            data.withUnsafeBytes { from in
                compression_encode_buffer(to.bindMemory(to: UInt8.self).baseAddress!, to.count, from.bindMemory(to: UInt8.self).baseAddress!, from.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        return out.prefix(count)
    }
}

/// The same "random" files every time.
private struct Repeatable: RandomNumberGenerator {
    var state: UInt64 = 42
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ state >> 31
    }
}

private func number(_ value: Int, _ size: Int) -> Data {
    Data((0..<size).map { $0 < 8 ? UInt8(truncatingIfNeeded: value >> (8 * $0)) : 0 })
}

/// Puts a small glTF together.
private struct Binary {
    var json: [String: Any] = ["asset": ["version": "2.0"]]
    var lists: [[String: Any]] = []
    private var views: [[String: Any]] = []
    private var bytes = Data()

    mutating func list(floats: [Float], width: Int, stride: Int? = nil) -> Int {
        let view = view(floats.withUnsafeBytes { Data($0) }, stride: stride)
        lists.append(["bufferView": view, "componentType": 5126, "type": "VEC\(width)", "count": floats.count * 4 / (stride ?? 4 * width)])
        return lists.count - 1
    }

    mutating func list(sameAs other: Int, offset: Int) -> Int {
        lists.append(lists[other].merging(["byteOffset": offset]) { $1 })
        return lists.count - 1
    }

    mutating func list(bytes: [UInt8], type: String, count: Int) -> Int {
        let view = view(Data(bytes), stride: nil)
        lists.append(["bufferView": view, "componentType": 5121, "type": type, "count": count, "normalized": type != "SCALAR"])
        return lists.count - 1
    }

    private mutating func view(_ data: Data, stride: Int?) -> Int {
        while bytes.count % 4 != 0 { bytes.append(0) }
        var view: [String: Any] = ["buffer": 0, "byteOffset": bytes.count, "byteLength": data.count]
        view["byteStride"] = stride
        views.append(view)
        bytes += data
        return views.count - 1
    }

    private func text(_ buffer: [String: Any]) -> Data {
        var json = json
        json["accessors"] = lists
        json["bufferViews"] = views
        json["buffers"] = [buffer.merging(["byteLength": bytes.count]) { $1 }]
        return try! JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
    }

    /// nil: the numbers written into it.
    func gltf(uri: String?) -> Data { text(["uri": uri ?? "data:application/octet-stream;base64," + bytes.base64EncodedString()]) }

    var glb: Data { glb(filler: 0x20) }

    func glb(filler: UInt8) -> Data {
        var text = text([:]), bytes = bytes
        while text.count % 4 != 0 { text.append(filler) }
        while bytes.count % 4 != 0 { bytes.append(0) }
        return Data("glTF".utf8) + number(2, 4) + number(28 + text.count + bytes.count, 4) + number(text.count, 4) + number(0x4E4F_534A, 4) + text
            + number(bytes.count, 4) + number(0x004E_4942, 4) + bytes
    }
}
