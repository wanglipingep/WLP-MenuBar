import Cocoa
import SwiftUI
import UniformTypeIdentifiers

enum PreferencesTab: String, CaseIterable, Identifiable {
    case general = "通用设置"
    case layout = "菜单栏布局"
    case permissions = "权限设置"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .general: return "gearshape.fill"
        case .layout: return "menubar.rectangle"
        case .permissions: return "checkmark.shield.fill"
        }
    }

    var badgeColor: Color {
        switch self {
        case .general: return Color(red: 0.14, green: 0.56, blue: 0.96)
        case .layout: return Color(red: 0.98, green: 0.54, blue: 0.14)
        case .permissions: return Color(red: 0.18, green: 0.74, blue: 0.42)
        }
    }
}

final class PreferencesWindowController: NSObject, NSWindowDelegate {
    static let shared = PreferencesWindowController()

    private var window: NSWindow?
    private let viewState = PreferencesViewState()

    private override init() {
        super.init()
    }

    func show(tab: PreferencesTab = .general) {
        viewState.selectedTab = tab

        if window == nil {
            let rootView = PreferencesRootView(
                state: viewState,
                settings: AppSettings.shared,
                scanner: MenuBarScanner.shared,
                allowedProvider: AllowedMenuBarAppsProvider.shared,
                permissions: PermissionManager.shared,
                updater: UpdateManager.shared
            )
            let hosting = NSHostingController(rootView: rootView)
            hosting.sizingOptions = []
            let win = NSWindow(contentViewController: hosting)
            win.title = "WLP MenuBar 设置"
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            win.setContentSize(NSSize(width: 780, height: 560))
            win.minSize = NSSize(width: 740, height: 520)
            win.center()
            win.isReleasedWhenClosed = false
            win.delegate = self
            self.window = win
        }

        PermissionManager.shared.refresh()
        MenuBarScanner.shared.scanAsync(forceReloadApps: tab == .layout)

        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

final class PreferencesViewState: ObservableObject {
    @Published var selectedTab: PreferencesTab = .general
    /// Optimistic target visibility per app bundleID while an async move is in flight (zero UI flicker!).
    @Published var pendingModeByBundleID: [String: MenuBarItemVisibility] = [:]
}

// MARK: - Root Preferences View

struct PreferencesRootView: View {
    @ObservedObject var state: PreferencesViewState
    @ObservedObject var settings: AppSettings
    @ObservedObject var scanner: MenuBarScanner
    @ObservedObject var allowedProvider: AllowedMenuBarAppsProvider
    @ObservedObject var permissions: PermissionManager
    @ObservedObject var updater: UpdateManager

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 204)
                .background(VisualEffectGlassBackground(material: .sidebar, blendingMode: .behindWindow))

            Divider()

            ZStack {
                Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
                switch state.selectedTab {
                case .general:
                    GeneralSettingsPane(settings: settings)
                case .layout:
                    MenuBarLayoutPane(
                        state: state,
                        settings: settings,
                        scanner: scanner,
                        allowedProvider: allowedProvider,
                        permissions: permissions
                    )
                case .permissions:
                    PermissionsPane(permissions: permissions)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 740, minHeight: 520)
        .sheet(isPresented: $updater.isModalPresented) {
            UpdateModalView(updater: updater)
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            Spacer().frame(height: 36)

            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 72, height: 72)
                .shadow(color: Color.purple.opacity(0.22), radius: 8, y: 4)

            Text("WLP MenuBar")
                .font(.system(size: 15, weight: .semibold))
                .padding(.top, 10)

            Text("版本 \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.2.0") · 聚合模式")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.top, 2)

            if let update = updater.availableUpdate {
                Button {
                    updater.isModalPresented = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.circle")
                            .font(.system(size: 11, weight: .semibold))
                        Text("v\(update.version)")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    }
                    .foregroundColor(Color(red: 0.94, green: 0.36, blue: 0.42))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.red.opacity(0.12)))
                    .overlay(Capsule().strokeBorder(Color.red.opacity(0.36), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(.top, 8)
                .padding(.bottom, 14)
                .help("发现新版本 v\(update.version)，点击查看更新日志并升级")
            } else {
                Spacer().frame(height: 20)
            }

            VStack(spacing: 6) {
                ForEach(PreferencesTab.allCases) { tab in
                    SidebarTabButton(
                        tab: tab,
                        isSelected: state.selectedTab == tab,
                        showWarningDot: tab == .permissions && (
                            !permissions.hasAccessibility
                            || (!MacOS27MenuBarBackend.isMacOS27OrNewer && !settings.useAppIconsOnlyInPanel && !permissions.hasScreenRecording)
                        )
                    ) {
                        state.selectedTab = tab
                        if tab == .layout {
                            MenuBarScanner.shared.scanAsync(forceReloadApps: true)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)

            Spacer()

            Button {
                if updater.hasUpdateAvailable {
                    updater.isModalPresented = true
                } else {
                    updater.checkForUpdates(userInitiated: true)
                }
            } label: {
                HStack(spacing: 6) {
                    if case .checking = updater.phase {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: updater.hasUpdateAvailable ? "arrow.up.circle.fill" : "arrow.triangle.2.circlepath")
                    }
                    Text(updater.hasUpdateAvailable ? "更新至 v\(updater.availableUpdate?.version ?? "")" : "检查更新")
                }
                .font(.system(size: 12, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .tint(updater.hasUpdateAvailable ? Color(red: 0.94, green: 0.36, blue: 0.42) : .secondary)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)

            Button {
                AggregatePanelController.shared.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles.rectangle.stack")
                    Text("预览聚合菜单栏")
                }
                .font(.system(size: 12, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
            }
            .buttonStyle(.borderedProminent)
            .tint(.purple)
            .padding(.horizontal, 16)
            .padding(.bottom, 18)
        }
    }
}

private struct SidebarTabButton: View {
    let tab: PreferencesTab
    let isSelected: Bool
    let showWarningDot: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isSelected ? Color.white.opacity(0.22) : tab.badgeColor)
                        .frame(width: 24, height: 24)
                    Image(systemName: tab.icon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                }

                Text(tab.rawValue)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? .white : .primary)

                Spacer()

                if showWarningDot {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.purple : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - General Settings Pane

struct GeneralSettingsPane: View {
    @ObservedObject var settings: AppSettings
    @State private var showSpacingRelaunchAlert = false
    @State private var relaunchPreviewNames: [String] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 12) {
                    SectionHeaderRow(
                        icon: "paperplane.fill",
                        color: Color(red: 0.96, green: 0.30, blue: 0.42),
                        title: "通用设置"
                    )

                    SettingsCard {
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 16) {
                            GridRow {
                                Text("")
                                    .gridColumnAlignment(.trailing)
                                Toggle("开机自启动", isOn: $settings.launchAtLogin)
                                    .toggleStyle(.checkbox)
                            }

                            GridRow {
                                Text("运行模式:")
                                    .foregroundStyle(.primary)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(.purple)
                                        Text("聚合模式")
                                            .fontWeight(.medium)
                                    }
                                    Text("*右键点击 WLP 图标会显示菜单，按住 ⌘ 将图标拖至 WLP 左侧即可聚合隐藏")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }

                            GridRow {
                                Text("菜单栏图标间隙:")
                                    .foregroundStyle(.primary)
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 12) {
                                        Picker("", selection: $settings.spacingPreset) {
                                            ForEach(MenuBarSpacingPreset.allCases) { preset in
                                                Text(preset.title).tag(preset)
                                            }
                                        }
                                        .labelsHidden()
                                        .frame(width: 140)

                                        HStack(spacing: settings.spacingPreset.previewGapWidth) {
                                            Image(systemName: "wifi")
                                            Image(systemName: "battery.100")
                                            Image(systemName: "menubar.rectangle")
                                        }
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color.primary.opacity(0.07))
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .animation(.easeInOut(duration: 0.2), value: settings.spacingPreset)

                                        if settings.hasPendingSpacingRelaunch || MacOS27MenuBarBackend.isMacOS27OrNewer {
                                            Button("重启应用生效") {
                                                let apps = settings.relaunchableMenuBarAccessoryApps()
                                                relaunchPreviewNames = apps.compactMap { $0.localizedName }
                                                showSpacingRelaunchAlert = true
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .help("重启轻量菜单栏应用与 WLP MenuBar，使新图标间隙立即生效")
                                        }
                                    }
                                    Text(
                                        MacOS27MenuBarBackend.isMacOS27OrNewer
                                            ? "*macOS 27+ 系统内置图标（Wi-Fi/电池/时钟等）间距由系统固定不可修改；本设置对第三方菜单栏应用生效，配置已写入系统偏好，点击「重启应用生效」或重新打开对应应用/注销重登后即可生效"
                                            : "*切换间隙后将自动刷新系统控制中心（系统图标立即生效），已运行的第三方应用需重新打开或点击「重启应用生效」"
                                    )
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 12) {
                    SectionHeaderRow(
                        icon: "square.grid.2x2.fill",
                        color: Color(red: 0.20, green: 0.68, blue: 0.96),
                        title: "聚合模式专用功能"
                    )

                    SettingsCard {
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 18) {
                            GridRow {
                                Text("显示 WLP 菜单栏方式:")
                                    .gridColumnAlignment(.trailing)
                                VStack(alignment: .leading, spacing: 9) {
                                    ForEach(PanelTriggerMode.allCases) { mode in
                                        RadioOptionRow(
                                            title: mode.title,
                                            isSelected: settings.triggerMode == mode
                                        ) {
                                            settings.triggerMode = mode
                                        }
                                    }
                                }
                            }

                            GridRow {
                                Text("自动隐藏延迟时间:")
                                    .gridColumnAlignment(.trailing)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 12) {
                                        Slider(value: $settings.autoHideDelay, in: 3...60, step: 1)
                                            .tint(.purple)
                                            .frame(width: 210)
                                        Text("\(Int(settings.autoHideDelay)) s")
                                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                                            .monospacedDigit()
                                            .frame(width: 42, alignment: .leading)
                                    }
                                    Text("*延迟设定时间后会自动隐藏菜单栏上的图标")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }

                            GridRow {
                                Text("WLP 菜单栏图标:")
                                    .gridColumnAlignment(.trailing)
                                HStack(spacing: 10) {
                                    Picker("", selection: $settings.iconStyle) {
                                        ForEach(MenuBarIconStyle.allCases) { style in
                                            Label(style.title, systemImage: style.symbolName)
                                                .tag(style)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(width: 190)
                                    .onChange(of: settings.iconStyle) { newVal in
                                        if newVal == .custom && settings.customIconData == nil {
                                            DispatchQueue.main.async {
                                                chooseCustomIcon()
                                            }
                                        }
                                    }

                                    if settings.iconStyle == .custom {
                                        Button("选择图片...") {
                                            chooseCustomIcon()
                                        }
                                    }
                                }
                            }

                            GridRow {
                                Text("聚合栏背景色:")
                                    .gridColumnAlignment(.trailing)
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 10) {
                                        Picker("", selection: $settings.panelBackgroundStyle) {
                                            ForEach(PanelBackgroundStyle.allCases) { style in
                                                Text(style.title).tag(style)
                                            }
                                        }
                                        .labelsHidden()
                                        .frame(width: 210)

                                        panelBackgroundPreviewPill
                                    }

                                    if settings.panelBackgroundStyle == .customColor {
                                        HStack(spacing: 14) {
                                            ColorPicker("颜色", selection: Binding(
                                                get: { settings.customPanelColor.swiftUIColor },
                                                set: { newColor in
                                                    if let nsColor = NSColor(newColor).usingColorSpace(.sRGB) {
                                                        let rgba = CodableRGBA(nsColor: nsColor)
                                                        DispatchQueue.main.async {
                                                            if settings.customPanelColor != rgba {
                                                                settings.customPanelColor = rgba
                                                            }
                                                        }
                                                    }
                                                }
                                            ), supportsOpacity: false)
                                            .labelsHidden()

                                            Text("不透明度:")
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(.secondary)
                                            Slider(value: $settings.customPanelOpacity, in: 0.35...1.0, step: 0.05)
                                                .tint(.purple)
                                                .frame(width: 120)
                                            Text("\(Int(round(settings.customPanelOpacity * 100)))%")
                                                .font(.system(size: 11.5, design: .rounded))
                                                .monospacedDigit()
                                                .foregroundStyle(.secondary)
                                        }
                                    }

                                    Text("*「自动跟随系统菜单栏」自动匹配系统深浅磨砂玻璃（不触发系统屏幕录制指示图标）")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }

                            if !MacOS27MenuBarBackend.isMacOS27OrNewer {
                                GridRow {
                                    Text("聚合栏图标:")
                                        .gridColumnAlignment(.trailing)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Toggle("仅使用应用原生图标（彻底不触发系统录屏指示图标）", isOn: $settings.useAppIconsOnlyInPanel)
                                            .toggleStyle(.checkbox)
                                        Text("*取消勾选后将在展开聚合栏时按需截取原菜单栏小图标（macOS 系统会短暂显示录屏提示）")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
        .alert("立即应用菜单栏图标间隙？", isPresented: $showSpacingRelaunchAlert) {
            if !relaunchPreviewNames.isEmpty {
                Button("重启轻量菜单栏应用（含 WLP）") {
                    settings.applySpacingByRelaunching(includeAccessories: true)
                }
            }
            Button("仅重启 WLP MenuBar") {
                settings.applySpacingByRelaunching(includeAccessories: false)
            }
            Button("稍后手动重启", role: .cancel) {}
        } message: {
            if relaunchPreviewNames.isEmpty {
                Text("系统偏好已保存。重启 WLP MenuBar 与其他第三方菜单栏应用（或注销重新登录）后，新间隙将立即生效。")
            } else {
                Text("系统偏好已保存。将安全重启以下后台菜单栏小工具及 WLP MenuBar（不会关闭微信、浏览器、IDE 或会议软件）：\n\(relaunchPreviewNames.prefix(8).joined(separator: "、"))\(relaunchPreviewNames.count > 8 ? " 等 \(relaunchPreviewNames.count) 个" : "")")
            }
        }
    }

    private var panelBackgroundPreviewPill: some View {
        let previewColor: Color
        let isDark: Bool
        switch settings.panelBackgroundStyle {
        case .autoMenuBar:
            let c = settings.sampledMenuBarColor
            previewColor = Color(.sRGB, red: c.red, green: c.green, blue: c.blue, opacity: 0.90)
            isDark = c.isDark
        case .darkFrosted:
            previewColor = Color(.sRGB, red: 0.11, green: 0.13, blue: 0.18, opacity: 0.90)
            isDark = true
        case .lightFrosted:
            previewColor = Color(.sRGB, red: 0.95, green: 0.96, blue: 0.98, opacity: 0.92)
            isDark = false
        case .customColor:
            let c = settings.customPanelColor
            previewColor = Color(.sRGB, red: c.red, green: c.green, blue: c.blue, opacity: settings.customPanelOpacity)
            isDark = c.isDark
        }
        return HStack(spacing: 6) {
            Image(systemName: "sparkles")
            Image(systemName: "pin")
            Image(systemName: "gearshape")
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(isDark ? .white : .black.opacity(0.78))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(previewColor)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.15), lineWidth: 0.8)
        )
    }

    private func chooseCustomIcon() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .icns]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "请选择作为 WLP MenuBar 状态栏图标的图片"
        if panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) {
            settings.customIconData = data
            settings.iconStyle = .custom
        } else if settings.customIconData == nil {
            settings.iconStyle = .dockBar
        }
    }
}

// MARK: - Menu Bar Layout Pane (Zero-Fault Button Segmented Control + Multi-Item Support)

struct MenuBarLayoutPane: View {
    @ObservedObject var state: PreferencesViewState
    @ObservedObject var settings: AppSettings
    @ObservedObject var scanner: MenuBarScanner
    @ObservedObject var allowedProvider: AllowedMenuBarAppsProvider
    @ObservedObject var permissions: PermissionManager

    @State private var searchText: String = ""

    fileprivate struct UnifiedRowEntry: Identifiable {
        let id: String
        let primaryBundleID: String
        let displayName: String
        let icon: NSImage
        let isRunning: Bool
        let isSystemItem: Bool
        let appURL: URL?
        let liveItems: [MenuBarItemInfo]
    }

    private func computeUnifiedEntries() -> [UnifiedRowEntry] {
        var rows: [UnifiedRowEntry] = []
        rows.reserveCapacity(allowedProvider.allowedApps.count + 8)
        var matchedWIDs = Set<CGWindowID>()

        for app in allowedProvider.allowedApps {
            let matching = scanner.allItems.filter { item in
                app.allBundleIDs.contains(item.bundleIdentifier)
            }
            for m in matching { matchedWIDs.insert(m.windowID) }
            rows.append(UnifiedRowEntry(
                id: app.primaryBundleID,
                primaryBundleID: app.primaryBundleID,
                displayName: app.displayName,
                icon: app.appIcon,
                isRunning: app.isRunning || !matching.isEmpty,
                isSystemItem: false,
                appURL: app.appURL,
                liveItems: matching
            ))
        }

        if settings.showSystemItemsInLayout {
            for item in scanner.allItems where !matchedWIDs.contains(item.windowID) {
                guard !item.ownerName.hasPrefix("系统/第三方菜单栏项") else { continue }
                rows.append(UnifiedRowEntry(
                    id: "live-\(item.windowID)",
                    primaryBundleID: item.bundleIdentifier,
                    displayName: item.displayName,
                    icon: item.capturedImage ?? item.appIcon ?? NSImage(systemSymbolName: "menubar.rectangle", accessibilityDescription: nil)!,
                    isRunning: true,
                    isSystemItem: true,
                    appURL: nil,
                    liveItems: [item]
                ))
            }
        }

        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            rows = rows.filter {
                $0.displayName.lowercased().contains(q) ||
                $0.primaryBundleID.lowercased().contains(q)
            }
        }

        rows.sort { a, b in
            if a.isRunning != b.isRunning {
                return a.isRunning && !b.isRunning
            }
            if a.isSystemItem != b.isSystemItem {
                return !a.isSystemItem && b.isSystemItem
            }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }
        return rows
    }

    var body: some View {
        let entries = computeUnifiedEntries()
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionHeaderRow(
                    icon: "menubar.rectangle",
                    color: Color(red: 0.98, green: 0.54, blue: 0.14),
                    title: "菜单栏布局"
                )
                Spacer()

                Button {
                    MenuBarHider.shared.toggleTemporaryReveal()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                        MenuBarScanner.shared.scanAsync { items in
                            let hidden = items.filter { $0.isAggregatedHidden && !$0.isForeverHidden }
                            MenuBarCapturer.shared.captureItems(hidden, forceRefresh: true) {}
                        }
                    }
                } label: {
                    Label(MenuBarHider.shared.isTemporarilyRevealed ? "收起隐藏图标" : "临时展开", systemImage: "eye")
                }

                Button {
                    MenuBarCapturer.shared.clearCache()
                    MenuBarScanner.shared.resetCaches()
                    MenuBarScanner.shared.scanAsync(forceReloadApps: true) { items in
                        let hidden = items.filter { $0.isAggregatedHidden && !$0.isForeverHidden }
                        MenuBarCapturer.shared.captureItems(hidden, forceRefresh: true) {}
                    }
                } label: {
                    Label("刷新图标", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .tint(.purple)
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)

            HStack(spacing: 14) {
                LegendItem(color: .green, title: "显示", desc: "保留在顶部菜单栏")
                LegendItem(color: .purple, title: "聚合", desc: "收入悬浮聚合栏")
                LegendItem(color: .gray, title: "彻底隐藏", desc: "顶部与聚合栏都不显示")
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.8))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 24)

            HStack(spacing: 12) {
                Text("共 \(entries.count) 个程序（运行中已排在最前）")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                Spacer()

                Toggle("包含系统内置项", isOn: $settings.showSystemItemsInLayout)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 11))
                    TextField("搜索程序...", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                )
                .frame(width: 155)
            }
            .padding(.horizontal, 24)

            List(entries) { entry in
                UnifiedAppLayoutRow(
                    primaryBundleID: entry.primaryBundleID,
                    displayName: entry.displayName,
                    icon: entry.icon,
                    isRunning: entry.isRunning,
                    liveItems: entry.liveItems,
                    state: state,
                    settings: settings
                )
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
        }
    }
}

private struct LegendItem: View {
    let color: Color
    let title: String
    let desc: String

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
            Text(desc)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }
}

private struct UnifiedAppLayoutRow: View {
    let primaryBundleID: String
    let displayName: String
    let icon: NSImage
    let isRunning: Bool
    let liveItems: [MenuBarItemInfo]
    @ObservedObject var state: PreferencesViewState
    @ObservedObject var settings: AppSettings

    private var isMovingThisRow: Bool {
        state.pendingModeByBundleID[primaryBundleID] != nil
    }

    private var effectiveMode: MenuBarItemVisibility {
        if let pending = state.pendingModeByBundleID[primaryBundleID] {
            return pending
        }
        let isForever = settings.foreverHiddenIDs.contains(primaryBundleID)
            || (!liveItems.isEmpty && liveItems.allSatisfy { settings.foreverHiddenIDs.contains($0.stableIdentifier) })
        if isForever { return .foreverHidden }
        if MacOS27MenuBarBackend.isMacOS27OrNewer,
           MenuBarHider.shared.isTemporarilyRevealed,
           let saved = settings.savedLayoutMode(for: primaryBundleID) {
            return saved
        }
        if !liveItems.isEmpty {
            // If all live items are aggregated -> .aggregated; if any is visible -> .alwaysVisible
            let allAggregated = liveItems.allSatisfy { $0.isAggregatedHidden }
            return allAggregated ? .aggregated : .alwaysVisible
        }
        return settings.savedLayoutMode(for: primaryBundleID) ?? .alwaysVisible
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 26, height: 26)
                .opacity(isRunning ? 1.0 : 0.65)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(displayName)
                        .font(.system(size: 13, weight: .medium))

                    if isRunning {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                            Text("运行中")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.green)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.green.opacity(0.12))
                        .clipShape(Capsule())

                        if liveItems.isEmpty {
                            Text("无菜单栏图标")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(0.12))
                                .clipShape(Capsule())
                                .help("进程正在运行，但当前未在系统菜单栏注册图标（如在应用设置中关闭了菜单栏图标，或后台 Helper 进程需重启）")
                        }
                    }
                }

                Text(primaryBundleID)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if isMovingThisRow {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
            }

            LayoutModeSegmentedControl(
                selected: effectiveMode,
                isDisabled: isMovingThisRow
            ) { newMode in
                applyMode(newMode)
            }
            .frame(width: 196)
        }
        .padding(.vertical, 3)
    }

    private func applyMode(_ mode: MenuBarItemVisibility) {
        let stableIDs = liveItems.map { $0.stableIdentifier }
        settings.setLayoutMode(mode, for: primaryBundleID, stableIdentifiers: stableIDs)

        if MacOS27MenuBarBackend.isMacOS27OrNewer {
            // Ensure MenuBarAgent receives the newly saved layout mode immediately.
            // If an app is hidden/shown while already running, MenuBarScanner refreshes both Layout & Aggregation Bar.
            state.pendingModeByBundleID[primaryBundleID] = mode
            let wantsVisible = (mode == .alwaysVisible)
            MenuBarClicker.shared.moveItems(liveItems, toVisible: wantsVisible) { _ in
                state.pendingModeByBundleID.removeValue(forKey: primaryBundleID)
            }
            return
        }

        guard !liveItems.isEmpty else { return }

        switch mode {
        case .alwaysVisible:
            let targets = liveItems.filter { $0.isAggregatedHidden }
            if !targets.isEmpty {
                state.pendingModeByBundleID[primaryBundleID] = .alwaysVisible
                MenuBarClicker.shared.moveItems(targets, toVisible: true) { _ in
                    state.pendingModeByBundleID.removeValue(forKey: primaryBundleID)
                }
            } else {
                MenuBarScanner.shared.scanAsync()
            }

        case .aggregated:
            let targets = liveItems.filter { !$0.isAggregatedHidden }
            if !targets.isEmpty {
                state.pendingModeByBundleID[primaryBundleID] = .aggregated
                MenuBarClicker.shared.moveItems(targets, toVisible: false) { _ in
                    state.pendingModeByBundleID.removeValue(forKey: primaryBundleID)
                }
            } else {
                MenuBarScanner.shared.scanAsync()
            }

        case .foreverHidden:
            let targets = liveItems.filter { !$0.isAggregatedHidden }
            if !targets.isEmpty {
                state.pendingModeByBundleID[primaryBundleID] = .foreverHidden
                MenuBarClicker.shared.moveItems(targets, toVisible: false) { _ in
                    state.pendingModeByBundleID.removeValue(forKey: primaryBundleID)
                }
            } else {
                MenuBarScanner.shared.scanAsync()
            }
        }
    }
}

/// Pure Button-driven 3-state segmented control.
/// Eliminates SwiftUI `Picker(.segmented)` Binding view-update runtime faults (`Publishing changes from within view updates is not allowed`)!
private struct LayoutModeSegmentedControl: View {
    let selected: MenuBarItemVisibility
    let isDisabled: Bool
    let onSelect: (MenuBarItemVisibility) -> Void

    var body: some View {
        HStack(spacing: 2) {
            segmentButton(.alwaysVisible, title: "显示")
            segmentButton(.aggregated, title: "聚合")
            segmentButton(.foreverHidden, title: "彻底隐藏")
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.07))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
        )
        .opacity(isDisabled ? 0.68 : 1.0)
        .allowsHitTesting(!isDisabled)
    }

    private func segmentButton(_ mode: MenuBarItemVisibility, title: String) -> some View {
        let isSelected = (selected == mode)
        return Button {
            onSelect(mode)
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                .foregroundColor(isSelected ? .primary : .secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(isSelected ? Color(nsColor: .controlBackgroundColor) : Color.clear)
                        .shadow(color: isSelected ? Color.black.opacity(0.10) : .clear, radius: 1.5, y: 0.5)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Permissions Pane

struct PermissionsPane: View {
    @ObservedObject var permissions: PermissionManager
    @State private var copiedResetCmd = false
    @State private var show27Guide = PermissionManager.isSystemProtectionOverrideOS

    private var isOS27_3: Bool { PermissionManager.isSystemProtectionOverrideOS }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SectionHeaderRow(
                    icon: "checkmark.shield.fill",
                    color: Color(red: 0.18, green: 0.74, blue: 0.42),
                    title: "权限设置"
                )

                Text(
                    MacOS27MenuBarBackend.isMacOS27OrNewer
                        ? "WLP MenuBar 在 macOS 27+ 采用原生应用图标与 MenuBarAgent 开关，无需屏幕录制权限（不会触发系统录屏指示图标），仅需以下权限："
                        : "WLP MenuBar 需要以下系统权限才能在聚合模式下识别应用归属、触发原生菜单点击及截取隐藏图标："
                )
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)

                SettingsCard {
                    VStack(spacing: 16) {
                        if !MacOS27MenuBarBackend.isMacOS27OrNewer {
                            PermissionRow(
                                title: "屏幕录制权限",
                                subtitle: "用于按需采集隐藏菜单栏图标截图（若在通用设置开启「仅使用应用原生图标」则无需此权限）",
                                granted: permissions.hasScreenRecording
                            ) {
                                permissions.requestScreenRecording()
                            }

                            Divider()
                        }

                        PermissionRow(
                            title: isOS27_3 ? "系统与 App 保护覆盖（原辅助功能）" : "辅助功能权限",
                            subtitle: isOS27_3
                                ? "用于识别菜单栏图标归属及模拟点击/移动。请在系统弹窗中选择「控制整台 Mac 和所有 App」（不要选「选择 App」）"
                                : "用于识别菜单栏图标所属应用、检测菜单栏空白区域及模拟点击/移动图标",
                            granted: permissions.hasAccessibility,
                            primaryLabel: (isOS27_3 && permissions.didPromptAccessibility) ? "打开设置" : "去授权",
                            secondaryLabel: "打开系统设置",
                            onSecondary: {
                                permissions.openAccessibilitySettings()
                            }
                        ) {
                            permissions.requestAccessibility()
                        }

                        if MacOS27MenuBarBackend.isMacOS27OrNewer {
                            Divider()
                            PermissionRow(
                                title: "菜单栏配置读写权限（macOS 27）",
                                subtitle: "用于通过系统原生「允许在菜单栏显示」开关控制图标显示与聚合隐藏",
                                granted: MacOS27MenuBarBackend.shared.isContainerAvailable,
                                primaryLabel: "去授权"
                            ) {
                                MacOS27MenuBarBackend.shared.requestContainerAccess()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                    permissions.refresh()
                                }
                            }
                        }
                    }
                }

                if !permissions.hasAccessibility && (isOS27_3 || show27Guide) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.shield.fill")
                                .foregroundColor(.orange)
                            Text("macOS 27.3+ 授权指引（重要）")
                                .font(.system(size: 12.5, weight: .semibold))
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            Text("1. macOS 27.3 已将「辅助功能」升级为「系统与 App 保护覆盖」。点击「去授权」后，请在系统弹窗中选择「绕过系统保护 / 控制整台 Mac 和所有 App」，并完成所有风险确认与密码/触控 ID 验证。")
                            Text("2. 如果点开 WLP MenuBar 详情页显示「无项目」（误选了「选择 App」）：请先在列表中选中 WLP MenuBar → 点左下角「-」移除 → 退出并重新打开软件 → 重新授权。")
                            Text("3. 确认列表下方显示「控制整台 Mac 和所有 App」后，点击下方「重启 WLP MenuBar」。")
                            Text("4. 若仍无法勾选或按钮呈灰色，请检查是否受公司电脑 MDM 描述文件限制，或复制下方命令在终端重置后重试。")
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 8) {
                            Button(copiedResetCmd ? "已复制重置命令 ✓" : "复制终端重置命令") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(PermissionManager.resetAccessibilityCommand, forType: .string)
                                copiedResetCmd = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                    copiedResetCmd = false
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Text(PermissionManager.resetAccessibilityCommand)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.top, 2)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.orange.opacity(0.28), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else if !permissions.hasAccessibility {
                    Button("使用 macOS 27.3+ 遇到授权显示「无项目」？查看解决步骤") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            show27Guide = true
                        }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11.5))
                }

                HStack(spacing: 12) {
                    Button("重新检查权限状态") {
                        permissions.refresh()
                    }
                    Button("重启 WLP MenuBar 使权限生效") {
                        relaunchApp()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.purple)
                    Spacer()
                }

                Text("提示：首次开启「屏幕录制」或升级应用后，建议点击上方「重启 WLP MenuBar」。如果系统设置中已授权但此处仍提示未授权，请在列表中选中 WLP MenuBar，点左下角「-」删除后重新授权。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .padding(24)
        }
        .onAppear {
            permissions.refresh()
        }
    }

    private func relaunchApp() {
        let bundlePath = Bundle.main.bundlePath
        let task = Process()
        task.launchPath = "/bin/sh"
        task.arguments = ["-c", "sleep 0.5 && open \"\(bundlePath)\""]
        try? task.run()
        NSApp.terminate(nil)
    }
}

private struct PermissionRow: View {
    let title: String
    let subtitle: String
    let granted: Bool
    var primaryLabel: String = "去授权"
    var secondaryLabel: String? = nil
    var onSecondary: (() -> Void)? = nil
    let onAuthorize: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 22))
                .foregroundColor(granted ? .green : .orange)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if granted {
                Text("已授权")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.green)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.green.opacity(0.12))
                    .clipShape(Capsule())
            } else {
                HStack(spacing: 8) {
                    if let secondaryLabel, let onSecondary {
                        Button(secondaryLabel) {
                            onSecondary()
                        }
                        .buttonStyle(.bordered)
                    }
                    Button(primaryLabel) {
                        onAuthorize()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.purple)
                }
            }
        }
    }
}

// MARK: - Reusable UI Components

private struct SectionHeaderRow: View {
    let icon: String
    let color: Color
    let title: String

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(color)
                    .frame(width: 24, height: 24)
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
            }
            Text(title)
                .font(.system(size: 15, weight: .semibold))
        }
    }
}

private struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}

private struct RadioOptionRow: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(isSelected ? Color.purple : Color.primary.opacity(0.15))
                        .frame(width: 15, height: 15)
                    if isSelected {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 6, height: 6)
                    }
                }
                Text(title)
                    .font(.system(size: 13))
                    .foregroundColor(.primary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
