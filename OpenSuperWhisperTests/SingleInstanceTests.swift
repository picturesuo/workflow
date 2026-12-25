import XCTest
@testable import OpenSuperWhisper

/// The ask: opening WorkFlow a second time brings the first one forward and
/// quits. Another process holds the lock here, as another WorkFlow would.
@MainActor
final class SingleInstanceTests: XCTestCase {
    private var lockFile: URL!
    private var other: Process?

    override func setUp() async throws {
        lockFile = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-one-copy-\(UUID()).lock")
    }

    override func tearDown() async throws {
        if let other, other.isRunning {
            other.terminate()
            other.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: lockFile)
    }

    func testTheSecondStopsWhileTheFirstRuns() throws {
        try holdLock(seconds: 30)
        XCTAssertFalse(SingleInstance(lockFile: lockFile).claim(patience: 0.3))
    }

    func testTheSecondOpensOnceAFirstThatIsQuittingIsGone() throws {
        try holdLock(seconds: 1)
        XCTAssertTrue(SingleInstance(lockFile: lockFile).claim(patience: 20))
    }

    func testTheFirstComesForwardWhenAskedAndAnswers() throws {
        let first = SingleInstance(lockFile: lockFile)
        XCTAssertTrue(first.claim())
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: lockFile.path)
        let shown = expectation(description: "The first one shows its window")
        first.onSecondLaunch { shown.fulfill() }

        XCTAssertFalse(SingleInstance(lockFile: lockFile).claim(patience: 0.1))
        wait(for: [shown], timeout: 5)
        let answered = try FileManager.default.attributesOfItem(atPath: lockFile.path)[.modificationDate] as? Date
        XCTAssertGreaterThan(try XCTUnwrap(answered), Date(timeIntervalSinceNow: -60))
    }

    private func holdLock(seconds: Int) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        process.arguments = ["-k", lockFile.path, "/bin/sh", "-c", "echo held; exec /bin/sleep \(seconds)"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        other = process
        XCTAssertEqual(try output.fileHandleForReading.read(upToCount: 5), Data("held\n".utf8))
    }
}
