import CoreGraphics
import Foundation

/// Pure, unit-testable display-following policy for the floating Focus HUD.
///
/// Goals:
/// - **Instantaneous (0 ms)** snap when crossing clearly into another display (`>= 6 pt` inside its frame),
///   clicking on another display, switching apps/windows (`⌘Tab`, `⌘~`, global hotkeys) to another display,
///   dragging a focused window onto another display, or switching Spaces.
/// - **Zero flicker** on the 1–5 pt seam between displays (tiny 30 ms settle only when grazing an edge).
/// - **Zero fighting**: ignores optical-mouse jitter (`< 8 pt`) right after a keyboard switch to another
///   display, ignores passive title ticks on the already-focused window, and ignores transient overlays
///   (Spotlight/Alfred/Raycast/Notification Center) and Dyad's own windows.
public final class FocusHUDFollowPolicy {
    public enum Action: Equatable {
        case none
        case snap(displayID: UInt32, reorderFront: Bool)
        case deferEdgeSettle(displayID: UInt32, delayMS: Int)
    }

    public static let edgeMarginPt: CGFloat = 6.0
    public static let edgeSettleDelayMS: Int = 30
    public static let postKeyboardJitterThresholdPt: CGFloat = 8.0

    public private(set) var currentDisplayID: UInt32?

    // Tracks the last focused app/window so passive title updates never yank the HUD back.
    private var lastContextKey: String?
    private var lastContextDisplayID: UInt32?

    // When a keyboard/window event moves the HUD away from where the cursor is parked,
    // ignore sub-8pt optical-mouse jitter until the user intentionally moves the mouse.
    private var parkedCursorAnchor: CGPoint?
    private var parkedCursorDisplayID: UInt32?

    public init(initialDisplayID: UInt32? = nil) {
        self.currentDisplayID = initialDisplayID
    }

    public func setCurrentDisplay(_ displayID: UInt32?) {
        currentDisplayID = displayID
    }

    public func userDraggedHUD(toDisplayID displayID: UInt32) {
        currentDisplayID = displayID
        parkedCursorAnchor = nil
        parkedCursorDisplayID = nil
    }

    /// Evaluate a cursor move or click event.
    public func observeCursor(
        point: CGPoint,
        screenID: UInt32,
        screenFrame: CGRect,
        isClick: Bool = false
    ) -> Action {
        if let anchor = parkedCursorAnchor, let parkedDisplay = parkedCursorDisplayID {
            if isClick || screenID != parkedDisplay {
                parkedCursorAnchor = nil
                parkedCursorDisplayID = nil
            } else {
                let dx = point.x - anchor.x
                let dy = point.y - anchor.y
                let distSq = dx * dx + dy * dy
                let thresh = Self.postKeyboardJitterThresholdPt
                if distSq < thresh * thresh {
                    return .none
                }
                // Intentional cursor movement clears the keyboard-switch lock.
                parkedCursorAnchor = nil
                parkedCursorDisplayID = nil
            }
        }

        if screenID == currentDisplayID {
            return .none
        }

        if isClick || Self.isClearlyInside(point: point, frame: screenFrame, margin: Self.edgeMarginPt) {
            currentDisplayID = screenID
            return .snap(displayID: screenID, reorderFront: false)
        }
        return .deferEdgeSettle(displayID: screenID, delayMS: Self.edgeSettleDelayMS)
    }

    /// Called when the 30 ms edge-settle timer fires and the cursor is still on `screenID`.
    public func confirmEdgeSettle(screenID: UInt32) -> Action {
        guard screenID != currentDisplayID else { return .none }
        currentDisplayID = screenID
        return .snap(displayID: screenID, reorderFront: false)
    }

    /// Evaluate a focused app/window context transition (from `NSWorkspace` activation or `WindowTracker`).
    public func observeActiveContext(
        app: String?,
        bundleID: String?,
        pid: Int32?,
        windowToken: Int?,
        displayID: UInt32?,
        isTransientNoise: Bool,
        isSelfApp: Bool,
        currentCursorPoint: CGPoint?,
        currentCursorDisplayID: UInt32?
    ) -> Action {
        guard !isTransientNoise, !isSelfApp else { return .none }
        guard let displayID, displayID != 0 else { return .none }

        let key = "\(pid ?? 0):\(bundleID?.lowercased() ?? app?.lowercased() ?? ""):\(windowToken ?? -1)"
        let identityChanged = (key != lastContextKey)
        let displayChanged = (displayID != lastContextDisplayID)
        lastContextKey = key
        lastContextDisplayID = displayID

        // Passive title/URL churn on the SAME window & display must never yank the HUD away
        // from a different display where the user moved their mouse.
        guard identityChanged || displayChanged else {
            return .none
        }

        guard displayID != currentDisplayID else {
            return .none
        }

        currentDisplayID = displayID
        if let pt = currentCursorPoint, let curScr = currentCursorDisplayID, curScr != displayID {
            parkedCursorAnchor = pt
            parkedCursorDisplayID = curScr
        } else {
            parkedCursorAnchor = nil
            parkedCursorDisplayID = nil
        }
        return .snap(displayID: displayID, reorderFront: true)
    }

    /// Called while the user drags a focused window onto another display.
    public func observeFocusedWindowDisplay(
        displayID: UInt32,
        currentCursorPoint: CGPoint?,
        currentCursorDisplayID: UInt32?
    ) -> Action {
        guard displayID != 0 else { return .none }
        lastContextDisplayID = displayID
        guard displayID != currentDisplayID else { return .none }
        currentDisplayID = displayID
        if let pt = currentCursorPoint, let curScr = currentCursorDisplayID, curScr != displayID {
            parkedCursorAnchor = pt
            parkedCursorDisplayID = curScr
        } else {
            parkedCursorAnchor = nil
            parkedCursorDisplayID = nil
        }
        return .snap(displayID: displayID, reorderFront: true)
    }

    /// Called on `NSWorkspace.activeSpaceDidChangeNotification` so the HUD stays visible
    /// immediately on the new Space or fullscreen Space.
    public func observeSpaceChange(preferredDisplayID: UInt32?) -> Action {
        guard let target = preferredDisplayID ?? currentDisplayID else { return .none }
        currentDisplayID = target
        return .snap(displayID: target, reorderFront: true)
    }

    /// True if `point` is at least `margin` points inside `frame` along all edges.
    public static func isClearlyInside(point: CGPoint, frame: CGRect, margin: CGFloat) -> Bool {
        guard frame.width > margin * 2, frame.height > margin * 2 else {
            return frame.contains(point)
        }
        return frame.insetBy(dx: margin, dy: margin).contains(point)
    }
}
