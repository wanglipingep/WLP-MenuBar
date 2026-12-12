import Cocoa

/// Ultra-lightweight global event monitor for Aggregation Mode triggers:
/// - Early-exits in <1µs when cursor is below the menu bar (zero IPC on mouseMoved!).
/// - Throttles mouseMoved checks to avoid unnecessary work during fast cursor movement.
final class MenuBarTriggerMonitor {
    static let shared = MenuBarTriggerMonitor()

    private var globalMouseMoveMonitor: Any?
    private var globalMouseDownMonitor: Any?
    private var localKeyDownMonitor: Any?

    private var hoverTimer: Timer?
    private var isInBlankMenuBar: Bool = false
    private var lastMouseCheckTime: CFTimeInterval = 0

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
        let now = CACurrentMediaTime()
        let panelVisible = AggregatePanelController.shared.isVisible
        // Throttle to 45ms unless panel is visible or cursor is already hovering menu bar
        if !panelVisible && !isInBlankMenuBar && (now - lastMouseCheckTime) < 0.045 {
            return
        }
        lastMouseCheckTime = now

        let loc = NSEvent.mouseLocation
        if panelVisible {
            AggregatePanelController.shared.handleMouseMoved(at: loc)
            return
        }

        guard AppSettings.shared.triggerMode == .hoverBlankSpace else {
            if isInBlankMenuBar {
                isInBlankMenuBar = false
                cancelHoverTimer()
            }
            return
        }

        // Fast Y check first: 99% of mouse movements are nowhere near the top menu bar
        if isPointInMenuBarBlankSpace(loc) {
            if !isInBlankMenuBar {
                isInBlankMenuBar = true
                startHoverTimer()
            }
        } else if isInBlankMenuBar {
            isInBlankMenuBar = false
            cancelHoverTimer()
        }
    }

    private func handleGlobalMouseDown(_ event: NSEvent) {
        let loc = NSEvent.mouseLocation

        if AggregatePanelController.shared.containsScreenPoint(loc) {
            return
        }

        if let mainFrame = MenuBarHider.shared.mainStatusItemScreenFrame,
           mainFrame.insetBy(dx: -2, dy: -2).contains(loc) {
            return
        }

        if event.type == .leftMouseDown,
           AppSettings.shared.triggerMode == .clickBlankSpace,
           isPointInMenuBarBlankSpace(loc) {
            DispatchQueue.main.async {
                AggregatePanelController.shared.toggle(anchorX: loc.x)
            }
            return
        }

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
        for screen in NSScreen.screens {
            let f = screen.frame
            guard screenPoint.x >= f.minX && screenPoint.x <= f.maxX else { continue }
            let menuBarBottomY = f.maxY - screen.menuBarHeight
            guard screenPoint.y >= menuBarBottomY && screenPoint.y <= f.maxY else { return false }
            guard let blankRange = MenuBarScanner.shared.blankMenuBarInterval(on: screen) else { return false }
            return blankRange.contains(screenPoint.x)
        }
        return false
    }
}
