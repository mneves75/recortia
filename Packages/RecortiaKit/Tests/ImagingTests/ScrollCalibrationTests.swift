import CoreGraphics
import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Imaging

/// Confidence calibration (SCR-02). The matcher's per-strip statistics are collected on
/// development seeds with known displacements; the baked thresholds must separate every wrong
/// strip vote from most correct ones there, and are then checked on disjoint held-out seeds.
@Suite("SCR-02: confidence calibration on development seeds, validation on held-out seeds")
struct ScrollCalibrationTests {
    static let developmentSeeds: [UInt64] = Array(1...12)
    static let heldOutSeeds: [UInt64] = Array(1001...1036)

    struct StripSample {
        var error: Double
        var margin: Double
        var correct: Bool
        var kind: ScrollPageFixture.Kind
    }

    struct StripStatistics {
        /// Textured strips (texture >= minimumTexture), the only ones allowed to vote.
        var samples: [StripSample] = []
        var strips = 0
        var featureless = 0
        var featurelessWrongExactMatches = 0
    }

    static let geometries = [(48, 140, 16, 8), (120, 260, 30, 20), (240, 320, 40, 24), (320, 420, 52, 0)]

    static func collect(seeds: [UInt64]) -> StripStatistics {
        var stats = StripStatistics()
        let thresholds = ScrollMatcher.Thresholds.calibrated
        for seed in seeds {
            let kind = ScrollPageFixture.Kind.allCases[Int(seed) % ScrollPageFixture.Kind.allCases.count]
            let g = geometries[Int(seed / 3) % geometries.count]
            let fixture = ScrollPageFixture(
                seed: seed, kind: kind, width: g.0, viewportHeight: g.1, headerHeight: g.2, footerHeight: g.3,
                pageHeight: 1400)
            let offsets = fixture.forwardOffsets(steps: 1...(fixture.contentHeight * 3 / 4), stationaryChance: 0)
            let region = fixture.headerHeight..<(fixture.viewportHeight - fixture.footerHeight)
            for index in 1..<offsets.count {
                guard let previousImage = fixture.frame(offset: offsets[index - 1], index: index - 1),
                    let currentImage = fixture.frame(offset: offsets[index], index: index),
                    let previous = ScrollFrame(image: previousImage),
                    let current = ScrollFrame(image: currentImage)
                else { continue }
                let truth = offsets[index] - offsets[index - 1]
                for report in ScrollMatcher.stripReports(previous: previous, current: current, region: region) {
                    stats.strips += 1
                    guard let best = report.best else { continue }
                    guard report.texture >= thresholds.minimumTexture else {
                        stats.featureless += 1
                        if best.displacement != truth && best.error == 0 { stats.featurelessWrongExactMatches += 1 }
                        continue
                    }
                    stats.samples.append(
                        StripSample(
                            error: best.error, margin: report.margin, correct: best.displacement == truth, kind: kind))
                }
            }
        }
        return stats
    }

    private struct HeldOutSeedOutcome: Sendable {
        var seed: UInt64
        var falseAccepts: [String]
        var movingFrames: Int
        var acceptedMoving: Int
        var pauses: Int
    }

    private static func runHeldOutSeed(_ seed: UInt64) -> HeldOutSeedOutcome {
        var rng = ScrollPageRandom(seed: seed)
        let width = [180, 240, 300][Int(rng.next() % 3)]
        let viewport = [260, 320, 380][Int(rng.next() % 3)]
        let header = [0, 30, 44][Int(rng.next() % 3)]
        let footer = [0, 20][Int(rng.next() % 2)]
        let family = Int(seed % 6)
        let kind: ScrollPageFixture.Kind = family == 1 ? .lowTexture : family == 2 ? .repeatedRows : .text
        let fixture = ScrollPageFixture(
            seed: seed, kind: kind, width: width, viewportHeight: viewport, headerHeight: header,
            footerHeight: footer,
            pageHeight: 1500)
        var frames = ScrollHarness.script(
            fixture, offsets: fixture.forwardOffsets(steps: 3...(fixture.contentHeight / 2), stationaryChance: 0.1))
        switch family {
        case 3:  // reverse movement in the middle
            let pivot = frames.count / 2
            let back = max(0, frames[pivot].offset - 45)
            frames.insert(ScrollScriptFrame(offset: back), at: pivot + 1)
        case 4:  // lazy-load reflow while the insertion row is visible
            let pivot = frames.count / 2
            let insertAt = min(fixture.maxOffset, frames[pivot].offset + fixture.contentHeight / 2)
            let reflowed = fixture.reflowedPage(insertingRows: 48, at: insertAt)
            let content = fixture.contentHeight
            frames = Array(frames.prefix(pivot + 1))
            for step in stride(
                from: frames[pivot].offset, through: min(fixture.maxOffset, frames[pivot].offset + 300), by: 37)
            {
                frames.append(
                    ScrollScriptFrame(
                        reflowedOffset: step, page: reflowed, insertAt: insertAt, rows: 48, contentHeight: content))
            }
        case 5:  // frame gap larger than the viewport
            let pivot = frames.count / 2
            let jump = min(fixture.maxOffset, frames[pivot].offset + fixture.contentHeight + 30)
            frames.insert(ScrollScriptFrame(offset: jump), at: pivot + 1)
        default:
            break
        }
        var stitcher = ScrollStitcher()
        let log = ScrollHarness.run(fixture, frames: frames, stitcher: &stitcher)
        let geometry = "w\(width) v\(viewport) h\(header) f\(footer) C\(fixture.contentHeight)"
        var falseAccepts = log.falseAccepts.map { "seed \(seed) (\(kind), family \(family), \(geometry)): \($0)" }
        // Every session's output must be row-exact against the reference page, whatever was accepted.
        if log.falseAccepts.isEmpty, let last = log.lastAcceptedOffset,
            let image = try? stitcher.assemble(), let output = ScrollHarness.rgba(image)
        {
            let bad = ScrollHarness.mismatchedRows(
                output: output, expected: fixture.expectedOutput(lastOffset: last), fixture: fixture)
            if !bad.isEmpty {
                falseAccepts.append(
                    "seed \(seed) (\(kind), family \(family), \(geometry)): output rows \(bad.prefix(3)) wrong")
            }
        }
        var movingFrames = 0
        var acceptedMoving = 0
        if family == 0 {
            for index in 1..<frames.count where frames[index].offset != frames[index - 1].offset {
                movingFrames += 1
                if log.results[index].isAccepted { acceptedMoving += 1 }
            }
        }
        return HeldOutSeedOutcome(
            seed: seed, falseAccepts: falseAccepts, movingFrames: movingFrames,
            acceptedMoving: acceptedMoving, pauses: log.pauses.count)
    }

    @Test("Held-out seeds: zero false accepts across every scenario family")
    func heldOutValidation() async throws {
        var outcomes: [HeldOutSeedOutcome] = []
        outcomes.reserveCapacity(Self.heldOutSeeds.count)
        await withTaskGroup(of: HeldOutSeedOutcome.self) { group in
            for seed in Self.heldOutSeeds {
                group.addTask { Self.runHeldOutSeed(seed) }
            }
            for await outcome in group {
                outcomes.append(outcome)
            }
        }
        outcomes.sort { $0.seed < $1.seed }

        var falseAccepts: [String] = []
        var movingFrames = 0, acceptedMoving = 0, pauses = 0
        let sessions = outcomes.count
        for outcome in outcomes {
            falseAccepts += outcome.falseAccepts
            movingFrames += outcome.movingFrames
            acceptedMoving += outcome.acceptedMoving
            pauses += outcome.pauses
        }
        let recall = movingFrames == 0 ? 0 : Double(acceptedMoving) / Double(movingFrames)
        print(
            String(
                format:
                    "SCR-02 held-out (seeds %d...%d, %d sessions): false accepts %d, pauses %d, plain forward acceptance %d/%d = %.3f",
                Self.heldOutSeeds.first ?? 0, Self.heldOutSeeds.last ?? 0, sessions, falseAccepts.count, pauses,
                acceptedMoving, movingFrames, recall))
        #expect(Set(Self.heldOutSeeds).isDisjoint(with: Self.developmentSeeds))
        #expect(Set(Self.heldOutSeeds).isDisjoint(with: ScrollStitchingTests.developmentSeeds))
        #expect(falseAccepts.isEmpty, "\(falseAccepts)")
        #expect(recall >= 0.95)
    }
}
