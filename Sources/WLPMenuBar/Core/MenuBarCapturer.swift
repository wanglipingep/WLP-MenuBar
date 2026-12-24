import Cocoa
import CoreGraphics

/// Ultra-lightweight Retina icon capturer & menu bar background color sampler.
/// - ZERO ScreenCaptureKit / ReplayKit / CoreMedia overhead (eliminates ~150MB memory bloat, audio clock creation, and RPDaemon wakeups!).
/// - ZERO `TCCAccessRequest() IPC` spam (reads cached `PermissionManager.shared.fastHasScreenRecording`).
/// - Captures both on-screen and off-screen (`x = -4135`) status item windows in < 0.4ms each via `CGWindowListCreateImageFromArray`.
/// - Caches negative/blank windows with TTL and prunes dead windowIDs so RAM stays minimal forever.
final class MenuBarCapturer {
    static let shared = MenuBarCapturer()

    private struct CacheKey: Hashable {
        let windowID: CGWindowID
        let isDark: Bool
    }

    private var cache: [CacheKey: NSImage] = [:]
    private var bundleCache: [String: NSImage] = [:]
    private var blankWIDTimestamp: [CGWindowID: CFTimeInterval] = [:]
    private let cacheLock = NSLock()

    private let captureQueue = DispatchQueue(label: "com.wlp.menubar.capturer", qos: .utility)
    private var isCapturing = false
    private var lastColorSampleTime: CFTimeInterval = 0

    private typealias CGWindowListCreateImageFromArrayFunc = @convention(c) (
        CGRect,
        CFArray,
        CGWindowImageOption
    ) -> CGImage?

    private typealias CGWindowListCreateImageFunc = @convention(c) (
        CGRect,
        CGWindowListOption,
        CGWindowID,
        CGWindowImageOption
    ) -> CGImage?

    private let createImageFromArrayFn: CGWindowListCreateImageFromArrayFunc?
    private let createImageFn: CGWindowListCreateImageFunc?

    private init() {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        if let sym = dlsym(rtldDefault, "CGWindowListCreateImageFromArray") {
            createImageFromArrayFn = unsafeBitCast(sym, to: CGWindowListCreateImageFromArrayFunc.self)
        } else {
            createImageFromArrayFn = nil
        }
        if let sym = dlsym(rtldDefault, "CGWindowListCreateImage") {
            createImageFn = unsafeBitCast(sym, to: CGWindowListCreateImageFunc.self)
        } else {
            createImageFn = nil
        }
    }

    var isMenuBarDark: Bool {
        let appearance = MenuBarHider.shared.mainStatusItem?.button?.effectiveAppearance
            ?? NSApplication.shared.effectiveAppearance
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    func cachedImage(for windowID: CGWindowID) -> NSImage? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        let dark = isMenuBarDark
        return cache[CacheKey(windowID: windowID, isDark: dark)]
            ?? cache[CacheKey(windowID: windowID, isDark: !dark)]
    }

    func cachedImage(forBundleID bundleID: String) -> NSImage? {
        guard !bundleID.isEmpty else { return nil }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return bundleCache[bundleID]
    }

    /// Captures a crisp Retina menu bar slice at `rect` (CG coordinates) while an item is visible on-screen
    /// (used on macOS 27+ where `MenuBarAgent` composites all items into a single unified window).
    func captureVisibleScreenSlice(rect: CGRect, bundleID: String, windowID: CGWindowID) {
        guard !bundleID.isEmpty, rect.width > 1, rect.height > 1 else { return }
        guard PermissionManager.shared.fastHasScreenRecording else { return }
        guard let createImg = createImageFn else { return }

        let insetRect = rect.insetBy(dx: 0, dy: 1)
        let targetRect = insetRect.width > 1 && insetRect.height > 1 ? insetRect : rect
        guard let cgImage = createImg(targetRect, .optionOnScreenOnly, kCGNullWindowID, [.bestResolution]),
              cgImage.width > 0, cgImage.height > 0 else {
            return
        }

        let nsImg = NSImage(cgImage: cgImage, size: NSSize(width: targetRect.width, height: targetRect.height))
        let dark = isMenuBarDark
        cacheLock.lock()
        bundleCache[bundleID] = nsImg
        cache[CacheKey(windowID: windowID, isDark: dark)] = nsImg
        cacheLock.unlock()
    }

    func clearCache() {
        cacheLock.lock()
        cache.removeAll()
        bundleCache.removeAll()
        blankWIDTimestamp.removeAll()
        cacheLock.unlock()
    }

    private func pruneDeadWindowsIfNeeded(activeWIDs: Set<CGWindowID>) {
        cacheLock.lock()
        if cache.count > activeWIDs.count * 2 + 12 {
            cache = cache.filter { activeWIDs.contains($0.key.windowID) }
        }
        if blankWIDTimestamp.count > activeWIDs.count + 12 {
            blankWIDTimestamp = blankWIDTimestamp.filter { activeWIDs.contains($0.key) }
        }
        cacheLock.unlock()
    }

    func captureItems(_ items: [MenuBarItemInfo], forceRefresh: Bool = false, completion: @escaping () -> Void) {
        guard PermissionManager.shared.fastHasScreenRecording else {
            DispatchQueue.main.async { completion() }
            return
        }

        let dark = isMenuBarDark
        let now = CACurrentMediaTime()
        let autoColorMode = (AppSettings.shared.panelBackgroundStyle == .autoMenuBar)
        let needsColorSample = autoColorMode && (forceRefresh || (now - lastColorSampleTime) > 120.0)

        let targets: [MenuBarItemInfo]
        if forceRefresh {
            targets = items
        } else {
            cacheLock.lock()
            targets = items.filter { item in
                if cache[CacheKey(windowID: item.windowID, isDark: dark)] != nil {
                    return false
                }
                if let blankAt = blankWIDTimestamp[item.windowID], (now - blankAt) < 45.0 {
                    return false
                }
                return true
            }
            cacheLock.unlock()
        }

        if targets.isEmpty && !needsColorSample {
            DispatchQueue.main.async { completion() }
            return
        }

        cacheLock.lock()
        if isCapturing && !forceRefresh {
            cacheLock.unlock()
            DispatchQueue.main.async { completion() }
            return
        }
        isCapturing = true
        cacheLock.unlock()

        // Snapshot color sample rect on main thread if needed (< 0.02ms)
        var sampleRect: CGRect?
        if needsColorSample {
            let grabRect = {
                guard let screen = NSScreen.screenWithMouse() ?? NSScreen.main ?? NSScreen.screens.first,
                      let primary = NSScreen.screens.first else { return }
                let cgTop = primary.frame.height - screen.frame.maxY
                let mbH = screen.menuBarHeight
                let blank = MenuBarScanner.shared.blankMenuBarInterval(on: screen)
                let sampleX = blank.map { ($0.lowerBound + $0.upperBound) / 2.0 } ?? (screen.frame.minX + screen.frame.width * 0.42)
                sampleRect = CGRect(x: max(screen.frame.minX + 20, sampleX - 12), y: cgTop + max(2, mbH * 0.25), width: 24, height: max(4, mbH * 0.5))
            }
            if Thread.isMainThread { grabRect() } else { DispatchQueue.main.sync(execute: grabRect) }
        }

        captureQueue.async {
            defer {
                self.cacheLock.lock()
                self.isCapturing = false
                self.cacheLock.unlock()
            }

            var capturedAny = false
            let activeSet = Set(items.map { $0.windowID })
            self.pruneDeadWindowsIfNeeded(activeWIDs: activeSet)

            for item in targets {
                if let cgImg = self.captureSingleWindow(windowID: item.windowID), !self.isNearlyEmpty(cgImg) {
                    let pointSize = NSSize(width: max(16, item.frame.width), height: max(16, item.frame.height))
                    let nsImg = NSImage(cgImage: cgImg, size: pointSize)
                    self.cacheLock.lock()
                    self.cache[CacheKey(windowID: item.windowID, isDark: dark)] = nsImg
                    self.blankWIDTimestamp.removeValue(forKey: item.windowID)
                    self.cacheLock.unlock()
                    capturedAny = true
                } else {
                    self.cacheLock.lock()
                    self.blankWIDTimestamp[item.windowID] = now
                    self.cacheLock.unlock()
                }
            }

            var sampledColor: CodableRGBA?
            if let rect = sampleRect,
               let fn = self.createImageFn,
               let strip = fn(rect, [.optionOnScreenOnly], kCGNullWindowID, [.nominalResolution]) {
                sampledColor = self.averageColor(of: strip)
                if sampledColor != nil {
                    self.lastColorSampleTime = now
                }
            }

            DispatchQueue.main.async {
                if let sampledColor, AppSettings.shared.sampledMenuBarColor != sampledColor {
                    AppSettings.shared.sampledMenuBarColor = sampledColor
                }
                if capturedAny {
                    MenuBarScanner.shared.scanAsync()
                }
                completion()
            }
        }
    }

    private func captureSingleWindow(windowID: CGWindowID) -> CGImage? {
        guard let fn = createImageFromArrayFn else { return nil }
        let rawPtr = UnsafeRawPointer(bitPattern: Int(windowID))
        var values: [UnsafeRawPointer?] = [rawPtr]
        let cfArray = values.withUnsafeMutableBufferPointer { buf -> CFArray? in
            CFArrayCreate(kCFAllocatorDefault, buf.baseAddress, 1, nil)
        }
        guard let cfArray else { return nil }
        return fn(.null, cfArray, [.boundsIgnoreFraming, .bestResolution])
    }

    private func averageColor(of img: CGImage) -> CodableRGBA? {
        let w = min(max(1, img.width), 24)
        let h = min(max(1, img.height), 12)
        let bytesPerRow = w * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * h)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buffer,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        var rSum = 0.0, gSum = 0.0, bSum = 0.0
        let count = Double(w * h)
        for i in stride(from: 0, to: buffer.count, by: 4) {
            rSum += Double(buffer[i]) / 255.0
            gSum += Double(buffer[i + 1]) / 255.0
            bSum += Double(buffer[i + 2]) / 255.0
        }
        guard count > 0 else { return nil }
        return CodableRGBA(red: rSum / count, green: gSum / count, blue: bSum / count, alpha: 0.90)
    }

    private func isNearlyEmpty(_ image: CGImage?) -> Bool {
        guard let image, image.width >= 2, image.height >= 2 else { return true }
        let sampleW = min(image.width, 32)
        let sampleH = min(image.height, 24)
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
