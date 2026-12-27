import Domain
import Features
import Foundation
import Imaging

/// User-visible names for editor values. Every string lives in the "Editor" table
/// (Editor.xcstrings) with English and pt-BR translations.
enum EditorStrings {
    /// Names of copy formats: code and CSS identifiers, the same in every language.
    static func name(_ format: ColorFormat) -> String {
        switch format {
        case .hex: "HEX"
        case .cssRGB: "CSS rgb()"
        case .cssHSL: "CSS hsl()"
        case .hsb: "HSB"
        case .normalizedRGB: "RGB 0–1"
        case .swiftUI: "SwiftUI"
        case .uiKit: "UIKit"
        case .appKit: "AppKit"
        case .android: "Android"
        case .oklch: "OKLCH"
        }
    }

    static func name(_ appearance: TextAppearance) -> String {
        switch appearance {
        case .standard: String(localized: "Standard", table: "Editor")
        case .rounded: String(localized: "Rounded", table: "Editor")
        case .monospaced: String(localized: "Monospaced", table: "Editor")
        case .outlined: String(localized: "Outlined", table: "Editor")
        case .boxed: String(localized: "Boxed", table: "Editor")
        case .roundedBoxed: String(localized: "Rounded Box", table: "Editor")
        case .monospacedBoxed: String(localized: "Monospaced Box", table: "Editor")
        }
    }

    static func name(_ tool: EditorTool) -> String {
        switch tool {
        case .select: String(localized: "Select", table: "Editor")
        case .hand: String(localized: "Pan", table: "Editor")
        case .crop: String(localized: "Crop", table: "Editor")
        case .text: String(localized: "Text", table: "Editor")
        case .arrow: String(localized: "Arrow", table: "Editor")
        case .line: String(localized: "Line", table: "Editor")
        case .rectangle: String(localized: "Rectangle", table: "Editor")
        case .ellipse: String(localized: "Ellipse", table: "Editor")
        case .freehand: String(localized: "Pen", table: "Editor")
        case .highlighter: String(localized: "Highlighter", table: "Editor")
        case .step: String(localized: "Numbered Step", table: "Editor")
        case .redact: String(localized: "Redact (secure, solid)", table: "Editor")
        case .blur: String(localized: "Blur (cosmetic, not secure)", table: "Editor")
        case .pixelate: String(localized: "Pixelate (cosmetic, not secure)", table: "Editor")
        case .erase: String(localized: "Erase (cosmetic, not secure)", table: "Editor")
        case .spotlight: String(localized: "Spotlight", table: "Editor")
        case .magnifier: String(localized: "Magnifier", table: "Editor")
        case .loupe: String(localized: "Loupe", table: "Editor")
        case .ruler: String(localized: "Ruler", table: "Editor")
        case .colorPicker: String(localized: "Color Picker", table: "Editor")
        }
    }

    static func symbol(_ tool: EditorTool) -> String {
        switch tool {
        case .select: "cursorarrow"
        case .hand: "hand.raised"
        case .crop: "crop"
        case .text: "textformat"
        case .arrow: "arrow.up.right"
        case .line: "line.diagonal"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .freehand: "scribble"
        case .highlighter: "highlighter"
        case .step: "1.circle"
        case .redact: "rectangle.fill"
        case .blur: "drop"
        case .pixelate: "square.grid.3x3"
        case .erase: "eraser"
        case .spotlight: "light.max"
        case .magnifier: "plus.magnifyingglass"
        case .loupe: "scope"
        case .ruler: "ruler"
        case .colorPicker: "eyedropper"
        }
    }

    /// Tooltip: the name plus its single-key shortcut.
    static func help(_ tool: EditorTool) -> String {
        let key = String(tool.shortcutKey).uppercased()
        return String(localized: "\(name(tool)) (\(key))", table: "Editor")
    }

    static func name(_ kind: EditorItemKind) -> String {
        switch kind {
        case .text: String(localized: "Text", table: "Editor")
        case .arrow: String(localized: "Arrow", table: "Editor")
        case .line: String(localized: "Line", table: "Editor")
        case .rectangle: String(localized: "Rectangle", table: "Editor")
        case .ellipse: String(localized: "Ellipse", table: "Editor")
        case .freehand: String(localized: "Drawing", table: "Editor")
        case .highlighter: String(localized: "Highlight", table: "Editor")
        case .step: String(localized: "Step", table: "Editor")
        case .image: String(localized: "Image", table: "Editor")
        case .redaction: String(localized: "Redaction", table: "Editor")
        case .blur: String(localized: "Blur", table: "Editor")
        case .pixelate: String(localized: "Pixelation", table: "Editor")
        case .erase: String(localized: "Erase", table: "Editor")
        case .spotlight: String(localized: "Spotlight", table: "Editor")
        case .magnifier: String(localized: "Magnifier", table: "Editor")
        }
    }

    static func symbol(_ kind: EditorItemKind) -> String {
        switch kind {
        case .text: "textformat"
        case .arrow: "arrow.up.right"
        case .line: "line.diagonal"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .freehand: "scribble"
        case .highlighter: "highlighter"
        case .step: "1.circle"
        case .image: "photo"
        case .redaction: "rectangle.fill"
        case .blur: "drop"
        case .pixelate: "square.grid.3x3"
        case .erase: "eraser"
        case .spotlight: "light.max"
        case .magnifier: "plus.magnifyingglass"
        }
    }

    /// "Arrow 2", or "Step 3" using the step's own number.
    static func label(_ item: EditorListItem) -> String {
        if let number = item.stepNumber {
            return String(localized: "Step \(number)", table: "Editor")
        }
        return String(localized: "\(name(item.kind)) \(item.ordinal)", table: "Editor")
    }

    /// Text badge so security never depends on color or icon alone (RED-04, UX-01).
    static func securityBadge(_ kind: EditorItemKind) -> String? {
        if kind.isSecure { return String(localized: "Secure", table: "Editor") }
        if kind.isCosmetic { return String(localized: "Not secure", table: "Editor") }
        return nil
    }

    static func name(_ mode: OCRTextMode) -> String {
        switch mode {
        case .raw: String(localized: "Exact", table: "Editor")
        case .normalizedWhitespace: String(localized: "Single Line", table: "Editor")
        case .preserveLineBreaks: String(localized: "Keep Line Breaks", table: "Editor")
        }
    }

    static func name(_ alignment: EditorAlignment) -> String {
        switch alignment {
        case .left: String(localized: "Align Left", table: "Editor")
        case .horizontalCenter: String(localized: "Align Centers Horizontally", table: "Editor")
        case .right: String(localized: "Align Right", table: "Editor")
        case .top: String(localized: "Align Top", table: "Editor")
        case .verticalCenter: String(localized: "Align Centers Vertically", table: "Editor")
        case .bottom: String(localized: "Align Bottom", table: "Editor")
        }
    }

    static func symbol(_ alignment: EditorAlignment) -> String {
        switch alignment {
        case .left: "align.horizontal.left"
        case .horizontalCenter: "align.horizontal.center"
        case .right: "align.horizontal.right"
        case .top: "align.vertical.top"
        case .verticalCenter: "align.vertical.center"
        case .bottom: "align.vertical.bottom"
        }
    }

    static func payloadKind(_ kind: QRPayload.Kind) -> String {
        switch kind {
        case .text: String(localized: "Text", table: "Editor")
        case .webURL: String(localized: "Web link", table: "Editor")
        case .otherScheme(let scheme): String(localized: "Link (\(scheme)), not opened by Recortia", table: "Editor")
        case .wifi: String(localized: "Wi-Fi settings, not applied by Recortia", table: "Editor")
        case .payment: String(localized: "Payment request, not opened by Recortia", table: "Editor")
        case .binary: String(localized: "Binary data", table: "Editor")
        }
    }

    /// Nonblocking status text. Content-free: never includes recognized text, payloads, or paths.
    static func message(_ notice: EditorNotice) -> String {
        switch notice {
        case .noTextFound: String(localized: "No text found. The clipboard was not changed.", table: "Editor")
        case .recognitionLanguagesUnavailable:
            String(
                localized:
                    "English or Portuguese text recognition is unavailable on this Mac.",
                table: "Editor")
        case .textCopied: String(localized: "Text copied.", table: "Editor")
        case .copyFailed: String(localized: "Could not copy the text.", table: "Editor")
        case .recognitionFailed: String(localized: "Recognition failed.", table: "Editor")
        case .recognitionDiscarded:
            String(localized: "The image changed during recognition. Run it again.", table: "Editor")
        case .recognitionInvalidated:
            String(localized: "The image changed, so earlier results were cleared.", table: "Editor")
        case .noQRCodeFound: String(localized: "No QR code found.", table: "Editor")
        case .payloadCopied: String(localized: "QR content copied.", table: "Editor")
        case .linkNotAllowed: String(localized: "Only web links (http or https) can be opened.", table: "Editor")
        case .colorCopied: String(localized: "Color copied.", table: "Editor")
        case .previewNotReady: String(localized: "The preview is updating. Try again in a moment.", table: "Editor")
        case .previewFailed: String(localized: "The preview could not be rendered.", table: "Editor")
        case .arrowGeometryRefused:
            String(
                localized: "That arrow change could not be applied. Try another bend, endpoint or line width.",
                table: "Editor")
        case .redactionRefused:
            String(
                localized: "This redaction cannot be mapped onto the image safely, so it was not added.",
                table: "Editor")
        // The alert's wording, shown inline: one mapping for both.
        case .importFailed(let failure): UserMessage.importFailure(failure).detail
        case .pinned: String(localized: "Pinned.", table: "Editor")
        case .pinFailed(let error):
            switch error {
            case .limitReached: String(localized: "You can keep up to 5 pins. Close one first.", table: "Editor")
            case .memoryBudgetExceeded:
                String(localized: "The pins already use their memory budget. Close a pin first.", table: "Editor")
            case .renderFailed: String(localized: "The pin could not be rendered.", table: "Editor")
            case .staleDocument: String(localized: "The image changed while pinning. Try again.", table: "Editor")
            }
        case .pinsInvalidated(let count):
            String(localized: "Redactions changed, so \(count) older pins were closed.", table: "Editor")
        case .exported(let outcome): exportMessage(outcome)
        case .automaticExportFailed(let failure):
            // The alert's title and detail: one step of an automatic batch failed, so the notice
            // never says that nothing was exported.
            "\(UserMessage.export(failure).title). \(UserMessage.export(failure).detail)"
        case .noPreferredFolder:
            String(localized: "No save folder is set. Choose one in Settings › Export.", table: "Editor")
        case .undoHistoryTrimmed:
            String(localized: "The oldest undo steps were discarded to limit memory use.", table: "Editor")
        case .sensitiveTextMasked(0):
            String(
                localized:
                    "No e-mail addresses or phone numbers were found to mask. Check the image before you share it.",
                table: "Editor")
        case .sensitiveTextMasked(let count):
            String(
                localized:
                    "Masked \(count) e-mail addresses or phone numbers. Check the image for anything else before you share it.",
                table: "Editor")
        case .maskingFailed:
            String(
                localized:
                    "Automatic masking did not finish, so nothing was masked. Check the image before you share it.",
                table: "Editor")
        case .maskingInProgress:
            String(
                localized: "Masking e-mail addresses and phone numbers. Try again when it finishes.", table: "Editor")
        case .coverUnfinished:
            String(localized: "Finish drawing the covered area, then try again.", table: "Editor")
        case .textRedactionInProgress:
            String(localized: "Finding the text to cover. Try again when it finishes.", table: "Editor")
        case .textLinesCovered(let count): String(localized: "Covered \(count) lines of text.", table: "Editor")
        case .textRedactionKeptArea:
            String(localized: "No text lines were found, so the whole area stays covered.", table: "Editor")
        case .autoTrimNoChange:
            String(localized: "No uniform outer margin was found to trim.", table: "Editor")
        }
    }

    static func name(_ stepStyle: Annotation.StepStyle) -> String {
        switch stepStyle {
        case .filled: String(localized: "Filled", table: "Editor")
        case .outlined: String(localized: "Outlined", table: "Editor")
        }
    }

    static func name(_ alignment: FramingAlignment) -> String {
        switch alignment {
        case .topLeft: String(localized: "Top Left", table: "Editor")
        case .top: String(localized: "Top", table: "Editor")
        case .topRight: String(localized: "Top Right", table: "Editor")
        case .left: String(localized: "Left", table: "Editor")
        case .center: String(localized: "Center", table: "Editor")
        case .right: String(localized: "Right", table: "Editor")
        case .bottomLeft: String(localized: "Bottom Left", table: "Editor")
        case .bottom: String(localized: "Bottom", table: "Editor")
        case .bottomRight: String(localized: "Bottom Right", table: "Editor")
        }
    }

    /// The canvas while automatic masking runs.
    static var maskingPlaceholder: String {
        String(localized: "Masking e-mail addresses and phone numbers…", table: "Editor")
    }

    /// "Not available on this Mac: English, Portuguese" with language names in the user's locale.
    static func unavailableLanguages(_ codes: [String]) -> String {
        let names = codes.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 }
        let list = ListFormatter.localizedString(byJoining: names)
        return String(localized: "Not available on this Mac: \(list)", table: "Editor")
    }

    static func exportMessage(_ outcome: ExportOutcome) -> String {
        switch outcome {
        case .copied: String(localized: "Image copied.", table: "Editor")
        case .printed: String(localized: "Image sent to the print panel.", table: "Editor")
        case .saved: String(localized: "Image saved.", table: "Editor")
        case .dragged: String(localized: "Image delivered.", table: "Editor")
        case .uploaded: String(localized: "Image uploaded to GitHub.", table: "Editor")
        case .alreadyCompleted:
            String(localized: "The export had already finished and cannot be undone.", table: "Editor")
        case .canceled: String(localized: "Export canceled. Nothing was written.", table: "Editor")
        case .rejectedBusy: String(localized: "Another export is still running.", table: "Editor")
        case .failed(let failure): exportFailure(failure)
        }
    }

    static func exportFailure(_ failure: ExportFailure) -> String {
        switch failure {
        // Worded as the alert words them; the rest say that this one write did not happen.
        case .busy, .upload: UserMessage.export(failure).detail
        case .renderFailed, .encodeFailed:
            String(localized: "Nothing was exported: the image could not be rendered.", table: "Editor")
        case .budgetExceeded: String(localized: "Nothing was exported: the image is too large.", table: "Editor")
        case .clipboardFailed:
            String(localized: "The image could not be copied.", table: "Editor")
        case .printFailed: String(localized: "The image could not be sent to the print panel.", table: "Editor")
        case .accessDenied:
            String(localized: "Nothing was saved: Recortia cannot write to that folder.", table: "Editor")
        case .destinationExists: String(localized: "Nothing was saved: a file with that name exists.", table: "Editor")
        case .nameTooLong:
            String(localized: "Nothing was saved: the file name is too long for that folder.", table: "Editor")
        case .diskFull: String(localized: "Nothing was saved: the disk is full.", table: "Editor")
        case .volumeUnavailable: String(localized: "Nothing was saved: the volume is not available.", table: "Editor")
        case .staleDocument:
            String(localized: "Nothing was exported: the image changed meanwhile. Try again.", table: "Editor")
        case .system(let code):
            String(localized: "Nothing was exported: the system reported error \(code).", table: "Editor")
        case .leftover(let name):
            String(
                localized:
                    "The save did not finish and left “\(name)” in the folder. Check it, and delete it if you do not need it.",
                table: "Editor")
        case .maskingUnfinished:
            String(localized: "Nothing was exported: automatic masking did not finish.", table: "Editor")
        }
    }
}
