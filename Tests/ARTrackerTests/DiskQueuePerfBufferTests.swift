import XCTest
@testable import ARTracker

final class DiskQueuePerfBufferTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir = tempDir {
            try? FileManager.default.removeItem(at: dir)
        }
        try super.tearDownWithError()
    }

    private func makePerfItem(name: String = "perf.samples", sessionId: String? = "ses_1") -> Item {
        Item(type: .perf, name: name, sessionId: sessionId)
    }

    func testHeldPerfItemIsNotDequeuedAndNotCountedUntilPromoted() {
        let dbURL = tempDir.appendingPathComponent("held_basic.sqlite")
        let queue = DiskQueue(databaseURL: dbURL)

        XCTAssertTrue(queue.enqueue(makePerfItem(name: "perf.held", sessionId: "ses_1"), held: true))
        XCTAssertEqual(queue.count(), 0)
        XCTAssertTrue(queue.dequeue(limit: 10).isEmpty)

        let promoted = queue.promoteHeld(sessionId: "ses_1")
        XCTAssertEqual(promoted, 1)
        XCTAssertEqual(queue.count(), 1)

        let records = queue.dequeue(limit: 10)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.item.name, "perf.held")
    }

    func testHeldPerfTrimmedTo60sWindowAndMax20PerSession() {
        final class ClockBox: @unchecked Sendable {
            var now = Date(timeIntervalSince1970: 1_700_000_000)
        }
        let clock = ClockBox()
        let dbURL = tempDir.appendingPathComponent("held_trim.sqlite")
        let queue = DiskQueue(databaseURL: dbURL, dateProvider: { clock.now })

        // Enqueue 25 items spaced 2 seconds apart (total 48s, all inside 60s window -> capped at 20).
        for i in 0..<25 {
            clock.now = Date(timeIntervalSince1970: 1_700_000_000 + Double(i * 2))
            XCTAssertTrue(queue.enqueue(makePerfItem(name: "b_\(i)", sessionId: "ses_trim"), held: true))
        }

        // Advance past 60s window relative to b_5 (at t=10): t=80 puts cutoff at t=20 (drops b_5..b_9).
        clock.now = Date(timeIntervalSince1970: 1_700_000_080)
        XCTAssertTrue(queue.enqueue(makePerfItem(name: "b_last", sessionId: "ses_trim"), held: true))

        let promoted = queue.promoteHeld(sessionId: "ses_trim")
        XCTAssertGreaterThan(promoted, 0)
        XCTAssertLessThanOrEqual(promoted, 20)

        let records = queue.dequeue(limit: 50)
        let names = records.map(\.item.name)
        XCTAssertFalse(names.contains("b_0"))
        XCTAssertFalse(names.contains("b_9"))
        XCTAssertTrue(names.contains("b_10"))
        XCTAssertTrue(names.contains("b_last"))
    }

    func testTrimHeldDoesNotTouchPreviousProcessItemsOrOtherSessions() {
        final class ClockBox: @unchecked Sendable {
            var now = Date(timeIntervalSince1970: 1_700_000_000)
        }
        let clock = ClockBox()
        let dbURL = tempDir.appendingPathComponent("held_isolation.sqlite")

        // Previous process writes held item for ses_prev at t=0.
        let prevQueue = DiskQueue(databaseURL: dbURL, dateProvider: { clock.now })
        XCTAssertTrue(prevQueue.enqueue(makePerfItem(name: "prev_proc", sessionId: "ses_prev"), held: true))

        // Relaunch at t = +120s.
        clock.now = Date(timeIntervalSince1970: 1_700_000_120)
        let newQueue = DiskQueue(databaseURL: dbURL, dateProvider: { clock.now })
        XCTAssertTrue(newQueue.enqueue(makePerfItem(name: "other_ses", sessionId: "ses_other"), held: true))
        XCTAssertTrue(newQueue.enqueue(makePerfItem(name: "same_ses_new", sessionId: "ses_prev"), held: true))

        // Previous process item for ses_prev must still be intact and promotable.
        let promotedPrev = newQueue.promoteHeld(sessionId: "ses_prev")
        XCTAssertEqual(promotedPrev, 2)

        // ses_other remains held.
        XCTAssertEqual(newQueue.count(), 2)
        let records = newQueue.dequeue(limit: 10)
        XCTAssertEqual(records.map(\.item.name), ["prev_proc", "same_ses_new"])
    }

    func testPromoteHeldBeforePromotesAcrossSessions() {
        final class ClockBox: @unchecked Sendable {
            var now = Date(timeIntervalSince1970: 1_700_000_000)
        }
        let clock = ClockBox()
        let dbURL = tempDir.appendingPathComponent("held_before.sqlite")
        let queue = DiskQueue(databaseURL: dbURL, dateProvider: { clock.now })

        XCTAssertTrue(queue.enqueue(makePerfItem(name: "old_1", sessionId: "s1"), held: true))
        clock.now = Date(timeIntervalSince1970: 1_700_000_005)
        XCTAssertTrue(queue.enqueue(makePerfItem(name: "old_2", sessionId: "s2"), held: true))

        let cutoff = Date(timeIntervalSince1970: 1_700_000_010)
        clock.now = Date(timeIntervalSince1970: 1_700_000_015)
        XCTAssertTrue(queue.enqueue(makePerfItem(name: "new_1", sessionId: "s3"), held: true))

        let promoted = queue.promoteHeldBefore(cutoff)
        XCTAssertEqual(promoted, 2)
        XCTAssertEqual(queue.count(), 2)
        XCTAssertEqual(queue.dequeue(limit: 10).map(\.item.name), ["old_1", "old_2"])
    }

    func testDropHeldAndDropHeldBeforeDeleteRows() {
        final class ClockBox: @unchecked Sendable {
            var now = Date(timeIntervalSince1970: 1_700_000_000)
        }
        let clock = ClockBox()
        let dbURL = tempDir.appendingPathComponent("held_drop.sqlite")
        let queue = DiskQueue(databaseURL: dbURL, dateProvider: { clock.now })

        XCTAssertTrue(queue.enqueue(makePerfItem(name: "s1_item", sessionId: "s1"), held: true))
        XCTAssertTrue(queue.enqueue(makePerfItem(name: "s2_item", sessionId: "s2"), held: true))

        XCTAssertEqual(queue.dropHeld(sessionId: "s1"), 1)
        XCTAssertEqual(queue.promoteHeld(sessionId: "s1"), 0)

        let futureCutoff = Date(timeIntervalSince1970: 1_700_000_010)
        XCTAssertEqual(queue.dropHeldBefore(futureCutoff), 1)
        XCTAssertEqual(queue.promoteHeld(sessionId: "s2"), 0)
    }

    func testStorageEvictionPrefersHeldRowsOverReadyRows() {
        let dbURL = tempDir.appendingPathComponent("held_evict.sqlite")
        let queue = DiskQueue(databaseURL: dbURL)

        // Insert 1 ready crash item first, then 1999 held perf items (total 2000 = maxRows).
        XCTAssertTrue(queue.enqueue(Item(type: .log, name: "crash", level: .fatal, sessionId: "s1"), held: false))
        let heldBatch = (0..<1999).map { i in makePerfItem(name: "p_\(i)", sessionId: "s1") }
        XCTAssertEqual(queue.enqueue(heldBatch, held: true), 1999)

        // Next enqueue triggers enforceStorageLimitsLocked(). Ready crash item must survive!
        XCTAssertTrue(queue.enqueue(Item(type: .event, name: "after", sessionId: "s1"), held: false))
        let readyNames = queue.dequeue(limit: 10).map(\.item.name)
        XCTAssertTrue(readyNames.contains("crash"))
        XCTAssertTrue(readyNames.contains("after"))
    }
}
