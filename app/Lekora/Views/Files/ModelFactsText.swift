import Foundation

/// What a 3D model is, in plain words and numbers people read easily (docs/file-viewer.md). Only what the file says:
/// a file that doesn't give its unit gets "units", never a guess.
enum ModelFactsText {
    /// The unit a length is shown in.
    enum Shown: Equatable {
        case millimeters, centimeters, meters, units

        var short: String {
            switch self {
            case .millimeters: "mm"
            case .centimeters: "cm"
            case .meters: "m"
            case .units: "units"
            }
        }

        func spoken(one: Bool) -> String {
            let name = switch self {
            case .millimeters: "millimeter"
            case .centimeters: "centimeter"
            case .meters: "meter"
            case .units: "unit"
            }
            return one ? name : name + "s"
        }
    }

    // MARK: - Lengths

    /// Millimeters for what's made in them (3D printing) up to a meter, and for small things; then centimeters; meters
    /// from ten meters up, where centimeters become long numbers.
    static func shown(_ length: Double, in unit: Model3D.Unit) -> Shown {
        guard let factor = millimeters(unit) else { return .units }
        let millimeters = abs(length) * factor
        if millimeters < (unit == .millimeters ? 1_000 : 100) { return .millimeters }
        return millimeters < 10_000 ? .centimeters : .meters
    }

    /// "38.2 mm", as measured between two points.
    static func length(_ value: Double, unit: Model3D.Unit) -> String {
        let shown = shown(value, in: unit)
        let text = number(converted(value, from: unit, to: shown))
        return "\(text) \(shown == .units ? shown.spoken(one: text == "1") : shown.short)"
    }

    /// "38.2 millimeters", for VoiceOver.
    static func spokenLength(_ value: Double, unit: Model3D.Unit) -> String {
        let shown = shown(value, in: unit)
        let text = number(converted(value, from: unit, to: shown))
        return "\(text) \(shown.spoken(one: text == "1"))"
    }

    // MARK: - Size

    /// Width, depth and height as the model stands: the file says which of its axes points up.
    static func sides(_ size: SIMD3<Float>, up: Model3D.Up) -> (width: Double, depth: Double, height: Double) {
        let (x, y, z) = (Double(size.x), Double(size.y), Double(size.z))
        return up == .z ? (x, y, z) : (x, z, y)
    }

    /// "54 × 54 × 166 mm": width, depth, height, all in the one unit that suits the longest.
    static func size(_ size: SIMD3<Float>, unit: Model3D.Unit, up: Model3D.Up) -> String {
        let (numbers, shown) = numbers(size, unit: unit, up: up)
        return "\(numbers.joined(separator: " × ")) \(shown.short)"
    }

    /// "54 by 54 by 166 millimeters", for VoiceOver.
    static func spokenSize(_ size: SIMD3<Float>, unit: Model3D.Unit, up: Model3D.Up) -> String {
        let (numbers, shown) = numbers(size, unit: unit, up: up)
        return "\(numbers.joined(separator: " by ")) \(shown.spoken(one: false))"
    }

    /// The same three on their own ("54 mm"), in the same unit as the line under the model.
    static func sideLengths(_ size: SIMD3<Float>, unit: Model3D.Unit, up: Model3D.Up) -> (width: String, depth: String, height: String) {
        let (numbers, shown) = numbers(size, unit: unit, up: up)
        return ("\(numbers[0]) \(shown.short)", "\(numbers[1]) \(shown.short)", "\(numbers[2]) \(shown.short)")
    }

    /// "54 millimeters", for VoiceOver.
    static func spokenSideLengths(_ size: SIMD3<Float>, unit: Model3D.Unit, up: Model3D.Up) -> (width: String, depth: String, height: String) {
        let (numbers, shown) = numbers(size, unit: unit, up: up)
        let all = numbers.map { "\($0) \(shown.spoken(one: $0 == "1"))" }
        return (all[0], all[1], all[2])
    }

    private static func numbers(_ size: SIMD3<Float>, unit: Model3D.Unit, up: Model3D.Up) -> ([String], Shown) {
        let sides = sides(size, up: up)
        let all = [sides.width, sides.depth, sides.height]
        let shown = shown(all.map(abs).max() ?? 0, in: unit)
        return (all.map { number(converted($0, from: unit, to: shown)) }, shown)
    }

    // MARK: - Details

    /// "2,016 triangles".
    static func triangles(_ count: Int) -> String { counted(count, "triangle") }

    /// "3 parts".
    static func parts(_ count: Int) -> String { counted(count, "part") }

    /// "48.3 cm³": how much material fills it. Nil when the file can't say: gaps in the surface, or no unit.
    static func volume(_ facts: ModelFacts, unit: Model3D.Unit) -> String? {
        guard let (value, cubicMeters) = material(facts, unit: unit) else { return nil }
        return "\(number(value)) \(cubicMeters ? "m³" : "cm³")"
    }

    /// "48.3 cubic centimeters", for VoiceOver.
    static func spokenVolume(_ facts: ModelFacts, unit: Model3D.Unit) -> String? {
        guard let (value, cubicMeters) = material(facts, unit: unit) else { return nil }
        let text = number(value)
        return "\(text) cubic \((cubicMeters ? Shown.meters : .centimeters).spoken(one: text == "1"))"
    }

    static func ready(_ facts: ModelFacts) -> String {
        facts.closed ? "Closed: ready to print" : "Has gaps: it may not print well"
    }

    private static func material(_ facts: ModelFacts, unit: Model3D.Unit) -> (value: Double, cubicMeters: Bool)? {
        guard facts.closed, let volume = facts.volume, volume.isFinite, volume != 0,
              let factor = millimeters(unit) else { return nil }
        let cubicCentimeters = abs(volume) * pow(factor / 10, 3)
        // From a cubic meter up, cubic centimeters run to seven figures.
        return cubicCentimeters < 1_000_000 ? (cubicCentimeters, false) : (cubicCentimeters / 1_000_000, true)
    }

    // MARK: - Controls

    /// "40 percent": how far it's cut open, for VoiceOver.
    static func cut(_ amount: Double) -> String {
        guard amount.isFinite else { return "0 percent" }
        return "\(Int((min(max(amount, 0), 1) * 100).rounded())) percent"
    }

    // MARK: - Numbers

    /// As people write them: 54 rather than 54.0, 0.35, 1,204. Finer steps for small numbers, none that don't matter for
    /// large ones.
    static func number(_ value: Double) -> String {
        guard value.isFinite else { return "–" }
        let size = abs(value)
        if size > 0, size < 0.01 {
            // Tiny, but not nothing.
            return plain.precision(.significantDigits(1...2)).format(value)
        }
        let digits = size < 10 ? 2 : size < 1_000 ? 1 : 0
        let step = pow(10, Double(digits))
        let rounded = (value * step).rounded() / step
        return plain.precision(.fractionLength(0...digits)).format(rounded == 0 ? 0 : rounded)  // never "-0"
    }

    /// The app's words are English, so its numbers are too, whatever the phone's region.
    private static let plain = FloatingPointFormatStyle<Double>(locale: Locale(identifier: "en_US"))

    private static func counted(_ count: Int, _ what: String) -> String {
        "\(count.formatted(.number.locale(Locale(identifier: "en_US")))) \(what)\(count == 1 ? "" : "s")"
    }

    /// How many millimeters one of the file's own numbers is; nil when the file doesn't say.
    private static func millimeters(_ unit: Model3D.Unit) -> Double? {
        switch unit {
        case .millimeters: 1
        case .meters: 1_000
        case .unknown: nil
        }
    }

    private static func converted(_ value: Double, from unit: Model3D.Unit, to shown: Shown) -> Double {
        guard let factor = millimeters(unit) else { return value }
        switch shown {
        case .millimeters: return value * factor
        case .centimeters: return value * factor / 10
        case .meters: return value * factor / 1_000
        case .units: return value
        }
    }
}
