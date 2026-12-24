import Foundation
import Synchronization
import Testing

@testable import Domain

// Claiming the write and revoking the lease are ordered under one lock, so a revoke before the
// claim keeps stale pixels from reaching the receiver.
@Suite("ExportLease orders revocation against commits")
struct ExportLeaseTests {

    // The write must not hold the lease's lock, or a main-actor revoke during a slow write blocks
    // the UI. A revoke during an in-flight write takes effect only if that write fails.
    @Test("A revoke during an in-flight commit returns at once and leaves the commit standing")
    func revokeDuringCommitDoesNotBlock() {
        let lease = ExportLease()
        let events = Mutex<[String]>([])
        let started = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        Thread {
            _ = lease.whileValid {
                started.signal()
                finish.wait()
                events.withLock { $0.append("committed") }
            }
            done.signal()
        }.start()
        started.wait()
        lease.revoke()  // must not wait for the write
        events.withLock { $0.append("revoked") }
        finish.signal()
        done.wait()
        #expect(events.withLock { $0 } == ["revoked", "committed"])
        #expect(lease.isCommitted)
        #expect(!lease.isRevoked)
    }

    @Test("A commit that fails after a revoke was requested ends revoked")
    func failedCommitHonorsRevoke() {
        struct WriteFailed: Error {}
        let lease = ExportLease()
        let result: Int?? = try? lease.whileValid {
            lease.revoke()
            throw WriteFailed()
        }
        #expect(result == nil)
        #expect(lease.isRevoked)
        #expect(lease.whileValid { 1 } == nil)
    }

    // Failure mode: a drag reported "canceled" while its receiver was still writing the file.
    @Test("Waiting out a revoked lease reports whether the commit happened, and nothing happens later")
    func revokeAndWaitReportsTheCommit() async {
        struct WriteFailed: Error {}
        for round in 0..<200 {
            let lease = ExportLease()
            let written = Mutex(false)
            let fails = round % 5 == 0
            let (claims, claimed) = AsyncStream.makeStream(of: Void.self)
            let receiver = Task.detached {
                _ = try? lease.whileValid {
                    claimed.finish()
                    usleep(.random(in: 0...50))
                    if fails { throw WriteFailed() }
                    written.withLock { $0 = true }
                }
            }
            let waitsForClaim = round.isMultiple(of: 2)
            if waitsForClaim { for await _ in claims {} }
            let reported = await lease.revokeAndWait()
            if waitsForClaim { #expect(reported == !fails) }
            #expect(reported == written.withLock { $0 })
            await receiver.value
            #expect(reported == written.withLock { $0 }, "nothing is written after the answer")
        }
    }

    @Test("A committed lease accepts no second commit")
    func singleCommit() {
        let lease = ExportLease()
        #expect(lease.whileValid { 1 } == 1)
        #expect(lease.whileValid { 2 } == nil)
    }
}
