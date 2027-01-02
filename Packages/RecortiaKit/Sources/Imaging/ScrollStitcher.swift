import CoreGraphics
import Darwin
import Domain
import Foundation

enum ScrollStitchError: Error, Equatable, Sendable {
    case noFrames
    case imageCreationFailed
}

/// Stitches already-captured viewport frames of a page that scrolls down or to the right (FR-10).
///
/// A horizontal stitcher transposes every frame as it is converted, so the one matcher and the
/// rules below run unchanged on columns: "rows" are then the page's columns, the header and
/// footer are fixed columns at the left and right, and the limits that bound the height bound the
/// width. Assembly and the preview transpose back; no pixel is resampled on the way.
///
/// The first frame is kept whole. Once the page first moves, rows identical at the same position
/// in both frames at the top and bottom become the fixed header and footer bands; only the region
/// between them is matched. Each accepted frame appends exactly the newly exposed rows, copied
/// from the frame without blending or resampling, and replaces the footer with its own. The
/// header comes from the first frame and the footer from the last accepted one.
///
/// Memory: the appended output rows, one footer band, and the matching planes of the previous
/// frame; during `append` the incoming frame is the second full frame. Matching temporaries are
/// chunk-sized (`workingBudgetBytes`). Before the incoming frame's planes are allocated, the peak
/// of all of this is checked against `ScrollLimits.maxWorkingBytes` (`peakWorkingBytes`); a frame
/// that would exceed it ends collection as `.limitReached(.memory)` and the accepted output stays.
/// A frame whose luma matches the previous one but whose colors do not is ambiguous, not stationary.
/// The value is synchronous: run it off the main actor.
public struct ScrollStitcher: Sendable {
    public let limits: ScrollLimits
    public let direction: ScrollCaptureDirection
    /// Consecutive stationary frames after which the page is taken to have ended.
    public static let endOfPageStationaryFrames = 3

    public private(set) var acceptedFrameCount = 0
    private(set) var consecutiveStationaryFrames = 0
    /// Size of the stitch in matching space: across × along the scroll direction.
    private var stitchedSize = PixelSize(width: 0, height: 0)

    /// Frame size in matching space (transposed for a horizontal stitch).
    private var frameWidth = 0
    private var frameHeight = 0
    /// Header plus scrolled content, RGBA8, top-down, in matching space.
    private var rows: [UInt8] = []
    private var footer: [UInt8] = []
    private var bands: (top: Int, bottom: Int)?
    private var previous: ScrollFrame?
    private var reachedLimit: ScrollLimit?
    private let thresholds = ScrollMatcher.Thresholds.calibrated

    public init(limits: ScrollLimits = .default, direction: ScrollCaptureDirection = .vertical) {
        self.limits = limits
        self.direction = direction
    }

    /// The stitched image's size, as assembled.
    public var outputSize: PixelSize { oriented(stitchedSize) }

    /// Length along the scroll direction of the band fixed at the end of every view. The latest
    /// join lies above it, not at the end of the previous stitch.
    public var fixedEndLength: Int { bands?.bottom ?? 0 }

    private var transposes: Bool { direction == .horizontal }

    private func oriented(_ size: PixelSize) -> PixelSize {
        transposes ? PixelSize(width: size.height, height: size.width) : size
    }

    public var endOfPageDetected: Bool {
        acceptedFrameCount > 0 && consecutiveStationaryFrames >= Self.endOfPageStationaryFrames
    }

    public mutating func append(_ frame: CGImage, elapsed: Duration) -> ScrollAppendResult {
        if let reachedLimit { return .limitReached(reachedLimit) }
        let size = oriented(PixelSize(width: frame.width, height: frame.height))

        guard let previous else {
            // Checked before decoding so an oversized viewport is never materialized.
            if let limit = limits.firstExceeded(elapsed: elapsed, frames: 1, outputSize: size) { return stop(limit) }
            if exceedsWorkingBudget(frameSize: size, appending: false) { return stop(.memory) }
            // Nothing to match yet, so only a missing buffer can keep the first view out.
            guard let first = ScrollFrame(image: frame, transposed: transposes) else { return stop(.memory) }
            frameWidth = size.width
            frameHeight = size.height
            rows = first.pixels
            stitchedSize = size
            acceptedFrameCount = 1
            self.previous = first.demoted()
            return .accepted(offset: 0)
        }
        if let limit = limits.firstExceeded(elapsed: elapsed, frames: acceptedFrameCount, outputSize: stitchedSize) {
            return stop(limit)
        }
        guard size.width == frameWidth, size.height == frameHeight else {
            consecutiveStationaryFrames = 0
            return .ambiguous(.lowConfidence)
        }
        // Checked before the frame's pixel and luma planes are allocated; the accepted output stays.
        if exceedsWorkingBudget(frameSize: size, appending: true) { return stop(.memory) }
        guard let current = ScrollFrame(image: frame, transposed: transposes) else {
            consecutiveStationaryFrames = 0
            return .ambiguous(.lowConfidence)
        }

        let frameBands =
            bands ?? Self.detectBands(previous: previous, current: current, tolerance: thresholds.pixelTolerance)
        let region = frameBands.top..<(frameHeight - frameBands.bottom)
        let decision: ScrollMatcher.Decision
        if bands == nil, region.count < ScrollMatcher.minimumRegionHeight(regionHeight: frameHeight, width: frameWidth)
        {
            // Before the first movement, (nearly) all rows unchanged at the same position: no
            // scrolling region can be located, so only stationarity can be decided.
            decision =
                ScrollMatcher.changedRowsAreStationary(previous: previous, current: current, thresholds: thresholds)
                ? .stationary : .pause(.lowConfidence)
        } else {
            decision = ScrollMatcher.decide(
                previous: previous, current: current, region: region, allowStationary: bands != nil,
                thresholds: thresholds)
        }
        switch decision {
        case .stationary:
            // Luma agrees, which two colors of equal luminance also do. Standing still needs the
            // colors to agree as well; otherwise the frame is ambiguous and is not counted toward
            // the end of the page (SPEC FR-10: pause on ambiguous patterns).
            guard
                previous.colorChangedFraction(comparedTo: current, tolerance: thresholds.pixelTolerance)
                    <= thresholds.maximumMatchError
            else {
                consecutiveStationaryFrames = 0
                return .ambiguous(.ambiguousMatch)
            }
            consecutiveStationaryFrames += 1
            return .stationary
        case .pause(let reason):
            consecutiveStationaryFrames = 0
            return .ambiguous(reason)
        case .displacement(let offset):
            let contentRows = bands == nil ? frameHeight - frameBands.bottom : stitchedSize.height - frameBands.bottom
            let projected = PixelSize(width: frameWidth, height: contentRows + offset + frameBands.bottom)
            if let limit = limits.firstExceeded(elapsed: elapsed, frames: acceptedFrameCount + 1, outputSize: projected)
            {
                return stop(limit)
            }
            if bands == nil {
                rows.removeLast(frameBands.bottom * frameWidth * 4)
                bands = frameBands
            }
            let contentBottom = frameHeight - frameBands.bottom
            rows += current.pixelRows((contentBottom - offset)..<contentBottom)
            footer = Array(current.pixelRows(contentBottom..<frameHeight))
            stitchedSize = projected
            acceptedFrameCount += 1
            consecutiveStationaryFrames = 0
            self.previous = current.demoted()
            return .accepted(offset: offset)
        }
    }

    /// The stitch scaled so its length along the scroll direction (height, or width for a
    /// horizontal stitch) is at most `maxLength`; the full image when it already fits.
    public func preview(maxLength: Int) -> CGImage? {
        guard maxLength > 0, acceptedFrameCount > 0, !stitchedSize.isEmpty else { return nil }
        guard stitchedSize.height > maxLength else { return try? assemble() }
        let scale = Double(maxLength) / Double(stitchedSize.height)
        let across = max(1, Int((Double(stitchedSize.width) * scale).rounded()))
        let along = max(1, min(maxLength, Int((Double(stitchedSize.height) * scale).rounded())))
        let size = oriented(PixelSize(width: across, height: along))
        // `data: nil`: Core Graphics allocates and owns the bitmap.
        guard let space = RenderRaster.colorSpace,
            let context = unsafe CGContext(
                data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .medium
        let alongScale = Double(along) / Double(stitchedSize.height)
        // Bounded working memory: draw the output in chunks instead of materializing it.
        let chunkRows = 512
        let totalRows = stitchedSize.height
        var top = 0
        while top < totalRows {
            let count = min(chunkRows, totalRows - top)
            let pixels = outputRows(top..<(top + count))
            if transposes {
                // A chunk of columns, left to right; Core Graphics' origin is the bottom-left.
                var columns = [UInt8](repeating: 0, count: pixels.count)
                ScrollFrame.transpose(
                    pixels, width: frameWidth, height: count, into: &columns, destinationWidth: count)
                guard let chunk = Self.image(width: count, rows: frameWidth, pixels: columns[...]) else { return nil }
                let destination = CGRect(
                    x: Double(top) * alongScale, y: 0, width: Double(count) * alongScale, height: Double(size.height))
                context.draw(chunk, in: destination)
            } else {
                guard let chunk = Self.image(width: frameWidth, rows: count, pixels: pixels) else { return nil }
                let destination = CGRect(
                    x: 0, y: Double(size.height) - Double(top + count) * alongScale, width: Double(size.width),
                    height: Double(count) * alongScale)
                context.draw(chunk, in: destination)
            }
            top += count
        }
        return context.makeImage()
    }

    /// The full stitched image. Its size never exceeds `limits`, which were checked before every append.
    public func assemble() throws -> CGImage {
        guard acceptedFrameCount > 0, !stitchedSize.isEmpty else { throw ScrollStitchError.noFrames }
        let totalBytes = rows.count + footer.count
        guard totalBytes == stitchedSize.width * stitchedSize.height * 4,
            let raw = unsafe malloc(totalBytes)
        else { throw ScrollStitchError.imageCreationFailed }
        var data = unsafe Data(bytesNoCopy: raw, count: totalBytes, deallocator: .free)
        let image: CGImage?
        if transposes {
            let bodyRows = rows.count / (frameWidth * 4)
            let footerRows = stitchedSize.height - bodyRows
            unsafe data.withUnsafeMutableBytes { dstBuf in
                guard let dstBase = dstBuf.baseAddress else { return }
                if bodyRows > 0 {
                    rows.withUnsafeBytes { srcBuf in
                        guard let srcBase = srcBuf.baseAddress else { return }
                        unsafe ScrollFrame.transposeRaw(
                            srcBase, width: frameWidth, height: bodyRows, into: dstBase,
                            destinationWidth: stitchedSize.height)
                    }
                }
                if footerRows > 0 {
                    footer.withUnsafeBytes { srcBuf in
                        guard let srcBase = srcBuf.baseAddress else { return }
                        unsafe ScrollFrame.transposeRaw(
                            srcBase, width: frameWidth, height: footerRows, into: dstBase,
                            destinationWidth: stitchedSize.height, columnOffset: bodyRows)
                    }
                }
            }
            image = Self.image(width: stitchedSize.height, rows: frameWidth, data: data)
        } else {
            unsafe data.withUnsafeMutableBytes { dstBuf in
                guard let dstBase = dstBuf.baseAddress else { return }
                if !rows.isEmpty {
                    rows.withUnsafeBytes { srcBuf in
                        guard let srcBase = srcBuf.baseAddress else { return }
                        _ = unsafe memcpy(dstBase, srcBase, rows.count)
                    }
                }
                if !footer.isEmpty {
                    footer.withUnsafeBytes { srcBuf in
                        guard let srcBase = srcBuf.baseAddress else { return }
                        _ = unsafe memcpy(dstBase.advanced(by: rows.count), srcBase, footer.count)
                    }
                }
            }
            image = Self.image(width: frameWidth, rows: stitchedSize.height, data: data)
        }
        guard let image else { throw ScrollStitchError.imageCreationFailed }
        return image
    }

    // MARK: Accounting (SCR-04)

    package var retainedFullFrameCount: Int { previous == nil ? 0 : 1 }

    package var retainedByteCount: Int { rows.count + footer.count + (previous?.byteCount ?? 0) }

    /// Upper bound on transient Float scratch per append, whatever the frame size: every pixel
    /// comparison runs over chunks of at most `ScrollMatcher.scratchElements` luma values, each
    /// holding `ScrollMatcher.scratchTemporaries` temporaries. Per-row and per-column bookkeeping
    /// and bounded candidate tables are accounted for separately by `peakWorkingBytes`.
    package static let workingBudgetBytes =
        ScrollMatcher.scratchTemporaries * ScrollMatcher.scratchElements * MemoryLayout<Float>.stride

    /// Retained output/previous planes coexist with incoming pixels, luma and signatures throughout
    /// matching. Reserve the full comparison scratch and bookkeeping, plus at most one viewport of
    /// output growth (even though growth happens after matching). `nil` refuses arithmetic overflow.
    package static func peakWorkingBytes(frameSize: PixelSize, retainedBytes: Int, appending: Bool) -> Int? {
        guard retainedBytes >= 0,
            let incoming = ScrollFrame.plannedByteCount(width: frameSize.width, height: frameSize.height)
        else { return nil }
        // Eight words/column cover band counts and moving indices including capacity growth;
        // they also cover the signature-block counters during first-frame conversion.
        let (columns, columnsOverflow) = frameSize.width.multipliedReportingOverflow(by: 8 * MemoryLayout<Int>.stride)
        guard !columnsOverflow else { return nil }
        var allocations = [retainedBytes, incoming, columns]
        if appending {
            let (area, areaOverflow) = frameSize.width.multipliedReportingOverflow(by: frameSize.height)
            let (growth, growthOverflow) = area.multipliedReportingOverflow(by: 4)
            // Coarse search reserves up to 2h+1 (Int, Float) costs, plus minima, sorting/filter
            // copies, changed-row flags/runs and still-row indices. 32 words/row conservatively
            // cover these phase peaks, including array capacity growth.
            let (rows, rowsOverflow) = frameSize.height.multipliedReportingOverflow(by: 32 * MemoryLayout<Int>.stride)
            guard !areaOverflow, !growthOverflow, !rowsOverflow else { return nil }
            guard let candidates = matcherCandidateWorkingBytes() else { return nil }
            allocations += [growth, workingBudgetBytes, rows, candidates]
        }
        var total = 0
        for bytes in allocations {
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            guard !overflow else { return nil }
            total = sum
        }
        return total
    }

    static func matcherCandidateWorkingBytes(
        maximumStripCount: Int = ScrollMatcher.maximumStripCount,
        coarseCandidatesPerSearch: Int = ScrollMatcher.coarseCandidatesPerSearch,
        maximumTiedCandidates: Int = ScrollMatcher.maximumTiedCandidates
    ) -> Int? {
        guard maximumStripCount >= 0, coarseCandidatesPerSearch >= 0, maximumTiedCandidates >= 0,
            ScrollMatcher.candidateNeighborRadius >= 0
        else { return nil }
        func sum(_ a: Int, _ b: Int) -> Int? {
            let (value, overflow) = a.addingReportingOverflow(b)
            return overflow ? nil : value
        }
        func product(_ factors: Int...) -> Int? {
            var value = 1
            for factor in factors {
                let (next, overflow) = value.multipliedReportingOverflow(by: factor)
                guard !overflow else { return nil }
                value = next
            }
            return value
        }
        // Each strip combines global and local proposals, expands their neighbors, then may
        // add distinct alternatives. Retained reports coexist with map/sort copies; reserve
        // capacity growth for these arrays and hash storage for proposal/displacement sets.
        guard let perSearch = sum(coarseCandidatesPerSearch, maximumTiedCandidates),
            let proposals = product(perSearch, 2),
            let neighborSpan = product(ScrollMatcher.candidateNeighborRadius, 2),
            let neighbors = sum(neighborSpan, 1),
            let expanded = product(proposals, neighbors),
            let candidates = sum(expanded, ScrollMatcher.distinctAlternativeOffsets.count),
            let liveTables = sum(maximumStripCount, 2),
            let arrays = product(liveTables, candidates, MemoryLayout<ScrollMatcher.Candidate>.stride, 4),
            let setEntries = sum(proposals, candidates),
            let sets = product(setEntries, MemoryLayout<Int>.stride, 8),
            let reportAndVote = sum(
                MemoryLayout<ScrollMatcher.StripReport>.stride, MemoryLayout<(Int, (Int, Double, Double))>.stride),
            let metadata = product(maximumStripCount, reportAndVote, 8),
            let tablesAndSets = sum(arrays, sets)
        else { return nil }
        return sum(tablesAndSets, metadata)
    }

    // MARK: Private

    private func exceedsWorkingBudget(frameSize: PixelSize, appending: Bool) -> Bool {
        guard
            let peak = Self.peakWorkingBytes(
                frameSize: frameSize, retainedBytes: retainedByteCount, appending: appending)
        else { return true }
        return peak > limits.maxWorkingBytes
    }

    /// `limit` is measured in matching space; a horizontal stitch's length is its width.
    private mutating func stop(_ limit: ScrollLimit) -> ScrollAppendResult {
        let reported = transposes && limit == .height ? ScrollLimit.width : limit
        reachedLimit = reported
        return .limitReached(reported)
    }

    private func outputRows(_ range: Range<Int>) -> ArraySlice<UInt8> {
        let rowBytes = frameWidth * 4
        let bodyRows = rows.count / rowBytes
        if range.upperBound <= bodyRows { return rows[(range.lowerBound * rowBytes)..<(range.upperBound * rowBytes)] }
        var chunk: [UInt8] = []
        chunk.reserveCapacity(range.count * rowBytes)
        for row in range {
            chunk +=
                row < bodyRows
                ? rows[(row * rowBytes)..<((row + 1) * rowBytes)]
                : footer[((row - bodyRows) * rowBytes)..<((row - bodyRows + 1) * rowBytes)]
        }
        return chunk[...]
    }

    /// Leading and trailing rows that are unchanged at the same position. Blank content rows can
    /// be mistaken for a band; that is harmless because header rows come from the first frame and
    /// footer rows from the latest one, so every page row is still emitted exactly once.
    ///
    /// A row's change is measured over the moving columns only, not the whole width: content
    /// scrolling in a narrow column between static margins changes a small share of each full
    /// row, which would otherwise pass for a fixed band everywhere. A column moves when it
    /// changed in at least a quarter as many rows as the most-changed column; a localized
    /// animation (spinner, badge) changes in few rows, so beside scrolled content its columns
    /// drop out and its rows stay in the band. Alone, it is the only motion and its rows stay
    /// unfixed, which leaves too small a region to match and falls to the stationarity check.
    static func detectBands(previous: ScrollFrame, current: ScrollFrame, tolerance: Float) -> (top: Int, bottom: Int) {
        let height = current.height, width = current.width
        var changedRows = [Int32](repeating: 0, count: width)
        // Invariant: both frames have `width * height` luma entries and `changedRows` has `width`.
        current.luma.withUnsafeBufferPointer { curBuf in
            previous.luma.withUnsafeBufferPointer { prevBuf in
                changedRows.withUnsafeMutableBufferPointer { cntBuf in
                    guard let cur = curBuf.baseAddress, let prev = prevBuf.baseAddress, let cnt = cntBuf.baseAddress
                    else { return }
                    let tolVec = SIMD4<Float>(repeating: tolerance)
                    let negTolVec = SIMD4<Float>(repeating: -tolerance)
                    let ones = SIMD4<Int32>(repeating: 1)
                    let zeros = SIMD4<Int32>.zero
                    for y in 0..<height {
                        let base = y * width
                        var x = 0
                        while x + 4 <= width {
                            let idx = base &+ x
                            let vc = unsafe UnsafeRawPointer(cur.advanced(by: idx)).loadUnaligned(as: SIMD4<Float>.self)
                            let vp = unsafe UnsafeRawPointer(prev.advanced(by: idx)).loadUnaligned(
                                as: SIMD4<Float>.self)
                            let d = vc - vp
                            let inc = zeros.replacing(with: ones, where: (d .>= tolVec) .| (d .<= negTolVec))
                            let curCnt = unsafe UnsafeRawPointer(cnt.advanced(by: x))
                                .loadUnaligned(as: SIMD4<Int32>.self)
                            let nextCnt = curCnt &+ inc
                            withUnsafeBytes(of: nextCnt) { raw in
                                if let b = raw.baseAddress {
                                    _ = unsafe memcpy(cnt.advanced(by: x), b, 16)
                                }
                            }
                            x &+= 4
                        }
                        while x < width {
                            let idx = base &+ x
                            let diff = unsafe (cur[idx] - prev[idx])
                            if abs(diff) >= tolerance { unsafe cnt[x] &+= 1 }
                            x &+= 1
                        }
                    }
                }
            }
        }
        let mostChanged = changedRows.max() ?? 0
        guard mostChanged > 0 else { return (height, 0) }
        let moving = changedRows.indices.filter { Int(changedRows[$0]) * 4 >= Int(mostChanged) }
        // A small animated element (spinner, clock) may change part of a fixed row.
        let maximumChangedFraction = 0.25
        let maxChangedCount = maximumChangedFraction * Double(moving.count)
        var top = 0
        var bottom = 0
        current.luma.withUnsafeBufferPointer { curBuf in
            previous.luma.withUnsafeBufferPointer { prevBuf in
                moving.withUnsafeBufferPointer { movBuf in
                    guard let cur = curBuf.baseAddress, let prev = prevBuf.baseAddress, let mov = movBuf.baseAddress
                    else { return }
                    let movCount = movBuf.count
                    func isFixed(_ y: Int) -> Bool {
                        let base = y * width
                        var changed = 0
                        for i in 0..<movCount {
                            let col = unsafe mov[i]
                            let idx = base + col
                            let diff = unsafe (cur[idx] - prev[idx])
                            if abs(diff) >= tolerance { changed += 1 }
                        }
                        return Double(changed) <= maxChangedCount
                    }
                    while top < height, isFixed(top) { top += 1 }
                    while bottom < height - top, isFixed(height - 1 - bottom) { bottom += 1 }
                }
            }
        }
        return (top, bottom)
    }

    private static func image(width: Int, rows: Int, pixels: ArraySlice<UInt8>) -> CGImage? {
        image(width: width, rows: rows, data: Data(pixels))
    }

    private static func image(width: Int, rows: Int, data: Data) -> CGImage? {
        guard width > 0, rows > 0, data.count == width * rows * 4,
            let space = RenderRaster.colorSpace,
            let provider = CGDataProvider(data: data as CFData)
        else { return nil }
        // `decode: nil` passes no pointer.
        return unsafe CGImage(
            width: width, height: rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
