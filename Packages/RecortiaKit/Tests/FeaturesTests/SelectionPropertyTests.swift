import Domain
import Foundation
import MacPlatform
import RecortiaFixtures
import Testing

@testable import Features

/// A region selection, made with any mix of drags, keys and snapping, on any display. What the person sees
/// (the frame, its size in pixels, its guides) has to be what is captured.
@Suite("Region selection: any display, any gesture")
struct SelectionPropertyTests {
    private static let minimum = RegionSelection.minimumSide

    @Test("A selection stays on its display, keeps its ratio, and shows the size that is captured", arguments: 0..<4)
    func anySelection(part: UInt64) throws {
        var random = SeededGenerator(seed: 0x5E1 + part)
        for round in 0..<1_500 {
            let displays = Self.displays(&random)
            let display = try #require(displays.randomElement(using: &random))
            let bounds = display.frame
            let frames = (0..<Int.random(in: 0...3, using: &random)).map { _ in
                Rect(spanning: Self.point(near: bounds, &random), Self.point(near: bounds, &random))
            }
            let guides = RegionPrecision.guides(within: bounds, frames: frames)
            let aspect = try #require(SelectionAspect.allCases.randomElement(using: &random))
            let keys = SelectionKeys(
                shift: .random(using: &random), option: .random(using: &random), command: .random(using: &random))
            let start = Self.inside(bounds, &random)
            let anchor = RegionPrecision.snappedAnchor(start, keys: keys, guides: guides).corner
            let drag = RegionPrecision.drag(
                anchor: anchor, pointer: Self.point(near: bounds, &random), aspect: aspect, keys: keys, guides: guides,
                within: bounds)
            let name: Comment = "round \(round): \(display.frame) at \(display.pointPixelScale), \(aspect), \(keys)"
            for guide in drag.guides {
                #expect((guide.axis == .vertical ? drag.corner.x : drag.corner.y) == guide.position, name)
            }
            guard let selected = RegionSelection.clamp(Rect(spanning: anchor, drag.corner), to: display) else {
                continue
            }
            #expect(!selected.wasClamped, name)
            var rect = selected.rect
            var ratio = keys.shift ? (width: 1.0, height: 1.0) : aspect.ratio
            for step in 0...Int.random(in: 0...12, using: &random) {
                if step > 0 {
                    let keys = SelectionKeys(shift: .random(using: &random), option: .random(using: &random))
                    let direction = try #require(
                        [NudgeDirection.left, .right, .up, .down].randomElement(using: &random))
                    let before = rect
                    rect = RegionPrecision.nudged(
                        rect, direction, keys: keys, aspect: aspect, within: bounds, minimumSide: Self.minimum)
                    if keys.option {
                        ratio = aspect.ratio
                    } else {
                        #expect(rect.size == before.size, "\(name), step \(step): a move changed the size")
                    }
                }
                Self.check(rect, ratio, on: display, "\(name), step \(step): \(rect)")
            }
        }
    }

    private static func check(
        _ rect: Rect<DesktopSpace>, _ ratio: (width: Double, height: Double)?, on display: DisplayInfo, _ name: Comment
    ) {
        let bounds = display.frame, scale = display.pointPixelScale
        // A corner is stored as an origin and a size, so their sum can be one step of the number beside the edge.
        let beyond = [
            bounds.minX - rect.minX, bounds.minY - rect.minY, rect.maxX - bounds.maxX, rect.maxY - bounds.maxY,
        ]
        #expect(beyond.allSatisfy { $0 < 1e-9 }, "left the display. \(name)")
        #expect(rect.width >= minimum && rect.height >= minimum, "too small. \(name)")
        if let ratio {
            let expected = rect.width * ratio.height / ratio.width
            #expect(abs(expected - rect.height) < 1e-6, "lost its ratio. \(name)")
        }
        guard let captured = DesktopGeometry.pixelAlignedLocalRect(rect, on: display) else {
            Issue.record("a selection nothing can be captured of. \(name)")
            return
        }
        let shown = RegionSelection.pixelSize(of: rect, on: display)
        #expect(
            abs(Double(shown.width) - captured.width * scale) < 1e-6
                && abs(Double(shown.height) - captured.height * scale) < 1e-6,
            "shows \(shown), captures \(captured). \(name)")
        // Every pixel the selection touches, and none beside it.
        let left = (rect.minX - bounds.minX) * scale - captured.minX * scale
        let right = captured.maxX * scale - (rect.maxX - bounds.minX) * scale
        let top = (rect.minY - bounds.minY) * scale - captured.minY * scale
        let bottom = captured.maxY * scale - (rect.maxY - bounds.minY) * scale
        for beside in [left, right, top, bottom] {
            #expect(beside > -1.0001 && beside < 1.0001, "\(beside) px beside the selection. \(name)")
        }
    }

    // MARK: Random input

    /// One to three displays side by side, above or below, each with its own scale.
    private static func displays(_ random: inout SeededGenerator) -> [DisplayInfo] {
        var displays: [DisplayInfo] = []
        var edge = 0.0
        for id in 1...Int.random(in: 1...3, using: &random) {
            let scale = [1.0, 1.5, 2.0, 2.0, 3.0].randomElement(using: &random) ?? 2.0
            // A display is a whole number of pixels, and with 1.5 or 3 pixels for each point not always of points.
            let width = Double(Int.random(in: 400...6_000, using: &random)) / scale
            let height = Double(Int.random(in: 300...4_000, using: &random)) / scale
            let x = Bool.random(using: &random) ? edge : -width - edge
            let frame = Rect<DesktopSpace>(
                x: id == 1 ? 0 : x, y: id == 1 ? 0 : Double(Int.random(in: -900...900, using: &random)), width: width,
                height: height)
            edge = max(edge, abs(frame.minX), abs(frame.maxX))
            displays.append(
                DisplayInfo(id: UInt32(id), frame: frame, pointPixelScale: scale, fingerprint: "display \(id)"))
        }
        return displays
    }

    /// Where a pointer can be: anywhere, on an edge, or one step of the number beside it.
    private static func point(near bounds: Rect<DesktopSpace>, _ random: inout SeededGenerator) -> Point<DesktopSpace> {
        func value(_ low: Double, _ high: Double) -> Double {
            switch Int.random(in: 0...7, using: &random) {
            case 0: low
            case 1: high
            case 2: high.nextDown
            case 3: low.nextUp
            case 4: Double.random(in: low - 500...high + 500, using: &random)
            default: Double.random(in: low...high, using: &random)
            }
        }
        return Point(x: value(bounds.minX, bounds.maxX), y: value(bounds.minY, bounds.maxY))
    }

    private static func inside(_ bounds: Rect<DesktopSpace>, _ random: inout SeededGenerator) -> Point<DesktopSpace> {
        let point = point(near: bounds, &random)
        return Point(
            x: min(max(point.x, bounds.minX), bounds.maxX), y: min(max(point.y, bounds.minY), bounds.maxY))
    }
}
