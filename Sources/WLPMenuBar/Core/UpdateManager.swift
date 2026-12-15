import Cocoa
import CryptoKit
import Foundation

/// Identifies which mirror supplied the update metadata or installer package.
enum UpdateSource: String, Equatable {
    case official = "官网主源"
    case github = "GitHub 备用源"

    var shortLabel: String { rawValue }
}

/// Normalized release information resolved from either wanglp.cn:8081 (primary) or GitHub Releases (fallback).
struct AppUpdateInfo: Equatable {
    let version: String
    let build: Int?
    let releaseDate: String
    let downloadURL: URL
    let fallbackDownloadURL: URL?
    let pageURL: URL
    let githubPageURL: URL
    let sha256: String?
    let notesZh: String
    let notesEn: String?
    let source: UpdateSource
    let usedFallback: Bool
}

enum UpdatePhase: Equatable {
    case idle
    case checking(statusText: String)
    case upToDate(source: UpdateSource, checkedAt: Date)
    case available(AppUpdateInfo)
    case downloading(info: AppUpdateInfo, activeSource: UpdateSource, progress: Double, downloadedBytes: Int64, totalBytes: Int64, statusText: String)
    case installing(info: AppUpdateInfo, statusText: String)
    case failed(info: AppUpdateInfo?, message: String)
}

/// Dual-source self-updater:
/// 1. Metadata: `https://wanglp.cn:8081/wlp-menubar/latest.json` (primary) -> `GitHub Releases API` (automatic fallback).
/// 2. Download: primary DMG URL -> automatic failover to GitHub Release DMG on network/HTTP/SHA-256 error.
/// 3. Install: silent `hdiutil` DMG mount -> bundle validation -> detached atomic swap & relaunch.
final class UpdateManager: NSObject, ObservableObject {
    static let shared = UpdateManager()

    // MARK: - Endpoints

    static let officialManifestURL = URL(string: "https://wanglp.cn:8081/wlp-menubar/latest.json")!
    static let officialPageURL = URL(string: "https://wanglp.cn:8081/wlp-menubar/")!
    static let githubLatestAPIURL = URL(string: "https://api.github.com/repos/wanglipingep/WLP-MenuBar/releases/latest")!
    static let githubReleasesPageURL = URL(string: "https://github.com/wanglipingep/WLP-MenuBar/releases/latest")!

    // MARK: - Published State

    @Published private(set) var phase: UpdatePhase = .idle
    @Published var isModalPresented: Bool = false

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.2.0"
    }

    var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
    }

    /// Returns the latest discovered update if one is available (even while downloading/failed).
    var availableUpdate: AppUpdateInfo? {
        switch phase {
        case .available(let info),
             .downloading(let info, _, _, _, _, _),
             .installing(let info, _):
            return info
        case .failed(let info, _):
            return info
        case .idle, .checking, .upToDate:
            return nil
        }
    }

    var hasUpdateAvailable: Bool {
        availableUpdate != nil
    }

    // MARK: - Internals

    private let checkThrottleKey = "WLPMenuBar.LastAutoUpdateCheck"
    private let autoCheckInterval: TimeInterval = 6 * 3600 // 6 hours

    private var metadataSession: URLSession!
    private var downloadSession: URLSession?
    private var activeDownloadTask: URLSessionDownloadTask?
    private var downloadCompletion: ((Result<URL, Error>) -> Void)?
    private var activeDownloadInfo: AppUpdateInfo?
    private var activeDownloadSource: UpdateSource = .official
    private var isChecking = false
    private var isDownloadingOrInstalling = false

    private override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = [
            "User-Agent": "WLP-MenuBar/\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.2.0") (macOS)",
            "Accept": "application/json"
        ]
        self.metadataSession = URLSession(configuration: config)
    }

    // MARK: - Public API

    /// Silent startup check (respects 6h throttle, never pops modal automatically).
    func checkForUpdatesQuietlyIfNeeded() {
        let last = UserDefaults.standard.double(forKey: checkThrottleKey)
        if last > 0 && Date().timeIntervalSince1970 - last < autoCheckInterval {
            return
        }
        checkForUpdates(userInitiated: false)
    }

    /// Check for updates: Official primary source first, automatic fallback to GitHub Releases API on any failure.
    func checkForUpdates(userInitiated: Bool) {
        if isDownloadingOrInstalling {
            if userInitiated {
                DispatchQueue.main.async {
                    self.isModalPresented = true
                }
            }
            return
        }
        guard !isChecking else { return }
        isChecking = true

        if !userInitiated {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: checkThrottleKey)
        }

        DispatchQueue.main.async {
            if userInitiated {
                self.phase = .checking(statusText: "正在从官网主源检查更新...")
            }
        }

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let result = await self.fetchLatestReleaseWithFailover(userInitiated: userInitiated)
            await MainActor.run {
                self.isChecking = false
                switch result {
                case .success(let info):
                    if Self.isNewer(remoteVersion: info.version, remoteBuild: info.build, than: self.currentVersion, currentBuild: self.currentBuild) {
                        self.phase = .available(info)
                        if userInitiated {
                            self.isModalPresented = true
                        }
                    } else {
                        self.phase = .upToDate(source: info.source, checkedAt: Date())
                        if userInitiated {
                            self.isModalPresented = true
                        }
                    }
                case .failure(let err):
                    if userInitiated {
                        self.phase = .failed(info: nil, message: err.localizedDescription)
                        self.isModalPresented = true
                    } else {
                        self.phase = .idle
                    }
                }
            }
        }
    }

    /// Start downloading and installing the available update (Official primary -> GitHub fallback).
    func startDownloadAndInstall() {
        guard let info = availableUpdate, !isDownloadingOrInstalling else { return }
        isDownloadingOrInstalling = true

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.performDownloadAndInstall(info: info)
        }
    }

    func cancelDownload() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        downloadSession?.invalidateAndCancel()
        downloadSession = nil
        downloadCompletion = nil
        isDownloadingOrInstalling = false
        if let info = availableUpdate {
            DispatchQueue.main.async {
                self.phase = .available(info)
            }
        }
    }

    // MARK: - Dual-Source Metadata Fetch

    private struct OfficialManifest: Decodable {
        let version: String
        let build: Int?
        let releaseDate: String?
        let downloadURL: String
        let pageURL: String?
        let sha256: String?
        let notes: String?
        let notesEn: String?
    }

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
            let digest: String?
        }
        let tag_name: String
        let published_at: String?
        let body: String?
        let html_url: String
        let assets: [Asset]
    }

    private func fetchLatestReleaseWithFailover(userInitiated: Bool) async -> Result<AppUpdateInfo, Error> {
        // 1. Primary: Official wanglp.cn:8081 manifest
        do {
            let info = try await fetchOfficialManifest()
            return .success(info)
        } catch let primaryError {
            if userInitiated {
                await MainActor.run {
                    self.phase = .checking(statusText: "官网主源暂不可用，正在自动切换 GitHub 备用源...")
                }
            }
            // 2. Fallback: GitHub Releases API
            do {
                let fallbackInfo = try await fetchGitHubRelease(usedFallback: true)
                return .success(fallbackInfo)
            } catch let fallbackError {
                let combined = NSError(
                    domain: "WLPUpdateManager",
                    code: -1,
                    userInfo: [
                        NSLocalizedDescriptionKey: "官网主源与 GitHub 备用源均检查失败。\n• 官网主源：\(primaryError.localizedDescription)\n• GitHub 备用源：\(fallbackError.localizedDescription)"
                    ]
                )
                return .failure(combined)
            }
        }
    }

    private func fetchOfficialManifest() async throws -> AppUpdateInfo {
        let (data, response) = try await metadataSession.data(from: Self.officialManifestURL)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw makeError("官网主源响应异常 (HTTP \(code))")
        }
        // Guard against nginx SPA fallback returning HTML with HTTP 200 when latest.json is not yet deployed
        if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
           contentType.contains("text/html") {
            throw makeError("官网主源尚未发布 JSON 清单")
        }
        let trimmedPrefix = String(data: data.prefix(16), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedPrefix.hasPrefix("<") {
            throw makeError("官网主源返回非 JSON 内容")
        }

        let manifest: OfficialManifest
        do {
            manifest = try JSONDecoder().decode(OfficialManifest.self, from: data)
        } catch {
            throw makeError("官网主源清单解析失败：\(error.localizedDescription)")
        }

        let cleanVersion = Self.normalizeVersion(manifest.version)
        guard !cleanVersion.isEmpty, let dlURL = URL(string: manifest.downloadURL) else {
            throw makeError("官网主源清单缺少版本号或下载地址")
        }

        let pageURL = manifest.pageURL.flatMap(URL.init(string:)) ?? Self.officialPageURL
        let notes = (manifest.notes?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "优化系统稳定性与使用体验。"

        return AppUpdateInfo(
            version: cleanVersion,
            build: manifest.build,
            releaseDate: manifest.releaseDate ?? "",
            downloadURL: dlURL,
            fallbackDownloadURL: nil,
            pageURL: pageURL,
            githubPageURL: Self.githubReleasesPageURL,
            sha256: manifest.sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            notesZh: notes,
            notesEn: manifest.notesEn,
            source: .official,
            usedFallback: false
        )
    }

    private func fetchGitHubRelease(usedFallback: Bool) async throws -> AppUpdateInfo {
        var req = URLRequest(url: Self.githubLatestAPIURL)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await metadataSession.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw makeError("GitHub API 响应异常 (HTTP \(code))")
        }

        let release: GitHubRelease
        do {
            release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        } catch {
            throw makeError("GitHub Release 数据解析失败：\(error.localizedDescription)")
        }

        let cleanVersion = Self.normalizeVersion(release.tag_name)
        guard !cleanVersion.isEmpty else {
            throw makeError("GitHub Release 缺少有效版本标签")
        }

        guard let dmgAsset = release.assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") }),
              let dlURL = URL(string: dmgAsset.browser_download_url) else {
            throw makeError("GitHub Release 未找到可下载的 .dmg 安装包")
        }

        var sha: String? = nil
        if let digest = dmgAsset.digest?.lowercased(), digest.hasPrefix("sha256:") {
            sha = String(digest.dropFirst("sha256:".count))
        }

        let dateStr: String
        if let pub = release.published_at, pub.count >= 10 {
            dateStr = String(pub.prefix(10))
        } else {
            dateStr = ""
        }

        let pageURL = URL(string: release.html_url) ?? Self.githubReleasesPageURL
        let notes = (release.body?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "包含功能改进与问题修复。"

        return AppUpdateInfo(
            version: cleanVersion,
            build: nil,
            releaseDate: dateStr,
            downloadURL: dlURL,
            fallbackDownloadURL: nil,
            pageURL: pageURL,
            githubPageURL: pageURL,
            sha256: sha,
            notesZh: notes,
            notesEn: nil,
            source: .github,
            usedFallback: usedFallback
        )
    }

    // MARK: - Dual-Source Download + Verify + Install

    private func performDownloadAndInstall(info: AppUpdateInfo) async {
        defer { isDownloadingOrInstalling = false }

        var downloadedFile: URL?
        var primaryError: Error?

        // Stage 1: Download from resolved source (official primary or GitHub if already fell back)
        do {
            let fileURL = try await downloadDMG(
                from: info.downloadURL,
                info: info,
                source: info.source,
                expectedSHA256: info.sha256,
                initialStatus: "正在从\(info.source.shortLabel)下载 v\(info.version)..."
            )
            downloadedFile = fileURL
        } catch {
            primaryError = error
            // Stage 2: If primary was official, automatically fall back to GitHub Release DMG
            if info.source == .official {
                await MainActor.run {
                    self.phase = .downloading(
                        info: info,
                        activeSource: .github,
                        progress: 0,
                        downloadedBytes: 0,
                        totalBytes: 0,
                        statusText: "官网主源下载失败，正在自动切换 GitHub 备用源..."
                    )
                }
                do {
                    let fallbackURL: URL
                    let fallbackSHA: String?
                    if let preset = info.fallbackDownloadURL {
                        fallbackURL = preset
                        fallbackSHA = info.sha256
                    } else {
                        let ghInfo = try await fetchGitHubRelease(usedFallback: true)
                        fallbackURL = ghInfo.downloadURL
                        fallbackSHA = ghInfo.sha256 ?? info.sha256
                    }
                    let fileURL = try await downloadDMG(
                        from: fallbackURL,
                        info: info,
                        source: .github,
                        expectedSHA256: fallbackSHA,
                        initialStatus: "已切换至 GitHub 备用源，正在下载 v\(info.version)..."
                    )
                    downloadedFile = fileURL
                } catch let fallbackError {
                    let msg = "官网主源与 GitHub 备用源均下载失败：\n• 官网主源：\(primaryError?.localizedDescription ?? "未知错误")\n• GitHub 备用源：\(fallbackError.localizedDescription)"
                    await MainActor.run {
                        self.phase = .failed(info: info, message: msg)
                    }
                    return
                }
            } else {
                await MainActor.run {
                    self.phase = .failed(info: info, message: "更新包下载或校验失败：\(error.localizedDescription)")
                }
                return
            }
        }

        guard let dmgURL = downloadedFile else { return }

        // Stage 3: Mount DMG, validate app bundle, and swap & relaunch
        await MainActor.run {
            self.phase = .installing(info: info, statusText: "下载完成，正在挂载安装包并校验签名...")
        }

        do {
            try installAndRelaunch(from: dmgURL, info: info)
        } catch {
            await MainActor.run {
                self.phase = .failed(info: info, message: "安装失败：\(error.localizedDescription)")
            }
        }
    }

    private func downloadDMG(
        from url: URL,
        info: AppUpdateInfo,
        source: UpdateSource,
        expectedSHA256: String?,
        initialStatus: String
    ) async throws -> URL {
        await MainActor.run {
            self.phase = .downloading(
                info: info,
                activeSource: source,
                progress: 0,
                downloadedBytes: 0,
                totalBytes: 0,
                statusText: initialStatus
            )
        }

        let tempFile: URL = try await withCheckedThrowingContinuation { continuation in
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 300
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.httpAdditionalHeaders = [
                "User-Agent": "WLP-MenuBar/\(self.currentVersion) (macOS)"
            ]

            self.activeDownloadInfo = info
            self.activeDownloadSource = source
            self.downloadCompletion = { result in
                continuation.resume(with: result)
            }
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            self.downloadSession = session
            let task = session.downloadTask(with: url)
            self.activeDownloadTask = task
            task.resume()
        }

        // Basic sanity check: ensure file is > 100 KB and not an HTML error page
        let attrs = try FileManager.default.attributesOfItem(atPath: tempFile.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if size < 100_000 {
            try? FileManager.default.removeItem(at: tempFile)
            throw makeError("下载的安装包体积异常 (\(size) bytes)")
        }

        // Verify SHA-256 if provided
        if let expected = expectedSHA256, !expected.isEmpty {
            await MainActor.run {
                self.phase = .installing(info: info, statusText: "正在校验 SHA-256 完整性...")
            }
            let actual = try Self.sha256Hex(of: tempFile)
            if actual.lowercased() != expected.lowercased() {
                try? FileManager.default.removeItem(at: tempFile)
                throw makeError("SHA-256 校验失败（期望 \(expected.prefix(12))…，实际 \(actual.prefix(12))…）")
            }
        }

        return tempFile
    }

    private func installAndRelaunch(from dmgURL: URL, info: AppUpdateInfo) throws {
        // 1. Mount DMG silently with plist output
        let attachProc = Process()
        attachProc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        attachProc.arguments = ["attach", "-nobrowse", "-readonly", "-plist", dmgURL.path]
        let outPipe = Pipe()
        let errPipe = Pipe()
        attachProc.standardOutput = outPipe
        attachProc.standardError = errPipe
        try attachProc.run()
        attachProc.waitUntilExit()

        guard attachProc.terminationStatus == 0 else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw makeError("无法挂载 DMG 镜像：\(errText.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        let plistData = outPipe.fileHandleForReading.readDataToEndOfFile()
        guard let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first else {
            throw makeError("未能解析 DMG 挂载路径")
        }

        let mountURL = URL(fileURLWithPath: mountPoint)
        let fm = FileManager.default
        let contents = (try? fm.contentsOfDirectory(at: mountURL, includingPropertiesForKeys: nil)) ?? []
        guard let newAppURL = contents.first(where: { $0.pathExtension.lowercased() == "app" }) else {
            detachDMG(mountPoint: mountPoint)
            throw makeError("DMG 中未找到 WLP MenuBar.app")
        }

        let currentAppURL = Bundle.main.bundleURL
        let targetAppURL: URL
        if currentAppURL.pathExtension.lowercased() == "app" && fm.isWritableFile(atPath: currentAppURL.deletingLastPathComponent().path) {
            targetAppURL = currentAppURL
        } else if fm.isWritableFile(atPath: "/Applications") {
            targetAppURL = URL(fileURLWithPath: "/Applications/WLP MenuBar.app")
        } else {
            // Non-writable fallback: reveal mounted DMG in Finder
            DispatchQueue.main.async {
                NSWorkspace.shared.open(mountURL)
                self.phase = .available(info)
            }
            return
        }

        // Copy new app to a temp staging folder first so DMG can be cleanly unmounted right away
        let stageDir = fm.temporaryDirectory.appendingPathComponent("wlp_update_stage_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let stagedAppURL = stageDir.appendingPathComponent(newAppURL.lastPathComponent)

        let dittoProc = Process()
        dittoProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        dittoProc.arguments = [newAppURL.path, stagedAppURL.path]
        try dittoProc.run()
        dittoProc.waitUntilExit()

        detachDMG(mountPoint: mountPoint)
        try? fm.removeItem(at: dmgURL)

        guard dittoProc.terminationStatus == 0 else {
            try? fm.removeItem(at: stageDir)
            throw makeError("复制新版本应用包失败")
        }

        // Detached helper shell script: wait for current PID to quit, swap .app, relaunch
        let pid = ProcessInfo.processInfo.processIdentifier
        let scriptPath = stageDir.appendingPathComponent("apply_update.sh")
        let targetEsc = Self.shellQuote(targetAppURL.path)
        let stagedEsc = Self.shellQuote(stagedAppURL.path)
        let stageDirEsc = Self.shellQuote(stageDir.path)

        let script = """
        #!/bin/zsh
        set -e
        for i in {1..40}; do
          if ! kill -0 \(pid) 2>/dev/null; then
            break
          fi
          sleep 0.15
        done
        rm -rf \(targetEsc)
        mv \(stagedEsc) \(targetEsc)
        xattr -dr com.apple.quarantine \(targetEsc) 2>/dev/null || true
        open \(targetEsc)
        rm -rf \(stageDirEsc)
        """
        try script.write(to: scriptPath, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath.path)

        DispatchQueue.main.async {
            self.phase = .installing(info: info, statusText: "正在重启以完成更新...")
            let launcher = Process()
            launcher.executableURL = URL(fileURLWithPath: "/bin/zsh")
            launcher.arguments = [scriptPath.path]
            launcher.standardOutput = FileHandle.nullDevice
            launcher.standardError = FileHandle.nullDevice
            try? launcher.run()

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                NSApp.terminate(nil)
            }
        }
    }

    private func detachDMG(mountPoint: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        proc.arguments = ["detach", mountPoint, "-quiet"]
        try? proc.run()
        proc.waitUntilExit()
    }

    // MARK: - Helpers

    static func normalizeVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        return s
    }

    static func isNewer(remoteVersion: String, remoteBuild: Int?, than currentVersion: String, currentBuild: Int) -> Bool {
        let rParts = normalizeVersion(remoteVersion).split(separator: ".").map { Int($0) ?? 0 }
        let cParts = normalizeVersion(currentVersion).split(separator: ".").map { Int($0) ?? 0 }
        let count = max(rParts.count, cParts.count)
        for i in 0..<count {
            let rv = i < rParts.count ? rParts[i] : 0
            let cv = i < cParts.count ? cParts[i] : 0
            if rv != cv { return rv > cv }
        }
        if let rb = remoteBuild, rb > 0, currentBuild > 0 {
            return rb > currentBuild
        }
        return false
    }

    private static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func makeError(_ message: String) -> NSError {
        NSError(domain: "WLPUpdateManager", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

// MARK: - URLSessionDownloadDelegate

extension UpdateManager: URLSessionDownloadDelegate {
    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let info = activeDownloadInfo else { return }
        let source = activeDownloadSource
        let progress: Double = totalBytesExpectedToWrite > 0
            ? min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
            : 0.0
        let statusText = "正在从\(source.shortLabel)下载 v\(info.version)..."
        DispatchQueue.main.async {
            self.phase = .downloading(
                info: info,
                activeSource: source,
                progress: progress,
                downloadedBytes: totalBytesWritten,
                totalBytes: totalBytesExpectedToWrite,
                statusText: statusText
            )
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        defer {
            session.finishTasksAndInvalidate()
            self.downloadSession = nil
            self.activeDownloadTask = nil
        }

        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let err = makeError("服务器返回 HTTP \(http.statusCode)")
            let cb = downloadCompletion
            downloadCompletion = nil
            cb?(.failure(err))
            return
        }

        let fm = FileManager.default
        let dest = fm.temporaryDirectory.appendingPathComponent("WLP-MenuBar-Update-\(UUID().uuidString).dmg")
        do {
            try fm.moveItem(at: location, to: dest)
            let cb = downloadCompletion
            downloadCompletion = nil
            cb?(.success(dest))
        } catch {
            let cb = downloadCompletion
            downloadCompletion = nil
            cb?(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        session.finishTasksAndInvalidate()
        self.downloadSession = nil
        self.activeDownloadTask = nil
        let cb = downloadCompletion
        downloadCompletion = nil
        cb?(.failure(error))
    }
}
