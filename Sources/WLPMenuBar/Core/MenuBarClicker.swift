import Cocoa
import CoreGraphics
import os.log

/// High-reliability macOS 26 status item clicker & Display <-> Aggregated mover.
/// - Decoded from macOS 26 ControlCenter (`NSSceneStatusItem`) & iBar 3.0.0 `OverMacOS26` / `moveIconWithWindowID2`:
///   1. Stage 1 moves items directly via `kFieldWindowNumber (51)` + `.mouseMoved` + `CGEventPostToPid(controlCenterPID)`
///      (`down -> drag -> up` commit cycle) WITHOUT removing the 5000px spacer or colliding with the MacBook Notch.
///   2. Dynamically tracks live `wlpWID` position on every iteration (critical for wide items like QQMusic 153px,
///      which shift WLP's own X leftward by 153px upon crossing!).
///   3. Stage 2 fallback collapses spacer length (zero scene churn) and clamps click coordinates outside the Notch cutout.
///   4. Serialized `moveQueue` ensures rapid consecutive user toggles never race or interleave.
final class MenuBarClicker {
    static let shared = MenuBarClicker()

    private let logger = Logger(subsystem: "com.wlp.menubar", category: "MenuBarClicker")
    private let moveQueue = DispatchQueue(label: "com.wlp.menubar.mover", qos: .userInteractive)
    private let movingLock = NSLock()
    private var _isMoving = false
    var isMoving: Bool {
        movingLock.lock()
        defer { movingLock.unlock() }
        return _isMoving
    }
    private func setMoving(_ val: Bool) {
        movingLock.lock()
        _isMoving = val
        movingLock.unlock()
    }

    private let kFieldWindowNumber = CGEventField(rawValue: 51)!
    private let kFieldWindowUnderPointer = CGEventField(rawValue: 91)!
    private let kFieldWindowUnderPointerCanHandle = CGEventField(rawValue: 92)!

    private init() {}

    private var controlCenterPID: pid_t? {
        NSWorkspace.shared.runningApplications
            .first(where: { $0.bundleIdentifier == "com.apple.controlcenter" })?
            .processIdentifier
    }

    // MARK: - Click Item from Aggregate Panel

    func clickItem(_ item: MenuBarItemInfo, rightClick: Bool = false) {
        if MacOS27MenuBarBackend.isMacOS27OrNewer {
            clickItemMacOS27(item, rightClick: rightClick)
            return
        }

        let screens = NSScreen.screens
        let primaryH = screens.first?.frame.height ?? 0
        let screen = screens.first(where: { abs((primaryH - $0.frame.maxY) - item.frame.origin.y) <= 12 })
            ?? NSScreen.screenWithMouse()
            ?? NSScreen.main
            ?? screens.first
        let screenMinX = screen?.frame.minX ?? 0
        let notchRightX = screen?.notchRightEdgeX

        let needsReveal = item.isAggregatedHidden || item.frame.maxX <= screenMinX + 4
        if needsReveal {
            MenuBarHider.shared.temporarilyRevealItems(autoHideAfter: AppSettings.shared.autoHideDelay)
        }

        moveQueue.async {
            var targetRect = item.frame
            if needsReveal {
                for _ in 0..<20 {
                    usleep(18_000)
                    if let current = SkyLightBridge.shared.screenRect(for: item.windowID),
                       current.maxX > screenMinX + 4 && current.width > 0 {
                        targetRect = current
                        break
                    }
                }
                usleep(30_000)
            }

            // Clamp click X outside MacBook Notch cutout if item partially overlaps the notch
            let safeMinX = max(screenMinX + 2, (notchRightX ?? screenMinX) + 4)
            let clickX: CGFloat
            if targetRect.maxX > safeMinX + 4 {
                let clampedMin = max(safeMinX, targetRect.minX + 3)
                let clampedMax = max(clampedMin, targetRect.maxX - 3)
                clickX = (clampedMin + clampedMax) / 2.0
            } else {
                clickX = targetRect.midX
            }

            let clickPoint = CGPoint(x: clickX, y: targetRect.midY)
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

    // MARK: - Move Single or Multiple Items Between Display & Aggregated

    func moveItem(_ item: MenuBarItemInfo, toVisible: Bool, completion: @escaping (Bool) -> Void) {
        moveItems([item], toVisible: toVisible, completion: completion)
    }

    func moveItems(_ items: [MenuBarItemInfo], toVisible: Bool, completion: @escaping (Bool) -> Void) {
        if MacOS27MenuBarBackend.isMacOS27OrNewer {
            moveItemsMacOS27(items, toVisible: toVisible, completion: completion)
            return
        }

        guard !items.isEmpty else {
            DispatchQueue.main.async { completion(false) }
            return
        }

        let wasRevealed = MenuBarHider.shared.isTemporarilyRevealed

        moveQueue.async {
            self.setMoving(true)
            var allSucceeded = true

            for item in items {
                let ok = self.performMoveSingleItemSync(item, toVisible: toVisible, wasRevealed: wasRevealed)
                if !ok {
                    allSucceeded = false
                }
            }

            DispatchQueue.main.async {
                let finalizeScan = {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
                        self.setMoving(false)
                        MenuBarScanner.shared.scanAsync { updatedItems in
                            let hidden = updatedItems.filter { $0.isAggregatedHidden && !$0.isForeverHidden }
                            MenuBarCapturer.shared.captureItems(hidden) {}
                            completion(allSucceeded)
                        }
                    }
                }

                if !wasRevealed {
                    let needsResnap = MenuBarHider.shared.hasSpacerDriftGap()
                    MenuBarHider.shared.hideHiddenItems(forceResnap: needsResnap) {
                        finalizeScan()
                    }
                } else {
                    finalizeScan()
                }
            }
        }
    }

    // MARK: - Core Two-Stage Mover (runs on moveQueue)

    private func performMoveSingleItemSync(_ item: MenuBarItemInfo, toVisible: Bool, wasRevealed: Bool) -> Bool {
        var screenSnap: (frame: CGRect, cgTopY: CGFloat, notchRightX: CGFloat?)?
        let grabScreen = {
            let screens = NSScreen.screens
            guard let primary = screens.first else { return }
            let primaryH = primary.frame.height
            let screen = screens.first(where: { abs((primaryH - $0.frame.maxY) - item.frame.origin.y) <= 14 })
                ?? NSScreen.screenWithMouse()
                ?? NSScreen.main
                ?? primary
            screenSnap = (screen.frame, primaryH - screen.frame.maxY, screen.notchRightEdgeX)
        }
        if Thread.isMainThread { grabScreen() } else { DispatchQueue.main.sync(execute: grabScreen) }
        guard let screen = screenSnap else { return false }

        let screenMinX = screen.frame.minX
        let screenMaxX = screen.frame.maxX
        let screenCGTop = screen.cgTopY
        let notchRightX = screen.notchRightX

        let bridge = SkyLightBridge.shared
        guard let initialSourceRect = bridge.screenRect(for: item.windowID), initialSourceRect.width > 0 else {
            logger.error("moveItem aborted: invalid rect for wid=\(item.windowID, privacy: .public)")
            return false
        }

        let located = MenuBarHider.shared.locateStatusBarRects(onScreenCGTopY: screenCGTop, screenMaxX: screenMaxX)
        let wlpWID = located.mainWID
        let spacerWID = located.spacerWID

        guard let initialWLPRect = located.mainRect ?? ({
            let mainPos = UserDefaults.standard.integer(forKey: "NSStatusItem Preferred Position \(MenuBarHider.mainAutosaveName)")
            let pos = mainPos > 0 ? CGFloat(mainPos) : 300
            return CGRect(x: screenMaxX - pos - 25, y: screenCGTop, width: 25, height: max(24, initialSourceRect.height))
        })() else {
            return false
        }

        // Helper checking live SkyLight positions (accounts for WLP icon itself shifting left/right OR temporarily crossing spacer when a wide item is inserted!)
        func isAlreadyOnTargetSide() -> Bool {
            guard let curItem = bridge.screenRect(for: item.windowID) else { return false }
            var curWLP = (wlpWID.flatMap { bridge.screenRect(for: $0) }) ?? initialWLPRect
            if curWLP.maxX <= screenMinX + 4,
               let spWID = spacerWID,
               let spRect = bridge.screenRect(for: spWID) {
                curWLP.origin.x += spRect.width
            }
            if toVisible {
                return curItem.minX >= screenMinX - 2 && curItem.midX > curWLP.maxX - 1
            } else {
                return curItem.maxX <= screenMinX + 4 || curItem.midX < curWLP.minX - 1
            }
        }

        if isAlreadyOnTargetSide() {
            logger.info("wid=\(item.windowID, privacy: .public) (\(item.ownerName, privacy: .public)) already on target side toVisible=\(toVisible, privacy: .public)")
            return true
        }

        let windowHostPID = bridge.windowOwnerPID(item.windowID) ?? controlCenterPID ?? item.ownerPID

        // ------------------------------------------------------------------
        // STAGE 1: Zero-Reveal Direct WindowID Command-Drag (macOS 26 native)
        // Moves even off-screen (-4135px) & Notch-occluded wide items (153px) directly without spacer churn!
        // ------------------------------------------------------------------
        let stage1DestX: CGFloat
        if toVisible {
            let safeRightLimit = screenMaxX - 170
            // Drop right next to WLP's right edge (+12px) so existing visible neighbors aren't displaced across spacer
            let minRightOfWLP = initialWLPRect.maxX + 12
            let notchSafeMin = (notchRightX ?? screenMinX) + 18
            stage1DestX = min(safeRightLimit, max(minRightOfWLP, notchSafeMin))
        } else if let spRect = located.spacerRect {
            // Drop left of the spacer's left edge (or screen left edge; resnap pushes it behind spacer either way)
            stage1DestX = min(spRect.minX - 10, initialWLPRect.minX - max(28, initialSourceRect.width * 0.6))
        } else {
            stage1DestX = max(screenMinX + 24, initialWLPRect.minX - max(28, initialSourceRect.width * 0.6))
        }

        let menuY = initialWLPRect.origin.y + max(10, min(16, initialWLPRect.height * 0.45))
        let stage1StartX: CGFloat
        if toVisible || initialSourceRect.maxX <= screenMinX + 4 {
            stage1StartX = screenMinX + 16.0
        } else {
            let safeMin = max(screenMinX + 6, (notchRightX ?? screenMinX) + 6)
            stage1StartX = max(safeMin, initialSourceRect.midX)
        }

        logger.info("Stage1 move wid=\(item.windowID, privacy: .public) owner=\(item.ownerName, privacy: .public) hostPID=\(windowHostPID, privacy: .public) toVisible=\(toVisible, privacy: .public) width=\(initialSourceRect.width, privacy: .public) startX=\(stage1StartX, privacy: .public) destX=\(stage1DestX, privacy: .public) wlp=(\(initialWLPRect.minX, privacy: .public)..\(initialWLPRect.maxX, privacy: .public))")

        let stage1OK = executeDirectWindowCommandMove(
            windowID: item.windowID,
            hostPID: windowHostPID,
            appPID: item.ownerPID,
            startPt: CGPoint(x: stage1StartX, y: menuY),
            destPt: CGPoint(x: stage1DestX, y: menuY),
            toVisible: toVisible,
            checkSuccess: isAlreadyOnTargetSide
        )

        if stage1OK {
            logger.info("Stage1 SUCCEEDED for wid=\(item.windowID, privacy: .public) (\(item.ownerName, privacy: .public))")
            return true
        }

        // ------------------------------------------------------------------
        // STAGE 2: Automatic Fallback — Collapse Spacer + Notch-Safe Stepped Drag
        // ------------------------------------------------------------------
        logger.warning("Stage1 did not cross for wid=\(item.windowID, privacy: .public); running Stage2 fallback")
        DispatchQueue.main.sync {
            MenuBarHider.shared.temporarilyRevealItems(autoHideAfter: 0)
        }

        var revealedSource = initialSourceRect
        for _ in 0..<20 {
            usleep(18_000)
            if let r = bridge.screenRect(for: item.windowID), r.maxX > screenMinX + 4, r.width > 0 {
                revealedSource = r
                break
            }
        }
        usleep(35_000)

        let revealedWLP = (wlpWID.flatMap { bridge.screenRect(for: $0) })
            ?? MenuBarHider.shared.locateStatusBarRects(onScreenCGTopY: screenCGTop, screenMaxX: screenMaxX).mainRect
            ?? initialWLPRect

        let safeMinClickX = max(screenMinX + 6, (notchRightX ?? screenMinX) + 6)
        let clickX: CGFloat
        if revealedSource.maxX > safeMinClickX + 4 {
            let cMin = max(safeMinClickX, revealedSource.minX + 4)
            let cMax = max(cMin, revealedSource.maxX - 4)
            clickX = (cMin + cMax) / 2.0
        } else {
            clickX = max(safeMinClickX, revealedSource.midX)
        }

        let stage2DestX: CGFloat
        if toVisible {
            stage2DestX = min(screenMaxX - 170, revealedWLP.maxX + max(24, min(64, revealedSource.width * 0.5)))
        } else {
            stage2DestX = max(safeMinClickX, revealedWLP.minX - max(28, min(64, revealedSource.width * 0.5)))
        }

        let stage2OK = executeSteppedSessionCommandDrag(
            windowID: item.windowID,
            hostPID: windowHostPID,
            from: CGPoint(x: clickX, y: menuY),
            to: CGPoint(x: stage2DestX, y: menuY),
            toVisible: toVisible,
            checkSuccess: isAlreadyOnTargetSide
        )

        logger.info("Stage2 finished wid=\(item.windowID, privacy: .public) ok=\(stage2OK, privacy: .public)")
        return stage2OK
    }

    // MARK: - Low-Level Event Engines

    /// Decoded iBar 3.0.0 `OverMacOS26` + `moveIconWithWindowID2` protocol:
    /// - Sets ONLY `kFieldWindowNumber (51) = windowID` and `.maskCommand` (never fields 91/92 during drag!).
    /// - Posts `down` + `.mouseMoved` (type 5) + `.leftMouseDragged` (type 6) to `.cgSessionEventTap` so WindowServer's global cursor sits at `destPt`.
    /// - Delivers complete `down -> drag -> up` commit cycles via `postToPid(hostPID)` so ControlCenter's modal tracking loop commits the drop and updates the window CGRect immediately!
    private func executeDirectWindowCommandMove(
        windowID: CGWindowID,
        hostPID: pid_t,
        appPID: pid_t,
        startPt: CGPoint,
        destPt: CGPoint,
        toVisible: Bool,
        checkSuccess: () -> Bool
    ) -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return false }
        let savedCursor = CGEvent(source: nil)?.location

        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: startPt, mouseButton: .left),
              let moved = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: destPt.x, y: destPt.y + 1), mouseButton: .left),
              let drag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: CGPoint(x: destPt.x, y: destPt.y + 1), mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: CGPoint(x: destPt.x, y: destPt.y + 2), mouseButton: .left) else {
            return false
        }

        for ev in [down, moved, drag, up] {
            ev.flags = .maskCommand
            ev.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
        }

        CGDisplayHideCursor(CGMainDisplayID())
        defer {
            clearDragPasteboard()
            if let savedCursor {
                CGWarpMouseCursorPosition(savedCursor)
            }
            CGDisplayShowCursor(CGMainDisplayID())
        }

        down.post(tap: .cgSessionEventTap)
        moved.post(tap: .cgSessionEventTap)
        drag.post(tap: .cgSessionEventTap)
        usleep(16_000)

        var succeeded = false
        for attempt in 0..<14 {
            let offset = CGFloat(attempt * 5) * (toVisible ? 1.0 : -1.0)
            let curDest = CGPoint(x: destPt.x + offset, y: destPt.y + 1)
            moved.location = curDest
            drag.location = curDest
            up.location = CGPoint(x: curDest.x, y: destPt.y + 2)

            moved.post(tap: .cgSessionEventTap)
            drag.post(tap: .cgSessionEventTap)

            if hostPID > 0 {
                down.postToPid(hostPID)
                usleep(15_000)
                drag.postToPid(hostPID)
                usleep(10_000)
                up.postToPid(hostPID)
            }
            if appPID > 0 && appPID != hostPID && attempt >= 4 {
                down.postToPid(appPID)
                usleep(12_000)
                drag.postToPid(appPID)
                usleep(8_000)
                up.postToPid(appPID)
            }

            usleep(28_000)
            if checkSuccess() {
                succeeded = true
                break
            }
        }

        up.post(tap: .cgSessionEventTap)
        usleep(20_000)

        // Release Command flag cleanly so no stuck modifier state remains
        for ev in [down, moved, drag, up] {
            ev.flags = []
        }

        return succeeded || checkSuccess()
    }

    /// Smooth stepped session-tap Command-drag fallback when item is visible on screen.
    private func executeSteppedSessionCommandDrag(
        windowID: CGWindowID,
        hostPID: pid_t,
        from start: CGPoint,
        to end: CGPoint,
        toVisible: Bool,
        checkSuccess: () -> Bool
    ) -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return false }
        let savedCursor = CGEvent(source: nil)?.location

        CGDisplayHideCursor(CGMainDisplayID())
        defer {
            clearDragPasteboard()
            if let savedCursor {
                CGWarpMouseCursorPosition(savedCursor)
            }
            CGDisplayShowCursor(CGMainDisplayID())
        }

        if let preMove = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: .left) {
            preMove.flags = .maskCommand
            preMove.post(tap: .cgSessionEventTap)
            usleep(15_000)
        }

        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) else {
            return false
        }
        down.flags = .maskCommand
        down.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
        down.post(tap: .cgSessionEventTap)
        usleep(28_000)

        let steps = 8
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let pt = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            if let stepDrag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
                stepDrag.flags = .maskCommand
                stepDrag.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
                stepDrag.post(tap: .cgSessionEventTap)
            }
            usleep(16_000)
        }

        if let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) {
            up.flags = .maskCommand
            up.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
            up.post(tap: .cgSessionEventTap)
            usleep(40_000)
            up.flags = []
        }
        down.flags = []

        return checkSuccess()
    }

    private func postMenuBarClick(at point: CGPoint, windowID: CGWindowID, rightClick: Bool) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }

        let downType: CGEventType = rightClick ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = rightClick ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = rightClick ? .right : .left
        let hostPID = SkyLightBridge.shared.windowOwnerPID(windowID) ?? controlCenterPID

        // Prefer direct ControlCenter PID click when item is still off-screen (e.g. wide Notch-overflowed item)
        let isOffScreen = !(SkyLightBridge.shared.isWindowOnScreen(windowID))
        if isOffScreen, let pid = hostPID, !rightClick {
            if let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: .zero, mouseButton: button),
               let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: .zero, mouseButton: button) {
                for ev in [down, up] {
                    ev.setIntegerValueField(.mouseEventClickState, value: 1)
                    ev.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
                    ev.setIntegerValueField(kFieldWindowUnderPointer, value: Int64(windowID))
                    ev.setIntegerValueField(kFieldWindowUnderPointerCanHandle, value: Int64(windowID))
                    ev.flags = []
                }
                down.postToPid(pid)
                usleep(15_000)
                up.postToPid(pid)
                return
            }
        }

        let savedCursor = CGEvent(source: nil)?.location
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: button) {
            move.post(tap: .cgSessionEventTap)
            usleep(10_000)
        }

        if let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: button) {
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            down.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
            down.setIntegerValueField(kFieldWindowUnderPointer, value: Int64(windowID))
            down.setIntegerValueField(kFieldWindowUnderPointerCanHandle, value: Int64(windowID))
            down.flags = []
            down.post(tap: .cgSessionEventTap)
        }

        usleep(20_000)

        if let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: button) {
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            up.setIntegerValueField(kFieldWindowNumber, value: Int64(windowID))
            up.setIntegerValueField(kFieldWindowUnderPointer, value: Int64(windowID))
            up.setIntegerValueField(kFieldWindowUnderPointerCanHandle, value: Int64(windowID))
            up.flags = []
            up.post(tap: .cgSessionEventTap)
        }

        if let savedCursor {
            usleep(25_000)
            CGWarpMouseCursorPosition(savedCursor)
        }
    }

    private func clearDragPasteboard() {
        DispatchQueue.main.async {
            NSPasteboard(name: .drag).clearContents()
        }
    }

    // MARK: - macOS 27+ Native MenuBarAgent Click & Show/Hide

    private func moveItemsMacOS27(_ items: [MenuBarItemInfo], toVisible: Bool, completion: @escaping (Bool) -> Void) {
        moveQueue.async {
            self.setMoving(true)

            // Snapshot crisp Retina icon slices before hiding so the Floating Aggregation Bar keeps native icons
            if !toVisible {
                for item in items where item.isOnScreen && item.frame.width > 1 && item.frame.height > 1 {
                    MenuBarCapturer.shared.captureVisibleScreenSlice(
                        rect: item.frame,
                        bundleID: item.bundleIdentifier,
                        windowID: item.windowID
                    )
                }
            }

            let ok = MacOS27MenuBarBackend.shared.syncWithSettings(
                temporarilyRevealed: MenuBarHider.shared.isTemporarilyRevealed
            )

            self.setMoving(false)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                MenuBarScanner.shared.scanAsync(forceReloadApps: true) { _ in
                    completion(ok)
                }
            }
        }
    }

    private func clickItemMacOS27(_ item: MenuBarItemInfo, rightClick: Bool) {
        let backend = MacOS27MenuBarBackend.shared
        let bundleID = item.bundleIdentifier
        let wasHidden = item.isAggregatedHidden || !item.isOnScreen

        if wasHidden && !bundleID.isEmpty {
            backend.temporarilyRevealSingleApp(
                bundleID: bundleID,
                autoHideAfter: AppSettings.shared.autoHideDelay
            )
        }

        moveQueue.async {
            var found: (element: AXUIElement, frame: CGRect)?
            let maxAttempts = wasHidden ? 25 : 2
            for _ in 0..<maxAttempts {
                if let hit = backend.findFirstAXElement(for: bundleID) {
                    found = hit
                    break
                }
                usleep(55_000)
            }

            guard let target = found else {
                self.logger.warning("clickItemMacOS27: could not locate AX element for \(bundleID, privacy: .public)")
                return
            }

            // Refresh Retina slice while visible
            MenuBarCapturer.shared.captureVisibleScreenSlice(
                rect: target.frame,
                bundleID: bundleID,
                windowID: item.windowID
            )

            if !rightClick {
                if AXUIElementPerformAction(target.element, kAXPressAction as CFString) == .success {
                    return
                }
            }

            // Fallback (or right-click): real HID mouse click at the item's live AX frame center
            let point = CGPoint(x: target.frame.midX, y: target.frame.midY)
            let savedCursor = CGEvent(source: nil)?.location
            let source = CGEventSource(stateID: .hidSystemState)
            let downType: CGEventType = rightClick ? .rightMouseDown : .leftMouseDown
            let upType: CGEventType = rightClick ? .rightMouseUp : .leftMouseUp
            let button: CGMouseButton = rightClick ? .right : .left

            CGWarpMouseCursorPosition(point)
            usleep(12_000)

            if let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: button) {
                down.setIntegerValueField(.mouseEventClickState, value: 1)
                down.post(tap: .cghidEventTap)
            }
            usleep(20_000)
            if let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: button) {
                up.setIntegerValueField(.mouseEventClickState, value: 1)
                up.post(tap: .cghidEventTap)
            }
            if let savedCursor {
                usleep(25_000)
                CGWarpMouseCursorPosition(savedCursor)
            }
        }
    }
}
