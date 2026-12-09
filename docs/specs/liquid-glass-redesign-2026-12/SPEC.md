# Liquid Glass Redesign (`0.23.0`, Build 39) — Design Specification

## 1. Engineering Framing (First Principles)

1. **What top macOS craft demands beyond the request:** Unify every floating overlay, split column, toolbar, and media card into a coherent spatial hierarchy built on `macOS 26` native APIs (`NSGlassEffectView`, `.toolbarStyle(.unified)` / `.preference`, `.titlebarSeparatorStyle(.none)`, `.scrollEdgeEffectStyle(.soft)`), while preserving zero regressions on dark-mode contrast checks, keyboard ownership, Space policy, and pixel-level redaction isolation.
2. **Primary raw sources consulted:**
   - Apple macOS 26/27 SDK headers (`AppKit/NSGlassEffectView.h`, `AppKit/NSSplitViewItem.h`, Xcode Additional Documentation for AppKit & SwiftUI Liquid Glass design).
   - Recortia's own windowing & security contracts (`SpacePolicy.swift`, `AppPresence.swift`, `E2ESnapshot.swift`, `EditorCanvasView.swift`, `EditorRootView.swift`).
   - Open-source design inspiration from [`petekp/vignette`](https://github.com/petekp/vignette) (MIT): elevated rounded media cards, soft hairline keylines, compact floating pill chrome, and Focus Mode canvas workspace.
3. **Specific methods & invariants applied:**
   - `LiquidGlassSurface.swift` (`LiquidGlassBackdropView`, `LiquidGlassBackdropContainerController`): places `NSGlassEffectView` as a bottom sibling view (index `0`) inside an AppKit container rather than wrapping SwiftUI `NSHostingController.view` inside `NSGlassEffectView.contentView`.
   - `DesignTokens.swift`: standardized radii (`control = 8`, `card = 12`, `container = 14`, `panel = 20`, `pill = 999`), reduce-motion-safe springs (`DesignTokens.Motion.snappy`, `fluid`), adaptive `hairlineColor` / `hairlineNSColor`, `.floatingHUDStyle(...)`, and `.mediaCardBorder(...)`.
   - `EditorCanvasView.draw(_:)`: renders the ambient outer drop shadow strictly outside `canvas` using an `.evenOdd` clip mask (`bounds \ canvas`) so transparent checkerboard pixels inside `canvas` remain bit-identical (`appearance-contrast`).
4. **Independent verification & falsifiers:**
   - Verified by `ChromeAppearance` luminance/near-white-fill checks in Light and Dark mode (`<= 3%` fill), `editor-toolbar` (20/20 non-space toolbar items visible at `980 pt` without overflow), `editor-window-size` (`window.frame.height - content.frame.height > 40`), `onboarding` (5/5 zero-scroll pages in `en` and `pt-BR`), and `swift-format` + TLA+ + package suites.
   - Visually audited via rendered E2E Light & Dark PNGs.

## 2. Empirical `NSGlassEffectView` & `cacheDisplay` Findings

During verification under `E2ESnapshot.cacheDisplay` dynamic `.aqua -> .darkAqua` switching:

1. **NSGlassEffectView subview containment:** Hosting SwiftUI views inside `NSGlassEffectView.contentView` or applying `.glassEffect()` inside offscreen-snapshot-tested floating panels freezes light-mode foreground/button colors during `.darkAqua` swaps (`near-white fill > 3%`). Putting `NSGlassEffectView` behind a transparent sibling `contentContainer` (`LiquidGlassBackdropContainerController` / `LiquidGlassBackdropView`) renders real Tahoe glass on screen while preserving 100% accurate dynamic appearance propagation.
2. **NSSplitViewItem system glass wrappers:** Using `NSSplitViewItem(sidebarWithViewController:)` and `NSSplitViewItem(inspectorWithViewController:)` freezes light grouped-`Form` boxes (`18.4%`–`34.9%` near-white fill) and black sidebar text during dynamic dark mode snapshots. Using `NSSplitViewItem(viewController:)` paired with `.background(.ultraThinMaterial)` in SwiftUI (`EditorSidebarView`, `EditorInspectorView`) preserves frosted vibrancy and passes all `ChromeAppearance` light/dark gates (`0%` near-white fill).
3. **macOS 26 API floor:** `NSGlassEffectView.effectIsInteractive` is `@available(macos 27.0)` and must not be referenced while `MACOSX_DEPLOYMENT_TARGET` is `26.0`.

## 3. Five-Year Hindsight & Residual Boundaries

- Replacing `.ultraThinMaterial` in floating SwiftUI HUD pills and split columns with `NSGlassEffectView` directly in SwiftUI should only be considered if Apple resolves dark-appearance invalidation inside offscreen `cacheDisplay` snapshots or when `ChromeAppearance` exercises a live compositor capture pipeline.
- Interactive foreground focus scenarios (`editor-presentation`, `editor-menu`, interactive style pickers) require an unlocked console session (`IOConsoleLocked = No`) with no external IDE window holding foreground activation.
