import Accelerate
import Foundation
import simd

/// glTF 2.0 (JSON, with its numbers written inside it) and GLB (the same with the numbers behind it). Metres, y up;
/// except from trimesh, which many agents make models with: it writes whatever numbers it was given, mostly for printing.
enum ModelReaderGLTF {
    static func read(_ data: Data) throws -> Model3D {
        let file = try FileGLTF(data)
        let parts = try file.parts()
        return file.isFromTrimesh ? Model3D(parts: parts, unit: .unknown, up: .z) : Model3D(parts: parts, unit: .meters, up: .y)
    }
}

private final class FileGLTF {
    typealias Fields = [String: Any]

    static let squeezed = ModelReadError.damaged("This model is squeezed in a way Lekora can't open yet. Ask your agent for a GLB copy without compression.")
    static let elsewhere = ModelReadError.damaged("This model keeps its shape in another file that didn't come with it. Ask your agent for a GLB: that has everything in one file.")
    static let old = ModelReadError.damaged("This model was saved in an old form Lekora can't open. Ask your agent for a new GLB copy.")

    let isFromTrimesh: Bool

    private let json: Fields
    /// The numbers behind the JSON in a GLB.
    private let behind: Data?
    private let nodes, meshes, accessors, views, buffers, materials, textures, images: [Fields]

    private var loaded: [Int: Data] = [:]
    private var pictures: [Int: Data] = [:]
    private var pictured = 0
    /// Lists that were read before: many pieces of a model can share one.
    private var lists: [Int: List] = [:]
    private var listed = 0
    private var work = 0
    private var ready: [Int: [Model3D.Part]] = [:]
    private var sizes: [Int: (pieces: Int, triangles: Int)] = [:]
    /// Room for `MeshWork.renumbered`.
    private var places: [UInt32] = []
    private var missesFile = false

    private struct List {
        var values: [Float]
        var width: Int
        var count: Int { width == 0 ? 0 : values.count / width }

        /// Only these, in this order.
        func only(_ kept: [UInt32]) -> List {
            let size = 4 * width, count = kept.count
            let picked = [Float](unsafeUninitializedCapacity: count * width) { to, made in
                values.withUnsafeBytes { from in
                    kept.withUnsafeBufferPointer { kept in
                        guard let from = from.baseAddress, let kept = kept.baseAddress,
                              let to = UnsafeMutableRawPointer(to.baseAddress) else { return }
                        var at = 0
                        while at < count { memcpy(to + at * size, from + Int(kept[at]) * size, size); at += 1 }
                    }
                }
                made = count * width
            }
            return List(values: picked, width: width)
        }
    }

    init(_ data: Data) throws {
        var text = data
        var behind: Data?
        if data.starts(with: Array("glTF".utf8)) {
            (text, behind) = try Self.chunks(data)
        }
        // Some programs fill the JSON up with zeros where spaces belong.
        text = text[..<(text.lastIndex { $0 != 0 }.map { $0 + 1 } ?? text.startIndex)]
        guard let json = (try? JSONSerialization.jsonObject(with: text)) as? Fields else { throw ZipReader.damaged }
        let asset = json["asset"] as? Fields ?? [:]
        if let version = asset["version"] as? String, !version.hasPrefix("2") { throw Self.old }
        isFromTrimesh = (asset["generator"] as? String ?? "").lowercased().contains("trimesh")
        self.json = json
        self.behind = behind
        nodes = json["nodes"] as? [Fields] ?? []
        meshes = json["meshes"] as? [Fields] ?? []
        accessors = json["accessors"] as? [Fields] ?? []
        views = json["bufferViews"] as? [Fields] ?? []
        buffers = json["buffers"] as? [Fields] ?? []
        materials = json["materials"] as? [Fields] ?? []
        textures = json["textures"] as? [Fields] ?? []
        images = json["images"] as? [Fields] ?? []
        let needed = json["extensionsRequired"] as? [String] ?? []
        if needed.contains(where: { $0.hasSuffix("draco_mesh_compression") || $0.hasSuffix("meshopt_compression") }) {
            throw Self.squeezed
        }
    }

    /// GLB: a header, the JSON, then the numbers.
    private static func chunks(_ data: Data) throws -> (Data, Data?) {
        try data.withUnsafeBytes { raw in
            guard raw.count >= 20 else { throw ZipReader.damaged }
            guard LittleEndian.u32(raw, 4) == 2 else { throw old }
            let whole = LittleEndian.u32(raw, 8)
            guard whole <= raw.count else { throw ZipReader.damaged }
            var text: Data?, behind: Data?
            var at = 12
            while at + 8 <= whole {
                let size = LittleEndian.u32(raw, at), kind = LittleEndian.u32(raw, at + 4)
                guard size <= whole - at - 8 else { throw ZipReader.damaged }
                let chunk = data.dropFirst(at + 8).prefix(size)
                if kind == 0x4E4F_534A, text == nil { text = chunk }
                if kind == 0x004E_4942, behind == nil { behind = chunk }
                at += 8 + size
            }
            guard let text else { throw ZipReader.damaged }
            return (text, behind)
        }
    }

    // MARK: What stands where

    func parts() throws -> [Model3D.Part] {
        var placed = try meshes(under: roots())
        // A scene with nothing in it, and perhaps another one that has it all.
        if placed.isEmpty { placed = try meshes(under: outermost()) }

        // All of it is counted before any of it is built: a tiny file can ask for the same points over and over.
        var pieces = 0, triangles = 0
        for place in placed {
            let size = size(of: place.mesh)
            pieces += size.pieces
            triangles += size.triangles
            guard triangles <= MeshWork.mostTriangles, pieces <= MeshWork.mostPieces else { throw ModelReadError.tooBig }
        }
        var parts: [Model3D.Part] = []
        for place in placed {
            for var piece in try self.pieces(of: place.mesh) {
                if piece.name == nil { piece.name = place.name }
                parts.append(try MeshWork.placed(piece, by: place.matrix))
            }
        }
        if parts.isEmpty { throw missesFile ? Self.elsewhere : ModelReadError.empty }
        return parts
    }

    private func meshes(under roots: [Int]) throws -> [(mesh: Int, matrix: simd_float4x4, name: String?)] {
        var found: [(mesh: Int, matrix: simd_float4x4, name: String?)] = []
        var seen = [Bool](repeating: false, count: nodes.count)
        var todo = roots.reversed().map { ($0, matrix_identity_float4x4) }
        while let (number, outer) = todo.popLast() {
            // Every node has one place: one that comes back is inside itself.
            guard nodes.indices.contains(number), !seen[number] else { continue }
            seen[number] = true
            let node = nodes[number]
            let matrix = outer * (try Self.matrix(node))
            if let mesh = Self.whole(node["mesh"]), meshes.indices.contains(mesh) { found.append((mesh, matrix, node["name"] as? String)) }
            for child in Self.wholes(node["children"]).reversed() { todo.append((child, matrix)) }
        }
        return found
    }

    /// The nodes of the scene to show; without scenes, the outermost.
    private func roots() -> [Int] {
        let scenes = json["scenes"] as? [Fields] ?? []
        let scene = Self.whole(json["scene"]) ?? 0
        return scenes.indices.contains(scene) ? Self.wholes(scenes[scene]["nodes"]) : outermost()
    }

    /// The nodes that aren't inside another.
    private func outermost() -> [Int] {
        let inside = Set(nodes.flatMap { Self.wholes($0["children"]) })
        return nodes.indices.filter { !inside.contains($0) }
    }

    private static func matrix(_ node: Fields) throws -> simd_float4x4 {
        func numbers(_ key: String, _ count: Int) throws -> [Float]? {
            guard let list = node[key] as? [Any] else { return nil }
            let numbers = list.compactMap { ($0 as? NSNumber)?.floatValue }
            guard numbers.count == count, numbers.allSatisfy({ $0.magnitude <= MeshWork.farthest }) else { throw ZipReader.damaged }
            return numbers
        }
        if let m = try numbers("matrix", 16) {
            return simd_float4x4(SIMD4(m[0], m[1], m[2], 0), SIMD4(m[4], m[5], m[6], 0), SIMD4(m[8], m[9], m[10], 0),
                                 SIMD4(m[12], m[13], m[14], 1))
        }
        let move = try numbers("translation", 3) ?? [0, 0, 0]
        let turn = try numbers("rotation", 4) ?? [0, 0, 0, 1]
        let size = try numbers("scale", 3) ?? [1, 1, 1]
        var quaternion = SIMD4(turn[0], turn[1], turn[2], turn[3])
        let length = simd_length(quaternion)
        quaternion = length > 0 ? quaternion / length : SIMD4(0, 0, 0, 1)
        var matrix = simd_float4x4(simd_quatf(vector: quaternion))
        matrix.columns.0 *= size[0]
        matrix.columns.1 *= size[1]
        matrix.columns.2 *= size[2]
        matrix.columns.3 = SIMD4(move[0], move[1], move[2], 1)
        return matrix
    }

    // MARK: One mesh

    private func pieces(of mesh: Int) throws -> [Model3D.Part] {
        if let ready = ready[mesh] { return ready }
        var pieces: [Model3D.Part] = []
        for primitive in meshes[mesh]["primitives"] as? [Fields] ?? [] {
            if var piece = try piece(primitive) {
                piece.name = meshes[mesh]["name"] as? String
                pieces.append(piece)
            }
        }
        ready[mesh] = pieces
        return pieces
    }

    /// How many triangles a mesh says it has, without building it. It can't use more than three points for each.
    private func size(of mesh: Int) -> (pieces: Int, triangles: Int) {
        if let size = sizes[mesh] { return size }
        var size = (pieces: 0, triangles: 0)
        for primitive in meshes[mesh]["primitives"] as? [Fields] ?? [] {
            guard let mode = Self.shapeMode(primitive),
                  let list = Self.whole(primitive["indices"] ?? (primitive["attributes"] as? Fields)?["POSITION"]),
                  accessors.indices.contains(list), let count = Self.whole(accessors[list]["count"]) else { continue }
            size.pieces += 1
            // More than too big is too big: the sum has to fit.
            size.triangles += min(mode == 4 ? count / 3 : max(0, count - 2), MeshWork.mostTriangles + 1)
        }
        sizes[mesh] = size
        return size
    }

    /// 4: triangles, 5: a strip, 6: a fan. Points and lines have none.
    private static func shapeMode(_ primitive: Fields) -> Int? {
        guard primitive["mode"] != nil else { return 4 }
        return whole(primitive["mode"]).flatMap { (4...6).contains($0) ? $0 : nil }
    }

    /// Nil for points and lines, and for what is kept in a file that isn't here.
    private func piece(_ primitive: Fields) throws -> Model3D.Part? {
        guard let mode = Self.shapeMode(primitive), let attributes = primitive["attributes"] as? Fields,
              let place = Self.whole(attributes["POSITION"]) else { return nil }
        if (primitive["extensions"] as? Fields)?["KHR_draco_mesh_compression"] != nil, accessors.indices.contains(place),
           accessors[place]["bufferView"] == nil { throw Self.squeezed }
        guard let points = try list(place) else { return nil }
        guard points.width == 3 else { throw ZipReader.damaged }

        var corners: [UInt32]
        if primitive["indices"] != nil {
            guard let number = Self.whole(primitive["indices"]) else { throw ZipReader.damaged }
            guard let indices = try indices(number) else { return nil }
            corners = indices
        } else {
            corners = [UInt32](unsafeUninitializedCapacity: points.count) { to, made in
                var at = 0
                while at < points.count { to[at] = UInt32(at); at += 1 }
                made = points.count
            }
        }
        guard MeshWork.highest(corners) < points.count else { throw ZipReader.damaged }
        corners = try Self.triangles(corners, mode: mode)
        guard !corners.isEmpty else { return nil }

        // Many pieces can share one list of points: each takes only those it uses.
        let kept = MeshWork.renumbered(&corners, of: points.count, places: &places)
        guard let positions = MeshWork.moved(Self.points(points.only(kept)), SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1), .zero,
                                             unit: false) else { throw ZipReader.damaged }
        var part = Model3D.Part(positions: positions, indices: corners)
        // What only makes it prettier is left out when it doesn't fit; the shape is still right.
        func extra(_ name: String, _ widths: ClosedRange<Int>) throws -> List? {
            try self.extra(attributes[name], points.count, widths)?.only(kept)
        }
        if let normals = try extra("NORMAL", 3...3) {
            part.normals = MeshWork.moved(Self.points(normals), SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1), .zero, unit: true) ?? []
        }
        try paint(&part, primitive, extra)
        return part
    }

    /// Strips and fans as separate triangles; ones without an area (strips use them to jump) are left out.
    private static func triangles(_ corners: [UInt32], mode: Int) throws -> [UInt32] {
        let count = mode == 4 ? corners.count / 3 : max(0, corners.count - 2)
        guard count <= MeshWork.mostTriangles else { throw ModelReadError.tooBig }
        return [UInt32](unsafeUninitializedCapacity: 3 * count) { to, made in
            corners.withUnsafeBufferPointer { from in
                guard let from = from.baseAddress, let to = to.baseAddress else { return }
                var at = 0, out = 0
                while at < count {
                    var a: UInt32, b: UInt32, c: UInt32
                    if mode == 4 {
                        a = from[3 * at]; b = from[3 * at + 1]; c = from[3 * at + 2]
                    } else if mode == 5 {
                        // Every second one of a strip runs the other way round.
                        a = from[at]; b = from[at + 1 + at % 2]; c = from[at + 2 - at % 2]
                    } else {
                        a = from[at + 1]; b = from[at + 2]; c = from[0]
                    }
                    if a != b, b != c, a != c { to[out] = a; to[out + 1] = b; to[out + 2] = c; out += 3 }
                    at += 1
                }
                made = out
            }
        }
    }

    // MARK: Colours and pictures

    /// glTF multiplies the part's colour, the points' colours and the picture; its colours are linear, ours as on screen.
    private func paint(_ part: inout Model3D.Part, _ primitive: Fields, _ extra: (String, ClosedRange<Int>) throws -> List?) throws {
        let material = Self.whole(primitive["material"]).flatMap { materials.indices.contains($0) ? materials[$0] : nil } ?? [:]
        let look = material["pbrMetallicRoughness"] as? Fields ?? [:]
        // Unless it says otherwise a material is solid, whatever its colours say about being see-through.
        let clear = material["alphaMode"] as? String == "BLEND"
        var factor = SIMD4<Float>(1, 1, 1, 1)
        let numbers = (look["baseColorFactor"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.floatValue }
        let hasFactor = numbers.count == 4 && numbers.allSatisfy(\.isFinite)
        if hasFactor { factor = SIMD4(numbers[0], numbers[1], numbers[2], clear ? numbers[3] : 1) }

        if let texture = look["baseColorTexture"] as? Fields, let number = Self.whole(texture["index"]),
           let picture = try picture(ofTexture: number) {
            let shift = (texture["extensions"] as? Fields)?["KHR_texture_transform"] as? Fields ?? [:]
            let set = Self.whole(shift["texCoord"]) ?? Self.whole(texture["texCoord"]) ?? 0
            if let uvs = try extra("TEXCOORD_\(set)", 2...2),
               let places = Self.places(uvs, shift) {
                part.uvs = places
                part.texture = picture
            }
        }

        if let colors = try extra("COLOR_0", 3...4) {
            let (values, same) = Self.screen(colors, factor, clear: clear)
            if !same { part.colors = values; return }
            // One colour everywhere is the part's own; plain white is only a program filling the field in.
            if let color = values.first, hasFactor || color != SIMD4(1, 1, 1, 1) { part.color = color }
            return
        }
        if hasFactor, part.texture == nil || factor != SIMD4(1, 1, 1, 1) { part.color = Self.screen(factor) }
    }

    /// PNG or JPEG from inside the file.
    private func picture(ofTexture number: Int) throws -> Data? {
        guard textures.indices.contains(number), let source = Self.whole(textures[number]["source"]),
              images.indices.contains(source) else { return nil }
        if let picture = pictures[source] { return picture.isEmpty ? nil : picture }
        var data: Data?
        if let view = Self.whole(images[source]["bufferView"]) {
            data = try? bytes(ofView: view).data
            // Many pictures can say they're the same bytes; each is a copy here.
            pictured += data?.count ?? 0
            if pictured > 200_000_000 { data = nil }
        } else if let uri = images[source]["uri"] as? String {
            data = Self.inline(uri)
        }
        let known = data.map { $0.starts(with: [0x89, 0x50, 0x4E, 0x47]) || $0.starts(with: [0xFF, 0xD8, 0xFF]) } ?? false
        pictures[source] = known ? data.map { Data($0) } : Data()
        return known ? pictures[source] : nil
    }

    /// Linear to what a screen shows.
    private static func screen(_ value: Float) -> Float {
        if value >= 1 { return 1 }
        if value <= 0.0031308 { return max(0, value * 12.92) }
        return 1.055 * powf(value, 1 / 2.4) - 0.055
    }

    private static func screen(_ color: SIMD4<Float>) -> SIMD4<Float> {
        SIMD4(screen(color.x), screen(color.y), screen(color.z), min(max(color.w, 0), 1))
    }

    private static func screen(_ colors: List, _ factor: SIMD4<Float>, clear: Bool) -> ([SIMD4<Float>], same: Bool) {
        var same = true
        let width = colors.width, count = colors.count
        let fx = factor.x, fy = factor.y, fz = factor.z, fw = factor.w
        let out = [SIMD4<Float>](unsafeUninitializedCapacity: count) { to, made in
            colors.values.withUnsafeBufferPointer { from in
                guard let from = from.baseAddress,
                      let to = UnsafeMutableRawPointer(to.baseAddress)?.assumingMemoryBound(to: Float.self) else { return }
                var at = 0, equal = true
                while at < count {
                    let a = from + width * at, b = to + 4 * at
                    b[0] = screen(a[0] * fx); b[1] = screen(a[1] * fy); b[2] = screen(a[2] * fz)
                    let alpha = clear && width == 4 ? a[3] * fw : fw
                    b[3] = alpha >= 1 ? 1 : alpha > 0 ? alpha : 0
                    if b[0] != to[0] || b[1] != to[1] || b[2] != to[2] || b[3] != to[3] { equal = false }
                    at += 1
                }
                same = equal
                made = count
            }
        }
        return (out, same)
    }

    /// Where the points are on the picture, with the shift and size some files give the picture.
    private static func places(_ uvs: List, _ shift: Fields) -> [SIMD2<Float>]? {
        func pair(_ key: String, _ usual: Float) -> (Float, Float) {
            let numbers = (shift[key] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.floatValue }
            return numbers.count == 2 ? (numbers[0], numbers[1]) : (usual, usual)
        }
        let (left, top) = pair("offset", 0), (wide, high) = pair("scale", 1)
        let turn = (shift["rotation"] as? NSNumber)?.floatValue ?? 0
        let c = cosf(turn), s = sinf(turn)
        var usable = true
        let out = [SIMD2<Float>](unsafeUninitializedCapacity: uvs.count) { to, made in
            uvs.values.withUnsafeBufferPointer { from in
                guard let from = from.baseAddress,
                      let to = UnsafeMutableRawPointer(to.baseAddress)?.assumingMemoryBound(to: Float.self) else { return }
                var at = 0, good = true
                let count = 2 * uvs.count
                while at < count {
                    let u = from[at] * wide, v = from[at + 1] * high
                    to[at] = c * u + s * v + left
                    to[at + 1] = c * v - s * u + top
                    if !(to[at].magnitude <= MeshWork.farthest && to[at + 1].magnitude <= MeshWork.farthest) { good = false }
                    at += 2
                }
                usable = good
                made = uvs.count
            }
        }
        return usable ? out : nil
    }

    // MARK: Lists of numbers

    /// A list that goes with the points: nil if there is none, or it isn't as long or as wide as it should be.
    private func extra(_ number: Any?, _ count: Int, _ widths: ClosedRange<Int>) throws -> List? {
        guard let number = Self.whole(number) else { return nil }
        do {
            guard let list = try list(number), list.count == count, widths.contains(list.width) else { return nil }
            return list
        } catch ModelReadError.damaged {
            return nil
        }
    }

    private static func points(_ list: List) -> [SIMD3<Float>] {
        [SIMD3<Float>](unsafeUninitializedCapacity: list.count) { to, made in
            list.values.withUnsafeBufferPointer { from in
                guard let from = from.baseAddress,
                      let to = UnsafeMutableRawPointer(to.baseAddress)?.assumingMemoryBound(to: Float.self) else { return }
                var at = 0
                let count = list.count
                while at < count {
                    let a = from + 3 * at, b = to + 4 * at
                    b[0] = a[0]; b[1] = a[1]; b[2] = a[2]; b[3] = 0
                    at += 1
                }
                made = count
            }
        }
    }

    /// A list as numbers; nil when it's in a file that isn't here.
    private func list(_ number: Int) throws -> List? {
        if let list = lists[number] { return list }
        guard accessors.indices.contains(number) else { throw ZipReader.damaged }
        let accessor = accessors[number]
        guard let count = Self.whole(accessor["count"]), count > 0, let kind = Self.whole(accessor["componentType"]),
              let width = ["SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4][accessor["type"] as? String ?? ""]
        else { throw ZipReader.damaged }
        guard count <= MeshWork.mostPoints else { throw ModelReadError.tooBig }
        try spend(count * width)
        let normalized = (accessor["normalized"] as? NSNumber)?.boolValue ?? false
        let sparse = accessor["sparse"] as? Fields
        var values: [Float]
        if let view = Self.whole(accessor["bufferView"]) {
            guard let read = try floats(view, accessor["byteOffset"], kind, count, width, normalized) else { return nil }
            values = read
        } else {
            guard sparse != nil else { throw ZipReader.damaged }
            values = [Float](repeating: 0, count: count * width)
        }
        if let sparse { guard try overlay(&values, sparse, kind, width, normalized) else { return nil } }
        let list = List(values: values, width: width)
        listed += values.count
        // Enough for a big model; more than this at once is only memory.
        if listed > 40_000_000 { lists = [:]; listed = values.count }
        lists[number] = list
        return list
    }

    /// "Sparse": the list as it is, except for these few. False when they're in a file that isn't here.
    private func overlay(_ values: inout [Float], _ sparse: Fields, _ kind: Int, _ width: Int, _ normalized: Bool) throws -> Bool {
        let whereabouts = sparse["indices"] as? Fields ?? [:], what = sparse["values"] as? Fields ?? [:]
        guard let count = Self.whole(sparse["count"]), count > 0, count <= values.count / width,
              let first = Self.whole(whereabouts["bufferView"]), let firstKind = Self.whole(whereabouts["componentType"]),
              let second = Self.whole(what["bufferView"]) else { throw ZipReader.damaged }
        guard let at = try wholes(first, whereabouts["byteOffset"], firstKind, count),
              let new = try floats(second, what["byteOffset"], kind, count, width, normalized) else { return false }
        guard MeshWork.highest(at) < values.count / width else { throw ZipReader.damaged }
        for (from, to) in at.enumerated() {
            for part in 0..<width { values[Int(to) * width + part] = new[from * width + part] }
        }
        return true
    }

    private func indices(_ number: Int) throws -> [UInt32]? {
        guard accessors.indices.contains(number) else { throw ZipReader.damaged }
        let accessor = accessors[number]
        guard let count = Self.whole(accessor["count"]), count > 0, let kind = Self.whole(accessor["componentType"]),
              let view = Self.whole(accessor["bufferView"]), accessor["sparse"] == nil else { throw ZipReader.damaged }
        guard count <= MeshWork.mostPoints else { throw ModelReadError.tooBig }
        try spend(count)
        return try wholes(view, accessor["byteOffset"], kind, count)
    }

    /// Lists can share their bytes, so a small file could ask for reading without end.
    private func spend(_ count: Int) throws {
        work += count
        guard work <= 400_000_000 else { throw ModelReadError.tooBig }
    }

    private func wholes(_ view: Int, _ offset: Any?, _ kind: Int, _ count: Int) throws -> [UInt32]? {
        guard let size = [5121: 1, 5123: 2, 5125: 4][kind] else { throw ZipReader.damaged }
        guard let bytes = try packed(view, offset, size: size, count: count) else { return nil }
        return [UInt32](unsafeUninitializedCapacity: count) { to, made in
            bytes.withUnsafeBytes { from in
                guard let from = from.baseAddress, let to = to.baseAddress else { return }
                var at = 0
                switch kind {
                case 5121:
                    let from = from.assumingMemoryBound(to: UInt8.self)
                    while at < count { to[at] = UInt32(from[at]); at += 1 }
                case 5123:
                    let from = from.assumingMemoryBound(to: UInt16.self)
                    while at < count { to[at] = UInt32(from[at]); at += 1 }
                default: memcpy(to, from, 4 * count)
                }
                made = count
            }
        }
    }

    private func floats(_ view: Int, _ offset: Any?, _ kind: Int, _ count: Int, _ width: Int, _ normalized: Bool) throws -> [Float]? {
        guard let size = [5120: 1, 5121: 1, 5122: 2, 5123: 2, 5125: 4, 5126: 4][kind] else { throw ZipReader.damaged }
        guard let bytes = try packed(view, offset, size: size * width, count: count) else { return nil }
        let total = count * width, length = vDSP_Length(total)
        return [Float](unsafeUninitializedCapacity: total) { to, made in
            bytes.withUnsafeBytes { from in
                guard let from = from.baseAddress, let to = to.baseAddress else { return }
                var most: Float = 1
                switch kind {
                case 5120: vDSP_vflt8(from.assumingMemoryBound(to: Int8.self), 1, to, 1, length); most = 127
                case 5121: vDSP_vfltu8(from.assumingMemoryBound(to: UInt8.self), 1, to, 1, length); most = 255
                case 5122: vDSP_vflt16(from.assumingMemoryBound(to: Int16.self), 1, to, 1, length); most = 32767
                case 5123: vDSP_vfltu16(from.assumingMemoryBound(to: UInt16.self), 1, to, 1, length); most = 65535
                case 5125: vDSP_vfltu32(from.assumingMemoryBound(to: UInt32.self), 1, to, 1, length)
                default: memcpy(to, from, 4 * total)
                }
                if normalized, most > 1 {
                    var part = 1 / most, lowest: Float = -1
                    vDSP_vsmul(to, 1, &part, to, 1, length)
                    // -128 of 127 is still -1.
                    vDSP_vthr(to, 1, &lowest, to, 1, length)
                }
                made = total
            }
        }
    }

    /// `count` items of `size` bytes from a view, one right behind the other and well aligned.
    private func packed(_ view: Int, _ offset: Any?, size: Int, count: Int) throws -> [UInt32]? {
        let (data, stride) = try bytes(ofView: view)
        guard let data else { return nil }
        let start = offset == nil ? 0 : Self.whole(offset) ?? -1
        let step = stride ?? size
        guard start >= 0, step >= size, data.count >= size, start <= data.count - size,
              count - 1 <= (data.count - size - start) / step else { throw ZipReader.damaged }
        return [UInt32](unsafeUninitializedCapacity: (size * count + 3) / 4) { to, made in
            data.withUnsafeBytes { from in
                guard let from = from.baseAddress, let to = UnsafeMutableRawPointer(to.baseAddress) else { return }
                if step == size {
                    memcpy(to, from + start, size * count)
                } else {
                    var at = 0
                    while at < count { memcpy(to + at * size, from + start + at * step, size); at += 1 }
                }
            }
            made = (size * count + 3) / 4
        }
    }

    /// The bytes of a view; none when they're in a file that isn't here.
    private func bytes(ofView number: Int) throws -> (data: Data?, stride: Int?) {
        guard views.indices.contains(number) else { throw ZipReader.damaged }
        let view = views[number]
        guard let buffer = Self.whole(view["buffer"]), let size = Self.whole(view["byteLength"]),
              let start = view["byteOffset"] == nil ? 0 : Self.whole(view["byteOffset"]) else { throw ZipReader.damaged }
        guard let whole = try self.buffer(buffer) else { return (nil, nil) }
        guard start <= whole.count, size <= whole.count - start else { throw ZipReader.damaged }
        let stride = Self.whole(view["byteStride"]).flatMap { $0 == 0 ? nil : $0 }
        return (whole.dropFirst(start).prefix(size), stride)
    }

    private func buffer(_ number: Int) throws -> Data? {
        if let data = loaded[number] { return data }
        guard buffers.indices.contains(number) else { throw ZipReader.damaged }
        guard let uri = buffers[number]["uri"] as? String else {
            guard number == 0, let behind else {
                // Compressed, and the plain copy next to it was left out.
                let used = json["extensionsUsed"] as? [String] ?? []
                throw used.contains { $0.hasSuffix("meshopt_compression") } ? Self.squeezed : ZipReader.damaged
            }
            loaded[number] = behind
            return behind
        }
        guard uri.lowercased().hasPrefix("data:") else { missesFile = true; return nil }
        guard let data = Self.inline(uri) else { throw ZipReader.damaged }
        loaded[number] = data
        return data
    }

    /// What is written in the JSON itself: `data:…;base64,…`. Anything else (another file, the internet) isn't fetched.
    private static func inline(_ uri: String) -> Data? {
        guard let comma = uri.firstIndex(of: ","), uri[..<comma].lowercased().hasPrefix("data:"),
              uri[..<comma].lowercased().hasSuffix(";base64") else { return nil }
        return Data(base64Encoded: String(uri[uri.index(after: comma)...]), options: .ignoreUnknownCharacters)
    }

    // MARK: JSON

    /// A whole number that can be counted with; anything else is none.
    private static func whole(_ value: Any?) -> Int? {
        guard let number = (value as? NSNumber)?.doubleValue, number >= 0, number <= 0xFF_FFFF_FFFF else { return nil }
        return Int(exactly: number)
    }

    private static func wholes(_ value: Any?) -> [Int] {
        (value as? [Any] ?? []).compactMap { whole($0) }
    }
}
