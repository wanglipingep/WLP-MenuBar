import Cocoa
import SwiftUI

/// Modal sheet inspired by the reference screenshot:
/// Header (icon + title + version diff + date + source badge + close)
/// Optional red error banner / download progress card
/// Scrollable Markdown release notes card
/// Bottom primary CTA button ("立即更新" / "重试") + secondary "GitHub" button.
struct UpdateModalView: View {
    @ObservedObject var updater: UpdateManager
    @State private var notesLanguage: NotesLang = .zh

    private enum NotesLang: String {
        case zh = "中文"
        case en = "EN"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerRow

            switch updater.phase {
            case .checking(let statusText):
                checkingBody(statusText: statusText)
            case .upToDate(let source, _):
                upToDateBody(source: source)
            case .available(let info):
                releaseNotesCard(for: info)
                footerButtons(info: info, isError: false, isBusy: false)
            case .downloading(let info, let activeSource, let progress, let downloaded, let total, let statusText):
                progressCard(activeSource: activeSource, progress: progress, downloaded: downloaded, total: total, statusText: statusText)
                releaseNotesCard(for: info)
                footerButtons(info: info, isError: false, isBusy: true)
            case .installing(let info, let statusText):
                installingCard(statusText: statusText)
                releaseNotesCard(for: info)
                footerButtons(info: info, isError: false, isBusy: true)
            case .failed(let info, let message):
                errorBanner(message: message)
                if let info {
                    releaseNotesCard(for: info)
                }
                footerButtons(info: info, isError: true, isBusy: false)
            case .idle:
                checkingBody(statusText: "准备检查更新...")
            }
        }
        .padding(20)
        .frame(width: 480)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                Circle()
                    .fill(headerAccentColor.opacity(0.14))
                    .frame(width: 36, height: 36)
                Circle()
                    .strokeBorder(headerAccentColor.opacity(0.65), lineWidth: 1.5)
                    .frame(width: 36, height: 36)
                Image(systemName: headerIconName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(headerAccentColor)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(headerTitle)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.primary)

                    if let info = updater.availableUpdate {
                        sourceBadge(info.source, usedFallback: info.usedFallback)
                    }
                }

                if let info = updater.availableUpdate {
                    HStack(spacing: 6) {
                        Text("v\(updater.currentVersion)")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text("→")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Text("v\(info.version)")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundColor(Color(red: 0.16, green: 0.78, blue: 0.44))
                        if !info.releaseDate.isEmpty {
                            Text(info.releaseDate)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 4)
                        }
                    }
                } else {
                    Text("当前版本 v\(updater.currentVersion) · 官网主源优先 → GitHub 备用源")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                updater.isModalPresented = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.primary.opacity(0.06)))
            }
            .buttonStyle(.plain)
            .help("关闭")
        }
    }

    private var headerTitle: String {
        switch updater.phase {
        case .available, .downloading, .installing:
            return "发现新版本"
        case .failed(let info, _):
            return info != nil ? "发现新版本" : "检查更新失败"
        case .upToDate:
            return "已是最新版本"
        case .checking, .idle:
            return "检查更新"
        }
    }

    private var headerIconName: String {
        switch updater.phase {
        case .upToDate:
            return "checkmark"
        case .failed(nil, _):
            return "exclamationmark.triangle"
        default:
            return "arrow.up"
        }
    }

    private var headerAccentColor: Color {
        switch updater.phase {
        case .upToDate:
            return Color(red: 0.16, green: 0.74, blue: 0.42)
        case .available, .downloading, .installing:
            return Color(red: 0.94, green: 0.36, blue: 0.42)
        case .failed:
            return Color(red: 0.94, green: 0.36, blue: 0.42)
        case .checking, .idle:
            return .accentColor
        }
    }

    private func sourceBadge(_ source: UpdateSource, usedFallback: Bool) -> some View {
        let label = usedFallback ? "GitHub 备用源" : source.shortLabel
        let color: Color = (source == .official && !usedFallback)
            ? Color(red: 0.12, green: 0.68, blue: 0.35)
            : Color.blue
        return Text(label)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundColor(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
            .overlay(Capsule().strokeBorder(color.opacity(0.32), lineWidth: 0.7))
    }

    // MARK: - Banners & Progress

    private func errorBanner(message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 14))
                .foregroundColor(Color(red: 0.95, green: 0.42, blue: 0.46))
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 12.5))
                .foregroundColor(Color(red: 0.95, green: 0.48, blue: 0.50))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.red.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.red.opacity(0.35), lineWidth: 1)
        )
    }

    private func progressCard(
        activeSource: UpdateSource,
        progress: Double,
        downloaded: Int64,
        total: Int64,
        statusText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(statusText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.primary)
                Spacer()
                Text(byteProgressText(downloaded: downloaded, total: total, progress: progress))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: progress, total: 1.0)
                .progressViewStyle(.linear)
                .tint(.accentColor)
            HStack(spacing: 6) {
                Text("当前下载源：\(activeSource.shortLabel)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                if activeSource == .official {
                    Text("失败将自动切换 GitHub 备用源")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.accentColor.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 1)
        )
    }

    private func installingCard(statusText: String) -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(statusText)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(.primary)
            Spacer()
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.accentColor.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 1)
        )
    }

    private func checkingBody(statusText: String) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(statusText)
                    .font(.system(size: 13))
                    .foregroundColor(.primary)
                Spacer()
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
    }

    private func upToDateBody(source: UpdateSource) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 22))
                    .foregroundColor(Color(red: 0.16, green: 0.74, blue: 0.42))
                VStack(alignment: .leading, spacing: 3) {
                    Text("WLP MenuBar v\(updater.currentVersion) 已是最新版本")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("本次检测源：\(source.shortLabel)（官网主源优先 → 失败自动切换 GitHub 备用源）")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.green.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.green.opacity(0.25), lineWidth: 1)
            )

            HStack(spacing: 10) {
                Button {
                    updater.checkForUpdates(userInitiated: true)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                        Text("重新检查")
                    }
                    .font(.system(size: 13, weight: .medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    NSWorkspace.shared.open(UpdateManager.githubReleasesPageURL)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.right.square")
                        Text("GitHub")
                    }
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    // MARK: - Release Notes Card

    private func releaseNotesCard(for info: AppUpdateInfo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("v\(info.version) 更新日志")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.primary)
                Spacer()
                if info.notesEn != nil {
                    HStack(spacing: 2) {
                        langTogglePill(.zh)
                        langTogglePill(.en)
                    }
                    .padding(2)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.06)))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    let rawNotes = (notesLanguage == .en ? (info.notesEn ?? info.notesZh) : info.notesZh)
                    ForEach(Array(parseNoteLines(rawNotes).enumerated()), id: \.offset) { _, line in
                        noteLineView(line)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            .frame(minHeight: 160, maxHeight: 240)
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
        )
    }

    private func langTogglePill(_ lang: NotesLang) -> some View {
        let selected = notesLanguage == lang
        return Button {
            notesLanguage = lang
        } label: {
            Text(lang.rawValue)
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? .primary : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(selected ? Color(nsColor: .controlBackgroundColor) : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Footer Buttons

    private func footerButtons(info: AppUpdateInfo?, isError: Bool, isBusy: Bool) -> some View {
        HStack(spacing: 10) {
            if isBusy {
                Button {
                    updater.cancelDownload()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "xmark.circle")
                        Text("取消下载")
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
            } else {
                Button {
                    if info != nil {
                        updater.startDownloadAndInstall()
                    } else {
                        updater.checkForUpdates(userInitiated: true)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isError ? "arrow.clockwise" : "arrow.down.circle.fill")
                        Text(isError ? "重试" : "立即下载并安装")
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.16, green: 0.48, blue: 0.96))
            }

            Button {
                NSWorkspace.shared.open(info?.githubPageURL ?? UpdateManager.githubReleasesPageURL)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.up.right.square")
                    Text("GitHub")
                }
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
            .buttonStyle(.bordered)
        }
        .padding(.top, 2)
    }

    // MARK: - Simple Markdown Note Line Renderer

    private enum NoteLine {
        case heading(String)
        case bullet(String)
        case paragraph(String)
    }

    private func parseNoteLines(_ text: String) -> [NoteLine] {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { line in
                if line.hasPrefix("### ") {
                    return .heading(String(line.dropFirst(4)))
                } else if line.hasPrefix("## ") {
                    return .heading(String(line.dropFirst(3)))
                } else if line.hasPrefix("# ") {
                    return .heading(String(line.dropFirst(2)))
                } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                    return .bullet(String(line.dropFirst(2)))
                } else {
                    return .paragraph(line)
                }
            }
    }

    @ViewBuilder
    private func noteLineView(_ line: NoteLine) -> some View {
        switch line {
        case .heading(let s):
            Text(inlineMarkdown(s))
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.primary)
                .padding(.top, 4)
        case .bullet(let s):
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(Color(red: 0.25, green: 0.56, blue: 0.98))
                    .frame(width: 5, height: 5)
                    .padding(.top, 6)
                Text(inlineMarkdown(s))
                    .font(.system(size: 12.5))
                    .foregroundColor(.primary.opacity(0.88))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .paragraph(let s):
            Text(inlineMarkdown(s))
                .font(.system(size: 12.5))
                .foregroundColor(.primary.opacity(0.85))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func inlineMarkdown(_ raw: String) -> AttributedString {
        if let attr = try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return attr
        }
        return AttributedString(raw)
    }

    private func byteProgressText(downloaded: Int64, total: Int64, progress: Double) -> String {
        let fmt = ByteCountFormatter()
        fmt.allowedUnits = [.useMB, .useKB]
        fmt.countStyle = .file
        if total > 0 {
            return "\(fmt.string(fromByteCount: downloaded)) / \(fmt.string(fromByteCount: total)) (\(Int(progress * 100))%)"
        }
        return downloaded > 0 ? fmt.string(fromByteCount: downloaded) : "连接中..."
    }
}
