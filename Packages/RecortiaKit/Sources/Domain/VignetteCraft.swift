import Foundation

/// Auto-straightening freehand arrow fitting (Vignette craft).
///
/// Straight drags with small hand tremor stay crisp straight arrows (`control == nil`); sweeping
/// arcs past `threshold` fit into Recortia's editable quadratic `Annotation.Kind.arrow` model.
public enum ArrowFit {
    /// Peak chord deviation below this document-point threshold snaps back to a straight arrow.
    public static let defaultThreshold = 8.0

    /// Computes a symmetric orthogonal Bézier control point when `points` deviate at least
    /// `threshold` from the start-to-end chord; returns `nil` when straight or invalid.
    public static func control(
        for points: [Point<DocumentSpace>],
        threshold: Double = defaultThreshold
    ) -> Point<DocumentSpace>? {
        guard threshold > 0, threshold.isFinite, points.count >= 3,
            let start = points.first, let end = points.last,
            start.isFinite, end.isFinite
        else { return nil }
        let dx = end.x - start.x
        let dy = end.y - start.y
        let chord = hypot(dx, dy)
        guard chord >= 4, chord.isFinite else { return nil }

        let nx = -dy / chord
        let ny = dx / chord
        var signedMax = 0.0
        for point in points.dropFirst().dropLast() where point.isFinite {
            let signed = (point.x - start.x) * nx + (point.y - start.y) * ny
            if abs(signed) > abs(signedMax) { signedMax = signed }
        }
        guard abs(signedMax) >= threshold else { return nil }

        let mid = Point<DocumentSpace>(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        let bend = Point<DocumentSpace>(x: mid.x + signedMax * nx, y: mid.y + signedMax * ny)
        let candidate = ArrowCurve.control(start: start, end: end, bend: bend)
        return candidate.isFinite ? candidate : nil
    }
}

/// Computes an in-canvas document-space text origin adjacent to a selected mark (Draw-then-Type).
public enum NotePlacement {
    /// Chooses an uncluttered text origin beside `frame`, preferring right, then below, then left,
    /// then above, and finally clamping inside `canvas`.
    public static func origin(
        beside frame: Rect<DocumentSpace>,
        in canvas: Rect<DocumentSpace>,
        fontSize: Double,
        preferredWidth: Double = 200
    ) -> Point<DocumentSpace> {
        let gap = 14.0
        let marginX = canvas.width > 0 ? min(12.0, canvas.width / 4) : 0
        let marginY = canvas.height > 0 ? min(12.0, canvas.height / 4) : 0
        let lineHeight = (fontSize.isFinite && fontSize > 0 ? fontSize : 24) * 1.35
        let noteWidth = min(max(preferredWidth, 1), max(0, canvas.width - 2 * marginX))
        let noteHeight = min(lineHeight, max(0, canvas.height - 2 * marginY))

        let maxX = max(canvas.minX + marginX, canvas.maxX - marginX - noteWidth)
        let maxY = max(canvas.minY + marginY, canvas.maxY - marginY - noteHeight)
        func clamped(_ x: Double, _ y: Double) -> Point<DocumentSpace> {
            Point(
                x: min(max(x, canvas.minX + marginX), maxX),
                y: min(max(y, canvas.minY + marginY), maxY))
        }

        guard frame.origin.isFinite, frame.size.width.isFinite, frame.size.height.isFinite else {
            return clamped(canvas.minX + marginX, canvas.minY + marginY)
        }
        let centeredY = frame.midY - noteHeight / 2
        if frame.maxX + gap + noteWidth <= canvas.maxX - marginX {
            return clamped(frame.maxX + gap, centeredY)
        }
        if frame.maxY + gap + lineHeight <= canvas.maxY - marginY {
            return clamped(frame.minX, frame.maxY + gap)
        }
        if frame.minX - gap - noteWidth >= canvas.minX + marginX {
            return clamped(frame.minX - gap - noteWidth, centeredY)
        }
        if frame.minY - gap - lineHeight >= canvas.minY + marginY {
            return clamped(frame.minX, frame.minY - gap - lineHeight)
        }
        return clamped(frame.maxX + gap, frame.minY)
    }
}

/// Errors from planning a stitched capture composition.
public enum StitchLayoutError: Error, Equatable, Sendable {
    case invalidCount
    case invalidSize
    case budgetExceeded
}

/// Pure grid planner for stitching `2...12` sanitized captures into one sharp sheet with
/// numbered corner badges and no blurry upscaling.
public enum StitchLayout {
    public static let minItems = 2
    public static let maxItems = 12
    public static let maxOutputSide = 8192
    public static let maxOutputPixels = 64_000_000
    public static let defaultPadding = 24
    public static let defaultGap = 20

    public struct Cell: Equatable, Sendable {
        public let index: Int
        public let frame: Rect<DocumentSpace>
        public let badgeCenter: Point<DocumentSpace>
        public let badgeRadius: Double
    }

    public struct Plan: Equatable, Sendable {
        public let canvasSize: PixelSize
        public let columns: Int
        public let cells: [Cell]
    }

    private struct Candidate {
        let columns: Int
        let scale: Double
        let canvasWidth: Int
        let canvasHeight: Int
        let rowWidths: [Int]
        let rowHeights: [Int]
        let cellsPerRow: [[(index: Int, width: Int, height: Int)]]
    }

    public static func arrange(
        sizes: [PixelSize],
        maxSide: Int = maxOutputSide,
        maxPixels: Int = maxOutputPixels,
        padding: Int = defaultPadding,
        gap: Int = defaultGap
    ) throws(StitchLayoutError) -> Plan {
        guard (minItems...maxItems).contains(sizes.count) else { throw .invalidCount }
        guard padding >= 0, gap >= 0, padding <= maxSide / 4, gap <= maxSide / 4,
            maxSide > 2 * padding, maxPixels > 0
        else {
            throw .budgetExceeded
        }
        for size in sizes {
            guard size.width > 0, size.height > 0 else { throw .invalidSize }
        }

        var best: Candidate?
        for columns in 1...min(sizes.count, 4) {
            guard
                let candidate = buildCandidate(
                    sizes: sizes, columns: columns, maxSide: maxSide, maxPixels: maxPixels,
                    padding: padding, gap: gap)
            else { continue }
            if let existing = best {
                if candidate.scale > existing.scale + 1e-6 {
                    best = candidate
                } else if abs(candidate.scale - existing.scale) <= 1e-6,
                    compactnessScore(candidate) < compactnessScore(existing)
                {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }

        guard let chosen = best else { throw .budgetExceeded }
        return materialize(chosen, padding: padding, gap: gap)
    }

    private static func buildCandidate(
        sizes: [PixelSize], columns: Int, maxSide: Int, maxPixels: Int, padding: Int, gap: Int
    ) -> Candidate? {
        let rows = (sizes.count + columns - 1) / columns
        let availableWidth = Double(maxSide) - 2.0 * Double(padding) - Double(max(0, columns - 1)) * Double(gap)
        let availableHeight = Double(maxSide) - 2.0 * Double(padding) - Double(max(0, rows - 1)) * Double(gap)
        guard availableWidth > 0, availableHeight > 0 else { return nil }

        var rawRowWidths: [Double] = []
        var rawRowHeights: [Double] = []
        var rowSlices: [ArraySlice<(index: Int, size: PixelSize)>] = []
        var offset = 0
        while offset < sizes.count {
            let end = min(offset + columns, sizes.count)
            let slice = (offset..<end).map { (index: $0, size: sizes[$0]) }
            rowSlices.append(ArraySlice(slice))
            rawRowWidths.append(slice.reduce(0.0) { $0 + Double($1.size.width) })
            rawRowHeights.append(Double(slice.map(\.size.height).max() ?? 0))
            offset = end
        }

        let maxRawRowWidth = rawRowWidths.max() ?? 0
        let totalRawHeight = rawRowHeights.reduce(0.0, +)
        guard maxRawRowWidth > 0, maxRawRowWidth.isFinite, totalRawHeight > 0, totalRawHeight.isFinite else {
            return nil
        }

        var scale = min(1.0, availableWidth / maxRawRowWidth, availableHeight / totalRawHeight)
        if scale <= 0 || !scale.isFinite { return nil }

        // Ensure even tiny thumbnails scale cleanly >= 1 px, converging smoothly under constant padding/gap.
        guard var scaled = scaleRows(rowSlices, scale: scale, padding: padding, gap: gap) else { return nil }
        for _ in 0..<8 {
            if fitsBudget(scaled, maxSide: maxSide, maxPixels: maxPixels) { break }
            let scaledArea = Double(max(1, scaled.canvasWidth)) * Double(max(1, scaled.canvasHeight))
            let areaRatio = sqrt(Double(maxPixels) / scaledArea)
            let widthRatio = Double(maxSide) / Double(max(1, scaled.canvasWidth))
            let heightRatio = Double(maxSide) / Double(max(1, scaled.canvasHeight))
            let stepRatio = min(areaRatio, widthRatio, heightRatio)
            guard stepRatio > 0, stepRatio.isFinite else { return nil }
            scale *= min(0.92, stepRatio)
            guard scale > 0, scale.isFinite else { return nil }
            guard let nextScaled = scaleRows(rowSlices, scale: scale, padding: padding, gap: gap) else { return nil }
            scaled = nextScaled
        }
        guard fitsBudget(scaled, maxSide: maxSide, maxPixels: maxPixels) else { return nil }
        return Candidate(
            columns: columns, scale: scale, canvasWidth: scaled.canvasWidth, canvasHeight: scaled.canvasHeight,
            rowWidths: scaled.rowWidths, rowHeights: scaled.rowHeights, cellsPerRow: scaled.cells)
    }

    private static func scaleRows(
        _ rows: [ArraySlice<(index: Int, size: PixelSize)>], scale: Double, padding: Int, gap: Int
    ) -> (
        canvasWidth: Int, canvasHeight: Int, rowWidths: [Int], rowHeights: [Int],
        cells: [[(index: Int, width: Int, height: Int)]]
    )? {
        var scaledCells: [[(index: Int, width: Int, height: Int)]] = []
        var rowWidths: [Int] = []
        var rowHeights: [Int] = []
        for row in rows {
            var mapped: [(index: Int, width: Int, height: Int)] = []
            mapped.reserveCapacity(row.count)
            var widthSum = 0
            for entry in row {
                let rawW = (Double(entry.size.width) * scale).rounded(.down)
                let rawH = (Double(entry.size.height) * scale).rounded(.down)
                guard rawW < Double(Int.max), rawH < Double(Int.max) else { return nil }
                let w = max(1, Int(rawW))
                let h = max(1, Int(rawH))
                let (nextW, wOverflow) = widthSum.addingReportingOverflow(w)
                guard !wOverflow else { return nil }
                widthSum = nextW
                mapped.append((index: entry.index, width: w, height: h))
            }
            let (gapW, gapOverflow) = max(0, mapped.count - 1).multipliedReportingOverflow(by: gap)
            let (rowW, rowOverflow) = widthSum.addingReportingOverflow(gapW)
            guard !gapOverflow, !rowOverflow else { return nil }
            scaledCells.append(mapped)
            rowWidths.append(rowW)
            rowHeights.append(mapped.map(\.height).max() ?? 1)
        }
        let maxRowWidth = rowWidths.max() ?? 1
        let (twoPad, padOverflow) = padding.multipliedReportingOverflow(by: 2)
        guard !padOverflow else { return nil }
        let (canvasWidth, cwOverflow) = maxRowWidth.addingReportingOverflow(twoPad)
        var rawHeightSum = 0
        for h in rowHeights {
            let (nextH, hOverflow) = rawHeightSum.addingReportingOverflow(h)
            guard !hOverflow else { return nil }
            rawHeightSum = nextH
        }
        let (rowGaps, rgOverflow) = max(0, rowHeights.count - 1).multipliedReportingOverflow(by: gap)
        let (withGaps, wgOverflow) = rawHeightSum.addingReportingOverflow(rowGaps)
        let (canvasHeight, chOverflow) = withGaps.addingReportingOverflow(twoPad)
        guard !cwOverflow, !rgOverflow, !wgOverflow, !chOverflow else { return nil }
        return (
            canvasWidth: canvasWidth,
            canvasHeight: canvasHeight,
            rowWidths: rowWidths,
            rowHeights: rowHeights,
            cells: scaledCells
        )
    }

    private static func fitsBudget(
        _ scaled: (
            canvasWidth: Int, canvasHeight: Int, rowWidths: [Int], rowHeights: [Int],
            cells: [[(index: Int, width: Int, height: Int)]]
        ),
        maxSide: Int, maxPixels: Int
    ) -> Bool {
        guard scaled.canvasWidth > 0, scaled.canvasHeight > 0,
            scaled.canvasWidth <= maxSide, scaled.canvasHeight <= maxSide
        else { return false }
        let (area, overflow) = scaled.canvasWidth.multipliedReportingOverflow(by: scaled.canvasHeight)
        return !overflow && area <= maxPixels
    }

    private static func compactnessScore(_ c: Candidate) -> Double {
        let ratio = Double(max(1, c.canvasWidth)) / Double(max(1, c.canvasHeight))
        return abs(log(ratio / 1.45)) + (Double(c.canvasWidth) + Double(c.canvasHeight)) * 1e-6
    }

    private static func materialize(_ c: Candidate, padding: Int, gap: Int) -> Plan {
        var cells: [Cell] = []
        var y = padding
        for (rowIndex, row) in c.cellsPerRow.enumerated() {
            let rowHeight = c.rowHeights[rowIndex]
            let rowWidth = c.rowWidths[rowIndex]
            var x = padding + max(0, (c.canvasWidth - 2 * padding - rowWidth) / 2)
            for item in row {
                let topY = y + max(0, (rowHeight - item.height) / 2)
                let rect = Rect<DocumentSpace>(
                    x: Double(x), y: Double(topY), width: Double(item.width), height: Double(item.height))
                // At most a quarter of the short side, so the number never hides a small capture.
                let side = min(rect.width, rect.height)
                let radius = min(18.0, max(14.0, side * 0.08), side / 4)
                let inset = radius + min(8.0, radius * 4 / 7)
                let badgeCenter = Point<DocumentSpace>(x: rect.minX + inset, y: rect.minY + inset)
                cells.append(Cell(index: item.index, frame: rect, badgeCenter: badgeCenter, badgeRadius: radius))
                x += item.width + gap
            }
            y += rowHeight + gap
        }
        return Plan(
            canvasSize: PixelSize(width: c.canvasWidth, height: c.canvasHeight),
            columns: c.columns,
            cells: cells.sorted { $0.index < $1.index })
    }
}

/// Builds a sanitized prefilled GitHub issue report URL containing only non-PII coarse version
/// info and whether diagnostics logging is present, validated with `ExternalLinkPolicy`.
public enum ProblemReportURL {
    public static let baseURLString = "https://github.com/mneves75/recortia/issues/new"

    public static func make(
        appVersion: String,
        build: Int,
        macOSVersion: String,
        hasDiagnosticsLog: Bool
    ) -> URL? {
        let safeVersion = sanitizeToken(appVersion, fallback: "unknown")
        let safeOS = sanitizeToken(macOSVersion, fallback: "unknown")
        let safeBuild = max(0, build)
        let diagNote =
            hasDiagnosticsLog
            ? "Yes (diagnostics.log present locally; inspect before attaching)"
            : "No"
        let body = """
            ### What happened?
            (Describe the issue and steps to reproduce.)

            ### Environment
            - Recortia: \(safeVersion) (\(safeBuild))
            - macOS: \(safeOS)
            - Diagnostics log available: \(diagNote)
            """

        var components = URLComponents(string: baseURLString)
        components?.queryItems = [
            URLQueryItem(name: "title", value: "Bug report (Recortia \(safeVersion))"),
            URLQueryItem(name: "body", value: body),
        ]
        guard let url = components?.url, ExternalLinkPolicy.canOpen(url) else { return nil }
        return url
    }

    private static func sanitizeToken(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = String(
            trimmed.unicodeScalars.filter { scalar in
                CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "-" || scalar == "_"
            }.prefix(32))
        return clean.isEmpty ? fallback : clean
    }
}
