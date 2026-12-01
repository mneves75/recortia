# Capability inventory — 2026-10-14

## Evidence boundary

This inventory lists capabilities that macOS screenshot utilities commonly offer, taken from
public product documentation and read-only inspection of installed app bundles, and records
Recortia's status for each. No third-party app was launched, nothing was copied, and no
proprietary code or algorithm was inferred. Recortia baseline when written: 0.11.0/build 18.

A second read-only pass on 2026-11-11 (bundle metadata and public pages of two installed reference
utilities) produced the proposal in `docs/specs/enhancement-plan-2026-11/plan.md`, which classifies
each gap below as fitting an approved requirement, needing a fresh decision, or excluded. This
inventory remains the per-capability status record.

A third pass on 2026-11-20, authorized by the owner on 2026-11-19, decompiled one installed reference
utility's executable to learn how six capabilities behave (automatic scrolling, background-matched
erase, subject lift, edge snapping, automatic PNG/JPEG choice, upward scrolling). The app was not
launched, its preferences and containers were not read, and its bundle was not modified. The output
stays outside this repository; only capability descriptions in Recortia's own words enter the specs,
and no code, decompiled text, asset or wording is copied.

A fourth pass on 2026-11-30 reconciled this inventory with the 0.17.0 source tree and its gates
(`G-01`–`G-11`, see `docs/specs/reference-gap-2026-11/spec.md`). Rows marked implemented are code and
test evidence, not physical acceptance; physical, minimum-OS and release qualification remains in
`BACKLOG.json`.

Entry wording was updated on 2026-11-11 for the editor redesign (inspector tabs, toolbar menus,
seven Settings tabs). An existing capability below is code/contract evidence, not a newly passed
physical acceptance test. The full repository gate must recheck it; manual qualification remains in BACKLOG.json.

## Behavior coverage and gaps

| Capability | Recortia entry / implementation | Existing acceptance | Tour page / decision |
|---|---|---|---|
| Region, display, chosen window | Menu capture commands / CaptureCoordinator | CAP-01/02, GEO | Capture / existing |
| Timer, repeat region, cursor/shadow options | Menu and Settings › Capture | CAP-01 | Capture / existing |
| PNG/JPEG import, paste/drop | Menu / ImportCoordinator | IO-01 | Capture / existing |
| Vertical manual/automatic scroll | Scrolling Capture; automatic scrolling in Settings › Capture / ScrollSessionModel | SCR-01…04, PERM | Capture / existing, physical compatibility pending |
| Text, straight arrows, shapes, freehand, highlight, numbered steps | Editor / AnnotationRenderer; filled/outlined step styles and custom start number (G-09) | EDIT-01/02 | Editing / existing |
| Crop, resize, zoom/pan, selection, ordering, undo; Shift constraints | Editor / EditorModel; Shift keeps aspect/squares and snaps arrows to 45°; layers retain aspect; magnetic canvas/object guides with ⌘ bypass (G-06) | EDIT, GEO, EditorCompositionTests | Editing / existing |
| Secure opaque masks; cosmetic blur/pixelate/erase | Editor / RenderPrivacyRenderer; background-matched cosmetic erase (G-02) | RED-01…03 | Editing / preserve stronger source-pixel contract |
| Local text recognition, QR | Capture Text / editor recognition / Vision | OCR-01/02 | Recognition / existing, EN/PT-BR qualification |
| Pixel loupe, ruler, HEX/RGB sRGB | Editor toolbar Measure menu / PixelSampler; edge-to-edge pixel ruler scans sanitized base (G-04) | PIX-01, GEO | Recognition / existing |
| Multiple image layers, opacity, side-by-side | Editor composition / EditorModel+Composition | COMP-01, RED | Composition / existing |
| Background, padding, corners, shadow, spotlight, magnifier; alignment/inset | Editor inspector Image › Framing; nine-position alignment and inner mat inset (G-08); Effects menu for spotlight and magnifier / RenderEffects | COMP-01, RED | Composition / existing |
| Pins, opacity/zoom, sanitized Copy/Drag, reopen, upload link | Editor Pin; default opacity in Settings › General; Open in Editor, 50/100/200% zoom and validated Copy Link (G-10) / PinsModel and PinPanels | PIN-01, window-presence | Composition / existing, normal-level policy; opt-in Keep on Top |
| PNG clipboard, PNG/JPEG/HEIC atomic Save, Drag Out | Editor / ExportCoordinator and ShareSnapshot | EXP, RED | Sharing / existing |
| Automatic copy/save and opt-in upload | Settings / AppModel and GitHubUploader | NET-01, automatic-export | Sharing / GitHub only, before later edits |
| Shortcuts and native settings | Menu / shortcut recorder and SettingsWindowController (seven toolbar tabs) | UX-01, PERM | Shortcuts / existing |
| Curved arrows | Optional quadratic control, shared painted geometry, native Curved/Straight and Bend X/Y | 683-test development gate, stable CI and independent code/security + bilingual native acceptance pass | Development acceptance; physical input/release excluded; see curved-arrows/acceptance-verdict.md |
| Additional arrowhead styles | Existing filled head retained | No implementation gate yet | Gap: not implemented; curves do not establish other arrowhead styles |
| Straight line tool without arrowheads | Distinct endpoint-based line annotation, shared renderer, native toolbar/shortcut D | EDIT/GEO/RED focused regressions and bilingual annotations E2E pass | Source implemented; final acceptance pending |
| Saved annotation colors | Bounded sealed palette and native inspector controls | EDIT-01 / palette regressions | Bilingual native controls pass; final independent acceptance pending |
| Predefined text appearances | Seven typed font/outline/box appearances; native input and boxed-only background controls | EDIT/EXP/RED; independent code/security and source-blind native development acceptance recorded in text-appearance/decoration-acceptance-verdict.md | Development accepted; physical/minimum-OS/release qualification pending. Separate CAP-01 integration FAIL remains open. User-named saved presets are separate. |
| Hand-drawn annotation style | Explicitly deferred in SPEC | Not implemented | Gap: not implemented |
| Smart capture selection/snapping, frozen capture selection and capture aspect constraints | Editor guides and snapping exist (G-06); capture selection itself has no verified smart snapping | CAP/GEO extension needed | Gap: capture-side smart selection only |
| Average-area color | Color-picker inspector 1×1/3×3/5×5, encoded sRGB mean of the current sanitized preview; @concurrent bounded tile | PIX-01 extension and bilingual integrated E2E pass | Recognition / source verified; physical qualification pending |
| Text color, OKLCH, APCA contrast | No equivalent verified | PIX extension needed | Gap: not implemented; APCA must not be mislabeled WCAG AA |
| Horizontal scroll | Horizontal scrolling capture with byte-identical vertical stitching | SCR/GEO digest tests | Implemented; physical compatibility pending |
| Stroke smoothing / smart highlighter | Multiply-blended highlighter with opt-in text-line snap on sanitized pixels (G-07) | EDIT/RED corpus | Implemented; physical input pending |
| Rotate/flip | Rotate/flip editor commands with sanitized re-render | GEO/COMP/RED | Implemented; physical input pending |
| WebP/HEIC, multipage print | HEIC export (primary item + named `hvc1` tiles) and paginated tall-capture print; WebP remains a gap | IO/EXP/RED | HEIC/print implemented; WebP not implemented |
| Reusable presentation presets/image backgrounds | Named framing recipes and saved framing defaults; image backgrounds remain a gap | COMP/RED | Partial: recipes implemented, image backgrounds not |
| Auto Balance and presentation aspect/alignment controls | Opaque-content balance, aspect presets, nine-position alignment and inset mat | COMP/GEO/RED | Implemented; physical qualification pending |
| Quick-action thumbnail | Real editor and sanitized thumbnail after capture, shared suspension/expiry | editor-presentation/CAP | Implemented |
| Always-on-top/click-through pins | Normal-level switchable pins per ADR-007; opt-in Keep on Top floats (ADR-007 amendment), click-through with Unlock All recovery | PIN/window-presence/Space | Implemented |
| Editable persistent projects | In-memory documents, flattened public exports | PRIV/RED/IO threat model | Protected persistence decision, not implemented |
| Searchable screenshot history | No screenshot archive | PRIV | Prohibited automatic archive under current contract |
| URL schemes / integrations | FR-16 deferred | New automation consent tests | Protected integration design, not implemented |
| S3 sharing | FR-15 GitHub provider only | New NET provider suite | Protected provider/credentials design, not implemented |
| Cloud collaboration/comments/teams/protected links | No backend/accounts | New storage/network/security design | Protected architecture, not implemented |
| Video/GIF, audio, camera, keystrokes, Studio Mode | Screenshot-only product | New privacy/resource/permission design | Recording/audio/keylogging conflict; not implemented |
| Telemetry / startup network | Default offline | PRIV-01 | Explicitly excluded |

## Qualification and completion

This inventory does not establish parity with any other product. Every gap remains visibly
unfinished until an end-to-end implementation and its tests exist. Recortia's bounded inputs,
off-UI imaging, sanitized render graph and explicit capture sessions are its own implementation
decisions; preserve and measure them. Protected product changes require a concrete reviewed
safety decision. Marketing timings are not Recortia measurements. Do not convert either
limitation into a PASS.
