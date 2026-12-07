import Cocoa
import CoreGraphics
import ApplicationServices

/// Discovers all system menu bar status items on the active screen, resolves real app identity
/// on macOS 26 (where ControlCenter hosts third-party status item windows), and classifies items into
/// Always Visible vs. Aggregated (Hidden) vs. Forever Hidden.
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

    private var ownerCache: [CGWindowID: ResolvedOwner] = [:]
    private let myPID = ProcessInfo.processInfo.processIdentifier

    private init() {}

    @discardableResult
    func scan(for screen: NSScreen? = nil) -> [MenuBarItemInfo] {
        AllowedMenuBarAppsProvider.shared.reload()

        let targetScreen = screen ?? NSScreen.screenWithMouse() ?? NSScreen.main ?? NSScreen.screens.first
        guard let targetScreen, let primaryScreen = NSScreen.screens.first else {
            return []
        }

        let primaryHeight = primaryScreen.frame.height
        let screenCGMinX = targetScreen.frame.minX
        let screenCGMaxX = targetScreen.frame.maxX
        let screenCGTopY = primaryHeight - targetScreen.frame.maxY
        let menuBarBandTolerance: CGFloat = 8.0

        let axMap = collectAXMenuBarOwners(primaryHeight: primaryHeight)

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

        let mainWID = MenuBarHider.shared.mainStatusItemWindowID
        let spacerWID = MenuBarHider.shared.spacerWindowID
        let mainCGFrame = MenuBarHider.shared.mainStatusItemCGFrame

        var screenSpacerRect: CGRect?
        var screenMainRect: CGRect?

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

            if abs(rect.origin.y - screenCGTopY) > menuBarBandTolerance {
                continue
            }

            let meta = cgMetaByWID[wid] ?? [:]
            let cgName = (meta[kCGWindowName as String] as? String) ?? ""
            let cgsTitle = bridge.windowTitle(for: wid) ?? ""
            let title = !cgsTitle.isEmpty ? cgsTitle : cgName

            if title == "Menubar" || title == "System Status Item Clone" {
                continue
            }
            if rect.width >= targetScreen.frame.width - 20 && rect.width < 4500 {
                continue
            }

            if wid == spacerWID || title == MenuBarHider.spacerAutosaveName || rect.width >= 4000 {
                screenSpacerRect = rect
                continue
            }

            if wid == mainWID || title == MenuBarHider.mainAutosaveName {
                screenMainRect = rect
                continue
            }
            if let mFrame = mainCGFrame,
               abs(rect.minX - mFrame.minX) < 5,
               abs(rect.width - mFrame.width) < 6,
               abs(rect.minY - mFrame.minY) < 8 {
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

        if let mainRect = screenMainRect {
            self.lastMainStatusItemCGRect = mainRect
        } else if let mFrame = mainCGFrame {
            self.lastMainStatusItemCGRect = mFrame
        }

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
            let finalItem = MenuBarItemInfo(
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
            )
            items.append(finalItem)
        }

        writeDiagnosticLog(targetScreen: targetScreen, axCount: axMap.count, items: items, axMap: axMap)

        let aggregated = items
            .filter { $0.isAggregatedHidden && !$0.isForeverHidden }
            .sorted { $0.frame.minX < $1.frame.minX }

        let visible = items
            .filter { !$0.isAggregatedHidden }
            .sorted { $0.frame.minX < $1.frame.minX }

        DispatchQueue.main.async {
            self.allItems = items
            self.aggregatedItems = aggregated
            self.visibleItems = visible
            NotificationCenter.default.post(name: .wlpItemsDidRefresh, object: nil)
        }

        return items
    }

    func blankMenuBarInterval(on screen: NSScreen) -> ClosedRange<CGFloat>? {
        let screenFrame = screen.frame
        let leftEndX = estimateLeftAppMenuEndX(on: screen)
        let rightStartX = estimateRightStatusItemsStartX(on: screen)

        let minX = max(screenFrame.minX + 60, leftEndX + 12)
        let maxX = min(screenFrame.maxX - 40, rightStartX - 8)
        guard maxX > minX + 16 else { return nil }
        return minX...maxX
    }

    private func estimateLeftAppMenuEndX(on screen: NSScreen) -> CGFloat {
        if AXIsProcessTrusted(), let frontApp = NSWorkspace.shared.frontmostApplication {
            let appEl = AXUIElementCreateApplication(frontApp.processIdentifier)
            var menuBarObj: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &menuBarObj) == .success,
               let menuBarEl = menuBarObj {
                var childrenObj: CFTypeRef?
                if AXUIElementCopyAttributeValue(menuBarEl as! AXUIElement, kAXChildrenAttribute as CFString, &childrenObj) == .success,
                   let children = childrenObj as? [AXUIElement] {
                    var maxRight: CGFloat = screen.frame.minX
                    for child in children {
                        if let frame = axFrame(of: child) {
                            if frame.minX >= screen.frame.minX - 5 && frame.maxX <= screen.frame.maxX {
                                maxRight = max(maxRight, frame.maxX)
                            }
                        }
                    }
                    if maxRight > screen.frame.minX + 40 {
                        return maxRight
                    }
                }
            }
        }
        return screen.frame.minX + min(520, screen.frame.width * 0.35)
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

    // MARK: - 4-Tier Owner Resolution (macOS 26 multi-monitor compatible)

    private struct AXOwnerCandidate {
        let wid: CGWindowID?
        let frame: CGRect
        let distFromRightMid: CGFloat?
        let owner: ResolvedOwner
    }

    private func collectAXMenuBarOwners(primaryHeight: CGFloat) -> [AXOwnerCandidate] {
        guard AXIsProcessTrusted() else { return [] }
        var candidates: [AXOwnerCandidate] = []
        let bridge = SkyLightBridge.shared
        let screens = NSScreen.screens

        for app in NSWorkspace.shared.runningApplications {
            guard !app.isTerminated else { continue }
            let pid = app.processIdentifier
            if pid == myPID { continue }

            let appEl = AXUIElementCreateApplication(pid)
            var extrasObj: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(appEl, "AXExtrasMenuBar" as CFString, &extrasObj)
            guard err == .success, let extrasEl = extrasObj else { continue }

            var childrenObj: CFTypeRef?
            guard AXUIElementCopyAttributeValue(extrasEl as! AXUIElement, kAXChildrenAttribute as CFString, &childrenObj) == .success,
                  let children = childrenObj as? [AXUIElement], !children.isEmpty else {
                continue
            }

            let rawBundleID = app.bundleIdentifier ?? ""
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

                // Compute distance from the right edge of whichever screen this AX frame lies on
                var distRightMid: CGFloat?
                for s in screens {
                    let sCGTop = primaryHeight - s.frame.maxY
                    if abs(frame.origin.y - sCGTop) <= 14 && frame.midX >= s.frame.minX - 10 && frame.midX <= s.frame.maxX + 10 {
                        distRightMid = s.frame.maxX - frame.midX
                        break
                    }
                }

                // Skip generic ControlCenter container if it's not a specific item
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
                    candidates.append(AXOwnerCandidate(wid: wid, frame: frame, distFromRightMid: distRightMid, owner: resolved))
                    continue
                }

                let resolved = ResolvedOwner(
                    pid: pid,
                    ownerName: appName,
                    bundleID: canonicalBundleID,
                    title: title,
                    appIcon: icon
                )
                candidates.append(AXOwnerCandidate(wid: wid, frame: frame, distFromRightMid: distRightMid, owner: resolved))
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
        // Tier 1a: Exact AX windowID match (prefer non-ControlCenter real app)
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

        // Tier 1b: AX center/X overlap match on same screen (handles padding width differences!)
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

        // Tier 1c: AX cross-monitor match by distance from right edge of screen!
        if let hit = axMap
            .filter({
                guard !$0.owner.bundleID.hasPrefix("com.apple.controlcenter"),
                      let d = $0.distFromRightMid else { return false }
                return abs(d - distFromRightMid) <= 10.0
            })
            .min(by: { abs(($0.distFromRightMid ?? 0) - distFromRightMid) < abs(($1.distFromRightMid ?? 0) - distFromRightMid) }) {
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

        // Tier 2: Built-in macOS ControlCenter / System status items by windowTitle
        if let builtin = resolveBuiltInControlCenterItem(title: rawTitle) {
            return ResolvedOwner(
                pid: metaPID,
                ownerName: builtin.name,
                bundleID: "com.apple.controlcenter.\(rawTitle)",
                title: rawTitle,
                appIcon: builtin.icon
            )
        }

        // Tier 3a: Exact unique custom windowTitle match (e.g., "raycastIcon")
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

        // Tier 3b: Match by NSStatusItem Preferred Position among running apps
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

        // Tier 3c: ControlCenter AX match (for built-in items like Clock/Battery/WiFi whose kCGSWindowTitle is empty)
        if let hit = axMap
            .filter({
                $0.owner.bundleID.hasPrefix("com.apple.controlcenter") &&
                ((abs($0.frame.origin.y - rect.origin.y) <= 14.0 && $0.frame.midX >= rect.minX - 6 && $0.frame.midX <= rect.maxX + 6)
                 || ($0.distFromRightMid != nil && abs(($0.distFromRightMid ?? 0) - distFromRightMid) <= 10.0))
            })
            .min(by: { abs($0.frame.midX - rect.midX) < abs($1.frame.midX - rect.midX) }) {
            return hit.owner
        }

        // Tier 4: Previously cached resolution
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

    private func writeDiagnosticLog(targetScreen: NSScreen, axCount: Int, items: [MenuBarItemInfo], axMap: [AXOwnerCandidate]) {
        var lines: [String] = []
        lines.append("=== WLPMenuBar Scan \(Date()) screen=\(targetScreen.frame) axTrusted=\(AXIsProcessTrusted()) scAccess=\(PermissionManager.checkScreenRecordingAccess()) axCandidates=\(axCount) items=\(items.count) ===")
        for c in axMap.prefix(40) {
            lines.append("  AX: wid=\(c.wid.map(String.init) ?? "nil") bid=\(c.owner.bundleID) name=\(c.owner.ownerName) title=\(c.owner.title) frame=(\(Int(c.frame.minX)),\(Int(c.frame.minY)),\(Int(c.frame.width))x\(Int(c.frame.height))) distR=\(c.distFromRightMid.map { Int($0) } ?? -1)")
        }
        for it in items {
            lines.append("  ITEM: wid=\(it.windowID) bid=\(it.bundleIdentifier) name=\(it.ownerName) title=\(it.windowTitle) hidden=\(it.isAggregatedHidden) onScreen=\(it.isOnScreen) hasImg=\(it.capturedImage != nil) rect=(\(Int(it.frame.minX)),\(Int(it.frame.minY)),\(Int(it.frame.width))x\(Int(it.frame.height)))")
        }
        let logPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/WLPMenuBar.log")
        try? lines.joined(separator: "\n").appending("\n").write(to: logPath, atomically: true, encoding: .utf8)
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
