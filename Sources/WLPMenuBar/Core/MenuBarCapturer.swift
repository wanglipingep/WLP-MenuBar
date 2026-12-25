import Cocoa
import CoreGraphics

/// Ultra-lightweight Retina icon capturer with strict privacy-indicator hygiene.
/// - ZERO `ScreenCaptureKit` / `ReplayKit` / full-screen `CGWindowListCreateImage` calls!
/// - On macOS 27+ (or when `useAppIconsOnlyInPanel` is enabled): performs **ZERO** CoreGraphics pixel captures,
///   so Apple's purple Screen Recording indicator pill (`replayd`) NEVER appears!
/// - On macOS 13–26 (when live status-item thumbnails are enabled): lazily captures ONLY uncached hidden status-item
///   windows via `CGWindowListCreateImageFromArray` when the Aggregation Bar opens (never on background app/Space events),
///   with a 10-minute blank-window negative cache to prevent periodic indicator re-triggers.
final class MenuBarCapturer {
    static let shared = MenuBarCapturer()

    private struct CacheKey: Hashable {
        let windowID: CGWindowID
        let isDark: Bool
    }

    private var cache: [CacheKey: NSImage] = [:]
    private var blankWIDTimestamp: [CGWindowID: CFTimeInterval] = [:]
    private let cacheLock = NSLock()

    private let captureQueue = DispatchQueue(label: "com.wlp.menubar.capturer", qos: .utility)
    private var isCapturing = false

    private typealias CGWindowListCreateImageFromArrayFunc = @convention(c) (
        CGRect,
        CFArray,
        CGWindowImageOption
    ) -> CGImage?

    private let createImageFromArrayFn: CGWindowListCreateImageFromArrayFunc?

    private init() {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        if let sym = dlsym(rtldDefault, "CGWindowListCreateImageFromArray") {
            createImageFromArrayFn = unsafeBitCast(sym, to: CGWindowListCreateImageFromArrayFunc.self)
        } else {
            createImageFromArrayFn = nil
        }
    }

    var isMenuBarDark: Bool {
        let appearance = MenuBarHider.shared.mainStatusItem?.button?.effectiveAppearance
            ?? NSApplication.shared.effectiveAppearance
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// Adaptive frosted glass tint derived purely from system appearance (ZERO screen capture calls!).
    func refreshAppearanceBasedMenuBarColor() {
        let dark = isMenuBarDark
        let adaptive = dark
            ? CodableRGBA(red: 0.10, green: 0.12, blue: 0.16, alpha: 0.52)
            : CodableRGBA(red: 0.96, green: 0.97, blue: 0.99, alpha: 0.56)
        DispatchQueue.main.async {
            if AppSettings.shared.sampledMenuBarColor != adaptive {
                AppSettings.shared.sampledMenuBarColor = adaptive
            }
        }
    }

    func cachedImage(for windowID: CGWindowID) -> NSImage? {
        if MacOS27MenuBarBackend.isMacOS27OrNewer || AppSettings.shared.useAppIconsOnlyInPanel {
            return nil
        }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        let dark = isMenuBarDark
        return cache[CacheKey(windowID: windowID, isDark: dark)]
            ?? cache[CacheKey(windowID: windowID, isDark: !dark)]
    }

    func clearCache() {
        cacheLock.lock()
        cache.removeAll()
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
        refreshAppearanceBasedMenuBarColor()

        // On macOS 27+ (MenuBarAgent unified host) OR when user opts into zero-capture app icons,
        // NEVER invoke any CoreGraphics pixel capture API — keeps the system Screen Recording indicator 100% off!
        if MacOS27MenuBarBackend.isMacOS27OrNewer || AppSettings.shared.useAppIconsOnlyInPanel {
            DispatchQueue.main.async { completion() }
            return
        }

        guard PermissionManager.shared.fastHasScreenRecording else {
            DispatchQueue.main.async { completion() }
            return
        }

        let dark = isMenuBarDark
        let now = CACurrentMediaTime()

        // Filter out synthetic windowIDs (0x7000_0000+) and already-cached / recently-blank windows
        let realItems = items.filter { $0.windowID > 0 && $0.windowID < 0x7000_0000 }
        let targets: [MenuBarItemInfo]
        if forceRefresh {
            targets = realItems
        } else {
            cacheLock.lock()
            targets = realItems.filter { item in
                if cache[CacheKey(windowID: item.windowID, isDark: dark)] != nil {
                    return false
                }
                if let blankAt = blankWIDTimestamp[item.windowID], (now - blankAt) < 600.0 {
                    return false
                }
                return true
            }
            cacheLock.unlock()
        }

        if targets.isEmpty {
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

        captureQueue.async {
            defer {
                self.cacheLock.lock()
                self.isCapturing = false
                self.cacheLock.unlock()
            }

            var capturedAny = false
            let activeSet = Set(realItems.map { $0.windowID })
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

            DispatchQueue.main.async {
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
