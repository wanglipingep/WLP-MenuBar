import Cocoa

/// Manages WLP MenuBar's visible status icon and the invisible wide spacer NSStatusItem
/// that pushes icons to the left of the divider off-screen (identical to iBar's macOS <= 26 architecture).
final class MenuBarHider: NSObject {
    static let shared = MenuBarHider()

    static let mainAutosaveName = "WLPMenuBarStatusItem"
    static let spacerAutosaveName = "WLPNormalHiddenStatusItem"

    private let spacerHiddenLength: CGFloat = 5000

    private(set) var mainStatusItem: NSStatusItem!
    private(set) var normalHiddenSpacer: NSStatusItem?

    private(set) var isTemporarilyRevealed: Bool = false
    private var autoHideTimer: Timer?

    var onMainLeftClick: (() -> Void)?
    var onMainRightClick: ((NSEvent) -> Void)?
    var onHidingStateChanged: (() -> Void)?

    private override init() {
        super.init()
    }

    func setup() {
        let defaults = UserDefaults.standard
        let mainPosKey = "NSStatusItem Preferred Position \(Self.mainAutosaveName)"
        let spacerPosKey = "NSStatusItem Preferred Position \(Self.spacerAutosaveName)"

        if defaults.object(forKey: mainPosKey) == nil {
            defaults.set(220, forKey: mainPosKey)
        }
        let mainPos = defaults.integer(forKey: mainPosKey)
        defaults.set(max(mainPos, 100), forKey: spacerPosKey)
        defaults.synchronize()

        // 1. Create the main visible WLP MenuBar icon
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = Self.mainAutosaveName
        item.behavior = [.removalAllowed]
        if let button = item.button {
            button.image = AppSettings.shared.statusIconImage()
            button.imagePosition = .imageOnly
            button.toolTip = "WLP MenuBar (左键聚合面板 · 右键菜单 · ⌘拖拽调整位置)"
            button.target = self
            button.action = #selector(handleMainButtonClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        mainStatusItem = item

        // 2. Create the hidden spacer item immediately to the left of mainStatusItem
        createSpacerItem(hidden: true)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateMainStatusIcon),
            name: .wlpStatusIconDidChange,
            object: nil
        )
    }

    @objc func updateMainStatusIcon() {
        mainStatusItem?.button?.image = AppSettings.shared.statusIconImage()
    }

    private func createSpacerItem(hidden: Bool) {
        if let existing = normalHiddenSpacer {
            NSStatusBar.system.removeStatusItem(existing)
            normalHiddenSpacer = nil
        }

        syncSpacerPreferredPosition()

        let spacer = NSStatusBar.system.statusItem(withLength: hidden ? spacerHiddenLength : 0)
        spacer.autosaveName = Self.spacerAutosaveName
        spacer.isVisible = hidden
        if let button = spacer.button {
            button.title = ""
            button.image = nil
            button.isEnabled = false
        }
        normalHiddenSpacer = spacer
    }

    /// Ensures the spacer's Preferred Position is synced right next to (left of) mainStatusItem.
    private func syncSpacerPreferredPosition() {
        let defaults = UserDefaults.standard
        let mainPosKey = "NSStatusItem Preferred Position \(Self.mainAutosaveName)"
        let spacerPosKey = "NSStatusItem Preferred Position \(Self.spacerAutosaveName)"
        let mainPos = defaults.integer(forKey: mainPosKey)
        if mainPos > 0 {
            // In macOS NSStatusBar, larger Preferred Position = further LEFT from right edge.
            // Setting spacer position slightly >= mainPos places it immediately to the left of mainStatusItem.
            defaults.set(mainPos + 1, forKey: spacerPosKey)
            defaults.synchronize()
        }
    }

    func hideHiddenItems() {
        autoHideTimer?.invalidate()
        autoHideTimer = nil
        isTemporarilyRevealed = false

        syncSpacerPreferredPosition()
        if let spacer = normalHiddenSpacer {
            spacer.length = spacerHiddenLength
            spacer.isVisible = true
        } else {
            createSpacerItem(hidden: true)
        }
        onHidingStateChanged?()
    }

    /// Temporarily reveals hidden icons in the system menu bar and schedules auto-hide after configured delay.
    func temporarilyRevealItems(autoHideAfter seconds: TimeInterval? = nil) {
        autoHideTimer?.invalidate()
        autoHideTimer = nil
        isTemporarilyRevealed = true

        if let spacer = normalHiddenSpacer {
            spacer.length = 0
            spacer.isVisible = false
        }
        onHidingStateChanged?()

        let delay = seconds ?? AppSettings.shared.autoHideDelay
        if delay > 0 {
            scheduleAutoHide(after: delay)
        }
    }

    func scheduleAutoHide(after seconds: TimeInterval) {
        autoHideTimer?.invalidate()
        autoHideTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.hideHiddenItems()
        }
    }

    func cancelAutoHideTimer() {
        autoHideTimer?.invalidate()
        autoHideTimer = nil
    }

    func toggleTemporaryReveal() {
        if isTemporarilyRevealed {
            hideHiddenItems()
        } else {
            temporarilyRevealItems()
        }
    }

    /// Screen frame of WLP's main status item in AppKit coordinates (bottom-left origin).
    var mainStatusItemScreenFrame: NSRect? {
        guard let window = mainStatusItem?.button?.window else { return nil }
        return window.frame
    }

    /// Screen frame of WLP's main status item in Quartz CG coordinates (top-left origin of primary display).
    var mainStatusItemCGFrame: CGRect? {
        guard let nsFrame = mainStatusItemScreenFrame,
              let primaryScreen = NSScreen.screens.first else {
            return nil
        }
        let primaryHeight = primaryScreen.frame.height
        return CGRect(
            x: nsFrame.origin.x,
            y: primaryHeight - nsFrame.origin.y - nsFrame.height,
            width: nsFrame.width,
            height: nsFrame.height
        )
    }

    var mainStatusItemWindowID: CGWindowID? {
        guard let winNum = mainStatusItem?.button?.window?.windowNumber,
              winNum > 0,
              let wid = CGWindowID(exactly: winNum) else {
            return nil
        }
        return wid
    }

    var spacerWindowID: CGWindowID? {
        guard let winNum = normalHiddenSpacer?.button?.window?.windowNumber,
              winNum > 0,
              let wid = CGWindowID(exactly: winNum) else {
            return nil
        }
        return wid
    }

    @objc private func handleMainButtonClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            onMainLeftClick?()
            return
        }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            onMainRightClick?(event)
        } else {
            onMainLeftClick?()
        }
    }
}
