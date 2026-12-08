# Recortia TLA+ models

Run the checked-in model/configuration pairs from the repository root.

```sh
python3 scripts/verify-tla.py --tlc
python3 specs/tla/check-pin-slot-controls.py
```

The first command discovers each `.tla` file and requires its matching `.cfg`. The PinSlot controls
change one transition at a time in temporary copies. Each must produce a TLC counterexample for
the intended check. A parse error, timeout or unrelated invariant violation fails the control.

## Production correspondence

| Model | Production boundary | Abstraction |
| --- | --- | --- |
| ImportSlot | `ImportCoordinator` and `ImportSlotStateMachine` | Admission, slot ownership through reader/decoder unwind and release of a canceled result. File and pasteboard I/O stay outside the model. |
| SettingsPrivacy | `SettingsStore` and `SettingsPrivacyStateMachine` | Load, consent seal and fail-closed preference updates. Persistence and seal validity are abstract. Routine model edits follow Settings UI callers, which use the explicit setter to change automatic masking. |
| ScrollSession | `ScrollSessionModel` and `ScrollSessionStateMachine` | Append, deferred finish, interruption, automatic-step completion and accept. Target identity, matcher output and stream I/O are abstract. |
| CaptureMaskExport | `AppModel`, `EditorModel`, `ExportCoordinator` and `PinsModel` | One capture and one pin, with abstract masking, batch freshness and receipt routing. The Swift `CaptureMaskExportStateMachine` is exercised by Domain tests. Production distributes those decisions across the listed callers. |
| PinSlot | `PinsModel` and `PinSlotStateMachine` | Competing renders, retained pixels, invalidation, reopen registration and pin layering. |

## PinSlot

The checked configuration uses two slots and two workers, three fresh pin IDs, a three-unit
pixel budget and one generation change. The first two pins share a source and have different
privacy epochs. The third has a separate source. The first two can fill the budget, and either
of the two larger pins can individually fit while their combined cost exceeds the budget.
The runtime uses five slots and a 48-million-pixel retained budget.

| TLC check | Swift behavior and existing regression coverage |
| --- | --- |
| `SlotLimit` | `canAddPin` counts live pins and reservations before `PinsModel.pin` starts a render or `add` inserts an already rendered pin. See `PinsModelTests.overlappingPinRequestsAreBounded`. |
| `RetainedPixelLimit` | `PinSlotStateMachine.insert` rejects excessive aggregate pixels. See `StateMachineVerificationTests.pinSlotStateMachineInvariants`. |
| `CloseAllKeepsReservations`, `OnlyCurrentRenderCommits` | `closeAll` removes live pins and advances generation. `PinsModel.pin` checks generation after the await and holds its reservation until its defer runs. See `PinsModelTests.closeAllInvalidatesPendingPin` and `reservationReleased`. |
| `RegistrationResolvesWithCurrentTicket` | `PinsModel.reopenSession` accepts a fresh registration and releases the registered asset after a stale or canceled result. See `StateMachineVerificationTests.pinSlotStateMachineInvariants` and the suspension regression in `ReferenceParityFeaturesTests`. |
| `ClickThroughRequiresOnTop` | The state machine conditions click-through on Keep on Top, clears it when Keep on Top turns off, and supports Unlock All. See `PinLayeringTests` and native `pin-on-top`. |

The renderer's success and the caller's source-identity check are one input to the model.
Insertion and deferred reservation release happen in one non-suspending MainActor turn.
Cancellation can reach an in-flight reopen before registration returns. Within this model a
fresh pin ID uniquely fixes its immutable epoch and export identity, so the ticket only stores
pin ID and generation. The Swift ticket checks all four fields explicitly.

This is bounded safety evidence. Render/registration progress and deadlines, concurrent reopens,
UUID collisions, integer overflow, actual image allocation and release, AppKit window behavior,
and drag/clipboard/network writes remain outside the model. The capture and export coordinators
have separate Swift transitions. Permissions, capture countdowns, export commits and drag
revocation are outside this model suite's coverage. The model also leaves out Quick Actions
preview/OCR, closed-capture expiry, last-window termination, updater scheduling and capture cache
invalidation.
