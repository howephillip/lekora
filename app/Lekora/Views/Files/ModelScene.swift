import Foundation
import ImageIO
import SceneKit
import simd
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// The 3D drawing behind `ModelCanvas` (docs/file-viewer.md): the model's triangles made ready to draw, the camera,
// and the scene. Nothing here needs a screen, so pictures and tests use the same code.

// MARK: - Where the model sits

/// The model in the scene: centred, standing upright, and always about the same size, so a 0.1 mm part and a
/// 20 m house get the same camera, light and precision.
struct ModelSpace: Equatable, Sendable {
    /// The middle of the model, in the file's own numbers.
    var centre: SIMD3<Float>
    /// Scene units per unit of the file. The model's corners are 1 away from its middle.
    var scale: Float
    var up: Model3D.Up

    /// In the scene y is up, and the front looks at +z (for a z-up file that's its -y side, as 3D programs have it).
    func toScene(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let q = (p - centre) * scale
        return up == .z ? SIMD3(q.x, q.z, -q.y) : q
    }

    func toFile(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let q = up == .z ? SIMD3(p.x, -p.z, p.y) : p
        return q / scale + centre
    }
}

// MARK: - Triangles ready to draw

/// A model's triangles with shading worked out: flat faces flat, round ones smooth. Made off the main thread.
struct ModelMesh: @unchecked Sendable {
    /// One look (a colour, or colours per point, or a picture) and the triangles that have it.
    struct Surface {
        /// Position and normal, 6 floats per point.
        var points: Data
        var pointCount: Int
        /// Linear RGBA, 4 floats per point.
        var colors: Data?
        var uvs: Data?
        var indices: Data
        var triangles: Int
        /// sRGB; nil: the viewer's own colour.
        var color: SIMD4<Float>?
        var texture: CGImage?
        /// The surface encloses something, so a cut through it can be drawn as solid material.
        var solid: Bool
    }

    var surfaces: [Surface]
    var space: ModelSpace
    /// The model's box in the scene.
    var low: SIMD3<Float>
    var high: SIMD3<Float>
    /// The outermost points: all of these in sight means all of the model in sight.
    var outline: [SIMD3<Float>]
    var triangles: Int { surfaces.reduce(0) { $0 + $1.triangles } }

    /// Edges sharper than this (degrees) stay sharp.
    static let crease: Float = 30

    /// nil when there is nothing to draw. `small`: for a small picture, where the pictures on it can be small too.
    static func make(_ model: Model3D, small: Bool = false) -> ModelMesh? {
        let parts = model.parts.filter { !$0.indices.isEmpty && !$0.positions.isEmpty }
        var low = SIMD3<Float>(repeating: .infinity), high = SIMD3<Float>(repeating: -.infinity)
        for part in parts { ModelMesher.bounds(part, &low, &high) }
        guard low.x <= high.x else { return nil }
        let half = high / 2 - low / 2
        let radius = (Double(half.x) * Double(half.x) + Double(half.y) * Double(half.y) + Double(half.z) * Double(half.z)).squareRoot()
        guard radius > 1e-30, radius < 1e30 else { return nil }
        let space = ModelSpace(centre: low + half, scale: Float(1 / radius), up: model.up)

        var pieces: [ModelMesher.Piece] = []
        for part in parts {
            if Task.isCancelled { return nil }
            pieces += ModelMesher.pieces(of: part)
        }
        pieces = ModelMesher.joined(pieces)
        let pictures = ModelMesher.Pictures(parts, small: small)
        var surfaces: [Surface] = []
        while let piece = pieces.popLast() {  // each one's memory goes as soon as it's done
            if Task.isCancelled { return nil }
            if let surface = ModelMesher.surface(piece, in: space, texture: pictures.picture(piece.part.texture)) { surfaces.append(surface) }
        }
        surfaces.reverse()
        guard !surfaces.isEmpty else { return nil }
        let a = space.toScene(low), b = space.toScene(high)
        var outline = surfaces.flatMap { ModelMesher.outermost($0.points, count: $0.pointCount, stride: 6) }
        if surfaces.count > 1 {
            let all = outline.flatMap { [$0.x, $0.y, $0.z] }
            outline = all.withUnsafeBytes { ModelMesher.outermost(Data($0), count: all.count / 3, stride: 3) }
        }
        return ModelMesh(surfaces: surfaces, space: space, low: simd_min(a, b), high: simd_max(a, b), outline: outline)
    }

}

/// The heavy loops. Plain numbers and pointers on purpose: this must stay bearable for millions of triangles, also in
/// a build without optimisation (tests and the simulator).
enum ModelMesher {
    /// Grows the box by the points that triangles use. Points that aren't numbers don't count.
    static func bounds(_ part: Model3D.Part, _ low: inout SIMD3<Float>, _ high: inout SIMD3<Float>) {
        let count = part.positions.count, corners = part.indices.count / 3 * 3
        var lx = low.x, ly = low.y, lz = low.z, hx = high.x, hy = high.y, hz = high.z
        part.positions.withUnsafeBytes { raw in
            part.indices.withUnsafeBufferPointer { index in
                guard let p = raw.bindMemory(to: Float.self).baseAddress, let at = index.baseAddress else { return }
                var c = 0
                while c < corners {
                    let i = Int(at[c])
                    c += 1
                    if i >= count { continue }
                    let x = p[i * 4], y = p[i * 4 + 1], z = p[i * 4 + 2]
                    guard x.isFinite, y.isFinite, z.isFinite else { continue }
                    if x < lx { lx = x }
                    if x > hx { hx = x }
                    if y < ly { ly = y }
                    if y > hy { hy = y }
                    if z < lz { lz = z }
                    if z > hz { hz = z }
                }
            }
        }
        low = SIMD3(lx, ly, lz)
        high = SIMD3(hx, hy, hz)
    }

    /// The points that decide whether all of a model is in sight, from any side (of a sample, for big models). Being
    /// furthest out isn't enough: seen from above, a bottle's shoulder is closer than its foot and looks wider. So the
    /// model is looked at from 24 sides, and of each of those outlines every corner that sticks out counts.
    static func outermost(_ data: Data, count: Int, stride: Int) -> [SIMD3<Float>] {
        guard count > 0 else { return [] }
        let slices = 48, ways = 12, most = 40_000
        let sample = min(count, most)
        // Spread out unevenly: every nth point of a round model could all be on the same side of it.
        func index(_ n: Int) -> Int {
            count <= most ? n : min(count - 1, Int((Double(n) * 0.618_033_988_749_895).truncatingRemainder(dividingBy: 1) * Double(count)))
        }
        let turns = (0..<ways).flatMap { k -> [Float] in
            let yaw = Float(k) / Float(ways) * .pi
            return [sin(yaw), cos(yaw)]
        }
        return data.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Float.self).baseAddress!
            var low = Float.infinity, high = -Float.infinity, lowest = 0, highest = 0
            var n = 0
            while n < sample {
                let i = index(n), y = p[i * stride + 1]
                if y < low { low = y; lowest = i }
                if y > high { high = y; highest = i }
                n += 1
            }
            // For each slice of its height and each of the 24 ways: how far out, and which point that is.
            var far = [Float](repeating: -.infinity, count: slices * ways * 2)
            var found = [Int](repeating: -1, count: slices * ways * 2)
            let perSlice = high > low ? (Float(slices) - 0.01) / (high - low) : 0
            turns.withUnsafeBufferPointer { turns in
                far.withUnsafeMutableBufferPointer { far in
                    found.withUnsafeMutableBufferPointer { found in
                        var n = 0
                        while n < sample {
                            let i = index(n), x = p[i * stride], z = p[i * stride + 2]
                            var at = min(slices - 1, Int((p[i * stride + 1] - low) * perSlice)) * ways * 2, k = 0
                            while k < ways {
                                let out = turns[k * 2] * x + turns[k * 2 + 1] * z
                                if out > far[at] { far[at] = out; found[at] = i }
                                if -out > far[at + 1] { far[at + 1] = -out; found[at + 1] = i }
                                at += 2
                                k += 1
                            }
                            n += 1
                        }
                    }
                }
            }
            var kept: Set<Int> = [lowest, highest]
            for way in 0..<ways * 2 {
                let turn = SIMD2(turns[way / 2 * 2], turns[way / 2 * 2 + 1]) * (way % 2 == 0 ? 1 : -1)
                let candidates = [lowest, highest] + (0..<slices).map { found[$0 * ways * 2 + way] }.filter { $0 >= 0 }
                let points = candidates.map { i -> (out: Float, y: Float, i: Int) in
                    (turn.x * p[i * stride] + turn.y * p[i * stride + 2], p[i * stride + 1], i)
                }
                var edge: [(out: Float, y: Float, i: Int)] = []
                for next in points.sorted(by: { ($0.y, $0.out) < ($1.y, $1.out) }) {
                    // What lies inside the line between its neighbours doesn't stick out.
                    while edge.count >= 2 {
                        let a = edge[edge.count - 2], b = edge[edge.count - 1]
                        if (b.out - a.out) * (next.y - a.y) > (next.out - a.out) * (b.y - a.y) { break }
                        edge.removeLast()
                    }
                    edge.append(next)
                }
                kept.formUnion(edge.map(\.i))
            }
            return kept.map { SIMD3(p[$0 * stride], p[$0 * stride + 1], p[$0 * stride + 2]) }
        }
    }

    /// Triangles of one look that belong to closed bodies, or to open ones. Same places in space have the same `weld`.
    struct Piece {
        var part: Model3D.Part
        var weld: [UInt32]
        var places: Int
        var solid: Bool
    }

    /// Gets a part ready: triangles that point at nothing are taken out, bodies that face inwards are turned round, and
    /// closed bodies are told apart from open ones. A file can hold many bodies, and each is judged on its own.
    static func pieces(of part: Model3D.Part) -> [Piece] {
        let sources = part.positions.count, corners = part.indices.count / 3 * 3
        guard sources > 0, corners > 0, sources < Int(UInt32.max), corners < Int(UInt32.max) else { return [] }
        var part = part
        var weld = [UInt32](repeating: 0, count: sources), places = 0
        var index = [UInt32](repeating: .max, count: corners)
        part.positions.withUnsafeBytes { raw in
            guard let p = raw.bindMemory(to: Float.self).baseAddress else { return }
            let bad = UnsafeMutablePointer<Bool>.allocate(capacity: sources)
            defer { bad.deallocate() }
            var i = 0
            while i < sources {
                bad[i] = !(p[i * 4].isFinite && p[i * 4 + 1].isFinite && p[i * 4 + 2].isFinite)
                i += 1
            }
            part.indices.withUnsafeBufferPointer { from in
                index.withUnsafeMutableBufferPointer { index in
                    var t = 0
                    while t < corners {
                        let a = Int(from[t]), b = Int(from[t + 1]), c = Int(from[t + 2])
                        if a < sources, b < sources, c < sources, !bad[a], !bad[b], !bad[c] {
                            index[t] = UInt32(a); index[t + 1] = UInt32(b); index[t + 2] = UInt32(c)
                        }
                        t += 3
                    }
                }
            }
            weld.withUnsafeMutableBufferPointer { places = welded(p, sources, bad, into: $0.baseAddress!) }
        }
        guard places > 0 else { return [] }

        let bodies = Bodies(part.positions, index, weld, places)
        let turned = bodies.insideOut()
        if turned.contains(true) {
            index.withUnsafeMutableBufferPointer { index in
                var t = 0
                while t < corners {
                    if index[t] != .max, turned[Int(bodies.of[Int(weld[Int(index[t])])])] {
                        let b = index[t + 1]
                        index[t + 1] = index[t + 2]
                        index[t + 2] = b
                    }
                    t += 3
                }
            }
            if part.normals.count == sources {
                for i in 0..<sources where turned[Int(bodies.of[Int(weld[i])])] { part.normals[i] = -part.normals[i] }
            }
        }

        // Nearly always all closed, or all open.
        var closed = 0, open = 0
        for body in 0..<bodies.count { if bodies.solid[body] { closed += 1 } else { open += 1 } }
        if closed == 0 || open == 0 {
            part.indices = index
            return [Piece(part: part, weld: weld, places: places, solid: open == 0)]
        }
        var sorted: [Bool: [UInt32]] = [true: [], false: []]
        for t in stride(from: 0, to: corners, by: 3) where index[t] != .max {
            sorted[bodies.solid[Int(bodies.of[Int(weld[Int(index[t])])])]]! += index[t..<t + 3]
        }
        return [true, false].map { solid in
            var piece = part
            piece.indices = sorted[solid]!
            return Piece(part: piece, weld: weld, places: places, solid: solid)
        }
    }

    /// The separate bodies in a part: triangles that hang together.
    private struct Bodies {
        /// Which body a place belongs to.
        private(set) var of: [UInt32]
        private(set) var count = 0
        /// It encloses something, but for a few bad spots.
        private(set) var solid: [Bool] = []
        /// Below 0: its triangles face inwards.
        private var volume: [Double] = []
        private let positions: [SIMD3<Float>]
        private let index: [UInt32]
        private let weld: [UInt32]

        init(_ positions: [SIMD3<Float>], _ index: [UInt32], _ weld: [UInt32], _ places: Int) {
            self.positions = positions
            self.index = index
            self.weld = weld
            of = [UInt32](repeating: 0, count: places)
            let corners = index.count

            index.withUnsafeBufferPointer { index in
                weld.withUnsafeBufferPointer { weld in
                    of.withUnsafeMutableBufferPointer { up in
                        // Every place points to another of its body, in the end to one that points to itself.
                        var i = 0
                        while i < places { up[i] = UInt32(i); i += 1 }
                        func top(_ place: UInt32) -> UInt32 {
                            var at = place
                            while up[Int(at)] != at {
                                up[Int(at)] = up[Int(up[Int(at)])]
                                at = up[Int(at)]
                            }
                            return at
                        }
                        var t = 0
                        while t < corners {
                            if index[t] != .max {
                                let a = top(weld[Int(index[t])]), b = top(weld[Int(index[t + 1])])
                                if a != b { up[Int(max(a, b))] = min(a, b) }
                                let c = top(weld[Int(index[t + 2])]), d = min(a, b)
                                if c != d { up[Int(max(c, d))] = min(c, d) }
                            }
                            t += 3
                        }
                        // Numbered from 0. A place always points to a lower one, so that one has its number already.
                        i = 0
                        while i < places {
                            if up[i] == UInt32(i) { up[i] = UInt32(count); count += 1 } else { up[i] = up[Int(up[i])] }
                            i += 1
                        }
                    }
                }
            }

            // Around a point of a closed surface, every neighbour is once the next and once the previous corner. The sums
            // cancel out to 0 there, and (as good as) never where there's a hole.
            var balance = [UInt64](repeating: 0, count: places)
            volume = [Double](repeating: 0, count: count)
            // Measured from a point of the body itself, not from 0: that can be very far away.
            var first = [Int32](repeating: -1, count: count)
            positions.withUnsafeBytes { raw in
                guard let p = raw.bindMemory(to: Float.self).baseAddress else { return }
                index.withUnsafeBufferPointer { index in weld.withUnsafeBufferPointer { weld in of.withUnsafeBufferPointer { of in
                    balance.withUnsafeMutableBufferPointer { balance in volume.withUnsafeMutableBufferPointer { volume in
                        first.withUnsafeMutableBufferPointer { first in
                            var t = 0
                            while t < corners {
                                if index[t] == .max { t += 3; continue }
                                let ia = Int(index[t]), ib = Int(index[t + 1]), ic = Int(index[t + 2])
                                let a = Int(weld[ia]), b = Int(weld[ib]), c = Int(weld[ic])
                                t += 3
                                if a == b || b == c || a == c { continue }
                                let ha = mixed(a), hb = mixed(b), hc = mixed(c)
                                balance[a] = balance[a] &+ hb &- hc
                                balance[b] = balance[b] &+ hc &- ha
                                balance[c] = balance[c] &+ ha &- hb
                                let body = Int(of[a])
                                if first[body] < 0 { first[body] = Int32(truncatingIfNeeded: ia) & .max }
                                let o = Int(first[body]) * 4
                                let ox = Double(p[o]), oy = Double(p[o + 1]), oz = Double(p[o + 2])
                                let ax = Double(p[ia * 4]) - ox, ay = Double(p[ia * 4 + 1]) - oy, az = Double(p[ia * 4 + 2]) - oz
                                let bx = Double(p[ib * 4]) - ox, by = Double(p[ib * 4 + 1]) - oy, bz = Double(p[ib * 4 + 2]) - oz
                                let cx = Double(p[ic * 4]) - ox, cy = Double(p[ic * 4 + 1]) - oy, cz = Double(p[ic * 4 + 2]) - oz
                                var six = ax * (by * cz - bz * cy)
                                six -= ay * (bx * cz - bz * cx)
                                six += az * (bx * cy - by * cx)
                                volume[body] += six
                            }
                        }
                    } }
                } } }
            }
            var size = [Int32](repeating: 0, count: count), open = [Int32](repeating: 0, count: count)
            for place in 0..<places {
                let body = Int(of[place])
                size[body] += 1
                if balance[place] != 0 { open[body] += 1 }
            }
            // A few bad spots are fine; a real opening has at least about as many points as the surface is wide.
            // (Points that no triangle uses are bodies too, of one point: they're neither here nor there.)
            solid = (0..<count).map { size[$0] < 3 || Double(open[$0]) <= (size[$0] < 500 ? 0 : 0.3 * Double(size[$0]).squareRoot()) }
        }

        /// Which bodies face the wrong way. One in empty space has to face outwards. One inside another is a hollow in it
        /// when they face opposite ways, so it's only turned along with the other.
        func insideOut() -> [Bool] {
            var turned = [Bool](repeating: false, count: count)
            guard (0..<count).contains(where: { solid[$0] && volume[$0] < 0 }) else { return turned }
            let real = (0..<count).filter { solid[$0] && volume[$0] != 0 }
            guard real.count > 1 else { real.forEach { turned[$0] = true }; return turned }

            var low = [SIMD3<Float>](repeating: SIMD3(repeating: .infinity), count: count)
            var high = [SIMD3<Float>](repeating: SIMD3(repeating: -.infinity), count: count)
            var size = [Int](repeating: 0, count: count), spot = [SIMD3<Float>](repeating: .zero, count: count)
            for t in stride(from: 0, to: index.count, by: 3) where index[t] != .max {
                let body = Int(of[Int(weld[Int(index[t])])])
                size[body] += 1
                for k in t..<t + 3 {
                    let p = positions[Int(index[k])]
                    low[body] = simd_min(low[body], p)
                    high[body] = simd_max(high[body], p)
                    spot[body] = p
                }
            }
            func room(_ body: Int) -> Double { let s = SIMD3<Double>(high[body] - low[body]); return s.x * s.y * s.z }
            // From big to small, so what's around a body is decided before it. With very many, only the biggest count.
            let ordered = real.map { ($0, room($0)) }.sorted { $0.1 > $1.1 }.map(\.0)
            let around = Array(ordered.prefix(100))
            var triangles: [Int: [Int]] = [:]
            if around.count > 1 {
                let wanted = Set(around)
                for body in around { triangles[body] = []; triangles[body]!.reserveCapacity(size[body]) }
                for t in stride(from: 0, to: index.count, by: 3) where index[t] != .max {
                    let body = Int(of[Int(weld[Int(index[t])])])
                    if wanted.contains(body) { triangles[body]!.append(t) }
                }
            }
            var effort = 40_000_000
            for (n, body) in ordered.enumerated() {
                var material = 0, nearest: Int?
                for other in around.prefix(n) where all(low[other] .<= low[body]) && all(high[other] .>= high[body]) {
                    // Beyond that much looking, lying within its box has to be enough.
                    effort -= size[other]
                    if effort > 0, !inside(spot[body], triangles[other] ?? []) { continue }
                    material += (volume[other] < 0) == turned[other] ? 1 : -1
                    nearest = other
                }
                turned[body] = material > 0 ? nearest.map { turned[$0] } ?? false : volume[body] < 0
            }
            return turned
        }

        /// Whether a point lies in a closed body: a line from it goes through the surface an odd number of times.
        private func inside(_ point: SIMD3<Float>, _ triangles: [Int]) -> Bool {
            // Along a slanted line, so it doesn't run along the edges of upright and level faces.
            let q = SIMD3<Double>(point), d = SIMD3(0.8121, 0.4377, 0.3859)
            var crossings = 0
            for t in triangles {
                let a = SIMD3<Double>(positions[Int(index[t])]) - q
                let u = SIMD3<Double>(positions[Int(index[t + 1])]) - q - a, v = SIMD3<Double>(positions[Int(index[t + 2])]) - q - a
                let h = simd_cross(d, v), det = simd_dot(u, h)
                if det == 0 { continue }
                let s = -a, x = simd_dot(s, h) / det
                if x < 0 || x >= 1 { continue }
                let k = simd_cross(s, u), y = simd_dot(d, k) / det
                if y < 0 || x + y >= 1 { continue }
                if simd_dot(v, k) / det > 0 { crossings += 1 }
            }
            return crossings % 2 == 1
        }
    }

    /// Files with hundreds of parts: those that look the same are drawn as one. Closed ones stay apart from open ones.
    static func joined(_ pieces: [Piece]) -> [Piece] {
        guard pieces.count > 24 else { return pieces }
        var result: [Piece] = []
        var place: [String: Int] = [:]
        for piece in pieces {
            let part = piece.part, count = part.positions.count
            let colored = part.colors.count == count, shaded = usable(part.normals, count)
            let key = "\(piece.solid) \(colored) \(shaded) \(part.color.map { "\($0)" } ?? "-")"
            guard part.texture == nil else { result.append(piece); continue }
            guard let at = place[key], result[at].part.positions.count + count < Int(Int32.max) else {
                place[key] = result.count
                result.append(piece)
                continue
            }
            let base = UInt32(result[at].part.positions.count), places = UInt32(result[at].places)
            result[at].part.positions += part.positions
            result[at].part.indices += part.indices.map { $0 == .max ? .max : $0 + base }
            if colored { result[at].part.colors += part.colors }
            if shaded { result[at].part.normals += part.normals }
            result[at].weld += piece.weld.map { $0 + places }
            result[at].places += piece.places
        }
        return result
    }

    static func surface(_ piece: Piece, in space: ModelSpace, texture: CGImage?) -> ModelMesh.Surface? {
        let part = piece.part, sources = part.positions.count, triangles = part.indices.count / 3
        guard sources > 0, triangles > 0 else { return nil }
        let corners = triangles * 3
        let work = Workspace()
        let hasColors = part.colors.count == sources
        let texture = part.uvs.count == sources ? texture : nil
        var surface = ModelMesh.Surface(points: Data(), pointCount: 0, indices: Data(), triangles: triangles,
                                        color: part.color, texture: texture, solid: piece.solid)

        part.positions.withUnsafeBytes { rawPositions in
            part.indices.withUnsafeBufferPointer { rawIndex in
                piece.weld.withUnsafeBufferPointer { rawWeld in
                    let p = rawPositions.bindMemory(to: Float.self).baseAddress!
                    let index = rawIndex.baseAddress!, weld = rawWeld.baseAddress!
                    /// Which point of the file each drawn point comes from.
                    let origin: UnsafeMutablePointer<UInt32>
                    if usable(part.normals, sources) {
                        origin = work.make(UInt32.self, sources)
                        let out = UnsafeMutablePointer<Float>.allocate(capacity: sources * 6)
                        part.normals.withUnsafeBytes { rawNormals in
                            let n = rawNormals.bindMemory(to: Float.self).baseAddress!
                            var i = 0
                            while i < sources {
                                origin[i] = UInt32(i)
                                let bad = !(p[i * 4].isFinite && p[i * 4 + 1].isFinite && p[i * 4 + 2].isFinite)
                                place(p + i * 4, space, bad, out + i * 6)
                                turn(n[i * 4], n[i * 4 + 1], n[i * 4 + 2], space.up, out + i * 6 + 3)
                                i += 1
                            }
                        }
                        surface.points = Data(bytesNoCopy: out, count: sources * 24, deallocator: .custom { p, _ in p.deallocate() })
                        surface.pointCount = sources
                        let drawn = UnsafeMutablePointer<UInt32>.allocate(capacity: corners)
                        var c = 0
                        while c < corners {
                            drawn[c] = index[c] == .max ? 0 : index[c]
                            c += 1
                        }
                        surface.indices = Data(bytesNoCopy: drawn, count: corners * 4, deallocator: .custom { p, _ in p.deallocate() })
                    } else {
                        let look = Look(colors: hasColors ? part.colors : nil, uvs: texture == nil ? nil : part.uvs)
                        let shaded = shade(p, index, corners, weld, piece.places, space, look, work)
                        origin = shaded.origin
                        surface.points = shaded.points
                        surface.pointCount = shaded.count
                        surface.indices = shaded.indices
                    }
                    if hasColors { surface.colors = linear(part.colors, origin, surface.pointCount) }
                    if texture != nil { surface.uvs = pick(part.uvs, origin, surface.pointCount) }
                }
            }
        }
        return surface
    }

    // MARK: Pieces

    /// Memory for one surface, given back all at once.
    private final class Workspace {
        private var held: [UnsafeMutableRawPointer] = []
        func make<T>(_ type: T.Type, _ count: Int) -> UnsafeMutablePointer<T> {
            let memory = UnsafeMutablePointer<T>.allocate(capacity: max(count, 1))
            held.append(UnsafeMutableRawPointer(memory))
            return memory
        }
        deinit { held.forEach { $0.deallocate() } }
    }

    /// What else belongs to a point: two corners only share one when these are the same too.
    private struct Look {
        var colors: [SIMD4<Float>]?
        var uvs: [SIMD2<Float>]?
        var plain: Bool { colors == nil && uvs == nil }
        func same(_ a: Int, _ b: Int) -> Bool {
            if let colors, colors[a] != colors[b] { return false }
            if let uvs, uvs[a] != uvs[b] { return false }
            return true
        }
    }

    /// Gives points at the same place the same number. Returns how many places there are.
    private static func welded(_ p: UnsafePointer<Float>, _ count: Int, _ bad: UnsafePointer<Bool>,
                               into weld: UnsafeMutablePointer<UInt32>) -> Int {
        var size = 16
        while size < count * 2 { size *= 2 }
        let table = UnsafeMutablePointer<UInt32>.allocate(capacity: size)
        table.initialize(repeating: .max, count: size)
        let first = UnsafeMutablePointer<UInt32>.allocate(capacity: count)
        defer { table.deallocate(); first.deallocate() }
        let mask = size - 1
        var places = 0, i = 0
        while i < count {
            if bad[i] { weld[i] = 0; i += 1; continue }
            // Adding 0 makes -0 the same as 0.
            let x = (p[i * 4] + 0).bitPattern, y = (p[i * 4 + 1] + 0).bitPattern, z = (p[i * 4 + 2] + 0).bitPattern
            var h = (x &* 73_856_093) ^ (y &* 19_349_663) ^ (z &* 83_492_791)
            h ^= h >> 15
            h = h &* 0x2C1B_3C6D
            h ^= h >> 12
            var slot = Int(h) & mask
            while true {
                let place = table[slot]
                if place == .max {
                    table[slot] = UInt32(places)
                    first[places] = UInt32(i)
                    weld[i] = UInt32(places)
                    places += 1
                    break
                }
                let other = Int(first[Int(place)]) * 4
                if (p[other] + 0).bitPattern == x, (p[other + 1] + 0).bitPattern == y, (p[other + 2] + 0).bitPattern == z {
                    weld[i] = place
                    break
                }
                slot = (slot + 1) & mask
            }
            i += 1
        }
        return places
    }

    private static func mixed(_ v: Int) -> UInt64 {
        var h = UInt64(truncatingIfNeeded: v) &+ 0x9E37_79B9_7F4A_7C15
        h = (h ^ (h >> 30)) &* 0xBF58_476D_1CE4_E5B9
        h = (h ^ (h >> 27)) &* 0x94D0_49BB_1331_11EB
        return h ^ (h >> 31)
    }

    private static func usable(_ normals: [SIMD3<Float>], _ count: Int) -> Bool {
        guard normals.count == count else { return false }
        return normals.withUnsafeBytes { raw in
            let n = raw.bindMemory(to: Float.self).baseAddress!
            var i = 0
            while i < count {
                let l = n[i * 4] * n[i * 4] + n[i * 4 + 1] * n[i * 4 + 1] + n[i * 4 + 2] * n[i * 4 + 2]
                if !(l > 0.25 && l < 4) { return false }
                i += 1
            }
            return true
        }
    }

    /// A point of the file, in the scene.
    private static func place(_ p: UnsafePointer<Float>, _ space: ModelSpace, _ bad: Bool, _ out: UnsafeMutablePointer<Float>) {
        if bad { out[0] = 0; out[1] = 0; out[2] = 0; return }
        let x = (p[0] - space.centre.x) * space.scale
        let y = (p[1] - space.centre.y) * space.scale
        let z = (p[2] - space.centre.z) * space.scale
        out[0] = x
        if space.up == .z { out[1] = z; out[2] = -y } else { out[1] = y; out[2] = z }
    }

    /// A direction of the file, in the scene, 1 long.
    private static func turn(_ x: Float, _ y: Float, _ z: Float, _ up: Model3D.Up, _ out: UnsafeMutablePointer<Float>) {
        let l = (x * x + y * y + z * z).squareRoot()
        if !(l > 1e-20) { out[0] = 0; out[1] = 1; out[2] = 0; return }
        out[0] = x / l
        if up == .z { out[1] = z / l; out[2] = -y / l } else { out[1] = y / l; out[2] = z / l }
    }

    /// Works out the shading. Each corner of a triangle gets the average direction of the faces around it that are
    /// within the crease angle of its own, weighted by their angle there (so how a round side was split into triangles
    /// doesn't show). Corners at one place that come out the same share a point.
    private static func shade(_ p: UnsafePointer<Float>, _ index: UnsafePointer<UInt32>, _ corners: Int,
                              _ weld: UnsafePointer<UInt32>, _ points: Int, _ space: ModelSpace, _ look: Look,
                              _ work: Workspace) -> (points: Data, count: Int, indices: Data, origin: UnsafeMutablePointer<UInt32>) {
        let triangles = corners / 3
        let faces = work.make(Float.self, corners), angles = work.make(Float.self, corners)
        let s = space.scale
        inPieces(triangles) { from, to, _ in
            var t = from
            while t < to {
                let c = t * 3
                t += 1
                faces[c] = 0; faces[c + 1] = 0; faces[c + 2] = 0
                angles[c] = 0; angles[c + 1] = 0; angles[c + 2] = 0
                if index[c] == .max { continue }
                let a = p + Int(index[c]) * 4, b = p + Int(index[c + 1]) * 4, d = p + Int(index[c + 2]) * 4
                // Scaled first, so tiny and huge files keep their precision.
                var ux = (b[0] - a[0]) * s, uy = (b[1] - a[1]) * s, uz = (b[2] - a[2]) * s
                var vx = (d[0] - a[0]) * s, vy = (d[1] - a[1]) * s, vz = (d[2] - a[2]) * s
                var wx = vx - ux, wy = vy - uy, wz = vz - uz
                let ul = (ux * ux + uy * uy + uz * uz).squareRoot()
                let vl = (vx * vx + vy * vy + vz * vz).squareRoot()
                let wl = (wx * wx + wy * wy + wz * wz).squareRoot()
                if ul == 0 || vl == 0 || wl == 0 { continue }
                ux /= ul; uy /= ul; uz /= ul
                vx /= vl; vy /= vl; vz /= vl
                wx /= wl; wy /= wl; wz /= wl
                let nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx
                let nl = (nx * nx + ny * ny + nz * nz).squareRoot()
                if nl < 1e-7 { continue }
                faces[c] = nx / nl; faces[c + 1] = ny / nl; faces[c + 2] = nz / nl
                let atA = acosf(max(-1, min(1, ux * vx + uy * vy + uz * vz)))
                let atB = acosf(max(-1, min(1, -(ux * wx + uy * wy + uz * wz))))
                angles[c] = atA; angles[c + 1] = atB; angles[c + 2] = max(0, Float.pi - atA - atB)
            }
        }

        // The corners at each place, one list after the other.
        let start = work.make(UInt32.self, points + 1)
        start.initialize(repeating: 0, count: points + 1)
        var c = 0
        while c < corners {
            if index[c] != .max { start[Int(weld[Int(index[c])]) + 1] += 1 }
            c += 1
        }
        var i = 0
        while i < points { start[i + 1] += start[i]; i += 1 }
        let used = Int(start[points])
        let around = work.make(UInt32.self, used), next = work.make(UInt32.self, points)
        i = 0
        while i < points { next[i] = start[i]; i += 1 }
        c = 0
        while c < corners {
            if index[c] != .max {
                let place = Int(weld[Int(index[c])])
                around[Int(next[place])] = UInt32(c)
                next[place] += 1
            }
            c += 1
        }

        let limit = cosf(ModelMesh.crease * .pi / 180)
        let out = work.make(Float.self, used * 6)
        let from = work.make(UInt32.self, used)
        let result = UnsafeMutablePointer<UInt32>.allocate(capacity: corners)
        result.initialize(repeating: 0, count: corners)
        let pieces = pieceCount(points)
        let made = work.make(Int.self, pieces)
        let plain = look.plain

        // Each piece writes its points where its corners begin in `around`: there are never more points than corners.
        inPieces(points) { first, last, piece in
            let base = Int(start[first])
            var count = 0, v = first
            var groupSum: [Float] = [], groupRep: [Float] = []
            while v < last {
                let s = Int(start[v]), e = Int(start[v + 1]), mine = count
                v += 1
                let crowded = e - s > 96
                if crowded { groups(faces, angles, around, s, e, limit, &groupRep, &groupSum) }
                var k = s
                while k < e {
                    let corner = Int(around[k]), face = corner / 3 * 3
                    k += 1
                    let fx = faces[face], fy = faces[face + 1], fz = faces[face + 2]
                    var nx: Float = 0, ny: Float = 0, nz: Float = 0
                    if crowded {
                        var best: Float = -2, g = 0
                        while g < groupRep.count {
                            let d = groupRep[g] * fx + groupRep[g + 1] * fy + groupRep[g + 2] * fz
                            if d > best { best = d; nx = groupSum[g]; ny = groupSum[g + 1]; nz = groupSum[g + 2] }
                            g += 3
                        }
                    } else {
                        var j = s
                        while j < e {
                            let other = Int(around[j]), f = other / 3 * 3
                            j += 1
                            let gx = faces[f], gy = faces[f + 1], gz = faces[f + 2]
                            if gx * fx + gy * fy + gz * fz > limit {
                                let w = angles[other]
                                nx += gx * w; ny += gy * w; nz += gz * w
                            }
                        }
                    }
                    let source = Int(index[corner])
                    let slot = out + (base + count) * 6
                    turn(nx, ny, nz, space.up, slot + 3)

                    // The same as one just made here?
                    var same = -1
                    var seen = count - 1
                    while seen >= mine, seen >= count - 24 {
                        let o = out + (base + seen) * 6
                        if o[3] * slot[3] + o[4] * slot[4] + o[5] * slot[5] > 0.9998,
                           plain || look.same(Int(from[base + seen]), source) {
                            same = seen
                            break
                        }
                        seen -= 1
                    }
                    if same < 0 {
                        place(p + source * 4, space, false, slot)
                        from[base + count] = UInt32(source)
                        same = count
                        count += 1
                    }
                    result[corner] = UInt32(same)
                }
            }
            made[piece] = count
        }

        // Put the pieces together.
        var offsets = [Int](repeating: 0, count: pieces), total = 0
        for piece in 0..<pieces {
            offsets[piece] = total
            total += made[piece]
        }
        let packed = UnsafeMutablePointer<Float>.allocate(capacity: max(total, 1) * 6)
        let origin = work.make(UInt32.self, total)
        let starts = offsets
        inPieces(points) { first, last, piece in
            let base = Int(start[first]), end = Int(start[last]), offset = starts[piece]
            memcpy(packed + offset * 6, out + base * 6, made[piece] * 24)
            memcpy(origin + offset, from + base, made[piece] * 4)
            let add = UInt32(offset)
            var k = base
            while k < end { result[Int(around[k])] += add; k += 1 }
        }
        return (Data(bytesNoCopy: packed, count: total * 24, deallocator: .custom { p, _ in p.deallocate() }), total,
                Data(bytesNoCopy: result, count: corners * 4, deallocator: .custom { p, _ in p.deallocate() }), origin)
    }

    /// A point that very many triangles share (the middle of a round lid): sorts them into a few directions instead of
    /// comparing each with each.
    private static func groups(_ faces: UnsafePointer<Float>, _ angles: UnsafePointer<Float>, _ around: UnsafePointer<UInt32>,
                               _ s: Int, _ e: Int, _ limit: Float, _ rep: inout [Float], _ sum: inout [Float]) {
        rep.removeAll(keepingCapacity: true)
        sum.removeAll(keepingCapacity: true)
        var k = s
        while k < e {
            let corner = Int(around[k]), f = corner / 3 * 3
            k += 1
            let x = faces[f], y = faces[f + 1], z = faces[f + 2], w = angles[corner]
            if x == 0, y == 0, z == 0 { continue }
            var g = 0, best = -1
            var close: Float = -2
            while g < rep.count {
                let d = rep[g] * x + rep[g + 1] * y + rep[g + 2] * z
                if d > close { close = d; best = g }
                g += 3
            }
            if best < 0 || (close <= limit && rep.count < 3 * 48) {
                rep += [x, y, z]
                sum += [x * w, y * w, z * w]
            } else {
                sum[best] += x * w; sum[best + 1] += y * w; sum[best + 2] += z * w
            }
        }
    }

    private static func pieceCount(_ count: Int) -> Int {
        count < 4_000 ? 1 : min(ProcessInfo.processInfo.activeProcessorCount * 4, count / 1_000)
    }

    /// Splits `count` things over the processor's cores: from, to, and which piece.
    private static func inPieces(_ count: Int, _ work: (Int, Int, Int) -> Void) {
        let pieces = pieceCount(count)
        if pieces == 1 { work(0, count, 0); return }
        DispatchQueue.concurrentPerform(iterations: pieces) { n in
            work(count * n / pieces, count * (n + 1) / pieces, n)
        }
    }

    /// Colours as light, which is what SceneKit mixes with.
    private static func linear(_ colors: [SIMD4<Float>], _ origin: UnsafePointer<UInt32>, _ count: Int) -> Data {
        var data = Data(count: count * 16)
        data.withUnsafeMutableBytes { raw in
            colors.withUnsafeBytes { rawColors in
                guard let out = raw.bindMemory(to: Float.self).baseAddress,
                      let c = rawColors.bindMemory(to: Float.self).baseAddress else { return }
                var i = 0
                while i < count {
                    let s = Int(origin[i]) * 4
                    out[i * 4] = light(c[s])
                    out[i * 4 + 1] = light(c[s + 1])
                    out[i * 4 + 2] = light(c[s + 2])
                    out[i * 4 + 3] = 1
                    i += 1
                }
            }
        }
        return data
    }

    /// sRGB, as in files and on screen, to light.
    static func light(_ v: Float) -> Float {
        guard v > 0 else { return 0 }
        return v >= 1 ? 1 : (v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4))
    }

    private static func pick(_ uvs: [SIMD2<Float>], _ origin: UnsafePointer<UInt32>, _ count: Int) -> Data {
        var data = Data(count: count * 8)
        data.withUnsafeMutableBytes { raw in
            uvs.withUnsafeBytes { rawUVs in
                guard let out = raw.bindMemory(to: Float.self).baseAddress,
                      let from = rawUVs.bindMemory(to: Float.self).baseAddress else { return }
                var i = 0
                while i < count {
                    let s = Int(origin[i]) * 2
                    out[i * 2] = from[s].isFinite ? from[s] : 0
                    out[i * 2 + 1] = from[s + 1].isFinite ? from[s + 1] : 0
                    i += 1
                }
            }
        }
        return data
    }

    /// The pictures on a model's parts, each made once however many parts share it. Together they stay within what a
    /// phone has room for: the more different ones there are, the smaller each gets.
    final class Pictures {
        private var made: [Data: CGImage] = [:]
        private var broken: Set<Data> = []
        private let side: Int

        init(_ parts: [Model3D.Part], small: Bool) {
            let different = max(1, Set(parts.compactMap(\.texture)).count)
            let room = small ? 1_000_000 : 24_000_000
            side = max(32, min(small ? 256 : 2048, Int(Double(room / different).squareRoot())))
        }

        func picture(_ data: Data?) -> CGImage? {
            guard let data, !broken.contains(data) else { return nil }
            if let known = made[data] { return known }
            guard let new = autoreleasepool(invoking: { ModelMesher.picture(data, side: side) }) else {
                broken.insert(data)
                return nil
            }
            made[data] = new
            return new
        }
    }

    /// The picture on a model, no bigger than `side`. One that claims to be enormous is left out.
    static func picture(_ data: Data, side: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = facts[kCGImagePropertyPixelWidth] as? Int, let height = facts[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 16_384, height <= 16_384, width * height <= 8_192 * 8_192 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(side, max(width, height)),
        ] as CFDictionary)
    }
}

// MARK: - The camera

/// The part of the screen the model is shown in, in points.
struct ModelWindow: Equatable {
    var size: CGSize
    /// Covered by bars and controls: the model is centred in what's left.
    var top: CGFloat = 0
    var left: CGFloat = 0
    var bottom: CGFloat = 0
    var right: CGFloat = 0

    /// Half of the free part.
    var half: SIMD2<Double> {
        SIMD2(max(20, Double(size.width - left - right) / 2), max(20, Double(size.height - top - bottom) / 2))
    }
    /// From the middle of the window to the middle of the free part (x to the right, y up).
    var shift: SIMD2<Double> { SIMD2(Double(left - right) / 2, Double(bottom - top) / 2) }

    /// Part of the way to other covers.
    func mixed(_ other: ModelWindow, _ t: Double) -> ModelWindow {
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * CGFloat(t) }
        return ModelWindow(size: other.size, top: mix(top, other.top), left: mix(left, other.left),
                           bottom: mix(bottom, other.bottom), right: mix(right, other.right))
    }
}

/// Where the camera is: it turns around `target`, always upright. It never comes closer to the model; zooming in is
/// like a longer lens. So it can't end up inside the model, and nothing near it is cut off.
struct ModelOrbit: Equatable {
    /// 0 is the front; to the right is positive.
    var yaw = 0.0
    /// 0 is level, a quarter turn up is from above.
    var pitch = 0.0
    /// Scene units per point on screen, at the target.
    var perPoint = 0.005
    var target = SIMD3<Double>(repeating: 0)

    /// How far away the camera is. The model is 1 from its middle to its corners.
    static let distance = 5.0
    static let near = 1.2, far = 10.0

    init(yaw: Double = 0, pitch: Double = 0, perPoint: Double = 0.005, target: SIMD3<Double> = SIMD3(repeating: 0)) {
        self.yaw = yaw
        self.pitch = pitch
        self.perPoint = perPoint
        self.target = target
    }

    init(_ side: ModelStage.Side) {
        let quarter = Double.pi / 2
        switch side {
        case .corner: (yaw, pitch) = (35 / 180 * Double.pi, 24 / 180 * Double.pi)
        case .front: (yaw, pitch) = (0, 0)
        case .back: (yaw, pitch) = (2 * quarter, 0)
        case .left: (yaw, pitch) = (-quarter, 0)
        case .right: (yaw, pitch) = (quarter, 0)
        case .top: (yaw, pitch) = (0, quarter)
        case .bottom: (yaw, pitch) = (0, -quarter)
        }
    }

    /// Towards the camera, to the right and up on screen.
    var toCamera: SIMD3<Double> { SIMD3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch)) }
    var right: SIMD3<Double> { SIMD3(cos(yaw), 0, -sin(yaw)) }
    var up: SIMD3<Double> { SIMD3(-sin(yaw) * sin(pitch), cos(pitch), -cos(yaw) * sin(pitch)) }

    func eye(_ window: ModelWindow) -> SIMD3<Double> {
        target + toCamera * Self.distance - right * (window.shift.x * perPoint) - up * (window.shift.y * perPoint)
    }

    func transform(_ window: ModelWindow) -> simd_float4x4 {
        func column(_ v: SIMD3<Double>, _ w: Float) -> SIMD4<Float> { SIMD4(Float(v.x), Float(v.y), Float(v.z), w) }
        return simd_float4x4(column(right, 0), column(up, 0), column(toCamera, 0), column(eye(window), 1))
    }

    /// The lens, in degrees from top to bottom.
    func lens(_ window: ModelWindow) -> Double {
        2 * atan(max(1, Double(window.size.height)) / 2 * perPoint / Self.distance) * 180 / Double.pi
    }

    /// Where a point of the scene is on screen.
    func onScreen(_ point: SIMD3<Float>, _ window: ModelWindow) -> CGPoint {
        let from = SIMD3<Double>(point) - eye(window)
        let depth = max(1e-6, -simd_dot(from, toCamera))
        let k = Self.distance / depth / perPoint
        return CGPoint(x: Double(window.size.width) / 2 + simd_dot(from, right) * k,
                       y: Double(window.size.height) / 2 - simd_dot(from, up) * k)
    }

    /// The line of sight through a point on screen.
    func sight(_ point: CGPoint, _ window: ModelWindow) -> (from: SIMD3<Float>, direction: SIMD3<Float>) {
        let x = (Double(point.x) - Double(window.size.width) / 2) * perPoint
        let y = (Double(window.size.height) / 2 - Double(point.y)) * perPoint
        let direction = simd_normalize(right * x + up * y - toCamera * Self.distance)
        return (SIMD3<Float>(eye(window)), SIMD3<Float>(direction))
    }

    /// The closest zoom that shows all these points, with some air around them.
    func fitted(_ points: [SIMD3<Float>], _ window: ModelWindow, air: Double = 0.1) -> Double {
        let half = window.half * (1 - air), shift = window.shift
        var need = 1e-6
        for point in points {
            let p = SIMD3<Double>(point) - target
            let grow = Self.distance / max(0.5, Self.distance - simd_dot(p, toCamera))
            let x = simd_dot(p, right) * grow, y = simd_dot(p, up) * grow
            let sx = shift.x * (grow - 1), sy = shift.y * (grow - 1)
            need = max(need, x / max(1, half.x - sx))
            need = max(need, -x / max(1, half.x + sx))
            need = max(need, y / max(1, half.y - sy))
            need = max(need, -y / max(1, half.y + sy))
        }
        return need
    }

    /// The same, but it still fits when the model is turned around (for the corner view, which people turn from).
    func fittedAround(_ points: [SIMD3<Float>], _ window: ModelWindow) -> Double {
        (0..<24).reduce(0) { most, k in
            var turned = self
            turned.yaw += Double(k) * Double.pi / 12
            return max(most, turned.fitted(points, window))
        }
    }

    // What fingers do, in points on screen.

    mutating func turn(_ points: CGSize, _ window: ModelWindow) {
        // Once across a phone is about half a turn, on an iPad a little more.
        let speed = Double.pi / min(520, max(300, Double(min(window.size.width, window.size.height))))
        yaw -= Double(points.width) * speed
        pitch = min(Double.pi / 2, max(-Double.pi / 2, pitch + Double(points.height) * speed))
    }

    // `grip`: how much bigger than the target the spot under the fingers looks, because it's closer (see `closeness`).

    mutating func move(_ points: CGSize, grip: Double = 1) {
        shiftTarget((right * -Double(points.width) + up * Double(points.height)) * (perPoint / grip))
    }

    func closeness(_ point: SIMD3<Float>) -> Double {
        Self.distance / max(1, Self.distance - simd_dot(SIMD3<Double>(point) - target, toCamera))
    }

    /// Zooms so that what is under `point` stays there.
    mutating func zoom(by factor: Double, at point: CGPoint, _ window: ModelWindow, limits: ClosedRange<Double>, grip: Double = 1) {
        guard factor.isFinite, factor > 0 else { return }
        let before = perPoint
        perPoint = min(limits.upperBound, max(limits.lowerBound, perPoint / factor))
        // From the middle of the window; the camera itself moves with the zoom when bars cover a part (see `eye`).
        let x = (Double(point.x) - Double(window.size.width) / 2) / grip - window.shift.x
        let y = (Double(window.size.height) / 2 - Double(point.y)) / grip - window.shift.y
        shiftTarget((right * x + up * y) * (before - perPoint))
    }

    /// The middle of the view stays on the model, so it can't get lost.
    private mutating func shiftTarget(_ by: SIMD3<Double>) {
        target += by
        let far = simd_length(target)
        if far > 1 { target /= far }
    }

    /// Part of the way to another view: the shorter way round.
    func mixed(_ other: ModelOrbit, _ t: Double) -> ModelOrbit {
        var result = self
        let turn = (other.yaw - yaw).remainder(dividingBy: 2 * Double.pi)
        result.yaw = yaw + turn * t
        result.pitch = pitch + (other.pitch - pitch) * t
        result.perPoint = exp(log(perPoint) + (log(other.perPoint) - log(perPoint)) * t)
        result.target = target + (other.target - target) * t
        return result
    }
}

// MARK: - The scene

/// The model, its light, the plate, the cut and the measuring points. Not tied to a screen or a thread; one owner at a time.
final class ModelScene: @unchecked Sendable {
    /// sRGB colours of everything the file doesn't say.
    struct Colors: Equatable {
        var model = SIMD3<Float>(0.79, 0.80, 0.83)
        var cut = SIMD3<Float>(0.97, 0.67, 0.35)
        var mark = SIMD3<Float>(0.08, 0.47, 0.52)
        var plate = SIMD3<Float>(0.45, 0.47, 0.50)
        var plateStrength: Float = 0.5
        var linesStrength: Float = 0.45
        /// Behind everything, from the middle to the edges; nil: clear.
        var backdrop: Backdrop?
    }

    struct Backdrop: Equatable {
        var middle: SIMD3<Float>
        var edge: SIMD3<Float>
    }

    /// What's in front of this plane is taken away: a point stays when dot(point, normal) <= offset.
    struct Cut: Equatable {
        var normal: SIMD3<Float>
        var offset: Float
        func keeps(_ p: SIMD3<Float>, slack: Float = 0) -> Bool { simd_dot(p, normal) <= offset + slack }
    }

    let mesh: ModelMesh
    let scene = SCNScene()
    let camera = SCNNode()
    /// The length of one square of the plate, in the file's own numbers.
    let plateStep: Double

    private struct Drawn {
        let surface: ModelMesh.Surface
        let node: SCNNode
        let front: SCNMaterial
        let back: SCNMaterial
        let lines: SCNMaterial
        let linesNode: SCNNode
    }
    private var drawn: [Drawn] = []
    private let model = SCNNode()
    private let plate = SCNNode()
    private let marks = SCNNode()
    private let backdrop = SCNNode()
    private var seen: (orbit: ModelOrbit, window: ModelWindow)?

    init(_ mesh: ModelMesh, unit: Model3D.Unit = .unknown) {
        self.mesh = mesh
        let wide = max(mesh.high.x - mesh.low.x, mesh.high.z - mesh.low.z)
        plateStep = Self.step(across: Double(wide / mesh.space.scale), unit)
        scene.rootNode.addChildNode(model)
        scene.rootNode.addChildNode(marks)
        mesh.surfaces.forEach(add)
        addPlate()
        addCamera()
        addBackdrop()
        apply(colors)
        // SceneKit collects changes per thread. This is mostly made away from the main thread: without this, what was set
        // here could arrive after what the main thread sets later, and undo it.
        SCNTransaction.flush()
    }

    // MARK: What can change

    var colors = Colors() { didSet { if colors != oldValue { apply(colors) } } }
    var showsMesh = false { didSet { drawn.forEach { $0.linesNode.isHidden = !showsMesh } } }
    var showsPlate = false { didSet { hidePlateFromBelow() } }
    private(set) var cut: Cut?
    /// Points being measured, in the scene.
    var measured: [SIMD3<Float>] = [] { didSet { if measured != oldValue { drawMarks() } } }

    /// Takes away the side that looks to `normal`: 0 is whole; at 1 a thin slice is left, never nothing.
    func setCut(_ amount: Double, from normal: SIMD3<Float>) {
        guard amount > 0.0005 else { apply(cut: nil); return }
        let a = simd_dot(mesh.low, normal), b = simd_dot(mesh.high, normal)
        let front = max(a, b), back = min(a, b)
        apply(cut: Cut(normal: normal, offset: front - (front - back) * Float(min(1, amount)) * 0.97))
    }

    func show(_ orbit: ModelOrbit, _ window: ModelWindow) {
        seen = (orbit, window)
        camera.simdTransform = orbit.transform(window)
        camera.camera?.fieldOfView = CGFloat(orbit.lens(window))
        hidePlateFromBelow()
        size(marks: orbit, window)
        let height = Float(Double(window.size.height) * orbit.perPoint / ModelOrbit.distance) * Self.backdropDistance
        backdrop.simdScale = SIMD3(height * Float(window.size.width / max(1, window.size.height)), height, 1) * 1.01
    }

    /// From below, the plate would only be in the way.
    private func hidePlateFromBelow() {
        let hidden = !showsPlate || (seen?.orbit.pitch ?? 0) < -0.02
        if plate.isHidden != hidden { plate.isHidden = hidden }
    }

    // MARK: Building

    private func add(_ surface: ModelMesh.Surface) {
        var sources = [
            SCNGeometrySource(data: surface.points, semantic: .vertex, vectorCount: surface.pointCount, usesFloatComponents: true,
                              componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 24),
            SCNGeometrySource(data: surface.points, semantic: .normal, vectorCount: surface.pointCount, usesFloatComponents: true,
                              componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 12, dataStride: 24),
        ]
        let shape = sources
        if let uvs = surface.uvs {
            sources.append(SCNGeometrySource(data: uvs, semantic: .texcoord, vectorCount: surface.pointCount, usesFloatComponents: true,
                                             componentsPerVector: 2, bytesPerComponent: 4, dataOffset: 0, dataStride: 8))
        }
        if let colors = surface.colors {
            sources.append(SCNGeometrySource(data: colors, semantic: .color, vectorCount: surface.pointCount, usesFloatComponents: true,
                                             componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: 16))
        }
        let element = SCNGeometryElement(data: surface.indices, primitiveType: .triangles, primitiveCount: surface.triangles, bytesPerIndex: 4)
        func node(_ sources: [SCNGeometrySource], _ material: SCNMaterial) -> SCNNode {
            let geometry = SCNGeometry(sources: sources, elements: [element])
            geometry.materials = [material]
            let node = SCNNode(geometry: geometry)
            model.addChildNode(node)
            return node
        }

        let front = Self.material(back: false), back = Self.material(back: true)
        let lines = Self.linesMaterial(bothSides: !surface.solid)
        let frontNode = node(sources, front)
        _ = node(sources, back)
        let linesNode = node(shape, lines)
        linesNode.isHidden = true
        linesNode.renderingOrder = 10
        drawn.append(Drawn(surface: surface, node: frontNode, front: front, back: back, lines: lines, linesNode: linesNode))
    }

    private static let cutArguments = """
    #pragma arguments
    float4 cutPlane;
    #pragma varyings
    float cutSide;
    #pragma body
    out.cutSide = dot(_geometry.position.xyz, cutPlane.xyz) - cutPlane.w;

    """

    /// Everything that's lit. The outside and the inside of the surface are drawn separately: the inside is lit like the
    /// outside (files with their triangles the wrong way round look right), or, cut open, it's the solid material.
    private static func material(back: Bool) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .blinn
        m.specular.contents = grey(0.12)
        m.shininess = 0.25
        m.locksAmbientWithDiffuse = true
        m.cullMode = back ? .front : .back
        var modifiers: [SCNShaderModifierEntryPoint: String] = [
            .geometry: cutArguments,
            .surface: """
            #pragma varyings
            float cutSide;
            #pragma body
            if (in.cutSide > 0.0) { discard_fragment(); }
            \(back ? "_surface.normal = -_surface.normal;" : "")
            """,
        ]
        if back {
            modifiers[.fragment] = """
            #pragma arguments
            float4 solidColor;
            #pragma body
            if (solidColor.a > 0.5) { _output.color = float4(solidColor.rgb, 1.0); }
            """
        }
        m.shaderModifiers = modifiers
        m.setValue(SCNVector4(0, 0, 0, 1), forKey: "cutPlane")
        if back { m.setValue(SCNVector4(0, 0, 0, 0), forKey: "solidColor") }
        return m
    }

    /// The triangles' edges, a hair in front of the surface so they don't flicker with it.
    private static func linesMaterial(bothSides: Bool) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.fillMode = .lines
        m.isDoubleSided = bothSides
        m.writesToDepthBuffer = false
        m.shaderModifiers = [
            .geometry: cutArguments + """
            float3 eye = (scn_node.inverseModelViewTransform * float4(0.0, 0.0, 0.0, 1.0)).xyz;
            _geometry.position.xyz += (eye - _geometry.position.xyz) * 0.0006;
            """,
            .fragment: """
            #pragma arguments
            float4 lineColor;
            #pragma varyings
            float cutSide;
            #pragma transparent
            #pragma body
            if (in.cutSide > 0.0) { discard_fragment(); }
            _output.color = float4(lineColor.rgb * lineColor.a, lineColor.a);
            """,
        ]
        m.setValue(SCNVector4(0, 0, 0, 1), forKey: "cutPlane")
        m.setValue(SCNVector4(0, 0, 0, 0.4), forKey: "lineColor")
        return m
    }

    /// 10 mm squares where they fit (that's what 3D printers' plates have), else the nearest round number.
    static func step(across: Double, _ unit: Model3D.Unit) -> Double {
        let usual = unit == .meters ? 0.01 : 10
        guard across > 0, across.isFinite else { return usual }
        if across / usual >= 1.5, across / usual <= 40 { return usual }
        let rough = across / 8, size = pow(10, floor(log10(rough)))
        return [1, 2, 5, 10].map { $0 * size }.first { $0 >= rough * 0.999 } ?? 10 * size
    }

    private func addPlate() {
        let wide = max(mesh.high.x - mesh.low.x, mesh.high.z - mesh.low.z) / 2
        let radius = min(2.2, max(0.55, wide * 2.1))
        // A hair under the model, so its bottom and the plate don't flicker.
        let y = mesh.low.y - 0.003
        let x = (mesh.low.x + mesh.high.x) / 2, z = (mesh.low.z + mesh.high.z) / 2
        let corners = [SIMD3(x - radius, y, z - radius), SIMD3(x + radius, y, z - radius),
                       SIMD3(x + radius, y, z + radius), SIMD3(x - radius, y, z + radius)]
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: corners.map { SCNVector3($0) })],
                                   elements: [SCNGeometryElement(indices: [UInt16(0), 2, 1, 0, 3, 2], primitiveType: .triangles)])
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.isDoubleSided = true
        m.writesToDepthBuffer = false
        m.shaderModifiers = [
            .geometry: """
            #pragma arguments
            float4 plateAt;
            #pragma varyings
            float2 spot;
            #pragma body
            out.spot = _geometry.position.xz - plateAt.xy;
            """,
            .fragment: """
            #pragma arguments
            float4 plateAt;
            float4 plateColor;
            #pragma varyings
            float2 spot;
            #pragma transparent
            #pragma body
            float2 square = in.spot / plateAt.w;
            float2 wide = max(fwidth(square), float2(1e-5));
            float2 near = 1.0 - smoothstep(0.35, 1.35, abs(fract(square - 0.5) - 0.5) / wide);
            near *= 1.0 - smoothstep(0.12, 0.4, wide);
            float2 tenth = square / 10.0;
            float2 wide10 = wide / 10.0;
            float2 near10 = 1.0 - smoothstep(0.6, 1.8, abs(fract(tenth - 0.5) - 0.5) / wide10);
            near10 *= 1.0 - smoothstep(0.12, 0.4, wide10);
            float line = max(0.55 * max(near.x, near.y), max(near10.x, near10.y));
            float away = length(in.spot) / plateAt.z;
            float a = plateColor.a * line * (1.0 - smoothstep(0.25, 1.0, away));
            _output.color = float4(plateColor.rgb * a, a);
            """,
        ]
        m.setValue(SCNVector4(x, z, radius, Float(plateStep) * mesh.space.scale), forKey: "plateAt")
        m.setValue(SCNVector4(0.5, 0.5, 0.5, 0.5), forKey: "plateColor")
        geometry.materials = [m]
        plate.geometry = geometry
        plate.renderingOrder = 5
        plate.isHidden = true
        scene.rootNode.addChildNode(plate)
    }

    private func addCamera() {
        let c = SCNCamera()
        c.zNear = ModelOrbit.near
        c.zFar = ModelOrbit.far
        c.projectionDirection = .vertical
        camera.camera = c
        scene.rootNode.addChildNode(camera)
        // The lights hang on the camera: whichever side you look at is well lit. Directions as seen from it.
        func add(_ type: SCNLight.LightType, _ intensity: CGFloat, _ from: SIMD3<Float>, _ color: SIMD3<Float>) {
            let light = SCNLight()
            light.type = type
            light.intensity = intensity
            light.color = Self.color(color)
            let node = SCNNode()
            node.light = light
            if type == .directional { node.simdOrientation = simd_quatf(from: SIMD3(0, 0, 1), to: simd_normalize(from)) }
            camera.addChildNode(node)
        }
        add(.ambient, 250, SIMD3(0, 1, 0), SIMD3(0.94, 0.96, 1))
        add(.directional, 900, SIMD3(-0.55, 0.75, 0.75), SIMD3(1, 0.99, 0.97))
        add(.directional, 240, SIMD3(0.9, 0.15, 0.4), SIMD3(0.92, 0.95, 1))
        add(.directional, 100, SIMD3(0.1, -0.8, 0.5), SIMD3(1, 1, 1))
    }

    /// The page behind the model belongs to the drawing: thin lines and the model's edges only mix with it properly
    /// in here. The tiny noise keeps the soft shading from showing steps in the dark.
    private func addBackdrop() {
        let geometry = SCNPlane(width: 1, height: 1)
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.writesToDepthBuffer = false
        m.readsFromDepthBuffer = false
        m.shaderModifiers = [.fragment: """
        #pragma arguments
        float4 middleColor;
        float4 edgeColor;
        #pragma body
        float2 at = _surface.diffuseTexcoord - 0.5;
        float2 size = scn_frame.viewportSize.xy;
        float away = saturate(length(at * size) / (0.7 * max(size.x, size.y)));
        float3 c = mix(middleColor.rgb, edgeColor.rgb, away);
        float noise = fract(52.9829189 * fract(dot(in.fragmentPosition.xy, float2(0.06711056, 0.00583715)))) - 0.5;
        c = max(c + noise / 255.0, 0.0);
        _output.color = float4(select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045), 1.0);
        """]
        m.setValue(SCNVector4(1, 1, 1, 1), forKey: "middleColor")
        m.setValue(SCNVector4(1, 1, 1, 1), forKey: "edgeColor")
        geometry.materials = [m]
        backdrop.geometry = geometry
        backdrop.simdPosition = SIMD3(0, 0, -Self.backdropDistance)
        backdrop.renderingOrder = -10
        backdrop.isHidden = true
        camera.addChildNode(backdrop)
    }

    private static let backdropDistance: Float = 9

    // MARK: Changing

    private func apply(_ colors: Colors) {
        let plateColor = Self.light(colors.plate)
        for d in drawn {
            for m in [d.front, d.back] {
                if let texture = d.surface.texture {
                    m.diffuse.contents = texture
                    m.diffuse.wrapS = .repeat
                    m.diffuse.wrapT = .repeat
                    m.diffuse.mipFilter = .linear
                    m.diffuse.maxAnisotropy = 8
                    m.multiply.contents = d.surface.color.map { Self.color(SIMD3($0.x, $0.y, $0.z)) }
                } else if d.surface.colors != nil {
                    m.diffuse.contents = Self.grey(1)
                } else {
                    // Pure black would swallow all light, and with it the shape.
                    let own = d.surface.color.map { SIMD3($0.x, $0.y, $0.z) } ?? colors.model
                    m.diffuse.contents = Self.color(simd_max(own, SIMD3(repeating: 0.14)))
                }
            }
            // Dark lines, light ones on dark parts.
            let own = d.surface.color.map { SIMD3($0.x, $0.y, $0.z) } ?? colors.model
            let dark = d.surface.texture == nil && d.surface.colors == nil && simd_dot(own, SIMD3(0.3, 0.59, 0.11)) < 0.35
            let line: Float = dark ? 0.7 : 0
            d.lines.setValue(SCNVector4(line, line, line, colors.linesStrength), forKey: "lineColor")
        }
        plate.geometry?.firstMaterial?.setValue(SCNVector4(plateColor.x, plateColor.y, plateColor.z, colors.plateStrength), forKey: "plateColor")
        backdrop.isHidden = colors.backdrop == nil
        if let b = colors.backdrop, let m = backdrop.geometry?.firstMaterial {
            m.setValue(SCNVector4(b.middle.x, b.middle.y, b.middle.z, 1), forKey: "middleColor")
            m.setValue(SCNVector4(b.edge.x, b.edge.y, b.edge.z, 1), forKey: "edgeColor")
        }
        apply(cut: cut)
        drawMarks()
    }

    private func apply(cut: Cut?) {
        self.cut = cut
        let plane = cut.map { SCNVector4($0.normal.x, $0.normal.y, $0.normal.z, $0.offset) } ?? SCNVector4(0, 0, 0, 1)
        let color = Self.light(colors.cut)
        for d in drawn {
            for m in [d.front, d.back, d.lines] { m.setValue(plane, forKey: "cutPlane") }
            d.back.setValue(SCNVector4(color.x, color.y, color.z, cut != nil && d.surface.solid ? 1 : 0), forKey: "solidColor")
        }
    }

    // MARK: Measuring

    /// Where a line of sight meets the model, in the scene. What's cut away doesn't count, and where it goes through the
    /// cut into solid material, that's the cut itself. `snap`: a corner of the triangle this close (in the scene) is meant.
    func hit(from: SIMD3<Float>, direction: SIMD3<Float>, snap: Float = 0) -> SIMD3<Float>? {
        struct Hit { var far: Float; var point: SIMD3<Float>; var corners: [SIMD3<Float>]; var leaving: Bool; var solid: Bool }
        let to = from + direction * Float(ModelOrbit.far * 1.5)
        let options: [String: Any] = [SCNHitTestOption.searchMode.rawValue: SCNHitTestSearchMode.all.rawValue,
                                      SCNHitTestOption.backFaceCulling.rawValue: false]
        var hits: [Hit] = []
        for d in drawn {
            for result in d.node.hitTestWithSegment(from: SCNVector3(from), to: SCNVector3(to), options: options) {
                let point = SIMD3<Float>(result.localCoordinates), corners = d.surface.corners(of: result.faceIndex)
                guard corners.count == 3, cut?.keeps(point) ?? true else { continue }
                let out = simd_cross(corners[1] - corners[0], corners[2] - corners[0])
                hits.append(Hit(far: simd_dot(point - from, direction), point: point, corners: corners,
                                leaving: simd_dot(out, direction) > 0, solid: d.surface.solid))
            }
        }
        guard let first = hits.min(by: { $0.far < $1.far }) else { return nil }
        if let cut, first.solid, first.leaving {
            // It leaves the material without having gone in: it went in through the cut.
            let steep = simd_dot(direction, cut.normal)
            let far = (cut.offset - simd_dot(from, cut.normal)) / steep
            if steep < 0, far > 0, far < first.far { return from + direction * far }
        }
        let corner = first.corners.filter { cut?.keeps($0) ?? true }
            .min { simd_distance($0, first.point) < simd_distance($1, first.point) }
        if let corner, simd_distance(corner, first.point) < snap { return corner }
        return first.point
    }

    private func drawMarks() {
        marks.childNodes.forEach { $0.removeFromParentNode() }
        func add(_ name: String, _ geometry: SCNGeometry, _ color: SIMD3<Float>, _ order: Int) {
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.diffuse.contents = Self.color(color)
            // Always in sight, also where the line goes through the model.
            m.readsFromDepthBuffer = false
            m.writesToDepthBuffer = false
            geometry.materials = [m]
            let node = SCNNode(geometry: geometry)
            node.name = name
            node.renderingOrder = order
            marks.addChildNode(node)
        }
        let white = SIMD3<Float>(repeating: 1)
        if measured.count == 2 {
            add("casing", SCNCylinder(radius: 1, height: 1), white, 20)
            add("line", SCNCylinder(radius: 1, height: 1), colors.mark, 21)
        }
        for i in measured.indices {
            add("ring\(i)", SCNSphere(radius: 1), white, 22)
            add("dot\(i)", SCNSphere(radius: 1), colors.mark, 23)
        }
        if let seen { size(marks: seen.orbit, seen.window) }
    }

    /// The same size on screen at any zoom: sizes in points.
    private func size(marks orbit: ModelOrbit, _ window: ModelWindow) {
        guard !measured.isEmpty else { return }
        let eye = orbit.eye(window), toward = orbit.toCamera
        func point(_ p: SIMD3<Float>) -> Float {
            Float(orbit.perPoint * simd_dot(eye - SIMD3<Double>(p), toward) / ModelOrbit.distance)
        }
        for node in marks.childNodes {
            guard let name = node.name else { continue }
            if let i = Int(name.suffix(1)), i < measured.count {
                node.simdPosition = measured[i]
                node.simdScale = SIMD3(repeating: point(measured[i]) * (name.hasPrefix("ring") ? 7 : 5))
            } else if measured.count == 2 {
                let along = measured[1] - measured[0], length = simd_length(along)
                node.isHidden = length < 1e-6
                if node.isHidden { continue }
                let middle = (measured[0] + measured[1]) / 2
                node.simdPosition = middle
                node.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: along / length)
                let thick = point(middle) * (name == "casing" ? 2.25 : 1.25)
                node.simdScale = SIMD3(thick, length, thick)
            }
        }
    }

    // MARK: Colours

    #if canImport(UIKit)
    typealias NativeColor = UIColor
    #else
    typealias NativeColor = NSColor
    #endif

    static func color(_ c: SIMD3<Float>) -> NativeColor {
        #if canImport(UIKit)
        return UIColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1)
        #else
        return NSColor(srgbRed: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1)
        #endif
    }

    private static func grey(_ v: Float) -> NativeColor { color(SIMD3(repeating: v)) }

    static func light(_ c: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(ModelMesher.light(c.x), ModelMesher.light(c.y), ModelMesher.light(c.z))
    }
}

// MARK: - A copy for the iPhone's own AR view

/// The model as a scene in metres, standing on the floor, for a .usdz file.
enum ModelCopy {
    static func scene(of mesh: ModelMesh, metersPerUnit: Double) -> SCNScene {
        let scene = SCNScene()
        let size = Float(metersPerUnit / Double(mesh.space.scale))
        // On the floor, in the middle of where it's put.
        let foot = SIMD3((mesh.low.x + mesh.high.x) / 2, mesh.low.y, (mesh.low.z + mesh.high.z) / 2)
        var shared: [Looks: SCNMaterial] = [:]
        for surface in mesh.surfaces {
            let node: SCNNode
            let looks = Looks(texture: surface.texture.map(ObjectIdentifier.init), color: surface.color,
                              chart: surface.texture == nil && surface.colors != nil)
            let known = shared[looks], material = known ?? SCNMaterial()
            shared[looks] = material
            material.lightingModel = .physicallyBased
            material.roughness.contents = NSNumber(value: 0.55)
            material.metalness.contents = NSNumber(value: 0)
            material.isDoubleSided = true
            if let texture = surface.texture {
                node = SCNNode(geometry: shape(surface, foot, size))
                if known == nil { material.diffuse.contents = surface.color.flatMap { tinted(texture, $0) } ?? texture }
                material.diffuse.wrapS = .repeat
                material.diffuse.wrapT = .repeat
            } else if let colors = surface.colors {
                node = SCNNode(geometry: chartShape(surface, colors, foot, size))
                if known == nil { material.diffuse.contents = chart() }
            } else {
                node = SCNNode(geometry: shape(surface, foot, size))
                // SceneKit writes these numbers as they are, and the file format wants them as light. (Pictures are fine.)
                let color = surface.color.map { SIMD3($0.x, $0.y, $0.z) } ?? ModelScene.Colors().model
                material.diffuse.contents = ModelScene.color(ModelScene.light(color))
            }
            node.geometry?.materials = [material]
            scene.rootNode.addChildNode(node)
        }
        SCNTransaction.flush()
        return scene
    }

    /// Parts that look the same share one material, so a picture is in the file once.
    private struct Looks: Hashable {
        var texture: ObjectIdentifier?
        var color: SIMD4<Float>?
        var chart: Bool
    }

    private static func shape(_ surface: ModelMesh.Surface, _ foot: SIMD3<Float>, _ size: Float) -> SCNGeometry {
        let numbers = surface.pointCount * 6
        var points = surface.points
        points.withUnsafeMutableBytes { raw in
            guard let p = raw.bindMemory(to: Float.self).baseAddress else { return }
            var i = 0
            while i < numbers {
                p[i] = (p[i] - foot.x) * size
                p[i + 1] = (p[i + 1] - foot.y) * size
                p[i + 2] = (p[i + 2] - foot.z) * size
                i += 6
            }
        }
        return geometry(points, surface.pointCount, surface.uvs, surface.indices, surface.triangles)
    }

    /// AR files can't have a colour per point. So every triangle gets its own colour from a chart of all colours.
    private static func chartShape(_ surface: ModelMesh.Surface, _ colors: Data, _ foot: SIMD3<Float>, _ size: Float) -> SCNGeometry {
        let corners = surface.triangles * 3
        let points = UnsafeMutablePointer<Float>.allocate(capacity: corners * 6)
        let uvs = UnsafeMutablePointer<Float>.allocate(capacity: corners * 2)
        let indices = UnsafeMutablePointer<UInt32>.allocate(capacity: corners)
        surface.points.withUnsafeBytes { rawPoints in
            colors.withUnsafeBytes { rawColors in
                surface.indices.withUnsafeBytes { rawIndices in
                    let p = rawPoints.bindMemory(to: Float.self), c = rawColors.bindMemory(to: Float.self)
                    let at = rawIndices.bindMemory(to: UInt32.self)
                    var t = 0
                    while t < corners {
                        var r: Float = 0, g: Float = 0, b: Float = 0
                        for k in t..<t + 3 {
                            let from = Int(at[k])
                            r += c[from * 4]; g += c[from * 4 + 1]; b += c[from * 4 + 2]
                            points[k * 6] = (p[from * 6] - foot.x) * size
                            points[k * 6 + 1] = (p[from * 6 + 1] - foot.y) * size
                            points[k * 6 + 2] = (p[from * 6 + 2] - foot.z) * size
                            points[k * 6 + 3] = p[from * 6 + 3]
                            points[k * 6 + 4] = p[from * 6 + 4]
                            points[k * 6 + 5] = p[from * 6 + 5]
                            indices[k] = UInt32(k)
                        }
                        let spot = chartSpot(r / 3, g / 3, b / 3)
                        for k in t..<t + 3 { uvs[k * 2] = spot.x; uvs[k * 2 + 1] = spot.y }
                        t += 3
                    }
                }
            }
        }
        func data(_ memory: UnsafeMutableRawPointer, _ bytes: Int) -> Data {
            Data(bytesNoCopy: memory, count: bytes, deallocator: .custom { p, _ in p.deallocate() })
        }
        return geometry(data(points, corners * 24), corners, data(uvs, corners * 8), data(indices, corners * 4), surface.triangles)
    }

    private static func geometry(_ points: Data, _ count: Int, _ uvs: Data?, _ indices: Data, _ triangles: Int) -> SCNGeometry {
        var sources = [
            SCNGeometrySource(data: points, semantic: .vertex, vectorCount: count, usesFloatComponents: true,
                              componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 24),
            SCNGeometrySource(data: points, semantic: .normal, vectorCount: count, usesFloatComponents: true,
                              componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 12, dataStride: 24),
        ]
        if let uvs {
            sources.append(SCNGeometrySource(data: uvs, semantic: .texcoord, vectorCount: count, usesFloatComponents: true,
                                             componentsPerVector: 2, bytesPerComponent: 4, dataOffset: 0, dataStride: 8))
        }
        return SCNGeometry(sources: sources, elements: [
            SCNGeometryElement(data: indices, primitiveType: .triangles, primitiveCount: triangles, bytesPerIndex: 4),
        ])
    }

    // The chart: 32 shades each of red, green and blue, in 8 x 4 squares of 32 x 32, every colour 2 pixels wide.

    private static func chartSpot(_ r: Float, _ g: Float, _ b: Float) -> SIMD2<Float> {
        func shade(_ light: Float) -> Int {
            let v = light <= 0.0031308 ? light * 12.92 : 1.055 * powf(light, 1 / 2.4) - 0.055
            return max(0, min(31, Int((v * 31).rounded())))
        }
        let (r, g, b) = (shade(r), shade(g), shade(b))
        return SIMD2((Float(b % 8 * 32 + r) + 0.5) / 256, (Float(b / 8 * 32 + g) + 0.5) / 128)
    }

    private static func chart() -> CGImage? {
        let width = 512, height = 256
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let at = (y * width + x) * 4, column = x / 2, row = y / 2
                pixels[at] = UInt8(column % 32 * 255 / 31)
                pixels[at + 1] = UInt8(row % 32 * 255 / 31)
                pixels[at + 2] = UInt8((row / 32 * 8 + column / 32) * 255 / 31)
            }
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// A picture times the part's colour.
    private static func tinted(_ image: CGImage, _ color: SIMD4<Float>) -> CGImage? {
        guard min(color.x, color.y, color.z) < 0.999, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let all = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: all)
        context.setBlendMode(.multiply)
        context.setFillColor(ModelScene.color(SIMD3(color.x, color.y, color.z)).cgColor)
        context.fill(all)
        return context.makeImage()
    }
}

extension ModelMesh.Surface {
    /// The three corners of a triangle, in the scene.
    func corners(of triangle: Int) -> [SIMD3<Float>] {
        guard triangle >= 0, triangle < triangles else { return [] }
        return indices.withUnsafeBytes { rawIndices in
            points.withUnsafeBytes { rawPoints in
                let at = rawIndices.bindMemory(to: UInt32.self), p = rawPoints.bindMemory(to: Float.self)
                return (0..<3).map { k in
                    let i = Int(at[triangle * 3 + k]) * 6
                    return SIMD3(p[i], p[i + 1], p[i + 2])
                }
            }
        }
    }
}
