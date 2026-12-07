# Findings Detail (Medium and Above — Phase 5 Verified)

## `macplatform.library-store.load-thumbnail-bypasses-image-decoder` (MEDIUM)

### Trace
1. **entrypoint** — `RecortiaApp/Library/LibraryView.swift:239` (`LibraryThumbnail.body`): Opening the Library window in default grid view triggers `.task(id: item.relativePath)` calling `model.loadThumbnail(for: item, in: root)`.
2. **propagation** — `Packages/RecortiaKit/Sources/Features/LibraryModel.swift:79` (`LibraryModel.loadThumbnail(for:in:)`): Forwards extension-matched `LibraryItem` to `LibraryStore.loadThumbnail`.
3. **sink** — `Packages/RecortiaKit/Sources/MacPlatform/LibraryStore.swift:103` (`LibraryStore.loadThumbnail(for:in:maxPixelSize:)`): Passes up to 64 MiB of unvalidated file bytes directly to `CGImageSourceCreateWithData` and `CGImageSourceCreateThumbnailAtIndex` (line 111).

### Evidence
- `Packages/RecortiaKit/Sources/MacPlatform/LibraryStore.swift:29,192`: Extension-only admission (`png`, `jpg`, `jpeg`, `heic`).
- `Packages/RecortiaKit/Sources/MacPlatform/LibraryStore.swift:103-111`: Direct ImageIO decode without `DecodeFormat.sniff`, `DecodePNGStructure`, `DecodeJPEGStructure`, or `ImportLimits`.
- `Packages/RecortiaKit/Sources/MacPlatform/LibraryPDFExporter.swift:50`: Sibling reader decodes via `ImageDecoder.decode`.
- `docs/adr/0015-opt-in-local-library.md:36`: Requires library reads to decode through `ImageDecoder` / `ImportLimits`.

### Bounded Local Reproduction
- **Attacker perspective:** Lower-trust local user, synced folder source, or external app placing crafted `.png`/`.jpg`/`.jpeg`/`.heic` files in the library folder.
- **Payloads:** 35-byte 1×1 GIF89a named `.png`; 3,370-byte 1×1 TIFF named `.png`; 4,939-byte 40001×1000 PNG (>40 MP & >32,768 px); 2,147-byte PNG with 2 MiB `zTXt`; 5,204-byte PNG with 5 MiB `iCCP`; 15,445-byte PNG with 1,025 `tEXt` chunks.
- **Observed result:** All six payloads returned non-nil `CGImage` thumbnails from `CGImageSourceCreateThumbnailAtIndex` using `LibraryStore`'s exact options, whereas `ImageDecoder.decode` rejects all six.

### Remediation & Regression Case
Import `Imaging` in `LibraryStore.swift`, validate PNG/JPEG inputs through `DecodeFormat.sniff`, `DecodeContainerHeaders` (`decodableBytes` + `verifyImageData` / `DecodeJPEGStructure.header`), and `ImportLimits.check(pixelSize:)` before invoking ImageIO, and reject unvalidated formats fail-closed. Add regression tests in `LibraryStoreTests` proving GIF-as-PNG, TIFF-as-PNG, >32,768 px PNG, >4 MiB `iCCP`, and >1,024 `tEXt` chunks return `nil`.
