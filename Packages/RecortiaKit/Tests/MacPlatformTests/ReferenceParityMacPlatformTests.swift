import AppKit
import Domain
import Foundation
import RecortiaFixtures
import Synchronization
import Testing

@testable import MacPlatform

@MainActor
@Suite("Reference parity MacPlatform (G-11 tall print pagination)")
struct ReferenceParityMacPlatformTests {
    @Test("G-11: PrintSink paginates tall scrolling captures vertically while keeping normal images single-page fit")
    func tallScrollCapturePagination() throws {
        let normal = try #require(TestSupport.image(width: 400, height: 300))
        let normalSnap = TestSupport.snapshot(
            bytes: try ContainerCrafting.pngData(normal),
            suggestedFilename: "Recortia normal.png",
            pixelSize: PixelSize(width: 400, height: 300))
        let normalOp = try PrintSink.operation(for: normalSnap)
        #expect(normalOp.printInfo.horizontalPagination == .fit)
        #expect(normalOp.printInfo.verticalPagination == .fit)

        let tall = try #require(TestSupport.image(width: 400, height: 2400))
        let tallSnap = TestSupport.snapshot(
            bytes: try ContainerCrafting.pngData(tall),
            suggestedFilename: "Recortia scroll.png",
            pixelSize: PixelSize(width: 400, height: 2400))
        let tallOp = try PrintSink.operation(for: tallSnap)
        #expect(tallOp.printInfo.horizontalPagination == .fit)
        #expect(tallOp.printInfo.verticalPagination == .automatic)
        #expect(tallOp.printInfo.orientation == .portrait)
    }
}

/// Counts WindowServer reads so the bounded content cache is observable without touching a screen.
private final class CountingContentBackend: ScreenCaptureBackend {
    let content: ShareableContentSnapshot
    private let calls = Mutex(0)

    init(content: ShareableContentSnapshot) {
        self.content = content
    }

    var contentCalls: Int { calls.withLock { $0 } }

    func shareableContent() async throws -> ShareableContentSnapshot {
        calls.withLock { $0 += 1 }
        return content
    }

    func captureImage(
        using buildPlan: @Sendable (ShareableContentSnapshot) throws(CaptureError) -> CapturePlan
    ) async throws -> BackendImage {
        throw CaptureError.canceled
    }
}

@Suite("Reference parity MacPlatform (G-05 bounded content cache)")
struct ReferenceParityContentCacheTests {
    private static let retina = TestSupport.display(id: 1, x: 0, y: 0, width: 1440, height: 900, scale: 2)
    private static let content = ShareableContentSnapshot(
        displays: [
            ShareableContentSnapshot.Display(
                id: retina.id, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        ], windows: [])

    @Test("G-05: windows() reuses one snapshot for 2 s, then refetches after TTL, invalidation, or a capture")
    func contentCacheTTLAndInvalidation() async throws {
        let backend = CountingContentBackend(content: Self.content)
        let offset = Mutex<Duration>(.zero)
        let service = ScreenCaptureService(
            backend: backend, ownProcessID: 4242, now: { Date(timeIntervalSince1970: 1_800_000_000) },
            uptime: { ContinuousClock.now + offset.withLock { $0 } }, contentCacheTTL: .seconds(2))

        _ = try await service.windows()
        _ = try await service.windows()
        #expect(backend.contentCalls == 1)

        offset.withLock { $0 += .seconds(3) }
        _ = try await service.windows()
        #expect(backend.contentCalls == 2)

        await service.invalidateContentCache()
        _ = try await service.windows()
        #expect(backend.contentCalls == 3)

        offset.withLock { $0 += .seconds(3) }
        _ = try await service.windows()
        #expect(backend.contentCalls == 4)

        // A capture bypasses the cache and drops it before it contacts WindowServer. This backend
        // refuses the capture, so the count stays put; the next window list must be a fresh read.
        await #expect(throws: CaptureError.canceled) {
            _ = try await service.capture(
                .display(Self.retina), showsCursor: false, includesShadow: false, excludingWindowNumbers: [])
        }
        #expect(backend.contentCalls == 4)
        _ = try await service.windows()
        #expect(backend.contentCalls == 5)
    }
}
