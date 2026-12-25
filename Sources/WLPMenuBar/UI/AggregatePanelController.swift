import Cocoa
import SwiftUI

/// Custom non-activating NSPanel for the floating WLP MenuBar aggregation bar.
final class AggregateFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class AggregatePanelController: NSObject, ObservableObject {
    static let shared = AggregatePanelController()

    private var panel: AggregateFloatingPanel?
    private var hostingView: NSHostingView<AggregatePanelRootView>?
    private var autoCloseWorkItem: DispatchWorkItem?
    private var isMouseInsidePanel: Bool = false

    @Published private(set) var isVisible: Bool = false

    var onOpenPreferences: (() -> Void)?
    var onOpenLayoutPreferences: (() -> Void)?

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleItemsDidRefresh),
            name: .wlpItemsDidRefresh,
            object: nil
        )
    }

    @objc private func handleItemsDidRefresh() {
        guard isVisible else { return }
        DispatchQueue.main.async { [weak self] in
            self?.repositionAndResize(anchorX: nil)
        }
    }

    func toggle(anchorX: CGFloat? = nil) {
        if isVisible {
            hide()
        } else {
            show(anchorX: anchorX)
        }
    }

    func show(anchorX: CGFloat? = nil) {
        autoCloseWorkItem?.cancel()

        // Open INSTANTLY using cached aggregated items (0ms main-thread blocking!)
        ensurePanelCreated()
        repositionAndResize(anchorX: anchorX)

        guard let panel else { return }
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        } else {
            panel.orderFrontRegardless()
        }
        isVisible = true

        // Refresh items & capture any missing icons asynchronously in background
        let screen = NSScreen.screenWithMouse() ?? NSScreen.main ?? NSScreen.screens.first
        MenuBarScanner.shared.scanAsync(for: screen) { [weak self] items in
            let hiddenItems = items.filter { $0.isAggregatedHidden && !$0.isForeverHidden }
            self?.repositionAndResize(anchorX: anchorX)
            MenuBarCapturer.shared.captureItems(hiddenItems) {
                self?.repositionAndResize(anchorX: anchorX)
            }
        }
    }

    func hide() {
        autoCloseWorkItem?.cancel()
        guard let panel, panel.isVisible else {
            isVisible = false
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            panel.orderOut(nil)
            panel.alphaValue = 1
            self?.isVisible = false
        })
    }

    func containsScreenPoint(_ point: NSPoint) -> Bool {
        guard let panel, panel.isVisible else { return false }
        return panel.frame.insetBy(dx: -4, dy: -4).contains(point)
    }

    func handleMouseMoved(at screenPoint: NSPoint) {
        guard let panel, panel.isVisible else { return }
        let expanded = panel.frame.insetBy(dx: -10, dy: -16)
        let inside = expanded.contains(screenPoint)
        if inside {
            isMouseInsidePanel = true
            autoCloseWorkItem?.cancel()
        } else if isMouseInsidePanel && !AppSettings.shared.panelLocked {
            isMouseInsidePanel = false
            scheduleAutoClose(delay: 0.45)
        }
    }

    private func scheduleAutoClose(delay: TimeInterval) {
        autoCloseWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !AppSettings.shared.panelLocked, !self.isMouseInsidePanel else { return }
            self.hide()
        }
        autoCloseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func ensurePanelCreated() {
        if panel != nil { return }

        let p = AggregateFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = false
        p.hidesOnDeactivate = false

        let rootView = AggregatePanelRootView(
            scanner: MenuBarScanner.shared,
            settings: AppSettings.shared,
            onItemClick: { [weak self] item, isRightClick in
                if !AppSettings.shared.panelLocked {
                    self?.hide()
                }
                MenuBarClicker.shared.clickItem(item, rightClick: isRightClick)
            },
            onRefresh: { [weak self] in
                MenuBarCapturer.shared.clearCache()
                MenuBarScanner.shared.resetCaches()
                MenuBarScanner.shared.scanAsync(forceReloadApps: true) { items in
                    let hidden = items.filter { $0.isAggregatedHidden && !$0.isForeverHidden }
                    MenuBarCapturer.shared.captureItems(hidden, forceRefresh: true) {
                        self?.repositionAndResize(anchorX: nil)
                    }
                }
            },
            onToggleReveal: {
                MenuBarHider.shared.toggleTemporaryReveal()
            },
            onOpenSettings: { [weak self] in
                self?.hide()
                self?.onOpenPreferences?()
            },
            onOpenLayout: { [weak self] in
                self?.hide()
                self?.onOpenLayoutPreferences?()
            }
        )

        let host = NSHostingView(rootView: rootView)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        p.contentView = host
        self.hostingView = host
        self.panel = p
    }

    private func repositionAndResize(anchorX: CGFloat?) {
        guard let panel, let host = hostingView else { return }
        guard let screen = NSScreen.screenWithMouse() ?? NSScreen.main ?? NSScreen.screens.first else { return }

        host.layoutSubtreeIfNeeded()
        let fitting = host.fittingSize
        let width = max(180, min(screen.frame.width - 32, ceil(fitting.width)))
        let height = max(38, ceil(fitting.height))

        let defaultAnchorX: CGFloat
        if let mainFrame = MenuBarHider.shared.mainStatusItemScreenFrame,
           screen.frame.contains(NSPoint(x: mainFrame.midX, y: screen.frame.midY)) {
            defaultAnchorX = mainFrame.midX
        } else {
            defaultAnchorX = NSEvent.mouseLocation.x
        }

        let targetCenterX = anchorX ?? defaultAnchorX
        let rawX = targetCenterX - width / 2.0
        let clampedX = max(screen.frame.minX + 12, min(screen.frame.maxX - width - 12, rawX))
        let topY = screen.frame.maxY - screen.menuBarHeight - 6
        let originY = topY - height

        panel.setFrame(NSRect(x: round(clampedX), y: round(originY), width: width, height: height), display: true)
    }
}

// MARK: - SwiftUI Visual Panel

struct VisualEffectGlassBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var appearanceName: NSAppearance.Name? = nil

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        if let name = appearanceName {
            view.appearance = NSAppearance(named: name)
        }
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = .active
        if let name = appearanceName {
            nsView.appearance = NSAppearance(named: name)
        } else {
            nsView.appearance = nil
        }
    }
}

struct AggregatePanelRootView: View {
    @ObservedObject var scanner: MenuBarScanner
    @ObservedObject var settings: AppSettings

    let onItemClick: (MenuBarItemInfo, Bool) -> Void
    let onRefresh: () -> Void
    let onToggleReveal: () -> Void
    let onOpenSettings: () -> Void
    let onOpenLayout: () -> Void

    @State private var hoveredID: String?

    private var resolvedTint: Color {
        switch settings.panelBackgroundStyle {
        case .autoMenuBar:
            let dark = MenuBarCapturer.shared.isMenuBarDark
            return dark
                ? Color(.sRGB, red: 0.10, green: 0.12, blue: 0.16, opacity: 0.54)
                : Color(.sRGB, red: 0.96, green: 0.97, blue: 0.99, opacity: 0.58)
        case .darkFrosted:
            return Color(.sRGB, red: 0.11, green: 0.13, blue: 0.18, opacity: 0.86)
        case .lightFrosted:
            return Color(.sRGB, red: 0.96, green: 0.96, blue: 0.98, opacity: 0.84)
        case .customColor:
            let c = settings.customPanelColor
            return Color(.sRGB, red: c.red, green: c.green, blue: c.blue, opacity: settings.customPanelOpacity)
        }
    }

    private var isDarkBackground: Bool {
        switch settings.panelBackgroundStyle {
        case .autoMenuBar:
            return MenuBarCapturer.shared.isMenuBarDark
        case .darkFrosted:
            return true
        case .lightFrosted:
            return false
        case .customColor:
            return settings.customPanelColor.isDark
        }
    }

    private var foregroundIconColor: Color {
        isDarkBackground ? Color.white.opacity(0.90) : Color.black.opacity(0.78)
    }

    private var hoverFillColor: Color {
        isDarkBackground ? Color.white.opacity(0.18) : Color.black.opacity(0.10)
    }

    private var borderStrokeColor: Color {
        isDarkBackground ? Color.white.opacity(0.22) : Color.black.opacity(0.14)
    }

    var body: some View {
        HStack(spacing: 4) {
            if scanner.aggregatedItems.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "menubar.arrow.up.rectangle")
                        .font(.system(size: 13))
                        .foregroundColor(foregroundIconColor.opacity(0.85))
                    Text("暂无聚合图标 · 在「菜单栏布局」中选择「聚合」即可收入此处")
                        .font(.system(size: 12))
                        .foregroundColor(foregroundIconColor.opacity(0.85))
                    Button("布局") {
                        onOpenLayout()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(isDarkBackground ? Color.cyan : Color.accentColor)
                }
                .padding(.horizontal, 10)
            } else {
                let totalTilesWidth = scanner.aggregatedItems.reduce(CGFloat(8)) { acc, item in
                    acc + max(24, min(item.frame.width, 160)) + 6
                }
                let maxStripWidth = max(240, (NSScreen.screenWithMouse()?.frame.width ?? NSScreen.main?.frame.width ?? 1440) - 180)
                let tilesRow = HStack(spacing: 2) {
                    ForEach(scanner.aggregatedItems) { item in
                        AggregateIconTile(
                            item: item,
                            isHovered: hoveredID == item.id,
                            hoverFill: hoverFillColor,
                            fallbackTint: foregroundIconColor,
                            onClick: { rightClick in
                                onItemClick(item, rightClick)
                            }
                        )
                        .onHover { hovering in
                            hoveredID = hovering ? item.id : (hoveredID == item.id ? nil : hoveredID)
                        }
                    }
                }
                .padding(.leading, 4)

                if totalTilesWidth > maxStripWidth {
                    ScrollView(.horizontal, showsIndicators: false) {
                        tilesRow
                    }
                    .frame(width: maxStripWidth)
                } else {
                    tilesRow
                }
            }

            Rectangle()
                .fill(isDarkBackground ? Color.white.opacity(0.22) : Color.black.opacity(0.14))
                .frame(width: 1, height: 18)
                .padding(.horizontal, 4)

            HStack(spacing: 2) {
                PanelToolButton(
                    systemName: settings.panelLocked ? "pin.fill" : "pin",
                    tooltip: settings.panelLocked ? "取消固定面板" : "固定聚合面板",
                    isActive: settings.panelLocked,
                    isDarkBackground: isDarkBackground
                ) {
                    settings.panelLocked.toggle()
                }

                PanelToolButton(
                    systemName: "arrow.clockwise",
                    tooltip: "刷新隐藏图标",
                    isActive: false,
                    isDarkBackground: isDarkBackground
                ) {
                    onRefresh()
                }

                PanelToolButton(
                    systemName: "eye",
                    tooltip: "临时展开/收起系统菜单栏图标",
                    isActive: MenuBarHider.shared.isTemporarilyRevealed,
                    isDarkBackground: isDarkBackground
                ) {
                    onToggleReveal()
                }

                PanelToolButton(
                    systemName: "gearshape",
                    tooltip: "偏好设置",
                    isActive: false,
                    isDarkBackground: isDarkBackground
                ) {
                    onOpenSettings()
                }
            }
            .padding(.trailing, 4)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(height: 38)
        .background(
            ZStack {
                VisualEffectGlassBackground(
                    material: .hudWindow,
                    blendingMode: .behindWindow,
                    appearanceName: isDarkBackground ? .darkAqua : .aqua
                )
                resolvedTint
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(borderStrokeColor, lineWidth: 0.85)
        )
    }
}

private struct AggregateIconTile: View {
    let item: MenuBarItemInfo
    let isHovered: Bool
    let hoverFill: Color
    let fallbackTint: Color
    let onClick: (Bool) -> Void

    var body: some View {
        let naturalW = max(24, min(item.frame.width, 160))
        let naturalH = max(22, min(item.frame.height, 28))

        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? hoverFill : Color.clear)

            if let img = item.capturedImage {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: naturalW, height: naturalH)
            } else if let appIcon = item.appIcon {
                Image(nsImage: appIcon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 18, height: 18)
                    .padding(.horizontal, 5)
            } else {
                Image(systemName: "app.dashed")
                    .font(.system(size: 14))
                    .foregroundColor(fallbackTint)
                    .padding(.horizontal, 5)
            }
        }
        .frame(minWidth: naturalW + 4, maxHeight: 28)
        .contentShape(Rectangle())
        .help(item.displayName)
        .overlay(
            ClickCatcherRepresentable(
                onLeftClick: { onClick(false) },
                onRightClick: { onClick(true) }
            )
        )
    }
}

private struct PanelToolButton: View {
    let systemName: String
    let tooltip: String
    let isActive: Bool
    let isDarkBackground: Bool
    let action: () -> Void

    @State private var hovering = false

    private var iconColor: Color {
        if isActive {
            return isDarkBackground ? Color.cyan : Color.purple
        }
        return isDarkBackground ? Color.white.opacity(0.88) : Color.black.opacity(0.72)
    }

    private var bgColor: Color {
        if hovering {
            return isDarkBackground ? Color.white.opacity(0.18) : Color.black.opacity(0.10)
        }
        if isActive {
            return isDarkBackground ? Color.cyan.opacity(0.22) : Color.purple.opacity(0.15)
        }
        return Color.clear
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(iconColor)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(bgColor)
                )
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .onHover { hovering = $0 }
    }
}

private struct ClickCatcherRepresentable: NSViewRepresentable {
    let onLeftClick: () -> Void
    let onRightClick: () -> Void

    func makeNSView(context: Context) -> ClickCatcherNSView {
        let view = ClickCatcherNSView()
        view.onLeftClick = onLeftClick
        view.onRightClick = onRightClick
        return view
    }

    func updateNSView(_ nsView: ClickCatcherNSView, context: Context) {
        nsView.onLeftClick = onLeftClick
        nsView.onRightClick = onRightClick
    }
}

private final class ClickCatcherNSView: NSView {
    var onLeftClick: (() -> Void)?
    var onRightClick: (() -> Void)?

    override func mouseUp(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            onRightClick?()
        } else {
            onLeftClick?()
        }
    }

    override func rightMouseUp(with event: NSEvent) {
        onRightClick?()
    }
}
