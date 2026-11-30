import Foundation
#if canImport(UIKit)
import UIKit

/// Utilities for filtering out internal UIKit system/remote windows
/// (e.g., keyboard hosts, text effect layers, tracking element controllers)
/// from screenshot replay and view hierarchies.
public enum WindowFilter {

    /// Returns `true` if the given window is an internal system/overlay window
    /// that should be excluded from capture and primary window selection.
    public static func isSystemOverlayWindow(_ window: UIWindow) -> Bool {
        let clsName = String(describing: type(of: window))

        // Check common internal UIKit system window class names
        if clsName.hasPrefix("_") ||
            clsName.contains("KeyboardWindow") ||
            clsName.contains("TextEffectsWindow") ||
            clsName.contains("TrackingElement") ||
            clsName.contains("RemoteKeyboard") ||
            clsName.contains("InputSetHostWindow") {
            return true
        }

        // Check if rootViewController is a system tracking or keyboard controller
        if let root = window.rootViewController {
            let rootCls = String(describing: type(of: root))
            if rootCls.contains("TrackingElement") ||
                rootCls.contains("InputWindowController") ||
                rootCls.contains("KeyboardDockController") ||
                rootCls.hasPrefix("UIInput") ||
                rootCls.hasPrefix("_") {
                return true
            }
        }

        return false
    }

    /// Selects the primary application window, prioritizing the active key window
    /// while strictly filtering out system overlay windows.
    public static func primaryAppWindow(in windows: [UIWindow]) -> UIWindow? {
        let appWindows = windows.filter { !isSystemOverlayWindow($0) && !$0.isHidden && $0.alpha > 0.01 && $0.bounds.width > 0 && $0.bounds.height > 0 }
        return appWindows.first(where: { $0.isKeyWindow }) ?? appWindows.first
    }
}
#endif
