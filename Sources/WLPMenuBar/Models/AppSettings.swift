import Foundation
import AppKit
import SwiftUI
import Combine
import ServiceManagement

enum PanelTriggerMode: Int, Codable, CaseIterable, Identifiable {
    case clickIcon = 0
    case clickBlankSpace = 1
    case hoverBlankSpace = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .clickIcon:
            return "点击 WLP 菜单栏图标"
        case .clickBlankSpace:
            return "点击系统菜单栏空白处"
        case .hoverBlankSpace:
            return "光标进入系统菜单栏空白处停留 0.5 秒"
        }
    }
}

enum MenuBarSpacingPreset: Int, Codable, CaseIterable, Identifiable {
    case systemDefault = 0
    case medium = 1
    case small = 2
    case compact = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .systemDefault: return "默认间隙"
        case .medium: return "中间隙"
        case .small: return "小间隙"
        case .compact: return "极小间隙"
        }
    }

    var spacingValue: Int? {
        switch self {
        case .systemDefault: return nil
        case .medium: return 12
        case .small: return 6
        case .compact: return 2
        }
    }

    var selectionPaddingValue: Int? {
        switch self {
        case .systemDefault: return nil
        case .medium: return 6
        case .small: return 4
        case .compact: return 2
        }
    }

    var previewGapWidth: CGFloat {
        switch self {
        case .systemDefault: return 14
        case .medium: return 10
        case .small: return 6
        case .compact: return 2
        }
    }
}

enum MenuBarIconStyle: Int, Codable, CaseIterable, Identifiable {
    case dockBar = 0
    case gridDots = 1
    case chevronLeft = 2
    case layers = 3
    case sparkles = 4
    case custom = 99

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .dockBar: return "菜单栏窗口"
        case .gridDots: return "聚合圆点"
        case .chevronLeft: return "折叠箭头"
        case .layers: return "层叠卡片"
        case .sparkles: return "星光图标"
        case .custom: return "自定义图片..."
        }
    }

    var symbolName: String {
        switch self {
        case .dockBar: return "menubar.rectangle"
        case .gridDots: return "circle.grid.2x2.fill"
        case .chevronLeft: return "chevron.left.circle"
        case .layers: return "square.stack.3d.up"
        case .sparkles: return "sparkles"
        case .custom: return "photo"
        }
    }
}

enum PanelBackgroundStyle: Int, Codable, CaseIterable, Identifiable {
    case autoMenuBar = 0
    case darkFrosted = 1
    case lightFrosted = 2
    case customColor = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .autoMenuBar: return "自动跟随系统菜单栏（推荐）"
        case .darkFrosted: return "深色磨砂"
        case .lightFrosted: return "浅色磨砂"
        case .customColor: return "自定义背景色"
        }
    }
}

struct CodableRGBA: Codable, Equatable {
    var red: Double
    var green: Double
    var blue: Double
    var alpha: Double

    static let defaultDarkBlue = CodableRGBA(red: 0.11, green: 0.36, blue: 0.56, alpha: 0.90)

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    var isDark: Bool {
        let luminance = 0.299 * red + 0.587 * green + 0.114 * blue
        return luminance < 0.58
    }

    init(red: Double, green: Double, blue: Double, alpha: Double) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    init(nsColor: NSColor) {
        let c = nsColor.usingColorSpace(.sRGB) ?? nsColor
        self.red = Double(c.redComponent)
        self.green = Double(c.greenComponent)
        self.blue = Double(c.blueComponent)
        self.alpha = Double(c.alphaComponent)
    }
}

enum MenuBarItemVisibility: String, Codable, CaseIterable {
    case alwaysVisible = "alwaysVisible"
    case aggregated = "aggregated"
    case foreverHidden = "foreverHidden"

    var label: String {
        switch self {
        case .alwaysVisible: return "显示"
        case .aggregated: return "聚合"
        case .foreverHidden: return "彻底隐藏"
        }
    }
}

struct MenuBarItemInfo: Identifiable, Hashable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let ownerName: String
    let bundleIdentifier: String
    let windowTitle: String
    let frame: CGRect
    let isOnScreen: Bool
    let isAggregatedHidden: Bool
    let isForeverHidden: Bool
    var capturedImage: NSImage?
    var appIcon: NSImage?

    var id: String { "\(windowID)::\(stableIdentifier)" }

    var stableIdentifier: String {
        let titlePart = windowTitle.isEmpty ? "Item-0" : windowTitle
        let ownerPart = bundleIdentifier.isEmpty ? ownerName : bundleIdentifier
        return "\(titlePart) >>> \(ownerPart)"
    }

    var displayName: String {
        if !ownerName.isEmpty && ownerName != "控制中心" && ownerName != "Control Center" {
            return ownerName
        }
        if !windowTitle.isEmpty && !windowTitle.hasPrefix("Item-") {
            return windowTitle
        }
        if !bundleIdentifier.isEmpty {
            return bundleIdentifier.components(separatedBy: ".").last ?? bundleIdentifier
        }
        return "菜单栏图标 #\(windowID)"
    }

    static func == (lhs: MenuBarItemInfo, rhs: MenuBarItemInfo) -> Bool {
        lhs.windowID == rhs.windowID &&
        lhs.stableIdentifier == rhs.stableIdentifier &&
        lhs.frame == rhs.frame &&
        lhs.isAggregatedHidden == rhs.isAggregatedHidden &&
        lhs.isForeverHidden == rhs.isForeverHidden
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(windowID)
        hasher.combine(stableIdentifier)
    }
}

/// Persistent snapshot stored in ~/Library/Application Support/WLP MenuBar/settings.json
/// alongside UserDefaults so user settings are never lost across rebuilds or launches.
private struct PersistedSettingsSnapshot: Codable {
    var triggerMode: Int
    var autoHideDelay: Double
    var spacingPreset: Int
    var iconStyle: Int
    var panelLocked: Bool
    var panelBackgroundStyle: Int
    var customPanelColor: CodableRGBA
    var customPanelOpacity: Double
    var showSystemItemsInLayout: Bool
    var foreverHiddenIDs: [String]
    var itemLayoutModes: [String: String]
}

final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard
    private var isBootstrapping = true
    private let ioQueue = DispatchQueue(label: "com.wlp.menubar.settings.io", qos: .utility)
    private var pendingSaveWork: DispatchWorkItem?
    private var cachedStatusIcon: NSImage?

    private let backupFileURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("WLP MenuBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("settings.json")
    }()

    private enum Keys {
        static let launchAtLogin = "wlp.launchAtLogin"
        static let triggerMode = "wlp.triggerMode"
        static let autoHideDelay = "wlp.autoHideDelay"
        static let spacingPreset = "wlp.spacingPreset"
        static let iconStyle = "wlp.iconStyle"
        static let customIconData = "wlp.customIconData"
        static let panelLocked = "wlp.panelLocked"
        static let panelBackgroundStyle = "wlp.panelBackgroundStyle"
        static let customPanelColor = "wlp.customPanelColor"
        static let customPanelOpacity = "wlp.customPanelOpacity"
        static let showSystemItemsInLayout = "wlp.showSystemItemsInLayout"
        static let foreverHiddenIDs = "wlp.foreverHiddenIDs"
        static let itemLayoutModes = "wlp.itemLayoutModes"
    }

    @Published var launchAtLogin: Bool {
        didSet {
            guard !isBootstrapping else { return }
            defaults.set(launchAtLogin, forKey: Keys.launchAtLogin)
            applyLaunchAtLogin(launchAtLogin)
        }
    }

    @Published var triggerMode: PanelTriggerMode {
        didSet {
            guard !isBootstrapping else { return }
            defaults.set(triggerMode.rawValue, forKey: Keys.triggerMode)
            scheduleSaveSnapshot()
        }
    }

    @Published var autoHideDelay: Double {
        didSet {
            guard !isBootstrapping else { return }
            defaults.set(autoHideDelay, forKey: Keys.autoHideDelay)
            scheduleSaveSnapshot()
        }
    }

    @Published var spacingPreset: MenuBarSpacingPreset {
        didSet {
            guard !isBootstrapping else { return }
            defaults.set(spacingPreset.rawValue, forKey: Keys.spacingPreset)
            scheduleSaveSnapshot()
            applyMenuBarSpacing(spacingPreset)
        }
    }

    @Published var iconStyle: MenuBarIconStyle {
        didSet {
            guard !isBootstrapping else { return }
            cachedStatusIcon = nil
            defaults.set(iconStyle.rawValue, forKey: Keys.iconStyle)
            scheduleSaveSnapshot()
            NotificationCenter.default.post(name: .wlpStatusIconDidChange, object: nil)
        }
    }

    @Published var customIconData: Data? {
        didSet {
            guard !isBootstrapping else { return }
            cachedStatusIcon = nil
            if let data = customIconData {
                defaults.set(data, forKey: Keys.customIconData)
            } else {
                defaults.removeObject(forKey: Keys.customIconData)
            }
            scheduleSaveSnapshot()
            NotificationCenter.default.post(name: .wlpStatusIconDidChange, object: nil)
        }
    }

    @Published var panelLocked: Bool {
        didSet {
            guard !isBootstrapping else { return }
            defaults.set(panelLocked, forKey: Keys.panelLocked)
            scheduleSaveSnapshot()
        }
    }

    @Published var panelBackgroundStyle: PanelBackgroundStyle {
        didSet {
            guard !isBootstrapping else { return }
            defaults.set(panelBackgroundStyle.rawValue, forKey: Keys.panelBackgroundStyle)
            scheduleSaveSnapshot()
            NotificationCenter.default.post(name: .wlpPanelStyleDidChange, object: nil)
        }
    }

    @Published var customPanelColor: CodableRGBA {
        didSet {
            guard !isBootstrapping else { return }
            if let encoded = try? JSONEncoder().encode(customPanelColor) {
                defaults.set(encoded, forKey: Keys.customPanelColor)
            }
            scheduleSaveSnapshot()
            NotificationCenter.default.post(name: .wlpPanelStyleDidChange, object: nil)
        }
    }

    @Published var customPanelOpacity: Double {
        didSet {
            guard !isBootstrapping else { return }
            defaults.set(customPanelOpacity, forKey: Keys.customPanelOpacity)
            scheduleSaveSnapshot()
            NotificationCenter.default.post(name: .wlpPanelStyleDidChange, object: nil)
        }
    }

    @Published var showSystemItemsInLayout: Bool {
        didSet {
            guard !isBootstrapping else { return }
            defaults.set(showSystemItemsInLayout, forKey: Keys.showSystemItemsInLayout)
            scheduleSaveSnapshot()
        }
    }

    @Published var foreverHiddenIDs: Set<String> {
        didSet {
            guard !isBootstrapping else { return }
            defaults.set(Array(foreverHiddenIDs), forKey: Keys.foreverHiddenIDs)
            scheduleSaveSnapshot()
        }
    }

    @Published var itemLayoutModes: [String: MenuBarItemVisibility] {
        didSet {
            guard !isBootstrapping else { return }
            let rawDict = itemLayoutModes.mapValues { $0.rawValue }
            defaults.set(rawDict, forKey: Keys.itemLayoutModes)
            scheduleSaveSnapshot()
        }
    }

    @Published var sampledMenuBarColor: CodableRGBA = .defaultDarkBlue

    let hoverDelaySeconds: TimeInterval = 0.5

    private init() {
        let snapshot = Self.loadBackupSnapshot()

        let savedTrigger = defaults.object(forKey: Keys.triggerMode) as? Int
            ?? snapshot?.triggerMode
            ?? PanelTriggerMode.hoverBlankSpace.rawValue
        self.triggerMode = PanelTriggerMode(rawValue: savedTrigger) ?? .hoverBlankSpace

        let savedDelay = defaults.object(forKey: Keys.autoHideDelay) as? Double
            ?? snapshot?.autoHideDelay
            ?? 15.0
        self.autoHideDelay = max(3.0, min(60.0, savedDelay))

        let savedSpacing = defaults.object(forKey: Keys.spacingPreset) as? Int
            ?? snapshot?.spacingPreset
            ?? Self.detectCurrentSpacingPreset().rawValue
        self.spacingPreset = MenuBarSpacingPreset(rawValue: savedSpacing) ?? .systemDefault

        let savedIcon = defaults.object(forKey: Keys.iconStyle) as? Int
            ?? snapshot?.iconStyle
            ?? MenuBarIconStyle.dockBar.rawValue
        self.iconStyle = MenuBarIconStyle(rawValue: savedIcon) ?? .dockBar

        self.customIconData = defaults.data(forKey: Keys.customIconData)
        self.panelLocked = defaults.object(forKey: Keys.panelLocked) as? Bool
            ?? snapshot?.panelLocked
            ?? false

        let savedBgStyle = defaults.object(forKey: Keys.panelBackgroundStyle) as? Int
            ?? snapshot?.panelBackgroundStyle
            ?? PanelBackgroundStyle.autoMenuBar.rawValue
        self.panelBackgroundStyle = PanelBackgroundStyle(rawValue: savedBgStyle) ?? .autoMenuBar

        if let colorData = defaults.data(forKey: Keys.customPanelColor),
           let decoded = try? JSONDecoder().decode(CodableRGBA.self, from: colorData) {
            self.customPanelColor = decoded
        } else if let snapColor = snapshot?.customPanelColor {
            self.customPanelColor = snapColor
        } else {
            self.customPanelColor = .defaultDarkBlue
        }

        let savedOpacity = defaults.object(forKey: Keys.customPanelOpacity) as? Double
            ?? snapshot?.customPanelOpacity
            ?? 0.88
        self.customPanelOpacity = max(0.35, min(1.0, savedOpacity))

        self.showSystemItemsInLayout = defaults.object(forKey: Keys.showSystemItemsInLayout) as? Bool
            ?? snapshot?.showSystemItemsInLayout
            ?? false

        let savedForever = defaults.stringArray(forKey: Keys.foreverHiddenIDs)
            ?? snapshot?.foreverHiddenIDs
            ?? []
        self.foreverHiddenIDs = Set(savedForever)

        let rawModes = (defaults.dictionary(forKey: Keys.itemLayoutModes) as? [String: String])
            ?? snapshot?.itemLayoutModes
            ?? [:]
        var parsedModes: [String: MenuBarItemVisibility] = [:]
        for (k, v) in rawModes {
            if let mode = MenuBarItemVisibility(rawValue: v) {
                parsedModes[k] = mode
            }
        }
        self.itemLayoutModes = parsedModes

        if #available(macOS 13.0, *) {
            self.launchAtLogin = SMAppService.mainApp.status == .enabled
        } else {
            self.launchAtLogin = defaults.bool(forKey: Keys.launchAtLogin)
        }

        self.isBootstrapping = false
        scheduleSaveSnapshot()
    }

    func setLayoutMode(_ mode: MenuBarItemVisibility, for bundleID: String, stableIdentifiers: [String] = []) {
        if itemLayoutModes[bundleID] != mode {
            itemLayoutModes[bundleID] = mode
        }
        var updatedForever = foreverHiddenIDs
        switch mode {
        case .foreverHidden:
            updatedForever.insert(bundleID)
            for sid in stableIdentifiers { updatedForever.insert(sid) }
        case .alwaysVisible, .aggregated:
            updatedForever.remove(bundleID)
            for sid in stableIdentifiers { updatedForever.remove(sid) }
        }
        if updatedForever != foreverHiddenIDs {
            foreverHiddenIDs = updatedForever
        }
    }

    func savedLayoutMode(for bundleID: String) -> MenuBarItemVisibility? {
        itemLayoutModes[bundleID]
    }

    func statusIconImage() -> NSImage {
        if let cached = cachedStatusIcon {
            return cached
        }
        let result: NSImage
        if iconStyle == .custom, let data = customIconData, let img = NSImage(data: data) {
            let resized = NSImage(size: NSSize(width: 18, height: 18))
            resized.lockFocus()
            img.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18), from: .zero, operation: .sourceOver, fraction: 1.0)
            resized.unlockFocus()
            resized.isTemplate = false
            result = resized
        } else {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            let img = NSImage(systemSymbolName: iconStyle.symbolName, accessibilityDescription: "WLP MenuBar")?
                .withSymbolConfiguration(config) ?? NSImage(size: NSSize(width: 18, height: 18))
            img.isTemplate = true
            result = img
        }
        cachedStatusIcon = result
        return result
    }

    /// Coalesces & writes settings snapshot asynchronously off the main thread (0ms UI blocking during slider drags or clicks).
    private func scheduleSaveSnapshot() {
        pendingSaveWork?.cancel()
        let snap = PersistedSettingsSnapshot(
            triggerMode: triggerMode.rawValue,
            autoHideDelay: autoHideDelay,
            spacingPreset: spacingPreset.rawValue,
            iconStyle: iconStyle.rawValue,
            panelLocked: panelLocked,
            panelBackgroundStyle: panelBackgroundStyle.rawValue,
            customPanelColor: customPanelColor,
            customPanelOpacity: customPanelOpacity,
            showSystemItemsInLayout: showSystemItemsInLayout,
            foreverHiddenIDs: Array(foreverHiddenIDs),
            itemLayoutModes: itemLayoutModes.mapValues { $0.rawValue }
        )
        let url = backupFileURL
        let work = DispatchWorkItem {
            if let data = try? JSONEncoder().encode(snap) {
                try? data.write(to: url, options: .atomic)
            }
        }
        pendingSaveWork = work
        ioQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func flushNow() {
        pendingSaveWork?.perform()
        pendingSaveWork?.cancel()
        pendingSaveWork = nil
    }

    private static func loadBackupSnapshot() -> PersistedSettingsSnapshot? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let url = appSupport.appendingPathComponent("WLP MenuBar/settings.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PersistedSettingsSnapshot.self, from: data)
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                // Ignore duplicate registration state error
            }
        }
    }

    private static func detectCurrentSpacingPreset() -> MenuBarSpacingPreset {
        var exists: DarwinBoolean = false
        let padding = CFPreferencesGetAppIntegerValue("NSStatusItemSelectionPadding" as CFString, kCFPreferencesAnyApplication, &exists)
        guard exists.boolValue else { return .systemDefault }
        if padding <= 2 { return .compact }
        if padding <= 4 { return .small }
        if padding <= 8 { return .medium }
        return .systemDefault
    }

    private func applyMenuBarSpacing(_ preset: MenuBarSpacingPreset) {
        let spacingKey = "NSStatusItemSpacing" as CFString
        let paddingKey = "NSStatusItemSelectionPadding" as CFString
        if let spacing = preset.spacingValue, let padding = preset.selectionPaddingValue {
            CFPreferencesSetAppValue(spacingKey, NSNumber(value: spacing), kCFPreferencesAnyApplication)
            CFPreferencesSetAppValue(paddingKey, NSNumber(value: padding), kCFPreferencesAnyApplication)
        } else {
            CFPreferencesSetAppValue(spacingKey, nil, kCFPreferencesAnyApplication)
            CFPreferencesSetAppValue(paddingKey, nil, kCFPreferencesAnyApplication)
        }
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        restartControlCenterForSpacing()
    }

    func restartControlCenterForSpacing() {
        DispatchQueue.global(qos: .userInitiated).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            task.arguments = ["ControlCenter"]
            try? task.run()
            task.waitUntilExit()

            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                MenuBarHider.shared.hideHiddenItems(forceResnap: true)
                MenuBarScanner.shared.scanAsync(forceReloadApps: true) { items in
                    let hidden = items.filter { $0.isAggregatedHidden && !$0.isForeverHidden }
                    MenuBarCapturer.shared.captureItems(hidden, forceRefresh: true) {}
                }
            }
        }
    }
}

extension Notification.Name {
    static let wlpStatusIconDidChange = Notification.Name("com.wlp.menubar.statusIconDidChange")
    static let wlpItemsDidRefresh = Notification.Name("com.wlp.menubar.itemsDidRefresh")
    static let wlpPanelStyleDidChange = Notification.Name("com.wlp.menubar.panelStyleDidChange")
}
