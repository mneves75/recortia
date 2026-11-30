# Detailed Security Audit Findings (`SEC-28`–`SEC-34`)

## SEC-28 — Pin reopen could expose pixels invalidated by a newer secure mask while suspended (MEDIUM)

- **Verdict:** `confirmed` · **Remediation:** Fixed & Verified

- **Description:** PinsModel.reopenSession read pin.image and awaited async asset registration without rechecking cancellation, requestGeneration, live pin presence, privacyEpoch, or exportID after resuming, allowing a newer mask invalidation or Close All Pins during registration to still open the stale raster in a fresh editor.

- **Root Cause:** Missing post-await liveness and privacy-epoch verification in PinsModel.reopenSession.

- **Intended Behavior:** Reopening a pin must fail closed and release the newly registered asset if the pin was closed, cleared, or privacy-invalidated while registration was suspended.

- **Fix:** Capture requestGeneration, privacyEpoch, and exportID before suspension; reverify !Task.isCancelled and exact live pin match after await, releasing the registered asset on mismatch.

- **Verification:** Remediated: reopenSession returns nil and calls assets.release(info.id) on invalidation.

## SEC-29 — Unverified preferences could disable automatic redaction and be resealed by unrelated edits (MEDIUM)

- **Verdict:** `confirmed` · **Remediation:** Fixed & Verified

- **Description:** When SettingsStore loaded a tampered preferences blob failing HMAC verification, withoutSideEffectConsent cleared automatic export grants but kept the tampered autoRedactsSensitiveTextChoice, and any subsequent routine SettingsStore.update sealed the tampered privacy downgrade with a valid Keychain HMAC.

- **Root Cause:** SettingsStore did not fail closed on autoRedactsSensitiveText during unverifiedConsent or prevent unrelated updates from sealing an unverified privacy state.

- **Intended Behavior:** On unverifiedConsent, effective automatic redaction fails closed to enabled and unrelated updates leave the seal cleared until the owner explicitly reviews automatic redaction or resets preferences to defaults.

- **Fix:** Track unverifiedPrivacyChoice on SettingsStore; expose autoRedactsSensitiveTextEffective failing closed to true; refuse to seal in persist() while unverifiedPrivacyChoice is true until explicit autoRedactsSensitiveText change or resetToDefaults().

- **Verification:** Remediated: autoRedactsSensitiveTextEffective stays true, CaptureFollowUp forces masking, and unrelated updates keep sealKey nil until explicit owner review.

## SEC-30 — Close All Pins after pin insertion could suppress confirmed GitHub upload receipt (MEDIUM)

- **Verdict:** `confirmed` · **Remediation:** Fixed & Verified

- **Description:** AppModel.presentCapture previously passed preservesForeground from historical outcome.pinCreated, suppressing the ADR-006 confirmed upload alert even if Close All Pins removed the pin before result reporting; passive automatic pins also lacked .nonactivatingPanel when clicking Copy Link.

- **Root Cause:** Historical pinCreated flag suppressed upload alerts independently of live link-holder liveness.

- **Intended Behavior:** Suppress upload alerts only while a live thumbnail or live pin holds the validated upload URL, and make passive automatic pin panels nonactivating so Copy Link preserves foreground focus.

- **Fix:** Gate alert suppression exclusively on live thumbnailHoldsLink || pinHoldsLink, and configure passive automatic PinPanel with .nonactivatingPanel.

- **Verification:** Remediated: receipt suppressed strictly while live thumbnail or live pin holds the URL; resolves prior v0.16.0 BLOCK.

## SEC-31 — In-flight ScreenCaptureKit enumeration could repopulate invalidated window-list cache (LOW)

- **Verdict:** `confirmed` · **Remediation:** Fixed & Verified

- **Description:** ScreenCaptureService.fetchContent awaited backend.shareableContent() and unconditionally stored the snapshot into cachedContent even if invalidateContentCache() ran on display change, screen lock, or sleep while the query was suspended.

- **Root Cause:** Missing monotonic invalidation generation check before writing cachedContent.

- **Intended Behavior:** Any invalidation during an in-flight enumeration must prevent the stale snapshot from populating cachedContent.

- **Fix:** Add monotonic cacheGeneration incremented in invalidateContentCache() and require gen == cacheGeneration before caching.

- **Verification:** Remediated: cacheGeneration increments on every invalidation and stale fetches never populate cachedContent.

## SEC-32 — Magnified cosmetic erase or blur understated peak render memory budget (LOW)

- **Verdict:** `confirmed` · **Remediation:** Fixed & Verified

- **Description:** RenderEngine.checkBudget estimated magnifier scratch at 2 destination planes without accounting for RenderEffects.erase's simultaneous ring + output buffers or the magnifier's magnified transform factor for blur, allowing a 5K document with a large magnified erase to exceed the 384 MiB budget cap.

- **Root Cause:** checkBudget computed effect scratch only at the outer render transform instead of evaluating obfuscations under the magnifier transform.

- **Intended Behavior:** checkBudget must charge the live magnifier raster plus the peak obfuscation scratch under the exact magnifier transform and destination bounds.

- **Fix:** Factor maxEffectScratch(in:transform:) and invoke it for both outer outputBounds and each magnifier's magnifiedBounds/magnifiedMap, adding areaPixels + effectScratch.

- **Verification:** Remediated: checkBudget rejects the oversized magnified erase with RenderError.budgetExceeded.

## SEC-33 — System sleep left Quick Actions capture alive when auto-dismiss was set to Never (LOW)

- **Verdict:** `confirmed` · **Remediation:** Fixed & Verified

- **Description:** Policies.swift documented that system sleep clears a persistent Quick Actions thumbnail, but AppModel's .sleeping handler canceled capture, scrolling, and text copy without dismissing quickActionsUI.

- **Root Cause:** Missing quickActionsUI?.dismiss() call in AppModel's .sleeping branch.

- **Intended Behavior:** System sleep must dismiss and discard any held Quick Actions thumbnail and preview even when timeout is set to Never (manual).

- **Fix:** Call self?.quickActionsUI?.dismiss() inside the .sleeping handler in AppModel.swift.

- **Verification:** Remediated: .sleeping now calls self?.quickActionsUI?.dismiss().

## SEC-34 — Direct-byte pixel readers accepted padded/subimage providers and RGBX alpha in EdgeRuler (MEDIUM)

- **Verdict:** `confirmed` · **Remediation:** Fixed & Verified

- **Description:** RenderRaster.copyCanonicalPixels and EdgeRuler.measure checked bytesPerRow >= width * 4 and CFDataGetLength >= needed rather than exact tight packing (bytesPerRow == width * 4 && CFDataGetLength == width * height * 4), which could misread parent byte 0 on an off-origin CGImage.cropping(to:) subimage; EdgeRuler also read the ignored alpha byte of .noneSkipLast RGBX images.

- **Root Cause:** Loose length/stride comparison and .noneSkipLast inclusion on raw CFData fast paths.

- **Intended Behavior:** Direct CFData fast paths must require exact tight packing and explicit .premultipliedLast alpha (overflow-checked), falling back to CGContext draw on subimages or RGBX; TextLineRegions must materialize an owned canonical crop for off-origin sub-crops.

- **Fix:** Require bytesPerRow == width * 4 and CFDataGetLength == width * height * 4 (overflow-checked) in RenderRaster and EdgeRuler, restrict EdgeRuler direct path to .premultipliedLast, and materialize owned canonical crops in TextLineRegions.

- **Verification:** Remediated: exact tight-packing + overflow-checked arithmetic + .premultipliedLast requirement + owned canonical crop in TextLineRegions.

