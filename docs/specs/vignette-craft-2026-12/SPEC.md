# Vignette Craft Spec (`v0.22.0`)

## 1. Expert Engineering Framing & Primary Sources

### What a Top Specialist Would Add Beyond the Prompt
- **WCAG 2.2 SC 1.4.11 Non-text Contrast Halo:** Simply painting an arbitrary gray shadow fails on mid-tone surfaces. Instead, select the high-contrast achromatic pole (`.white` vs `.black`) maximizing WCAG relative-luminance contrast (`L_max = (L_stroke + 0.05) / 0.05` vs `1.05 / (L_stroke + 0.05)`), which guarantees >= `4.58:1` adjacent contrast (exceeding WCAG 2.2 SC 1.4.11 `3:1`) for every sRGB color, and draw the halo inside the annotation's single `beginTransparencyLayer` when `opacity < 1` so overlaps never darken.
- **Affine-Safe Curve Fitting (`ArrowFit`):** Rather than inventing a second curved-arrow representation or leaving freehand-curved arrows non-editable, fit freehand pointer trails directly into `Annotation.Kind.arrow(start:end:control:head:)`. Computing peak signed perpendicular chord deviation projects an orthogonal quadratic control point (`ArrowCurve.control`) so `start != control != end`, guaranteeing symmetrical head trimming in `ArrowLayout` for single, double, open, and plain heads while auto-straightening minor hand jitter `< 8.0` doc points to `control = nil`.
- **Fail-Closed Bounded Stitched Composition (`SEC-43` / Metadata Hygiene):** Never resolve library symlinks, never touch unredacted source images, decode every frame lazily within an explicit `autoreleasepool` under a pinned `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` root descriptor, compute integral pixel cell origins preserving `1:1` pixels (`maxOutputSide = 8192`) for maximum vision-reader legibility, and route output exclusively through `ExportEncoder` + `ExportContainerFilter` (zero PNG ancillary metadata chunks) and `POSIXFileSystem.save`.
- **Sanitized Problem Reporting (`ProblemReportURL`):** Prefill only coarse version tokens (`CFBundleShortVersionString`, integer build, `OperatingSystemVersion`) and a boolean indicating whether diagnostics logging is active—never user paths, hostnames, preferences, or capture contents—and validate through `ExternalLinkPolicy.canOpen`.

### Raw Primary Materials
1. `petekp/vignette` (MIT) raw Swift sources: `Sources/HandStroke.swift`, `Sources/MarkStyle.swift`, `Sources/AppDelegate+Stitch.swift`, `Sources/Stitch.swift`.
2. W3C WCAG 2.2 Understanding SC 1.4.11 Non-text Contrast & Relative Luminance normative definitions.
3. Apple Core Graphics (`CGContext`, transparency layers, `CTFont`/`CTLine`) and ImageIO PNG chunk semantics.
4. Recortia `origin/main` (`e79db58`, v0.21.0) contracts: `AnnotationRenderer.swift`, `ArrowLayout.swift`, `LibraryPDFExporter.swift`, `LibraryStore.swift`, `MaskingAdmissionTests.swift`, `AGENTS.md`.

### Methods & Tools
- Swift 6.0 strict concurrency & `#StrictMemorySafety` (`unsafe` scoping on C interop).
- CoreGraphics bitmap rendering & pixel luminance sampling.
- `DirectPNGEncoder` / `ExportContainerFilter` / `ContainerInspector` byte verification.
- `cccc` cognitive complexity audit + `mneves-prune-tests` test-value filtering.
- `verify-tla.py --tlc`, `scripts/check.sh --unsigned`, `gitleaks`, `trivy`, fresh-context adversarial review.

### Falsification Criteria
1. Pixel luminance tests around rendered yellow/white/black/blue halo annotations against matching light and dark canvases must measure adjacent contrast >= `3.0:1`.
2. Legacy `Annotation.Style` JSON round-trips with `contrastOutline` off remain byte-identical to pre-`0.22.0` defaults.
3. Redacted regions remain opaque and unchanged (`RED-01`) regardless of halo toggle, fitted arrows, or attached notes.
4. `LibraryStitchExporter` rejects symlinked library roots, `..` traversal, oversized inputs, and produces PNG bytes with zero non-image ancillary chunks (`ContainerInspector`).
5. Every new public entry point on `EditorModel` is refused while `isMaskingPending == true` (`MaskingAdmissionTests`).

### 5-Year Hindsight & Explicit Exclusions
- Keeping `contrastOutline: Bool?` (omitted when off), reusing `Annotation.Kind.arrow` + `Annotation.Kind.text`, and separating `StitchLayout` (`Domain`) / `StitchImageRenderer` (`Imaging`) / `LibraryStitchExporter` (`MacPlatform`) avoids schema breaks or duplicated encoders five years from now.
- Out of scope per `AGENTS.md`: no `com.apple.screencapture` mutation, no passive folder watching, no audio/mic capture, no local LLM bundling, no removable sidecar metadata over unredacted pixels, and no silent FR-16 automation.
