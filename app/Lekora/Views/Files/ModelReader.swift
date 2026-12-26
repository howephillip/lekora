import Foundation
import simd

/// Reads 3D files (docs/file-viewer.md): STL, OBJ and PLY here, 3MF and glTF in their own readers.
///
/// A file can be 100 MB, and a Debug build runs Swift as it is written. So the big loops are plain `while` loops over
/// raw memory: there, `for i in 0..<n` alone costs 50 times as much. Files are untrusted: every count and index is
/// checked against what is really there before it's used.
enum ModelReader {
    static let extensions: Set<String> = ["stl", "obj", "ply", "3mf", "glb", "gltf"]
    /// More would use up an iPhone's memory. An STL of 100 MB, the largest file Lekora fetches, has just under this.
    static let maxTriangles = 2_100_000
    /// Every named piece of a file is a part of its own. More than this and the last one takes the rest: some programs
    /// name every single face.
    static let maxParts = 500

    static let cutShort = ModelReadError.damaged("This file is cut short: part of it is missing. Ask your agent to send it again.")
    static let unreadable = ModelReadError.damaged("This file can't be read as a 3D model. It may be damaged, or not be what its name says.")

    /// Off the main thread; `name` gives the format.
    static func read(_ url: URL, name: String) throws -> Model3D {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            throw ModelReadError.damaged("Lekora couldn't open this file.")
        }
        return try read(data, ext: (name as NSString).pathExtension.lowercased())
    }

    static func read(_ data: Data, ext: String) throws -> Model3D {
        guard !data.isEmpty else { throw ModelReadError.empty }
        var model: Model3D
        switch data.withUnsafeBytes({ format(of: $0, ext: ext) }) {
        case "stl": model = try data.withUnsafeBytes { try STLFile.read($0) }
        case "obj": model = try data.withUnsafeBytes { try OBJFile.read($0) }
        case "ply": model = try data.withUnsafeBytes { try PLYFile.read($0) }
        case "3mf": model = try ModelReader3MF.read(data)
        case "glb", "gltf": model = try ModelReaderGLTF.read(data)
        default: throw unreadable
        }
        model.parts.removeAll { $0.indices.count < 3 }
        guard !model.parts.isEmpty else { throw ModelReadError.empty }
        guard model.parts.reduce(0, { $0 + $1.indices.count / 3 }) <= maxTriangles else { throw ModelReadError.tooBig }
        return model
    }

    /// What the bytes say, and the name where they don't say it: agents do save an OBJ as "part.stl".
    private static func format(of bytes: UnsafeRawBufferPointer, ext: String) -> String? {
        func starts(_ text: String) -> Bool { bytes.starts(with: text.utf8) }
        if starts("PK\u{3}\u{4}") { return "3mf" }
        if starts("glTF") { return "glb" }
        let binary = STLFile.binaryCount(bytes)
        if let binary, binary > 0, STLFile.size(binary) == bytes.count { return "stl" }
        if starts("ply\n") || starts("ply\r") { return "ply" }
        var text = TextScanner(bytes)
        // The first line that isn't a note.
        while true {
            let length = text.word()
            guard length > 0 else { break }
            let first = String(decoding: UnsafeBufferPointer(start: text.start, count: min(length, 16)), as: UTF8.self).lowercased()
            if first.hasPrefix("#") { text.skipLine(); continue }
            if first.hasPrefix("{") { return "gltf" }
            if first == "solid" || first == "facet" { return "stl" }
            if ["v", "vn", "vt", "f", "o", "g", "s", "mtllib", "usemtl"].contains(first) { return "obj" }
            break
        }
        if extensions.contains(ext) { return ext }
        return (binary ?? 0) > 0 ? "stl" : nil
    }
}

// MARK: - STL

private enum STLFile {
    static func size(_ triangles: Int) -> Int { 84 + 50 * triangles }

    /// How many triangles a binary STL has; nil if these bytes can't be one. Its first 80 bytes can be anything, also
    /// "solid", the first word of a text STL. In a text file the four bytes after them make a count of over 100 million.
    static func binaryCount(_ bytes: UnsafeRawBufferPointer) -> Int? {
        bytes.count >= 84 && size(claimed(bytes)) <= bytes.count ? claimed(bytes) : nil
    }

    /// The count as written; 0 if it was never filled in.
    private static func claimed(_ bytes: UnsafeRawBufferPointer) -> Int {
        guard bytes.count >= 84 else { return 0 }
        let count = bytes.loadUnaligned(fromByteOffset: 80, as: UInt32.self).littleEndian
        return count == .max ? 0 : Int(count)
    }

    static func read(_ bytes: UnsafeRawBufferPointer) throws -> Model3D {
        let parts: [Model3D.Part]
        if let count = binaryCount(bytes) {
            // Programs that write as they go can't fill in the count at the start: 0 means "until the end" too.
            parts = [try binary(bytes.baseAddress! + 84, count: count > 0 ? count : (bytes.count - 84) / 50)]
        } else if bytes.prefix(1024).contains(0) { // Not text.
            throw claimed(bytes) <= 10 * ModelReader.maxTriangles ? ModelReader.cutShort : ModelReader.unreadable
        } else {
            parts = try text(bytes)
        }
        return Model3D(parts: parts, unit: .millimeters, up: .z)
    }

    /// 50 bytes a triangle: its direction (left out: the corners say it too, and more reliably), three corners, two spare bytes.
    private static func binary(_ start: UnsafeRawPointer, count: Int) throws -> Model3D.Part {
        guard count <= ModelReader.maxTriangles else { throw ModelReadError.tooBig }
        var mesh = MeshBuilder(expecting: count)
        let corners = UnsafeMutablePointer<UInt32>.allocate(capacity: 9)
        defer { corners.deallocate() }
        var at = start + 12
        var left = count
        while left > 0 {
            memcpy(corners, at, 36)
            mesh.triangle(corners, corners + 3, corners + 6)
            at += 50
            left -= 1
        }
        return mesh.part(name: nil)
    }

    private static func text(_ bytes: UnsafeRawBufferPointer) throws -> [Model3D.Part] {
        var text = TextScanner(bytes)
        var parts: [Model3D.Part] = []
        var mesh = MeshBuilder()
        var name: String?
        var total = 0, corners = 0, isSTL = false
        var inFacet = false, inSolid = false
        let row = UnsafeMutablePointer<UInt32>.allocate(capacity: 9)
        defer { row.deallocate() }
        while true {
            var length = text.word()
            if length == 0 { break }
            // "endfacet", or "end facet" as some write it.
            var word = text.start
            let ends = length >= 3 && word[0] | 0x20 == UInt8(ascii: "e") && word[1] | 0x20 == UInt8(ascii: "n") && word[2] | 0x20 == UInt8(ascii: "d")
            if ends {
                word += 3
                length -= 3
                if length == 0 {
                    length = text.word()
                    if length == 0 { break }
                    word = text.start
                }
            }
            switch word[0] | 0x20 {
            case UInt8(ascii: "v") where length == 6: // vertex x y z
                if corners == 3 { // More than three corners: a fan from the first one.
                    memcpy(row + 3, row + 6, 12)
                    corners = 2
                }
                var k = 0
                while k < 3 {
                    guard let number = text.number() else { throw text.atEnd ? ModelReader.cutShort : ModelReader.unreadable }
                    row[corners * 3 + k] = Float(number).bitPattern
                    k += 1
                }
                corners += 1
                if corners == 3 {
                    mesh.triangle(row, row + 3, row + 6)
                    total += 1
                    if total > ModelReader.maxTriangles { throw ModelReadError.tooBig }
                }
            case UInt8(ascii: "f") where length == 5: // facet normal x y z … endfacet
                inFacet = !ends
                isSTL = true
                corners = 0
            case UInt8(ascii: "l") where length == 4 && ends: // endloop
                guard corners == 3 || corners == 0 else { throw ModelReader.unreadable }
                corners = 0
            case UInt8(ascii: "s") where length == 5 && ends: // endsolid
                inSolid = false
                text.skipLine()
            case UInt8(ascii: "s") where length == 5: // solid <name>: one file can hold several
                if mesh.triangles > 0, parts.count < ModelReader.maxParts - 1 {
                    parts.append(mesh.part(name: name))
                    mesh = MeshBuilder()
                }
                name = text.restOfLine()
                inSolid = true
                isSTL = true
            default: break
            }
        }
        guard isSTL else { throw ModelReader.unreadable }
        // The last line says the file is whole: without it, it could have been cut between two triangles.
        guard !inFacet, !inSolid else { throw ModelReader.cutShort }
        if mesh.triangles > 0 { parts.append(mesh.part(name: name)) }
        return parts
    }
}

// MARK: - OBJ

private enum OBJFile {
    private static let none = UInt32.max

    /// Colours and pictures are in other files (mtl), which aren't here: so the picture's coordinates (vt) are left out too.
    static func read(_ bytes: UnsafeRawBufferPointer) throws -> Model3D {
        var text = TextScanner(bytes)
        var points = Words(room: 4096)   // x y z, and which colour, from 1 (0: none)
        var colors = Words(room: 16)     // r g b
        var normals = Words(room: 1024)  // x y z
        var faces = Words(room: 4096)    // how many corners, then point and normal of each
        var brightest: Float = 0
        var isOBJ = false
        var triangles = 0

        var object = "", group = "", material = ""
        var known = ["\n\n": 0]
        var names: [String?] = [nil]
        /// Which stretches of `faces` belong to a part.
        var stretches: [[Range<Int>]] = [[]]
        var part = 0, since = 0

        while !text.atEnd {
            text.skipSpaces()
            let length = text.wordHere()
            let first = length > 0 ? text.start[0] : 0
            let second = length > 1 ? text.start[1] : 0
            switch first {
            case UInt8(ascii: "v") where length == 1:
                let start = points.count
                var numbers = 0
                points.reserve(8)
                while numbers < 7, let number = text.number() {
                    points.base[start + numbers] = Float(number).bitPattern
                    numbers += 1
                }
                guard numbers >= 3 else { throw text.atEnd ? ModelReader.cutShort : ModelReader.unreadable }
                var color: UInt32 = 0
                if numbers >= 6 { // x y z (w) r g b
                    var k = numbers - 3
                    while k < numbers {
                        let value = points.base[start + k]
                        if Float(bitPattern: value) > brightest { brightest = Float(bitPattern: value) }
                        colors.add(value)
                        k += 1
                    }
                    color = UInt32(colors.count / 3)
                }
                points.base[start + 3] = color
                points.count = start + 4
                isOBJ = true
                if points.count / 4 > 3 * ModelReader.maxTriangles { throw ModelReadError.tooBig }
            case UInt8(ascii: "v") where length == 2 && second == UInt8(ascii: "n"):
                var k = 0
                while k < 3 {
                    normals.add(Float(text.number() ?? .nan).bitPattern)
                    k += 1
                }
                if normals.count / 3 > 3 * ModelReader.maxTriangles { throw ModelReadError.tooBig }
            case UInt8(ascii: "f") where length == 1:
                let start = faces.count
                faces.add(0)
                var corners = 0
                while true { // point, point/picture, point//normal or point/picture/normal
                    text.skipSpaces()
                    guard let point = text.integer() else { break }
                    var normal: Int?
                    if text.skip(UInt8(ascii: "/")) {
                        _ = text.integer()
                        if text.skip(UInt8(ascii: "/")) { normal = text.integer() }
                    }
                    faces.add(try index(point, of: points.count / 4))
                    if let normal { faces.add(try index(normal, of: normals.count / 3)) } else { faces.add(none) }
                    corners += 1
                }
                if text.atEnd && corners < 3 { throw ModelReader.cutShort }
                guard text.atLineEnd || text.at[0] == UInt8(ascii: "#") else { throw ModelReader.unreadable }
                isOBJ = true
                if corners < 3 { faces.count = start } else {
                    faces.base[start] = UInt32(corners)
                    triangles += corners - 2
                    if triangles > ModelReader.maxTriangles { throw ModelReadError.tooBig }
                }
            case UInt8(ascii: "o") where length == 1, UInt8(ascii: "g") where length == 1,
                 UInt8(ascii: "u") where length == 6: // usemtl
                if faces.count > since { stretches[part].append(since..<faces.count) }
                since = faces.count
                let name = text.restOfLine() ?? ""
                if first == UInt8(ascii: "o") { object = name; group = "" } else if first == UInt8(ascii: "g") { group = name } else { material = name }
                let key = "\(object)\n\(group)\n\(material)"
                if let there = known[key] { part = there } else if names.count < ModelReader.maxParts {
                    part = names.count
                    known[key] = part
                    names.append([group, object, material].first { !$0.isEmpty })
                    stretches.append([])
                } else { part = names.count - 1 }
                isOBJ = true
            default: break
            }
            text.skipLine()
        }
        guard isOBJ else { throw ModelReader.unreadable }
        if faces.count > since { stretches[part].append(since..<faces.count) }

        let hasColors = colors.count > 0
        if hasColors { paint(points, colors, brightest) }
        var effort = MeshBuilder.effort
        var parts: [Model3D.Part] = []
        for (number, ranges) in stretches.enumerated() where !ranges.isEmpty {
            let hasNormals = try check(ranges, faces, points: points.count / 4, normals: normals.count / 3)
            var mesh = MeshBuilder(colors: hasColors, normals: hasNormals)
            build(ranges, faces, points, normals, into: &mesh, &effort)
            if mesh.triangles > 0 { parts.append(mesh.part(name: names[number])) }
        }
        return Model3D(parts: parts, unit: .unknown, up: .y)
    }

    /// 1 is the first one, -1 the latest so far.
    private static func index(_ number: Int, of count: Int) throws -> UInt32 {
        let index = number < 0 ? count + number : number - 1
        guard index >= 0, index < Int(none) else { throw ModelReader.unreadable }
        return UInt32(index)
    }

    /// Every corner must be a point there is. True if every corner also has a direction there is.
    private static func check(_ ranges: [Range<Int>], _ faces: borrowing Words, points: Int, normals: Int) throws -> Bool {
        var hasNormals = true
        for range in ranges {
            var at = range.lowerBound
            while at < range.upperBound {
                var left = Int(faces.base[at])
                at += 1
                while left > 0 {
                    if Int(faces.base[at]) >= points { throw ModelReader.cutShort }
                    if Int(faces.base[at + 1]) >= normals { hasNormals = false }
                    at += 2
                    left -= 1
                }
            }
        }
        return hasNormals
    }

    private static func build(_ ranges: [Range<Int>], _ faces: borrowing Words, _ points: borrowing Words,
                              _ normals: borrowing Words, into mesh: inout MeshBuilder, _ effort: inout Int) {
        let width = mesh.width
        let direction = mesh.hasNormals ? width - 3 : 0
        var rows = Words(room: 64)
        for range in ranges {
            var at = range.lowerBound
            while at < range.upperBound {
                let corners = Int(faces.base[at])
                at += 1
                rows.count = 0
                rows.reserve(corners * width)
                var k = 0
                while k < corners {
                    let row = rows.base + k * width
                    memcpy(row, points.base + Int(faces.base[at]) * 4, mesh.hasColors ? 16 : 12)
                    if direction > 0 { memcpy(row + direction, normals.base + Int(faces.base[at + 1]) * 3, 12) }
                    at += 2
                    k += 1
                }
                mesh.polygon(rows.base, corners: corners, effort: &effort)
            }
        }
    }

    /// Puts each point's colour in place of its number. Colours are 0…1, but some programs write 0…255: only the whole
    /// file tells, as 1 1 1 is white in one and black in the other.
    private static func paint(_ points: borrowing Words, _ colors: borrowing Words, _ brightest: Float) {
        let scale = brightest > 2 ? 1.0 : 255.0
        var at = 3
        while at < points.count {
            let number = Int(points.base[at])
            var color = UInt32.max // White.
            if number > 0 {
                let rgb = colors.base + (number - 1) * 3
                color = MeshBuilder.color(Double(Float(bitPattern: rgb[0])) * scale, Double(Float(bitPattern: rgb[1])) * scale,
                                          Double(Float(bitPattern: rgb[2])) * scale, 255)
            }
            points.base[at] = color
            at += 4
        }
    }
}

// MARK: - PLY

private enum PLYFile {
    /// A column: a number, or a list of them (how many, then the numbers).
    private struct Column {
        var kind: Int
        /// The kind of a list's count; -1: not a list.
        var count = -1
        /// Where the value goes: 0–2 position, 3–5 direction, 6–9 colour, 10 a face's corners; -1: not used.
        var slot = -1
    }
    private struct Element {
        var name: String
        var rows: Int
        var columns: [Column] = []
    }
    private static let kinds = ["char": 0, "int8": 0, "uchar": 1, "uint8": 1, "short": 2, "int16": 2, "ushort": 3, "uint16": 3,
                                "int": 4, "int32": 4, "uint": 5, "uint32": 5, "float": 6, "float32": 6, "double": 7, "float64": 7]
    private static let slots = ["x": 0, "y": 1, "z": 2, "nx": 3, "ny": 4, "nz": 5, "red": 6, "green": 7, "blue": 8, "alpha": 9,
                                "diffuse_red": 6, "diffuse_green": 7, "diffuse_blue": 8]
    private static let corners = 10

    static func read(_ bytes: UnsafeRawBufferPointer) throws -> Model3D {
        var (elements, values) = try header(bytes)
        guard let table = elements.first(where: { $0.name == "vertex" }) else { throw ModelReadError.empty }
        func has(_ element: Element?, _ slots: ClosedRange<Int>) -> Bool {
            slots.allSatisfy { slot in element?.columns.contains { $0.slot == slot && $0.count < 0 } == true }
        }
        guard has(table, 0...2) else { throw ModelReader.unreadable }
        let hasNormals = has(table, 3...5), pointColors = has(table, 6...8)
        let faceColors = !pointColors && has(elements.first { $0.name == "face" }, 6...8)
        var mesh = MeshBuilder(colors: pointColors || faceColors, normals: hasNormals)

        var points = Words(room: 4096)  // as `mesh` wants them
        var faces = Words(room: 4096)   // how many corners, colour, then the points
        var triangles = 0
        let row = UnsafeMutablePointer<Double>.allocate(capacity: 10)
        defer { row.deallocate() }
        for element in elements {
            // At least a byte for each value: a count that can't be true ends here, before anything is made for it.
            let least = element.columns.reduce(0) { $0 + values.leastBytes($1.count < 0 ? $1.kind : $1.count) }
            guard least > 0, element.rows > 0 else { continue }
            guard element.rows <= values.left / least else { throw ModelReader.cutShort }
            let isPoints = element.name == "vertex", isFaces = element.name == "face"
            guard !isFaces || element.rows <= ModelReader.maxTriangles else { throw ModelReadError.tooBig }
            if isPoints {
                guard element.rows <= 3 * ModelReader.maxTriangles else { throw ModelReadError.tooBig }
                points.reserve(element.rows * mesh.width)
            }
            let columns = UnsafeMutablePointer<Column>.allocate(capacity: element.columns.count)
            columns.initialize(from: element.columns, count: element.columns.count)
            defer { columns.deallocate() }
            let columnCount = element.columns.count
            var left = element.rows
            while left > 0 {
                left -= 1
                let start = faces.count
                row[6] = 255; row[7] = 255; row[8] = 255; row[9] = 255
                var c = 0
                while c < columnCount {
                    let kind = columns[c].kind, slot = columns[c].slot
                    if columns[c].count < 0 {
                        guard var value = values.next(kind) else { throw ModelReader.cutShort }
                        if slot >= 6 { value = shade(value, kind) }
                        if slot >= 0 { row[slot] = value }
                    } else {
                        guard let count = values.next(columns[c].count) else { throw ModelReader.cutShort }
                        guard count >= 0, count <= Double(values.left / values.leastBytes(kind)) else { throw ModelReader.cutShort }
                        var more = Int(count)
                        if isFaces && slot == corners && more > 2 && faces.count == start {
                            faces.add(UInt32(more))
                            faces.add(0)
                            triangles += more - 2
                            if triangles > ModelReader.maxTriangles { throw ModelReadError.tooBig }
                            while more > 0 {
                                guard let index = values.next(kind) else { throw ModelReader.cutShort }
                                guard index >= 0, index < 4e9 else { throw ModelReader.unreadable }
                                faces.add(UInt32(index))
                                more -= 1
                            }
                        } else {
                            while more > 0 {
                                guard values.next(kind) != nil else { throw ModelReader.cutShort }
                                more -= 1
                            }
                        }
                    }
                    c += 1
                }
                if isPoints {
                    points.add(Float(row[0]).bitPattern)
                    points.add(Float(row[1]).bitPattern)
                    points.add(Float(row[2]).bitPattern)
                    if mesh.hasColors { points.add(MeshBuilder.color(row[6], row[7], row[8], row[9])) }
                    if hasNormals {
                        points.add(Float(row[3]).bitPattern)
                        points.add(Float(row[4]).bitPattern)
                        points.add(Float(row[5]).bitPattern)
                    }
                } else if faceColors, faces.count > start {
                    faces.base[start + 1] = MeshBuilder.color(row[6], row[7], row[8], row[9])
                }
            }
        }
        try build(points, faces, faceColors: faceColors, into: &mesh)
        return Model3D(parts: [mesh.part(name: nil)], unit: .unknown, up: .y)
    }

    /// Colours as 0…255.
    private static func shade(_ value: Double, _ kind: Int) -> Double {
        kind >= 6 ? value * 255 : kind == 2 || kind == 3 ? value / 257 : value
    }

    private static func build(_ points: borrowing Words, _ faces: borrowing Words, faceColors: Bool, into mesh: inout MeshBuilder) throws {
        let width = mesh.width, count = points.count / width
        var rows = Words(room: 64)
        var effort = MeshBuilder.effort
        var at = 0
        while at < faces.count {
            let corners = Int(faces.base[at]), color = faces.base[at + 1]
            let first = at + 2
            at = first + corners
            var k = first
            while k < at {
                if Int(faces.base[k]) >= count { throw ModelReader.unreadable }
                k += 1
            }
            if corners == 3 && !faceColors {
                mesh.triangle(points.base + Int(faces.base[first]) * width, points.base + Int(faces.base[first + 1]) * width,
                              points.base + Int(faces.base[first + 2]) * width)
                continue
            }
            rows.count = 0
            rows.reserve(corners * width)
            k = 0
            while k < corners {
                memcpy(rows.base + k * width, points.base + Int(faces.base[first + k]) * width, width * 4)
                if faceColors { rows.base[k * width + 3] = color }
                k += 1
            }
            mesh.polygon(rows.base, corners: corners, effort: &effort)
        }
    }

    private static func header(_ bytes: UnsafeRawBufferPointer) throws -> ([Element], Values) {
        var text = TextScanner(bytes)
        var elements: [Element] = []
        var format: String?
        var lines = 0
        while true {
            guard let line = text.line(), lines < 10_000 else { throw ModelReader.cutShort }
            lines += 1
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            switch words.first {
            case "format" where words.count >= 2: format = words[1]
            case "element" where words.count >= 3:
                guard let rows = Int(words[2]), rows >= 0 else { throw ModelReader.unreadable }
                elements.append(Element(name: words[1], rows: rows))
            case "property" where words.count >= 3:
                guard !elements.isEmpty else { throw ModelReader.unreadable }
                var column: Column
                if words[1] == "list" {
                    guard words.count >= 5, let count = kinds[words[2]], let kind = kinds[words[3]] else { throw ModelReader.unreadable }
                    column = Column(kind: kind, count: count)
                    if words[4] == "vertex_indices" || words[4] == "vertex_index" { column.slot = corners }
                } else {
                    guard let kind = kinds[words[1]] else { throw ModelReader.unreadable }
                    column = Column(kind: kind, slot: slots[words[2]] ?? -1)
                }
                elements[elements.count - 1].columns.append(column)
            case "end_header":
                let order: Values.Order
                switch format {
                case "ascii": order = .text
                case "binary_little_endian": order = .little
                case "binary_big_endian": order = .big
                default: throw ModelReader.unreadable
                }
                return (elements, Values(text: text, order: order))
            default: break
            }
        }
    }

    /// The numbers after the header, one after the other, however they're written.
    private struct Values {
        enum Order { case text, little, big }
        var text: TextScanner
        let order: Order

        var left: Int { text.left }

        func leastBytes(_ kind: Int) -> Int {
            if order == .text { return 1 }
            return kind < 2 ? 1 : kind < 4 ? 2 : kind < 7 ? 4 : 8
        }

        mutating func next(_ kind: Int) -> Double? {
            if order == .text { return text.numberOnAnyLine() }
            let size = leastBytes(kind)
            guard text.left >= size else { return nil }
            var bits: UInt64 = 0
            var k = 0
            while k < size {
                let byte = UInt64(text.at[order == .little ? size - 1 - k : k])
                bits = bits &<< 8 | byte
                k += 1
            }
            text.at += size
            switch kind {
            case 0: return Double(Int8(truncatingIfNeeded: bits))
            case 2: return Double(Int16(truncatingIfNeeded: bits))
            case 4: return Double(Int32(truncatingIfNeeded: bits))
            case 6: return Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits)))
            case 7: return Double(bitPattern: bits)
            default: return Double(bits)
            }
        }
    }
}

// MARK: - Text

/// Walks through a text file's bytes. Not String: that takes minutes for a 100 MB file.
private struct TextScanner {
    var at: UnsafePointer<UInt8>
    private let end: UnsafePointer<UInt8>
    /// Where the last word started.
    private(set) var start: UnsafePointer<UInt8>

    init(_ bytes: UnsafeRawBufferPointer) {
        at = bytes.baseAddress!.assumingMemoryBound(to: UInt8.self)
        end = at + bytes.count
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { at += 3 } // A mark some programs put before text.
        start = at
    }

    var left: Int { end - at }
    var atEnd: Bool { at >= end }
    var atLineEnd: Bool { at >= end || at[0] == 10 || at[0] == 13 }

    /// Within the line; a backslash at its end continues it.
    mutating func skipSpaces() {
        while at < end {
            let byte = at[0]
            if byte == 32 || byte == 9 { at += 1 } else if byte == 92, left > 1, at[1] == 10 { at += 2 } else if byte == 92, left > 2, at[1] == 13, at[2] == 10 { at += 3 } else { return }
        }
    }

    mutating func skipLine() {
        while at < end, at[0] != 10, at[0] != 13 { at += 1 }
        while at < end, at[0] == 10 || at[0] == 13 { at += 1 }
    }

    /// The word right here: how long it is, 0 if there's none on this line.
    mutating func wordHere() -> Int {
        start = at
        while at < end, at[0] > 32 { at += 1 }
        return at - start
    }

    /// The next word, on whatever line: how long it is, 0 at the end.
    mutating func word() -> Int {
        while at < end, at[0] <= 32 { at += 1 }
        return wordHere()
    }

    mutating func skip(_ byte: UInt8) -> Bool {
        guard at < end, at[0] == byte else { return false }
        at += 1
        return true
    }

    /// A line of the header; nil at the end. Just the one line break: what follows can be binary.
    mutating func line() -> String? {
        guard at < end else { return nil }
        let first = at
        while at < end, at[0] != 10, at[0] != 13 { at += 1 }
        let text = String(decoding: UnsafeBufferPointer(start: first, count: min(at - first, 1000)), as: UTF8.self)
        if at < end {
            if at[0] == 13, left > 1, at[1] == 10 { at += 2 } else { at += 1 }
        }
        return text
    }

    /// A name; nil if there's none.
    mutating func restOfLine() -> String? {
        skipSpaces()
        let first = at
        while at < end, at[0] != 10, at[0] != 13 { at += 1 }
        let text = String(decoding: UnsafeBufferPointer(start: first, count: min(at - first, 80)), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    mutating func integer() -> Int? {
        let minus = skip(45)
        if !minus { _ = skip(43) }
        var value = 0, digits = 0
        while at < end, at[0] >= 48, at[0] <= 57 {
            if digits < 15 { value = value * 10 + Int(at[0] - 48) }
            digits += 1
            at += 1
        }
        guard digits > 0, digits < 15 else { return nil }
        return minus ? -value : value
    }

    mutating func numberOnAnyLine() -> Double? {
        while at < end, at[0] <= 32 { at += 1 }
        return number()
    }

    /// The next number on this line; nil if there's none. "nan" and "inf" are numbers too: what uses them is left out later.
    mutating func number() -> Double? {
        skipSpaces()
        guard at < end else { return nil }
        let minus = skip(45)
        if !minus { _ = skip(43) }
        guard at < end else { return nil }
        let letter = at[0] | 0x20
        if letter == UInt8(ascii: "n") || letter == UInt8(ascii: "i") {
            _ = wordHere()
            return .nan
        }
        var value: UInt64 = 0
        var digits = 0, power = 0, dot = false
        while at < end {
            let byte = at[0]
            if byte >= 48, byte <= 57 {
                // 18 digits are more than a number here can hold: the rest only counts for its size.
                if value < 100_000_000_000_000_000 {
                    value = value &* 10 &+ UInt64(byte &- 48)
                    if dot { power -= 1 }
                } else if !dot { power += 1 }
                digits += 1
            } else if byte == 46, !dot { dot = true } else { break }
            at += 1
        }
        guard digits > 0 else { return nil }
        if at < end, at[0] | 0x20 == UInt8(ascii: "e") {
            at += 1
            guard let more = integer() else { return nil }
            power += max(-10_000, min(10_000, more))
        }
        if at < end, at[0] > 32 {
            guard at[0] == 35 else { return nil } // 1.#QNAN: how Windows programs write "not a number".
            _ = wordHere()
            return .nan
        }
        var number = Double(value)
        if power != 0, value != 0 {
            // Exact up to 22: one rounding, as it should be.
            number = power < -22 || power > 22 ? number * pow(10, Double(power))
                : power < 0 ? number / Self.tens[-power] : number * Self.tens[power]
        }
        return minus ? -number : number
    }

    private static let tens: UnsafeMutablePointer<Double> = {
        let table = UnsafeMutablePointer<Double>.allocate(capacity: 23)
        var ten = 1.0
        for k in 0...22 { table[k] = ten; ten *= 10 }
        return table
    }()
}

// MARK: - Building a part

/// A list of 32-bit words that grows. (An array does that too, but checks every access, and slowly in a Debug build.)
struct Words: ~Copyable {
    private(set) var base: UnsafeMutablePointer<UInt32>
    var count = 0
    private var room: Int

    init(room: Int) {
        self.room = max(room, 16)
        base = .allocate(capacity: self.room)
    }

    deinit { base.deallocate() }

    mutating func reserve(_ more: Int) {
        guard count + more > room else { return }
        room = max(count + more, room * 2)
        let bigger = UnsafeMutablePointer<UInt32>.allocate(capacity: room)
        memcpy(bigger, base, count * 4)
        base.deallocate()
        base = bigger
    }

    mutating func add(_ word: UInt32) {
        if count == room { reserve(1) }
        base[count] = word
        count += 1
    }
}

/// Collects triangles into a part. Corners that are the same become one point: STL repeats every corner, and only
/// joined points say which triangles are next to each other.
struct MeshBuilder: ~Copyable {
    /// Words per point: x y z, a colour (if there are any), a direction's x y z (if there are any).
    let width: Int
    let hasColors: Bool
    let hasNormals: Bool
    private(set) var triangles = 0
    private(set) var points: Words
    private var indices: Words
    /// The number of the point (from 1) in each slot, 0: free. Always at most half full.
    private var slots: UnsafeMutablePointer<UInt32>
    private var slotCount: Int
    /// Another one each time, so that no file can be made to land all its points in the same slot.
    private let seed = UInt64.random(in: 1 ... .max)
    /// How long to look, in one file, for the best way to cut up complicated outlines: about a second.
    static let effort = 20_000_000

    init(colors: Bool = false, normals: Bool = false, expecting triangles: Int = 1000) {
        hasColors = colors
        hasNormals = normals
        width = 3 + (colors ? 1 : 0) + (normals ? 3 : 0)
        points = Words(room: triangles / 2 * width)
        indices = Words(room: triangles * 3)
        slotCount = 1024
        while slotCount < triangles { slotCount *= 2 }
        slots = Self.empty(slotCount)
    }

    deinit { free(slots) }

    var pointCount: Int { points.count / width }

    /// Three points of `width` words, counter-clockwise. Left out if a corner is nowhere (not a number, or endless).
    mutating func triangle(_ a: UnsafePointer<UInt32>, _ b: UnsafePointer<UInt32>, _ c: UnsafePointer<UInt32>) {
        guard Self.isSomewhere(a), Self.isSomewhere(b), Self.isSomewhere(c) else { return }
        indices.reserve(3)
        indices.add(point(a))
        indices.add(point(b))
        indices.add(point(c))
        triangles += 1
    }

    /// Up to 10^18: beyond that, sizes no longer fit in a Float.
    static func isSomewhere(_ point: UnsafePointer<UInt32>) -> Bool {
        let most: UInt32 = 0x5D5E_0B6B, noSign: UInt32 = 0x7FFF_FFFF
        return point[0] & noSign <= most && point[1] & noSign <= most && point[2] & noSign <= most
    }

    /// The number of this point: a new one, or that of the same point seen before.
    mutating func point(_ row: UnsafePointer<UInt32>) -> UInt32 {
        // -0 is 0.
        let x = row[0] == 0x8000_0000 ? 0 : row[0]
        let y = row[1] == 0x8000_0000 ? 0 : row[1]
        let z = row[2] == 0x8000_0000 ? 0 : row[2]
        var slot = slot(x, y, z)
        while true {
            let there = slots[slot]
            if there == 0 { break }
            let other = points.base + Int(there - 1) * width
            if other[0] == x && other[1] == y && other[2] == z {
                var k = 3
                while k < width, other[k] == row[k] { k += 1 }
                if k == width { return there - 1 }
            }
            slot = (slot + 1) & (slotCount - 1)
        }
        points.reserve(width)
        let new = points.base + points.count
        new[0] = x
        new[1] = y
        new[2] = z
        var k = 3
        while k < width { new[k] = row[k]; k += 1 }
        points.count += width
        let count = pointCount
        slots[slot] = UInt32(count)
        if count * 2 > slotCount { grow() }
        return UInt32(count - 1)
    }

    /// Any outline of three corners or more (rows of `width` words, counter-clockwise), cut into triangles.
    /// Once `effort` is used up it's a fan from the first corner: bays get filled, but nothing is missing.
    mutating func polygon(_ rows: UnsafePointer<UInt32>, corners: Int, effort: inout Int) {
        guard corners > 3 else {
            if corners == 3 { triangle(rows, rows + width, rows + 2 * width) }
            return
        }
        let outline = Outline(rows, width: width, corners: corners)
        if outline.isConvex || effort <= 0 {
            var k = 2
            while k < corners {
                triangle(rows, rows + (k - 1) * width, rows + k * width)
                k += 1
            }
            return
        }
        // Cut off one corner after the other, where nothing of the outline is in the way.
        var next = Array(1...corners), previous = Array(-1..<(corners - 1))
        next[corners - 1] = 0
        previous[0] = corners - 1
        var left = corners, at = 0, tried = 0
        while left >= 3 {
            let before = previous[at], after = next[at]
            effort -= 1
            // Nowhere to cut (the outline crosses itself), or it takes too long: cut anyway.
            if left == 3 || tried >= left || effort <= 0 || outline.canCut(before, at, after, next, &effort) {
                triangle(rows + before * width, rows + at * width, rows + after * width)
                next[before] = after
                previous[after] = before
                left -= 1
                tried = 0
            } else { tried += 1 }
            at = after
        }
    }

    consuming func part(name: String?) -> Model3D.Part {
        let count = pointCount
        let source = points.base, width = width
        var part = Model3D.Part(name: name, positions: Array(unsafeUninitializedCapacity: count) { out, filled in
            Self.copy(source, width, count, to: out.baseAddress)
            filled = count
        }, indices: Array(UnsafeBufferPointer(start: indices.base, count: indices.count)))
        if hasColors {
            part.colors = Array(unsafeUninitializedCapacity: count) { out, filled in
                var k = 0
                while k < count {
                    let color = source[k * width + 3]
                    out[k] = SIMD4(Float(color & 255), Float(color &>> 8 & 255), Float(color &>> 16 & 255), Float(color &>> 24)) / 255
                    k += 1
                }
                filled = count
            }
        }
        if hasNormals {
            var usable = true
            var k = 0
            while k < count, usable { // To unit length. One that says nothing: the scene works them all out.
                let normal = points.base + k * width + width - 3
                let x = Float(bitPattern: normal[0]), y = Float(bitPattern: normal[1]), z = Float(bitPattern: normal[2])
                let length = (x * x + y * y + z * z).squareRoot()
                if length > 1e-6, length < 1e6 {
                    normal[0] = (x / length).bitPattern
                    normal[1] = (y / length).bitPattern
                    normal[2] = (z / length).bitPattern
                } else { usable = false }
                k += 1
            }
            if usable {
                part.normals = Array(unsafeUninitializedCapacity: count) { out, filled in
                    Self.copy(source + width - 3, width, count, to: out.baseAddress)
                    filled = count
                }
            }
        }
        return part
    }

    /// From 0…255 each.
    static func color(_ r: Double, _ g: Double, _ b: Double, _ a: Double) -> UInt32 {
        func byte(_ value: Double) -> UInt32 { value >= 255 ? 255 : value > 0 ? UInt32(value + 0.5) : 0 }
        return byte(r) | byte(g) &<< 8 | byte(b) &<< 16 | byte(a) &<< 24
    }

    private static func copy(_ source: UnsafePointer<UInt32>, _ width: Int, _ count: Int, to out: UnsafeMutablePointer<SIMD3<Float>>?) {
        guard let out else { return }
        let target = UnsafeMutableRawPointer(out).assumingMemoryBound(to: UInt32.self)
        var k = 0
        while k < count {
            let from = source + k * width, to = target + k * 4
            to[0] = from[0]
            to[1] = from[1]
            to[2] = from[2]
            to[3] = 0
            k += 1
        }
    }

    private static func empty(_ count: Int) -> UnsafeMutablePointer<UInt32> {
        calloc(count, 4)!.bindMemory(to: UInt32.self, capacity: count)
    }

    private func slot(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> Int {
        var hash = (seed ^ (UInt64(x) | UInt64(y) &<< 32)) &* 0x9E37_79B9_7F4A_7C15
        hash = (hash ^ (hash &>> 32) ^ UInt64(z)) &* 0xD6E8_FEB8_6659_FD93
        return Int((hash ^ (hash &>> 32)) & UInt64(slotCount - 1))
    }

    private mutating func grow() {
        free(slots)
        slotCount *= 2
        slots = Self.empty(slotCount)
        let count = pointCount
        var k = 0
        while k < count {
            let row = points.base + k * width
            var slot = slot(row[0], row[1], row[2])
            while slots[slot] != 0 { slot = (slot + 1) & (slotCount - 1) }
            k += 1
            slots[slot] = UInt32(k)
        }
    }
}

/// An outline of more than three corners, seen from the side it faces.
private struct Outline {
    private let rows: UnsafePointer<UInt32>
    private let width: Int
    private let corners: Int
    /// Which of x, y and z go right and up.
    private var right = 0, up = 1

    init(_ rows: UnsafePointer<UInt32>, width: Int, corners: Int) {
        self.rows = rows
        self.width = width
        self.corners = corners
        let x0 = value(0, 0), y0 = value(0, 1), z0 = value(0, 2)
        var nx = 0.0, ny = 0.0, nz = 0.0
        var x = 0.0, y = 0.0, z = 0.0
        var k = 1
        while k < corners {
            let x1 = value(k, 0) - x0, y1 = value(k, 1) - y0, z1 = value(k, 2) - z0
            nx += y * z1 - z * y1
            ny += z * x1 - x * z1
            nz += x * y1 - y * x1
            x = x1; y = y1; z = z1
            k += 1
        }
        if abs(nz) >= abs(nx), abs(nz) >= abs(ny) {
            if nz < 0 { right = 1; up = 0 }
        } else if abs(nx) >= abs(ny) {
            right = nx < 0 ? 2 : 1; up = nx < 0 ? 1 : 2
        } else {
            right = ny < 0 ? 0 : 2; up = ny < 0 ? 2 : 0
        }
    }

    private func value(_ corner: Int, _ axis: Int) -> Double { Double(Float(bitPattern: rows[corner * width + axis])) }

    /// More than 0: a, b, c turn left.
    private func turn(_ a: Int, _ b: Int, _ c: Int) -> Double {
        let x = value(a, right), y = value(a, up)
        return (value(b, right) - x) * (value(c, up) - y) - (value(b, up) - y) * (value(c, right) - x)
    }

    /// Never turns right: a fan from the first corner fills it.
    var isConvex: Bool {
        var k = 0
        while k < corners {
            if turn(k, k + 1 < corners ? k + 1 : 0, k + 2 < corners ? k + 2 : k + 2 - corners) < 0 { return false }
            k += 1
        }
        return true
    }

    /// Whether the triangle a, b, c is inside the outline with no other corner in it.
    func canCut(_ a: Int, _ b: Int, _ c: Int, _ next: [Int], _ effort: inout Int) -> Bool {
        guard turn(a, b, c) > 0 else { return false }
        var k = next[c]
        while k != a {
            effort -= 1
            if effort <= 0 { return true }
            if turn(a, b, k) >= 0, turn(b, c, k) >= 0, turn(c, a, k) >= 0, !same(k, a), !same(k, b), !same(k, c) { return false }
            k = next[k]
        }
        return true
    }

    private func same(_ a: Int, _ b: Int) -> Bool { value(a, right) == value(b, right) && value(a, up) == value(b, up) }
}

// MARK: - Facts

/// What a model is, in numbers.
struct ModelFacts: Equatable, Sendable {
    /// In the file's own numbers, along the file's own axes.
    var low: SIMD3<Float>
    var high: SIMD3<Float>
    var triangles: Int
    var parts: Int
    /// In the file's own numbers, cubed; nil when the surface isn't closed.
    var volume: Double?
    /// Every edge is shared by two triangles, one on each side: it can be printed. Bodies that touch along an edge
    /// (four triangles there, two and two) are closed as well.
    var closed: Bool
    var size: SIMD3<Float> { high - low }

    init(_ model: Model3D) {
        low = .zero; high = .zero; triangles = 0; parts = 0; volume = nil; closed = false
        // All parts together: a shell in two colours is two parts, and neither is closed by itself.
        var points = MeshBuilder(expecting: model.parts.reduce(0) { $0 + $1.indices.count / 3 })
        var edges = Words(room: model.parts.reduce(0) { $0 + $1.indices.count / 3 } * 6)
        for part in model.parts {
            let before = edges.count
            Self.collect(part, &points, &edges)
            if edges.count > before { parts += 1 }
        }
        triangles = edges.count / 6
        guard triangles > 0 else { return }
        measure(points)

        let size = self.size, longest = Double(max(size.x, size.y, size.z))
        let farthest = Double(max(abs(low.x), abs(low.y), abs(low.z), abs(high.x), abs(high.y), abs(high.z)))
        // Points this close are the same one: a 100,000th of the size, or as exact as the numbers are far from zero.
        let near = max(longest * 1e-5, farthest * 5e-7)
        guard longest > near, Self.isClosed(edges, points, near) else { return }
        let (inside, surface) = Self.amounts(edges, points)
        // Two sides of a sheet without thickness are closed too, but there's nothing in them.
        guard abs(inside) * 2 > surface * near else { return }
        closed = true
        volume = abs(inside) // Less than 0: all its triangles face inwards, as some programs write them.
    }

    /// Adds the part's triangles as three edges each (from point, to point), its points joined with those before.
    private static func collect(_ part: Model3D.Part, _ points: inout MeshBuilder, _ edges: inout Words) {
        let count = part.positions.count
        let numbers = Words(room: count) // Of each position in `points`, from 1; 0: not seen yet.
        memset(numbers.base, 0, count * 4)
        part.positions.withUnsafeBytes { positions in
            part.indices.withUnsafeBufferPointer { indices in
                guard let corner = indices.baseAddress,
                      let position = positions.baseAddress?.assumingMemoryBound(to: UInt32.self) else { return }
                let end = indices.count / 3 * 3
                var k = 0
                while k < end {
                    let a = Int(corner[k]), b = Int(corner[k + 1]), c = Int(corner[k + 2])
                    k += 3
                    guard a < count, b < count, c < count else { continue }
                    if numbers.base[a] == 0 {
                        guard MeshBuilder.isSomewhere(position + a * 4) else { continue }
                        numbers.base[a] = points.point(position + a * 4) + 1
                    }
                    if numbers.base[b] == 0 {
                        guard MeshBuilder.isSomewhere(position + b * 4) else { continue }
                        numbers.base[b] = points.point(position + b * 4) + 1
                    }
                    if numbers.base[c] == 0 {
                        guard MeshBuilder.isSomewhere(position + c * 4) else { continue }
                        numbers.base[c] = points.point(position + c * 4) + 1
                    }
                    let p = numbers.base[a] - 1, q = numbers.base[b] - 1, r = numbers.base[c] - 1
                    edges.reserve(6)
                    let edge = edges.base + edges.count
                    edge[0] = p; edge[1] = q
                    edge[2] = q; edge[3] = r
                    edge[4] = r; edge[5] = p
                    edges.count += 6
                }
            }
        }
    }

    private mutating func measure(_ points: borrowing MeshBuilder) {
        let base = UnsafeRawPointer(points.points.base).assumingMemoryBound(to: Float.self)
        let end = points.points.count
        var lowX = base[0], lowY = base[1], lowZ = base[2]
        var highX = lowX, highY = lowY, highZ = lowZ
        var k = 3
        while k < end {
            let x = base[k], y = base[k + 1], z = base[k + 2]
            if x < lowX { lowX = x } else if x > highX { highX = x }
            if y < lowY { lowY = y } else if y > highY { highY = y }
            if z < lowZ { lowZ = z } else if z > highZ { highZ = z }
            k += 3
        }
        low = SIMD3(lowX, lowY, lowZ)
        high = SIMD3(highX, highY, highZ)
    }

    private static func isClosed(_ edges: borrowing Words, _ points: borrowing MeshBuilder, _ near: Double) -> Bool {
        var open = unmet(edges, points: points.pointCount)
        if open.count == 0 { return true }
        // Joining points can't open what is closed, so only the edges left over need another look: first with points
        // that are nearly the same taken as one…
        let same = joined(open, points, near)
        guard keepsShape(edges, same) else { return false }
        var k = 0
        while k < open.count {
            open.base[k] = same.base[Int(open.base[k])]
            k += 1
        }
        open = unmet(open, points: points.pointCount)
        if open.count == 0 { return true }
        // …then without triangles that have no area.
        k = 0
        while k < edges.count {
            let a = same.base[Int(edges.base[k])], b = same.base[Int(edges.base[k + 2])], c = same.base[Int(edges.base[k + 4])]
            k += 6
            guard a != .max, b != .max, c != .max, isThin(points, a, b, c, near) else { continue }
            open.add(b); open.add(a)
            open.add(c); open.add(b)
            open.add(a); open.add(c)
        }
        return unmet(open, points: points.pointCount).count == 0
    }

    /// In a very long model of tiny pieces, whole pieces are smaller than "nearly the same": then that says nothing.
    private static func keepsShape(_ edges: borrowing Words, _ same: borrowing Words) -> Bool {
        var gone = 0
        var k = 0
        while k < edges.count {
            let a = same.base[Int(edges.base[k])], b = same.base[Int(edges.base[k + 2])], c = same.base[Int(edges.base[k + 4])]
            if a != .max && (a == b || a == c) || b != .max && b == c { gone += 1 }
            k += 6
        }
        return gone * 100 <= edges.count / 6
    }

    /// The edges with no other edge between the same points in the opposite direction.
    private static func unmet(_ edges: borrowing Words, points: Int) -> Words {
        // Every edge goes to the lower of its two points: `starts` says where that point's edges are in `ends`.
        let starts = Words(room: points + 2)
        memset(starts.base, 0, (points + 2) * 4)
        let from = edges.base, all = edges.count
        var k = 0
        while k < all {
            let a = from[k], b = from[k + 1]
            if a != b { starts.base[Int(a < b ? a : b) + 2] += 1 }
            k += 2
        }
        k = 2
        while k < points + 2 {
            starts.base[k] += starts.base[k - 1]
            k += 1
        }
        let ends = Words(room: all / 2)
        let backwards: UInt32 = 0x8000_0000
        k = 0
        while k < all {
            let a = from[k], b = from[k + 1]
            k += 2
            if a == b { continue }
            let lower = Int(a < b ? a : b) + 1
            ends.base[Int(starts.base[lower])] = a < b ? b : a | backwards
            starts.base[lower] += 1
        }
        // There and back again is 0.
        let balance = UnsafeMutablePointer<Int32>.allocate(capacity: points)
        memset(balance, 0, points * 4)
        defer { balance.deallocate() }
        var open = Words(room: 64)
        var point = 0
        while point < points {
            let first = Int(starts.base[point]), last = Int(starts.base[point + 1])
            k = first
            while k < last {
                let end = ends.base[k]
                balance[Int(end & ~backwards)] += end & backwards == 0 ? 1 : -1
                k += 1
            }
            k = first
            while k < last {
                let end = ends.base[k] & ~backwards
                var count = balance[Int(end)]
                balance[Int(end)] = 0
                while count != 0 {
                    open.add(count > 0 ? UInt32(point) : end)
                    open.add(count > 0 ? end : UInt32(point))
                    count += count > 0 ? -1 : 1
                }
                k += 1
            }
            point += 1
        }
        return open
    }

    /// For each point on these edges, the one to take it for: itself, or one that is nearly at the same place. `.max`
    /// for all others.
    private static func joined(_ edges: borrowing Words, _ points: borrowing MeshBuilder, _ near: Double) -> Words {
        let same = Words(room: points.pointCount)
        memset(same.base, 0xFF, points.pointCount * 4)
        let position = UnsafeRawPointer(points.points.base).assumingMemoryBound(to: Float.self)
        var lowX = Double.infinity, lowY = Double.infinity, lowZ = Double.infinity
        var k = 0
        while k < edges.count {
            let at = position + Int(edges.base[k]) * 3
            lowX = min(lowX, Double(at[0])); lowY = min(lowY, Double(at[1])); lowZ = min(lowZ, Double(at[2]))
            k += 1
        }
        // Space in boxes four times that distance wide: only the boxes within reach need a look.
        let box = near * 4
        var slotCount = 1024
        while slotCount < edges.count * 2 { slotCount *= 2 }
        let slots = UnsafeMutablePointer<UInt32>.allocate(capacity: slotCount) // A point from 1, 0: free.
        memset(slots, 0, slotCount * 4)
        let keys = UnsafeMutablePointer<UInt64>.allocate(capacity: slotCount) // The box that point is in.
        defer { slots.deallocate(); keys.deallocate() }
        let seed = UInt64.random(in: 1 ... .max)
        func slot(_ key: UInt64) -> Int {
            let hash = (key ^ seed) &* 0x9E37_79B9_7F4A_7C15
            return Int((hash ^ (hash &>> 32)) & UInt64(slotCount - 1))
        }
        k = 0
        while k < edges.count {
            let point = Int(edges.base[k])
            k += 1
            if same.base[point] != .max { continue }
            let at = position + point * 3
            let x = Double(at[0]), y = Double(at[1]), z = Double(at[2])
            let toX = UInt64((x - lowX + near) / box), toY = UInt64((y - lowY + near) / box), toZ = UInt64((z - lowZ + near) / box)
            var bx = UInt64(max(0, x - lowX - near) / box)
            while bx <= toX, same.base[point] == .max {
                var by = UInt64(max(0, y - lowY - near) / box)
                while by <= toY, same.base[point] == .max {
                    var bz = UInt64(max(0, z - lowZ - near) / box)
                    while bz <= toZ, same.base[point] == .max {
                        let key = bx | by &<< 21 | bz &<< 42
                        var s = slot(key)
                        while slots[s] != 0 {
                            if keys[s] == key {
                                let other = position + Int(slots[s] - 1) * 3
                                if abs(Double(other[0]) - x) <= near, abs(Double(other[1]) - y) <= near, abs(Double(other[2]) - z) <= near {
                                    same.base[point] = slots[s] - 1
                                    break
                                }
                            }
                            s = (s + 1) & (slotCount - 1)
                        }
                        bz += 1
                    }
                    by += 1
                }
                bx += 1
            }
            if same.base[point] == .max {
                same.base[point] = UInt32(point)
                let key = UInt64((x - lowX) / box) | UInt64((y - lowY) / box) &<< 21 | UInt64((z - lowZ) / box) &<< 42
                var s = slot(key)
                while slots[s] != 0 { s = (s + 1) & (slotCount - 1) }
                slots[s] = UInt32(point + 1)
                keys[s] = key
            }
        }
        return same
    }

    private static func isThin(_ points: borrowing MeshBuilder, _ a: UInt32, _ b: UInt32, _ c: UInt32, _ near: Double) -> Bool {
        let base = UnsafeRawPointer(points.points.base).assumingMemoryBound(to: Float.self)
        func at(_ point: UInt32) -> SIMD3<Double> {
            let p = base + Int(point) * 3
            return SIMD3(Double(p[0]), Double(p[1]), Double(p[2]))
        }
        let u = at(b) - at(a), v = at(c) - at(a), w = at(c) - at(b)
        let longest = max(simd_length(u), simd_length(v), simd_length(w))
        return simd_length(simd_cross(u, v)) <= longest * near
    }

    /// What's inside (less than 0: the triangles face inwards), and the surface. Counted from a corner of the model,
    /// so that nothing is lost for one far from zero.
    private static func amounts(_ edges: borrowing Words, _ points: borrowing MeshBuilder) -> (Double, Double) {
        let position = UnsafeRawPointer(points.points.base).assumingMemoryBound(to: Float.self)
        let x0 = Double(position[0]), y0 = Double(position[1]), z0 = Double(position[2])
        var inside = 0.0, surface = 0.0
        var k = 0
        while k < edges.count {
            let a = position + Int(edges.base[k]) * 3, b = position + Int(edges.base[k + 2]) * 3, c = position + Int(edges.base[k + 4]) * 3
            k += 6
            let ax = Double(a[0]) - x0, ay = Double(a[1]) - y0, az = Double(a[2]) - z0
            let ux = Double(b[0]) - x0 - ax, uy = Double(b[1]) - y0 - ay, uz = Double(b[2]) - z0 - az
            let vx = Double(c[0]) - x0 - ax, vy = Double(c[1]) - y0 - ay, vz = Double(c[2]) - z0 - az
            let nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx
            inside += ax * nx + ay * ny + az * nz
            surface += (nx * nx + ny * ny + nz * nz).squareRoot()
        }
        return (inside / 6, surface / 2)
    }
}
