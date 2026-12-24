import Cocoa
import ApplicationServices
import os.log

/// Pure codec & toggle planner for macOS 27 `MenuBarAgent` `trackedApplications` container plist.
/// Format: flat alternating `[key, value]` array where `key = {"bundle": {"_0": bundleID}}`
/// and `value = {"isAllowed": Bool, "location": ..., "menuItemLocations": ...}`.
enum TrackedApplicationsCodec {
    struct Entry {
        let bundleID: String?
        let extraBundleIDs: [String]
        let isAllowed: Bool?
        let valueIndex: Int
    }

    static func bundleID(ofKey key: Any) -> String? {
        guard let dict = key as? [String: Any],
              dict.count == 1,
              let bundle = dict["bundle"] as? [String: Any] else {
            return nil
        }
        return bundle["_0"] as? String
    }

    private static func extractLocationBundleID(_ dict: [String: Any]?) -> String? {
        guard let dict else { return nil }
        if let bundle = dict["bundle"] as? [String: Any], let id = bundle["_0"] as? String, !id.isEmpty {
            return id
        }
        if let id = dict["_0"] as? String, !id.isEmpty {
            return id
        }
        return nil
    }

    static func entries(in array: [Any]) -> [Entry] {
        guard array.count >= 2 else { return [] }
        return stride(from: 0, to: array.count - 1, by: 2).map { keyIndex in
            let valueDict = array[keyIndex + 1] as? [String: Any]
            let keyBID = bundleID(ofKey: array[keyIndex])
            var extras: [String] = []
            if let locBID = extractLocationBundleID(valueDict?["location"] as? [String: Any]), locBID != keyBID {
                extras.append(locBID)
            }
            if let itemLocs = valueDict?["menuItemLocations"] as? [[String: Any]] {
                for loc in itemLocs {
                    if let bid = extractLocationBundleID(loc), bid != keyBID, !extras.contains(bid) {
                        extras.append(bid)
                    }
                }
            }
            return Entry(
                bundleID: keyBID ?? extras.first,
                extraBundleIDs: extras,
                isAllowed: valueDict?["isAllowed"] as? Bool,
                valueIndex: keyIndex + 1
            )
        }
    }

    static func allowedStates(in array: [Any]) -> [String: Bool] {
        var states = [String: Bool]()
        for entry in entries(in: array) {
            guard let id = entry.bundleID, let allowed = entry.isAllowed else { continue }
            states[id] = (states[id] ?? false) || allowed
        }
        return states
    }

    static func trackedKey(for bundleID: String, aliases: [String], states: [String: Bool], containers: [String], array: [Any]? = nil) -> String? {
        if states[bundleID] != nil { return bundleID }
        for alias in aliases where states[alias] != nil {
            return alias
        }
        if let hit = containers.first(where: { states[$0] != nil }) {
            return hit
        }
        // Fallback: match against entry.extraBundleIDs (e.g. location/menuItemLocations)
        if let array {
            let candidates = Set([bundleID] + aliases + containers)
            for entry in entries(in: array) {
                guard let keyID = entry.bundleID, states[keyID] != nil else { continue }
                if !candidates.isDisjoint(with: entry.extraBundleIDs) {
                    return keyID
                }
            }
        }
        return nil
    }

    static func settingAllowed(_ allowed: Bool, for bundleIDs: Set<String>, in array: [Any]) -> (array: [Any], changed: Set<String>) {
        guard !bundleIDs.isEmpty else { return (array, []) }
        var result = array
        var changed = Set<String>()
        for entry in entries(in: array) {
            guard let id = entry.bundleID, bundleIDs.contains(id),
                  let current = entry.isAllowed, current != allowed,
                  var value = array[entry.valueIndex] as? [String: Any] else {
                continue
            }
            value["isAllowed"] = allowed
            result[entry.valueIndex] = value
            changed.insert(id)
        }
        return (result, changed)
    }

    static func decode(_ data: Data) -> [Any]? {
        try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [Any]
    }

    static func encode(_ array: [Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: array, format: .binary, options: 0)
    }

    struct TogglePlan: Equatable {
        let toDisallow: Set<String>
        let toAllow: Set<String>
        let untracked: Set<String>
    }

    /// Computes minimal safe diff:
    /// - Only turns OFF apps currently ON (`states[id] == true`).
    /// - Only turns ON apps previously turned OFF by WLP (`recorded`).
    static func makePlan(concealed: Set<String>, states: [String: Bool], recorded: Set<String>) -> TogglePlan {
        TogglePlan(
            toDisallow: concealed.filter { states[$0] == true },
            toAllow: recorded.subtracting(concealed),
            untracked: concealed.filter { states[$0] == nil }
        )
    }
}

/// Native macOS 27+ (`MenuBarAgent`) menu bar concealment, AX discovery, and click-replay backend.
///
/// On macOS 27+, Apple moved menu bar composition into `com.apple.MenuBarAgent`:
/// - `CGSGetProcessMenuBarWindowList` no longer exposes individual per-item windows.
/// - Legacy wide `NSStatusItem` spacers no longer push third-party icons off-screen.
///
/// This backend uses:
/// 1. Native `group.com.apple.controlcenter` `trackedApplications` container preferences
///    (`_CFPreferences{Copy,Set,Synchronize}WithContainer`) to natively show/hide apps in `MenuBarAgent`.
/// 2. Concurrent `AXExtrasMenuBar` sweeps across running apps + `com.apple.MenuBarAgent` to discover items.
/// 3. Pre-hide Retina menu bar slice capture (cached by bundleID) so hidden icons still render cleanly in the
///    WLP Floating Aggregation Bar.
/// 4. Crash-safe `recordedDisallowed` persistence so quitting or relaunching always restores hidden icons.
final class MacOS27MenuBarBackend {
    static let shared = MacOS27MenuBarBackend()

    static var isMacOS27OrNewer: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
        )
    }

    static let menuBarAgentBundleID = "com.apple.MenuBarAgent"

    private let logger = Logger(subsystem: "com.wlp.menubar", category: "MacOS27Backend")
    private let recordedKey = "WLPMenuBar.OS27NativeDisallowed"
    private let stateLock = NSLock()
    private var temporarilyAllowedBundleIDs: Set<String> = []
    private var tempAllowTimers: [String: Timer] = [:]
    private(set) var lastSyncError: String?

    var currentTemporarilyAllowedBundleIDs: Set<String> {
        stateLock.lock()
        defer { stateLock.unlock() }
        return temporarilyAllowedBundleIDs
    }

    func readAllowedStates() -> [String: Bool] {
        guard let arr = try? readTrackedApplications() else { return [:] }
        return TrackedApplicationsCodec.allowedStates(in: arr)
    }

    // MARK: - CoreFoundation Container Calls

    private typealias CopyWithContainerFunc = @convention(c) (CFString, CFString, CFString, CFString, CFString) -> Unmanaged<CFPropertyList>?
    private typealias SetWithContainerFunc = @convention(c) (CFString, CFPropertyList?, CFString, CFString, CFString, CFString) -> Void
    private typealias SyncWithContainerFunc = @convention(c) (CFString, CFString, CFString, CFString) -> Bool

    private static let cfCalls: (copy: CopyWithContainerFunc, set: SetWithContainerFunc, sync: SyncWithContainerFunc)? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_NOW),
              let copySym = dlsym(handle, "_CFPreferencesCopyValueWithContainer"),
              let setSym = dlsym(handle, "_CFPreferencesSetValueWithContainer"),
              let syncSym = dlsym(handle, "_CFPreferencesSynchronizeWithContainer") else {
            return nil
        }
        return (
            unsafeBitCast(copySym, to: CopyWithContainerFunc.self),
            unsafeBitCast(setSym, to: SetWithContainerFunc.self),
            unsafeBitCast(syncSym, to: SyncWithContainerFunc.self)
        )
    }()

    private static let prefKey = "trackedApplications" as CFString
    private static let appDomain = "group.com.apple.controlcenter" as CFString
    private static var containerPath: CFString {
        (NSHomeDirectory() + "/Library/Group Containers/group.com.apple.controlcenter") as CFString
    }

    static var plistURL: URL {
        URL(fileURLWithPath: NSHomeDirectory() + "/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter.plist")
    }

    private init() {}

    // MARK: - Recorded State

    var recordedDisallowed: Set<String> {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return Set(UserDefaults.standard.stringArray(forKey: recordedKey) ?? [])
        }
        set {
            stateLock.lock()
            UserDefaults.standard.set(newValue.sorted(), forKey: recordedKey)
            stateLock.unlock()
        }
    }

    func isRecordedDisallowed(bundleID: String?, itemIDs: [String] = []) -> Bool {
        let rec = recordedDisallowed
        if let bundleID, rec.contains(bundleID) { return true }
        return itemIDs.contains { rec.contains($0) }
    }

    var isContainerAvailable: Bool {
        (try? readTrackedApplications()) != nil
    }

    /// Triggers macOS's "would like to access data from other apps" prompt if needed.
    func requestContainerAccess() {
        _ = try? Data(contentsOf: Self.plistURL)
    }

    // MARK: - Container Read / Write

    func readTrackedApplications() throws -> [Any] {
        guard let cfCalls = Self.cfCalls else {
            throw makeError("CoreFoundation 容器接口不可用")
        }
        guard let raw = cfCalls.copy(Self.prefKey, Self.appDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, Self.containerPath)?.takeRetainedValue(),
              let data = raw as? Data,
              let array = TrackedApplicationsCodec.decode(data) else {
            throw makeError("无法读取 group.com.apple.controlcenter 的 trackedApplications（请在系统设置允许访问控制中心数据）")
        }
        return array
    }

    private func writeTrackedApplications(_ array: [Any]) throws {
        guard let cfCalls = Self.cfCalls else {
            throw makeError("CoreFoundation 容器接口不可用")
        }
        let encoded = try TrackedApplicationsCodec.encode(array) as CFData
        cfCalls.set(Self.prefKey, encoded, Self.appDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, Self.containerPath)
        guard cfCalls.sync(Self.appDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, Self.containerPath) else {
            throw makeError("同步 group.com.apple.controlcenter 偏好失败")
        }
    }

    /// Containing `.app` bundle IDs for nested helper apps (e.g. `Main.app/Contents/Helpers/Helper.app`).
    func containingBundleIDs(of bundleID: String) -> [String] {
        let runningURL = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.bundleURL
        guard var url = runningURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return []
        }
        var result: [String] = []
        while url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
            if url.pathExtension == "app", let bid = Bundle(url: url)?.bundleIdentifier {
                result.append(bid)
            }
        }
        return result
    }

    // MARK: - Apply Concealment

    /// Applies the full desired concealed set to `MenuBarAgent`'s `trackedApplications`.
    @discardableResult
    func applyConcealedBundleIDs(_ rawConcealed: Set<String>) throws -> Set<String> {
        var array = try readTrackedApplications()
        let states = TrackedApplicationsCodec.allowedStates(in: array)

        var resolvedKeys = Set<String>()
        var untracked = Set<String>()
        for id in rawConcealed {
            let aliases = AllowedMenuBarAppsProvider.shared.canonicalApp(for: id)?.menuItemBundleIDs ?? []
            if let key = TrackedApplicationsCodec.trackedKey(
                for: id,
                aliases: aliases,
                states: states,
                containers: containingBundleIDs(of: id),
                array: array
            ) {
                resolvedKeys.insert(key)
            } else {
                untracked.insert(id)
            }
        }

        let plan = TrackedApplicationsCodec.makePlan(
            concealed: resolvedKeys,
            states: states,
            recorded: recordedDisallowed
        )

        // Persist recorded BEFORE writing so even a crash leaves full recovery metadata
        recordedDisallowed = recordedDisallowed.union(plan.toDisallow)

        let off = TrackedApplicationsCodec.settingAllowed(false, for: plan.toDisallow, in: array)
        let on = TrackedApplicationsCodec.settingAllowed(true, for: plan.toAllow, in: off.array)
        array = on.array

        if !off.changed.isEmpty || !on.changed.isEmpty {
            try writeTrackedApplications(array)
            logger.notice("macOS 27 native sync: hid=\(off.changed.sorted().joined(separator: ","), privacy: .public) showed=\(on.changed.sorted().joined(separator: ","), privacy: .public)")
        }

        let finalStates = TrackedApplicationsCodec.allowedStates(in: array)
        recordedDisallowed = recordedDisallowed.intersection(resolvedKeys).filter { finalStates[$0] == false }
        return untracked
    }

    /// Computes desired concealed bundle IDs from `AppSettings` and applies them to `MenuBarAgent`.
    @discardableResult
    func syncWithSettings(temporarilyRevealed: Bool) -> Bool {
        if temporarilyRevealed {
            do {
                _ = try applyConcealedBundleIDs([])
                return true
            } catch {
                logger.error("syncWithSettings(revealed) failed: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }

        let settings = AppSettings.shared
        var desiredConcealed = Set<String>()
        for (bundleID, mode) in settings.itemLayoutModes {
            if mode == .aggregated || mode == .foreverHidden {
                desiredConcealed.insert(bundleID)
            }
        }
        for id in settings.foreverHiddenIDs where !id.contains(" >>> ") {
            desiredConcealed.insert(id)
        }

        stateLock.lock()
        let tempAllowed = temporarilyAllowedBundleIDs
        stateLock.unlock()
        desiredConcealed.subtract(tempAllowed)

        do {
            _ = try applyConcealedBundleIDs(desiredConcealed)
            lastSyncError = nil
            return true
        } catch {
            lastSyncError = error.localizedDescription
            logger.error("syncWithSettings failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Temporarily shows a single hidden app (for click replay from the Floating Aggregation Bar),
    /// and re-hides it automatically after `autoHideAfter` seconds.
    func temporarilyRevealSingleApp(bundleID: String, autoHideAfter seconds: TimeInterval) {
        stateLock.lock()
        temporarilyAllowedBundleIDs.insert(bundleID)
        stateLock.unlock()

        _ = syncWithSettings(temporarilyRevealed: false)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.tempAllowTimers[bundleID]?.invalidate()
            let delay = max(1.5, seconds)
            self.tempAllowTimers[bundleID] = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.stateLock.lock()
                self.temporarilyAllowedBundleIDs.remove(bundleID)
                self.stateLock.unlock()
                self.tempAllowTimers.removeValue(forKey: bundleID)
                if !MenuBarHider.shared.isTemporarilyRevealed {
                    _ = self.syncWithSettings(temporarilyRevealed: false)
                    MenuBarScanner.shared.scanAsync(forceReloadApps: true)
                }
            }
        }
    }

    /// Restores all apps that WLP MenuBar hid (called on quit so nothing stays permanently hidden).
    func restoreAllOnQuit() {
        stateLock.lock()
        temporarilyAllowedBundleIDs.removeAll()
        stateLock.unlock()
        guard !recordedDisallowed.isEmpty else { return }
        _ = try? applyConcealedBundleIDs([])
    }

    // MARK: - Concurrent AXExtrasMenuBar Discovery (macOS 27+)

    struct DiscoveredAXItem {
        let pid: pid_t
        let rawBundleID: String
        let canonicalBundleID: String
        let ownerName: String
        let title: String
        let frame: CGRect
        let windowID: CGWindowID
        let appIcon: NSImage?
        let isSystemItem: Bool
    }

    /// Fast concurrent `AXExtrasMenuBar` sweep across all running applications + `com.apple.MenuBarAgent`.
    func scanLiveAXItems(excludePID: pid_t) -> [DiscoveredAXItem] {
        guard PermissionManager.shared.fastHasAccessibility || AXIsProcessTrusted() else {
            return []
        }

        let runningApps = NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && $0.processIdentifier != excludePID && $0.bundleIdentifier != nil
        }
        guard !runningApps.isEmpty else { return [] }

        let lock = NSLock()
        var collected: [DiscoveredAXItem] = []

        DispatchQueue.concurrentPerform(iterations: runningApps.count) { idx in
            let app = runningApps[idx]
            let found = self.queryAXItems(for: app)
            if !found.isEmpty {
                lock.lock()
                collected.append(contentsOf: found)
                lock.unlock()
            }
        }

        return collected.sorted { $0.frame.minX < $1.frame.minX }
    }

    /// Queries live `AXExtrasMenuBar` elements for a specific bundleID (used for click replay).
    func findFirstAXElement(for bundleID: String) -> (element: AXUIElement, frame: CGRect)? {
        let canonical = AllowedMenuBarAppsProvider.shared.canonicalApp(for: bundleID)
        var candidateBIDs = Set<String>([bundleID])
        if let canonical {
            candidateBIDs.insert(canonical.primaryBundleID)
            canonical.menuItemBundleIDs.forEach { candidateBIDs.insert($0) }
        }

        for app in NSWorkspace.shared.runningApplications {
            guard !app.isTerminated, let bid = app.bundleIdentifier, candidateBIDs.contains(bid) else { continue }
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(appEl, 0.20)
            var barObj: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appEl, "AXExtrasMenuBar" as CFString, &barObj) == .success,
                  let barEl = barObj else { continue }
            var childrenObj: CFTypeRef?
            guard AXUIElementCopyAttributeValue(barEl as! AXUIElement, kAXChildrenAttribute as CFString, &childrenObj) == .success,
                  let children = childrenObj as? [AXUIElement] else { continue }

            for child in children {
                let target = unwrapMenuBarItem(child)
                if let frame = axFrame(of: target) ?? axFrame(of: child), frame.width > 1, frame.height > 1 {
                    return (target, frame)
                }
            }
        }
        return nil
    }

    private func queryAXItems(for app: NSRunningApplication) -> [DiscoveredAXItem] {
        guard let rawBundleID = app.bundleIdentifier else { return [] }
        let pid = app.processIdentifier
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.20)

        var extrasObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, "AXExtrasMenuBar" as CFString, &extrasObj) == .success,
              let extrasEl = extrasObj else {
            return []
        }

        var childrenObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(extrasEl as! AXUIElement, kAXChildrenAttribute as CFString, &childrenObj) == .success,
              let children = childrenObj as? [AXUIElement], !children.isEmpty else {
            return []
        }

        let isAgent = (rawBundleID == Self.menuBarAgentBundleID || rawBundleID == "com.apple.controlcenter")
        let canonical: AllowedMenuBarApp?
        if isAgent {
            canonical = nil
        } else {
            canonical = AllowedMenuBarAppsProvider.shared.canonicalApp(for: rawBundleID)
                ?? containingBundleIDs(of: rawBundleID).compactMap { AllowedMenuBarAppsProvider.shared.canonicalApp(for: $0) }.first
        }
        let appName = canonical?.displayName ?? app.localizedName ?? rawBundleID
        let canonicalBundleID = canonical?.primaryBundleID ?? rawBundleID
        let appIcon = canonical?.appIcon ?? app.icon

        var results: [DiscoveredAXItem] = []
        results.reserveCapacity(children.count)

        for (index, rawChild) in children.enumerated() {
            let child = unwrapMenuBarItem(rawChild)
            guard let frame = axFrame(of: child) ?? axFrame(of: rawChild),
                  frame.width > 1, frame.height > 1 else {
                continue
            }

            let title = axString(child, kAXTitleAttribute as CFString)
                ?? axString(child, kAXDescriptionAttribute as CFString)
                ?? axString(child, "AXIdentifier" as CFString)
                ?? axString(rawChild, kAXDescriptionAttribute as CFString)
                ?? ""

            let realWID = SkyLightBridge.shared.windowID(for: child) ?? SkyLightBridge.shared.windowID(for: rawChild)
            let itemBundleID = isAgent
                ? "com.apple.controlcenter.\(title.isEmpty ? "item-\(index)" : title)"
                : canonicalBundleID
            let wid = (realWID != nil && realWID! > 0)
                ? realWID!
                : Self.syntheticWindowID(bundleID: itemBundleID, index: index)

            results.append(DiscoveredAXItem(
                pid: pid,
                rawBundleID: rawBundleID,
                canonicalBundleID: itemBundleID,
                ownerName: isAgent ? (title.isEmpty ? "系统菜单项" : title) : appName,
                title: title,
                frame: frame,
                windowID: wid,
                appIcon: appIcon,
                isSystemItem: isAgent
            ))
        }

        return results
    }

    /// On macOS 27 `MenuBarAgent`, each child of `AXExtrasMenuBar` may be an `AXHostingView`
    /// wrapping the actual `AXMenuBarItem` child.
    private func unwrapMenuBarItem(_ element: AXUIElement) -> AXUIElement {
        let role = axString(element, kAXRoleAttribute as CFString) ?? ""
        if role == "AXMenuBarItem" { return element }
        var childrenObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenObj) == .success,
           let sub = childrenObj as? [AXUIElement], let first = sub.first {
            return first
        }
        return element
    }

    private func axString(_ element: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &ref) == .success,
              let s = ref as? String, !s.isEmpty else {
            return nil
        }
        return s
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

    static func syntheticWindowID(bundleID: String, index: Int) -> CGWindowID {
        var hash: UInt32 = 2166136261
        for b in "\(bundleID)#\(index)".utf8 {
            hash ^= UInt32(b)
            hash = hash &* 16777619
        }
        return 0x7000_0000 | (hash & 0x0FFF_FFFF)
    }

    private func makeError(_ message: String) -> NSError {
        NSError(domain: "WLP.MacOS27Backend", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
