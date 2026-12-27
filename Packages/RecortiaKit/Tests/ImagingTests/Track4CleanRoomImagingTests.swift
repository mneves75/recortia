import CoreGraphics
import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import Imaging

@Suite("Track 4: clean-room imaging upgrades (PII cards/credentials, blurredCapture RED-01, BoundarySnap)")
struct Track4CleanRoomImagingTests {
    @Test("SensitiveTextMatcher catches Luhn payment cards and rejects non-Luhn or invalid-prefix numbers")
    func paymentCards() throws {
        let matcher = try SensitiveTextMatcher()
        // Synthetic Luhn-valid Visa / Mastercard / Amex test numbers (public test BINs).
        let visa = "Card: 4111 1111 1111 1111 exp 12/29"
        let visaMatches = matcher.matches(in: visa, kinds: [.paymentCard])
        #expect(visaMatches.count == 1)
        #expect((visa as NSString).substring(with: visaMatches[0].range) == "4111 1111 1111 1111")

        let amex = "Amex 3782-822463-10005."
        let amexMatches = matcher.matches(in: amex, kinds: [.paymentCard])
        #expect(amexMatches.count == 1)
        #expect((amex as NSString).substring(with: amexMatches[0].range) == "3782-822463-10005")

        // Fails Luhn check (last digit flipped) — must not match.
        #expect(matcher.matches(in: "4111 1111 1111 1112", kinds: [.paymentCard]).isEmpty)
        // Random 16-digit non-issuer order ID — must not match.
        #expect(matcher.matches(in: "Order 9000123456789014", kinds: [.paymentCard]).isEmpty)
    }

    @Test("SensitiveTextMatcher catches AWS, GitHub, Stripe, Slack, SK-API, JWT, and Bearer credentials")
    func credentials() throws {
        let matcher = try SensitiveTextMatcher()
        let awsKey = "AKIA" + "IOSFODNN7EXAMPLE"
        let ghToken = "ghp_" + String(repeating: "A", count: 36)
        let stripeKey = "sk_" + "live_" + String(repeating: "B", count: 24)
        let slackToken = "xoxb-" + "123456789012-abcdefghij"
        let apiKey = "sk-proj-" + String(repeating: "C", count: 28)
        let jwt = [
            "eyJhbGciOiJIUzI1NiJ9",
            "eyJzdWIiOiIxMjM0NTY3ODkwIn0",
            "SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c",
        ].joined(separator: ".")
        let bearerToken = "tok_" + String(repeating: "9", count: 24)
        let bearer = "Authorization: Bearer \(bearerToken)"

        for (label, text, expected) in [
            ("aws", "key=\(awsKey)", "key=\(awsKey)"),
            ("github", "token \(ghToken) done", ghToken),
            ("stripe", stripeKey, stripeKey),
            ("slack", slackToken, slackToken),
            ("sk-api", apiKey, apiKey),
            ("jwt", jwt, jwt),
            ("bearer", bearer, bearerToken),
        ] {
            let hits = matcher.matches(in: text, kinds: [.credential])
            #expect(hits.count == 1, "expected 1 credential match for \(label), got \(hits)")
            if let first = hits.first {
                #expect((text as NSString).substring(with: first.range) == expected, "wrong span for \(label)")
            }
        }

        // Ordinary prose / git paths must produce zero credential matches.
        #expect(matcher.matches(in: "Export complete: 2026-12-06 Screenshot.png", kinds: [.credential]).isEmpty)
        #expect(matcher.matches(in: "Authorization: Bearer short", kinds: [.credential]).isEmpty)
    }

    @Test("RED-01: Presentation.Background.blurredCapture never leaks pixels from a securely masked secret")
    func blurredCaptureNeverLeaksMaskedSecret() async throws {
        // Two screenshots identical everywhere except a bright red vs bright green secret inside a masked box.
        let size = PixelSize(width: 160, height: 120)
        var r1 = try RenderRaster(width: size.width, height: size.height)
        r1.fill(r1.bounds, with: RGBA(r: 220, g: 220, b: 225))
        r1.fill(PixelRect(x: 40, y: 30, width: 80, height: 60), with: RGBA(r: 255, g: 0, b: 0))

        var r2 = try RenderRaster(width: size.width, height: size.height)
        r2.fill(r2.bounds, with: RGBA(r: 220, g: 220, b: 225))
        r2.fill(PixelRect(x: 40, y: 30, width: 80, height: 60), with: RGBA(r: 0, g: 255, b: 0))

        let img1 = try #require(r1.makeImage())
        let img2 = try #require(r2.makeImage())

        let store = ImageStore()
        let a1 = await store.insert(try ImageDecoder.canonicalize(img1), origin: .imported)
        let a2 = await store.insert(try ImageDecoder.canonicalize(img2), origin: .imported)

        var d1 = Document(asset: a1)
        var d2 = Document(asset: a2)
        let maskRect = Rect<DocumentSpace>(x: 40, y: 30, width: 80, height: 60)
        let mask1 = SecureMask(
            outputRect: maskRect,
            sourceRegions: [a1.id: [PixelRect(x: 40, y: 30, width: 80, height: 60)]],
            fill: .black)
        let mask2 = SecureMask(
            outputRect: maskRect,
            sourceRegions: [a2.id: [PixelRect(x: 40, y: 30, width: 80, height: 60)]],
            fill: .black)
        d1.masks = [mask1]
        d2.masks = [mask2]
        d1.presentation = Presentation(background: .blurredCapture, padding: 32, cornerRadius: 12)
        d2.presentation = Presentation(background: .blurredCapture, padding: 32, cornerRadius: 12)

        let renderer = PrivacyRenderer(store: store)
        let out1 = try await renderer.render(d1, scale: 1)
        let out2 = try await renderer.render(d2, scale: 1)
        let bytes1 = try RenderRaster(image: out1).bytes
        let bytes2 = try RenderRaster(image: out2).bytes
        #expect(bytes1 == bytes2, "masked secret leaked into blurredCapture ambient backdrop")
        #expect(d1.presentation.validSavedFraming == nil, "blurredCapture must stay excluded from UserDefaults framing")
    }

    @Test("The shadow leaves the blurred backdrop inside the card as it is", arguments: [0.0, 12])
    func blurredCaptureSurvivesShadow(cornerRadius: Double) async throws {
        // A window capture with a transparent margin, where the backdrop shows through.
        var window = try RenderRaster(width: 160, height: 120)
        window.fill(PixelRect(x: 20, y: 10, width: 120, height: 100), with: RGBA(r: 220, g: 40, b: 40))
        let store = ImageStore()
        let asset = await store.insert(
            try ImageDecoder.canonicalize(#require(window.makeImage())), origin: .imported)
        var pixels: [[UInt8]] = []
        for shadow in [nil, Presentation.Shadow(radius: 8, offsetY: 4, opacity: 0.5)] {
            var document = Document(asset: asset)
            document.presentation = Presentation(
                background: .blurredCapture, padding: 32, cornerRadius: cornerRadius, shadow: shadow)
            let output = try await PrivacyRenderer(store: store).render(document, scale: 1)
            let raster = try RenderRaster(image: output)
            // In the margin, well inside the card.
            let start = (92 * raster.width + 46) * 4
            pixels.append(Array(raster.bytes[start..<start + 4]))
        }
        #expect(pixels[0] == pixels[1], "\(pixels)")
        #expect(pixels[0][3] > 60, "the backdrop is there at all")
    }

    @Test("BoundarySnap tightens a rough padded selection onto a high-contrast UI card")
    func boundarySnapTightensCard() throws {
        var raster = try RenderRaster(width: 400, height: 300)
        raster.fill(raster.bounds, with: RGBA(r: 245, g: 245, b: 248))
        let card = PixelRect(x: 100, y: 70, width: 180, height: 140)
        raster.fill(card, with: RGBA(r: 28, g: 32, b: 40))
        let image = try #require(raster.makeImage())

        // Rough selection padded 18 px outside each side of the dark card.
        let rough = PixelRect(x: 82, y: 52, width: 216, height: 176)
        let snapped = try #require(BoundarySnap.tightenedRect(around: rough, in: image))
        #expect(snapped == card)

        // Flat solid image has no edges: returns nil cleanly.
        var flat = try RenderRaster(width: 200, height: 200)
        flat.fill(flat.bounds, with: RGBA(r: 120, g: 120, b: 120))
        let flatImage = try #require(flat.makeImage())
        #expect(
            BoundarySnap.tightenedRect(around: PixelRect(x: 20, y: 20, width: 100, height: 100), in: flatImage) == nil)
    }
}
