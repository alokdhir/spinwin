import AppKit
import ApplicationServices

/// Private helper exported by the HIServices framework that maps an
/// AXUIElement to its CoreGraphics window ID. This is the reliable way to
/// match an accessibility window to a ScreenCaptureKit window; there is no
/// public equivalent. Widely used by window managers (yabai, etc.).
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: inout CGWindowID) -> AXError

/// Moves a specific window off-screen (keeping it live so it can still be
/// captured) and restores it to its original position on request.
final class AccessibilityWindowMover {
    private var movedElement: AXUIElement?
    private var originalPosition: CGPoint?
    /// Whether `hide()` has actually moved the window off-screen (it may
    /// still be on-screen between `prepare` and `hide`).
    private var parked = false

    /// Human-readable reason the last `hide` call failed, for surfacing to the user.
    private(set) var lastFailure: String?

    /// Prompts for Accessibility permission if not yet granted.
    static func ensureTrusted() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    /// Finds the AX window matching `windowID` (falling back to a frame match),
    /// checks it can be moved, and records its position, without moving it
    /// yet. Returns false if not found or not settable. Split from `hide()`
    /// so a failure can be reported up front while the actual move waits
    /// until the overlay has something to show in the window's place.
    func prepare(pid: pid_t, windowID: CGWindowID, frame: CGRect) -> Bool {
        lastFailure = nil

        let appElement = AXUIElementCreateApplication(pid)
        var windowsValue: CFTypeRef?
        let listErr = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsValue)
        guard listErr == .success, let windows = windowsValue as? [AXUIElement] else {
            lastFailure = "AXWindows list failed (AXError \(listErr.rawValue)); is Accessibility permission granted?"
            NSLog("SpinWin: \(lastFailure!)")
            return false
        }

        guard let element = matchWindow(in: windows, windowID: windowID, frame: frame) else {
            lastFailure = "No AX window matched id=\(windowID) among \(windows.count) windows (pid \(pid))."
            NSLog("SpinWin: \(lastFailure!)")
            return false
        }

        // Some windows expose position but refuse to have it set.
        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(element, kAXPositionAttribute as CFString, &settable)
        guard settable.boolValue else {
            lastFailure = "This window's position is not settable (not movable)."
            NSLog("SpinWin: \(lastFailure!)")
            return false
        }

        if let pos = position(of: element) {
            originalPosition = pos
        }
        movedElement = element
        return true
    }

    /// Moves the window found by `prepare` off-screen. Returns false if the
    /// move was rejected (or `prepare` hasn't succeeded).
    @discardableResult
    func hide() -> Bool {
        lastFailure = nil
        guard let element = movedElement else { return false }

        // Push it past the bottom-right corner of every display, leaving
        // ~1px of overlap. macOS clamps window positions to keep some part
        // reachable, and empirically that clamp is much tighter going off
        // the bottom/right than going off the top (likely because there's
        // never a display above y=0, so pushing up/left gets snapped back
        // near the top-left, leaving a full-height sliver visible instead).
        let target = Self.offScreenTarget()
        let setErr = setPosition(target, on: element)
        if setErr != .success {
            lastFailure = "Setting off-screen position failed (AXError \(setErr.rawValue))."
            NSLog("SpinWin: \(lastFailure!)")
            movedElement = nil
            return false
        }
        parked = true
        let actual = position(of: element) ?? target
        NSLog("SpinWin: off-screen target=\(target) actual=\(actual)")
        return true
    }

    /// A position just past the bottom-right of the total desktop, chosen so
    /// only ~1px of the window would overlap any display if macOS lets it,
    /// while still being deep enough to satisfy any minimum-overlap clamp.
    private static func offScreenTarget() -> CGPoint {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &displayIDs, &displayCount)

        let bounds = displayIDs.map { CGDisplayBounds($0) }
        guard let union = bounds.reduce(nil as CGRect?, { $0?.union($1) ?? $1 }) else {
            return CGPoint(x: 30000, y: 30000)
        }
        return CGPoint(x: union.maxX - 1, y: union.maxY - 1)
    }

    /// Restores the previously hidden window, moving it to `position` if
    /// given (e.g. wherever the user dragged the overlay to), or back to its
    /// original position otherwise.
    func restore(to position: CGPoint? = nil) {
        if parked, let element = movedElement, let target = position ?? originalPosition {
            _ = setPosition(target, on: element)
        }
        parked = false
        movedElement = nil
        originalPosition = nil
    }

    /// Pushes the hidden window off-screen again against the *current* display
    /// arrangement. Needed after a display change: the parking spot is derived
    /// from the union of all displays, so disconnecting one (or changing its
    /// resolution) leaves the window inside the new, smaller desktop, where it
    /// pops back into view next to its own overlay and breaks the illusion.
    func repark() {
        guard parked, let element = movedElement else { return }
        let target = Self.offScreenTarget()
        if let current = position(of: element), current == target { return }
        _ = setPosition(target, on: element)
    }

    // MARK: - Private

    private func matchWindow(in windows: [AXUIElement], windowID: CGWindowID, frame: CGRect) -> AXUIElement? {
        // Preferred: exact CoreGraphics window-ID match.
        for window in windows {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(window, &wid) == .success, wid == windowID {
                return window
            }
        }
        // Fallback: match by origin + size (handy when the ID lookup fails).
        for window in windows {
            guard let origin = position(of: window), let size = size(of: window) else { continue }
            if abs(origin.x - frame.minX) < 5, abs(origin.y - frame.minY) < 5,
               abs(size.width - frame.width) < 5, abs(size.height - frame.height) < 5 {
                return window
            }
        }
        return nil
    }

    /// Reads an attribute that is expected to hold an `AXValue`. The type is
    /// verified at runtime because this data comes from arbitrary third-party
    /// apps: an app returning something unexpected should make us bail, not
    /// crash the whole utility.
    private func axValue(of element: AXUIElement, attribute: String) -> AXValue? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        return (value as! AXValue)
    }

    private func position(of element: AXUIElement) -> CGPoint? {
        guard let axValue = axValue(of: element, attribute: kAXPositionAttribute) else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(axValue, .cgPoint, &point) else { return nil }
        return point
    }

    private func size(of element: AXUIElement) -> CGSize? {
        guard let axValue = axValue(of: element, attribute: kAXSizeAttribute) else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(axValue, .cgSize, &size) else { return nil }
        return size
    }

    private func setPosition(_ point: CGPoint, on element: AXUIElement) -> AXError {
        var mutablePoint = point
        guard let axValue = AXValueCreate(.cgPoint, &mutablePoint) else { return .failure }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, axValue)
    }
}
