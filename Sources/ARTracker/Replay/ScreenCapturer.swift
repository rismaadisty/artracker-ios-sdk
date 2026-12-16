import Foundation
#if canImport(UIKit)
import UIKit

/// High-performance main-thread screen capturer for `artracker-screen-v1` screenshot replay mode.
@MainActor
public final class ScreenCapturer {
    public var quality: ReplayQuality
    public var targetFps: Double
    public private(set) var effectiveFps: Double
    public var maskAllText: Bool
    public var onFrameCaptured: ((ScreenFramePayload) -> Void)?

    private var timer: DispatchSourceTimer?
    private var periodicFps: Double?
    private var isRunning: Bool = false
    private var isPaused: Bool = false

    // Watchdog
    private var slowCaptureCount: Int = 0
    private var lastSlowCaptureUptime: TimeInterval = 0

    // Duplicate suppression, Keyframe Heartbeat & backpressure state (owned by encodeQueue)
    private final class EncodeState: @unchecked Sendable {
        let lock = UnfairLock()
        var inFlightCount: Int = 0
        var lastFrameHash: UInt32?
        var lastCapturedUptime: TimeInterval = 0
        var lastAppliedResetGeneration: UInt64 = 0
    }
    private let encodeState = EncodeState()
    public var keyframeInterval: TimeInterval = 30.0
    private var hashResetGeneration: UInt64 = 0
    internal var uptimeProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    // Scroll-aware throttling (Opsi 2) & encode backpressure
    public var trackingThrottleInterval: TimeInterval = 1.5
    private var trackingWindowStartUptime: TimeInterval?
    private var pendingPostScrollCapture: Bool = false
    private var isTouchDragging: Bool = false
    internal var isScrolling: (() -> Bool)? = nil
    internal var scheduleOnDefaultRunLoopMode: (@escaping @MainActor () -> Void) -> Void = { block in
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated {
                block()
            }
        }
    }

    private let maxInFlightEncodes: Int = 1

    // Keyboard tracking
    private var keyboardFrame: CGRect?
    private var isKeyboardVisible: Bool = false

    // Active screen name
    private var currentScreenName: String = "App"

    // Observer tokens for cleanup
    private var observerTokens: [NSObjectProtocol] = []

    // Testing hooks
    internal var isAppActive: () -> Bool = {
        UIApplication.shared.applicationState == .active
    }
    internal var windowProvider: (() -> [UIWindow])? = nil
    internal var maskCollector: (UIWindow, Bool) throws -> [CGRect] = MaskingRules.collectMaskRects
    internal var isSensitiveFirstResponderChecker: (UIWindow, Bool) -> Bool = MaskingRules.isSensitiveFirstResponderActive
    internal func setKeyboardFrameForTesting(_ frame: CGRect?) {
        self.keyboardFrame = frame
        self.isKeyboardVisible = (frame != nil && frame!.height > 0)
    }
    internal func flushEncodeQueueForTesting() {
        encodeQueue.sync {}
    }
    public func flushPendingEncodes(completion: @escaping @Sendable () -> Void) {
        encodeQueue.async {
            completion()
        }
    }

    // Background worker for JPEG compression + base64 encoding
    private let encodeQueue = DispatchQueue(label: "com.artracker.replay.encoder", qos: .userInitiated)

    public init(
        quality: ReplayQuality = .standard,
        fps: Double = 2.0,
        maskAllText: Bool = false
    ) {
        self.quality = quality
        let clampedFps = max(0.5, min(fps, 10.0))
        self.targetFps = clampedFps
        self.effectiveFps = clampedFps
        self.periodicFps = clampedFps
        self.maskAllText = maskAllText

        setupNotificationObservers()
    }

    public func setScreenName(_ name: String) {
        self.currentScreenName = name
    }

    public func setPeriodicFps(_ fps: Double?) {
        guard self.periodicFps != fps else { return }
        self.periodicFps = fps
        if isRunning && !isPaused {
            restartTimer()
        }
    }

    public func setTouchDragging(_ dragging: Bool) {
        self.isTouchDragging = dragging
        if !dragging && pendingPostScrollCapture {
            schedulePostScrollCatchUpIfNeeded()
        }
    }

    public func updateFpsCap(_ maxFps: Double) {
        let newTarget = min(self.targetFps, maxFps)
        if newTarget != self.targetFps {
            self.targetFps = max(0.5, min(newTarget, 10.0))
            self.effectiveFps = min(self.effectiveFps, self.targetFps)
            if isRunning && !isPaused {
                restartTimer()
            }
        }
    }

    public func halveEffectiveFps() {
        let newFps = max(0.5, effectiveFps / 2.0)
        if newFps != effectiveFps {
            effectiveFps = newFps
            if isRunning && !isPaused {
                restartTimer()
            }
        }
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        isPaused = false
        restartTimer()
    }

    public func stop() {
        isRunning = false
        isPaused = false
        pendingPostScrollCapture = false
        trackingWindowStartUptime = nil
        isTouchDragging = false
        timer?.cancel()
        timer = nil
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
        observerTokens.removeAll()
    }

    public func captureImmediate(triggerReason: String? = nil, force: Bool = false) {
        guard isRunning else { return }
        if force {
            hashResetGeneration &+= 1
        }
        performCapture(isPeriodic: false, force: force)
    }

    // MARK: - Lifecycle & Notifications

    private func setupNotificationObservers() {
        let t1 = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pauseTimer()
            }
        }

        let t2 = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pauseTimer()
            }
        }

        let t3 = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resumeTimer()
            }
        }

        let t4 = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stop()
            }
        }

        // Keyboard tracking
        let t5 = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                if let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
                    self?.keyboardFrame = frame
                    self?.isKeyboardVisible = frame.height > 0 && frame.origin.y < (UIScreen.main.bounds.height - 10)
                }
            }
        }

        let t6 = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isKeyboardVisible = false
                self?.keyboardFrame = nil
            }
        }

        observerTokens = [t1, t2, t3, t4, t5, t6]
    }

    private func pauseTimer() {
        guard isRunning, !isPaused else { return }
        isPaused = true
        timer?.cancel()
        timer = nil
    }

    private func resumeTimer() {
        guard isRunning, isPaused else { return }
        isPaused = false
        hashResetGeneration &+= 1
        restartTimer()
        performCapture(isPeriodic: false, force: true)
    }

    private func restartTimer() {
        timer?.cancel()
        timer = nil

        guard let pFps = periodicFps else {
            // Nil periodic FPS (dormant state) cancels the timer completely
            return
        }

        let clampedFps = min(pFps, effectiveFps)
        guard clampedFps > 0 else { return }
        let intervalMs = max(1, Int((1.0 / clampedFps) * 1000.0))
        let newTimer = DispatchSource.makeTimerSource(queue: .main)
        newTimer.schedule(deadline: .now() + .milliseconds(intervalMs), repeating: .milliseconds(intervalMs))
        newTimer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard !SessionManager.shared.isExpired else { return }
                self?.performCapture(isPeriodic: true)
            }
        }
        newTimer.resume()
        self.timer = newTimer
    }

    // MARK: - Capture Core

    private func isCurrentlyScrolling() -> Bool {
        if let custom = isScrolling {
            return custom() || isTouchDragging
        }
        return RunLoop.current.currentMode == .tracking || isTouchDragging
    }

    private func schedulePostScrollCatchUpIfNeeded() {
        guard !pendingPostScrollCapture else { return }
        pendingPostScrollCapture = true
        scheduleOnDefaultRunLoopMode { [weak self] in
            guard let self = self, self.isRunning, !self.isPaused else {
                self?.pendingPostScrollCapture = false
                return
            }
            if self.isCurrentlyScrolling() {
                // Still dragging or decelerating; re-arm until scrolling fully settles
                self.pendingPostScrollCapture = false
                self.schedulePostScrollCatchUpIfNeeded()
                return
            }
            self.pendingPostScrollCapture = false
            self.trackingWindowStartUptime = nil
            self.performCapture(isPeriodic: false, force: false)
        }
    }

    private func performCapture(isPeriodic: Bool = false, force: Bool = false) {
        // Strict GPU & Background Guard: prevent 0xbaadca11 termination
        guard isAppActive() else {
            return
        }

        let currentUptime = uptimeProvider()

        if !force {
            // Opsi 2: Skip captures during short/normal scrolls, allow throttled fallback on long non-stop scrolls
            if isCurrentlyScrolling() {
                if let windowStart = trackingWindowStartUptime {
                    if currentUptime - windowStart < trackingThrottleInterval {
                        schedulePostScrollCatchUpIfNeeded()
                        return
                    }
                    trackingWindowStartUptime = currentUptime
                    schedulePostScrollCatchUpIfNeeded()
                } else {
                    trackingWindowStartUptime = currentUptime
                    schedulePostScrollCatchUpIfNeeded()
                    return
                }
            } else {
                trackingWindowStartUptime = nil
                pendingPostScrollCapture = false
            }

            // Backpressure guard for memory-constrained devices (e.g. 3GB RAM)
            let isBusy = encodeState.lock.withLock { encodeState.inFlightCount >= maxInFlightEncodes }
            if isBusy {
                return
            }
        }

        let startTime = CFAbsoluteTimeGetCurrent()

        let allWindows = windowProvider?() ?? getVisibleWindows()
        let windows = allWindows.filter { !WindowFilter.isSystemOverlayWindow($0) }
        guard let primaryWindow = WindowFilter.primaryAppWindow(in: windows) ?? windows.first else {
            return
        }

        let canvasBounds = primaryWindow.bounds
        guard canvasBounds.width > 0 && canvasBounds.height > 0 else {
            return
        }

        // Direct target scale computation: never upscale
        let screenScale = primaryWindow.screen.scale
        let minDimension = min(canvasBounds.width, canvasBounds.height)
        let targetScale = min(screenScale, quality.shortSidePx / max(minDimension, 1.0))

        let format = UIGraphicsImageRendererFormat()
        format.scale = targetScale
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(bounds: canvasBounds, format: format)

        var maskCheckFailed = false
        var hasMaskedContent = false

        // D1: Only traverse for sensitive first responder when keyboard is actually visible
        let shouldCheckKeyboardMask = self.isKeyboardVisible && self.keyboardFrame != nil
        let isFirstResponderSensitive = shouldCheckKeyboardMask && windows.contains { window in
            self.isSensitiveFirstResponderChecker(window, self.maskAllText)
        }

        let capturedImage = renderer.image { ctx in
            // 1. Draw all visible windows in windowLevel order
            for window in windows {
                ctx.cgContext.saveGState()
                // Align window coordinate system to canvas
                let originInCanvas = primaryWindow.convert(window.bounds.origin, from: window)
                ctx.cgContext.translateBy(x: originInCanvas.x, y: originInCanvas.y)
                let drawn = window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
                if !drawn {
                    window.layer.render(in: ctx.cgContext)
                }
                ctx.cgContext.restoreGState()
            }

            // 2. Keyboard masking: if active first responder is sensitive, mask keyboard area
            if isFirstResponderSensitive {
                if let kFrame = self.keyboardFrame, self.isKeyboardVisible {
                    let convertedKFrame = primaryWindow.convert(kFrame, from: nil)
                    let intersection = convertedKFrame.intersection(canvasBounds)
                    if !intersection.isNull && !intersection.isEmpty {
                        hasMaskedContent = true
                        drawMaskBlock(in: intersection, context: ctx.cgContext)
                    }
                }
            }

            // 3. Collect and paint all masked view rects
            do {
                for window in windows {
                    let rects = try self.maskCollector(window, self.maskAllText)
                    for rect in rects {
                        let canvasRect = primaryWindow.convert(rect, from: window)
                        let clipped = canvasRect.intersection(canvasBounds)
                        if !clipped.isNull && !clipped.isEmpty {
                            hasMaskedContent = true
                            drawMaskBlock(in: clipped, context: ctx.cgContext)
                        }
                    }
                }
            } catch {
                // If mask collection throws, mark failed to drop frame
                maskCheckFailed = true
            }
        }

        // A frame whose mask collection throws is dropped, never sent unmasked
        guard !maskCheckFailed else {
            return
        }

        let captureElapsed = CFAbsoluteTimeGetCurrent() - startTime
        handleWatchdog(captureElapsed: captureElapsed)

        // Package frame metadata
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        let screen = self.currentScreenName
        let pixelWidth = Int((canvasBounds.width * targetScale).rounded())
        let pixelHeight = Int((canvasBounds.height * targetScale).rounded())
        let viewportWidth = Double(canvasBounds.width)
        let viewportHeight = Double(canvasBounds.height)
        let jpegQuality = quality.jpegQuality
        let masked = hasMaskedContent
        let hbInterval = self.keyframeInterval
        let generation = self.hashResetGeneration
        let state = self.encodeState
        let onCaptured = self.onFrameCaptured

        state.lock.withLock {
            state.inFlightCount += 1
        }

        // C: Offload duplicate 64x64 hash, JPEG encoding, and Base64 conversion to background queue
        encodeQueue.async {
            defer {
                state.lock.withLock {
                    state.inFlightCount = max(0, state.inFlightCount - 1)
                }
            }

            autoreleasepool {
                if force || generation != state.lastAppliedResetGeneration {
                    state.lastFrameHash = nil
                    state.lastAppliedResetGeneration = generation
                }

                let isHeartbeatDue = isPeriodic && (currentUptime - state.lastCapturedUptime >= hbInterval)

                if let frameHash = Self.compute64x64Hash(image: capturedImage) {
                    if !force && frameHash == state.lastFrameHash && !isHeartbeatDue {
                        return
                    }
                    state.lastFrameHash = frameHash
                }
                state.lastCapturedUptime = currentUptime

                guard let jpegData = capturedImage.jpegData(compressionQuality: jpegQuality) else {
                    return
                }
                let base64 = jpegData.base64EncodedString()
                let payload = ScreenFramePayload(
                    ts: ts,
                    screen: screen,
                    w: pixelWidth,
                    h: pixelHeight,
                    vw: viewportWidth,
                    vh: viewportHeight,
                    mime: "image/jpeg",
                    data: base64,
                    masked: masked
                )

                onCaptured?(payload)
            }
        }
    }

    private func drawMaskBlock(in rect: CGRect, context: CGContext) {
        context.saveGState()
        // Solid opaque dark slate mask matching privacy standard
        context.setFillColor(red: 0.12, green: 0.16, blue: 0.23, alpha: 1.0)
        context.fill(rect)
        context.restoreGState()
    }

    private func getVisibleWindows() -> [UIWindow] {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }

        let sceneWindows = scenes.flatMap { $0.windows }
        let allWindows = sceneWindows.isEmpty ? UIApplication.shared.windows : sceneWindows

        return allWindows
            .filter { !WindowFilter.isSystemOverlayWindow($0) && !$0.isHidden && $0.alpha > 0.01 && $0.bounds.width > 0 && $0.bounds.height > 0 }
            .sorted { $0.windowLevel < $1.windowLevel }
    }

    // MARK: - Watchdog

    internal func handleWatchdog(captureElapsed: TimeInterval, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if captureElapsed > 0.016 { // > 16ms of main-thread time
            slowCaptureCount += 1
            lastSlowCaptureUptime = now
            if slowCaptureCount >= 3 {
                // Halve fps (min 0.5)
                let newFps = max(0.5, effectiveFps / 2.0)
                if newFps != effectiveFps {
                    effectiveFps = newFps
                    restartTimer()
                }
                slowCaptureCount = 0
            }
        } else {
            // Restore fps after 10s without a slow capture
            if effectiveFps < targetFps && (now - lastSlowCaptureUptime >= 10.0) {
                effectiveFps = targetFps
                restartTimer()
            }
        }
    }

    // MARK: - Duplicate Detection (64x64 Grayscale CRC)

    private static func compute64x64Hash(image: UIImage) -> UInt32? {
        guard let cgImage = image.cgImage else { return nil }
        let width = 64
        let height = 64
        var pixelData = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()

        guard let context = CGContext(
            data: &pixelData,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        return pixelData.withUnsafeBytes { raw in
            CRC32.checksum(data: Data(raw))
        }
    }

    deinit {
        timer?.cancel()
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}
#endif

