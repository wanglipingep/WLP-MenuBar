import Cocoa

/// Global event monitor that implements iBar's Aggregation Mode triggers:
/// 1. Click WLP icon (handled via MenuBarHider)
/// 2. Click blank space on the system menu bar
/// 3. Hover cursor in blank space on the system menu bar for 0.5 seconds
/// Plus outside-click dismissal and Escape dismissal for the floating panel.
final class MenuBarTriggerMonitor {
    static let shared = MenuBarTriggerMonitor()

    private var globalMouseMoveMonitor: Any?
    private var globalMouseDownMonitor: Any?
    private var localKeyDownMonitor: Any?

    private var hoverTimer: Timer?
    private var isInBlankMenuBar: Bool = false
    private var hoverAnchorX: CGFloat = 0

    private init() {}

    func start() {
        stop()

        globalMouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            self?.handleMouseMoved()
        }

        globalMouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            self?.handleGlobalMouseDown(event)
        }

        localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            if event.keyCode == 53 && AggregatePanelController.shared.isVisible {
                AggregatePanelController.shared.hide()
                return nil
            }
            return event
        }
    }

    func stop() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        if let m = globalMouseMoveMonitor { NSEvent.removeMonitor(m); globalMouseMoveMonitor = nil }
        if let m = globalMouseDownMonitor { NSEvent.removeMonitor(m); globalMouseDownMonitor = nil }
        if let m = localKeyDownMonitor { NSEvent.removeMonitor(m); localKeyDownMonitor = nil }
    }

    private func handleMouseMoved() {
        let loc = NSEvent.mouseLocation
        AggregatePanelController.shared.handleMouseMoved(at: loc)

        guard AppSettings.shared.triggerMode == .hoverBlankSpace else {
            cancelHoverTimer()
            return
        }

        if isPointInMenuBarBlankSpace(loc) {
            hoverAnchorX = loc.x
            if !isInBlankMenuBar && !AggregatePanelController.shared.isVisible {
                isInBlankMenuBar = true
                startHoverTimer()
            }
        } else {
            isInBlankMenuBar = false
            cancelHoverTimer()
        }
    }

    private func handleGlobalMouseDown(_ event: NSEvent) {
        let loc = NSEvent.mouseLocation

        // Ignore clicks inside our floating panel
        if AggregatePanelController.shared.containsScreenPoint(loc) {
            return
        }

        // Ignore clicks directly on WLP MenuBar's own status item button (handled by button action)
        if let mainFrame = MenuBarHider.shared.mainStatusItemScreenFrame,
           mainFrame.insetBy(dx: -2, dy: -2).contains(loc) {
            return
        }

        // Check click-blank-space trigger
        if event.type == .leftMouseDown,
           AppSettings.shared.triggerMode == .clickBlankSpace,
           isPointInMenuBarBlankSpace(loc) {
            DispatchQueue.main.async {
                AggregatePanelController.shared.toggle(anchorX: loc.x)
            }
            return
        }

        // Dismiss floating panel if user clicks outside (unless pinned)
        if AggregatePanelController.shared.isVisible && !AppSettings.shared.panelLocked {
            DispatchQueue.main.async {
                AggregatePanelController.shared.hide()
            }
        }
    }

    private func startHoverTimer() {
        hoverTimer?.invalidate()
        hoverTimer = Timer.scheduledTimer(withTimeInterval: AppSettings.shared.hoverDelaySeconds, repeats: false) { [weak self] _ in
            guard let self else { return }
            let current = NSEvent.mouseLocation
            if self.isPointInMenuBarBlankSpace(current) && !AggregatePanelController.shared.isVisible {
                AggregatePanelController.shared.show(anchorX: current.x)
            }
        }
    }

    private func cancelHoverTimer() {
        hoverTimer?.invalidate()
        hoverTimer = nil
    }

    private func isPointInMenuBarBlankSpace(_ screenPoint: NSPoint) -> Bool {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(screenPoint, $0.frame, false) }) else {
            return false
        }
        let menuBarBottomY = screen.frame.maxY - screen.menuBarHeight
        guard screenPoint.y >= menuBarBottomY && screenPoint.y <= screen.frame.maxY else {
            return false
        }
        guard let blankRange = MenuBarScanner.shared.blankMenuBarInterval(on: screen) else {
            return false
        }
        return blankRange.contains(screenPoint.x)
    }
}
