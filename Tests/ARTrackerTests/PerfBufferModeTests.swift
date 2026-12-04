import XCTest
@testable import ARTracker

private final class SpyPerfFrameSource: FrameSource, @unchecked Sendable {
    var startCalls = 0
    var stopCalls = 0
    func start() { startCalls += 1 }
    func stop() { stopCalls += 1 }
    func drain() -> FrameWindow { FrameWindow(frames: 60, jank: 0, frozen: 0, refreshHz: 60) }
}

final class PerfBufferModeTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        ARTracker.shared._testInstallPerfMonitor(nil, queue: nil)
    }

    override func tearDownWithError() throws {
        ARTracker.shared._testInstallPerfMonitor(nil, queue: nil)
        if let dir = tempDir {
            try? FileManager.default.removeItem(at: dir)
        }
        try super.tearDownWithError()
    }

    func testBufferModeEnqueuesHeldItemsAndPromotesNothingWithoutError() {
        final class State: @unchecked Sendable {
            var uptime: TimeInterval = 1_000.0
            var enqueued: [(item: Item, held: Bool)] = []
            var promoted: [String] = []
        }
        let state = State()
        let queue = DispatchQueue(label: "test.perf.buffer.noerror")
        let probe = ProcessProbe(
            cpuTimeMs: { 10 },
            threadCount: { 2 },
            footprintBytes: { 10_485_760 },
            thermal: { .nominal },
            cores: 2
        )
        let sampler = PerfSampler(probe: probe, frames: nil, nowMs: { 1_700_000_000_000 }, uptimeMs: { 1000 })

        let monitor = PerfMonitor(
            sampler: sampler,
            intervalMs: 1000,
            device: { PerfDevice(ramMb: 4096, cores: 2, refreshHz: 60) },
            sessionId: { "ses_buf" },
            recordingMode: .buffer,
            uptimeProvider: { state.uptime },
            enqueueWithHold: { item, held in state.enqueued.append((item, held)) },
            onPromoteSession: { state.promoted.append($0) },
            queue: queue
        )

        for _ in 0..<10 {
            monitor.tick()
            state.uptime += 1.0
        }
        queue.sync {}

        XCTAssertEqual(state.enqueued.count, 1)
        XCTAssertTrue(state.enqueued[0].held)
        XCTAssertTrue(state.promoted.isEmpty)
    }

    func testBufferModeOnErrorFlushesOpenSamplesAndPromotesSession() {
        final class State: @unchecked Sendable {
            var uptime: TimeInterval = 1_000.0
            var enqueued: [(item: Item, held: Bool)] = []
            var promoted: [String] = []
        }
        let state = State()
        let queue = DispatchQueue(label: "test.perf.buffer.onerror")
        let probe = ProcessProbe(
            cpuTimeMs: { 10 },
            threadCount: { 2 },
            footprintBytes: { 10_485_760 },
            thermal: { .nominal },
            cores: 2
        )
        let sampler = PerfSampler(probe: probe, frames: nil, nowMs: { 1_700_000_000_000 }, uptimeMs: { 1000 })

        let monitor = PerfMonitor(
            sampler: sampler,
            intervalMs: 1000,
            device: { PerfDevice(ramMb: 4096, cores: 2, refreshHz: 60) },
            sessionId: { "ses_err" },
            recordingMode: .buffer,
            uptimeProvider: { state.uptime },
            enqueueWithHold: { item, held in state.enqueued.append((item, held)) },
            onPromoteSession: { state.promoted.append($0) },
            queue: queue
        )

        // 3 open samples in RAM (not yet flushed).
        for _ in 0..<3 {
            monitor.tick()
            state.uptime += 1.0
        }
        queue.sync {}
        XCTAssertTrue(state.enqueued.isEmpty)

        // Error arrives -> open samples flushed as held=true, then session promoted.
        monitor.onError()
        queue.sync {}

        XCTAssertEqual(state.enqueued.count, 1)
        XCTAssertTrue(state.enqueued[0].held)
        XCTAssertEqual(state.promoted, ["ses_err"])
    }

    func testBufferModeFollowUp30sEnqueuesReadyItemsThenReturnsToHeld() {
        final class State: @unchecked Sendable {
            var uptime: TimeInterval = 1_000.0
            var enqueued: [(item: Item, held: Bool)] = []
        }
        let state = State()
        let queue = DispatchQueue(label: "test.perf.buffer.followup")
        let probe = ProcessProbe(
            cpuTimeMs: { 10 },
            threadCount: { 2 },
            footprintBytes: { 10_485_760 },
            thermal: { .nominal },
            cores: 2
        )
        let sampler = PerfSampler(probe: probe, frames: nil, nowMs: { 1_700_000_000_000 }, uptimeMs: { 1000 })

        let monitor = PerfMonitor(
            sampler: sampler,
            intervalMs: 1000,
            device: { PerfDevice(ramMb: 4096, cores: 2, refreshHz: 60) },
            sessionId: { "ses_fu" },
            recordingMode: .buffer,
            uptimeProvider: { state.uptime },
            enqueueWithHold: { item, held in state.enqueued.append((item, held)) },
            queue: queue
        )

        monitor.tick()
        monitor.onError()
        queue.sync {}
        XCTAssertEqual(state.enqueued.count, 1)
        XCTAssertTrue(state.enqueued[0].held)

        // Inside 30s follow-up window -> flushed as held=false.
        state.uptime = 1_005.0
        for _ in 0..<10 {
            monitor.tick()
            state.uptime += 1.0
        }
        queue.sync {}
        XCTAssertEqual(state.enqueued.count, 2)
        XCTAssertFalse(state.enqueued[1].held)

        // 2 more samples still inside 30s window (t=1015, 1016).
        monitor.tick()
        state.uptime = 1_016.0
        monitor.tick()
        queue.sync {}

        // Advance past 30s window (t=1031) -> tick flushes remaining 2 follow-up samples as held=false,
        // then new sample at t=1031 goes back to held=true on flush.
        state.uptime = 1_031.0
        monitor.tick()
        monitor.flush()
        queue.sync {}

        XCTAssertEqual(state.enqueued.count, 4)
        XCTAssertFalse(state.enqueued[2].held) // tail of follow-up
        XCTAssertTrue(state.enqueued[3].held)  // back to buffer
    }

    func testBufferModeErrorBurstRateLimitedByPolicy() {
        final class State: @unchecked Sendable {
            var uptime: TimeInterval = 1_000.0
            var promoted: [String] = []
        }
        let state = State()
        let queue = DispatchQueue(label: "test.perf.buffer.burst")
        let probe = ProcessProbe(
            cpuTimeMs: { 10 },
            threadCount: { 2 },
            footprintBytes: { 10_485_760 },
            thermal: { .nominal },
            cores: 2
        )
        let sampler = PerfSampler(probe: probe, frames: nil, nowMs: { 1_700_000_000_000 }, uptimeMs: { 1000 })

        let monitor = PerfMonitor(
            sampler: sampler,
            intervalMs: 1000,
            device: { PerfDevice(ramMb: 4096, cores: 2, refreshHz: 60) },
            sessionId: { "ses_burst" },
            recordingMode: .buffer,
            uptimeProvider: { state.uptime },
            enqueueWithHold: { _, _ in },
            onPromoteSession: { state.promoted.append($0) },
            queue: queue
        )

        monitor.tick()
        queue.sync {}
        monitor.onError() // admitted at t=1000
        queue.sync {}

        state.uptime = 1_010.0
        monitor.onError() // rejected (<60s)
        queue.sync {}

        state.uptime = 1_061.0
        monitor.onError() // admitted #2
        queue.sync {}

        state.uptime = 1_122.0
        monitor.onError() // admitted #3
        queue.sync {}

        state.uptime = 1_185.0
        monitor.onError() // rejected (>3 per session)
        queue.sync {}

        XCTAssertEqual(state.promoted.count, 3)
    }

    func testBufferModeSessionChangeAfterFlushStillDropsOldSessionHeldItems() {
        final class State: @unchecked Sendable {
            var sessionId: String? = "ses_old"
            var uptime: TimeInterval = 1_000.0
            var enqueued: [(item: Item, held: Bool)] = []
            var dropped: [String] = []
        }
        let state = State()
        let queue = DispatchQueue(label: "test.perf.buffer.rot")
        let probe = ProcessProbe(
            cpuTimeMs: { 10 },
            threadCount: { 2 },
            footprintBytes: { 10_485_760 },
            thermal: { .nominal },
            cores: 2
        )
        let sampler = PerfSampler(probe: probe, frames: nil, nowMs: { 1_700_000_000_000 }, uptimeMs: { 1000 })

        let monitor = PerfMonitor(
            sampler: sampler,
            intervalMs: 1000,
            device: { PerfDevice(ramMb: 4096, cores: 2, refreshHz: 60) },
            sessionId: { state.sessionId },
            recordingMode: .buffer,
            modeSelector: { _ in .buffer },
            uptimeProvider: { state.uptime },
            enqueueWithHold: { item, held in state.enqueued.append((item, held)) },
            onDropSession: { state.dropped.append($0) },
            queue: queue
        )

        // Flush 10 samples -> bufferedSessionId becomes nil, but activeSessionId is still "ses_old".
        for _ in 0..<10 {
            monitor.tick()
            state.uptime += 1.0
        }
        queue.sync {}
        XCTAssertEqual(state.enqueued.count, 1)

        // Rotate session -> onDropSession("ses_old") MUST still fire!
        state.sessionId = "ses_new"
        monitor.evaluateSessionMode(sessionId: "ses_new")
        queue.sync {}

        XCTAssertEqual(state.dropped, ["ses_old"])
    }

    func testNilModeStopsSamplingAndStaysStoppedOnStart() {
        final class State: @unchecked Sendable {
            var enqueued: [Item] = []
        }
        let state = State()
        let queue = DispatchQueue(label: "test.perf.buffer.nil")
        let frames = SpyPerfFrameSource()
        let probe = ProcessProbe(
            cpuTimeMs: { 10 },
            threadCount: { 2 },
            footprintBytes: { 10_485_760 },
            thermal: { .nominal },
            cores: 2
        )
        let sampler = PerfSampler(probe: probe, frames: frames, nowMs: { 1_700_000_000_000 }, uptimeMs: { 1000 })

        let monitor = PerfMonitor(
            sampler: sampler,
            intervalMs: 1000,
            device: { PerfDevice(ramMb: 4096, cores: 2, refreshHz: 60) },
            sessionId: { "ses_off" },
            recordingMode: nil,
            modeSelector: { _ in nil },
            enqueueWithHold: { item, _ in state.enqueued.append(item) },
            queue: queue
        )

        monitor.start()
        XCTAssertEqual(frames.startCalls, 0)

        monitor.tick()
        monitor.recordMemoryWarning()
        monitor.flush()
        queue.sync {}

        XCTAssertTrue(state.enqueued.isEmpty)
    }

    func testThermalAndMemoryWarningRespectBufferAndNilModes() {
        final class State: @unchecked Sendable {
            var thermals: [ProcessInfo.ThermalState] = [.nominal, .serious]
            var idx = 0
            var enqueued: [(item: Item, held: Bool)] = []
        }
        let state = State()
        let queue = DispatchQueue(label: "test.perf.buffer.events")
        let probe = ProcessProbe(
            cpuTimeMs: { 10 },
            threadCount: { 2 },
            footprintBytes: { 10_485_760 },
            thermal: {
                let t = state.thermals[min(state.idx, state.thermals.count - 1)]
                state.idx += 1
                return t
            },
            cores: 2
        )
        let sampler = PerfSampler(probe: probe, frames: nil, nowMs: { 1_700_000_000_000 }, uptimeMs: { 1000 })

        let monitor = PerfMonitor(
            sampler: sampler,
            intervalMs: 1000,
            device: { PerfDevice(ramMb: 4096, cores: 2, refreshHz: 60) },
            sessionId: { "ses_ev" },
            recordingMode: .buffer,
            enqueueWithHold: { item, held in state.enqueued.append((item, held)) },
            queue: queue
        )

        monitor.tick()
        monitor.tick()
        monitor.recordMemoryWarning()
        queue.sync {}

        let names = state.enqueued.map(\.item.name)
        XCTAssertEqual(names, ["perf.thermal_change", "perf.memory_warning"])
        XCTAssertTrue(state.enqueued.allSatisfy { $0.held })
    }

    func testARTrackerIntegrationErrorPromotesHeldPerfBuffer() throws {
        let dbURL = tempDir.appendingPathComponent("artracker_perf_int.sqlite")
        let queue = DiskQueue(databaseURL: dbURL)
        let workQueue = DispatchQueue(label: "test.perf.integration")

        let probe = ProcessProbe(
            cpuTimeMs: { 10 },
            threadCount: { 2 },
            footprintBytes: { 10_485_760 },
            thermal: { .nominal },
            cores: 2
        )
        let sampler = PerfSampler(probe: probe, frames: nil, nowMs: { 1_700_000_000_000 }, uptimeMs: { 1000 })
        let monitor = PerfMonitor(
            sampler: sampler,
            intervalMs: 1000,
            device: { PerfDevice(ramMb: 4096, cores: 2, refreshHz: 60) },
            sessionId: { "ses_int" },
            recordingMode: .buffer,
            enqueueWithHold: { item, held in ARTracker.shared.enqueuePerfItem(item, held: held) },
            onPromoteSession: { sessId in _ = queue.promoteHeld(sessionId: sessId) },
            onDropSession: { sessId in _ = queue.dropHeld(sessionId: sessId) },
            queue: workQueue
        )

        ARTracker.shared._testInstallPerfMonitor(monitor, queue: queue)

        for _ in 0..<4 {
            monitor.tick()
        }
        workQueue.sync {}
        monitor.flush()
        XCTAssertEqual(queue.count(), 0)

        // Live error promotes held perf items into ready queue.
        let errItem = Item(type: .log, name: "error", level: .error, message: "boom", sessionId: "ses_int")
        ARTracker.shared.enqueueItem(errItem)
        workQueue.sync {}

        let records = queue.dequeue(limit: 10)
        XCTAssertTrue(records.contains(where: { $0.item.type == .perf && $0.item.name == "perf.samples" }))
        XCTAssertTrue(records.contains(where: { $0.item.type == .log && $0.item.name == "error" }))
    }
}
