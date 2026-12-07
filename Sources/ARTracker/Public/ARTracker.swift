import Foundation
import ARTrackerNative
#if canImport(UIKit)
import UIKit
#endif

public final class ARTracker: @unchecked Sendable {
    public static let shared = ARTracker()

    private let lock = UnfairLock()
    private var _isInstalled: Bool = false
    private var _config: ARTrackerConfig?
    private var _endpoint: URL?
    private var _appKey: String?
    private var _crashEngine: CrashEngine?
    private var _diskQueue: DiskQueue?
    private var _uploader: Uploader?
    private var _perfMonitor: PerfMonitor?
    private var _perfSessionObserver: NSObjectProtocol?
    private var _identity: IdentityController?
    private var _appStartTracker: AppStartTracker?
    #if canImport(UIKit)
    private var _appStartObserver: AppStartObserver?
    #endif
    private var _profileStore: ProfileStore?
    private var _profileUploader: ProfileUploader?
    private var pendingItems: [Item] = []
    private var sessionStartUptime: TimeInterval = ProcessInfo.processInfo.systemUptime

    internal var appStartTrackerForTesting: AppStartTracker? {
        lock.withLock { _appStartTracker }
    }

    private var currentDiskQueue: DiskQueue? { lock.withLock { _diskQueue } }
    private var currentUploader: Uploader? { lock.withLock { _uploader } }
    private var currentPerfMonitor: PerfMonitor? { lock.withLock { _perfMonitor } }
    private var currentIdentity: IdentityController? { lock.withLock { _identity } }
    private var hasEmittedInitialSessionStart: Bool = false
    private let processStartDate: Date = Date()

    public static var isInstalled: Bool {
        shared.lock.withLock { shared._isInstalled }
    }

    public static func configure(
        endpoint: String,
        appKey: String,
        config: ARTrackerConfig = ARTrackerConfig(),
        crashEngine: CrashEngine = PLCrashReporterEngine()
    ) {
        shared.configurePhaseA(
            endpointString: endpoint,
            appKey: appKey,
            config: config,
            crashEngine: crashEngine
        )
    }

    // MARK: - Fase A (Main Thread, <= 2ms target, non-blocking)
    private func configurePhaseA(
        endpointString: String,
        appKey: String,
        config: ARTrackerConfig,
        crashEngine: CrashEngine
    ) {
        LaunchMetrics.shared.markPhaseAStart()

        let alreadyInstalled: Bool = lock.withLock {
            if _isInstalled { return true }
            _isInstalled = true
            return false
        }
        guard !alreadyInstalled else {
            LaunchMetrics.shared.markPhaseAEnd()
            return
        }

        if config.debugLogging {
            Log.shared.level = .debug
        }

        guard let epURL = URL(string: endpointString) else {
            Log.error("Invalid endpoint URL: \(endpointString)")
            LaunchMetrics.shared.markPhaseAEnd()
            return
        }

        self._config = config
        self._endpoint = epURL
        self._appKey = appKey
        self._crashEngine = crashEngine
        self.sessionStartUptime = ProcessInfo.processInfo.systemUptime

        startAppStartTracking(config: config)

        let identity = IdentityController(session: SessionManager.shared)
        lock.withLock {
            self._identity = identity
        }

        Self.applySessionConfig(config, to: SessionManager.shared)
        _ = SessionManager.shared.sessionId

        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillTerminate),
            name: UIApplication.willTerminateNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppMemoryWarning),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
        #endif

        // Install crash engine (Mach + Signal)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try crashEngine.install()
                Log.info("Crash engine installed successfully.")
            } catch {
                Log.error("Failed to install crash engine: \(error.localizedDescription)")
            }
        }

        LaunchMetrics.shared.markPhaseAEnd()

        // Transition to Fase B after first runloop cycle
        DispatchQueue.main.async { [weak self] in
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.configurePhaseB()
            }
        }
    }

    // MARK: - Fase B (Utility Queue, Background)
    private func configurePhaseB() {
        guard let config = self._config,
              let endpoint = self._endpoint,
              let appKey = self._appKey else {
            return
        }

        // 1. Crash Context Store (mmap)
        CrashContextStore.shared.initialize()

        // 2. Disk Queue SQLite WAL
        let queue = DiskQueue()
        lock.withLock {
            self._diskQueue = queue
        }
        drainPendingItems(into: queue)

        // 3. Process Pending Crash Reports (PLCrashReporter)
        let recoveredCrashes = processPendingCrashReports(queue: queue)

        // 4. Foreground OOM Detection (GAP-02)
        let abnormalExit = checkAbnormalTermination(queue: queue, config: config)
        TerminationDetector.shared.markStarted()

        let previousRunCrashed = (recoveredCrashes > 0) || abnormalExit

        // 5. Reachability & MetricKit (GAP-01)
        Reachability.shared.start()
        MetricKitSubscriber.shared.enable()

        // 6. Network Instrumentation (GAP-05)
        if config.enableNetworkCapture {
            URLSessionInstrumentation.shared.enable(
                endpointURL: endpoint,
                instrumentAllSessions: config.instrumentAllSessions
            )
        }

        // 7. View Tree Swizzle & Always-on Touch Tracking
        #if canImport(UIKit)
        DispatchQueue.main.async {
            TouchTracker.shared.startActivityTracking {
                SessionManager.shared.recordUserActivity()
            }
            if config.enableViewCapture {
                UISwizzle.shared.enable()
            }
        }
        #endif

        // 8. Start Uploader
        let uploader = Uploader(
            endpoint: endpoint,
            appKey: appKey,
            config: config,
            queue: queue
        )
        lock.withLock {
            self._uploader = uploader
        }
        uploader.start()

        // 8.0 Start Profile Uploader
        let profileStore = lock.withLock { self._profileStore } ?? ProfileStore()
        let profileUploader = ProfileUploader(
            endpoint: endpoint,
            appKey: appKey,
            store: profileStore,
            canUpload: { [weak self] in
                guard let config = self?.lock.withLock({ self?._config }) else { return false }
                return Reachability.shared.canUpload(wifiOnly: config.wifiOnly)
            }
        )
        lock.withLock {
            self._profileStore = profileStore
            self._profileUploader = profileUploader
        }
        profileUploader.flush()

        // 8.1 Start Session Replay Engine if enabled
        if config.enableSessionReplay {
            ReplayEngine.shared.start(
                endpoint: endpoint,
                appKey: appKey,
                environment: config.environment,
                maskAllText: config.maskAllText,
                wifiOnly: config.wifiOnly,
                quality: config.replayQuality,
                fps: config.replayFramesPerSecond,
                idleAfterMs: Int64(config.replayIdleAfter * 1000.0),
                dormantAfterMs: Int64(config.replayDormantAfter * 1000.0),
                sampleRate: config.replaySampleRate,
                onErrorSampleRate: config.replayOnErrorSampleRate
            )
            ReplayEngine.shared.handlePreviousRunHoldings(
                previousRunCrashed: previousRunCrashed,
                processStartDate: processStartDate
            )
        } else {
            ReplayDiskQueue().dropHeldBefore(processStartDate)
        }

        // 8.2 Start Performance Monitor if enabled (and handle previous run held perf items)
        if config.enablePerformanceMonitoring {
            if previousRunCrashed {
                let promotedPerf = queue.promoteHeldBefore(processStartDate)
                if promotedPerf > 0 {
                    Log.debug("Perf buffer promoted after crash: \(promotedPerf) batch(es)")
                }
            } else {
                _ = queue.dropHeldBefore(processStartDate)
            }
        } else {
            _ = queue.dropHeldBefore(processStartDate)
        }
        startPerfMonitorIfNeeded(config: config)

        // 9. API Key Early Validation (GAP-06)
        validateAPIKey(endpoint: endpoint, appKey: appKey, uploader: uploader)

        // 10. Automatic Session Lifecycle Event (aligned with Android)
        if let identity = currentIdentity {
            identity.attachQueue(queue)
            SessionManager.shared.listener = identity
            identity.sessionDidStart(id: SessionManager.shared.sessionId)
        } else {
            SessionManager.shared.listener = self
            sessionDidStart(id: SessionManager.shared.sessionId)
        }

        Log.info("ARTracker Phase B completed. SDK active.")
    }

    @discardableResult
    private func checkAbnormalTermination(queue: DiskQueue, config: ARTrackerConfig) -> Bool {
        guard let engine = _crashEngine, engine.pendingReportCount() == 0 else {
            return false
        }

        if TerminationDetector.shared.didAbnormallyTerminateInForeground() {
            let prevContext = CrashContextStore.shared.readPreviousContext()
            let devCtx = DeviceContext.capture(config: config)
            var attrs: [String: JSONValue] = [
                "reason": .string("oom_or_jetsam"),
                "is_fatal": .bool(true),
                "device_info": DeviceContext.buildDeviceInfoAttribute(from: devCtx)
            ]

            if let prev = prevContext {
                let crumbJSONs: [JSONValue] = prev.breadcrumbs.map { c in
                    .object([
                        "type": .string(c.type),
                        "category": .string(c.category),
                        "message": .string(c.message),
                        "timestamp": .string(c.timestamp)
                    ])
                }
                attrs["breadcrumbs"] = .array(crumbJSONs)
            }

            let oomItem = Item(
                type: .log,
                name: "app.abnormal_exit",
                level: .error,
                message: "Application terminated abnormally in foreground (likely OOM / Jetsam)",
                sessionId: prevContext?.sessionId ?? SessionManager.shared.sessionId,
                userId: prevContext?.userId ?? SessionManager.shared.userId,
                attributes: attrs
            )
            _ = queue.enqueue(oomItem)
            Log.warn("Detected previous abnormal foreground termination (OOM). Queued telemetry.")
            return true
        }
        return false
    }

    @discardableResult
    private func processPendingCrashReports(queue: DiskQueue) -> Int {
        guard let engine = _crashEngine else { return 0 }
        let count = engine.pendingReportCount()
        guard count > 0 else { return 0 }

        do {
            let reports = try engine.readPendingReports()
            let prevContext = CrashContextStore.shared.readPreviousContext()
            let devCtx = _config.map { DeviceContext.capture(config: $0) }
                ?? DeviceContext.capture(config: ARTrackerConfig())

            for rep in reports {
                var attrs: [String: JSONValue] = [
                    "stack_trace": .string(rep.stackTrace),
                    "error_type": .string(rep.errorType),
                    "is_fatal": .bool(rep.isFatal),
                    "thread": .string(rep.thread),
                    "device_info": DeviceContext.buildDeviceInfoAttribute(from: devCtx)
                ]

                if let prev = prevContext {
                    let crumbJSONs: [JSONValue] = prev.breadcrumbs.map { c in
                        .object([
                            "type": .string(c.type),
                            "category": .string(c.category),
                            "message": .string(c.message),
                            "timestamp": .string(c.timestamp)
                        ])
                    }
                    attrs["breadcrumbs"] = .array(crumbJSONs)
                }

                if !rep.binaryImages.isEmpty {
                    let imageJSONs: [JSONValue] = rep.binaryImages.map { img in
                        .object([
                            "uuid": .string(img.uuid),
                            "name": .string(img.name),
                            "load_address": .string(img.loadAddress)
                        ])
                    }
                    attrs["binary_images"] = .array(imageJSONs)
                }

                let crashItem = Item(
                    type: .log,
                    name: "crash",
                    level: .fatal,
                    message: rep.message,
                    timestamp: rep.timestamp,
                    sessionId: prevContext?.sessionId ?? SessionManager.shared.sessionId,
                    userId: prevContext?.userId ?? SessionManager.shared.userId,
                    attributes: attrs
                )

                _ = queue.enqueue(crashItem)
            }

            try engine.purge()
            CrashContextStore.shared.purgePreviousContext()
            Log.info("Processed and purged \(reports.count) pending crash report(s).")
            return reports.count
        } catch {
            Log.error("Error processing pending crash reports: \(error.localizedDescription)")
            return 0
        }
    }

    private func validateAPIKey(endpoint: URL, appKey: String, uploader: Uploader) {
        var validateURL = endpoint
        if !validateURL.path.hasSuffix("/api/v1/sdk/validate") {
            validateURL = validateURL.appendingPathComponent("api/v1/sdk/validate")
        }

        var request = URLRequest(url: validateURL)
        request.httpMethod = "GET"
        request.setValue(appKey, forHTTPHeaderField: "X-Artracker-Key")
        request.timeoutInterval = 10

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = sessionConfig.protocolClasses?.filter { $0 != ARTrackerURLProtocol.self }
        let session = URLSession(configuration: sessionConfig)

        session.dataTask(with: request) { _, response, _ in
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 401 || http.statusCode == 403 {
                    uploader.disable()
                    self.lock.withLock { self._profileUploader }?.disable()
                    self.currentPerfMonitor?.stop()
                    ReplayEngine.shared.disableAndClear()
                    Log.error("API Key validation failed (HTTP \(http.statusCode)). ARTracker disabled.")
                } else if http.statusCode == 200 {
                    Log.info("API Key validated successfully.")
                }
            }
        }.resume()
    }

    // MARK: - Public Runtime API

    public static func identify(userId: String, traits: [String: Any] = [:]) {
        if let identity = shared.currentIdentity {
            identity.identify(userId: userId, traits: traits)
        } else {
            // If called before configure, persist userId and let Phase A/B identity pick it up
            let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                SessionManager.shared.userId = trimmed
                CrashContextStore.shared.recordUserId(trimmed)
            }
        }
    }

    public static func reset() {
        if let identity = shared.currentIdentity {
            identity.reset()
        } else {
            SessionManager.shared.userId = nil
            CrashContextStore.shared.recordUserId(nil)
        }
    }

    @available(*, deprecated, message: "Use identify(userId:traits:) / reset()")
    public static func setUser(id: String?) {
        if let uid = id {
            identify(userId: uid)
        } else {
            reset()
        }
    }

    public static func setScreen(_ name: String) {
        #if canImport(UIKit)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                let windows = UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene })
                    .flatMap({ $0.windows })
                if let window = WindowFilter.primaryAppWindow(in: windows) {
                    shared.recordScreenView(name: name, view: window.rootViewController?.view)
                    return
                }
                recordScreenFallback(name: name)
            }
            return
        } else {
            DispatchQueue.main.async {
                setScreen(name)
            }
            return
        }
        #else
        recordScreenFallback(name: name)
        #endif
    }

    private static func recordScreenFallback(name: String) {
        BreadcrumbStore.shared.add(
            Breadcrumb(type: "navigation", category: "ui", message: "screen.view \(name)")
        )

        let item = Item(
            type: .event,
            name: "screen.view",
            sessionId: SessionManager.shared.sessionId,
            userId: SessionManager.shared.userId,
            attributes: [
                "screen": .string(name),
                "presentation": .string("manual")
            ]
        )
        shared.enqueueItem(item)
    }

    public static func breadcrumb(
        _ message: String,
        category: String = "ui",
        type: String = "default"
    ) {
        BreadcrumbStore.shared.add(
            Breadcrumb(type: type, category: category, message: message)
        )
    }

    public static func capture(
        error: Error,
        message: String? = nil,
        attributes: [String: Any]? = nil
    ) {
        var attrs: [String: JSONValue] = [:]
        if let custom = attributes {
            for (k, v) in custom {
                attrs[k] = JSONValue.from(v)
            }
        }
        let nsError = error as NSError
        attrs["domain"] = .string(nsError.domain)
        attrs["code"] = .number(Double(nsError.code))

        // GAP-04: Call Stack symbols
        if attrs["stack_trace"] == nil {
            let symbols = Thread.callStackSymbols.dropFirst(2).prefix(60).joined(separator: "\n")
            attrs["stack_trace"] = .string(symbols)
        }

        // GAP-04: Breadcrumbs
        if attrs["breadcrumbs"] == nil {
            attrs["breadcrumbs"] = BreadcrumbStore.shared.asJSONValue()
        }

        // GAP-04: Device Info
        if attrs["device_info"] == nil, let config = shared._config {
            let devCtx = DeviceContext.capture(config: config)
            attrs["device_info"] = DeviceContext.buildDeviceInfoAttribute(from: devCtx)
        }

        let msg = message ?? error.localizedDescription
        ReplayEngine.shared.onError()
        let item = Item(
            type: .log,
            name: "error",
            level: .error,
            message: msg,
            sessionId: SessionManager.shared.sessionId,
            userId: SessionManager.shared.userId,
            attributes: attrs
        )
        shared.enqueueItem(item)
    }

    public static func flush(completion: (@Sendable () -> Void)? = nil) {
        shared.currentPerfMonitor?.flush()
        ReplayEngine.shared.flush()
        shared.lock.withLock { shared._profileUploader }?.flush()
        shared.currentUploader?.flush(completion: completion)
    }

    public static func debugMetrics(completion: @escaping @Sendable (TrackerMetricsSummary) -> Void) {
        let qDepth = shared.currentDiskQueue?.count() ?? 0
        let launchA = LaunchMetrics.shared.phaseAMs
        let summary = Metrics.shared.snapshot(queueDepth: qDepth, launchPhaseAMs: launchA)
        completion(summary)
    }

    public static func handleBackgroundEvents(_ completionHandler: @escaping () -> Void) {
        flush {
            completionHandler()
        }
    }

    private static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoFormatterPlain = ISO8601DateFormatter()

    public func enqueueItem(_ item: Item) {
        if item.level == .error || item.level == .fatal {
            // Check if item was created in current process
            let isCurrentProcess: Bool
            if let itemDate = Self.isoFormatterWithFractional.date(from: item.timestamp)
                ?? Self.isoFormatterPlain.date(from: item.timestamp) {
                isCurrentProcess = itemDate >= processStartDate
            } else {
                isCurrentProcess = true
            }
            if isCurrentProcess {
                ReplayEngine.shared.onError()
                currentPerfMonitor?.onError()
            }
        }
        _ = currentDiskQueue?.enqueue(item)
    }

    internal func enqueuePerfItem(_ item: Item, held: Bool) {
        _ = currentDiskQueue?.enqueue(item, held: held)
    }

    public func enqueueOrBuffer(_ item: Item) {
        lock.withLock {
            if let queue = _diskQueue {
                _ = queue.enqueue(item)
            } else {
                if pendingItems.count >= 20 {
                    pendingItems.removeFirst()
                }
                pendingItems.append(item)
            }
        }
    }

    internal func drainPendingItems(into queue: DiskQueue) {
        let items: [Item] = lock.withLock {
            let drained = pendingItems
            pendingItems.removeAll()
            return drained
        }
        for item in items {
            _ = queue.enqueue(item)
        }
    }

    internal func _testResetQueue() {
        lock.withLock {
            _diskQueue = nil
            pendingItems.removeAll()
        }
    }

    #if canImport(UIKit)
    @MainActor
    public func recordScreenView(name: String, view: UIView?) {
        let attrs: [String: JSONValue] = [
            "screen": .string(name),
            "presentation": .string("push")
        ]

        if let config = _config, config.enableSessionReplay {
            ReplayEngine.shared.captureFullSnapshot(triggerReason: "screen.view", screenName: name)
        }

        BreadcrumbStore.shared.add(
            Breadcrumb(type: "navigation", category: "ui", message: "screen.view \(name)")
        )

        let item = Item(
            type: .event,
            name: "screen.view",
            sessionId: SessionManager.shared.sessionId,
            userId: SessionManager.shared.userId,
            attributes: attrs
        )
        enqueueItem(item)
    }
    #endif

    /// Manually triggers an immediate screenshot capture in session replay mode.
    /// - Parameter reason: Descriptive context for the capture (debug-logged only).
    public static func captureReplayFrame(reason: String = "manual") {
        Log.debug("ARTracker: Manual captureReplayFrame requested with reason: \(reason)")
        #if canImport(UIKit)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                ReplayEngine.shared.trigger(.manual)
            }
        } else {
            Task { @MainActor in
                ReplayEngine.shared.trigger(.manual)
            }
        }
        #endif
    }

    // MARK: - Performance Monitor & Lifecycle

    internal func startPerfMonitorIfNeeded(config: ARTrackerConfig) {
        guard config.enablePerformanceMonitoring else { return }
        #if canImport(UIKit)
        let frameSource: FrameSource? = DisplayLinkFrameSource()
        #else
        let frameSource: FrameSource? = nil
        #endif
        let sampler = PerfSampler(frames: frameSource)
        let intervalMs = Int((config.performanceSampleInterval * 1000.0).rounded())
        let initialSessionId = SessionManager.shared.sessionId
        let initialMode = ReplayRecordingMode.select(
            sessionId: initialSessionId,
            sampleRate: config.performanceSampleRate,
            onErrorSampleRate: config.performanceOnErrorSampleRate
        )
        let monitor = PerfMonitor(
            sampler: sampler,
            intervalMs: intervalMs,
            device: { PerfDevice.current(refreshHz: sampler.lastRefreshHz) },
            sessionId: { SessionManager.shared.peekSessionId() },
            userId: { SessionManager.shared.userId },
            recordingMode: initialMode,
            modeSelector: { sessId in
                ReplayRecordingMode.select(
                    sessionId: sessId,
                    sampleRate: config.performanceSampleRate,
                    onErrorSampleRate: config.performanceOnErrorSampleRate
                )
            },
            enqueueWithHold: { [weak self] item, held in
                self?.enqueuePerfItem(item, held: held)
            },
            onPromoteSession: { [weak self] sessId in
                if let promoted = self?.currentDiskQueue?.promoteHeld(sessionId: sessId), promoted > 0 {
                    self?.currentUploader?.flush()
                }
            },
            onDropSession: { [weak self] sessId in
                _ = self?.currentDiskQueue?.dropHeld(sessionId: sessId)
            },
            onRequestUploadFlush: { [weak self] in
                self?.currentUploader?.flush()
            }
        )
        let observer = NotificationCenter.default.addObserver(
            forName: SessionManager.sessionDidRotateNotification,
            object: nil,
            queue: nil
        ) { [weak monitor] note in
            let nextId = (note.userInfo?["sessionId"] as? String) ?? SessionManager.shared.sessionId
            monitor?.evaluateSessionMode(sessionId: nextId)
        }
        lock.withLock {
            if let oldObserver = _perfSessionObserver {
                NotificationCenter.default.removeObserver(oldObserver)
            }
            _perfSessionObserver = observer
            _perfMonitor = monitor
        }
        monitor.evaluateSessionMode(sessionId: initialSessionId)
        monitor.start()
    }

    internal func _testInstallPerfMonitor(_ m: PerfMonitor?, queue: DiskQueue? = nil) {
        lock.withLock {
            _perfMonitor = m
            _diskQueue = queue
        }
    }

    internal var perfMonitorForTesting: PerfMonitor? {
        currentPerfMonitor
    }

    internal static func applySessionConfig(_ config: ARTrackerConfig, to manager: SessionManager) {
        manager.configure(idleTimeout: config.sessionTimeout)
    }

    @objc internal func handleAppDidBecomeActive() {
        SessionManager.shared.onForeground()
        TerminationDetector.shared.setInForeground(true)
        currentUploader?.resumeTimer()
        currentPerfMonitor?.start()
    }

    @objc internal func handleAppDidEnterBackground() {
        let monitor = currentPerfMonitor
        monitor?.stop()
        monitor?.flush()

        SessionManager.shared.persistSession(forced: true)

        TerminationDetector.shared.setInForeground(false)
        ReplayEngine.shared.flush()
        lock.withLock { _profileUploader }?.flush()
        let uploader = currentUploader
        uploader?.suspendTimer()
        uploader?.flush()
    }

    @objc internal func handleAppWillTerminate() {
        TerminationDetector.shared.markCleanShutdown()
    }

    @objc internal func handleAppMemoryWarning() {
        if let monitor = currentPerfMonitor {
            monitor.recordMemoryWarning()
        }
        currentUploader?.flush()
    }

    internal func _testResetSessionStartFlag() {
        lock.withLock {
            hasEmittedInitialSessionStart = false
        }
    }
}

extension ARTracker: SessionLifecycleListener {
    func sessionDidStart(id: String) {
        let isFirst = lock.withLock { () -> Bool in
            let first = !hasEmittedInitialSessionStart
            hasEmittedInitialSessionStart = true
            return first
        }

        var attrs: [String: JSONValue] = [
            "session_id": .string(id)
        ]
        if isFirst {
            attrs["launch_type"] = .string("cold")
        }

        let item = Item(
            type: .session,
            name: "session_start",
            sessionId: id,
            userId: SessionManager.shared.userId,
            attributes: attrs
        )
        enqueueItem(item)
    }

    func sessionDidEnd(id: String, durationMs: Double) {
        let item = Item(
            type: .session,
            name: "session_end",
            sessionId: id,
            userId: SessionManager.shared.userId,
            attributes: [
                "duration_ms": .number(durationMs),
                "session_id": .string(id)
            ]
        )
        enqueueItem(item)
    }
}

// MARK: - App Start Tracking & Startup Profiling

extension ARTracker {
    internal func startAppStartTracking(
        config: ARTrackerConfig,
        random: @escaping () -> Double = { Double.random(in: 0..<1) },
        frameHook: FirstFrameHook? = nil,
        profileStore: ProfileStore? = nil,
        launchContext: LaunchContext? = nil,
        processTimes: ProcessTimes? = nil
    ) {
        guard config.enableAppStartTracking else { return }

        let times = processTimes ?? ProcessTimes.current()

        #if canImport(UIKit)
        let context = launchContext ?? AppStartObserver.launchContext(appState: UIApplication.shared.applicationState)
        #else
        let context = launchContext ?? .foreground
        #endif

        let isCold = (context == .foreground || context == .prewarmed)
        let sampled = config.enableStartupProfiling && isCold && (random() < config.startupProfileSampleRate)

        var sampler: StartupSampler?
        var samplerStarted = false
        if sampled {
            if let s = StartupSampler(), s.start() {
                sampler = s
                samplerStarted = true
            } else {
                Log.warn("StartupSampler failed to initialize or start.")
            }
        }
        let profiled = sampled && samplerStarted

        Log.info("AppStart tracking configured (context: \(context), isCold: \(isCold), enableProfiling: \(config.enableStartupProfiling), sampleRate: \(config.startupProfileSampleRate), profiled: \(profiled), hasProcessStart: \(times.processStartNs != nil))")

        let store = profileStore ?? lock.withLock { self._profileStore } ?? ProfileStore()
        lock.withLock {
            self._profileStore = store
        }

        let tracker = AppStartTracker(
            processTimes: times,
            isDebuggerAttached: DebuggerDetector.isAttached,
            onReport: { [weak self] record in
                sampler?.requestStop()

                Log.info("AppStart reported (type: \(record.type.rawValue), durationMs: \(record.durationMs), profiled: \(record.profiled), startId: \(record.startId))")

                let item = AppStartItem.make(record)
                self?.enqueueOrBuffer(item)

                if record.profiled, let s = sampler {
                    DispatchQueue.global(qos: .utility).async { [weak self] in
                        let raw = s.collect()
                        let profile = StartupProfileBuilder.build(
                            raw: raw,
                            images: ImageTable.current(),
                            anchorNs: record.anchorNs,
                            startId: record.startId
                        )
                        let envelope = ProfileEnvelope(
                            sdk: .current,
                            context: ProfileContext(
                                app_version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
                                build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
                                environment: config.environment
                            ),
                            profile: profile
                        )
                        do {
                            let gzipData = try ProfileBody.gzip(envelope)
                            try store.save(startId: record.startId, body: gzipData)
                            Log.info("Startup profile saved (startId: \(record.startId), samples: \(profile.samples.count), bytes: \(gzipData.count))")
                            self?.lock.withLock { self?._profileUploader }?.flush()
                        } catch {
                            Log.warn("Failed to save or gzip startup profile: \(error)")
                        }
                    }
                }
            },
            onColdAbandoned: {
                sampler?.requestStop()
                DispatchQueue.global(qos: .utility).async {
                    _ = sampler?.collect()
                }
            }
        )

        lock.withLock {
            self._appStartTracker = tracker
        }

        #if canImport(UIKit)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                let observer = AppStartObserver(
                    tracker: tracker,
                    now: artn_now_ns,
                    frameHook: frameHook ?? DisplayLinkFirstFrame()
                )
                observer.install()
                lock.withLock {
                    self._appStartObserver = observer
                }
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let observer = AppStartObserver(
                    tracker: tracker,
                    now: artn_now_ns,
                    frameHook: frameHook ?? DisplayLinkFirstFrame()
                )
                observer.install()
                self.lock.withLock {
                    self._appStartObserver = observer
                }
            }
        }
        #endif

        tracker.configured(at: artn_now_ns(), context: context, profiled: profiled)
    }

    #if canImport(UIKit)
    internal func _testStartAppStartTracking(
        config: ARTrackerConfig,
        random: @escaping () -> Double = { Double.random(in: 0..<1) },
        frameHook: FirstFrameHook? = nil,
        profileStore: ProfileStore? = nil,
        launchContext: LaunchContext? = nil,
        processTimes: ProcessTimes? = nil
    ) {
        startAppStartTracking(
            config: config,
            random: random,
            frameHook: frameHook,
            profileStore: profileStore,
            launchContext: launchContext,
            processTimes: processTimes
        )
    }
    #endif
}
