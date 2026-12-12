import Cocoa
import CoreGraphics
import ApplicationServices

/// Safe dynamic bridge to macOS SkyLight / CoreGraphics / Accessibility APIs used by iBar.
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

        let cap = min(Int(total), 256)
        var buffer = [UInt32](repeating: 0, count: cap)
        var outCount: Int32 = 0
        guard getList(cid, 0, Int32(cap), &buffer, &outCount) == 0, outCount > 0 else {
            return []
        }
        return Array(buffer.prefix(Int(outCount)))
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
final class PermissionManager: ObservableObject {
    static let shared = PermissionManager()

    @Published var hasAccessibility: Bool = false
    @Published var hasScreenRecording: Bool = false

    private var timer: Timer?

    private init() {
        refresh()
        startPollingIfNeeded()
    }

    private func startPollingIfNeeded() {
        guard timer == nil else { return }
        guard !hasAccessibility || !hasScreenRecording else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func refresh() {
        DispatchQueue.global(qos: .utility).async {
            let ax = AXIsProcessTrusted()
            let sc = Self.checkScreenRecordingAccess()
            DispatchQueue.main.async {
                if self.hasAccessibility != ax { self.hasAccessibility = ax }
                if self.hasScreenRecording != sc { self.hasScreenRecording = sc }
                if ax && sc {
                    // Stop polling completely once both permissions are granted!
                    self.timer?.invalidate()
                    self.timer = nil
                } else {
                    self.startPollingIfNeeded()
                }
            }
        }
    }

    /// Checks Screen Recording permission using both CGPreflightScreenCaptureAccess() and iBar's live
    /// CGWindowListCopyWindowInfo kCGWindowName probe (since CGPreflight caches per-process until relaunch).
    static func checkScreenRecordingAccess() -> Bool {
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
            if let app = NSRunningApplication(processIdentifier: pid),
               app.executableURL?.lastPathComponent == "Dock" {
                continue
            }
            if let owner = info[kCGWindowOwnerName as String] as? String,
               owner == "Window Server" || owner == "Dock" {
                continue
            }
            return true
        }
        return false
    }

    func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
