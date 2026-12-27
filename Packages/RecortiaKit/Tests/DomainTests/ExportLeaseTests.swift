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

    @Test("Property (200 SplitMix64 seeds): randomized claim, fail, and revoke sequences obey lease invariants")
    func randomizedLeaseStateTransitions() {
        struct SplitMix64: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }
        struct Boom: Error {}

        for seed in 0..<200 {
            var rng = SplitMix64(state: UInt64(seed) &+ 0xEA5E_0001)
            let lease = ExportLease()
            var expectedCommitted = false
            var expectedRevoked = false

            for _ in 0..<16 {
                switch Int.random(in: 0...3, using: &rng) {
                case 0:
                    let rev = lease.revoke()
                    #expect(rev == (!expectedCommitted && !expectedRevoked))
                    if !expectedCommitted { expectedRevoked = true }
                case 1:
                    let out = lease.whileValid { 42 }
                    if expectedCommitted || expectedRevoked {
                        #expect(out == nil)
                    } else {
                        #expect(out == 42)
                        expectedCommitted = true
                    }
                case 2:
                    let revokeInside = (rng.next() & 1) == 1
                    let out: Int?? = try? lease.whileValid {
                        if revokeInside {
                            #expect(lease.revoke())
                            expectedRevoked = true
                        }
                        throw Boom()
                    }
                    #expect(out == nil)
                default:
                    let revokeInside = (rng.next() & 1) == 1
                    let out = lease.whileValid { () -> Int in
                        if revokeInside { _ = lease.revoke() }
                        return 7
                    }
                    if expectedCommitted || expectedRevoked {
                        #expect(out == nil)
                    } else {
                        #expect(out == 7)
                        expectedCommitted = true
                    }
                }
                #expect(lease.isCommitted == expectedCommitted)
                #expect(lease.isRevoked == expectedRevoked)
                #expect(!(lease.isCommitted && lease.isRevoked))
            }
        }
    }
}
