import CoreGraphics
import Domain
import Foundation
import Imaging
import MacPlatform

// OCR and QR (FR-08, OCR-02). Both read a fresh sanitized base render, never raw assets. Results
// are accepted only for the exact request identity; a later edit or redaction discards them. Text
// reaches the clipboard only through the explicit copy calls, and a QR link opens only through
// `openQRPayload`, which the view calls from a button click with the payload it displayed.
extension EditorModel {
    /// Recognizes text in the sanitized base; within `region` (document space) when given, else
    /// within the crop when one is set, else the whole canvas.
    public func recognizeText(in region: Rect<DocumentSpace>? = nil) async {
        guard !isClosed else { return }
        guard admitsAction(explaining: true) else { return }
        recognitionTask?.cancel()
        let request = UUID()
        let started = environment.clock.uptime()
        recognitionRequest = request
        recognition = .running
        recognizedResult = nil
        let identity = session.requestIdentity()
        let document = session.document
        let area = region ?? (document.crop != nil ? document.contentRect : nil)
        let renderer = environment.renderer
        let textRecognition = environment.textRecognition
        let begun = noticeSerial
        let task = Task { [weak self] in
            let outcome: Result<(OCRResult, AffineMap<SourcePixelSpace, DocumentSpace>), any Error>
            var unavailable: [String]?
            do {
                try Task.checkCancellation()
                let base = try await renderer.renderBase(document, scale: 1)
                try Task.checkCancellation()
                let (image, toDocument) = try Self.crop(base, to: area, canvas: document.canvasSize)
                guard let self else { return }
                let (languages, missing) = await self.preferredLanguages()
                try Task.checkCancellation()
                unavailable = missing
                let result = try await textRecognition.recognize(image, languages: languages)
                outcome = .success((result, toDocument))
            } catch {
                outcome = .failure(error)
            }
            guard let self, !self.isClosed else { return }
            if Task.isCancelled {
                if self.recognitionRequest == request {
                    self.recognitionRequest = nil
                    self.recognitionTask = nil
                    if self.recognition == .running { self.recognition = .idle }
                }
                return
            }
            guard self.recognitionRequest == request else { return }
            self.recognitionRequest = nil
            self.recognitionTask = nil
            guard self.session.accepts(identity) else {
                self.droppedResultCount += 1
                self.recognition = .idle
                self.post(.recognitionDiscarded, begun: begun)
                return
            }
            if let unavailable {
                self.unavailableRecognitionLanguages = unavailable
                if !unavailable.isEmpty { self.post(.recognitionLanguagesUnavailable, begun: begun) }
            }
            let duration = self.environment.clock.uptime() - started
            switch outcome {
            case .success((let result, let toDocument)):
                self.environment.diagnostics?.record(
                    .textRecognitionFinished(lines: result.lines.count, duration: duration))
                guard !result.isEmpty else {
                    self.recognition = .noText
                    self.post(.noTextFound, begun: begun)
                    return
                }
                self.recognizedResult = result
                let lines = result.lines.map {
                    EditorOCRLine(text: $0.text, confidence: $0.confidence, box: toDocument.apply($0.box))
                }
                self.recognition = .recognized(lines: lines, languages: result.languages)
            case .failure:
                self.environment.diagnostics?.record(.textRecognitionFailed(duration: duration))
                self.recognition = .failed
                self.post(.recognitionFailed, begun: begun)
            }
        }
        recognitionTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    public func recognizedText(mode: OCRTextMode) -> String? {
        guard case .recognized = recognition, let result = recognizedResult else { return nil }
        let text = result.text(mode: mode)
        return text.isEmpty ? nil : text
    }

    /// Copies recognized text as plain text. With no text the clipboard is left untouched.
    @discardableResult
    public func copyRecognizedText(mode: OCRTextMode) -> Bool {
        guard let text = recognizedText(mode: mode) else {
            post(.noTextFound)
            return false
        }
        return copyText(text, success: .textCopied)
    }

    public func clearRecognition() {
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest = nil
        recognition = .idle
        recognizedResult = nil
    }

    /// English and Portuguese when the system offers them, else whatever it supports (FR-08),
    /// with the primary language from Settings first when the system still offers it, plus the
    /// preferred codes the system lacks. The caller publishes those only for a current request.
    func preferredLanguages() async -> (languages: [Locale.Language], unavailable: [String]) {
        let supported = await environment.textRecognition.supportedLanguages()
        environment.settings.forgetUnsupportedPrimaryRecognitionLanguage(supported: supported)
        return environment.settings.recognitionLanguages(supported: supported)
    }

    // MARK: QR

    /// Decodes QR codes in the sanitized base. Payloads are shown as untrusted data only.
    public func decodeQR() async {
        guard !isClosed else { return }
        guard admitsAction(explaining: true) else { return }
        qrTask?.cancel()
        let request = UUID()
        let started = environment.clock.uptime()
        qrRequest = request
        qr = .running
        let identity = session.requestIdentity()
        let document = session.document
        let renderer = environment.renderer
        let qrDecoder = environment.qrDecoder
        let begun = noticeSerial
        let task = Task { [weak self] in
            let outcome: Result<[QRPayload], any Error>
            do {
                try Task.checkCancellation()
                let base = try await renderer.renderBase(document, scale: 1)
                try Task.checkCancellation()
                outcome = .success(try await qrDecoder.decode(base))
            } catch {
                outcome = .failure(error)
            }
            guard let self, !self.isClosed else { return }
            if Task.isCancelled {
                if self.qrRequest == request {
                    self.qrRequest = nil
                    self.qrTask = nil
                    if self.qr == .running { self.qr = .idle }
                }
                return
            }
            guard self.qrRequest == request else { return }
            self.qrRequest = nil
            self.qrTask = nil
            guard self.session.accepts(identity) else {
                self.droppedResultCount += 1
                self.qr = .idle
                self.post(.recognitionDiscarded, begun: begun)
                return
            }
            let duration = self.environment.clock.uptime() - started
            switch outcome {
            case .success(let payloads):
                self.environment.diagnostics?.record(.qrDecodingFinished(codes: payloads.count, duration: duration))
                if payloads.isEmpty {
                    self.qr = .noCode
                    self.post(.noQRCodeFound, begun: begun)
                } else {
                    self.qr = .decoded(payloads)
                }
            case .failure:
                self.environment.diagnostics?.record(.qrDecodingFailed(duration: duration))
                self.qr = .failed
                self.post(.recognitionFailed, begun: begun)
            }
        }
        qrTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    public var qrPayloads: [QRPayload] {
        if case .decoded(let payloads) = qr { return payloads }
        return []
    }

    /// Whether the payload at `index` is a web link the policy allows opening after a click.
    public func canOpenQRPayload(at index: Int) -> Bool {
        guard qrPayloads.indices.contains(index), case .webURL(let url) = qrPayloads[index].kind else { return false }
        return ExternalLinkPolicy.canOpen(url)
    }

    /// Copies a payload's text. Binary payloads have no text and are not copied.
    @discardableResult
    public func copyQRPayload(at index: Int) -> Bool {
        guard qrPayloads.indices.contains(index), let text = qrPayloads[index].string, !text.isEmpty else {
            post(.copyFailed)
            return false
        }
        return copyText(text, success: .payloadCopied)
    }

    /// Opens an http(s) payload; call only from an explicit click, passing the payload the view
    /// displayed. If the payloads changed since (a new decode, a clear), nothing opens, so a click
    /// can never follow a link the user did not see. Everything else is refused.
    @discardableResult
    public func openQRPayload(_ displayed: QRPayload, at index: Int) -> Bool {
        guard canOpenQRPayload(at: index), qrPayloads[index] == displayed,
            case .webURL(let url) = qrPayloads[index].kind
        else {
            post(.linkNotAllowed)
            return false
        }
        return environment.links.open(url)
    }

    public func clearQR() {
        qrTask?.cancel()
        qrTask = nil
        qrRequest = nil
        qr = .idle
    }

    /// Stops reading that is still running, such as when the screen locks. Finished results stay, and so
    /// do the whole cover and the plain highlight that wait for their lines. Automatic masking goes on:
    /// until it ends, nothing leaves the editor.
    public func cancelRecognition() {
        stopTextRedaction()
        highlightSnapTask?.cancel()
        if recognition == .running { clearRecognition() }
        if qr == .running { clearQR() }
    }

    /// Completed results belong to one revision; in-flight requests reject edits on arrival.
    func invalidateCompletedRecognition() -> Bool {
        var cleared = false
        switch recognition {
        case .recognized, .noText:
            clearRecognition()
            cleared = true
        case .idle, .running, .failed:
            break
        }
        switch qr {
        case .decoded, .noCode:
            clearQR()
            cleared = true
        case .idle, .running, .failed:
            break
        }
        return cleared
    }

    // MARK: Helpers

    func copyText(_ text: String, success: EditorNotice) -> Bool {
        let ok = environment.textClipboard.writePlainText(text)
        post(ok ? success : .copyFailed)
        return ok
    }

    enum CropError: Error { case empty }

    /// Crops a canvas-sized base to `area` (document space), returning the image and the map from
    /// its pixels back to document space (recognized boxes use it).
    static func crop(_ image: CGImage, to area: Rect<DocumentSpace>?, canvas: Size<DocumentSpace>) throws
        -> (CGImage, AffineMap<SourcePixelSpace, DocumentSpace>)
    {
        let sx = canvas.width > 0 ? Double(image.width) / canvas.width : 1
        let sy = canvas.height > 0 ? Double(image.height) / canvas.height : 1
        guard let area else { return (image, .scale(x: 1 / sx, y: 1 / sy)) }
        let pixels = Rect<SourcePixelSpace>(
            x: area.minX * sx, y: area.minY * sy, width: area.width * sx, height: area.height * sy)
        guard let covered = try PixelRect.covering(pixels, within: PixelSize(width: image.width, height: image.height)),
            let cropped = image.cropping(
                to: CGRect(x: covered.x, y: covered.y, width: covered.width, height: covered.height))
        else { throw CropError.empty }
        let toDocument = AffineMap<SourcePixelSpace, SourcePixelSpace>
            .translation(dx: Double(covered.x), dy: Double(covered.y))
            .then(AffineMap<SourcePixelSpace, DocumentSpace>.scale(x: 1 / sx, y: 1 / sy))
        return (cropped, toDocument)
    }
}
