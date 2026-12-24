import Cocoa
import CoreGraphics
import ApplicationServices

/// High-performance, incremental menu bar status item scanner.
/// - Queries ONLY the ~22 menu bar window descriptions via `CGWindowListCreateDescriptionFromArray` (never enumerates all ~1,500 system windows).
/// - Skips expensive cross-process `AXExtrasMenuBar` Mach IPC completely whenever all active menu bar windowIDs are already resolved in `ownerCache` (< 0.3ms fast path!).
/// - Handles MacBook Notch geometry, wide status items (e.g. QQMusic 153px), normalized 5000px-shifted Preferred Positions, and multi-monitor displays.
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
        let isAuthoritative: Bool
    }

    private struct ScreenGeometry {
        let frame: CGRect
        let menuBarHeight: CGFloat
        let cgTopY: CGFloat
        let notchRightX: CGFloat?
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

    // Cached visible status items leftmost X per screen X key (for zero-IPC blankMenuBarInterval)
    private var cachedRightStartByScreenX: [Int: CGFloat] = [:]
    private let rightStartLock = NSLock()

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
            let pid = app.processIdentifier
            let bid = app.bundleIdentifier
            scanQueue.async {
                self.negativeAXPIDs.remove(pid)
                if let bid {
                    self.ownerCache = self.ownerCache.filter { $0.value.bundleID != bid }
                }
            }
        }
    }

    /// Clears owner & negative-PID caches (call on manual user Refresh).
    func resetCaches() {
        scanQueue.async {
            self.negativeAXPIDs.removeAll()
            self.ownerCache.removeAll()
        }
    }

    private static func snapshotScreenGeometries(preferred screen: NSScreen? = nil) -> (target: ScreenGeometry, allScreens: [ScreenGeometry], primaryHeight: CGFloat)? {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return nil }
        let primaryH = primary.frame.height
        let chosen = screen ?? NSScreen.screenWithMouse() ?? NSScreen.main ?? primary

        func makeGeom(_ s: NSScreen) -> ScreenGeometry {
            var notchRight: CGFloat? = nil
            if s.hasNotch, let auxRight = s.auxiliaryTopRightArea, auxRight.width > 0 {
                notchRight = auxRight.minX
            }
            return ScreenGeometry(
                frame: s.frame,
                menuBarHeight: s.menuBarHeight,
                cgTopY: primaryH - s.frame.maxY,
                notchRightX: notchRight
            )
        }

        return (makeGeom(chosen), screens.map(makeGeom), primaryH)
    }

    /// Triggers an asynchronous, coalesced menu bar scan without blocking the main thread.
    func scanAsync(for screen: NSScreen? = nil, forceReloadApps: Bool = false, completion: (([MenuBarItemInfo]) -> Void)? = nil) {
        let enqueue: ((target: ScreenGeometry, allScreens: [ScreenGeometry], primaryHeight: CGFloat)?) -> Void = { ctx in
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
            enqueue(Self.snapshotScreenGeometries(preferred: screen))
        } else {
            DispatchQueue.main.async {
                enqueue(Self.snapshotScreenGeometries(preferred: screen))
            }
        }
    }

    /// Synchronous helper strictly for background callers (like MenuBarClicker or CLI diagnostics).
    func scanSyncOnBackground(for screenFrame: CGRect? = nil, forceReloadApps: Bool = false) -> (items: [MenuBarItemInfo], dividerRect: CGRect?, spacerRect: CGRect?) {
        var snap: (target: ScreenGeometry, allScreens: [ScreenGeometry], primaryHeight: CGFloat)?
        let capture = {
            let match = screenFrame.flatMap { sf in NSScreen.screens.first(where: { $0.frame == sf }) }
            snap = Self.snapshotScreenGeometries(preferred: match)
        }
        if Thread.isMainThread { capture() } else { DispatchQueue.main.sync(execute: capture) }
        guard let snap else { return ([], nil, nil) }
        return performScanWork(ctx: snap, forceReloadApps: forceReloadApps)
    }

    private func runScanLoop(initialCtx: (target: ScreenGeometry, allScreens: [ScreenGeometry], primaryHeight: CGFloat)) {
        stateLock.lock()
        let force = pendingScanForce
        pendingScanForce = false
        let callbacks = pendingCompletions
        pendingCompletions.removeAll()
        stateLock.unlock()

        let result = performScanWork(ctx: initialCtx, forceReloadApps: force)

        // Update zero-IPC right-start cache for blankMenuBarInterval
        var leftmostX = initialCtx.target.frame.maxX - 180
        if let div = result.dividerRect {
            leftmostX = min(leftmostX, div.minX)
        }
        for item in result.items where !item.isAggregatedHidden && item.isOnScreen {
            if item.frame.minX >= initialCtx.target.frame.minX {
                leftmostX = min(leftmostX, item.frame.minX)
            }
        }
        rightStartLock.lock()
        cachedRightStartByScreenX[Int(initialCtx.target.frame.minX)] = leftmostX
        rightStartLock.unlock()

        DispatchQueue.main.async {
            if let mainRect = result.dividerRect {
                self.lastMainStatusItemCGRect = mainRect
            }
            // Auto-repair spacer drift gap if any item slipped between spacer and WLP icon
            if let sp = result.spacerRect, let main = result.dividerRect,
               !MenuBarHider.shared.isTemporarilyRevealed,
               abs(main.minX - sp.maxX) > 3.5 {
                MenuBarHider.shared.repairDriftGapIfNeeded()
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

        runScanLoop(initialCtx: initialCtx)
    }

    private func publishItemsIfChanged(_ items: [MenuBarItemInfo]) {
        let aggregated = items
            .filter { $0.isAggregatedHidden && !$0.isForeverHidden }
            .sorted { a, b in
                if abs(a.frame.minX - b.frame.minX) > 1.0 {
                    return a.frame.minX < b.frame.minX
                }
                return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
            }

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
        ctx: (target: ScreenGeometry, allScreens: [ScreenGeometry], primaryHeight: CGFloat),
        forceReloadApps: Bool
    ) -> (items: [MenuBarItemInfo], dividerRect: CGRect?, spacerRect: CGRect?) {
        AllowedMenuBarAppsProvider.shared.reload(force: forceReloadApps)

        // On macOS 27+, MenuBarAgent composites all status items into a single unified host window,
        // so CGSGetProcessMenuBarWindowList no longer returns per-item windows. Use concurrent AXExtrasMenuBar discovery!
        if MacOS27MenuBarBackend.isMacOS27OrNewer {
            return performMacOS27AXScanWork(ctx: ctx)
        }

        let target = ctx.target
        let screenCGMinX = target.frame.minX
        let screenCGMaxX = target.frame.maxX
        let screenCGTopY = target.cgTopY
        let menuBarBandTolerance: CGFloat = 8.0

        let bridge = SkyLightBridge.shared
        let orderedWIDs = bridge.processMenuBarWindowList()
        // Query ONLY the ~22 menu bar window descriptions instead of all ~1,500 windows in macOS!
        let cgMetaByWID = bridge.windowDescriptions(for: orderedWIDs)

        // Prune stale ownerCache entries for closed windows so memory never grows
        let activeWIDSet = Set(orderedWIDs)
        if ownerCache.count > activeWIDSet.count + 16 {
            ownerCache = ownerCache.filter { activeWIDSet.contains($0.key) }
        }

        var screenSpacerWID: CGWindowID?
        var screenSpacerRect: CGRect?
        var screenMainWID: CGWindowID?
        var screenMainRect: CGRect?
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

            // Detect hidden spacer on ALL displays (ignore Window Server's full-screen Menubar background)
            let isMenubarBg = (title == "Menubar" || title == "System Status Item Clone")
                || (abs(rect.origin.x - screenCGMinX) <= 2.0 && abs(rect.width - target.frame.width) <= 20.0)
            if !isMenubarBg && (title == MenuBarHider.spacerAutosaveName || rect.width >= MenuBarHider.spacerMinDetectWidth) {
                spacerWidthByDisplay.append((rect.origin.y, rect.width))
                if abs(rect.origin.y - screenCGTopY) <= menuBarBandTolerance {
                    screenSpacerWID = wid
                    screenSpacerRect = rect
                }
                continue
            }

            if abs(rect.origin.y - screenCGTopY) > menuBarBandTolerance {
                continue
            }

            if isMenubarBg {
                continue
            }

            if title == MenuBarHider.mainAutosaveName {
                screenMainWID = wid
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

        // Runtime safety net: if CGS window list returned zero individual items on a newer OS,
        // fall back automatically to concurrent AXExtrasMenuBar discovery.
        if screenRawWindows.isEmpty && (PermissionManager.shared.fastHasAccessibility || AXIsProcessTrusted()) {
            return performMacOS27AXScanWork(ctx: ctx)
        }

        // Identify WLPMenuBarStatusItem on this screen:
        // Priority 0: Exact cached main CGWindowID
        if screenMainRect == nil, let knownMain = MenuBarHider.shared.knownMainWindowID,
           let idx = screenRawWindows.firstIndex(where: { $0.wid == knownMain }) {
            screenMainWID = screenRawWindows[idx].wid
            screenMainRect = screenRawWindows[idx].rect
            screenRawWindows.remove(at: idx)
        }
        // Priority 1: Immediately to the right of our 5000px spacer (0px gap invariant!)
        // Priority 2: Match saved Preferred Position of WLPMenuBarStatusItem among on-screen items
        if screenMainRect == nil, let sp = screenSpacerRect, sp.maxX >= screenCGMinX {
            if let idx = screenRawWindows.firstIndex(where: { abs($0.rect.minX - sp.maxX) <= 3.5 && $0.rect.width >= 18 && $0.rect.width <= 44 }) {
                screenMainWID = screenRawWindows[idx].wid
                screenMainRect = screenRawWindows[idx].rect
                screenRawWindows.remove(at: idx)
            }
        }
        let mainPos = UserDefaults.standard.integer(forKey: "NSStatusItem Preferred Position \(MenuBarHider.mainAutosaveName)")
        if screenMainRect == nil, mainPos > 0, mainPos < 3500 {
            let expectedMaxX = screenCGMaxX - CGFloat(mainPos)
            if let bestIdx = screenRawWindows.indices
                .filter({
                    let r = screenRawWindows[$0].rect
                    return r.minX >= screenCGMinX - 2 && r.width >= 18 && r.width <= 44 && abs(r.maxX - expectedMaxX) <= 18.0
                })
                .min(by: {
                    abs(screenRawWindows[$0].rect.maxX - expectedMaxX) < abs(screenRawWindows[$1].rect.maxX - expectedMaxX)
                }) {
                screenMainWID = screenRawWindows[bestIdx].wid
                screenMainRect = screenRawWindows[bestIdx].rect
                screenRawWindows.remove(at: bestIdx)
            }
        }

        MenuBarHider.shared.updateResolvedWindowIDs(main: screenMainWID, spacer: screenSpacerWID)

        // FAST PATH: Only perform cross-process AXExtrasMenuBar Mach IPC if forceReloadApps is true
        // OR if there is at least one uncached windowID not yet authoritatively resolved in ownerCache!
        let hasUnresolvedWindow = forceReloadApps || screenRawWindows.contains { raw in
            if let cached = ownerCache[raw.wid], cached.isAuthoritative {
                return false
            }
            if resolveBuiltInControlCenterItem(title: raw.title) != nil {
                return false
            }
            return true
        }

        let defaultSpacerWidth = screenSpacerRect?.width ?? spacerWidthByDisplay.first?.width ?? 0
        let axMap: [AXOwnerCandidate]
        if hasUnresolvedWindow {
            axMap = collectAXMenuBarOwners(
                allScreens: ctx.allScreens,
                spacerWidthByDisplay: spacerWidthByDisplay,
                fallbackSpacerWidth: defaultSpacerWidth
            )
        } else {
            axMap = []
        }

        // Divider X: anything left of WLPMenuBarStatusItem (or pushed off-screen by spacer) is aggregated!
        let dividerX: CGFloat
        if let mainRect = screenMainRect {
            dividerX = mainRect.minX
        } else if let spacerRect = screenSpacerRect {
            dividerX = spacerRect.maxX
        } else {
            dividerX = screenCGMinX
        }

        let spacerShift = screenSpacerRect?.width ?? 0
        let foreverSet = AppSettings.shared.foreverHiddenIDs
        let prefEntries = AllowedMenuBarAppsProvider.shared.statusItemPrefEntries
        let runningBundleIDs = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier })

        var usedPrefKeys = Set<String>()
        var items: [MenuBarItemInfo] = []
        items.reserveCapacity(screenRawWindows.count)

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

            let titlePart = resolved.title.isEmpty ? "Item-0" : resolved.title
            let ownerPart = resolved.bundleID.isEmpty ? resolved.ownerName : resolved.bundleID
            let stableID = "\(titlePart) >>> \(ownerPart)"
            let isForever = foreverSet.contains(stableID) || foreverSet.contains(resolved.bundleID)

            items.append(MenuBarItemInfo(
                windowID: raw.wid,
                ownerPID: resolved.pid,
                ownerName: resolved.ownerName,
                bundleIdentifier: resolved.bundleID,
                windowTitle: resolved.title,
                frame: raw.rect,
                isOnScreen: isOnScreen,
                isAggregatedHidden: isLeftOfDivider,
                isForeverHidden: isForever,
                capturedImage: MenuBarCapturer.shared.cachedImage(for: raw.wid),
                appIcon: resolved.appIcon
            ))
        }

        return (items, screenMainRect, screenSpacerRect)
    }

    // MARK: - macOS 27+ Native AXExtrasMenuBar + MenuBarAgent Scanner

    private func performMacOS27AXScanWork(
        ctx: (target: ScreenGeometry, allScreens: [ScreenGeometry], primaryHeight: CGFloat)
    ) -> (items: [MenuBarItemInfo], dividerRect: CGRect?, spacerRect: CGRect?) {
        let backend = MacOS27MenuBarBackend.shared
        let liveAX = backend.scanLiveAXItems(excludePID: myPID)
        let settings = AppSettings.shared
        let foreverSet = settings.foreverHiddenIDs
        let isTemporarilyRevealed = MenuBarHider.shared.isTemporarilyRevealed
        let recorded = backend.recordedDisallowed
        let trackedStates = backend.readAllowedStates()
        let tempAllowed = backend.currentTemporarilyAllowedBundleIDs

        /// On macOS 27+, hiding an app via `trackedApplications[id].isAllowed = false` stops MenuBarAgent
        /// from drawing its icon, BUT many native AppKit/Qt apps (e.g. 千问, 腾讯会议) STILL keep their
        /// NSStatusItem node in their own process's `AXExtrasMenuBar` tree with a non-zero frame!
        /// Therefore we MUST cross-check `recorded`, `trackedStates`, and `AppSettings` rather than blindly
        /// treating every AX node as visible.
        func isConcealedOnMacOS27(
            canonicalID: String,
            rawID: String,
            aliases: [String],
            frame: CGRect?,
            isSystemItem: Bool
        ) -> Bool {
            guard !isSystemItem else { return false }
            if isTemporarilyRevealed { return false }

            let allIDs = Set([canonicalID, rawID] + aliases + backend.containingBundleIDs(of: rawID))
            if !allIDs.isDisjoint(with: tempAllowed) {
                return false
            }
            if !allIDs.isDisjoint(with: recorded) {
                return true
            }
            for id in allIDs {
                if trackedStates[id] == false {
                    return true
                }
            }
            if let frame, frame.maxX <= ctx.target.frame.minX + 2 {
                return true
            }
            // Fallback: if user set .aggregated/.foreverHidden and MenuBarAgent does not report it explicitly allowed
            let savedMode = settings.savedLayoutMode(for: canonicalID) ?? settings.savedLayoutMode(for: rawID)
            if savedMode == .aggregated || savedMode == .foreverHidden {
                let explicitlyAllowed = allIDs.contains { trackedStates[$0] == true }
                if !explicitlyAllowed {
                    return true
                }
            }
            return false
        }

        var items: [MenuBarItemInfo] = []
        items.reserveCapacity(liveAX.count + 16)
        var seenVisibleOrHiddenBundleIDs = Set<String>()
        var emittedHiddenBundleIDs = Set<String>()

        for axItem in liveAX {
            if axItem.canonicalBundleID == Bundle.main.bundleIdentifier { continue }
            let canonicalApp = AllowedMenuBarAppsProvider.shared.canonicalApp(for: axItem.canonicalBundleID)
                ?? AllowedMenuBarAppsProvider.shared.canonicalApp(for: axItem.rawBundleID)
            let aliases = canonicalApp?.menuItemBundleIDs ?? []

            let isHidden = isConcealedOnMacOS27(
                canonicalID: axItem.canonicalBundleID,
                rawID: axItem.rawBundleID,
                aliases: aliases,
                frame: axItem.frame,
                isSystemItem: axItem.isSystemItem
            )

            seenVisibleOrHiddenBundleIDs.insert(axItem.canonicalBundleID)
            seenVisibleOrHiddenBundleIDs.insert(axItem.rawBundleID)
            aliases.forEach { seenVisibleOrHiddenBundleIDs.insert($0) }

            // Deduplicate: when an app is hidden/aggregated on macOS 27, emit at most 1 clean tile per app
            if isHidden {
                if emittedHiddenBundleIDs.contains(axItem.canonicalBundleID) { continue }
                emittedHiddenBundleIDs.insert(axItem.canonicalBundleID)
            }

            // ONLY snapshot top menu bar pixels while the icon is genuinely visible on-screen!
            if !isHidden && !axItem.isSystemItem
                && axItem.frame.width > 1 && axItem.frame.height > 1
                && axItem.frame.minX >= ctx.target.frame.minX - 2
                && axItem.frame.maxX <= ctx.target.frame.maxX + 2 {
                MenuBarCapturer.shared.captureVisibleScreenSlice(
                    rect: axItem.frame,
                    bundleID: axItem.canonicalBundleID,
                    windowID: axItem.windowID
                )
            }

            let titlePart = axItem.title.isEmpty ? "Item-0" : axItem.title
            let ownerPart = axItem.canonicalBundleID.isEmpty ? axItem.ownerName : axItem.canonicalBundleID
            let stableID = "\(titlePart) >>> \(ownerPart)"
            let savedMode = settings.savedLayoutMode(for: axItem.canonicalBundleID)
            let isForever = (savedMode == .foreverHidden)
                || foreverSet.contains(stableID)
                || foreverSet.contains(axItem.canonicalBundleID)
            let captured = MenuBarCapturer.shared.cachedImage(forBundleID: axItem.canonicalBundleID)
                ?? MenuBarCapturer.shared.cachedImage(for: axItem.windowID)

            items.append(MenuBarItemInfo(
                windowID: axItem.windowID,
                ownerPID: axItem.pid,
                ownerName: axItem.ownerName,
                bundleIdentifier: axItem.canonicalBundleID,
                windowTitle: axItem.title,
                frame: isHidden
                    ? CGRect(x: ctx.target.frame.minX - 60, y: ctx.target.cgTopY, width: 26, height: ctx.target.menuBarHeight)
                    : axItem.frame,
                isOnScreen: !isHidden,
                isAggregatedHidden: isHidden,
                isForeverHidden: isForever,
                capturedImage: captured,
                appIcon: axItem.appIcon
            ))
        }

        // Synthesize running apps currently hidden via native `trackedApplications` (isAllowed = false)
        // whose processes removed/zeroed their AXExtrasMenuBar nodes when hidden.
        if !isTemporarilyRevealed {
            let allowedApps = AllowedMenuBarAppsProvider.shared.allowedApps
            let runningApps = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
            let runningByBID: [String: NSRunningApplication] = Dictionary(
                runningApps.compactMap { app in
                    guard let bid = app.bundleIdentifier else { return nil }
                    return (bid, app)
                },
                uniquingKeysWith: { first, _ in first }
            )

            for app in allowedApps where app.isRunning && !app.isSystemItem {
                if seenVisibleOrHiddenBundleIDs.contains(app.primaryBundleID) { continue }
                let isHidden = isConcealedOnMacOS27(
                    canonicalID: app.primaryBundleID,
                    rawID: app.primaryBundleID,
                    aliases: app.menuItemBundleIDs,
                    frame: nil,
                    isSystemItem: false
                )
                let savedMode = settings.savedLayoutMode(for: app.primaryBundleID)
                guard isHidden || savedMode == .aggregated || savedMode == .foreverHidden else { continue }
                if !app.allBundleIDs.isDisjoint(with: tempAllowed) { continue }

                seenVisibleOrHiddenBundleIDs.insert(app.primaryBundleID)
                emittedHiddenBundleIDs.insert(app.primaryBundleID)

                let pid = runningByBID[app.primaryBundleID]?.processIdentifier
                    ?? app.menuItemBundleIDs.compactMap({ runningByBID[$0]?.processIdentifier }).first
                    ?? 0
                let isForever = (savedMode == .foreverHidden) || foreverSet.contains(app.primaryBundleID)
                let wid = MacOS27MenuBarBackend.syntheticWindowID(bundleID: app.primaryBundleID, index: 0)
                let cachedImg = MenuBarCapturer.shared.cachedImage(forBundleID: app.primaryBundleID)
                    ?? MenuBarCapturer.shared.cachedImage(for: wid)

                items.append(MenuBarItemInfo(
                    windowID: wid,
                    ownerPID: pid,
                    ownerName: app.displayName,
                    bundleIdentifier: app.primaryBundleID,
                    windowTitle: "Item-0",
                    frame: CGRect(x: ctx.target.frame.minX - 60, y: ctx.target.cgTopY, width: 26, height: ctx.target.menuBarHeight),
                    isOnScreen: false,
                    isAggregatedHidden: true,
                    isForeverHidden: isForever,
                    capturedImage: cachedImg,
                    appIcon: app.appIcon
                ))
            }

            // Also cover any running app saved as .aggregated/.foreverHidden even if not in allowedApps
            for (bid, mode) in settings.itemLayoutModes where mode == .aggregated || mode == .foreverHidden {
                guard !bid.hasPrefix("com.apple."),
                      !seenVisibleOrHiddenBundleIDs.contains(bid),
                      !tempAllowed.contains(bid),
                      let running = runningByBID[bid] else { continue }
                seenVisibleOrHiddenBundleIDs.insert(bid)
                let wid = MacOS27MenuBarBackend.syntheticWindowID(bundleID: bid, index: 0)
                let cachedImg = MenuBarCapturer.shared.cachedImage(forBundleID: bid)
                items.append(MenuBarItemInfo(
                    windowID: wid,
                    ownerPID: running.processIdentifier,
                    ownerName: running.localizedName ?? bid,
                    bundleIdentifier: bid,
                    windowTitle: "Item-0",
                    frame: CGRect(x: ctx.target.frame.minX - 60, y: ctx.target.cgTopY, width: 26, height: ctx.target.menuBarHeight),
                    isOnScreen: false,
                    isAggregatedHidden: true,
                    isForeverHidden: mode == .foreverHidden,
                    capturedImage: cachedImg,
                    appIcon: running.icon
                ))
            }
        }

        // Resolve WLP's own divider rect if available
        var mainRect: CGRect? = nil
        if let screenFrame = MenuBarHider.shared.mainStatusItemScreenFrame {
            mainRect = CGRect(
                x: screenFrame.origin.x,
                y: ctx.primaryHeight - screenFrame.maxY,
                width: screenFrame.width,
                height: screenFrame.height
            )
        }

        return (items, mainRect, nil)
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
        refreshFrontmostAppMenuWidthAsync()
        return screen.frame.minX + min(520, screen.frame.width * 0.35)
    }

    func refreshFrontmostAppMenuWidthAsync() {
        guard PermissionManager.shared.fastHasAccessibility else { return }
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return }
        let frontPID = frontApp.processIdentifier
        let screenFrames = NSScreen.screens.map { $0.frame }

        scanQueue.async {
            let appEl = AXUIElementCreateApplication(frontPID)
            AXUIElementSetMessagingTimeout(appEl, 0.10)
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
        rightStartLock.lock()
        let cached = cachedRightStartByScreenX[Int(screen.frame.minX)]
        rightStartLock.unlock()
        if let cached, cached > screen.frame.minX + 80 {
            return cached
        }
        return screen.frame.maxX - 240
    }

    // MARK: - Fast Filtered AX Scanner with Multi-Monitor Off-Screen Unshifting

    private struct AXOwnerCandidate {
        let wid: CGWindowID?
        let frame: CGRect
        let unshiftedDistFromRightMax: CGFloat?
        let unshiftedDistFromRightMid: CGFloat?
        let owner: ResolvedOwner
    }

    private func collectAXMenuBarOwners(
        allScreens: [ScreenGeometry],
        spacerWidthByDisplay: [(cgTopY: CGFloat, width: CGFloat)],
        fallbackSpacerWidth: CGFloat
    ) -> [AXOwnerCandidate] {
        guard PermissionManager.shared.fastHasAccessibility || AXIsProcessTrusted() else { return [] }
        var candidates: [AXOwnerCandidate] = []
        let bridge = SkyLightBridge.shared

        let allowedBundleSet = Set(AllowedMenuBarAppsProvider.shared.allowedApps.flatMap { $0.allBundleIDs })

        for app in NSWorkspace.shared.runningApplications {
            guard !app.isTerminated else { continue }
            let pid = app.processIdentifier
            if pid == myPID { continue }
            if negativeAXPIDs.contains(pid) { continue }

            let rawBundleID = app.bundleIdentifier ?? ""
            let isKnownMenuBarApp = allowedBundleSet.contains(rawBundleID) || knownSystemMenuAgents.contains(rawBundleID)
            if !isKnownMenuBarApp && app.activationPolicy == .prohibited {
                negativeAXPIDs.insert(pid)
                continue
            }

            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.10)
            var extrasObj: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(appEl, "AXExtrasMenuBar" as CFString, &extrasObj)
            guard err == .success, let extrasEl = extrasObj else {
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

                var unshiftedDistRMax: CGFloat?
                var unshiftedDistRMid: CGFloat?
                if let matchedScreen = allScreens.first(where: { abs(frame.origin.y - $0.cgTopY) <= 14 }) {
                    let isOffScreen = frame.maxX <= matchedScreen.frame.minX + 4
                    let spacerW = spacerWidthByDisplay.first(where: { abs($0.cgTopY - matchedScreen.cgTopY) <= 10 })?.width ?? fallbackSpacerWidth
                    let effMaxX = isOffScreen ? (frame.maxX + spacerW) : frame.maxX
                    let effMidX = isOffScreen ? (frame.midX + spacerW) : frame.midX
                    let distMax = matchedScreen.frame.maxX - effMaxX
                    let distMid = matchedScreen.frame.maxX - effMidX
                    if distMid >= -40 && distMid <= matchedScreen.frame.width + 120 {
                        unshiftedDistRMax = distMax
                        unshiftedDistRMid = distMid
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
                        appIcon: ccIcon,
                        isAuthoritative: builtin != nil
                    )
                    candidates.append(AXOwnerCandidate(
                        wid: wid,
                        frame: frame,
                        unshiftedDistFromRightMax: unshiftedDistRMax,
                        unshiftedDistFromRightMid: unshiftedDistRMid,
                        owner: resolved
                    ))
                    continue
                }

                let resolved = ResolvedOwner(
                    pid: pid,
                    ownerName: appName,
                    bundleID: canonicalBundleID,
                    title: title,
                    appIcon: icon,
                    isAuthoritative: true
                )
                candidates.append(AXOwnerCandidate(
                    wid: wid,
                    frame: frame,
                    unshiftedDistFromRightMax: unshiftedDistRMax,
                    unshiftedDistFromRightMid: unshiftedDistRMid,
                    owner: resolved
                ))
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
        // Tier 0: Instant authoritative cache hit (< 10ns!)
        if axMap.isEmpty, let cached = ownerCache[wid], cached.isAuthoritative {
            return cached
        }

        // Tier 1a: Exact AX windowID match
        if let hit = axMap.first(where: { $0.wid == wid && !$0.owner.bundleID.hasPrefix("com.apple.controlcenter") })
            ?? axMap.first(where: { $0.wid == wid }) {
            let finalTitle = !rawTitle.isEmpty ? rawTitle : hit.owner.title
            let resolved = ResolvedOwner(
                pid: hit.owner.pid,
                ownerName: hit.owner.ownerName,
                bundleID: hit.owner.bundleID,
                title: finalTitle,
                appIcon: hit.owner.appIcon,
                isAuthoritative: hit.owner.isAuthoritative
            )
            ownerCache[wid] = resolved
            return resolved
        }

        // Tier 1b: AX X-interval overlap on same screen (handles wide items like QQMusic 153px!)
        if let hit = axMap
            .filter({
                !$0.owner.bundleID.hasPrefix("com.apple.controlcenter") &&
                abs($0.frame.origin.y - rect.origin.y) <= 14.0 &&
                max($0.frame.minX, rect.minX) <= min($0.frame.maxX, rect.maxX) + 6.0 &&
                abs($0.frame.width - rect.width) <= max(16.0, rect.width * 0.25)
            })
            .min(by: { abs($0.frame.midX - rect.midX) < abs($1.frame.midX - rect.midX) }) {
            let finalTitle = !rawTitle.isEmpty ? rawTitle : hit.owner.title
            let resolved = ResolvedOwner(
                pid: hit.owner.pid,
                ownerName: hit.owner.ownerName,
                bundleID: hit.owner.bundleID,
                title: finalTitle,
                appIcon: hit.owner.appIcon,
                isAuthoritative: true
            )
            ownerCache[wid] = resolved
            return resolved
        }

        // Tier 1c: Multi-monitor & off-screen AX match via unshifted right-edge or center distance
        if let hit = axMap
            .filter({
                guard !$0.owner.bundleID.hasPrefix("com.apple.controlcenter") else { return false }
                let dMax = $0.unshiftedDistFromRightMax.map { abs($0 - distFromRightMax) } ?? 999
                let dMid = $0.unshiftedDistFromRightMid.map { abs($0 - distFromRightMid) } ?? 999
                return min(dMax, dMid) <= 14.0
            })
            .min(by: {
                let aD = min($0.unshiftedDistFromRightMax.map { abs($0 - distFromRightMax) } ?? 999,
                             $0.unshiftedDistFromRightMid.map { abs($0 - distFromRightMid) } ?? 999)
                let bD = min($1.unshiftedDistFromRightMax.map { abs($0 - distFromRightMax) } ?? 999,
                             $1.unshiftedDistFromRightMid.map { abs($0 - distFromRightMid) } ?? 999)
                return aD < bD
            }) {
            let finalTitle = !rawTitle.isEmpty ? rawTitle : hit.owner.title
            let resolved = ResolvedOwner(
                pid: hit.owner.pid,
                ownerName: hit.owner.ownerName,
                bundleID: hit.owner.bundleID,
                title: finalTitle,
                appIcon: hit.owner.appIcon,
                isAuthoritative: true
            )
            ownerCache[wid] = resolved
            return resolved
        }

        // Tier 2: Built-in macOS ControlCenter items
        if let builtin = resolveBuiltInControlCenterItem(title: rawTitle) {
            let resolved = ResolvedOwner(
                pid: metaPID,
                ownerName: builtin.name,
                bundleID: "com.apple.controlcenter.\(rawTitle)",
                title: rawTitle,
                appIcon: builtin.icon,
                isAuthoritative: true
            )
            ownerCache[wid] = resolved
            return resolved
        }

        // Tier 3a: Unique custom windowTitle match
        if !rawTitle.isEmpty && !rawTitle.hasPrefix("Item-") {
            if let entry = prefEntries.first(where: { $0.itemKey == rawTitle }) {
                let resolved = ResolvedOwner(
                    pid: pidForBundleID(entry.bundleID) ?? pidForBundleID(entry.primaryBundleID) ?? metaPID,
                    ownerName: entry.displayName,
                    bundleID: entry.primaryBundleID,
                    title: rawTitle,
                    appIcon: entry.appIcon,
                    isAuthoritative: true
                )
                ownerCache[wid] = resolved
                return resolved
            }
        }

        // Tier 3b: Normalized Preferred Position match among running apps (AppKit saves distance from right edge to item.maxX!)
        let matchingPref = prefEntries
            .filter { entry in
                let uniqueKey = "\(entry.bundleID)::\(entry.itemKey)"
                guard !usedPrefKeys.contains(uniqueKey),
                      let prefPos = entry.preferredPosition else { return false }
                let isRunning = runningBundleIDs.contains(entry.bundleID) || runningBundleIDs.contains(entry.primaryBundleID)
                guard isRunning else { return false }
                let titleMatches = rawTitle.isEmpty || entry.itemKey == rawTitle
                guard titleMatches else { return false }
                let delta = min(abs(prefPos - distFromRightMax), abs(prefPos - distFromRightMid), abs(prefPos - distFromRightMin))
                return delta <= 28.0
            }
            .min { a, b in
                let da = min(abs((a.preferredPosition ?? 0) - distFromRightMax), abs((a.preferredPosition ?? 0) - distFromRightMid))
                let db = min(abs((b.preferredPosition ?? 0) - distFromRightMax), abs((b.preferredPosition ?? 0) - distFromRightMid))
                return da < db
            }

        if let entry = matchingPref {
            usedPrefKeys.insert("\(entry.bundleID)::\(entry.itemKey)")
            let resolved = ResolvedOwner(
                pid: pidForBundleID(entry.bundleID) ?? pidForBundleID(entry.primaryBundleID) ?? metaPID,
                ownerName: entry.displayName,
                bundleID: entry.primaryBundleID,
                title: rawTitle.isEmpty ? entry.itemKey : rawTitle,
                appIcon: entry.appIcon,
                isAuthoritative: true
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
            ownerCache[wid] = hit.owner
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
                appIcon: isCC ? NSImage(systemSymbolName: "menubar.rectangle", accessibilityDescription: nil) : app.icon,
                isAuthoritative: !isCC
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
            appIcon: nil,
            isAuthoritative: false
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

    var notchRightEdgeX: CGFloat? {
        if #available(macOS 12.0, *), hasNotch, let auxRight = auxiliaryTopRightArea, auxRight.width > 0 {
            return auxRight.minX
        }
        return nil
    }

    var menuBarHeight: CGFloat {
        let diff = frame.maxY - visibleFrame.maxY
        return diff > 10 ? diff : NSStatusBar.system.thickness
    }
}
