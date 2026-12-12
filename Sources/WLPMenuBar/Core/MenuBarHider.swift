import Cocoa

/// Manages WLP MenuBar's visible status icon and the invisible wide spacer NSStatusItem.
/// Matches iBar's exact `newHideAllIconAfter:` behavior: recreates the 5000px spacer right at
/// `mainPos + 1` whenever hiding so there is NEVER a drift gap between the visible WLP icon
/// and the hidden spacer!
final class MenuBarHider: NSObject {
    static let shared = MenuBarHider()

    static let mainAutosaveName = "WLPMenuBarStatusItem"
    static let spacerAutosaveName = "WLPNormalHiddenStatusItem"

    private let spacerHiddenLength: CGFloat = 5000

    private(set) var mainStatusItem: NSStatusItem!
    private(set) var normalHiddenSpacer: NSStatusItem?

    private(set) var isTemporarilyRevealed: Bool = false
    private var autoHideTimer: Timer?
    private var resnapWorkItem: DispatchWorkItem?

    var onMainLeftClick: (() -> Void)?
    var onMainRightClick: ((NSEvent) -> Void)?
    var onHidingStateChanged: (() -> Void)?

    private override init() {
        super.init()
    }

    func setup() {
        let defaults = UserDefaults.standard
        let mainPosKey = "NSStatusItem Preferred Position \(Self.mainAutosaveName)"

        if defaults.object(forKey: mainPosKey) == nil {
            defaults.set(220, forKey: mainPosKey)
            defaults.synchronize()
        }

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

        // Observe when user Cmd-drags WLPMenuBarStatusItem so spacer automatically re-snaps to its left edge
        if let mainWin = item.button?.window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleMainStatusWindowDidMove),
                name: NSWindow.didMoveNotification,
                object: mainWin
            )
        }

        // 2. Create the hidden spacer snapped immediately to the left of mainStatusItem
        recreateSpacerAtMainLeftEdge()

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

    @objc private func handleMainStatusWindowDidMove() {
        guard !isTemporarilyRevealed else { return }
        resnapWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isTemporarilyRevealed else { return }
            self.recreateSpacerAtMainLeftEdge()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                MenuBarScanner.shared.scanAsync()
            }
        }
        resnapWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    /// Removes and recreates `normalHiddenSpacer` with `Preferred Position = mainPos + 1`
    /// so macOS NSStatusBar ALWAYS snaps it directly against the left edge of `mainStatusItem` (zero gap!).
    private func recreateSpacerAtMainLeftEdge() {
        if let existing = normalHiddenSpacer {
            NSStatusBar.system.removeStatusItem(existing)
            normalHiddenSpacer = nil
        }

        let defaults = UserDefaults.standard
        let mainPosKey = "NSStatusItem Preferred Position \(Self.mainAutosaveName)"
        let spacerPosKey = "NSStatusItem Preferred Position \(Self.spacerAutosaveName)"
        let mainPos = defaults.integer(forKey: mainPosKey)
        let targetSpacerPos = max(mainPos + 1, 50)
        defaults.set(targetSpacerPos, forKey: spacerPosKey)
        defaults.synchronize()

        let spacer = NSStatusBar.system.statusItem(withLength: spacerHiddenLength)
        spacer.autosaveName = Self.spacerAutosaveName
        spacer.isVisible = true
        if let button = spacer.button {
            button.title = ""
            button.image = nil
            button.isEnabled = false
        }
        normalHiddenSpacer = spacer
    }

    func hideHiddenItems() {
        autoHideTimer?.invalidate()
        autoHideTimer = nil
        resnapWorkItem?.cancel()
        isTemporarilyRevealed = false

        // Always recreate spacer snapped right to mainPos + 1 (exact iBar newHideAllIconAfter: fix!)
        recreateSpacerAtMainLeftEdge()
        onHidingStateChanged?()
    }

    /// Temporarily reveals hidden icons in the system menu bar and schedules auto-hide after configured delay.
    func temporarilyRevealItems(autoHideAfter seconds: TimeInterval? = nil) {
        autoHideTimer?.invalidate()
        autoHideTimer = nil
        resnapWorkItem?.cancel()
        isTemporarilyRevealed = true

        if let existing = normalHiddenSpacer {
            NSStatusBar.system.removeStatusItem(existing)
            normalHiddenSpacer = nil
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

    var mainStatusItemScreenFrame: NSRect? {
        guard let window = mainStatusItem?.button?.window else { return nil }
        return window.frame
    }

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
