#if canImport(UIKit)
import UIKit
import ARTrackerNative

public final class DisplayLinkFirstFrame: FirstFrameHook, @unchecked Sendable {
    private var displayLink: CADisplayLink?
    private var onFrame: (() -> Void)?

    public init() {}

    public func await(_ onFrame: @escaping () -> Void) {
        cancel()
        self.onFrame = onFrame
        let link = CADisplayLink(target: self, selector: #selector(handleTick))
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    public func cancel() {
        displayLink?.invalidate()
        displayLink = nil
        onFrame = nil
    }

    @objc private func handleTick() {
        let callback = onFrame
        cancel()
        callback?()
    }

    deinit {
        cancel()
    }
}

@MainActor
public final class AppStartObserver {
    private let tracker: AppStartTracker
    private let now: () -> UInt64
    private let frameHook: FirstFrameHook
    private var isInstalled: Bool = false
    private var backgroundCheckWorkItem: DispatchWorkItem?

    public init(
        tracker: AppStartTracker,
        now: @escaping () -> UInt64 = artn_now_ns,
        frameHook: FirstFrameHook = DisplayLinkFirstFrame()
    ) {
        self.tracker = tracker
        self.now = now
        self.frameHook = frameHook
    }

    public func install() {
        guard !isInstalled else { return }
        isInstalled = true

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidFinishLaunching),
            name: UIApplication.didFinishLaunchingNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
    }

    @objc private func handleDidFinishLaunching() {
        tracker.didFinishLaunching(at: now())
        scheduleBackgroundLaunchConfirmation()
    }

    @objc private func handleDidBecomeActive() {
        cancelBackgroundLaunchConfirmation()
        tracker.didBecomeActive(at: now())
        if tracker.awaitingFirstFrame {
            frameHook.cancel()
            frameHook.await { [weak self] in
                guard let self = self else { return }
                self.tracker.firstFrame(at: self.now(), screen: Self.topScreenName())
            }
        }
    }

    @objc private func handleWillEnterForeground() {
        tracker.willEnterForeground(at: now())
    }

    @objc private func handleDidEnterBackground() {
        cancelBackgroundLaunchConfirmation()
        frameHook.cancel()
        tracker.didEnterBackground(at: now())
    }

    private func scheduleBackgroundLaunchConfirmation() {
        cancelBackgroundLaunchConfirmation()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if UIApplication.shared.applicationState == .background {
                self.tracker.confirmBackgroundLaunchIfNotActive()
            }
        }
        backgroundCheckWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: item)
    }

    private func cancelBackgroundLaunchConfirmation() {
        backgroundCheckWorkItem?.cancel()
        backgroundCheckWorkItem = nil
    }

    public static func topScreenName(window: UIWindow? = nil) -> String? {
        let targetWindow: UIWindow?
        if let w = window {
            targetWindow = w
        } else {
            let windows = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
            targetWindow = WindowFilter.primaryAppWindow(in: windows)
        }

        guard let root = targetWindow?.rootViewController else { return nil }
        var current: UIViewController = root
        while true {
            if let presented = current.presentedViewController, !presented.isBeingDismissed {
                current = presented
            } else if let nav = current as? UINavigationController, let visible = nav.visibleViewController {
                current = visible
            } else if let tab = current as? UITabBarController, let selected = tab.selectedViewController {
                current = selected
            } else {
                break
            }
        }

        let fullName = NSStringFromClass(type(of: current))
        let parts = fullName.split(separator: ".")
        return parts.last.map(String.init) ?? fullName
    }

    nonisolated public static func launchContext(
        appState: UIApplication.State,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> LaunchContext {
        // Priority 1: .active wins over ActivePrewarm=1
        if appState == .active {
            return .activeAlready
        }
        // Priority 2: ActivePrewarm == 1
        if environment["ActivePrewarm"] == "1" {
            return .prewarmed
        }
        // Priority 3: On iOS 13+, UIApplication.shared.applicationState is frequently `.background`
        // during `application(_:didFinishLaunchingWithOptions:)` even on a normal foreground cold launch
        // (before the first window/scene activates). Treat `.inactive` and `.background` as `.foreground`;
        // true background launches never receive `didBecomeActive` immediately and are downgraded to
        // `.warmBackground` on `willEnterForeground` (or abandoned on `didEnterBackground`).
        return .foreground
    }
}
#endif
