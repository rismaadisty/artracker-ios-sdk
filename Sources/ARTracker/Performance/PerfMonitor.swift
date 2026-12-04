import Foundation

struct PerfDevice: Sendable, Equatable {
    let ramMb: Int
    let storageMb: Int?
    let osVersion: String?
    let cores: Int
    let refreshHz: Double?

    init(
        ramMb: Int,
        storageMb: Int? = nil,
        osVersion: String? = nil,
        cores: Int,
        refreshHz: Double?
    ) {
        self.ramMb = ramMb
        self.storageMb = storageMb
        self.osVersion = osVersion
        self.cores = cores
        self.refreshHz = refreshHz
    }

    static func current(refreshHz: Double?) -> PerfDevice {
        PerfDevice(
            ramMb: Int(ProcessInfo.processInfo.physicalMemory / 1_048_576),
            storageMb: DeviceFacts.storageMb(bytes: Metrics.storageCapacities().totalBytes),
            osVersion: Metrics.osVersion(),
            cores: ProcessInfo.processInfo.activeProcessorCount,
            refreshHz: refreshHz
        )
    }
}

final class PerfMonitor: @unchecked Sendable {
    static let flushEvery = 10
    static let maxSamples = 60
    static let followUpSeconds: TimeInterval = 30.0
    static let maxBufferRamAgeSeconds: TimeInterval = 10.0

    private let sampler: PerfSampler
    private let intervalMs: Int
    private let device: @Sendable () -> PerfDevice
    private let sessionId: @Sendable () -> String?
    private let userId: @Sendable () -> String?
    private let modeSelector: (@Sendable (String) -> ReplayRecordingMode?)?
    private let uptimeProvider: @Sendable () -> TimeInterval
    private let enqueueWithHold: @Sendable (Item, Bool) -> Void
    private let onPromoteSession: (@Sendable (String) -> Void)?
    private let onDropSession: (@Sendable (String) -> Void)?
    private let onRequestUploadFlush: (@Sendable () -> Void)?
    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let timerLock = UnfairLock()
    private let errorPolicy = ErrorTriggerPolicy()

    private var timer: DispatchSourceTimer?
    private var isModeEnabled: Bool
    private var recordingMode: ReplayRecordingMode?
    private var activeSessionId: String?
    private var samples: [PerfSample] = []
    private var bufferedSessionId: String?
    private var firstBufferedSampleUptime: TimeInterval?
    private var followUpUntilUptime: TimeInterval?
    private var followUpEndTimer: DispatchSourceTimer?
    private var lastThermal: String?

    convenience init(
        sampler: PerfSampler,
        intervalMs: Int,
        device: @escaping @Sendable () -> PerfDevice,
        sessionId: @escaping @Sendable () -> String?,
        userId: @escaping @Sendable () -> String? = { SessionManager.shared.userId },
        enqueue: @escaping @Sendable (Item) -> Void,
        queue: DispatchQueue = DispatchQueue(label: "id.art.tracker.perf", qos: .utility)
    ) {
        self.init(
            sampler: sampler,
            intervalMs: intervalMs,
            device: device,
            sessionId: sessionId,
            userId: userId,
            recordingMode: .full,
            modeSelector: nil,
            uptimeProvider: { ProcessInfo.processInfo.systemUptime },
            enqueueWithHold: { item, _ in enqueue(item) },
            onPromoteSession: nil,
            onDropSession: nil,
            onRequestUploadFlush: nil,
            queue: queue
        )
    }

    init(
        sampler: PerfSampler,
        intervalMs: Int,
        device: @escaping @Sendable () -> PerfDevice,
        sessionId: @escaping @Sendable () -> String?,
        userId: @escaping @Sendable () -> String? = { SessionManager.shared.userId },
        recordingMode: ReplayRecordingMode? = .full,
        modeSelector: (@Sendable (String) -> ReplayRecordingMode?)? = nil,
        uptimeProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        enqueueWithHold: @escaping @Sendable (Item, Bool) -> Void,
        onPromoteSession: (@Sendable (String) -> Void)? = nil,
        onDropSession: (@Sendable (String) -> Void)? = nil,
        onRequestUploadFlush: (@Sendable () -> Void)? = nil,
        queue: DispatchQueue = DispatchQueue(label: "id.art.tracker.perf", qos: .utility)
    ) {
        self.sampler = sampler
        self.intervalMs = intervalMs
        self.device = device
        self.sessionId = sessionId
        self.userId = userId
        self.recordingMode = recordingMode
        self.isModeEnabled = (recordingMode != nil)
        self.modeSelector = modeSelector
        self.uptimeProvider = uptimeProvider
        self.enqueueWithHold = enqueueWithHold
        self.onPromoteSession = onPromoteSession
        self.onDropSession = onDropSession
        self.onRequestUploadFlush = onRequestUploadFlush
        self.queue = queue
        self.queue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        timerLock.withLock {
            timer?.cancel()
            timer = nil
        }
        followUpEndTimer?.cancel()
        followUpEndTimer = nil
    }

    func start() {
        let didStart: Bool = timerLock.withLock {
            guard isModeEnabled, timer == nil else { return false }
            let t = DispatchSource.makeTimerSource(queue: queue)
            let interval = DispatchTimeInterval.milliseconds(intervalMs)
            t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in
                self?.tickOnQueue()
            }
            t.resume()
            timer = t
            return true
        }
        if didStart {
            Reachability.shared.start()
            sampler.startFrames()
        }
    }

    func stop() {
        let didStop: Bool = timerLock.withLock {
            guard let t = timer else { return false }
            t.cancel()
            timer = nil
            return true
        }
        if didStop {
            sampler.stopFrames()
        }
    }

    func evaluateSessionMode(sessionId: String) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            evaluateSessionModeOnQueue(sessionId: sessionId)
        } else {
            queue.async { [weak self] in
                self?.evaluateSessionModeOnQueue(sessionId: sessionId)
            }
        }
    }

    func setRecordingMode(_ mode: ReplayRecordingMode?, sessionId: String) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            applyModeTransitionOnQueue(newMode: mode, sessionId: sessionId)
        } else {
            queue.async { [weak self] in
                self?.applyModeTransitionOnQueue(newMode: mode, sessionId: sessionId)
            }
        }
    }

    func onError() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            onErrorOnQueue()
        } else {
            queue.async { [weak self] in
                self?.onErrorOnQueue()
            }
        }
    }

    func recordMemoryWarning() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            recordMemoryWarningOnQueue()
        } else {
            queue.sync {
                self.recordMemoryWarningOnQueue()
            }
        }
    }

    func tick() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            tickOnQueue()
        } else {
            queue.async { [weak self] in
                self?.tickOnQueue()
            }
        }
    }

    func flush() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            flushOnQueue()
        } else {
            queue.sync {
                self.flushOnQueue()
            }
        }
    }

    private func evaluateSessionModeOnQueue(sessionId: String) {
        guard activeSessionId != sessionId else { return }
        let selected = modeSelector?(sessionId) ?? recordingMode
        applyModeTransitionOnQueue(newMode: selected, sessionId: sessionId)
    }

    private func applyModeTransitionOnQueue(newMode: ReplayRecordingMode?, sessionId: String) {
        if let oldSession = activeSessionId, oldSession != sessionId {
            let inFollowUp = isInFollowUpOnQueue(nowUptime: uptimeProvider())
            if recordingMode == .full || inFollowUp {
                flushOnQueue(overrideHeld: inFollowUp ? false : nil)
            } else if recordingMode == .buffer {
                samples.removeAll(keepingCapacity: true)
                bufferedSessionId = nil
                firstBufferedSampleUptime = nil
                onDropSession?(oldSession)
            }
            followUpEndTimer?.cancel()
            followUpEndTimer = nil
            followUpUntilUptime = nil
        } else if let buffered = bufferedSessionId, buffered != sessionId {
            // Fallback for callers that rotated sessionId before activeSessionId was bound.
            if recordingMode == .full {
                flushOnQueue()
            } else if recordingMode == .buffer {
                samples.removeAll(keepingCapacity: true)
                bufferedSessionId = nil
                firstBufferedSampleUptime = nil
                onDropSession?(buffered)
            }
        }

        recordingMode = newMode
        activeSessionId = sessionId
        timerLock.withLock {
            isModeEnabled = (newMode != nil)
        }

        if newMode == nil {
            samples.removeAll(keepingCapacity: true)
            bufferedSessionId = nil
            firstBufferedSampleUptime = nil
            stop()
        }
    }

    private func isInFollowUpOnQueue(nowUptime: TimeInterval) -> Bool {
        if let until = followUpUntilUptime {
            return nowUptime < until
        }
        return false
    }

    private func isCurrentHeldOnQueue(nowUptime: TimeInterval) -> Bool {
        guard recordingMode == .buffer else { return false }
        return !isInFollowUpOnQueue(nowUptime: nowUptime)
    }

    private func onErrorOnQueue() {
        guard recordingMode == .buffer else { return }
        guard let currentSession = bufferedSessionId ?? activeSessionId ?? sessionId() else { return }
        let nowUptime = uptimeProvider()
        let nowMs = Int64(nowUptime * 1000.0)
        guard errorPolicy.admit(sessionId: currentSession, nowMs: nowMs) else { return }

        flushOnQueue(overrideHeld: true)
        onPromoteSession?(currentSession)

        followUpUntilUptime = nowUptime + Self.followUpSeconds
        followUpEndTimer?.cancel()
        let endTimer = DispatchSource.makeTimerSource(queue: queue)
        endTimer.schedule(deadline: .now() + Self.followUpSeconds)
        endTimer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.flushOnQueue(overrideHeld: false)
            self.followUpUntilUptime = nil
            self.followUpEndTimer = nil
            self.onRequestUploadFlush?()
        }
        endTimer.resume()
        followUpEndTimer = endTimer
    }

    private func recordMemoryWarningOnQueue() {
        guard let mode = recordingMode else { return }
        guard let sid = activeSessionId ?? sessionId() else { return }
        let held = (mode == .buffer) && isCurrentHeldOnQueue(nowUptime: uptimeProvider())
        let item = Item(
            type: .event,
            name: "perf.memory_warning",
            sessionId: sid,
            userId: userId(),
            attributes: [:]
        )
        enqueueWithHold(item, held)
    }

    private func tickOnQueue() {
        guard let currentSessionId = sessionId() else { return }

        if activeSessionId != currentSessionId {
            evaluateSessionModeOnQueue(sessionId: currentSessionId)
        }
        guard let mode = recordingMode else { return }

        let nowUptime = uptimeProvider()
        if let until = followUpUntilUptime, nowUptime >= until {
            flushOnQueue(overrideHeld: false)
            followUpUntilUptime = nil
            followUpEndTimer?.cancel()
            followUpEndTimer = nil
        }

        let sample = sampler.sample()

        if let currentThermal = sample.thermal {
            if let previousThermal = lastThermal {
                if previousThermal != currentThermal {
                    lastThermal = currentThermal
                    let thermalItem = Item(
                        type: .event,
                        name: "perf.thermal_change",
                        sessionId: currentSessionId,
                        userId: userId(),
                        attributes: [
                            "from": .string(previousThermal),
                            "to": .string(currentThermal)
                        ]
                    )
                    let held = (mode == .buffer) && isCurrentHeldOnQueue(nowUptime: nowUptime)
                    enqueueWithHold(thermalItem, held)
                }
            } else {
                lastThermal = currentThermal
            }
        }

        if samples.isEmpty {
            firstBufferedSampleUptime = nowUptime
        }
        bufferedSessionId = currentSessionId
        samples.append(sample)

        let ramAge = nowUptime - (firstBufferedSampleUptime ?? nowUptime)
        if samples.count >= Self.flushEvery || (mode == .buffer && ramAge >= Self.maxBufferRamAgeSeconds) {
            flushOnQueue()
        }
    }

    private func flushOnQueue(overrideHeld: Bool? = nil) {
        guard !samples.isEmpty else { return }

        let targetSessionId = bufferedSessionId
        let targetUserId = userId()
        let dev = device()
        let held = overrideHeld ?? isCurrentHeldOnQueue(nowUptime: uptimeProvider())

        var deviceObject: [String: JSONValue] = [
            "ram_mb": .number(Double(dev.ramMb)),
            "cores": .number(Double(dev.cores))
        ]
        if let storageMb = dev.storageMb {
            deviceObject["storage_mb"] = .number(Double(storageMb))
        }
        if let osVersion = dev.osVersion, !osVersion.isEmpty {
            deviceObject["os_version"] = .string(String(osVersion.prefix(32)))
        }
        if let refreshHz = dev.refreshHz {
            deviceObject["refresh_hz"] = .number(refreshHz)
        }

        for startIdx in stride(from: 0, to: samples.count, by: Self.maxSamples) {
            let endIdx = min(startIdx + Self.maxSamples, samples.count)
            let chunk = samples[startIdx..<endIdx]
            guard let firstSample = chunk.first else { continue }

            let timestamp = DefaultClock.shared.format(
                date: Date(timeIntervalSince1970: Double(firstSample.t) / 1000.0)
            )
            let item = Item(
                type: .perf,
                name: "perf.samples",
                timestamp: timestamp,
                sessionId: targetSessionId,
                userId: targetUserId,
                attributes: [
                    "v": .number(1),
                    "platform": .string("ios"),
                    "interval_ms": .number(Double(intervalMs)),
                    "device": .object(deviceObject),
                    "samples": .array(chunk.map { $0.toJSON() })
                ]
            )
            enqueueWithHold(item, held)
        }

        samples.removeAll(keepingCapacity: true)
        bufferedSessionId = nil
        firstBufferedSampleUptime = nil
    }
}

