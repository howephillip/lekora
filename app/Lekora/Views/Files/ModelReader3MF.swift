import Foundation
import simd

/// 3MF: a zip with XML in it. One file describes the shapes and what stands where; slicers such as Bambu Studio and
/// PrusaSlicer keep the shapes themselves in more files next to it. Everything comes out in millimetres, z up.
enum ModelReader3MF {
    static func read(_ data: Data) throws -> Model3D {
        let package = Package3MF(zip: try ZipReader(data))
        return Model3D(parts: try package.read(), unit: .millimeters, up: .z)
    }
}

// MARK: - The package

private final class Package3MF {
    private var zip: ZipReader
    private var files: [String: ModelFile3MF] = [:]
    private var parts: [Model3D.Part] = []
    private var triangles = 0
    private var visits = 0
    /// The objects being placed right now, from the outside in: one that is inside itself would never end.
    private var open: Set<String> = []
    private var leftOut = false
    /// For all files together: see `ModelFile3MF.cutLists`.
    private var tagsLeft = ModelFile3MF.mostTags
    private var notes = SlicerNotes()

    init(zip: ZipReader) { self.zip = zip }

    func read() throws -> [Model3D.Part] {
        let main = mainPath()
        readNotes()
        let file = try file(main, marked: notes.marked)
        for item in file.items { try place(item, in: main, by: matrix_identity_float4x4, name: nil, others: false) }
        if parts.isEmpty, leftOut {
            for item in file.items { try place(item, in: main, by: matrix_identity_float4x4, name: nil, others: true) }
        }
        if parts.isEmpty { throw ModelReadError.empty }
        return parts
    }

    /// The package says which file is the model; if it doesn't, it's where everyone puts it.
    private func mainPath() -> String {
        if let list = try? zip.file("_rels/.rels", most: 1_000_000) {
            let reader = StartReader()
            ModelFile3MF.parser(for: list, delegate: reader).parse()
            if let target = reader.target, zip.contains(target) { return target }
        }
        let usual = "3D/3dmodel.model"
        if zip.contains(usual) { return usual }
        return zip.names.first { $0.lowercased().hasSuffix(".model") } ?? usual
    }

    /// Slicers say in a file of their own which shapes are only marks: a hole to come, another setting, no supports here.
    private func readNotes() {
        var most = 5_000_000
        for name in zip.names {
            let plain = name.lowercased()
            // PrusaSlicer and its family; Bambu Studio and OrcaSlicer.
            guard plain.hasPrefix("metadata/"), plain.hasSuffix("_model.config") || plain == "metadata/model_settings.config",
                  let text = try? zip.file(name, most: most) else { continue }
            most -= text.count
            ModelFile3MF.parser(for: text, delegate: notes).parse()
        }
    }

    private func file(_ path: String, marked: [Int: [ClosedRange<Int>]] = [:]) throws -> ModelFile3MF {
        if let file = files[path] { return file }
        guard let text = try zip.file(path) else { throw ZipReader.damaged }
        let file = ModelFile3MF(marked: marked)
        try file.read(text, tagsLeft: &tagsLeft)
        files[path] = file
        return file
    }

    /// Puts an object, and the objects it's made of, where they belong.
    private func place(_ placement: ModelFile3MF.Placement, in path: String, by outer: simd_float4x4, name: String?,
                       others: Bool) throws {
        let path = placement.path ?? path
        guard let object = try file(path).objects[placement.object] else { throw ZipReader.damaged }
        visits += 1
        guard visits <= MeshWork.mostPieces else { throw ModelReadError.tooBig }
        // "Other" is what slicers mark areas with (holes to come, supports to leave out): it isn't part of the thing.
        if object.isOther, !others { leftOut = true; return }
        let key = "\(placement.object) \(path.lowercased())"
        guard !open.contains(key) else { return }
        guard open.count < 64 else { throw ZipReader.damaged }
        open.insert(key)
        defer { open.remove(key) }

        let matrix = outer * placement.matrix
        let name = object.name ?? name
        if var part = object.part {
            triangles += part.indices.count / 3
            guard triangles <= MeshWork.mostTriangles else { throw ModelReadError.tooBig }
            part.name = name
            parts.append(try MeshWork.placed(part, by: matrix))
        }
        for piece in object.pieces {
            // The slicer's notes are about the objects on the plate, in the main file.
            if !others, open.count == 1, placement.path == nil, notes.pieces[placement.object]?.contains(piece.object) == true {
                leftOut = true
                continue
            }
            try place(piece, in: path, by: matrix, name: name, others: others)
        }
    }
}

/// What a slicer wrote about its shapes: which are only marks and not part of the thing.
private final class SlicerNotes: NSObject, XMLParserDelegate {
    /// PrusaSlicer puts everything in one mesh: by object, the triangles (counted from 0) that are marks.
    private(set) var marked: [Int: [ClosedRange<Int>]] = [:]
    /// Bambu Studio and OrcaSlicer make each a piece of its own: by object, the pieces that are marks.
    private(set) var pieces: [Int: Set<Int>] = [:]

    private var object: Int?
    private var volume: ClosedRange<Int>?
    private var isMark = false

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        func number(_ key: String) -> Int? { attributes[key].flatMap { Int($0) } }
        switch element {
        case "object": object = number("id")
        case "volume":
            isMark = false
            volume = nil
            if let first = number("firstid"), let last = number("lastid"), first >= 0, first <= last { volume = first...last }
        case "metadata":
            guard volume != nil, let value = attributes["value"] else { return }
            if attributes["key"] == "volume_type" { isMark = value != "ModelPart" }
            // How it was said before there were types.
            if attributes["key"] == "modifier", value == "1" { isMark = true }
        case "part":
            guard let object, let piece = number("id"), let kind = attributes["subtype"], Self.marks.contains(kind) else { return }
            pieces[object, default: []].insert(piece)
        default: break
        }
    }

    private static let marks: Set<String> = ["modifier_part", "negative_part", "support_blocker", "support_enforcer"]

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        guard element == "volume" else { return }
        if isMark, let object, let volume { marked[object, default: []].append(volume) }
        volume = nil
    }
}

/// `_rels/.rels`: which file in the package is the model.
private final class StartReader: NSObject, XMLParserDelegate {
    private(set) var target: String?

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        guard target == nil, element == "Relationship", attributes["Type"]?.hasSuffix("/3dmodel") == true else { return }
        target = attributes["Target"]
    }
}

// MARK: - One model file

/// One `.model` file. The system's XML parser reads how it's put together. The long lists (points, triangles, colours)
/// are cut out first and read straight from the bytes: a dictionary for every point would take minutes for a big model.
private final class ModelFile3MF: NSObject, XMLParserDelegate {
    struct Placement {
        var object: Int
        var path: String?
        var matrix: simd_float4x4
    }

    struct Object {
        var name: String?
        var isOther = false
        /// In millimetres.
        var part: Model3D.Part?
        var pieces: [Placement] = []
        fileprivate var color: UInt32 = 0
        fileprivate var group: Int?
    }

    private(set) var objects: [Int: Object] = [:]
    /// What stands on the plate; without a plate, every object that isn't part of another.
    private(set) var items: [Placement] = []

    private var order: [Int] = []
    /// Colours by the id of their group, as 0xRRGGBBAA; 0 is none.
    private var groups: [Int: [UInt32]] = [:]
    private var scale: Double = 1
    private var object: (id: Int, value: Object)?
    private var group: Int?
    private var points: [SIMD3<Float>] = []
    private var corners: [UInt32] = []
    /// One for each corner; empty when the triangles have no colours of their own.
    private var cornerColors: [UInt32] = []
    private var element = ""
    private var placements = 0
    private var failure: Error?

    private var base: UnsafePointer<UInt8>?
    private var lists: [Range<Int>?] = []

    /// Triangles that are only a slicer's marks, by object.
    private let marked: [Int: [ClosedRange<Int>]]

    init(marked: [Int: [ClosedRange<Int>]]) {
        self.marked = marked.mapValues { $0.sorted { $0.lowerBound < $1.lowerBound } }
    }

    /// Never fetches anything: what a file refers to elsewhere stays there.
    static func parser(for text: Data, delegate: XMLParserDelegate) -> XMLParser {
        let parser = XMLParser(data: text)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        return parser
    }

    func read(_ text: Data, tagsLeft: inout Int) throws {
        var text = text
        if text.starts(with: [0xFF, 0xFE]) || text.starts(with: [0xFE, 0xFF]) {
            // The lists are read as UTF-8, and the first line would still say it's UTF-16.
            guard let string = String(data: text, encoding: .utf16) else { throw ZipReader.damaged }
            text = Data(string[(string.range(of: "?>")?.upperBound ?? string.startIndex)...].utf8)
        }
        try text.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { throw ZipReader.damaged }
            let rest = try cutLists(base, count: raw.count, tagsLeft: &tagsLeft)
            self.base = base
            defer { self.base = nil }
            let parser = Self.parser(for: rest, delegate: self)
            let whole = parser.parse()
            if let failure { throw failure }
            guard whole else { throw ZipReader.damaged }
        }
        if items.isEmpty {
            let inside = Set(objects.values.flatMap(\.pieces).filter { $0.path == nil }.map(\.object))
            items = order.filter { !inside.contains($0) }
                .map { Placement(object: $0, path: nil, matrix: matrix_identity_float4x4) }
        }
    }

    // MARK: The long lists

    /// The first three are read by us; the others are of no use here and only slow to walk through.
    private static let listNames: [[UInt8]] = ["vertices", "triangles", "colorgroup", "texture2dgroup", "compositematerials",
                                               "multiproperties", "trianglesets", "beamlattice", "slicestack"].map { Array($0.utf8) }
    private static let mark = "lekora-list"

    /// Counted in quarters: an attribute takes the slow parser about a quarter of what a tag does.
    static let mostTags = 4 * 1_000_000

    /// The text without its long lists; a mark with a number says where each one was. What is left goes through the slow
    /// parser, and a small zip can hold hundreds of megabytes of it: only so many tags, comments and attributes.
    private func cutLists(_ base: UnsafePointer<UInt8>, count: Int, tagsLeft: inout Int) throws -> Data {
        var rest = Data()
        var kept = 0
        var tags = TagScanner(base, count: count)
        while try tags.nextTag() {
            tagsLeft -= 4
            guard tagsLeft > 4 * tags.asides else { throw ModelReadError.tooBig }
            guard !tags.isEnd else { continue }
            guard Self.listNames.contains(where: { tags.isNamed($0) }) else {
                var attributes = 0
                while try tags.nextAttribute() {
                    attributes += 1
                    guard attributes <= 1_000 else { throw ZipReader.damaged }
                }
                tagsLeft -= attributes
                continue
            }
            var closing = Array("</".utf8)
            closing.append(contentsOf: UnsafeBufferPointer(start: tags.tag, count: tags.tagLength))
            while try tags.nextAttribute() {}
            guard !tags.closesItself else { continue }
            let start = tags.at - base
            guard let found = memmem(tags.at, count - start, closing, closing.count) else { throw ZipReader.damaged }
            let end = UnsafePointer(found.assumingMemoryBound(to: UInt8.self)) - base
            rest.append(base + kept, count: start - kept)
            rest.append(contentsOf: "<\(Self.mark) n=\"\(lists.count)\"/>".utf8)
            lists.append(start..<end)
            kept = end
            tags.at = base + end
        }
        tagsLeft -= 4 * tags.asides
        rest.append(base + kept, count: count - kept)
        return rest
    }

    private func readList(_ number: Int?, in owner: String) throws {
        // Each list once: a file that repeats our own mark gets nothing for it.
        guard let number, lists.indices.contains(number), let range = lists[number], let base else { return }
        lists[number] = nil
        let tags = TagScanner(base + range.lowerBound, count: range.count)
        switch owner {
        case "vertices": points = try readPoints(tags)
        case "triangles":
            let marks = object.flatMap { marked[$0.id] } ?? []
            try readTriangles(tags, leavingOut: marks)
            // Nothing but marks: then they are what there is to see.
            if corners.isEmpty, !marks.isEmpty { try readTriangles(tags, leavingOut: []) }
        case "colorgroup": if let group { groups[group] = try readColors(tags) }
        default: break
        }
    }

    private func readPoints(_ list: TagScanner) throws -> [SIMD3<Float>] {
        var tags = list
        let most = min(tags.count(), MeshWork.mostPoints), scale = scale
        return try [SIMD3<Float>](unsafeUninitializedCapacity: most) { to, made in
            guard let out = UnsafeMutableRawPointer(to.baseAddress)?.assumingMemoryBound(to: Float.self) else { return }
            let name = Array("vertex".utf8)
            var count = 0
            while try tags.nextTag() {
                guard !tags.isEnd, tags.isNamed(name) else { continue }
                guard count < most else { throw ModelReadError.tooBig }
                let point = out + 4 * count
                var seen = 0
                while try tags.nextAttribute() {
                    guard tags.keyLength == 1 else { continue }
                    let axis = Int(tags.key.pointee) - 0x78
                    guard axis >= 0, axis < 3 else { continue }
                    let value = Float(try tags.number() * scale)
                    guard value.magnitude <= MeshWork.farthest else { throw ZipReader.damaged }
                    point[axis] = value
                    seen |= 1 << axis
                }
                guard seen == 7 else { throw ZipReader.damaged }
                point[3] = 0
                count += 1
            }
            made = count
        }
    }

    private func readTriangles(_ list: TagScanner, leavingOut marks: [ClosedRange<Int>]) throws {
        var tags = list
        let most = min(tags.count(), MeshWork.mostTriangles)
        let ownGroup = object?.value.group, ownColor = object?.value.color ?? 0
        let colors = UnsafeMutablePointer<UInt32>.allocate(capacity: 3 * most + 1)
        defer { colors.deallocate() }
        var mixed = false, first: UInt32 = 0, total = 0
        corners = try [UInt32](unsafeUninitializedCapacity: 3 * most) { to, made in
            guard let out = to.baseAddress else { return }
            let name = Array("triangle".utf8)
            var groupID = -1, group: [UInt32] = []
            var count = 0
            // The file's own count, and the marks that are still to come.
            var number = -1, mark = 0
            while try tags.nextTag() {
                guard !tags.isEnd, tags.isNamed(name) else { continue }
                number += 1
                while mark < marks.count, marks[mark].upperBound < number { mark += 1 }
                if mark < marks.count, marks[mark].lowerBound <= number { continue }
                guard count < most else { throw ModelReadError.tooBig }
                let corner = out + 3 * count
                var seen = 0, pid = -1, p1 = -1, p2 = -1, p3 = -1
                while try tags.nextAttribute() {
                    let key = tags.key
                    if tags.keyLength == 2, key[0] == 0x76 { // v1, v2, v3
                        let index = Int(key[1]) - 0x31
                        guard index >= 0, index < 3 else { continue }
                        corner[index] = UInt32(try tags.wholeNumber())
                        seen |= 1 << index
                    } else if tags.keyLength == 2, key[0] == 0x70 { // p1, p2, p3
                        switch key[1] {
                        case 0x31: p1 = try tags.wholeNumber()
                        case 0x32: p2 = try tags.wholeNumber()
                        case 0x33: p3 = try tags.wholeNumber()
                        default: break
                        }
                    } else if tags.keyLength == 3, key[0] == 0x70, key[1] == 0x69, key[2] == 0x64 {
                        pid = try tags.wholeNumber()
                    }
                }
                guard seen == 7 else { throw ZipReader.damaged }
                // A triangle without an area shows nothing and would only leave holes in the sums.
                if corner[0] == corner[1] || corner[1] == corner[2] || corner[0] == corner[2] { continue }

                var a = ownColor, b = ownColor, c = ownColor
                if p1 >= 0 {
                    if pid < 0 { pid = ownGroup ?? 0 }
                    if pid != groupID { groupID = pid; group = groups[pid] ?? [] }
                    if !group.isEmpty {
                        a = p1 < group.count ? group[p1] : 0
                        b = p2 < 0 ? a : p2 < group.count ? group[p2] : 0
                        c = p3 < 0 ? a : p3 < group.count ? group[p3] : 0
                    }
                }
                if count == 0 { first = a }
                if !mixed, a != first || b != first || c != first {
                    mixed = true
                    var at = 0
                    while at < 3 * count { colors[at] = first; at += 1 }
                }
                if mixed { colors[3 * count] = a; colors[3 * count + 1] = b; colors[3 * count + 2] = c }
                count += 1
            }
            made = 3 * count
            total = count
        }
        cornerColors = mixed ? Array(UnsafeBufferPointer(start: colors, count: 3 * total)) : []
        if !mixed, total > 0 { object?.value.color = first }
    }

    private func readColors(_ list: TagScanner) throws -> [UInt32] {
        var tags = list
        var colors: [UInt32] = []
        let name = Array("color".utf8), key = Array("color".utf8)
        while try tags.nextTag() {
            guard !tags.isEnd, tags.isNamed(name) else { continue }
            var color: UInt32 = 0
            while try tags.nextAttribute() {
                if tags.keyLength == key.count, memcmp(tags.key, key, key.count) == 0 {
                    color = Self.color(UnsafeBufferPointer(start: tags.value, count: tags.valueLength))
                }
            }
            colors.append(color)
            guard colors.count <= 3 * MeshWork.mostTriangles else { throw ModelReadError.tooBig }
        }
        return colors
    }

    /// #RRGGBB or #RRGGBBAA; anything else is no colour. One you couldn't see at all counts as solid.
    private static func color(_ text: UnsafeBufferPointer<UInt8>) -> UInt32 {
        guard text.count == 7 || text.count == 9, text[0] == 0x23 else { return 0 }
        var value: UInt32 = 0
        var at = 1
        while at < text.count {
            let letter = text[at]
            switch letter {
            case 0x30...0x39: value = value << 4 | UInt32(letter - 0x30)
            case 0x41...0x46: value = value << 4 | UInt32(letter - 0x37)
            case 0x61...0x66: value = value << 4 | UInt32(letter - 0x57)
            default: return 0
            }
            at += 1
        }
        if text.count == 7 { return value << 8 | 0xFF }
        return value & 0xFF == 0 ? value | 0xFF : value
    }

    // MARK: How it's put together

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        do {
            try start(element, attributes)
        } catch {
            failure = error
            parser.abortParsing()
        }
        self.element = element
    }

    private func start(_ element: String, _ attributes: [String: String]) throws {
        func id(_ key: String) -> Int? { attributes[key].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } }
        switch element {
        case "model": scale = try Self.millimeters(attributes["unit"])
        case "basematerials", "colorgroup":
            group = id("id")
            if let group { groups[group] = [] }
        case "base":
            guard let group else { return }
            var color = attributes["displaycolor"] ?? ""
            groups[group, default: []].append(color.withUTF8(Self.color))
        case "object":
            guard let number = id("id") else { throw ZipReader.damaged }
            var value = Object(name: attributes["name"].flatMap { $0.isEmpty ? nil : $0 }, isOther: attributes["type"] == "other")
            value.group = id("pid")
            if let group = value.group.flatMap({ groups[$0] }), let index = id("pindex"), group.indices.contains(index) {
                value.color = group[index]
            }
            object = (number, value)
            points = []; corners = []; cornerColors = []
        case "component":
            let piece = try placement(id("objectid"), attributes)
            object?.value.pieces.append(piece)
        case "item":
            let item = try placement(id("objectid"), attributes)
            items.append(item)
        case Self.mark: try readList(id("n"), in: self.element)
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        switch element {
        case "mesh":
            do {
                let part = try mesh()
                object?.value.part = part
            } catch {
                failure = error
                parser.abortParsing()
            }
            points = []; corners = []; cornerColors = []
        case "object":
            if let object, objects.updateValue(object.value, forKey: object.id) == nil { order.append(object.id) }
            object = nil
        case "basematerials", "colorgroup": group = nil
        default: break
        }
    }

    private func mesh() throws -> Model3D.Part? {
        guard !corners.isEmpty else { return nil }
        guard MeshWork.highest(corners) < points.count else { throw ZipReader.damaged }
        var part = Model3D.Part(positions: points, indices: corners)
        points = []; corners = []
        if cornerColors.isEmpty {
            if let color = object?.value.color, color != 0 { part.color = MeshWork.color(color) }
        } else {
            part = MeshWork.painted(part, cornerColors)
        }
        return MeshWork.tidied(part)
    }

    private func placement(_ object: Int?, _ attributes: [String: String]) throws -> Placement {
        placements += 1
        guard placements <= MeshWork.mostPieces else { throw ModelReadError.tooBig }
        guard let object else { throw ZipReader.damaged }
        // `path` has a prefix the file chooses itself; most say `p:path`.
        let path = attributes["p:path"] ?? attributes.first { $0.key.hasSuffix(":path") }?.value
        return Placement(object: object, path: path, matrix: try matrix(attributes["transform"]))
    }

    /// Twelve numbers, three for each axis and then the way to go, in the file's own unit.
    private func matrix(_ text: String?) throws -> simd_float4x4 {
        guard let text else { return matrix_identity_float4x4 }
        let numbers = text.split(whereSeparator: \.isWhitespace).compactMap { Double($0) }
        guard numbers.count == 12, numbers.allSatisfy({ $0.magnitude <= Double(MeshWork.farthest) }) else { throw ZipReader.damaged }
        func column(_ at: Int, _ scale: Double, _ last: Float) -> SIMD4<Float> {
            SIMD4(Float(numbers[at] * scale), Float(numbers[at + 1] * scale), Float(numbers[at + 2] * scale), last)
        }
        return simd_float4x4(column(0, 1, 0), column(3, 1, 0), column(6, 1, 0), column(9, scale, 1))
    }

    private static func millimeters(_ unit: String?) throws -> Double {
        switch unit {
        case nil, "millimeter": 1
        case "micron": 0.001
        case "centimeter": 10
        case "meter": 1000
        case "inch": 25.4
        case "foot": 304.8
        default: throw ZipReader.damaged
        }
    }
}

// MARK: - Tags

/// Walks through the tags of an XML text by its bytes, with nothing allocated on the way. Raw pointers on purpose here
/// and in `MeshWork`: a model has millions of these, and arrays and strings are many times slower in a Debug build.
private struct TagScanner {
    var at: UnsafePointer<UInt8>
    private let end: UnsafePointer<UInt8>

    /// The tag's name as written, and without the prefix.
    private(set) var tag: UnsafePointer<UInt8>
    private(set) var tagLength = 0
    private var name: UnsafePointer<UInt8>
    private var nameLength = 0
    /// `</name>`
    private(set) var isEnd = false
    /// `<name/>`; known after the last attribute.
    private(set) var closesItself = false

    private(set) var key: UnsafePointer<UInt8>
    private(set) var keyLength = 0
    private(set) var value: UnsafePointer<UInt8>
    private(set) var valueLength = 0
    /// Comments and the like that were passed over.
    private(set) var asides = 0

    init(_ start: UnsafePointer<UInt8>, count: Int) {
        at = start
        end = start + count
        tag = start; name = start; key = start; value = start
    }

    /// No more tags than this are left.
    func count() -> Int {
        var count = 0, from = at
        while from < end, let found = memchr(from, 0x3C, end - from) {
            count += 1
            from = UnsafePointer(found.assumingMemoryBound(to: UInt8.self)) + 1
        }
        return count
    }

    func isNamed(_ other: [UInt8]) -> Bool {
        nameLength == other.count && memcmp(name, other, nameLength) == 0
    }

    mutating func nextTag() throws -> Bool {
        while at < end, let found = memchr(at, 0x3C, end - at) {
            at = UnsafePointer(found.assumingMemoryBound(to: UInt8.self)) + 1
            guard at < end else { throw ZipReader.damaged }
            if at.pointee == 0x3F || at.pointee == 0x21 { asides += 1 }
            if at.pointee == 0x3F { try skip(past: "?>"); continue }
            if at.pointee == 0x21 {
                if starts(with: "!--") { try skip(past: "-->"); continue }
                if starts(with: "![CDATA[") { try skip(past: "]]>"); continue }
                // A 3MF may not define words of its own (<!DOCTYPE, <!ENTITY): they can be made to grow without end.
                throw ZipReader.damaged
            }
            isEnd = at.pointee == 0x2F
            if isEnd { at += 1 }
            tag = at
            name = at
            while at < end {
                let letter = at.pointee
                if letter <= 0x20 || letter == 0x2F || letter == 0x3E { break }
                at += 1
                if letter == 0x3A { name = at }
            }
            tagLength = at - tag
            nameLength = at - name
            guard at < end, nameLength > 0 else { throw ZipReader.damaged }
            return true
        }
        at = end
        return false
    }

    /// The next attribute of this tag; false (and past the tag) when there are no more.
    mutating func nextAttribute() throws -> Bool {
        closesItself = false
        while at < end {
            let letter = at.pointee
            if letter == 0x3E { at += 1; return false }
            if letter > 0x20 && letter != 0x2F { break }
            closesItself = letter == 0x2F
            at += 1
        }
        key = at
        while at < end, at.pointee > 0x20, at.pointee != 0x3D, at.pointee != 0x3E { at += 1 }
        keyLength = at - key
        while at < end, at.pointee <= 0x20 { at += 1 }
        guard at < end, at.pointee == 0x3D else { throw ZipReader.damaged }
        at += 1
        while at < end, at.pointee <= 0x20 { at += 1 }
        guard at < end, at.pointee == 0x22 || at.pointee == 0x27 else { throw ZipReader.damaged }
        value = at + 1
        guard value < end, let found = memchr(value, Int32(at.pointee), end - value) else { throw ZipReader.damaged }
        at = UnsafePointer(found.assumingMemoryBound(to: UInt8.self))
        valueLength = at - value
        at += 1
        return true
    }

    /// The value as a number. It ends in a quote, so reading it stops there.
    func number() throws -> Double {
        var stop: UnsafeMutablePointer<CChar>?
        let text = UnsafeRawPointer(value).assumingMemoryBound(to: CChar.self)
        let number = strtod(text, &stop)
        guard let stop, UnsafePointer(stop) > text, number.isFinite else { throw ZipReader.damaged }
        let after = UInt8(bitPattern: stop.pointee)
        guard after == 0x22 || after == 0x27 || after <= 0x20 else { throw ZipReader.damaged }
        return number
    }

    /// The value as a whole number that fits 32 bits.
    func wholeNumber() throws -> Int {
        var number = 0, digits = 0, from = value
        let stop = value + valueLength
        while from < stop {
            let letter = from.pointee
            from += 1
            if letter <= 0x20 { continue }
            guard letter >= 0x30, letter <= 0x39, digits < 10 else { throw ZipReader.damaged }
            number = number * 10 + Int(letter) - 0x30
            digits += 1
        }
        guard digits > 0, number <= 0xFFFF_FFFF else { throw ZipReader.damaged }
        return number
    }

    private func starts(with text: StaticString) -> Bool {
        end - at >= text.utf8CodeUnitCount && memcmp(at, text.utf8Start, text.utf8CodeUnitCount) == 0
    }

    private mutating func skip(past text: StaticString) throws {
        guard let found = memmem(at, end - at, text.utf8Start, text.utf8CodeUnitCount) else { throw ZipReader.damaged }
        at = UnsafePointer(found.assumingMemoryBound(to: UInt8.self)) + text.utf8CodeUnitCount
    }
}

// MARK: - Mesh work

/// What 3MF and glTF both need done to a mesh.
enum MeshWork {
    static let mostTriangles = ModelReader.maxTriangles
    static let mostPoints = 3 * mostTriangles
    static let mostPieces = 100_000
    /// Further out than this isn't a thing, it's a broken number (and squares of it wouldn't fit).
    static let farthest: Float = 1e9
    /// For the triangles without a colour in a mesh where others have one.
    static let plain: UInt32 = 0xBFBF_BFFF

    /// 0xRRGGBBAA as Model3D has it.
    static func color(_ value: UInt32) -> SIMD4<Float> {
        SIMD4(Float(value >> 24), Float(value >> 16 & 0xFF), Float(value >> 8 & 0xFF), Float(value & 0xFF)) / 255
    }

    static func highest(_ indices: [UInt32]) -> Int {
        indices.withUnsafeBufferPointer { list in
            guard let from = list.baseAddress else { return -1 }
            var most: UInt32 = 0, at = 0
            let count = list.count
            while at < count { if from[at] > most { most = from[at] }; at += 1 }
            return Int(most)
        }
    }

    /// The part moved, turned and sized by `matrix`. A mirrored one would be inside out, so its triangles turn round.
    static func placed(_ part: Model3D.Part, by matrix: simd_float4x4) throws -> Model3D.Part {
        guard matrix != matrix_identity_float4x4 else { return part }
        var out = part
        let x = matrix.columns.0, y = matrix.columns.1, z = matrix.columns.2, w = matrix.columns.3
        guard let positions = moved(part.positions, SIMD3(x.x, x.y, x.z), SIMD3(y.x, y.y, y.z), SIMD3(z.x, z.y, z.z),
                                    SIMD3(w.x, w.y, w.z), unit: false) else { throw ZipReader.damaged }
        out.positions = positions
        let a = SIMD3(x.x, x.y, x.z), b = SIMD3(y.x, y.y, y.z), c = SIMD3(z.x, z.y, z.z)
        let size = simd_dot(a, simd_cross(b, c))
        let side: Float = size < 0 ? -1 : 1
        if !part.normals.isEmpty {
            // Normals follow the surface, not the points: the inverse transpose, up to a size that is taken out anyway.
            out.normals = moved(part.normals, simd_cross(b, c) * side, simd_cross(c, a) * side, simd_cross(a, b) * side,
                                .zero, unit: true) ?? []
        }
        if size < 0 {
            out.indices.withUnsafeMutableBufferPointer { list in
                guard let index = list.baseAddress else { return }
                var at = 0
                let count = list.count - 2
                while at < count {
                    let second = index[at + 1]
                    index[at + 1] = index[at + 2]
                    index[at + 2] = second
                    at += 3
                }
            }
        }
        return out
    }

    /// Every point through a matrix; `unit`: made one long. Nil if one of them isn't a usable number afterwards.
    static func moved(_ points: [SIMD3<Float>], _ x: SIMD3<Float>, _ y: SIMD3<Float>, _ z: SIMD3<Float>, _ w: SIMD3<Float>,
                      unit: Bool) -> [SIMD3<Float>]? {
        var usable = true
        let out = [SIMD3<Float>](unsafeUninitializedCapacity: points.count) { to, made in
            points.withUnsafeBytes { from in
                guard let a = from.baseAddress?.assumingMemoryBound(to: Float.self),
                      let b = UnsafeMutableRawPointer(to.baseAddress)?.assumingMemoryBound(to: Float.self) else { return }
                let xx = x.x, xy = x.y, xz = x.z, yx = y.x, yy = y.y, yz = y.z
                let zx = z.x, zy = z.y, zz = z.z, wx = w.x, wy = w.y, wz = w.z
                var at = 0, good = true
                let count = 4 * points.count
                while at < count {
                    let px = a[at], py = a[at + 1], pz = a[at + 2]
                    var qx = px * xx + py * yx + pz * zx + wx
                    var qy = px * xy + py * yy + pz * zy + wy
                    var qz = px * xz + py * yz + pz * zz + wz
                    if unit {
                        // By the largest first: the squares of very small or large ones wouldn't fit.
                        var most = qx.magnitude
                        if qy.magnitude > most { most = qy.magnitude }
                        if qz.magnitude > most { most = qz.magnitude }
                        qx /= most; qy /= most; qz /= most
                        let length = (qx * qx + qy * qy + qz * qz).squareRoot()
                        qx /= length; qy /= length; qz /= length
                    }
                    if !(qx.magnitude <= farthest && qy.magnitude <= farthest && qz.magnitude <= farthest) { good = false }
                    b[at] = qx; b[at + 1] = qy; b[at + 2] = qz; b[at + 3] = 0
                    at += 4
                }
                usable = good
            }
            made = points.count
        }
        return usable ? out : nil
    }

    /// Without the points no triangle uses: they would count for the size.
    static func tidied(_ part: Model3D.Part) -> Model3D.Part {
        var out = part
        var places: [UInt32] = []
        let kept = renumbered(&out.indices, of: part.positions.count, places: &places)
        guard kept.count < part.positions.count else { return part }
        kept.withUnsafeBufferPointer { list in
            guard let kept = list.baseAddress else { return }
            out.positions = picked(part.positions, kept, list.count)
            if !part.colors.isEmpty { out.colors = picked(part.colors, kept, list.count) }
        }
        return out
    }

    /// Makes the corners count only the points they use, and returns those points. `places` is room to work in, all zeros
    /// before and after: many small pieces can share one long list of points, and none should have to walk all of it.
    static func renumbered(_ corners: inout [UInt32], of points: Int, places: inout [UInt32]) -> [UInt32] {
        if places.count < points { places = [UInt32](repeating: 0, count: points) }
        return [UInt32](unsafeUninitializedCapacity: min(points, corners.count)) { kept, made in
            corners.withUnsafeMutableBufferPointer { corners in
                places.withUnsafeMutableBufferPointer { places in
                    guard let index = corners.baseAddress, let places = places.baseAddress, let kept = kept.baseAddress else { return }
                    var used = 0, at = 0
                    let count = corners.count
                    while at < count {
                        let point = Int(index[at])
                        // Its new place plus one; 0 while nothing has used it.
                        if places[point] == 0 { kept[used] = UInt32(point); used += 1; places[point] = UInt32(used) }
                        index[at] = places[point] - 1
                        at += 1
                    }
                    at = 0
                    while at < used { places[Int(kept[at])] = 0; at += 1 }
                    made = used
                }
            }
        }
    }

    private static func picked<Value>(_ values: [Value], _ kept: UnsafePointer<UInt32>, _ count: Int) -> [Value] {
        let stride = MemoryLayout<Value>.stride
        return [Value](unsafeUninitializedCapacity: count) { to, made in
            values.withUnsafeBytes { from in
                guard let from = from.baseAddress, let to = UnsafeMutableRawPointer(to.baseAddress) else { return }
                var at = 0
                while at < count { memcpy(to + at * stride, from + Int(kept[at]) * stride, stride); at += 1 }
            }
            made = count
        }
    }

    /// One colour for each corner of each triangle. A point has one colour, so where triangles of different colours meet
    /// it's there once for each of them.
    static func painted(_ part: Model3D.Part, _ colors: [UInt32]) -> Model3D.Part {
        let points = part.positions.count, corners = part.indices.count
        guard colors.count == corners, let color = calloc(points + corners, 4)?.assumingMemoryBound(to: UInt32.self),
              let next = calloc(points + corners, 4)?.assumingMemoryBound(to: UInt32.self),
              let kept = calloc(points + corners, 4)?.assumingMemoryBound(to: UInt32.self) else { return part }
        defer { free(color); free(next); free(kept) }
        var out = part
        var count = 0
        while count < points { kept[count] = UInt32(count); count += 1 }
        out.indices.withUnsafeMutableBufferPointer { list in
            colors.withUnsafeBufferPointer { wanted in
                guard let index = list.baseAddress, let wanted = wanted.baseAddress else { return }
                var corner = 0
                while corner < corners {
                    let want = wanted[corner] == 0 ? plain : wanted[corner]
                    var at = Int(index[corner]), steps = 0
                    while color[at] != want {
                        if color[at] == 0 { color[at] = want; break }
                        let copy = Int(next[at])
                        // A point where very many colours meet: one more copy is cheaper than looking through them all.
                        if copy == 0 || steps == 32 {
                            kept[count] = index[corner]
                            color[count] = want
                            next[count] = UInt32(copy)
                            next[at] = UInt32(count)
                            at = count
                            count += 1
                            break
                        }
                        at = copy
                        steps += 1
                    }
                    index[corner] = UInt32(at)
                    corner += 1
                }
            }
        }
        out.positions = picked(part.positions, kept, count)
        out.colors = [SIMD4<Float>](unsafeUninitializedCapacity: count) { to, made in
            guard let to = UnsafeMutableRawPointer(to.baseAddress)?.assumingMemoryBound(to: Float.self) else { return }
            var at = 0
            while at < count {
                let value = color[at] == 0 ? plain : color[at], out = to + 4 * at
                out[0] = Float(value >> 24) / 255
                out[1] = Float(value >> 16 & 0xFF) / 255
                out[2] = Float(value >> 8 & 0xFF) / 255
                out[3] = Float(value & 0xFF) / 255
                at += 1
            }
            made = count
        }
        return out
    }
}
