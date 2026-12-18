import Cocoa
import CoreGraphics
import ApplicationServices

/// Safe dynamic bridge to macOS SkyLight / CoreGraphics / Accessibility APIs.
final class SkyLightBridge {
    static let shared = SkyLightBridge()

    private typealias CGSMainConnectionIDFunc = @convention(c) () -> UInt32
    private typealias CGSGetWindowCountFunc = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<Int32>) -> Int32
    private typealias CGSGetProcessMenuBarWindowListFunc = @convention(c) (UInt32, UInt32, Int32, UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<Int32>) -> Int32
    private typealias CGSGetScreenRectForWindowFunc = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<CGRect>) -> Int32
    private typealias CGSGetWindowLevelFunc = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<Int32>) -> Int32
    private typealias CGSCopySpacesForWindowsFunc = @convention(c) (UInt32, Int32, CFArray) -> CFArray?
    private typealias CGSCopyWindowPropertyFunc = @convention(c) (UInt32, UInt32, CFString, UnsafeMutablePointer<CFTypeRef?>) -> Int32
    private typealias AXUIElementGetWindowFunc = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    private let mainConnectionIDFn: CGSMainConnectionIDFunc?
    private let getWindowCountFn: CGSGetWindowCountFunc?
    private let getProcessMenuBarWindowListFn: CGSGetProcessMenuBarWindowListFunc?
    private let getScreenRectForWindowFn: CGSGetScreenRectForWindowFunc?
    private let getWindowLevelFn: CGSGetWindowLevelFunc?
    private let copySpacesForWindowsFn: CGSCopySpacesForWindowsFunc?
    private let copyWindowPropertyFn: CGSCopyWindowPropertyFunc?
    private let axUIElementGetWindowFn: AXUIElementGetWindowFunc?

    private init() {
        let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)

        func load<T>(_ name: String) -> T? {
            let ptr = (skyLight != nil ? dlsym(skyLight, name) : nil) ?? dlsym(rtldDefault, name)
            guard let ptr else { return nil }
            return unsafeBitCast(ptr, to: T.self)
        }

        mainConnectionIDFn = load("CGSMainConnectionID")
        getWindowCountFn = load("CGSGetWindowCount")
        getProcessMenuBarWindowListFn = load("CGSGetProcessMenuBarWindowList")
        getScreenRectForWindowFn = load("CGSGetScreenRectForWindow")
        getWindowLevelFn = load("CGSGetWindowLevel")
        copySpacesForWindowsFn = load("CGSCopySpacesForWindows")
        copyWindowPropertyFn = load("CGSCopyWindowProperty")
        axUIElementGetWindowFn = load("_AXUIElementGetWindow")
    }

    var connectionID: UInt32 {
        mainConnectionIDFn?() ?? 0
    }

    /// Returns all menu bar item window IDs in right-to-left order (including off-screen hidden items).
    func processMenuBarWindowList() -> [CGWindowID] {
        guard let getCount = getWindowCountFn,
              let getList = getProcessMenuBarWindowListFn else {
            return []
        }
        let cid = connectionID
        var total: Int32 = 0
        guard getCount(cid, 0, &total) == 0, total > 0 else { return [] }

        let cap = min(Int(total), 384)
        var buffer = [UInt32](repeating: 0, count: cap)
        var outCount: Int32 = 0
        guard getList(cid, 0, Int32(cap), &buffer, &outCount) == 0, outCount > 0 else {
            return []
        }
        return Array(buffer.prefix(Int(outCount)))
    }

    /// Queries WindowServer descriptions ONLY for the given windowIDs (~20 windows instead of ~1,500 system windows).
    func windowDescriptions(for windowIDs: [CGWindowID]) -> [CGWindowID: [String: Any]] {
        guard !windowIDs.isEmpty else { return [:] }
        var rawPtrs: [UnsafeRawPointer?] = windowIDs.map { UnsafeRawPointer(bitPattern: Int($0)) }
        let cfArray = rawPtrs.withUnsafeMutableBufferPointer { buf -> CFArray? in
            CFArrayCreate(kCFAllocatorDefault, buf.baseAddress, buf.count, nil)
        }
        guard let cfArray,
              let list = CGWindowListCreateDescriptionFromArray(cfArray) as? [[String: Any]] else {
            return [:]
        }
        var map: [CGWindowID: [String: Any]] = [:]
        map.reserveCapacity(list.count)
        for entry in list {
            if let wid = entry[kCGWindowNumber as String] as? UInt32 {
                map[wid] = entry
            }
        }
        return map
    }

    func isWindowOnScreen(_ windowID: CGWindowID) -> Bool {
        let map = windowDescriptions(for: [windowID])
        return ((map[windowID]?[kCGWindowIsOnscreen as String] as? Int) ?? 0) == 1
    }

    func windowOwnerPID(_ windowID: CGWindowID) -> pid_t? {
        let map = windowDescriptions(for: [windowID])
        if let pid = map[windowID]?[kCGWindowOwnerPID as String] as? pid_t, pid > 0 {
            return pid
        }
        return nil
    }

    func screenRect(for windowID: CGWindowID) -> CGRect? {
        guard let fn = getScreenRectForWindowFn else { return nil }
        var rect = CGRect.zero
        guard fn(connectionID, windowID, &rect) == 0 else { return nil }
        return rect
    }

    func windowLevel(for windowID: CGWindowID) -> Int32? {
        guard let fn = getWindowLevelFn else { return nil }
        var level: Int32 = 0
        guard fn(connectionID, windowID, &level) == 0 else { return nil }
        return level
    }

    func windowTitle(for windowID: CGWindowID) -> String? {
        guard let fn = copyWindowPropertyFn else { return nil }
        var value: CFTypeRef?
        let status = fn(connectionID, windowID, "kCGSWindowTitle" as CFString, &value)
        guard status == 0, let str = value as? String else { return nil }
        return str
    }

    func spaces(for windowID: CGWindowID) -> [Int] {
        guard let fn = copySpacesForWindowsFn else { return [] }
        let arr = [NSNumber(value: windowID)] as CFArray
        guard let cfSpaces = fn(connectionID, 5, arr) as? [NSNumber] else { return [] }
        return cfSpaces.map { $0.intValue }
    }

    func windowID(for element: AXUIElement) -> CGWindowID? {
        guard let fn = axUIElementGetWindowFn else { return nil }
        var wid: CGWindowID = 0
        let err = fn(element, &wid)
        return err == .success && wid != 0 ? wid : nil
    }
}

/// Centralized permission checker & prompt helper for Accessibility & Screen Recording.
/// Caches granted state in memory to avoid repeated `TCCAccessRequest() IPC` overhead on hot paths.
final class PermissionManager: ObservableObject {
    static let shared = PermissionManager()

    /// macOS 27.3+ splits legacy Accessibility into "System & App Protection Override"
    /// (系统与 App 保护覆盖) with per-app vs. full-Mac control scopes.
    static var isSystemProtectionOverrideOS: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        )
    }

    static var resetAccessibilityCommand: String {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.wlp.menubar"
        return "tccutil reset Accessibility \(bundleID)"
    }

    @Published private(set) var hasAccessibility: Bool = false
    @Published private(set) var hasScreenRecording: Bool = false
    @Published private(set) var didPromptAccessibility: Bool = false

    private let cacheLock = NSLock()
    private var cachedAX: Bool = false
    private var cachedSC: Bool = false
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    var fastHasAccessibility: Bool {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedAX
    }

    var fastHasScreenRecording: Bool {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedSC
    }

    private init() {
        let ax = AXIsProcessTrusted()
        let sc = Self.probeScreenRecordingAccess()
        cachedAX = ax
        cachedSC = sc
        hasAccessibility = ax
        hasScreenRecording = sc
        installObservers()
        startPollingIfNeeded()
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        DistributedNotificationCenter.default().removeObserver(self)
    }

    private func installObservers() {
        let activeObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.fastHasAccessibility || !self.fastHasScreenRecording else { return }
            self.refresh()
        }
        observers.append(activeObs)

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleAccessibilityChanged(_:)),
            name: NSNotification.Name("com.apple.accessibility.api"),
            object: nil
        )
    }

    @objc private func handleAccessibilityChanged(_ note: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.refresh()
        }
    }

    private func startPollingIfNeeded() {
        guard timer == nil else { return }
        guard !fastHasAccessibility || !fastHasScreenRecording else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func refresh() {
        DispatchQueue.global(qos: .utility).async {
            let ax = AXIsProcessTrusted()
            let sc = self.fastHasScreenRecording ? true : Self.probeScreenRecordingAccess()
            self.cacheLock.lock()
            self.cachedAX = ax
            self.cachedSC = sc
            self.cacheLock.unlock()

            DispatchQueue.main.async {
                if self.hasAccessibility != ax { self.hasAccessibility = ax }
                if self.hasScreenRecording != sc { self.hasScreenRecording = sc }
                if ax && sc {
                    self.timer?.invalidate()
                    self.timer = nil
                } else {
                    self.startPollingIfNeeded()
                }
            }
        }
    }

    /// Live probe for Screen Recording permission (called only until granted, never spammed on capture hot path).
    static func probeScreenRecordingAccess() -> Bool {
        if CGPreflightScreenCaptureAccess() {
            return true
        }
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != myPID else { continue }
            guard let name = info[kCGWindowName as String] as? String, !name.isEmpty else { continue }
            if let owner = info[kCGWindowOwnerName as String] as? String,
               owner == "Window Server" || owner == "Dock" {
                continue
            }
            return true
        }
        return false
    }

    /// Requests Accessibility / System & App Protection Override permission.
    /// On macOS 27.3+, avoids immediately opening System Settings on the first click so the
    /// native system prompt (where the user picks "Bypass System Protections / Control entire Mac")
    /// is not buried behind System Settings.
    func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(opts)
        if trusted {
            refresh()
            return
        }

        if Self.isSystemProtectionOverrideOS {
            if didPromptAccessibility {
                openAccessibilitySettings()
            } else {
                DispatchQueue.main.async {
                    self.didPromptAccessibility = true
                }
            }
        } else {
            DispatchQueue.main.async {
                self.didPromptAccessibility = true
            }
            // Brief delay so the native macOS prompt appears before System Settings takes focus.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, !AXIsProcessTrusted() else { return }
                self.openAccessibilitySettings()
            }
        }
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}
