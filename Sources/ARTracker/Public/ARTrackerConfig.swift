import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Image quality preset for session replay mode.
public enum ReplayQuality: String, Sendable, Codable {
    case low
    case standard
    case high

    public var shortSidePx: CGFloat {
        switch self {
        case .low: return 480
        case .standard: return 720
        case .high: return 1080
        }
    }

    public var jpegQuality: CGFloat {
        switch self {
        case .low: return 0.5
        case .standard: return 0.6
        case .high: return 0.75
        }
    }

    public var lowerPreset: ReplayQuality {
        switch self {
        case .high: return .standard
        case .standard, .low: return .low
        }
    }
}

/// Configuration options for the ARTracker SDK.
public struct ARTrackerConfig: Sendable {
    /// Target environment (e.g., "production", "development", "staging").
    /// Truncated to 64 chars per backend ingest specification.
    public var environment: String

    /// Optional explicit app version string. If nil, inferred from Bundle.main.
    public var appVersion: String?

    /// Automatically capture URLSession network requests. Default: true.
    public var enableNetworkCapture: Bool

    /// Automatically capture screen appearances (UIViewController / SwiftUI). Default: true.
    public var enableViewCapture: Bool

    /// Automatically record visual session replay stream. Default: true.
    public var enableSessionReplay: Bool

    /// Visual quality preset for session replay. Default: .standard (720px / JPEG 0.6).
    public var replayQuality: ReplayQuality

    /// Target frames per second in session replay. Clamped 0.5...10.0, default: 2.0.
    public var replayFramesPerSecond: Double

    /// Mask all text fields in captured view hierarchy. Default: false.
    public var maskAllText: Bool

    /// If true, only uploads when connected to Wi-Fi. Default: false (cellular & Wi-Fi allowed).
    public var wifiOnly: Bool

    /// Maximum breadcrumbs kept in rolling buffer. Default: 50.
    public var maxBreadcrumbs: Int

    /// Maximum items per batch upload. Backend limit is 500, default: 100.
    public var maxBatchItems: Int

    /// Periodic flush interval in seconds. Default: 30.0.
    public var flushInterval: TimeInterval

    /// Event sampling rate from 0.0 to 1.0. Default: 1.0 (100%).
    public var sampleRate: Double

    /// Swizzle URLSession.dataTask for all sessions instead of URLProtocol. Default: false.
    public var instrumentAllSessions: Bool

    /// Enable verbose SDK internal logging for debugging. Default: false.
    public var debugLogging: Bool

    /// Enable foreground CPU, memory, frame rate, and thermal sampling. Default: false.
    public var enablePerformanceMonitoring: Bool

    /// Sampling interval in seconds for performance profiling. Clamped 0.5...10.0, default: 1.0.
    public var performanceSampleInterval: TimeInterval

    /// Inactivity interval in seconds before replay transitions to IDLE (0.2 fps). Clamped >= 5.0, default: 30.0.
    public var replayIdleAfter: TimeInterval

    /// Inactivity interval in seconds before replay transitions to DORMANT (0 fps). Clamped > replayIdleAfter, default: 180.0.
    public var replayDormantAfter: TimeInterval

    public static let defaultSessionTimeout: TimeInterval = 1800.0
    public static let minimumSessionTimeout: TimeInterval = 1.0

    /// Idle time in seconds after which the next user activity or foreground return starts a new session. Minimum 1.0, default 1800.0 (30 minutes).
    public var sessionTimeout: TimeInterval

    /// Automatically track app startup duration and phases (cold, warm, hot). Default: true.
    public var enableAppStartTracking: Bool

    /// Enable low-overhead main-thread stack sampling during cold app launch. Default: false.
    public var enableStartupProfiling: Bool

    /// Sample rate for startup profiling on cold launches from 0.0 to 1.0. Default: 0.1 (10%).
    public var startupProfileSampleRate: Double

    /// Share of sessions (0.0...1.0) recorded in full (FULL mode) and uploaded continuously. Default: 0.0.
    public var replaySampleRate: Double

    /// Share of remaining sessions (0.0...1.0) recorded in BUFFER mode (kept on device, uploaded only around errors/crashes). Default: 1.0.
    public var replayOnErrorSampleRate: Double

    /// Share of sessions (0.0...1.0) profiled in full (FULL mode) and uploaded continuously. Default: 0.0.
    public var performanceSampleRate: Double

    /// Share of remaining sessions (0.0...1.0) profiled in BUFFER mode (kept on device, uploaded only around errors/crashes). Default: 1.0.
    public var performanceOnErrorSampleRate: Double

    internal static func normalizedSessionTimeout(_ value: TimeInterval) -> TimeInterval {
        guard value.isFinite else {
            Log.warn("sessionTimeout must be a finite number; using default 1800")
            return defaultSessionTimeout
        }
        return max(minimumSessionTimeout, value)
    }

    public init(
        environment: String = "production",
        appVersion: String? = nil,
        enableNetworkCapture: Bool = true,
        enableViewCapture: Bool = true,
        enableSessionReplay: Bool = true,
        replayQuality: ReplayQuality = .standard,
        replayFramesPerSecond: Double = 2.0,
        maskAllText: Bool = false,
        wifiOnly: Bool = false,
        maxBreadcrumbs: Int = 50,
        maxBatchItems: Int = 100,
        flushInterval: TimeInterval = 30.0,
        sampleRate: Double = 1.0,
        instrumentAllSessions: Bool = false,
        debugLogging: Bool = false,
        enablePerformanceMonitoring: Bool = false,
        performanceSampleInterval: TimeInterval = 1.0,
        replayIdleAfter: TimeInterval = 30.0,
        replayDormantAfter: TimeInterval = 180.0,
        sessionTimeout: TimeInterval = ARTrackerConfig.defaultSessionTimeout,
        enableAppStartTracking: Bool = true,
        enableStartupProfiling: Bool = false,
        startupProfileSampleRate: Double = 0.1,
        replaySampleRate: Double = 0.0,
        replayOnErrorSampleRate: Double = 1.0,
        performanceSampleRate: Double = 0.0,
        performanceOnErrorSampleRate: Double = 1.0
    ) {
        self.environment = String(environment.prefix(64))
        self.appVersion = appVersion.map { String($0.prefix(64)) }
        self.enableNetworkCapture = enableNetworkCapture
        self.enableViewCapture = enableViewCapture
        self.enableSessionReplay = enableSessionReplay
        self.replayQuality = replayQuality
        self.replayFramesPerSecond = max(0.5, min(replayFramesPerSecond, 10.0))
        self.maskAllText = maskAllText
        self.wifiOnly = wifiOnly
        self.maxBreadcrumbs = max(10, min(maxBreadcrumbs, 200))
        self.maxBatchItems = max(1, min(maxBatchItems, 500))
        self.flushInterval = max(1.0, flushInterval)
        self.sampleRate = max(0.0, min(sampleRate, 1.0))
        self.instrumentAllSessions = instrumentAllSessions
        self.debugLogging = debugLogging
        self.enablePerformanceMonitoring = enablePerformanceMonitoring
        self.performanceSampleInterval = max(0.5, min(performanceSampleInterval, 10.0))
        self.replayIdleAfter = max(5.0, replayIdleAfter)
        self.replayDormantAfter = replayDormantAfter > self.replayIdleAfter ? replayDormantAfter : self.replayIdleAfter + 1.0
        self.sessionTimeout = Self.normalizedSessionTimeout(sessionTimeout)
        self.enableAppStartTracking = enableAppStartTracking
        self.enableStartupProfiling = enableStartupProfiling
        self.startupProfileSampleRate = max(0.0, min(startupProfileSampleRate, 1.0))
        self.replaySampleRate = replaySampleRate.isFinite ? max(0.0, min(replaySampleRate, 1.0)) : 0.0
        self.replayOnErrorSampleRate = replayOnErrorSampleRate.isFinite ? max(0.0, min(replayOnErrorSampleRate, 1.0)) : 1.0
        self.performanceSampleRate = performanceSampleRate.isFinite ? max(0.0, min(performanceSampleRate, 1.0)) : 0.0
        self.performanceOnErrorSampleRate = performanceOnErrorSampleRate.isFinite ? max(0.0, min(performanceOnErrorSampleRate, 1.0)) : 1.0
    }
}

