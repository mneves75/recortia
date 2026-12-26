import Synchronization

/// Permission for one pending export to still commit. A drag-out waits for the user for an
/// unbounded time and its real commit (the receiver's file-promise write) happens later, on
/// another thread; a document change, cancel, or editor close revokes the lease before the
/// receiver claims the write. A write that already claimed the lease may finish.
public final class ExportLease: Sendable {
    private enum Phase: Equatable {
        case active
        /// A commit is writing; a revoke now takes effect only if that commit fails.
        case committing(revokeRequested: Bool)
        case committed
        case revoked
    }

    private struct State {
        var phase = Phase.active
        /// Callers of `revokeAndWait`, held until the commit that is writing ends.
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    public init() {}

    public var isRevoked: Bool { state.withLock { $0.phase == .revoked } }

    /// The commit happened: the receiver has the file. Only a revocation before it can stop it.
    public var isCommitted: Bool { state.withLock { $0.phase == .committed } }

    /// Revokes a lease that has not started committing. A commit already writing was decided
    /// before the revoke, so it stands; the revoke applies only if that commit fails. Returns whether
    /// this call took the permission back: false once another did, or once the commit happened.
    @discardableResult
    public func revoke() -> Bool {
        state.withLock { state in
            switch state.phase {
            case .active: state.phase = .revoked
            case .committing(revokeRequested: false): state.phase = .committing(revokeRequested: true)
            case .committing(revokeRequested: true), .committed, .revoked: return false
            }
            return true
        }
    }

    /// Revokes the lease, waits for a commit that is already writing, and returns whether the
    /// commit happened. What the caller then reports is what reached the disk.
    public func revokeAndWait() async -> Bool {
        revoke()
        await withCheckedContinuation { waiter in
            let isWriting = state.withLock { state in
                guard case .committing = state.phase else { return false }
                state.waiters.append(waiter)
                return true
            }
            if !isWriting { waiter.resume() }
        }
        return isCommitted
    }

    /// Claims an active lease, runs `commit` outside the lock, and marks the lease committed when
    /// it returns, so a revoke from the main actor never waits for disk I/O. Returns nil when no
    /// claim is available (revoked, committed, or another commit in flight). A throwing commit
    /// restores the active lease, unless a revoke arrived during the attempt.
    public func whileValid<T>(_ commit: () throws -> T) rethrows -> T? {
        let claimed = state.withLock { state in
            guard state.phase == .active else { return false }
            state.phase = .committing(revokeRequested: false)
            return true
        }
        guard claimed else { return nil }
        do {
            let result = try commit()
            endCommit(happened: true)
            return result
        } catch {
            endCommit(happened: false)
            throw error
        }
    }

    private func endCommit(happened: Bool) {
        let waiters = state.withLock { state in
            let revokeRequested = state.phase == .committing(revokeRequested: true)
            state.phase = happened ? .committed : revokeRequested ? .revoked : .active
            defer { state.waiters = [] }
            return state.waiters
        }
        waiters.forEach { $0.resume() }
    }
}
