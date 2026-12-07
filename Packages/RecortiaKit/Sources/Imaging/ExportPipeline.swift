import CoreGraphics
import Domain
import Foundation

/// The single approved path from a document, or a pin's sanitized raster, to external sinks
/// (FR-07, PIN-02): validate options, render a sanitized flattened raster, encode it fresh with
/// allowlisted metadata, and wrap the bytes with the source's revision and privacy epoch. This
/// file is the only place that constructs a share snapshot (`ShareSnapshotConstructionTests`).
public struct ExportPipeline: Sendable {
    private let renderer: PrivacyRenderer

    public init(renderer: PrivacyRenderer) {
        self.renderer = renderer
    }

    @concurrent
    public func snapshot(of session: DocumentSession, options: ExportOptions, date: Date) async throws(ExportError)
        -> ShareSnapshot
    {
        try Self.validate(options)
        let document = session.document
        let image: CGImage
        let isOpaque: Bool
        do {
            (image, isOpaque) = try await renderer.renderForExport(document, scale: options.scale)
        } catch {
            throw ExportError.render(error)
        }
        return try Self.encode(
            image, documentID: document.id, revision: session.revision, privacyEpoch: session.privacyEpoch,
            options: options, date: date, knownOpaque: isOpaque)
    }

    /// Renders the document once through the sanitizing pipeline and partitions the sanitized raster
    /// horizontally into `sliceCount` (`2...4`) contiguous `ShareSnapshot`s for social carousels (FR-13).
    @concurrent
    public func carouselSnapshots(
        of session: DocumentSession, sliceCount: Int, options: ExportOptions, date: Date
    ) async throws(ExportError) -> [ShareSnapshot] {
        try Self.validate(options)
        let document = session.document
        let image: CGImage
        do {
            image = try await renderer.render(document, scale: options.scale)
        } catch {
            throw ExportError.render(error)
        }
        guard
            let plan = CarouselSlicePlan.horizontal(
                for: PixelSize(width: image.width, height: image.height), count: sliceCount)
        else {
            throw ExportError.render(.invalidGeometry)
        }
        // Keep one consistent format across all slices when Automatic is selected so Slice 1 is
        // never PNG while Slice 2 is JPEG.
        var sliceOptions = options
        if sliceOptions.automaticFormat {
            sliceOptions.automaticFormat = false
            sliceOptions.format = .png
        }
        var snapshots: [ShareSnapshot] = []
        snapshots.reserveCapacity(plan.slices.count)
        for (index, rect) in plan.slices.enumerated() {
            let cropRect = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
            guard let cropped = image.cropping(to: cropRect) else {
                throw ExportError.render(.allocationFailed)
            }
            // Materialize into a tightly packed canonical image so subimage provider offsets never
            // alias Slice 1 bytes or mis-check alpha (SEC-34 / Adversarial Finding #1).
            let materialized = try ExportEncoder.redraw(cropped)
            snapshots.append(
                try Self.encode(
                    materialized, documentID: document.id, revision: session.revision,
                    privacyEpoch: session.privacyEpoch, options: sliceOptions, date: date, sliceIndex: index + 1))
        }
        return snapshots
    }

    private static func numberedSliceFilename(_ filename: String, index: Int) -> String {
        guard let dot = filename.lastIndex(of: "."), dot > filename.startIndex else {
            return "\(filename)-\(index)"
        }
        return "\(filename[..<dot])-\(index)\(filename[dot...])"
    }

    /// A pin's raster: what `PrivacyRenderer` produced for the pinned document at 1x (FR-09,
    /// PIN-02). It is redrawn so only visible pixels survive whatever raster it is handed, then
    /// encoded fresh, never resampled, under the pin's own export identity.
    @concurrent
    public func snapshot(
        ofPinned image: CGImage, exportID: DocumentID, privacyEpoch: UInt64, options: ExportOptions, date: Date
    ) async throws(ExportError) -> ShareSnapshot {
        try Self.validate(options)
        guard options.scale == 1 else { throw ExportError.invalidOptions(.invalidScale) }
        return try Self.encode(
            try ExportEncoder.redraw(image), documentID: exportID, revision: 0, privacyEpoch: privacyEpoch,
            options: options, date: date)
    }

    private static func validate(_ options: ExportOptions) throws(ExportError) {
        do {
            try options.validated()
        } catch {
            // `validated()` only throws ExportOptionsError; the fallback keeps the mapping total.
            throw ExportError.invalidOptions((error as? ExportOptionsError) ?? .invalidScale)
        }
    }

    private static func encode(
        _ image: CGImage, documentID: DocumentID, revision: UInt64, privacyEpoch: UInt64, options: ExportOptions,
        date: Date, sliceIndex: Int? = nil, knownOpaque: Bool? = nil
    ) throws(ExportError) -> ShareSnapshot {
        let (bytes, format) = try ExportEncoder.encodeResolvingFormat(
            image, options: options, knownOpaque: knownOpaque)
        let baseName = options.filenameTemplate.name(for: date, format: format)
        let exportName =
            sliceIndex.map { ExportName(literal: Self.numberedSliceFilename(baseName.name(attempt: 1), index: $0)) }
            ?? baseName
        return ShareSnapshot(
            documentID: documentID, revision: revision, privacyEpoch: privacyEpoch, format: format,
            pixelSize: PixelSize(width: image.width, height: image.height), bytes: bytes,
            filename: exportName)
    }
}

extension DocumentSession {
    /// Whether a snapshot still matches this session's document, revision, and privacy epoch.
    /// Anything produced before a later edit, mask change, undo, or redo is stale.
    public func accepts(_ snapshot: ShareSnapshot) -> Bool {
        snapshot.documentID == document.id && snapshot.revision == revision && snapshot.privacyEpoch == privacyEpoch
    }
}
