import Cocoa
import CoreGraphics

/// Handles clicking aggregated (hidden) menu bar icons and Cmd-dragging items between
/// Display (Visible) and Aggregated (Hidden) sections using iBar's exact macOS 26 CGEvent protocol.
final class MenuBarClicker {
    static let shared = MenuBarClicker()

    private let kFieldWindowNumber = CGEventField(rawValue: 51)!
    private let kFieldWindowUnderPointer = CGEventField(rawValue: 91)!
    private let kFieldWindowUnderPointerCanHandle = CGEventField(rawValue: 92)!

    private init() {}

    private var controlCenterPID: pid_t? {
        NSWorkspace.shared.runningApplications
            .first(where: { $0.bundleIdentifier == "com.apple.controlcenter" })?
            .processIdentifier
    }

    /// Clicks a menu bar item from the floating aggregation panel.
    func clickItem(_ item: MenuBarItemInfo, rightClick: Bool = false) {
        let screen = NSScreen.screenWithMouse() ?? NSScreen.main ?? NSScreen.screens.first
        let screenMinX = screen?.frame.minX ?? 0

        let needsReveal = item.isAggregatedHidden || item.frame.maxX <= screenMinX + 4
        if needsReveal {
            MenuBarHider.shared.temporarilyRevealItems(autoHideAfter: AppSettings.shared.autoHideDelay)
        }

        DispatchQueue.global(qos: .userInteractive).async {
            var targetRect = item.frame
            if needsReveal {
                for _ in 0..<22 {
                    usleep(20_000)
                    if let current = SkyLightBridge.shared.screenRect(for: item.windowID),
                       current.minX >= screenMinX - 2 && current.width > 0 {
                        targetRect = current
                        break
                    }
                }
                usleep(45_000)
            }

            let clickPoint = CGPoint(x: targetRect.midX, y: targetRect.midY)
            self.postMenuBarClick(at: clickPoint, windowID: item.windowID, rightClick: rightClick)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                MenuBarScanner.shared.scanAsync { updated in
                    if let match = updated.first(where: { $0.windowID == item.windowID }) {
                        MenuBarCapturer.shared.captureItems([match], forceRefresh: true) {}
                    }
                }
            }
        }
    }

    /// Moves a menu bar item to either the Visible side (right of WLP icon) or Hidden/Aggregated side (left of WLP icon)
    /// on the EXACT display that hosts `item.frame`, using iBar's macOS 26 CGEvent protocol.
    func moveItem(_ item: MenuBarItemInfo, toVisible: Bool, completion: @escaping () -> Void) {
        let screens = NSScreen.screens
        guard let primary = screens.first else {
            completion()
            return
        }
        let primaryH = primary.frame.height
        // Pick the EXACT screen matching item.frame.origin.y (fixes multi-monitor mismatch!)
        let screen = screens.first(where: { abs((primaryH - $0.frame.maxY) - item.frame.origin.y) <= 12 })
            ?? NSScreen.screenWithMouse()
            ?? NSScreen.main
            ?? primary

        let wasRevealed = MenuBarHider.shared.isTemporarilyRevealed
        let screenFrame = screen.frame
        let screenMinX = screenFrame.minX
        let screenMaxX = screenFrame.maxX

        MenuBarHider.shared.temporarilyRevealItems(autoHideAfter: 0)

        DispatchQueue.global(qos: .userInteractive).async {
            var sourceRect = item.frame
            for _ in 0..<25 {
                usleep(20_000)
                if let r = SkyLightBridge.shared.screenRect(for: item.windowID),
                   r.minX >= screenMinX - 2 && r.width > 0 {
                    sourceRect = r
                    break
                }
            }

            // Get WLP main status item exact CG rect on THIS SAME screen (off the main thread!)
            let scanRes = MenuBarScanner.shared.scanSyncOnBackground(for: screenFrame)
            let wlpRect = scanRes.dividerRect

            guard let dividerRect = wlpRect else {
                DispatchQueue.main.async {
                    if !wasRevealed { MenuBarHider.shared.hideHiddenItems() }
                    completion()
                }
                return
            }

            if toVisible && sourceRect.midX > dividerRect.maxX {
                DispatchQueue.main.async {
                    if !wasRevealed { MenuBarHider.shared.hideHiddenItems() }
                    completion()
                }
                return
            }
            if !toVisible && sourceRect.midX < dividerRect.minX {
                DispatchQueue.main.async {
                    if !wasRevealed { MenuBarHider.shared.hideHiddenItems() }
                    completion()
                }
                return
            }

            let startPt = CGPoint(x: sourceRect.midX, y: sourceRect.midY)
            let endX: CGFloat
            if toVisible {
                endX = min(screenMaxX - 180, dividerRect.maxX + max(24, sourceRect.width * 0.7))
            } else {
                endX = max(screenMinX + 40, dividerRect.minX - max(26, sourceRect.width * 0.7))
            }
            let endPt = CGPoint(x: endX, y: dividerRect.midY)

            let savedCursor = CGEvent(source: nil)?.location
            self.performSessionCommandDrag(
                from: startPt,
                to: endPt,
                windowID: item.windowID,
                dividerRect: dividerRect,
                toVisible: toVisible
            )

            usleep(120_000)
            if let savedCursor {
                CGWarpMouseCursorPosition(savedCursor)
            }

            DispatchQueue.main.async {
                if !wasRevealed {
                    MenuBarHider.shared.hideHiddenItems()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    MenuBarScanner.shared.scanAsync { items in
                        MenuBarCapturer.shared.captureItems(items) {}
                        completion()
                    }
                }
            }
        }
    }

    // MARK: - Low-level CGEvent helpers

    private func postMenuBarClick(at point: CGPoint, windowID: CGWindowID, rightClick: Bool) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }

        let downType: CGEventType = rightClick ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = rightClick ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = rightClick ? .right : .left

        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: button) {
            move.post(tap: .cgSessionEventTap)
            usleep(12_000)
        }

        if let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: button) {
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            down.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
            down.setIntegerValueField(kFieldWindowUnderPointer, value: Int64(windowID))
            down.setIntegerValueField(kFieldWindowUnderPointerCanHandle, value: Int64(windowID))
            down.flags = []
            down.post(tap: .cgSessionEventTap)
        }

        usleep(22_000)

        if let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: button) {
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            up.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
            up.setIntegerValueField(kFieldWindowUnderPointer, value: Int64(windowID))
            up.setIntegerValueField(kFieldWindowUnderPointerCanHandle, value: Int64(windowID))
            up.flags = []
            up.post(tap: .cgSessionEventTap)
        }
    }

    /// Mirrors iBar's SettingsViewController showIconWithWindowID / moveIconWithWindowID2:
    /// Posts Cmd + LeftMouseDown / LeftMouseDragged / LeftMouseUp to cgSessionEventTap + ControlCenter PID
    /// with kFieldWindowNumber (51) set, verifying the window actually crossed the divider before releasing.
    private func performSessionCommandDrag(
        from start: CGPoint,
        to end: CGPoint,
        windowID: CGWindowID,
        dividerRect: CGRect,
        toVisible: Bool
    ) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let ccPID = controlCenterPID

        // 1. Warp cursor to icon center first so macOS hit-tests the exact menu bar item
        CGWarpMouseCursorPosition(start)
        usleep(25_000)

        // 2. Press Command key down explicitly (required on macOS 26 for ControlCenter status item drag)
        if let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: true) {
            cmdDown.flags = .maskCommand
            cmdDown.post(tap: .cgSessionEventTap)
            usleep(25_000)
        }

        // 3. Cmd + LeftMouseDown at start
        if let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) {
            down.flags = .maskCommand
            down.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
            down.setIntegerValueField(kFieldWindowUnderPointer, value: Int64(windowID))
            down.setIntegerValueField(kFieldWindowUnderPointerCanHandle, value: Int64(windowID))
            down.post(tap: .cgSessionEventTap)
            usleep(45_000)
        }

        // 4. Smooth Cmd + LeftMouseDragged across divider
        let steps = 12
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let pt = CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            if let drag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
                drag.flags = .maskCommand
                drag.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
                drag.post(tap: .cgSessionEventTap)
                if let ccPID {
                    drag.postToPid(ccPID)
                }
            }
            usleep(16_000)
        }

        // 5. Hold at destination briefly and nudge if ControlCenter hasn't shifted the item yet
        for attempt in 0..<8 {
            if let current = SkyLightBridge.shared.screenRect(for: windowID) {
                let crossed = toVisible ? (current.midX > dividerRect.midX) : (current.midX < dividerRect.midX)
                if crossed { break }
            }
            let nudgeX = end.x + (toVisible ? CGFloat(attempt * 6) : -CGFloat(attempt * 6))
            let nudgePt = CGPoint(x: nudgeX, y: end.y)
            if let drag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: nudgePt, mouseButton: .left) {
                drag.flags = .maskCommand
                drag.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
                drag.post(tap: .cgSessionEventTap)
                if let ccPID {
                    drag.postToPid(ccPID)
                }
            }
            usleep(25_000)
        }

        // 6. Release LeftMouseUp + Command key up
        if let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) {
            up.flags = .maskCommand
            up.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
            up.post(tap: .cgSessionEventTap)
            if let ccPID {
                up.postToPid(ccPID)
            }
            usleep(30_000)
        }

        if let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: false) {
            cmdUp.flags = []
            cmdUp.post(tap: .cgSessionEventTap)
        }
    }
}
