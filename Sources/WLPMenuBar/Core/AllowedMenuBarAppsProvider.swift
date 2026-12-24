import Cocoa

/// Represents an application registered in macOS System Settings -> Menu Bar -> "Allow in the Menu Bar"
/// (stored in ~/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter.plist).
struct AllowedMenuBarApp: Identifiable, Hashable {
    let primaryBundleID: String
    let menuItemBundleIDs: [String]
    let displayName: String
    let appURL: URL?
    let appIcon: NSImage
    let isAllowed: Bool
    let isRunning: Bool
    let isSystemItem: Bool

    var id: String { primaryBundleID }

    var allBundleIDs: Set<String> {
        var set = Set(menuItemBundleIDs)
        set.insert(primaryBundleID)
        return set
    }

    static func == (lhs: AllowedMenuBarApp, rhs: AllowedMenuBarApp) -> Bool {
        lhs.primaryBundleID == rhs.primaryBundleID &&
        lhs.isAllowed == rhs.isAllowed &&
        lhs.isRunning == rhs.isRunning &&
        lhs.displayName == rhs.displayName
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(primaryBundleID)
    }
}

/// Reads macOS 26's "Allow in the Menu Bar" (允许在菜单栏显示) registry from ControlCenter's group preferences,
/// filters cross-process child pollution in `menuItemLocations`, and loads NSStatusItem Preferred Position entries.
final class AllowedMenuBarAppsProvider: ObservableObject {
    static let shared = AllowedMenuBarAppsProvider()

    @Published private(set) var allowedApps: [AllowedMenuBarApp] = []

    struct StatusItemPrefEntry {
        let bundleID: String
        let primaryBundleID: String
        let displayName: String
        let appIcon: NSImage
        let itemKey: String
        let preferredPosition: CGFloat?
    }

    private(set) var statusItemPrefEntries: [StatusItemPrefEntry] = []
    private var canonicalLookup: [String: AllowedMenuBarApp] = [:]
    private let lookupLock = NSLock()

    private let controlCenterGroupPlistPath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter.plist"
    }()

    private var lastControlCenterPlistMTime: Date?
    private var lastRunningBundleIDs: Set<String> = []
    private var appInfoCache: [String: (name: String, url: URL?, icon: NSImage)] = [:]
    private var prefPosCache: [String: (mtime: Date?, entries: [(String, CGFloat)])] = [:]
    private let reloadLock = NSLock()

    private init() {
        reload(force: true)
    }

    /// Reloads the macOS "Allow in the Menu Bar" app list incrementally.
    /// Safe to call from any background thread; skips redundant disk I/O and icon loading when nothing changed.
    func reload(force: Bool = false) {
        reloadLock.lock()
        defer { reloadLock.unlock() }

        let myBundleID = Bundle.main.bundleIdentifier ?? "com.wlp.menubar"
        let runningApps = NSWorkspace.shared.runningApplications
        let runningBundleIDs = Set(runningApps.compactMap { $0.bundleIdentifier })

        let plistMTime = (try? FileManager.default.attributesOfItem(atPath: controlCenterGroupPlistPath)[.modificationDate]) as? Date
        if !force,
           !allowedApps.isEmpty,
           plistMTime == lastControlCenterPlistMTime,
           runningBundleIDs == lastRunningBundleIDs {
            return
        }
        lastControlCenterPlistMTime = plistMTime
        lastRunningBundleIDs = runningBundleIDs

        // First pass: collect raw entries from ControlCenter's trackedApplications
        var rawPairs: [(primary: String, items: [String], isAllowed: Bool)] = []
        if let data = try? Data(contentsOf: URL(fileURLWithPath: controlCenterGroupPlistPath)),
           let root = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let trackedData = root["trackedApplications"] as? Data,
           let trackedArray = try? PropertyListSerialization.propertyList(from: trackedData, options: [], format: nil) as? [Any] {

            var i = 0
            while i + 1 < trackedArray.count {
                let keyObj = trackedArray[i]
                let valueDict = trackedArray[i + 1] as? [String: Any]
                i += 2
                guard let valueDict else { continue }

                let keyBundleID = TrackedApplicationsCodec.bundleID(ofKey: keyObj)
                let locDict = valueDict["location"] as? [String: Any]
                let primaryID = extractBundleID(from: locDict) ?? keyBundleID
                let itemLocs = valueDict["menuItemLocations"] as? [[String: Any]] ?? []
                let itemIDs = itemLocs.compactMap { extractBundleID(from: $0) }
                guard let primary = primaryID ?? itemIDs.first else { continue }
                if primary == myBundleID || itemIDs.contains(myBundleID) { continue }

                let isAllowed = (valueDict["isAllowed"] as? Bool) ?? true
                let isManagedByWLP = MacOS27MenuBarBackend.shared.isRecordedDisallowed(bundleID: primary, itemIDs: itemIDs)
                guard isAllowed || isManagedByWLP else { continue }

                rawPairs.append((primary, itemIDs, isAllowed))
            }
        }

        let allPrimaries = Set(rawPairs.map { $0.primary })
        var helperToParent = [String: String]()
        var cleanedPairs: [(primary: String, items: [String], isAllowed: Bool)] = []

        for pair in rawPairs {
            let parentResolved = resolveAppInfo(primaryBundleID: pair.primary, fallbackBundleIDs: [], runningApps: runningApps)
            let parentAppPath = parentResolved.url?.path
            var validHelpers: [String] = [pair.primary]

            for h in pair.items where h != pair.primary {
                // Only merge `h` as a helper of `pair.primary` if it is genuinely related (same bundle family or embedded inside Parent.app)
                // — prevents IDE/launcher apps (like Antigravity) from absorbing independent apps spawned from their terminal!
                if isGenuineHelper(helperID: h, parentID: pair.primary, parentAppPath: parentAppPath, allPrimaries: allPrimaries) {
                    if !validHelpers.contains(h) {
                        validHelpers.append(h)
                    }
                    helperToParent[h] = pair.primary
                }
            }
            cleanedPairs.append((pair.primary, validHelpers, pair.isAllowed))
        }

        // Second pass: build deduplicated app list (skip standalone helper duplicates if parent app is already listed)
        var parsedApps: [AllowedMenuBarApp] = []
        var seenPrimary = Set<String>()

        for pair in cleanedPairs {
            if let parent = helperToParent[pair.primary],
               cleanedPairs.contains(where: { $0.primary == parent }) {
                continue
            }
            if seenPrimary.contains(pair.primary) { continue }
            seenPrimary.insert(pair.primary)

            let resolved = resolveAppInfo(primaryBundleID: pair.primary, fallbackBundleIDs: pair.items, runningApps: runningApps)
            let allIDs = Set([pair.primary] + pair.items)
            let isRunning = !allIDs.isDisjoint(with: runningBundleIDs)

            parsedApps.append(AllowedMenuBarApp(
                primaryBundleID: pair.primary,
                menuItemBundleIDs: pair.items,
                displayName: resolved.name,
                appURL: resolved.url,
                appIcon: resolved.icon,
                isAllowed: pair.isAllowed,
                isRunning: isRunning,
                isSystemItem: false
            ))
        }

        // Also include any running third-party apps with NSStatusItem preferences not in trackedApplications
        for app in runningApps {
            guard let bid = app.bundleIdentifier,
                  bid != myBundleID,
                  !bid.hasPrefix("com.apple."),
                  !seenPrimary.contains(bid),
                  helperToParent[bid] == nil else { continue }
            if !readPreferredPositions(for: bid).isEmpty {
                seenPrimary.insert(bid)
                let name = app.localizedName ?? bid
                let icon = app.icon ?? NSWorkspace.shared.icon(for: .applicationBundle)
                parsedApps.append(AllowedMenuBarApp(
                    primaryBundleID: bid,
                    menuItemBundleIDs: [bid],
                    displayName: name,
                    appURL: app.bundleURL,
                    appIcon: icon,
                    isAllowed: true,
                    isRunning: true,
                    isSystemItem: false
                ))
            }
        }

        // Sort: running apps FIRST, then localized alphabetical order
        parsedApps.sort { a, b in
            if a.isRunning != b.isRunning {
                return a.isRunning && !b.isRunning
            }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }

        // Build O(1) canonical bundleID lookup (exact primary match ALWAYS wins over helper match)
        var newLookup: [String: AllowedMenuBarApp] = [:]
        for app in parsedApps {
            for hid in app.menuItemBundleIDs where newLookup[hid] == nil {
                newLookup[hid] = app
            }
        }
        for app in parsedApps {
            newLookup[app.primaryBundleID] = app
        }
        lookupLock.lock()
        self.canonicalLookup = newLookup
        lookupLock.unlock()

        // Build NSStatusItem Preferred Position lookup table
        var entries: [StatusItemPrefEntry] = []
        var scannedBundles = Set<String>()

        for app in parsedApps {
            for bid in app.allBundleIDs {
                guard scannedBundles.insert(bid).inserted else { continue }
                let prefs = readPreferredPositions(for: bid)
                if prefs.isEmpty {
                    entries.append(StatusItemPrefEntry(
                        bundleID: bid,
                        primaryBundleID: app.primaryBundleID,
                        displayName: app.displayName,
                        appIcon: app.appIcon,
                        itemKey: "Item-0",
                        preferredPosition: nil
                    ))
                } else {
                    for (itemKey, pos) in prefs {
                        entries.append(StatusItemPrefEntry(
                            bundleID: bid,
                            primaryBundleID: app.primaryBundleID,
                            displayName: app.displayName,
                            appIcon: app.appIcon,
                            itemKey: itemKey,
                            preferredPosition: pos
                        ))
                    }
                }
            }
        }

        let systemAgents: [(bundleID: String, defaultName: String, symbol: String)] = [
            ("com.apple.TextInputMenuAgent", "输入法", "globe"),
            ("com.apple.weather.menu", "天气", "cloud.sun.fill"),
            ("com.apple.systemuiserver", "系统状态", "menubar.rectangle"),
            ("com.apple.Spotlight", "聚焦搜索", "magnifyingglass"),
            ("com.apple.Siri", "Siri", "sparkles")
        ]
        for sys in systemAgents {
            guard scannedBundles.insert(sys.bundleID).inserted else { continue }
            let prefs = readPreferredPositions(for: sys.bundleID)
            let icon = NSImage(systemSymbolName: sys.symbol, accessibilityDescription: sys.defaultName)
                ?? NSWorkspace.shared.icon(for: .applicationBundle)
            for (itemKey, pos) in prefs {
                entries.append(StatusItemPrefEntry(
                    bundleID: sys.bundleID,
                    primaryBundleID: sys.bundleID,
                    displayName: sys.defaultName,
                    appIcon: icon,
                    itemKey: itemKey,
                    preferredPosition: pos
                ))
            }
        }

        self.statusItemPrefEntries = entries
        DispatchQueue.main.async {
            if self.allowedApps != parsedApps {
                self.allowedApps = parsedApps
            }
        }
    }

    /// O(1) thread-safe lookup mapping any helper or primary bundleID to its canonical AllowedMenuBarApp.
    func canonicalApp(for bundleID: String) -> AllowedMenuBarApp? {
        lookupLock.lock()
        defer { lookupLock.unlock() }
        return canonicalLookup[bundleID]
    }

    private func isGenuineHelper(helperID: String, parentID: String, parentAppPath: String?, allPrimaries: Set<String>) -> Bool {
        let hLow = helperID.lowercased()
        let pLow = parentID.lowercased()
        if hLow.hasPrefix(pLow) || pLow.hasPrefix(hLow) {
            return true
        }
        // Check if embedded inside Parent.app/Contents/...
        if let parentPath = parentAppPath,
           let helperURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: helperID),
           helperURL.path.hasPrefix(parentPath + "/") {
            return true
        }
        // Known vendor pairs (e.g. com.docker.docker -> com.electron.dockerdesktop)
        let pParts = pLow.split(separator: ".")
        let hParts = hLow.split(separator: ".")
        if let pLast = pParts.last, let hLast = hParts.last,
           pLast.count >= 4 && (hLast.contains(pLast) || pLast.contains(hLast)) {
            return true
        }
        // If helperID is NOT registered as an independent top-level app in trackedApplications and has no standalone .app bundle in /Applications, allow it
        if !allPrimaries.contains(helperID) {
            if let helperURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: helperID),
               helperURL.path.hasPrefix("/Applications/") {
                return false
            }
            return true
        }
        return false
    }

    private func extractBundleID(from dict: [String: Any]?) -> String? {
        guard let dict else { return nil }
        if let bundle = dict["bundle"] as? [String: Any], let id = bundle["_0"] as? String, !id.isEmpty {
            return id
        }
        if let pathDict = dict["path"] as? [String: Any], let path = pathDict["_0"] as? String, !path.isEmpty {
            if let bundle = Bundle(path: path), let bid = bundle.bundleIdentifier {
                return bid
            }
            return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        }
        return nil
    }

    private func resolveAppInfo(
        primaryBundleID: String,
        fallbackBundleIDs: [String],
        runningApps: [NSRunningApplication]
    ) -> (name: String, url: URL?, icon: NSImage) {
        if let cached = appInfoCache[primaryBundleID] {
            return cached
        }
        let ws = NSWorkspace.shared
        let allCandidates = [primaryBundleID] + fallbackBundleIDs

        for bid in allCandidates {
            if let url = ws.urlForApplication(withBundleIdentifier: bid) {
                let rawName = FileManager.default.displayName(atPath: url.path)
                let cleanName = rawName.hasSuffix(".app") ? String(rawName.dropLast(4)) : rawName
                let icon = ws.icon(forFile: url.path)
                let res = (cleanName, Optional(url), icon)
                if !fallbackBundleIDs.isEmpty || bid == primaryBundleID {
                    appInfoCache[primaryBundleID] = res
                }
                return res
            }
        }

        for bid in allCandidates {
            if let running = runningApps.first(where: { $0.bundleIdentifier == bid }) {
                let name = running.localizedName ?? bid
                let icon = running.icon ?? ws.icon(for: .applicationBundle)
                let res = (name, running.bundleURL, icon)
                if !fallbackBundleIDs.isEmpty || bid == primaryBundleID {
                    appInfoCache[primaryBundleID] = res
                }
                return res
            }
        }

        let shortName = primaryBundleID.components(separatedBy: ".").last ?? primaryBundleID
        let fallback = (shortName, Optional<URL>.none, ws.icon(for: .applicationBundle))
        if !fallbackBundleIDs.isEmpty {
            appInfoCache[primaryBundleID] = fallback
        }
        return fallback
    }

    private func readPreferredPositions(for bundleID: String) -> [(String, CGFloat)] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidatePaths = [
            "\(home)/Library/Preferences/\(bundleID).plist",
            "\(home)/Library/Containers/\(bundleID)/Data/Library/Preferences/\(bundleID).plist"
        ]

        var matchedPath: String?
        var mtime: Date?
        for path in candidatePaths {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path) {
                matchedPath = path
                mtime = attrs[.modificationDate] as? Date
                break
            }
        }

        if let cached = prefPosCache[bundleID], cached.mtime == mtime {
            return cached.entries
        }

        var dict: [String: Any]?
        if let path = matchedPath,
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            dict = plist
        }
        guard let dict else {
            prefPosCache[bundleID] = (mtime, [])
            return []
        }

        let prefix = "NSStatusItem Preferred Position "
        var result: [(String, CGFloat)] = []
        for (k, v) in dict where k.hasPrefix(prefix) {
            let itemKey = String(k.dropFirst(prefix.count))
            if let num = v as? NSNumber {
                var pos = CGFloat(num.doubleValue)
                // Normalize positions saved while a 5000px (~5003px) spacer was expanded
                while pos > 4200 {
                    pos -= 5003.0
                }
                result.append((itemKey, max(0, pos)))
            }
        }
        prefPosCache[bundleID] = (mtime, result)
        return result
    }
}
