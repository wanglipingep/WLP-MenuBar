import Cocoa
import CoreGraphics
import ApplicationServices

/// High-performance, fully asynchronous menu bar status item scanner.
/// - Runs all SkyLight, CGWindowList, and AXUIElement IPC off the main thread on a coalesced serial queue.
/// - Caches negative AX PIDs and sets a 120ms AX messaging timeout so busy apps never stall scanning.
/// - Resolves multi-monitor & off-screen hidden items accurately (fixing ControlCenter proxy attribution on macOS 26).
final class MenuBarScanner: ObservableObject {
    static let shared = MenuBarScanner()

    @Published private(set) var allItems: [MenuBarItemInfo] = []
    @Published private(set) var aggregatedItems: [MenuBarItemInfo] = []
    @Published private(set) var visibleItems: [MenuBarItemInfo] = []
    private(set) var lastMainStatusItemCGRect: CGRect?

    private struct ResolvedOwner {
        let pid: pid_t
        let ownerName: String
        let bundleID: String
        let title: String
        let appIcon: NSImage?
    }

    private struct ScreenGeometry {
        let frame: CGRect
        let menuBarHeight: CGFloat
        let cgTopY: CGFloat
    }

    private let scanQueue = DispatchQueue(label: "com.wlp.menubar.scanner", qos: .userInitiated)
    private let stateLock = NSLock()
    private var isScanRunning = false
    private var pendingScanForce = false
    private var pendingCompletions: [([MenuBarItemInfo]) -> Void] = []

    private var ownerCache: [CGWindowID: ResolvedOwner] = [:]
    private var negativeAXPIDs: Set<pid_t> = []
    private let myPID = ProcessInfo.processInfo.processIdentifier

    // Cached frontmost app left menu bar right-edge X (updated asynchronously on app activation — ZERO IPC on mouseMoved!)
    private var cachedLeftMenuEndByKey: [String: CGFloat] = [:]
    private let leftMenuLock = NSLock()

    private let knownSystemMenuAgents: Set<String> = [
        "com.apple.controlcenter",
        "com.apple.TextInputMenuAgent",
        "com.apple.weather.menu",
        "com.apple.systemuiserver",
        "com.apple.Spotlight",
        "com.apple.Siri"
    ]

    private init() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleActiveAppDidChange),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleAppDidTerminate(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
        refreshFrontmostAppMenuWidthAsync()
    }

    @objc private func handleActiveAppDidChange() {
        refreshFrontmostAppMenuWidthAsync()
    }

    @objc private func handleAppDidTerminate(_ notification: Notification) {
        if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            scanQueue.async {
                self.negativeAXPIDs.remove(app.processIdentifier)
            }
        }
    }

    /// Clears negative PID cache (call on manual user Refresh).
    func resetCaches() {
        scanQueue.async {
            self.negativeAXPIDs.removeAll()
        }
    }

    /// Triggers an asynchronous, coalesced menu bar scan without blocking the main thread.
    func scanAsync(for screen: NSScreen? = nil, forceReloadApps: Bool = false, completion: (([MenuBarItemInfo]) -> Void)? = nil) {
        // Snapshot AppKit screen geometry on main thread quickly (< 0.05ms)
        let captureContext: () -> (target: ScreenGeometry, allScreens: [ScreenGeometry], primaryHeight: CGFloat, mainWID: CGWindowID?, spacerWID: CGWindowID?, mainCGFrame: CGRect?)? = {
            let screens = NSScreen.screens
            guard let primary = screens.first else { return nil }
            let primaryH = primary.frame.height
            let chosen = screen ?? NSScreen.screenWithMouse() ?? NSScreen.main ?? primary
            let allGeoms = screens.map { s in
                ScreenGeometry(frame: s.frame, menuBarHeight: s.menuBarHeight, cgTopY: primaryH - s.frame.maxY)
            }
            let targetGeom = ScreenGeometry(frame: chosen.frame, menuBarHeight: chosen.menuBarHeight, cgTopY: primaryH - chosen.frame.maxY)
            return (
                target: targetGeom,
                allScreens: allGeoms,
                primaryHeight: primaryH,
                mainWID: MenuBarHider.shared.mainStatusItemWindowID,
                spacerWID: MenuBarHider.shared.spacerWindowID,
                mainCGFrame: MenuBarHider.shared.mainStatusItemCGFrame
            )
        }

        let enqueueWithContext: ((target: ScreenGeometry, allScreens: [ScreenGeometry], primaryHeight: CGFloat, mainWID: CGWindowID?, spacerWID: CGWindowID?, mainCGFrame: CGRect?)?) -> Void = { ctx in
            guard let ctx else {
                if let completion { DispatchQueue.main.async { completion([]) } }
                return
            }
            self.stateLock.lock()
            if let completion { self.pendingCompletions.append(completion) }
            if forceReloadApps { self.pendingScanForce = true }
            if self.isScanRunning {
                self.stateLock.unlock()
                return
            }
            self.isScanRunning = true
            self.stateLock.unlock()

            self.scanQueue.async {
                self.runScanLoop(initialCtx: ctx)
            }
        }

        if Thread.isMainThread {
            enqueueWithContext(captureContext())
        } else {
            DispatchQueue.main.async {
                enqueueWithContext(captureContext())
            }
        }
    }

    /// Synchronous helper strictly for background callers (like MenuBarClicker on a background queue).
    func scanSyncOnBackground(for screenFrame: CGRect? = nil) -> (items: [MenuBarItemInfo], dividerRect: CGRect?) {
        var ctx: (target: ScreenGeometry, allScreens: [ScreenGeometry], primaryHeight: CGFloat, mainWID: CGWindowID?, spacerWID: CGWindowID?, mainCGFrame: CGRect?)?
        let buildCtx = {
            let screens = NSScreen.screens
            guard let primary = screens.first else { return }
            let primaryH = primary.frame.height
            let chosen: NSScreen
            if let sf = screenFrame, let match = screens.first(where: { $0.frame == sf }) {
                chosen = match
            } else {
                chosen = NSScreen.screenWithMouse() ?? NSScreen.main ?? primary
            }
            let allGeoms = screens.map { s in
                ScreenGeometry(frame: s.frame, menuBarHeight: s.menuBarHeight, cgTopY: primaryH - s.frame.maxY)
            }
            let targetGeom = ScreenGeometry(frame: chosen.frame, menuBarHeight: chosen.menuBarHeight, cgTopY: primaryH - chosen.frame.maxY)
            ctx = (
                target: targetGeom,
                allScreens: allGeoms,
                primaryHeight: primaryH,
                mainWID: MenuBarHider.shared.mainStatusItemWindowID,
                spacerWID: MenuBarHider.shared.spacerWindowID,
                mainCGFrame: MenuBarHider.shared.mainStatusItemCGFrame
            )
        }
        if Thread.isMainThread { buildCtx() } else { DispatchQueue.main.sync(execute: buildCtx) }
        guard let ctx else { return ([], nil) }
        return performScanWork(ctx: ctx, forceReloadApps: false)
    }

    private func runScanLoop(initialCtx: (target: ScreenGeometry, allScreens: [ScreenGeometry], primaryHeight: CGFloat, mainWID: CGWindowID?, spacerWID: CGWindowID?, mainCGFrame: CGRect?)) {
        stateLock.lock()
        let force = pendingScanForce
        pendingScanForce = false
        let callbacks = pendingCompletions
        pendingCompletions.removeAll()
        stateLock.unlock()

        let result = performScanWork(ctx: initialCtx, forceReloadApps: force)

        DispatchQueue.main.async {
            if let mainRect = result.dividerRect {
                self.lastMainStatusItemCGRect = mainRect
            }
            self.publishItemsIfChanged(result.items)
            for cb in callbacks {
                cb(result.items)
            }
        }

        stateLock.lock()
        let shouldRunAgain = !pendingCompletions.isEmpty || pendingScanForce
        if !shouldRunAgain {
            isScanRunning = false
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        // Coalesced follow-up scan
        runScanLoop(initialCtx: initialCtx)
    }

    private func publishItemsIfChanged(_ items: [MenuBarItemInfo]) {
        let aggregated = items
            .filter { $0.isAggregatedHidden && !$0.isForeverHidden }
            .sorted { $0.frame.minX < $1.frame.minX }

        let visible = items
            .filter { !$0.isAggregatedHidden }
            .sorted { $0.frame.minX < $1.frame.minX }

        let changed = !itemsStructurallyEqual(allItems, items)
            || !itemsStructurallyEqual(aggregatedItems, aggregated)
            || !itemsStructurallyEqual(visibleItems, visible)

        if changed {
            self.allItems = items
            self.aggregatedItems = aggregated
            self.visibleItems = visible
            NotificationCenter.default.post(name: .wlpItemsDidRefresh, object: nil)
        }
    }

    private func itemsStructurallyEqual(_ a: [MenuBarItemInfo], _ b: [MenuBarItemInfo]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            if x.windowID != y.windowID ||
               x.bundleIdentifier != y.bundleIdentifier ||
               x.ownerName != y.ownerName ||
               x.isAggregatedHidden != y.isAggregatedHidden ||
               x.isForeverHidden != y.isForeverHidden ||
               (x.capturedImage != nil) != (y.capturedImage != nil) ||
               abs(x.frame.origin.x - y.frame.origin.x) > 1.5 ||
               abs(x.frame.width - y.frame.width) > 1.5 {
                return false
            }
        }
        return true
    }

    private func performScanWork(
        ctx: (target: ScreenGeometry, allScreens: [ScreenGeometry], primaryHeight: CGFloat, mainWID: CGWindowID?, spacerWID: CGWindowID?, mainCGFrame: CGRect?),
        forceReloadApps: Bool
    ) -> (items: [MenuBarItemInfo], dividerRect: CGRect?) {
        AllowedMenuBarAppsProvider.shared.reload(force: forceReloadApps)

        let target = ctx.target
        let screenCGMinX = target.frame.minX
        let screenCGMaxX = target.frame.maxX
        let screenCGTopY = target.cgTopY
        let menuBarBandTolerance: CGFloat = 8.0

        var cgMetaByWID: [CGWindowID: [String: Any]] = [:]
        if let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] {
            for entry in list {
                if let wid = entry[kCGWindowNumber as String] as? UInt32 {
                    cgMetaByWID[wid] = entry
                }
            }
        }

        let bridge = SkyLightBridge.shared
        var orderedWIDs = bridge.processMenuBarWindowList()
        if orderedWIDs.isEmpty {
            orderedWIDs = cgMetaByWID.values
                .filter { ($0[kCGWindowLayer as String] as? Int) == 25 }
                .compactMap { $0[kCGWindowNumber as String] as? UInt32 }
        }

        var screenSpacerRect: CGRect?
        var screenMainRect: CGRect?
        // Track spacer width per display Y band so off-screen AX frames on ANY display can be unshifted accurately!
        var spacerWidthByDisplay: [(cgTopY: CGFloat, width: CGFloat)] = []

        struct RawWin {
            let wid: CGWindowID
            let rect: CGRect
            let meta: [String: Any]
            let title: String
        }

        var screenRawWindows: [RawWin] = []
        for wid in orderedWIDs {
            let rect: CGRect
            if let r = bridge.screenRect(for: wid), r.width > 0, r.height > 0 {
                rect = r
            } else if let boundsDict = cgMetaByWID[wid]?[kCGWindowBounds as String] as? [String: Any],
                      let r = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                      r.width > 0, r.height > 0 {
                rect = r
            } else {
                continue
            }

            let meta = cgMetaByWID[wid] ?? [:]
            let cgName = (meta[kCGWindowName as String] as? String) ?? ""
            let cgsTitle = bridge.windowTitle(for: wid) ?? ""
            let title = !cgsTitle.isEmpty ? cgsTitle : cgName

            // Record spacer width on ALL screens (critical for multi-monitor off-screen AX matching!)
            if wid == ctx.spacerWID || title == MenuBarHider.spacerAutosaveName || rect.width >= 4000 {
                spacerWidthByDisplay.append((rect.origin.y, rect.width))
                if abs(rect.origin.y - screenCGTopY) <= menuBarBandTolerance {
                    screenSpacerRect = rect
                }
                continue
            }

            // Filter remaining windows to targetScreen's menu bar Y band
            if abs(rect.origin.y - screenCGTopY) > menuBarBandTolerance {
                continue
            }

            if title == "Menubar" || title == "System Status Item Clone" {
                continue
            }
            if rect.width >= target.frame.width - 20 && rect.width < 4500 {
                continue
            }

            if wid == ctx.mainWID || title == MenuBarHider.mainAutosaveName {
                screenMainRect = rect
                continue
            }
            if let mFrame = ctx.mainCGFrame,
               abs(rect.minY - mFrame.minY) < 8,
               abs(rect.minX - mFrame.minX) < 5,
               abs(rect.width - mFrame.width) < 6 {
                screenMainRect = rect
                continue
            }
            // Multi-monitor invariant: WLPMenuBarStatusItem sits immediately to the right of our 5000px spacer on EVERY display!
            if let sp = screenSpacerRect,
               abs(rect.minX - sp.maxX) <= 3.5,
               rect.width >= 16 && rect.width <= 44 {
                screenMainRect = rect
                continue
            }

            if let pid = meta[kCGWindowOwnerPID as String] as? pid_t, pid == myPID {
                continue
            }

            if rect.minX > screenCGMaxX + 20 {
                continue
            }

            screenRawWindows.append(RawWin(wid: wid, rect: rect, meta: meta, title: title))
        }

        // Second-pass detection for WLPMenuBarStatusItem on this display (in case spacer appeared AFTER main item in window list!)
        if screenMainRect == nil, let sp = screenSpacerRect {
            if let idx = screenRawWindows.firstIndex(where: { abs($0.rect.minX - sp.maxX) <= 3.5 && $0.rect.width >= 16 && $0.rect.width <= 44 }) {
                screenMainRect = screenRawWindows[idx].rect
                screenRawWindows.remove(at: idx)
            }
        }
        // Fallback when spacer is temporarily collapsed: match WLP's saved Preferred Position on THIS screen!
        if screenMainRect == nil {
            let mainPos = UserDefaults.standard.integer(forKey: "NSStatusItem Preferred Position \(MenuBarHider.mainAutosaveName)")
            if mainPos > 0 {
                let expectedMaxX = screenCGMaxX - CGFloat(mainPos)
                if let idx = screenRawWindows.firstIndex(where: {
                    $0.rect.width >= 16 && $0.rect.width <= 44 &&
                    (abs($0.rect.maxX - expectedMaxX) <= 12 || abs($0.rect.minX - (expectedMaxX - $0.rect.width)) <= 12)
                }) {
                    screenMainRect = screenRawWindows[idx].rect
                    screenRawWindows.remove(at: idx)
                }
            }
        }

        let defaultSpacerWidth = screenSpacerRect?.width ?? spacerWidthByDisplay.first?.width ?? 0
        let axMap = collectAXMenuBarOwners(allScreens: ctx.allScreens, spacerWidthByDisplay: spacerWidthByDisplay, fallbackSpacerWidth: defaultSpacerWidth)

        let dividerX: CGFloat
        if let spacerRect = screenSpacerRect {
            dividerX = spacerRect.maxX
        } else if let mainRect = screenMainRect {
            dividerX = mainRect.minX
        } else {
            dividerX = screenCGMinX
        }

        let spacerShift = screenSpacerRect?.width ?? 0
        let foreverSet = AppSettings.shared.foreverHiddenIDs
        let prefEntries = AllowedMenuBarAppsProvider.shared.statusItemPrefEntries
        let runningBundleIDs = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier })

        var usedPrefKeys = Set<String>()
        var items: [MenuBarItemInfo] = []

        for raw in screenRawWindows {
            let metaPID = (raw.meta[kCGWindowOwnerPID as String] as? pid_t) ?? 0
            let metaOwner = (raw.meta[kCGWindowOwnerName as String] as? String) ?? ""
            let isOnScreen = ((raw.meta[kCGWindowIsOnscreen as String] as? Int) ?? 0) == 1
                && raw.rect.minX >= screenCGMinX - 2 && raw.rect.maxX <= screenCGMaxX + 2

            let isPushedOffScreen = raw.rect.maxX <= screenCGMinX + 4
            let isLeftOfDivider = isPushedOffScreen || (raw.rect.midX < dividerX - 2)

            let effectiveMinX = isPushedOffScreen ? (raw.rect.minX + spacerShift) : raw.rect.minX
            let effectiveMaxX = isPushedOffScreen ? (raw.rect.maxX + spacerShift) : raw.rect.maxX
            let distFromRightByMin = screenCGMaxX - effectiveMinX
            let distFromRightByMax = screenCGMaxX - effectiveMaxX
            let distFromRightByMid = screenCGMaxX - (effectiveMinX + effectiveMaxX) / 2.0

            let resolved = resolveOwner(
                wid: raw.wid,
                rect: raw.rect,
                metaPID: metaPID,
                metaOwner: metaOwner,
                rawTitle: raw.title,
                axMap: axMap,
                prefEntries: prefEntries,
                runningBundleIDs: runningBundleIDs,
                distFromRightMin: distFromRightByMin,
                distFromRightMax: distFromRightByMax,
                distFromRightMid: distFromRightByMid,
                usedPrefKeys: &usedPrefKeys
            )

            if resolved.bundleID == Bundle.main.bundleIdentifier {
                continue
            }

            let tempItem = MenuBarItemInfo(
                windowID: raw.wid,
                ownerPID: resolved.pid,
                ownerName: resolved.ownerName,
                bundleIdentifier: resolved.bundleID,
                windowTitle: resolved.title,
                frame: raw.rect,
                isOnScreen: isOnScreen,
                isAggregatedHidden: isLeftOfDivider,
                isForeverHidden: false,
                capturedImage: MenuBarCapturer.shared.cachedImage(for: raw.wid),
                appIcon: resolved.appIcon
            )

            let isForever = foreverSet.contains(tempItem.stableIdentifier)
                || foreverSet.contains(resolved.bundleID)
            items.append(MenuBarItemInfo(
                windowID: tempItem.windowID,
                ownerPID: tempItem.ownerPID,
                ownerName: tempItem.ownerName,
                bundleIdentifier: tempItem.bundleIdentifier,
                windowTitle: tempItem.windowTitle,
                frame: tempItem.frame,
                isOnScreen: tempItem.isOnScreen,
                isAggregatedHidden: tempItem.isAggregatedHidden,
                isForeverHidden: isForever,
                capturedImage: tempItem.capturedImage,
                appIcon: tempItem.appIcon
            ))
        }

        return (items, screenMainRect ?? ctx.mainCGFrame)
    }

    // MARK: - Zero-IPC Blank Menu Bar Interval (safe to call on mouseMoved!)

    func blankMenuBarInterval(on screen: NSScreen) -> ClosedRange<CGFloat>? {
        let screenFrame = screen.frame
        let leftEndX = cachedLeftAppMenuEndX(on: screen)
        let rightStartX = estimateRightStatusItemsStartX(on: screen)

        let minX = max(screenFrame.minX + 60, leftEndX + 12)
        let maxX = min(screenFrame.maxX - 40, rightStartX - 8)
        guard maxX > minX + 16 else { return nil }
        return minX...maxX
    }

    private func cachedLeftAppMenuEndX(on screen: NSScreen) -> CGFloat {
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let key = "\(frontPID)::\(Int(screen.frame.minX)):\(Int(screen.frame.width))"
        leftMenuLock.lock()
        let hit = cachedLeftMenuEndByKey[key]
        leftMenuLock.unlock()
        if let hit {
            return hit
        }
        // Trigger async refresh in background so we NEVER block mouseMoved
        refreshFrontmostAppMenuWidthAsync()
        return screen.frame.minX + min(520, screen.frame.width * 0.35)
    }

    func refreshFrontmostAppMenuWidthAsync() {
        guard AXIsProcessTrusted() else { return }
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return }
        let frontPID = frontApp.processIdentifier
        let screenFrames = NSScreen.screens.map { $0.frame }

        scanQueue.async {
            let appEl = AXUIElementCreateApplication(frontPID)
            AXUIElementSetMessagingTimeout(appEl, 0.12)
            var menuBarObj: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &menuBarObj) == .success,
                  let menuBarEl = menuBarObj else { return }
            var childrenObj: CFTypeRef?
            guard AXUIElementCopyAttributeValue(menuBarEl as! AXUIElement, kAXChildrenAttribute as CFString, &childrenObj) == .success,
                  let children = childrenObj as? [AXUIElement] else { return }

            var frames: [CGRect] = []
            for child in children {
                if let f = self.axFrame(of: child) {
                    frames.append(f)
                }
            }

            self.leftMenuLock.lock()
            for sf in screenFrames {
                var maxRight: CGFloat = sf.minX
                for f in frames {
                    if f.minX >= sf.minX - 5 && f.maxX <= sf.maxX {
                        maxRight = max(maxRight, f.maxX)
                    }
                }
                if maxRight > sf.minX + 40 {
                    let key = "\(frontPID)::\(Int(sf.minX)):\(Int(sf.width))"
                    self.cachedLeftMenuEndByKey[key] = maxRight
                }
            }
            if self.cachedLeftMenuEndByKey.count > 64 {
                self.cachedLeftMenuEndByKey.removeAll()
            }
            self.leftMenuLock.unlock()
        }
    }

    private func estimateRightStatusItemsStartX(on screen: NSScreen) -> CGFloat {
        var leftmost = screen.frame.maxX - 180
        if let mainFrame = MenuBarHider.shared.mainStatusItemScreenFrame,
           mainFrame.minX >= screen.frame.minX && mainFrame.maxX <= screen.frame.maxX + 5 {
            leftmost = min(leftmost, mainFrame.minX)
        }
        for item in visibleItems {
            if item.frame.minX >= screen.frame.minX && item.frame.maxX <= screen.frame.maxX + 5 {
                leftmost = min(leftmost, item.frame.minX)
            }
        }
        return leftmost
    }

    // MARK: - Fast Filtered AX Scanner with Multi-Monitor Off-Screen Unshifting

    private struct AXOwnerCandidate {
        let wid: CGWindowID?
        let frame: CGRect
        let unshiftedDistFromRightMid: CGFloat?
        let owner: ResolvedOwner
    }

    private func collectAXMenuBarOwners(
        allScreens: [ScreenGeometry],
        spacerWidthByDisplay: [(cgTopY: CGFloat, width: CGFloat)],
        fallbackSpacerWidth: CGFloat
    ) -> [AXOwnerCandidate] {
        guard AXIsProcessTrusted() else { return [] }
        var candidates: [AXOwnerCandidate] = []
        let bridge = SkyLightBridge.shared

        // Build whitelist of known menu bar bundle IDs so we skip 180+ unrelated background daemons!
        let allowedBundleSet = Set(AllowedMenuBarAppsProvider.shared.allowedApps.flatMap { $0.allBundleIDs })

        for app in NSWorkspace.shared.runningApplications {
            guard !app.isTerminated else { continue }
            let pid = app.processIdentifier
            if pid == myPID { continue }
            if negativeAXPIDs.contains(pid) { continue }

            let rawBundleID = app.bundleIdentifier ?? ""
            let isKnownMenuBarApp = allowedBundleSet.contains(rawBundleID) || knownSystemMenuAgents.contains(rawBundleID)
            // Skip headless background daemons (.prohibited) unless explicitly in allowed menu bar apps or known system agents
            if !isKnownMenuBarApp && app.activationPolicy == .prohibited {
                negativeAXPIDs.insert(pid)
                continue
            }

            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.12)
            var extrasObj: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(appEl, "AXExtrasMenuBar" as CFString, &extrasObj)
            guard err == .success, let extrasEl = extrasObj else {
                // Cache negative result for non-menu-bar apps so we never waste IPC on them again
                if !isKnownMenuBarApp {
                    negativeAXPIDs.insert(pid)
                }
                continue
            }

            var childrenObj: CFTypeRef?
            guard AXUIElementCopyAttributeValue(extrasEl as! AXUIElement, kAXChildrenAttribute as CFString, &childrenObj) == .success,
                  let children = childrenObj as? [AXUIElement], !children.isEmpty else {
                if !isKnownMenuBarApp {
                    negativeAXPIDs.insert(pid)
                }
                continue
            }

            let canonical = AllowedMenuBarAppsProvider.shared.canonicalApp(for: rawBundleID)
            let appName = canonical?.displayName ?? app.localizedName ?? rawBundleID
            let canonicalBundleID = canonical?.primaryBundleID ?? rawBundleID
            let icon = canonical?.appIcon ?? app.icon

            for child in children {
                guard let frame = axFrame(of: child), frame.width > 0 else { continue }
                let wid = bridge.windowID(for: child)
                var titleObj: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(child, kAXTitleAttribute as CFString, &titleObj)
                var descObj: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(child, kAXDescriptionAttribute as CFString, &descObj)
                let title = (titleObj as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? (descObj as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? ""

                // Compute unshifted distance from right edge of whichever display this AX item's Y band belongs to
                // (works for BOTH on-screen AND off-screen items pushed left by our 5000px spacer!)
                var unshiftedDistR: CGFloat?
                if let matchedScreen = allScreens.first(where: { abs(frame.origin.y - $0.cgTopY) <= 14 }) {
                    let isOffScreen = frame.maxX <= matchedScreen.frame.minX + 4
                    let spacerW = spacerWidthByDisplay.first(where: { abs($0.cgTopY - matchedScreen.cgTopY) <= 10 })?.width ?? fallbackSpacerWidth
                    let effectiveMidX = isOffScreen ? (frame.midX + spacerW) : frame.midX
                    let dist = matchedScreen.frame.maxX - effectiveMidX
                    if dist >= -20 && dist <= matchedScreen.frame.width + 60 {
                        unshiftedDistR = dist
                    }
                }

                if rawBundleID == "com.apple.controlcenter" {
                    let builtin = resolveBuiltInControlCenterItem(title: title)
                        ?? resolveBuiltInControlCenterItem(title: descObj as? String ?? "")
                    let ccName = builtin?.name ?? (!title.isEmpty ? title : "控制中心")
                    let ccIcon = builtin?.icon ?? icon
                    let resolved = ResolvedOwner(
                        pid: pid,
                        ownerName: ccName,
                        bundleID: "com.apple.controlcenter.\(title.isEmpty ? "item" : title)",
                        title: title,
                        appIcon: ccIcon
                    )
                    candidates.append(AXOwnerCandidate(wid: wid, frame: frame, unshiftedDistFromRightMid: unshiftedDistR, owner: resolved))
                    continue
                }

                let resolved = ResolvedOwner(
                    pid: pid,
                    ownerName: appName,
                    bundleID: canonicalBundleID,
                    title: title,
                    appIcon: icon
                )
                candidates.append(AXOwnerCandidate(wid: wid, frame: frame, unshiftedDistFromRightMid: unshiftedDistR, owner: resolved))
                if let wid {
                    ownerCache[wid] = resolved
                }
            }
        }
        return candidates
    }

    private func resolveOwner(
        wid: CGWindowID,
        rect: CGRect,
        metaPID: pid_t,
        metaOwner: String,
        rawTitle: String,
        axMap: [AXOwnerCandidate],
        prefEntries: [AllowedMenuBarAppsProvider.StatusItemPrefEntry],
        runningBundleIDs: Set<String>,
        distFromRightMin: CGFloat,
        distFromRightMax: CGFloat,
        distFromRightMid: CGFloat,
        usedPrefKeys: inout Set<String>
    ) -> ResolvedOwner {
        // Tier 1a: Exact AX windowID match
        if let hit = axMap.first(where: { $0.wid == wid && !$0.owner.bundleID.hasPrefix("com.apple.controlcenter") })
            ?? axMap.first(where: { $0.wid == wid }) {
            let finalTitle = !rawTitle.isEmpty ? rawTitle : hit.owner.title
            let resolved = ResolvedOwner(
                pid: hit.owner.pid,
                ownerName: hit.owner.ownerName,
                bundleID: hit.owner.bundleID,
                title: finalTitle,
                appIcon: hit.owner.appIcon
            )
            ownerCache[wid] = resolved
            return resolved
        }

        // Tier 1b: AX center/X overlap match on same screen
        if let hit = axMap
            .filter({
                !$0.owner.bundleID.hasPrefix("com.apple.controlcenter") &&
                abs($0.frame.origin.y - rect.origin.y) <= 14.0 &&
                $0.frame.midX >= rect.minX - 6.0 &&
                $0.frame.midX <= rect.maxX + 6.0
            })
            .min(by: { abs($0.frame.midX - rect.midX) < abs($1.frame.midX - rect.midX) }) {
            let finalTitle = !rawTitle.isEmpty ? rawTitle : hit.owner.title
            let resolved = ResolvedOwner(
                pid: hit.owner.pid,
                ownerName: hit.owner.ownerName,
                bundleID: hit.owner.bundleID,
                title: finalTitle,
                appIcon: hit.owner.appIcon
            )
            ownerCache[wid] = resolved
            return resolved
        }

        // Tier 1c: Multi-monitor & off-screen AX match via unshifted distance from right edge!
        if let hit = axMap
            .filter({
                guard !$0.owner.bundleID.hasPrefix("com.apple.controlcenter"),
                      let d = $0.unshiftedDistFromRightMid else { return false }
                return abs(d - distFromRightMid) <= 12.0
            })
            .min(by: { abs(($0.unshiftedDistFromRightMid ?? 0) - distFromRightMid) < abs(($1.unshiftedDistFromRightMid ?? 0) - distFromRightMid) }) {
            let finalTitle = !rawTitle.isEmpty ? rawTitle : hit.owner.title
            let resolved = ResolvedOwner(
                pid: hit.owner.pid,
                ownerName: hit.owner.ownerName,
                bundleID: hit.owner.bundleID,
                title: finalTitle,
                appIcon: hit.owner.appIcon
            )
            ownerCache[wid] = resolved
            return resolved
        }

        // Tier 2: Built-in macOS ControlCenter items
        if let builtin = resolveBuiltInControlCenterItem(title: rawTitle) {
            return ResolvedOwner(
                pid: metaPID,
                ownerName: builtin.name,
                bundleID: "com.apple.controlcenter.\(rawTitle)",
                title: rawTitle,
                appIcon: builtin.icon
            )
        }

        // Tier 3a: Unique custom windowTitle match
        if !rawTitle.isEmpty && !rawTitle.hasPrefix("Item-") {
            if let entry = prefEntries.first(where: { $0.itemKey == rawTitle }) {
                let resolved = ResolvedOwner(
                    pid: pidForBundleID(entry.bundleID) ?? pidForBundleID(entry.primaryBundleID) ?? metaPID,
                    ownerName: entry.displayName,
                    bundleID: entry.primaryBundleID,
                    title: rawTitle,
                    appIcon: entry.appIcon
                )
                ownerCache[wid] = resolved
                return resolved
            }
        }

        // Tier 3b: Preferred Position match among running apps
        let matchingPref = prefEntries
            .filter { entry in
                let uniqueKey = "\(entry.bundleID)::\(entry.itemKey)"
                guard !usedPrefKeys.contains(uniqueKey),
                      let prefPos = entry.preferredPosition else { return false }
                let isRunning = runningBundleIDs.contains(entry.bundleID) || runningBundleIDs.contains(entry.primaryBundleID)
                guard isRunning else { return false }
                let titleMatches = rawTitle.isEmpty || entry.itemKey == rawTitle
                guard titleMatches else { return false }
                let delta = min(abs(prefPos - distFromRightMin), abs(prefPos - distFromRightMax), abs(prefPos - distFromRightMid))
                return delta <= 28.0
            }
            .min { a, b in
                let da = min(abs((a.preferredPosition ?? 0) - distFromRightMin), abs((a.preferredPosition ?? 0) - distFromRightMax), abs((a.preferredPosition ?? 0) - distFromRightMid))
                let db = min(abs((b.preferredPosition ?? 0) - distFromRightMin), abs((b.preferredPosition ?? 0) - distFromRightMax), abs((b.preferredPosition ?? 0) - distFromRightMid))
                return da < db
            }

        if let entry = matchingPref {
            usedPrefKeys.insert("\(entry.bundleID)::\(entry.itemKey)")
            let resolved = ResolvedOwner(
                pid: pidForBundleID(entry.bundleID) ?? pidForBundleID(entry.primaryBundleID) ?? metaPID,
                ownerName: entry.displayName,
                bundleID: entry.primaryBundleID,
                title: rawTitle.isEmpty ? entry.itemKey : rawTitle,
                appIcon: entry.appIcon
            )
            ownerCache[wid] = resolved
            return resolved
        }

        // Tier 3c: ControlCenter AX match
        if let hit = axMap
            .filter({
                $0.owner.bundleID.hasPrefix("com.apple.controlcenter") &&
                ((abs($0.frame.origin.y - rect.origin.y) <= 14.0 && $0.frame.midX >= rect.minX - 6 && $0.frame.midX <= rect.maxX + 6)
                 || ($0.unshiftedDistFromRightMid != nil && abs(($0.unshiftedDistFromRightMid ?? 0) - distFromRightMid) <= 12.0))
            })
            .min(by: { abs($0.frame.midX - rect.midX) < abs($1.frame.midX - rect.midX) }) {
            return hit.owner
        }

        if let cached = ownerCache[wid] {
            return cached
        }

        if metaPID > 0, let app = NSRunningApplication(processIdentifier: metaPID) {
            let bid = app.bundleIdentifier ?? ""
            let isCC = (bid == "com.apple.controlcenter")
            let displayName: String
            if isCC && !rawTitle.isEmpty && !rawTitle.hasPrefix("Item-") {
                displayName = rawTitle
            } else if isCC {
                displayName = "系统/第三方菜单栏项 #\(wid)"
            } else {
                let canonical = AllowedMenuBarAppsProvider.shared.canonicalApp(for: bid)
                displayName = canonical?.displayName ?? app.localizedName ?? metaOwner
            }
            let resolved = ResolvedOwner(
                pid: metaPID,
                ownerName: displayName,
                bundleID: bid,
                title: rawTitle,
                appIcon: isCC ? NSImage(systemSymbolName: "menubar.rectangle", accessibilityDescription: nil) : app.icon
            )
            if !isCC {
                ownerCache[wid] = resolved
            }
            return resolved
        }

        return ResolvedOwner(
            pid: metaPID,
            ownerName: metaOwner.isEmpty ? "菜单栏图标 #\(wid)" : metaOwner,
            bundleID: "",
            title: rawTitle,
            appIcon: nil
        )
    }

    private func resolveBuiltInControlCenterItem(title: String) -> (name: String, icon: NSImage)? {
        let lower = title.lowercased()
        let map: [(match: String, name: String, symbol: String)] = [
            ("clock", "时钟", "clock.fill"),
            ("时钟", "时钟", "clock.fill"),
            ("bentobox", "控制中心", "switch.2"),
            ("控制中心", "控制中心", "switch.2"),
            ("battery", "电池", "battery.100"),
            ("电池", "电池", "battery.100"),
            ("wifi", "Wi-Fi", "wifi"),
            ("wi-fi", "Wi-Fi", "wifi"),
            ("bluetooth", "蓝牙", "antenna.radiowaves.left.and.right"),
            ("蓝牙", "蓝牙", "antenna.radiowaves.left.and.right"),
            ("audiovideomodule", "声音", "speaker.wave.2.fill"),
            ("sound", "声音", "speaker.wave.2.fill"),
            ("声音", "声音", "speaker.wave.2.fill"),
            ("nowplaying", "播放中", "play.circle.fill"),
            ("focusmodes", "专注模式", "moon.fill"),
            ("专注", "专注模式", "moon.fill"),
            ("stagemanager", "台前调度", "squares.leading.rectangle"),
            ("screenmirroring", "屏幕镜像", "rectangle.on.rectangle"),
            ("airdrop", "隔空投送", "airplayaudio"),
            ("display", "显示器", "sun.max.fill"),
            ("accessibilityshortcuts", "辅助功能", "accessibility"),
            ("spotlight", "聚焦搜索", "magnifyingglass"),
            ("siri", "Siri", "sparkles"),
            ("weather", "天气", "cloud.sun.fill"),
            ("天气", "天气", "cloud.sun.fill"),
            ("textinput", "输入法", "globe"),
            ("输入", "输入法", "globe")
        ]
        guard !lower.isEmpty else { return nil }
        for entry in map where lower.contains(entry.match) {
            let img = NSImage(systemSymbolName: entry.symbol, accessibilityDescription: entry.name)
                ?? NSImage(size: NSSize(width: 18, height: 18))
            return (entry.name, img)
        }
        return nil
    }

    private func pidForBundleID(_ bundleID: String) -> pid_t? {
        NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID })?.processIdentifier
    }

    private func axFrame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &point)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }
}

extension NSScreen {
    static func screenWithMouse() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
    }

    var hasNotch: Bool {
        if #available(macOS 12.0, *) {
            return safeAreaInsets.top > 0
        }
        return false
    }

    var menuBarHeight: CGFloat {
        let diff = frame.maxY - visibleFrame.maxY
        return diff > 10 ? diff : NSStatusBar.system.thickness
    }
}
