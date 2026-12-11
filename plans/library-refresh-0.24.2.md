# Library refresh review, 0.24.2

Baseline `ab25741`, ADR-015. A selection should survive refreshing the same unchanged
capture. A new file occupying the same name must start unselected. Restoring from the
Trash must use the Library folder in which the action began.

## Evidence and design

1. Trace Refresh from the toolbar through `LibraryModel.reload` to `LibraryStore.scan`.
   Each scan called the default `UUID()` initializer, so intersecting old and new row
   identifiers discarded even unchanged selections. The scan also listed and sorted
   the root twice. A single sorted listing can serve both passes.
2. Compare the [Swift identity proposal](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0261-identifiable.md)
   and [Apple's SwiftUI session](https://developer.apple.com/videos/play/wwdc2021/10022/).
   Use the existing [stat fields](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/fstat.2.html)
   to correlate consecutive rows. The relative path separates hard links. Device and
   inode distinguish ordinary replacements. Status change time invalidates modified
   rows, including some metadata-only changes.
3. Keep the index in memory for one successful scan, bounded by the existing 10,000-row
   limit. This adds a dictionary and avoids reopening images to compute content hashes.
   The key is a UI hint. Coarse timestamps and inode reuse limit what it can prove.
4. Clear rows after failed scans. Reset filters and history on root changes, including
   disconnection. Check device, inode and creation time before Trash, Undo and on refresh
   so replacing the folder at the same URL also resets history. Keep Undo while the original
   folder is temporarily unavailable. Apple's
   [Trash API](https://developer.apple.com/documentation/foundation/filemanager/trashitem%28at%3Aresultingitemurl%3A%29)
   supplies the resulting URL. The store records a relative destination, which only
   makes sense under the original root.

## Falsification and release

Run the checks in [ACCEPTANCE_TESTS.md](../ACCEPTANCE_TESTS.md). The native scenario
must discover a third capture after pressing Refresh. An inert button would otherwise
pass a selection-only assertion. Run package, Debug, Release and bilingual native gates
before distribution. Keep the prior notarized build available for rollback. There is
no data migration. Reinstalling a previous app cannot reverse files moved in Finder.

Future work should qualify external volumes. These checks do not make filesystem operations
atomic with respect to a concurrent directory move.
Do not infer a throughput improvement from eliminating one enumeration. Measure scan
time and peak memory with a representative synthetic library before changing the index.
