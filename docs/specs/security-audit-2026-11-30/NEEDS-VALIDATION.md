# Needs Validation & Operational Hardening Leads (2026-11-30)

The following items cannot be established by source inspection or synthetic local unit tests alone and remain tracked for physical or operational qualification:

1. **Sandboxed drag-out receivers & non-APFS filesystems (SMB/exFAT):** `FileSink` enforces `0700` staging, `O_NOFOLLOW`, exclusive publication, and `unlinkat` leftover reporting; runtime behavior on third-party filesystems and sandboxed receivers requires live multi-volume qualification.
2. **Simultaneous Keychain update + delete failure:** Keychain error injection for concurrent update/delete failure under degraded macOS Data Protection Keychain remains a runtime qualification item.
3. **CI runner isolation & Sparkle active update feed:** The shipping `Info.plist` intentionally omits `SUPublicEDKey`, so Sparkle stays unavailable until signed update qualification and key provisioning occur.
4. **Opt-in `DiagnosticsLog` directory descriptor pinning (Hardening):** Currently validates item types and `0700`/`0600` modes via `FileManager`; moving to pinned `openat`/`unlinkat` descriptors is tracked as non-blocking hardening because the log holds strictly typed event identifiers (never user text, paths, or error strings).
