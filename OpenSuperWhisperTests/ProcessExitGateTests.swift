import Foundation
import XCTest
@testable import OpenSuperWhisper

/// ProcessExitGate through its injectable initializer: it admits work while
/// open, refuses it once shutdown begins, and lets shutdown wait for the
/// calls in flight, bounded by its timeout. The expected behavior is
/// ExitGateCore's transition table.
///
/// A loaded host can hold any thread up for a long time; GitHub's macOS
/// runner held these tests' threads up for over a second. So bodies are held
/// by semaphores rather than sleeps, and the tests check states and orderings
/// the gate guarantees. A time bound is a lower bound on a wait, an upper
/// bound set by a timeout the gate would otherwise have to reach, or, where a
/// test checks how promptly the gate returns, an upper bound that leaves a
/// held-up thread `slack`.
final class ProcessExitGateTests: XCTestCase {
    /// A lock-guarded value shared with other threads.
    private final class Locked<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ value: Value) { self.value = value }

        func read() -> Value { lock.withLock { value } }
        func update<Result>(_ body: (inout Value) -> Result) -> Result { lock.withLock { body(&value) } }
    }

    /// What one shutdown caller saw when its call returned.
    private struct SeenOnReturn {
        var at: Date
        var abandons: Int
        var inFlight: Int
    }

    /// How long a loaded host may hold a thread up before a check of how
    /// promptly the gate returns can fail.
    private static let slack: TimeInterval = 5
    /// How long a test waits for something a working gate always does. A gate
    /// that never does it fails the wait rather than hanging the run.
    private static let patience: TimeInterval = 30
    /// How long a test gives a working gate's caller to do something it must
    /// not, such as return while a body is held. A held-up host only shortens
    /// what the window catches; it never fails a working gate.
    private static let window: TimeInterval = 0.3
    /// The timeout of a gate no test is meant to reach: twice `patience`, so a
    /// caller left waiting fails its test's bounded wait before an abandon could
    /// release it.
    private static let unreachedTimeout: TimeInterval = 2 * patience

    private func gate(timeout: TimeInterval = ProcessExitGateTests.unreachedTimeout,
                      abandons: Locked<Int> = Locked(0)) -> ProcessExitGate {
        ProcessExitGate(drainTimeout: timeout, onAbandon: { abandons.update { $0 += 1 } })
    }

    /// Starts a body on its own thread that enters the gate and stays in flight
    /// until `release` is signaled; it appends "body finished" to `events` just
    /// before it leaves. Returns once the body has entered.
    private func holdBody(in gate: ProcessExitGate, until release: DispatchSemaphore,
                          events: Locked<[String]>, left: DispatchSemaphore? = nil) {
        let entered = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = gate.run {
                entered.signal()
                release.wait()
                events.update { $0.append("body finished") }
            }
            left?.signal()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + Self.patience), .success, "The body entered the gate")
    }

    /// Calls `gate.shutdown()` on its own thread after `delay`, recording what
    /// the caller saw when the call returned. `called` gets the time just before
    /// the call; `returned` is signaled after it.
    private func shutdown(_ gate: ProcessExitGate, after delay: TimeInterval = 0, name: String,
                          events: Locked<[String]>, abandons: Locked<Int>,
                          called: Locked<Date?>, returns: Locked<[String: SeenOnReturn]>,
                          returned: DispatchSemaphore) {
        Thread.detachNewThread {
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            called.update { $0 = Date() }
            gate.shutdown()
            let seen = SeenOnReturn(at: Date(), abandons: abandons.read(), inFlight: gate.inFlightCount)
            returns.update { $0[name] = seen }
            events.update { $0.append("\(name) returned") }
            returned.signal()
        }
    }

    /// Polls until `condition` holds, for at most `patience`.
    private func eventually(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(Self.patience)
        while !condition() {
            if Date() >= deadline { return false }
            usleep(1_000)
        }
        return true
    }

    /// The hosted bundle's principal class closes the shared gate when the
    /// run ends, before XCTest calls exit.
    func testTheExitDrainObserverIsInstalled() {
        XCTAssertTrue(TestRunExitDrain.isInstalled)
    }

    func testAdmitsAndRunsBeforeShutdown() {
        let gate = gate()
        XCTAssertEqual(gate.run { 42 }, 42)
        XCTAssertFalse(gate.isExiting)
        XCTAssertEqual(gate.inFlightCount, 0)
    }

    func testRefusesAfterShutdownWithoutRunningTheBody() {
        let gate = gate()
        gate.shutdown()
        let ran = Locked(false)
        let result: Int? = gate.run {
            ran.update { $0 = true }
            return 1
        }
        XCTAssertNil(result)
        XCTAssertFalse(ran.read())
        XCTAssertTrue(gate.isExiting)
    }

    func testShutdownWithNothingInFlightReturnsAtOnce() {
        let abandons = Locked(0)
        let gate = gate(abandons: abandons)
        let start = Date()
        gate.shutdown()
        XCTAssertLessThan(Date().timeIntervalSince(start), Self.unreachedTimeout, "Returned without waiting for its timeout")
        XCTAssertEqual(abandons.read(), 0)
    }

    func testShutdownWaitsForAnInFlightBody() {
        let abandons = Locked(0)
        let gate = gate(abandons: abandons)
        let events = Locked<[String]>([])
        let release = DispatchSemaphore(value: 0)
        holdBody(in: gate, until: release, events: events)

        let returned = DispatchSemaphore(value: 0)
        shutdown(gate, name: "shutdown", events: events, abandons: abandons,
                 called: Locked(nil), returns: Locked([:]), returned: returned)
        XCTAssertTrue(eventually { gate.isExiting }, "Shutdown began")
        XCTAssertEqual(gate.inFlightCount, 1, "The body was still in flight when shutdown began")
        let early = returned.wait(timeout: .now() + Self.window)
        XCTAssertEqual(early, .timedOut, "Shutdown waits while the body runs")

        release.signal()
        if early == .timedOut {
            XCTAssertEqual(returned.wait(timeout: .now() + Self.patience), .success, "Shutdown returned once the body left")
        }
        XCTAssertEqual(events.read(), ["body finished", "shutdown returned"])
        XCTAssertEqual(abandons.read(), 0)
        XCTAssertEqual(gate.inFlightCount, 0)
    }

    func testShutdownPastItsTimeoutAbandonsExactlyOnceAndReturns() {
        let timeout: TimeInterval = 0.5
        let abandons = Locked(0)
        let gate = gate(timeout: timeout, abandons: abandons)
        let events = Locked<[String]>([])
        let release = DispatchSemaphore(value: 0)
        let left = DispatchSemaphore(value: 0)
        holdBody(in: gate, until: release, events: events, left: left)

        let called = Locked<Date?>(nil)
        let returns = Locked<[String: SeenOnReturn]>([:])
        let returned = DispatchSemaphore(value: 0)
        shutdown(gate, name: "shutdown", events: events, abandons: abandons,
                 called: called, returns: returns, returned: returned)
        guard returned.wait(timeout: .now() + Self.patience) == .success else {
            XCTFail("Shutdown returned while the body was held")
            release.signal()
            return
        }
        if let seen = returns.read()["shutdown"], let start = called.read() {
            XCTAssertGreaterThanOrEqual(seen.at.timeIntervalSince(start), timeout, "It waited for its timeout")
            XCTAssertLessThan(seen.at.timeIntervalSince(start), timeout + Self.slack, "It returned on its timeout")
            XCTAssertEqual(seen.abandons, 1, "The abandon action ran before shutdown returned")
            XCTAssertEqual(seen.inFlight, 1, "It returned without waiting for the body")
        } else {
            XCTFail("Shutdown recorded its call and return")
        }

        gate.shutdown()
        XCTAssertEqual(abandons.read(), 1, "A later shutdown never abandons again")

        release.signal()
        XCTAssertEqual(left.wait(timeout: .now() + Self.patience), .success)
        XCTAssertEqual(gate.inFlightCount, 0, "The abandoned call still leaves the gate")
        XCTAssertEqual(abandons.read(), 1)
    }

    func testSecondShutdownIsANoOp() {
        let abandons = Locked(0)
        let gate = gate(abandons: abandons)
        gate.shutdown()
        let start = Date()
        gate.shutdown()
        XCTAssertLessThan(Date().timeIntervalSince(start), Self.unreachedTimeout, "Returned without waiting for its timeout")
        XCTAssertTrue(gate.isExiting)
        XCTAssertNil(gate.run { 1 })
        XCTAssertEqual(abandons.read(), 0)
    }

    /// Whether the second caller is already waiting when the body is released
    /// cannot be observed, so the release waits a window after it is about to
    /// call. A caller the host holds up past that arrives after the body has
    /// left, and still must not return before it.
    func testTwoShutdownsBothWaitForTheInFlightBody() {
        let abandons = Locked(0)
        let gate = gate(abandons: abandons)
        let events = Locked<[String]>([])
        let release = DispatchSemaphore(value: 0)
        holdBody(in: gate, until: release, events: events)

        let firstCalled = Locked<Date?>(nil)
        let secondCalled = Locked<Date?>(nil)
        let returns = Locked<[String: SeenOnReturn]>([:])
        let returned = DispatchSemaphore(value: 0)
        shutdown(gate, name: "first", events: events, abandons: abandons,
                 called: firstCalled, returns: returns, returned: returned)
        XCTAssertTrue(eventually { gate.isExiting }, "The first shutdown began")
        shutdown(gate, name: "second", events: events, abandons: abandons,
                 called: secondCalled, returns: returns, returned: returned)
        XCTAssertTrue(eventually { secondCalled.read() != nil }, "The second shutdown is being called")
        let early = returned.wait(timeout: .now() + Self.window)
        XCTAssertEqual(early, .timedOut, "Neither shutdown returns while the body runs")
        XCTAssertEqual(gate.inFlightCount, 1)

        release.signal()
        let deadline = DispatchTime.now() + Self.patience
        for _ in 0..<(early == .timedOut ? 2 : 1) {
            XCTAssertEqual(returned.wait(timeout: deadline), .success)
        }
        let order = events.read()
        XCTAssertEqual(order.first, "body finished", "No shutdown returns before the body has finished")
        XCTAssertEqual(Set(order.dropFirst()), ["first returned", "second returned"])
        XCTAssertEqual(abandons.read(), 0)
    }

    /// The second caller calls `stagger` after the first, so its own deadline
    /// is `stagger` after the first caller's. Released with the first, it
    /// returns before its own deadline; a gate that left it waiting would
    /// return it at that deadline or later, however the host schedules it.
    /// `stagger` is the slack a held-up host gets; the timeout leaves the
    /// second caller a further second to arrive while the first still waits.
    func testTwoShutdownsPastTheTimeoutBothReturnAndAbandonOnce() {
        let stagger = Self.slack
        let timeout = stagger + 1
        let abandons = Locked(0)
        let gate = gate(timeout: timeout, abandons: abandons)
        let events = Locked<[String]>([])
        let release = DispatchSemaphore(value: 0)
        let left = DispatchSemaphore(value: 0)
        holdBody(in: gate, until: release, events: events, left: left)

        let firstCalled = Locked<Date?>(nil)
        let secondCalled = Locked<Date?>(nil)
        let returns = Locked<[String: SeenOnReturn]>([:])
        let returned = DispatchSemaphore(value: 0)
        shutdown(gate, name: "first", events: events, abandons: abandons,
                 called: firstCalled, returns: returns, returned: returned)
        XCTAssertTrue(eventually { gate.isExiting }, "The first shutdown began")
        shutdown(gate, after: stagger, name: "second", events: events, abandons: abandons,
                 called: secondCalled, returns: returns, returned: returned)
        let deadline = DispatchTime.now() + timeout + Self.patience
        for _ in 0..<2 {
            XCTAssertEqual(returned.wait(timeout: deadline), .success)
        }

        let seen = returns.read()
        if let first = seen["first"], let second = seen["second"],
           let firstStart = firstCalled.read(), let secondStart = secondCalled.read() {
            XCTAssertGreaterThanOrEqual(first.at.timeIntervalSince(firstStart), timeout, "The first caller waited for its timeout")
            XCTAssertLessThan(second.at.timeIntervalSince(secondStart), timeout, "The later caller is released with the first, not at its own deadline")
            for caller in [first, second] {
                XCTAssertEqual(caller.abandons, 1, "The abandon action ran once before either caller returned")
                XCTAssertEqual(caller.inFlight, 1, "Both returned on the timeout, before the body finished")
            }
        } else {
            XCTFail("Both shutdowns recorded their calls and returns")
        }
        XCTAssertEqual(abandons.read(), 1)

        release.signal()
        XCTAssertEqual(left.wait(timeout: .now() + Self.patience), .success)
        XCTAssertEqual(gate.inFlightCount, 0)
        XCTAssertEqual(abandons.read(), 1)
    }

    func testAThrowingBodyStillLeavesTheGate() {
        struct Failure: Error {}
        let gate = gate()
        XCTAssertThrowsError(try gate.run { () throws -> Int in throw Failure() })
        XCTAssertEqual(gate.inFlightCount, 0)
        let start = Date()
        gate.shutdown()
        XCTAssertLessThan(Date().timeIntervalSince(start), Self.unreachedTimeout, "Nothing is left in flight to wait for")
    }

    /// Eight threads run calls in a loop while another thread shuts the gate:
    /// no body starts after shutdown has returned, and every thread finishes.
    func testNoBodyStartsAfterShutdownReturnsUnderConcurrency() {
        let gate = gate()
        let shutdownReturned = Locked(false)
        let started = Locked(0)
        let startedAfterShutdown = Locked(0)
        let group = DispatchGroup()

        for _ in 0..<8 {
            group.enter()
            Thread.detachNewThread {
                while true {
                    let admitted = gate.run { () -> Bool in
                        started.update { $0 += 1 }
                        if shutdownReturned.read() {
                            startedAfterShutdown.update { $0 += 1 }
                        }
                        usleep(100)
                        return true
                    }
                    if admitted == nil { break }
                }
                group.leave()
            }
        }

        XCTAssertTrue(eventually { started.read() > 8 }, "The threads were running calls before shutdown")
        let shutdownDone = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            gate.shutdown()
            shutdownReturned.update { $0 = true }
            shutdownDone.signal()
        }

        XCTAssertEqual(shutdownDone.wait(timeout: .now() + Self.patience), .success)
        XCTAssertEqual(group.wait(timeout: .now() + Self.patience), .success)
        XCTAssertEqual(startedAfterShutdown.read(), 0)
        XCTAssertEqual(gate.inFlightCount, 0)
    }
}
