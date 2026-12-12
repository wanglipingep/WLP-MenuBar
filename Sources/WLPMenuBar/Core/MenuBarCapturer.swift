import Cocoa
import CoreGraphics
import ScreenCaptureKit

/// Captures crisp, transparent Retina images of menu bar status item windows
/// AND samples the exact real background color of the user's top system menu bar.
final class MenuBarCapturer {
    static let shared = MenuBarCapturer()

    private struct CacheKey: Hashable {
        let windowID: CGWindowID
        let isDark: Bool
    }

    private var cache: [CacheKey: NSImage] = [:]
    private let cacheLock = NSLock()
    private var isCapturing = false
    private var lastColorSampleTime: Date = .distantPast

    private typealias CGWindowListCreateImageFromArrayFunc = @convention(c) (
        CGRect,
        CFArray,
        CGWindowImageOption
    ) -> CGImage?

    private let cgWindowListCreateImageFromArrayFn: CGWindowListCreateImageFromArrayFunc?

    private init() {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        if let sym = dlsym(rtldDefault, "CGWindowListCreateImageFromArray") {
            cgWindowListCreateImageFromArrayFn = unsafeBitCast(sym, to: CGWindowListCreateImageFromArrayFunc.self)
        } else {
            cgWindowListCreateImageFromArrayFn = nil
        }
    }

    var isMenuBarDark: Bool {
        let appearance = MenuBarHider.shared.mainStatusItem?.button?.effectiveAppearance
            ?? NSApp.effectiveAppearance
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    func cachedImage(for windowID: CGWindowID) -> NSImage? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cache[CacheKey(windowID: windowID, isDark: isMenuBarDark)]
            ?? cache[CacheKey(windowID: windowID, isDark: !isMenuBarDark)]
    }

    func clearCache() {
        cacheLock.lock()
        cache.removeAll()
        cacheLock.unlock()
    }

    private func storeCachedImage(_ image: NSImage, for windowID: CGWindowID, isDark: Bool) {
        cacheLock.lock()
        cache[CacheKey(windowID: windowID, isDark: isDark)] = image
        cacheLock.unlock()
    }

    private struct ScreenCaptureSnapshot: Sendable {
        let displayID: CGDirectDisplayID?
        let scale: CGFloat
        let stripRect: CGRect
        let menuBarHeight: CGFloat
        let sampleLocalX: CGFloat
    }

    func captureItems(_ items: [MenuBarItemInfo], forceRefresh: Bool = false, completion: @escaping () -> Void) {
        guard PermissionManager.checkScreenRecordingAccess() else {
            DispatchQueue.main.async { completion() }
            return
        }

        let dark = isMenuBarDark
        let targets: [MenuBarItemInfo]
        if forceRefresh {
            targets = items
        } else {
            cacheLock.lock()
            targets = items.filter { cache[CacheKey(windowID: $0.windowID, isDark: dark)] == nil }
            cacheLock.unlock()
        }

        if isCapturing && !forceRefresh {
            DispatchQueue.main.async { completion() }
            return
        }

        let needsColorSample = forceRefresh || Date().timeIntervalSince(lastColorSampleTime) > 60.0
        if targets.isEmpty && !needsColorSample {
            DispatchQueue.main.async { completion() }
            return
        }
        isCapturing = true

        Task {
            defer { self.isCapturing = false }

            // Fast path: capture transparent single-window icons via CGWindowListCreateImageFromArray first
            // (avoids expensive SCShareableContent IPC when all targets succeed cleanly!)
            var remainingTargets: [MenuBarItemInfo] = []
            var capturedAny = false
            for item in targets {
                if let winImg = captureWithLegacyWindowArray(windowID: item.windowID), !isNearlyEmpty(winImg) {
                    let pointSize = NSSize(width: max(16, item.frame.width), height: max(16, item.frame.height))
                    let nsImg = NSImage(cgImage: winImg, size: pointSize)
                    self.storeCachedImage(nsImg, for: item.windowID, isDark: dark)
                    capturedAny = true
                } else {
                    remainingTargets.append(item)
                }
            }

            // Only invoke ScreenCaptureKit if we need to sample menu bar color or capture remaining fallback targets
            if needsColorSample || !remainingTargets.isEmpty {
                let snap: ScreenCaptureSnapshot? = await MainActor.run {
                    guard let screen = NSScreen.screenWithMouse() ?? NSScreen.main ?? NSScreen.screens.first,
                          let primary = NSScreen.screens.first else {
                        return nil
                    }
                    let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
                    let screenCGTop = primary.frame.height - screen.frame.maxY
                    let mbHeight = screen.menuBarHeight
                    let stripRect = CGRect(x: screen.frame.minX, y: screenCGTop, width: screen.frame.width, height: mbHeight)
                    let blank = MenuBarScanner.shared.blankMenuBarInterval(on: screen)
                    let sampleGlobalX = blank.map { ($0.lowerBound + $0.upperBound) / 2.0 } ?? (screen.frame.minX + screen.frame.width * 0.45)
                    let sampleLocalX = max(20, min(screen.frame.width - 40, sampleGlobalX - screen.frame.minX))
                    return ScreenCaptureSnapshot(
                        displayID: displayID,
                        scale: screen.backingScaleFactor,
                        stripRect: stripRect,
                        menuBarHeight: mbHeight,
                        sampleLocalX: sampleLocalX
                    )
                }

                var scWindowMap: [CGWindowID: SCWindow] = [:]
                var scDisplays: [SCDisplay] = []
                if #available(macOS 14.0, *) {
                    if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) {
                        for win in content.windows {
                            scWindowMap[win.windowID] = win
                        }
                        scDisplays = content.displays
                    }
                }

                var displayStripImage: CGImage?
                if #available(macOS 14.0, *), let snap, (needsColorSample || !remainingTargets.isEmpty) {
                    let matchingDisplay = scDisplays.first(where: { $0.displayID == snap.displayID }) ?? scDisplays.first
                    if let matchingDisplay,
                       let stripImg = await captureDisplayStrip(display: matchingDisplay, height: snap.menuBarHeight, scale: snap.scale) {
                        displayStripImage = stripImg
                        if needsColorSample,
                           let sampled = sampleColorFromMenuBarStrip(stripImg, sampleLocalX: snap.sampleLocalX, scale: snap.scale) {
                            self.lastColorSampleTime = Date()
                            await MainActor.run {
                                AppSettings.shared.sampledMenuBarColor = sampled
                            }
                        }
                    }
                }

                for item in remainingTargets {
                    var cgImg: CGImage?
                    if #available(macOS 14.0, *),
                       let scWin = scWindowMap[item.windowID],
                       let scImg = await captureWithScreenCaptureKit(window: scWin, scale: snap?.scale ?? 2.0),
                       !isNearlyEmpty(scImg) {
                        cgImg = scImg
                    }

                    if cgImg == nil, item.isOnScreen, let snap, let stripImg = displayStripImage,
                       item.frame.minX >= snap.stripRect.minX - 1,
                       item.frame.maxX <= snap.stripRect.maxX + 1 {
                        let localX = max(0, (item.frame.minX - snap.stripRect.minX) * snap.scale)
                        let localY = max(0, (item.frame.minY - snap.stripRect.minY) * snap.scale)
                        let cropW = min(CGFloat(stripImg.width) - localX, item.frame.width * snap.scale)
                        let cropH = min(CGFloat(stripImg.height) - localY, item.frame.height * snap.scale)
                        if cropW >= 2 && cropH >= 2 {
                            cgImg = stripImg.cropping(to: CGRect(x: localX, y: localY, width: cropW, height: cropH))
                        }
                    }

                    if let cgImg, !isNearlyEmpty(cgImg) {
                        let pointSize = NSSize(width: max(16, item.frame.width), height: max(16, item.frame.height))
                        let nsImg = NSImage(cgImage: cgImg, size: pointSize)
                        self.storeCachedImage(nsImg, for: item.windowID, isDark: dark)
                        capturedAny = true
                    }
                }
            }

            let didCapture = capturedAny
            await MainActor.run {
                if didCapture {
                    MenuBarScanner.shared.scanAsync()
                }
                completion()
            }
        }
    }

    /// Samples a clean average color from the blank region of the top menu bar strip.
    private func sampleColorFromMenuBarStrip(_ strip: CGImage, sampleLocalX: CGFloat, scale: CGFloat) -> CodableRGBA? {
        let pxX = max(0, min(strip.width - 20, Int(sampleLocalX * scale)))
        let sampleW = min(24, strip.width - pxX)
        let sampleH = min(10, max(2, strip.height / 2))
        let pxY = max(0, (strip.height - sampleH) / 2)
        guard sampleW > 0, sampleH > 0,
              let cropped = strip.cropping(to: CGRect(x: pxX, y: pxY, width: sampleW, height: sampleH)) else {
            return nil
        }

        let bytesPerRow = sampleW * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * sampleH)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buffer,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var rSum: Double = 0
        var gSum: Double = 0
        var bSum: Double = 0
        let count = Double(sampleW * sampleH)
        for i in stride(from: 0, to: buffer.count, by: 4) {
            rSum += Double(buffer[i]) / 255.0
            gSum += Double(buffer[i + 1]) / 255.0
            bSum += Double(buffer[i + 2]) / 255.0
        }
        guard count > 0 else { return nil }
        return CodableRGBA(red: rSum / count, green: gSum / count, blue: bSum / count, alpha: 0.90)
    }

    @available(macOS 14.0, *)
    private func captureDisplayStrip(display: SCDisplay, height: CGFloat, scale: CGFloat) async -> CGImage? {
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: 0, y: 0, width: CGFloat(display.width), height: height)
        config.width = max(1, Int(round(CGFloat(display.width) * scale)))
        config.height = max(1, Int(round(height * scale)))
        config.showsCursor = false
        config.scalesToFit = false
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    @available(macOS 14.0, *)
    private func captureWithScreenCaptureKit(window: SCWindow, scale: CGFloat) async -> CGImage? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.ignoreShadowsSingleWindow = true
        if #available(macOS 14.2, *) {
            config.includeChildWindows = false
        }
        config.showsCursor = false
        config.scalesToFit = false
        config.width = max(1, Int(round(window.frame.width * scale)))
        config.height = max(1, Int(round(window.frame.height * scale)))
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    private func captureWithLegacyWindowArray(windowID: CGWindowID) -> CGImage? {
        guard let fn = cgWindowListCreateImageFromArrayFn else { return nil }
        let rawPtr = UnsafeRawPointer(bitPattern: Int(windowID))
        var values: [UnsafeRawPointer?] = [rawPtr]
        let cfArray = values.withUnsafeMutableBufferPointer { buf -> CFArray? in
            CFArrayCreate(kCFAllocatorDefault, buf.baseAddress, 1, nil)
        }
        guard let cfArray else { return nil }
        return fn(.null, cfArray, [.boundsIgnoreFraming, .bestResolution])
    }

    private func isNearlyEmpty(_ image: CGImage?) -> Bool {
        guard let image, image.width >= 2, image.height >= 2 else { return true }
        let sampleW = min(image.width, 32)
        let sampleH = min(image.height, 32)
        let bytesPerRow = sampleW * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * sampleH)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buffer,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
        var visiblePixels = 0
        for i in stride(from: 3, to: buffer.count, by: 4) {
            if buffer[i] > 10 {
                visiblePixels += 1
                if visiblePixels >= 4 { return false }
            }
        }
        return true
    }
}
