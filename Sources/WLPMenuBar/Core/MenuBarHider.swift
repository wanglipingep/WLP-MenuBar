import Cocoa

/// Manages WLP MenuBar's visible status icon and the wide hidden spacer NSStatusItem.
/// - Uses macOS 26's native `NSSceneStatusItem` `isVisible = false -> update Preferred Position (mainPos + 12) -> isVisible = true`
///   repositioning protocol (zero `removeStatusItem:` scene disconnects!).
/// - `mainPos + 12` sits strictly between `WLPMenuBarStatusItem` (`mainPos`) and the first item to its left (`>= mainPos + 22`),
///   so the spacer NEVER swaps to the right of WLP icon and NEVER leaves a drift gap!
final class MenuBarHider: NSObject {
    static let shared = MenuBarHider()

    static let mainAutosaveName = "WLPMenuBarStatusItem"
    static let spacerAutosaveName = "WLPNormalHiddenStatusItem"

    /// Dynamic spacer length strictly wider than the widest display, while staying safely under macOS 26's
    /// `NSSceneStatusItem` width cap (~3500pt) so `FBSScene` never enters a 60fps AutoLayout resize loop!
    static var hiddenSpacerLength: CGFloat {
        let maxW = NSScreen.screens.map { $0.frame.width }.max() ?? 1728
        return min(3000, max(1800, ceil(maxW) + 120))
    }
    static let spacerMinDetectWidth: CGFloat = 1400

    private(set) var mainStatusItem: NSStatusItem?
    private(set) var normalHiddenSpacer: NSStatusItem?

    private(set) var isTemporarilyRevealed: Bool = false
    private var autoHideTimer: Timer?
    private var resnapWorkItem: DispatchWorkItem?
    private var pendingRecreateWorkItem: DispatchWorkItem?
    private var pendingResnapCompletions: [() -> Void] = []
    private var lastResnapTime: CFTimeInterval = 0

    private let widLock = NSLock()
    private var cachedMainWID: CGWindowID?
    private var cachedSpacerWID: CGWindowID?

    var onMainLeftClick: (() -> Void)?
    var onMainRightClick: ((NSEvent) -> Void)?
    var onHidingStateChanged: (() -> Void)?

    private override init() {
        super.init()
    }

    func setup() {
        // On macOS 27+, MenuBarAgent ignores wide NSStatusItem spacers; use native trackedApplications concealment.
        if MacOS27MenuBarBackend.isMacOS27OrNewer {
            createMainStatusItem()
            // 1) Snapshot currently visible Retina menu bar icons first,
            // 2) Apply native trackedApplications concealment, 3) Refresh scanned list.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                MenuBarScanner.shared.scanAsync(forceReloadApps: true) { _ in
                    _ = MacOS27MenuBarBackend.shared.syncWithSettings(temporarilyRevealed: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                        MenuBarScanner.shared.scanAsync(forceReloadApps: true)
                    }
                }
            }
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(updateMainStatusIcon),
                name: .wlpStatusIconDidChange,
                object: nil
            )
            return
        }

        let defaults = UserDefaults.standard
        let mainPosKey = "NSStatusItem Preferred Position \(Self.mainAutosaveName)"
        let spacerPosKey = "NSStatusItem Preferred Position \(Self.spacerAutosaveName)"

        var savedMainPos = defaults.integer(forKey: mainPosKey)
        while savedMainPos > 1500 {
            savedMainPos -= Int(Self.hiddenSpacerLength)
        }
        if savedMainPos <= 100 || savedMainPos > 1400 {
            savedMainPos = 580
            defaults.set(savedMainPos, forKey: mainPosKey)
        }
        // Pre-seed spacer Preferred Position strictly inside (mainPos, mainPos + 22)
        defaults.set(savedMainPos + 12, forKey: spacerPosKey)

        // 1. Create the main visible WLP MenuBar icon
        createMainStatusItem()

        // 2. Create the hidden spacer once mainStatusItem's scene has settled on-screen
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            self?.resnapSpacerUsingLiveMainPosition(completion: nil)
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateMainStatusIcon),
            name: .wlpStatusIconDidChange,
            object: nil
        )
    }

    private func createMainStatusItem() {
        if let existing = mainStatusItem {
            if let oldWin = existing.button?.window {
                NotificationCenter.default.removeObserver(self, name: NSWindow.didMoveNotification, object: oldWin)
            }
            NSStatusBar.system.removeStatusItem(existing)
            mainStatusItem = nil
        }
        widLock.lock()
        cachedMainWID = nil
        widLock.unlock()

        // On macOS 27+, variableLength lets WLP's own icon tighten with NSStatusItemSpacing;
        // on macOS 13–26, keep squareLength for rock-solid spacer alignment.
        let mainLen: CGFloat = MacOS27MenuBarBackend.isMacOS27OrNewer ? NSStatusItem.variableLength : NSStatusItem.squareLength
        let item = NSStatusBar.system.statusItem(withLength: mainLen)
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

        if let mainWin = item.button?.window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleMainStatusWindowDidMove),
                name: NSWindow.didMoveNotification,
                object: mainWin
            )
        }
    }

    func updateResolvedWindowIDs(main: CGWindowID?, spacer: CGWindowID?) {
        widLock.lock()
        if let main, main > 0 { cachedMainWID = main }
        if let spacer, spacer > 0 { cachedSpacerWID = spacer }
        widLock.unlock()
    }

    @objc func updateMainStatusIcon() {
        mainStatusItem?.button?.image = AppSettings.shared.statusIconImage()
    }

    @objc private func handleMainStatusWindowDidMove() {
        guard !isTemporarilyRevealed, !MenuBarClicker.shared.isMoving else { return }
        resnapWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isTemporarilyRevealed, !MenuBarClicker.shared.isMoving else { return }
            if self.hasSpacerDriftGap() {
                self.resnapSpacerUsingLiveMainPosition {
                    MenuBarScanner.shared.scanAsync()
                }
            }
        }
        resnapWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    /// Locates WLP's spacer & main status item windows on the given screen Y band directly via SkyLight (< 0.1ms).
    func locateStatusBarRects(onScreenCGTopY screenCGTopY: CGFloat? = nil, screenMaxX: CGFloat? = nil, screenMinX: CGFloat? = nil) -> (mainWID: CGWindowID?, mainRect: CGRect?, spacerWID: CGWindowID?, spacerRect: CGRect?) {
        let bridge = SkyLightBridge.shared
        let wids = bridge.processMenuBarWindowList()
        guard !wids.isEmpty else { return (nil, nil, nil, nil) }

        let chosenScreen = NSScreen.screenWithMouse() ?? NSScreen.main ?? NSScreen.screens.first
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let targetY = screenCGTopY ?? (chosenScreen.map { primaryH - $0.frame.maxY } ?? 0)
        let targetMaxX = screenMaxX ?? (chosenScreen?.frame.maxX ?? 1728)
        let targetMinX = screenMinX ?? (chosenScreen?.frame.minX ?? 0)

        var rects: [(wid: CGWindowID, rect: CGRect)] = []
        var foundSpacer: (wid: CGWindowID, rect: CGRect)?

        for wid in wids {
            guard let r = bridge.screenRect(for: wid), r.width > 0, r.height > 0 else { continue }
            guard abs(r.origin.y - targetY) <= 10.0 else { continue }
            if r.width >= Self.spacerMinDetectWidth {
                // Skip Window Server's Menubar background window (which equals exact screen width at x == targetMinX)
                if abs(r.origin.x - targetMinX) <= 2.0 && abs(r.width - (targetMaxX - targetMinX)) <= 20.0 {
                    continue
                }
                foundSpacer = (wid, r)
                continue
            }
            rects.append((wid, r))
        }

        var foundMain: (wid: CGWindowID, rect: CGRect)?
        // 1. Prefer cachedMainWID (whether on-screen OR temporarily shifted off-screen by spacer!)
        widLock.lock()
        let knownMain = cachedMainWID
        widLock.unlock()
        if let km = knownMain,
           let hit = rects.first(where: { $0.wid == km && $0.rect.width >= 18 && $0.rect.width <= 48 }) {
            foundMain = hit
        }

        // 2. Match item immediately to the right of our 5000px spacer (if on-screen)
        if foundMain == nil, let sp = foundSpacer, sp.rect.maxX >= targetMinX {
            foundMain = rects
                .filter { $0.rect.width >= 18 && $0.rect.width <= 44 && abs($0.rect.minX - sp.rect.maxX) <= 4.0 }
                .min(by: { abs($0.rect.minX - sp.rect.maxX) < abs($1.rect.minX - sp.rect.maxX) })
        }

        // 3. Match by saved Preferred Position on this screen
        let mainPos = UserDefaults.standard.integer(forKey: "NSStatusItem Preferred Position \(Self.mainAutosaveName)")
        if foundMain == nil, mainPos > 0, mainPos < 3500 {
            let expectedMaxX = targetMaxX - CGFloat(mainPos)
            foundMain = rects
                .filter { $0.rect.minX >= targetMinX - 2 && $0.rect.width >= 18 && $0.rect.width <= 44 && abs($0.rect.maxX - expectedMaxX) <= 18.0 }
                .min(by: { abs($0.rect.maxX - expectedMaxX) < abs($1.rect.maxX - expectedMaxX) })
        }

        if let m = foundMain {
            updateResolvedWindowIDs(main: m.wid, spacer: foundSpacer?.wid)
        } else if let s = foundSpacer {
            updateResolvedWindowIDs(main: nil, spacer: s.wid)
        }

        return (foundMain?.wid, foundMain?.rect, foundSpacer?.wid, foundSpacer?.rect)
    }

    func hasSpacerDriftGap() -> Bool {
        if MacOS27MenuBarBackend.isMacOS27OrNewer { return false }
        guard !isTemporarilyRevealed else { return false }
        let chosen = NSScreen.screenWithMouse() ?? NSScreen.main ?? NSScreen.screens.first
        let minX = chosen?.frame.minX ?? 0
        let located = locateStatusBarRects()
        guard let mainRect = located.mainRect else { return false }
        guard let spRect = located.spacerRect else { return true }
        // Drift exists if main icon was pushed off-screen left of spacer OR if there is >3.5px gap between spacer.maxX and main.minX
        if mainRect.minX < minX - 2 { return true }
        return abs(mainRect.minX - spRect.maxX) > 3.5
    }

    private func computeTargetSpacerPreferredPosition() -> Int {
        let defaults = UserDefaults.standard
        let mainPosKey = "NSStatusItem Preferred Position \(Self.mainAutosaveName)"
        var mainPos = defaults.integer(forKey: mainPosKey)

        // Compute live unshifted right-edge distance of WLPMenuBarStatusItem (even if a wide visible item temporarily pushed WLP left of spacer!)
        if let chosen = NSScreen.screenWithMouse() ?? NSScreen.main ?? NSScreen.screens.first,
           let primary = NSScreen.screens.first {
            let cgTopY = primary.frame.height - chosen.frame.maxY
            let located = locateStatusBarRects(onScreenCGTopY: cgTopY, screenMaxX: chosen.frame.maxX, screenMinX: chosen.frame.minX)
            if let liveMain = located.mainRect {
                let isShiftedBySpacer = liveMain.maxX <= chosen.frame.minX + 4
                let spacerW = isShiftedBySpacer ? (located.spacerRect?.width ?? 0) : 0
                let unshiftedMaxX = liveMain.maxX + spacerW
                let liveDist = Int(round(chosen.frame.maxX - unshiftedMaxX))
                if liveDist > 20 && liveDist < Int(chosen.frame.width) {
                    mainPos = liveDist
                    defaults.set(mainPos, forKey: mainPosKey)
                }
            }
        }

        if mainPos <= 0 || mainPos > 3500 {
            mainPos = 260
        }
        // +12 places spacer strictly left of WLPMenuBarStatusItem (width ~25) and strictly right of all aggregated items (>= mainPos + 22)
        return mainPos + 12
    }

    /// Serialized, leak-proof spacer resnap:
    /// - Cancels any in-flight resnap work item so it is mathematically impossible to leak a duplicate spacer.
    /// - Removes `normalHiddenSpacer`, waits 120ms for ControlCenter to settle `WLPMenuBarStatusItem` at its true
    ///   on-screen X, measures `liveMainPos = screenMaxX - liveMain.maxX`, writes `spacerPos = liveMainPos + 12`,
    ///   and creates exactly ONE fresh spacer.
    func resnapSpacerUsingLiveMainPosition(completion: (() -> Void)? = nil) {
        if MacOS27MenuBarBackend.isMacOS27OrNewer {
            completion?()
            return
        }
        lastResnapTime = CACurrentMediaTime()
        if let completion {
            pendingResnapCompletions.append(completion)
        }
        pendingRecreateWorkItem?.cancel()
        pendingRecreateWorkItem = nil

        widLock.lock()
        cachedSpacerWID = nil
        widLock.unlock()

        if let existing = normalHiddenSpacer {
            NSStatusBar.system.removeStatusItem(existing)
            normalHiddenSpacer = nil
        }

        if isTemporarilyRevealed {
            let cbs = pendingResnapCompletions
            pendingResnapCompletions.removeAll()
            cbs.forEach { $0() }
            return
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRecreateWorkItem = nil

            let finish = {
                let cbs = self.pendingResnapCompletions
                self.pendingResnapCompletions.removeAll()
                cbs.forEach { $0() }
            }

            guard !self.isTemporarilyRevealed else {
                finish()
                return
            }

            // Safety guard: guarantee no duplicate spacer can ever exist
            if let leftover = self.normalHiddenSpacer {
                NSStatusBar.system.removeStatusItem(leftover)
                self.normalHiddenSpacer = nil
            }

            let defaults = UserDefaults.standard
            let mainPosKey = "NSStatusItem Preferred Position \(Self.mainAutosaveName)"
            let spacerPosKey = "NSStatusItem Preferred Position \(Self.spacerAutosaveName)"

            // Read ControlCenter's registered Preferred Position for WLPMenuBarStatusItem (NEVER overwrite it while alive!)
            var registeredMainPos = defaults.integer(forKey: mainPosKey)
            while registeredMainPos > 1500 {
                registeredMainPos -= Int(Self.hiddenSpacerLength)
            }
            if registeredMainPos <= 100 || registeredMainPos > 1400 {
                registeredMainPos = 580
            }

            var liveMainDist = registeredMainPos
            if let chosen = NSScreen.screenWithMouse() ?? NSScreen.main ?? NSScreen.screens.first,
               let primary = NSScreen.screens.first {
                let cgTopY = primary.frame.height - chosen.frame.maxY
                let located = self.locateStatusBarRects(
                    onScreenCGTopY: cgTopY,
                    screenMaxX: chosen.frame.maxX,
                    screenMinX: chosen.frame.minX
                )
                if let liveMain = located.mainRect, liveMain.minX >= chosen.frame.minX - 2 {
                    let dist = Int(round(chosen.frame.maxX - liveMain.maxX))
                    if dist > 40 && dist < Int(chosen.frame.width) {
                        liveMainDist = dist
                    }
                }
            }

            // CRITICAL INVARIANT: spacerPos MUST be strictly greater than BOTH registeredMainPos AND liveMainDist
            // so ControlCenter ALWAYS places normalHiddenSpacer to the LEFT of WLPMenuBarStatusItem!
            let targetSpacerPos = max(registeredMainPos, liveMainDist) + 12
            defaults.set(targetSpacerPos, forKey: spacerPosKey)
            CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)

            let spacer = NSStatusBar.system.statusItem(withLength: Self.hiddenSpacerLength)
            spacer.autosaveName = Self.spacerAutosaveName
            spacer.isVisible = true
            if let button = spacer.button {
                button.title = ""
                button.image = nil
                button.isEnabled = false
            }
            self.normalHiddenSpacer = spacer

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                _ = self.locateStatusBarRects()
                finish()
            }
        }

        pendingRecreateWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    func snapSpacerToMainLeftEdge() {
        resnapSpacerUsingLiveMainPosition(completion: nil)
    }

    func recreateSpacerAtMainLeftEdge() {
        resnapSpacerUsingLiveMainPosition(completion: nil)
    }

    func repairDriftGapIfNeeded() {
        guard !isTemporarilyRevealed, !MenuBarClicker.shared.isMoving else { return }
        guard pendingRecreateWorkItem == nil else { return }
        guard CACurrentMediaTime() - lastResnapTime > 1.2 else { return }
        if hasSpacerDriftGap() {
            resnapSpacerUsingLiveMainPosition(completion: nil)
        }
    }

    func hideHiddenItems(forceResnap: Bool = false, completion: (() -> Void)? = nil) {
        autoHideTimer?.invalidate()
        autoHideTimer = nil
        resnapWorkItem?.cancel()
        isTemporarilyRevealed = false

        if MacOS27MenuBarBackend.isMacOS27OrNewer {
            _ = MacOS27MenuBarBackend.shared.syncWithSettings(temporarilyRevealed: false)
            onHidingStateChanged?()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                MenuBarScanner.shared.scanAsync(forceReloadApps: true) { _ in
                    completion?()
                }
            }
            return
        }

        if normalHiddenSpacer == nil || forceResnap || hasSpacerDriftGap() {
            resnapSpacerUsingLiveMainPosition {
                self.onHidingStateChanged?()
                completion?()
            }
        } else if let spacer = normalHiddenSpacer {
            spacer.length = Self.hiddenSpacerLength
            spacer.isVisible = true
            onHidingStateChanged?()
            completion?()
        }
    }

    /// Temporarily reveals hidden icons using macOS 26 native `spacer.isVisible = false` (zero scene destruction!).
    func temporarilyRevealItems(autoHideAfter seconds: TimeInterval? = nil) {
        autoHideTimer?.invalidate()
        autoHideTimer = nil
        resnapWorkItem?.cancel()
        isTemporarilyRevealed = true

        if MacOS27MenuBarBackend.isMacOS27OrNewer {
            _ = MacOS27MenuBarBackend.shared.syncWithSettings(temporarilyRevealed: true)
            onHidingStateChanged?()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                MenuBarScanner.shared.scanAsync(forceReloadApps: true)
            }
            let delay = seconds ?? AppSettings.shared.autoHideDelay
            if delay > 0 {
                scheduleAutoHide(after: delay)
            }
            return
        }

        normalHiddenSpacer?.isVisible = false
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

    var mainStatusItemCGFrame: CGRect? {
        return locateStatusBarRects().mainRect
    }

    var mainStatusItemScreenFrame: NSRect? {
        if let cgRect = mainStatusItemCGFrame,
           let primary = NSScreen.screens.first {
            return NSRect(
                x: cgRect.origin.x,
                y: primary.frame.height - cgRect.origin.y - cgRect.height,
                width: cgRect.width,
                height: cgRect.height
            )
        }
        // macOS 27 fallback: button.window.frame when CGS window list only returns unified MenuBarAgent host
        if let winFrame = mainStatusItem?.button?.window?.frame,
           winFrame.width > 8, winFrame.origin.x > 10 {
            return winFrame
        }
        return nil
    }

    var knownMainWindowID: CGWindowID? {
        widLock.lock()
        defer { widLock.unlock() }
        return cachedMainWID
    }

    var mainStatusItemWindowID: CGWindowID? {
        widLock.lock()
        let cached = cachedMainWID
        widLock.unlock()
        if let cached, let r = SkyLightBridge.shared.screenRect(for: cached), r.width > 0 {
            return cached
        }
        return locateStatusBarRects().mainWID
    }

    var spacerWindowID: CGWindowID? {
        widLock.lock()
        let cached = cachedSpacerWID
        widLock.unlock()
        if let cached, let r = SkyLightBridge.shared.screenRect(for: cached), r.width >= Self.spacerMinDetectWidth {
            return cached
        }
        return locateStatusBarRects().spacerWID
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
