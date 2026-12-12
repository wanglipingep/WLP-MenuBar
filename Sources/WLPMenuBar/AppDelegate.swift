import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var contextMenu: NSMenu!
    private var periodicScanTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Run as a pure menu bar utility (no Dock icon)
        NSApp.setActivationPolicy(.accessory)

        setupContextMenu()
        setupStatusBarAndPanel()
        setupWorkspaceObservers()

        // Start global triggers (blank-space click & 0.5s hover)
        MenuBarTriggerMonitor.shared.start()

        // Initial async scan & icon capture after status items settle
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            MenuBarScanner.shared.scanAsync(forceReloadApps: true) { items in
                MenuBarCapturer.shared.captureItems(items) {}
            }
        }

        // Gentle 30-second background sync (all heavy work runs off main thread and skips unchanged items)
        periodicScanTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { _ in
            guard !AggregatePanelController.shared.isVisible else { return }
            MenuBarScanner.shared.scanAsync { items in
                let hidden = items.filter { $0.isAggregatedHidden && !$0.isForeverHidden }
                MenuBarCapturer.shared.captureItems(hidden) {}
            }
        }

        // Show preferences window on launch so double-clicking the app gives immediate visual feedback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            if !PermissionManager.shared.hasAccessibility || !PermissionManager.shared.hasScreenRecording {
                PreferencesWindowController.shared.show(tab: .permissions)
            } else {
                PreferencesWindowController.shared.show(tab: .general)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        periodicScanTimer?.invalidate()
        MenuBarTriggerMonitor.shared.stop()
        // Restore menu bar icons before quitting so nothing stays hidden!
        MenuBarHider.shared.temporarilyRevealItems(autoHideAfter: 0)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        PreferencesWindowController.shared.show(tab: .general)
        return true
    }

    private func setupStatusBarAndPanel() {
        let hider = MenuBarHider.shared
        hider.setup()

        hider.onMainLeftClick = {
            AggregatePanelController.shared.toggle()
        }

        hider.onMainRightClick = { [weak self] _ in
            guard let self, let button = hider.mainStatusItem.button else { return }
            self.updateContextMenuStates()
            hider.mainStatusItem.menu = self.contextMenu
            button.performClick(nil)
            // Detach menu right after pop-up so left-click continues calling our custom action!
            DispatchQueue.main.async {
                hider.mainStatusItem.menu = nil
            }
        }

        AggregatePanelController.shared.onOpenPreferences = {
            PreferencesWindowController.shared.show(tab: .general)
        }
        AggregatePanelController.shared.onOpenLayoutPreferences = {
            PreferencesWindowController.shared.show(tab: .layout)
        }
    }

    private func setupContextMenu() {
        let menu = NSMenu(title: "WLP MenuBar")

        let togglePanelItem = NSMenuItem(title: "显示 / 隐藏聚合菜单栏", action: #selector(menuToggleAggregatePanel), keyEquivalent: "")
        togglePanelItem.target = self
        menu.addItem(togglePanelItem)

        let toggleRevealItem = NSMenuItem(title: "临时展开所有隐藏图标", action: #selector(menuToggleRevealAll), keyEquivalent: "")
        toggleRevealItem.tag = 101
        toggleRevealItem.target = self
        menu.addItem(toggleRevealItem)

        let refreshItem = NSMenuItem(title: "刷新图标", action: #selector(menuRefreshIcons), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        let generalItem = NSMenuItem(title: "通用设置...", action: #selector(menuOpenGeneral), keyEquivalent: ",")
        generalItem.target = self
        menu.addItem(generalItem)

        let layoutItem = NSMenuItem(title: "菜单栏布局...", action: #selector(menuOpenLayout), keyEquivalent: "")
        layoutItem.target = self
        menu.addItem(layoutItem)

        let permItem = NSMenuItem(title: "权限设置...", action: #selector(menuOpenPermissions), keyEquivalent: "")
        permItem.target = self
        menu.addItem(permItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 WLP MenuBar", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        self.contextMenu = menu
    }

    private func updateContextMenuStates() {
        if let revealItem = contextMenu.item(withTag: 101) {
            revealItem.title = MenuBarHider.shared.isTemporarilyRevealed
                ? "立即隐藏折叠区域图标"
                : "临时展开所有隐藏图标"
        }
    }

    private func setupWorkspaceObservers() {
        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(self, selector: #selector(workspaceDidLaunchApp(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(workspaceDidChange), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(workspaceDidChange), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(workspaceDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func workspaceDidLaunchApp(_ notification: Notification) {
        let launchedBundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            MenuBarScanner.shared.scanAsync(forceReloadApps: true) { items in
                let hidden = items.filter { $0.isAggregatedHidden && !$0.isForeverHidden }
                MenuBarCapturer.shared.captureItems(hidden) {}

                guard let bid = launchedBundleID else { return }
                let canonicalID = AllowedMenuBarAppsProvider.shared.canonicalApp(for: bid)?.primaryBundleID ?? bid
                guard let desired = AppSettings.shared.savedLayoutMode(for: canonicalID),
                      let liveItem = items.first(where: { $0.bundleIdentifier == canonicalID || $0.bundleIdentifier == bid }) else {
                    return
                }
                let wantsVisible = (desired == .alwaysVisible)
                let isCurrentlyVisible = !liveItem.isAggregatedHidden
                if wantsVisible != isCurrentlyVisible {
                    MenuBarClicker.shared.moveItem(liveItem, toVisible: wantsVisible) {}
                }
            }
        }
    }

    @objc private func workspaceDidChange() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            MenuBarScanner.shared.scanAsync { items in
                let hidden = items.filter { $0.isAggregatedHidden && !$0.isForeverHidden }
                MenuBarCapturer.shared.captureItems(hidden) {}
            }
        }
    }

    @objc private func menuToggleAggregatePanel() {
        AggregatePanelController.shared.toggle()
    }

    @objc private func menuToggleRevealAll() {
        MenuBarHider.shared.toggleTemporaryReveal()
    }

    @objc private func menuRefreshIcons() {
        MenuBarCapturer.shared.clearCache()
        MenuBarScanner.shared.resetCaches()
        MenuBarScanner.shared.scanAsync(forceReloadApps: true) { items in
            MenuBarCapturer.shared.captureItems(items, forceRefresh: true) {}
        }
    }

    @objc private func menuOpenGeneral() {
        PreferencesWindowController.shared.show(tab: .general)
    }

    @objc private func menuOpenLayout() {
        PreferencesWindowController.shared.show(tab: .layout)
    }

    @objc private func menuOpenPermissions() {
        PreferencesWindowController.shared.show(tab: .permissions)
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }
}
