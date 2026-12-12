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
        let screens = NSScreen.screens
        let primaryH = screens.first?.frame.height ?? 0
        let screen = screens.first(where: { abs((primaryH - $0.frame.maxY) - item.frame.origin.y) <= 12 })
            ?? NSScreen.screenWithMouse()
            ?? NSScreen.main
            ?? screens.first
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

    /// Moves a menu bar item to either Display (right of WLP icon) or Aggregated (left of WLP icon)
    /// on the EXACT display that hosts `item.frame`, matching iBar's hideIcon/showIcon CGEvent sequence.
    func moveItem(_ item: MenuBarItemInfo, toVisible: Bool, completion: @escaping () -> Void) {
        let screens = NSScreen.screens
        guard let primary = screens.first else {
            completion()
            return
        }
        let primaryH = primary.frame.height
        let screen = screens.first(where: { abs((primaryH - $0.frame.maxY) - item.frame.origin.y) <= 12 })
            ?? NSScreen.screenWithMouse()
            ?? NSScreen.main
            ?? primary

        let wasRevealed = MenuBarHider.shared.isTemporarilyRevealed
        let screenFrame = screen.frame
        let screenMinX = screenFrame.minX
        let screenMaxX = screenFrame.maxX
        let screenCGTop = primaryH - screenFrame.maxY

        // Always temporarily remove the 5000px spacer during Cmd-drag so its giant width never blocks
        // crossing the tiny 25px WLPMenuBarStatusItem; afterwards hideHiddenItems() recreates the spacer at mainPos + 1!
        let didTemporarilyReveal = true
        MenuBarHider.shared.temporarilyRevealItems(autoHideAfter: 0)

        DispatchQueue.global(qos: .userInteractive).async {
            var sourceRect = item.frame
            if didTemporarilyReveal {
                for _ in 0..<25 {
                    usleep(20_000)
                    if let r = SkyLightBridge.shared.screenRect(for: item.windowID),
                       r.minX >= screenMinX - 2 && r.width > 0 {
                        sourceRect = r
                        break
                    }
                }
                usleep(40_000)
            } else if let fresh = SkyLightBridge.shared.screenRect(for: item.windowID), fresh.width > 0 {
                sourceRect = fresh
            }

            // Locate WLPMenuBarStatusItem's EXACT CG rect on THIS SAME screen!
            let scanRes = MenuBarScanner.shared.scanSyncOnBackground(for: screenFrame)
            var dividerRect = scanRes.dividerRect
            // Sanity check: dividerRect MUST belong to this screen's Y band!
            if let d = dividerRect, abs(d.origin.y - screenCGTop) > 14 {
                dividerRect = nil
            }
            if dividerRect == nil {
                // Compute directly from WLP's Preferred Position on this screen
                let mainPos = UserDefaults.standard.integer(forKey: "NSStatusItem Preferred Position \(MenuBarHider.mainAutosaveName)")
                let pos = mainPos > 0 ? CGFloat(mainPos) : 300
                dividerRect = CGRect(x: screenMaxX - pos - 25, y: screenCGTop, width: 25, height: max(24, sourceRect.height))
            }

            guard let wlpRect = dividerRect else {
                DispatchQueue.main.async {
                    if didTemporarilyReveal && !wasRevealed { MenuBarHider.shared.hideHiddenItems() }
                    completion()
                }
                return
            }

            // Already on the requested side?
            if toVisible && sourceRect.midX > wlpRect.maxX + 1 {
                DispatchQueue.main.async {
                    if didTemporarilyReveal && !wasRevealed { MenuBarHider.shared.hideHiddenItems() }
                    MenuBarScanner.shared.scanAsync { _ in completion() }
                }
                return
            }
            if !toVisible && (sourceRect.maxX <= screenMinX + 4 || sourceRect.midX < wlpRect.minX - 1) {
                DispatchQueue.main.async {
                    if didTemporarilyReveal && !wasRevealed { MenuBarHider.shared.hideHiddenItems() }
                    MenuBarScanner.shared.scanAsync { _ in completion() }
                }
                return
            }

            let startPt = CGPoint(x: sourceRect.midX, y: sourceRect.midY)
            // Target clearly past WLP icon so macOS commits the new order across the divider
            let endX: CGFloat
            if toVisible {
                endX = min(screenMaxX - 180, wlpRect.maxX + max(26, sourceRect.width * 0.85))
            } else {
                endX = max(screenMinX + 36, wlpRect.minX - max(28, sourceRect.width * 0.85))
            }
            let endPt = CGPoint(x: endX, y: wlpRect.midY)

            let savedCursor = CGEvent(source: nil)?.location
            NSLog("[WLPMenuBar] moveItem wid=%u owner=%@ toVisible=%d start=(%.1f,%.1f) end=(%.1f,%.1f) wlp=(%.1f,%.1f,%.1f)",
                  item.windowID, item.ownerName, toVisible ? 1 : 0,
                  startPt.x, startPt.y, endPt.x, endPt.y, wlpRect.minX, wlpRect.minY, wlpRect.width)

            self.performIBarCommandDrag(
                from: startPt,
                to: endPt,
                windowID: item.windowID,
                ownerPID: item.ownerPID,
                dividerRect: wlpRect,
                screenMinX: screenMinX,
                toVisible: toVisible
            )

            usleep(120_000)
            if let savedCursor {
                CGWarpMouseCursorPosition(savedCursor)
            }

            DispatchQueue.main.async {
                // ALWAYS re-snap spacer right next to WLPMenuBarStatusItem (mainPos + 1) unless user had manually revealed!
                if !wasRevealed {
                    MenuBarHider.shared.hideHiddenItems()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    MenuBarScanner.shared.scanAsync { items in
                        MenuBarCapturer.shared.captureItems(items) {}
                        completion()
                    }
                }
            }
        }
    }

    // MARK: - Low-level CGEvent helpers (exact iBar 3.0.0 protocol)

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

    /// Exact iBar 3.0.0 `hideIconWithWindowID:ofPID:` / `showIconWithWindowID:ofPID:` drag sequence:
    /// 1. Create `down`, `drag`, `up` with `.maskCommand` + `kFieldWindowNumber (51) = wid` (NO synthetic keyboard keyDown!).
    /// 2. Post `down` + `drag` to `.cgSessionEventTap`.
    /// 3. Poll in a loop posting `down`/`drag` via `postToPid` to BOTH ControlCenter AND the app's PID until the window rect actually moves across `dividerRect`.
    /// 4. Post `up` to `.cgSessionEventTap` + `postToPid`, then clear flags.
    private func performIBarCommandDrag(
        from start: CGPoint,
        to end: CGPoint,
        windowID: CGWindowID,
        ownerPID: pid_t,
        dividerRect: CGRect,
        screenMinX: CGFloat,
        toVisible: Bool
    ) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let ccPID = controlCenterPID

        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left),
              let dragEnd = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: end, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) else {
            return
        }

        for ev in [down, dragEnd, up] {
            ev.flags = .maskCommand
            ev.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
            ev.setIntegerValueField(kFieldWindowUnderPointer, value: Int64(windowID))
            ev.setIntegerValueField(kFieldWindowUnderPointerCanHandle, value: Int64(windowID))
        }

        // Initial session-level Cmd + Down and stepped Cmd + Drag
        down.post(tap: .cgSessionEventTap)
        usleep(35_000)

        let steps = 8
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let pt = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            if let stepDrag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
                stepDrag.flags = .maskCommand
                stepDrag.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
                stepDrag.post(tap: .cgSessionEventTap)
                if let ccPID { stepDrag.postToPid(ccPID) }
                if ownerPID > 0 && ownerPID != ccPID { stepDrag.postToPid(ownerPID) }
            }
            usleep(18_000)
        }

        // iBar-style retry loop: wait & reinforce via postToPid until SkyLight reports window crossed the divider!
        var moved = false
        for attempt in 0..<14 {
            if let current = SkyLightBridge.shared.screenRect(for: windowID) {
                let crossed = toVisible
                    ? (current.midX > dividerRect.midX && current.minX >= screenMinX - 2)
                    : (current.maxX <= screenMinX + 4 || current.midX < dividerRect.midX)
                if crossed {
                    moved = true
                    break
                }
            }
            // Reinforce Cmd+Down -> Cmd+Drag directly to ControlCenter & owner PID (exact iBar 0x10004bab5 loop)
            if attempt == 0 || attempt == 5 || attempt == 10 {
                if let ccPID { down.postToPid(ccPID) }
                if ownerPID > 0 && ownerPID != ccPID { down.postToPid(ownerPID) }
                usleep(20_000)
            }
            let nudgeX = end.x + (toVisible ? CGFloat(attempt * 4) : -CGFloat(attempt * 4))
            dragEnd.location = CGPoint(x: nudgeX, y: end.y)
            dragEnd.post(tap: .cgSessionEventTap)
            if let ccPID { dragEnd.postToPid(ccPID) }
            if ownerPID > 0 && ownerPID != ccPID { dragEnd.postToPid(ownerPID) }
            usleep(28_000)
        }

        // Release at destination
        up.location = dragEnd.location
        up.post(tap: .cgSessionEventTap)
        if let ccPID { up.postToPid(ccPID) }
        if ownerPID > 0 && ownerPID != ccPID { up.postToPid(ownerPID) }

        // Clear Command modifier flags on events
        down.flags = []
        dragEnd.flags = []
        up.flags = []

        if let after = SkyLightBridge.shared.screenRect(for: windowID) {
            NSLog("[WLPMenuBar] moveItem done wid=%u moved=%d after=(%.1f,%.1f,%.1f)",
                  windowID, moved ? 1 : 0, after.minX, after.minY, after.width)
        }
    }
}
