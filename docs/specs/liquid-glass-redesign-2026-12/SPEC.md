# Liquid Glass floating chrome (`0.23.0`, build 39)

Owner request (2026-12-09): a design closer to `petekp/vignette`, modern floating windows, macOS
Liquid Glass per the Apple HIG. This file records what was built, what was decided, and what the
evidence does and does not show.

## 1. What the reference actually does (read from source, 2026-12-09)

Read from `github.com/petekp/vignette` (MIT, `Sources/AnnotatorToolbarView.swift`,
`BackdropPanel.swift`, `CardView.swift`) and its site:

- It does **not** use `glassEffect` or `NSGlassEffectView`. Its toolbar "glass" is
  `.ultraThinMaterial` under a neutral grey tint (0.14 dark / 0.95 light at 72 %), a white top-light
  gradient stroke and a 0.5 pt dark outer hairline, shadow 0.35 / 14 / y 6, radius 12, continuous.
- The editor is borderless: the screenshot floats as a card over a blurred backdrop with a compact
  toolbar panel centred under it; recent screenshots are cards stacked at a screen edge.
- Motion: spring entrances (rise 8 pt, scale 0.94 to 1) scaled by a motion setting.

Apple's own guidance (HIG Materials; WWDC25 "Meet Liquid Glass"): Liquid Glass belongs to the
control layer floating above content, and the system glass becomes frostier under Reduce
Transparency and black/white with a border under Increase Contrast, automatically.

## 2. What Recortia ships

- `LiquidGlassSurface.swift`: a system `NSGlassEffectView` as the bottom sibling of a panel's
  content (borderless `HostingPanel`s, `DragChipPanel`). Never SwiftUI inside its `contentView`.
- `.floatingHUDStyle` (`DesignTokens.swift`): the reference's recipe (material, neutral tint, top
  rim, keyline) for SwiftUI pills; solid fill under Reduce Transparency, plain adaptive keyline
  under Increase Contrast. Shadows sit behind a `compositingGroup`.
- Editor: status, zoom and notice pills float over the canvas's bottom
  `EditorStatusBar.reservedHeight` (64 pt; `editor-zoom` measures the real strip at 43 pt with one
  notice line and 58 pt with two). The canvas reports it with
  `setViewportSize(_:backingScale:bottomInset:)`; Zoom to Fit, Zoom to Selection, 100 % and
  anchorless zooms centre above it. The partial-scroll banner keeps its own row (a tall image fits by
  height, so a floating banner would cover its top). Outer-only canvas shadow (even-odd clip).
- Focus Mode (`⌥⌘F`): reads the split items, saves the open columns, restores them; a manual column
  toggle discards the saved state.
- Sidebar and inspector stay opaque `windowBackgroundColor` (decisions 2026-11-20); the toolbar keeps
  system glass.

## 3. Decisions

| Decision | Chosen | Strongest rejected alternative | Why |
| --- | --- | --- | --- |
| Editor shell | Keep the titled `EditorWindowController` window with floating pills | Borderless floating editor plus a separate toolbar panel, as in the reference | Collides with FP-045 (bridged toolbar, 980 pt visibility), ADR-007 presence, `SpacePolicy` and remembered sizing; needs an ADR and owner sign-off. |
| Column material | Opaque (owner decision 2026-11-20) | `.ultraThinMaterial` columns (an earlier draft of this branch) | `cacheDisplay` drops vibrancy, so the appearance judge cannot see glass columns; reopening needs an owner TCC grant for a real capture. Inside one window a within-window material over the window background also adds almost nothing. |
| Press feedback | Native bordered controls | The reference's custom `TactileButtonStyle` | AGENTS.md prefers standard controls; they keep accessibility and system press states. |
| Panel entrance | No content animation; panels appear as AppKit orders them | SwiftUI spring entrance on content, as in the reference | A content fade would leave screenshots and appearance checks racing an animation. |

## 4. Evidence

Toolchain: Xcode 27.3 RC (27C47) in development mode (`TOOLCHAIN.json`); the stable baseline is not
installed, so this is development evidence; hosted CI selects the stable baseline.

- Full gate `./init.sh check --unsigned` on the tree committed as `38db600`: `check: all gates
  passed` (MacPlatform 215, Imaging 307, Features 611, Domain 161; 940 pt-BR strings; both Debug
  builds) — `.scratch/liquid-glass-0230/logs/check-lg-5.log`. Two earlier runs failed only on 60 s time limits while
  the host load average was about 450 with another gate running beside them; `FeaturesTests` alone
  passed 611/611 under the same load.
- Native E2E on `429674f`, console locked for the whole run: 59/73 per language. The 13
  owned-foreground-fixture failures are void by contract; the one real failure was the stale
  Effects assertion, fixed. `.scratch/liquid-glass-0230/e2e/20261209-043227-35035/`.
- Native E2E on `38db600`, console locked for the whole run: 59/73 per language, 0 real failures,
  14 void foreground-fixture scenarios. The fixed Effects assertion passed in both languages; the
  status strip is now judged as chrome and passed light and dark in `capture-editor` and
  `editor-notices` (dark: median luminance 0.013, 0.3 % near-white).
  `.scratch/liquid-glass-0230/e2e/20261209-045818-95689/`. The keyboard-driven Focus Mode and fit assertions in
  `editor-toolbar` sit after its foreground control and have not run yet; the same behaviour,
  driven without a key window, passed in `editor-zoom` in both languages
  (`.scratch/liquid-glass-0230/e2e/20261209-052308-58224/`): fit top 198 pt against 198 expected (220 without the
  inset), 100 % centred above the strip, and leaving Focus Mode at once restored the prior columns.
- Final tree `c80b23b` (after the big-change review below): full gate `check: all gates passed` on
  a clean tree (215/307/611/161; 940 pt-BR strings; both Debug builds) — `.scratch/liquid-glass-0230/logs/check-lg-11.log`.
  Full native E2E, console locked: 59/73 per language, 3,644 assertions each, 0 failures outside
  the 14 void foreground-fixture scenarios — `.scratch/liquid-glass-0230/e2e/20261209-054923-73719/`.
- Big-change `reviewer` pass (fresh context): PASS with two fixes, both in `c80b23b`. The 44 pt
  strip reservation was below the real strip (now measured and reserved at 64 pt; the obsolete
  `minHeight` is gone because the strip floats). The window-chooser and countdown checks built
  panels with a title-bar strip the shipped ones hide; they now use `CaptureUIController`'s
  factories. The inset clamp is now the same in both places.
- Independent read-only review in a fresh context found 4 important and 9 minor issues; all
  important ones and the minor ones listed in §2 are fixed in `38db600`.
- Security: distinct-model read-only review PASS (0 Critical/High/Medium; 2 Low: Library Undo
  Trash has no E2E in the unified toolbar, and the bottom-inset clamp is written two ways, which a
  240 pt minimum canvas makes unreachable); gitleaks 0 on the branch commits and sources; trivy 0
  HIGH/CRITICAL on the three `Package.resolved` manifests (no dependency changed).

## 5. Not shown by this evidence

- **On-screen glass:** `cacheDisplay` does not composite `NSGlassEffectView` or vibrancy, and no
  in-contract capture of the real compositor exists. Morning check on the installed build: Quick
  Actions, chooser, countdown, scrolling HUD, drag chip, pin strip and editor pills in light and
  dark, with Reduce Transparency and Increase Contrast on.
- Foreground-dependent scenarios (`editor-toolbar` with its ⌥⌘F path, `editor-menu`, `inspector-context`,
  `quick-actions`, `settings`, `capture-focus`, `editor-presentation`, `last-window`, …) need an
  unlocked idle console.
- The Library window has no E2E scenario: toolbar overflow at 820 pt and its dark rendering are
  unverified.
- Physical drag of the drag chip, VoiceOver, physical Spaces and displays.

## 6. Five years out

The column decision should be revisited with a real compositor capture (owner TCC grant for the E2E
app), which would also let `ChromeAppearance` judge true glass instead of its tint. A borderless
editor in the reference's style is a product decision for an ADR, not a restyle.
