import SwiftUI
import XCTest
@testable import Lekora

/// The 3D viewer's words, numbers and colours (docs/file-viewer.md).
final class ModelViewerTests: XCTestCase {
    private typealias Words = ModelFactsText

    // MARK: - Numbers

    func testNumbersAreWrittenAsPeopleWriteThem() {
        XCTAssertEqual(Words.number(54), "54", "not 54.0")
        XCTAssertEqual(Words.number(53.98), "54")
        XCTAssertEqual(Words.number(38.24), "38.2")
        XCTAssertEqual(Words.number(0.35), "0.35")
        XCTAssertEqual(Words.number(Double(Float(0.35))), "0.35", "a file's numbers are a little off")
        XCTAssertEqual(Words.number(2.5), "2.5")
        XCTAssertEqual(Words.number(1_204.4), "1,204")
        XCTAssertEqual(Words.number(999.96), "1,000")
        XCTAssertEqual(Words.number(0), "0")
        XCTAssertEqual(Words.number(-0.0), "0")
    }

    func testTinyIsNotNothing() {
        XCTAssertEqual(Words.number(0.004), "0.004")
        XCTAssertEqual(Words.number(0.00123), "0.0012")
    }

    func testANumberThatIsntOneDoesntCrash() {
        for value in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(Words.number(value), "–")
            XCTAssertEqual(Words.cut(value), "0 percent")
            _ = Words.length(value, unit: .millimeters)
            _ = Words.length(value, unit: .meters)
        }
        XCTAssertFalse(Words.number(Double(Float.greatestFiniteMagnitude)).isEmpty)
        _ = Words.size(SIMD3(.nan, .infinity, 1), unit: .millimeters, up: .z)
    }

    // MARK: - Size

    func testTheBottlesSize() {
        let bottle = SIMD3<Float>(54, 54, 166)
        XCTAssertEqual(Words.size(bottle, unit: .millimeters, up: .z), "54 × 54 × 166 mm")
        XCTAssertEqual(Words.spokenSize(bottle, unit: .millimeters, up: .z), "54 by 54 by 166 millimeters")
    }

    func testHeightComesLastWhicheverAxisIsUp() {
        XCTAssertEqual(Words.size(SIMD3(10, 20, 30), unit: .millimeters, up: .z), "10 × 20 × 30 mm")
        XCTAssertEqual(Words.size(SIMD3(10, 30, 20), unit: .millimeters, up: .y), "10 × 20 × 30 mm")
        let sides = Words.sideLengths(SIMD3(10, 30, 20), unit: .millimeters, up: .y)
        XCTAssertEqual([sides.width, sides.depth, sides.height], ["10 mm", "20 mm", "30 mm"])
        let spoken = Words.spokenSideLengths(SIMD3(1, 30, 20), unit: .millimeters, up: .y)
        XCTAssertEqual([spoken.width, spoken.depth, spoken.height], ["1 millimeter", "20 millimeters", "30 millimeters"])
    }

    func testAllThreeShareTheUnitThatSuitsTheLongest() {
        XCTAssertEqual(Words.size(SIMD3(1_200, 800, 2_100), unit: .millimeters, up: .z), "120 × 80 × 210 cm")
        XCTAssertEqual(Words.size(SIMD3(0.45, 0.9, 0.5), unit: .meters, up: .y), "45 × 50 × 90 cm")
        XCTAssertEqual(Words.size(SIMD3(0.02, 0.05, 0.03), unit: .meters, up: .y), "20 × 30 × 50 mm")
        XCTAssertEqual(Words.size(SIMD3(12.5, 6, 9), unit: .meters, up: .y), "12.5 × 9 × 6 m")
        XCTAssertEqual(Words.size(SIMD3(250, 250, 999), unit: .millimeters, up: .z), "250 × 250 × 999 mm")
    }

    func testAFileWithoutAUnitGetsNoGuess() {
        XCTAssertEqual(Words.size(SIMD3(2, 3, 4), unit: .unknown, up: .y), "2 × 4 × 3 units")
        XCTAssertEqual(Words.length(38.2, unit: .unknown), "38.2 units")
        XCTAssertEqual(Words.length(1, unit: .unknown), "1 unit")
        XCTAssertEqual(Words.spokenSize(SIMD3(2, 3, 4), unit: .unknown, up: .z), "2 by 3 by 4 units")
    }

    // MARK: - Measuring

    func testDistances() {
        XCTAssertEqual(Words.length(38.2, unit: .millimeters), "38.2 mm")
        XCTAssertEqual(Words.length(0.0382, unit: .meters), "38.2 mm")
        XCTAssertEqual(Words.length(0.35, unit: .millimeters), "0.35 mm")
        XCTAssertEqual(Words.length(0, unit: .millimeters), "0 mm")
        XCTAssertEqual(Words.length(1_500, unit: .millimeters), "150 cm")
        XCTAssertEqual(Words.length(25_000, unit: .millimeters), "25 m")
        XCTAssertEqual(Words.spokenLength(38.2, unit: .millimeters), "38.2 millimeters")
        XCTAssertEqual(Words.spokenLength(1, unit: .millimeters), "1 millimeter")
        XCTAssertEqual(Words.spokenLength(12, unit: .meters), "12 meters")
    }

    // MARK: - Details

    private func facts(volume: Double?, closed: Bool) -> ModelFacts {
        var facts = ModelFacts(Model3D(parts: [], unit: .millimeters, up: .z))
        facts.volume = volume
        facts.closed = closed
        return facts
    }

    func testCounts() {
        XCTAssertEqual(Words.triangles(2_016), "2,016 triangles")
        XCTAssertEqual(Words.triangles(1), "1 triangle")
        XCTAssertEqual(Words.triangles(1_250_000), "1,250,000 triangles")
        XCTAssertEqual(Words.parts(1), "1 part")
        XCTAssertEqual(Words.parts(3), "3 parts")
    }

    func testMaterialInCubicCentimeters() {
        XCTAssertEqual(Words.volume(facts(volume: 48_300, closed: true), unit: .millimeters), "48.3 cm³")
        XCTAssertEqual(Words.volume(facts(volume: 0.000_048_3, closed: true), unit: .meters), "48.3 cm³")
        XCTAssertEqual(Words.volume(facts(volume: -48_300, closed: true), unit: .millimeters), "48.3 cm³", "drawn inside out")
        XCTAssertEqual(Words.volume(facts(volume: 2.5, closed: true), unit: .meters), "2.5 m³")
        XCTAssertEqual(Words.spokenVolume(facts(volume: 48_300, closed: true), unit: .millimeters), "48.3 cubic centimeters")
        XCTAssertEqual(Words.spokenVolume(facts(volume: 1_000, closed: true), unit: .millimeters), "1 cubic centimeter")
    }

    func testNoMaterialWhenTheFileCantSay() {
        XCTAssertNil(Words.volume(facts(volume: nil, closed: false), unit: .millimeters))
        XCTAssertNil(Words.volume(facts(volume: 48_300, closed: false), unit: .millimeters), "it has gaps")
        XCTAssertNil(Words.volume(facts(volume: 48_300, closed: true), unit: .unknown), "cubic what?")
        XCTAssertNil(Words.volume(facts(volume: .nan, closed: true), unit: .millimeters))
        XCTAssertNil(Words.spokenVolume(facts(volume: nil, closed: true), unit: .millimeters))
    }

    func testReadyToPrintOrNot() {
        XCTAssertEqual(Words.ready(facts(volume: 1, closed: true)), "Closed: ready to print")
        XCTAssertEqual(Words.ready(facts(volume: nil, closed: false)), "Has gaps: it may not print well")
    }

    func testHowFarItsCutOpen() {
        XCTAssertEqual(Words.cut(0.4), "40 percent")
        XCTAssertEqual(Words.cut(0), "0 percent")
        XCTAssertEqual(Words.cut(1.2), "100 percent")
    }

    // MARK: - Colours and sides

    func testColourIsOfferedOnlyWithoutColoursInTheFile() {
        var part = Model3D.Part(name: nil, positions: [.zero], indices: [])
        func model() -> Model3D { Model3D(parts: [.init(name: nil, positions: [], indices: []), part], unit: .meters, up: .y) }
        XCTAssertFalse(model().hasColours)
        part.color = SIMD4(1, 0, 0, 1)
        XCTAssertTrue(model().hasColours)
        part.color = nil
        part.colors = [SIMD4(1, 0, 0, 1)]
        XCTAssertTrue(model().hasColours)
        part.colors = []
        part.texture = Data([1])
        XCTAssertTrue(model().hasColours)
    }

    func testTheStandardGrayIsNoTint() {
        XCTAssertNil(ModelColour.gray.color)
        XCTAssertEqual(ModelColour.allCases.filter { $0.color == nil }, [.gray])
        XCTAssertEqual(ModelColour.allCases.map(\.name), ["Gray", "White", "Black", "Teal", "Orange", "Blue"])
    }

    @MainActor
    func testEverySideHasItsName() {
        XCTAssertEqual(ModelStage.Side.allCases.map(\.title), ["Corner", "Front", "Back", "Left", "Right", "Top", "Bottom"])
    }
}
