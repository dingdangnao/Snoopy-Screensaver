import AppKit
import Foundation

/// Checks the GitHub releases for a newer Snoopy and installs it with the
/// release's own installer package. The package updates the screen saver and
/// this app together, quits this app first and opens the new one afterwards.
@MainActor
final class UpdateController: NSObject {
    enum UpdateError: LocalizedError {
        case network, rateLimited, invalidResponse, download, digest, signature, installer

        var errorDescription: String? {
            switch self {
            case .network: return L("无法连接 GitHub，请检查网络后重试。")
            case .rateLimited: return L("GitHub 暂时限制了请求，请稍后再试。")
            case .invalidResponse: return L("GitHub 返回的版本信息无效。")
            case .download: return L("下载失败，请稍后重试。")
            case .digest: return L("下载的安装包与发布的不一致，已删除。")
            case .signature: return L("安装包的签名无效，已删除。")
            case .installer: return L("无法打开安装器。")
            }
        }
    }

    /// Whether an automatic check may show its prompt now: not over a
    /// running screen saver.
    var canPresentAutomatically: () -> Bool = { true }
    /// Called when the updater has nothing on screen and nothing in progress.
    var onIdle: () -> Void = {}
    private(set) var isActive = false

    private var timer: Timer?
    private var initialCheckWork: DispatchWorkItem?
    private var checkTask: Task<Void, Never>?
    private var checkPromotedToUser = false
    private var stopped = false
    private var downloadTask: Task<Void, Never>?
    private var isDownloading = false
    private var progressPanel: NSPanel?
    private var progressIndicator: NSProgressIndicator?
    private var progressLabel: NSTextField?

    private let environment = ProcessInfo.processInfo.environment
    private var currentVersion: String {
        environment["SNOOPY_UPDATE_CURRENT_VERSION"]
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
    private var feedURL: URL {
        if let value = environment["SNOOPY_UPDATE_FEED_URL"], let url = URL(string: value),
           ["https", "file"].contains(url.scheme?.lowercased() ?? "") { return url }
        return SnoopyUpdate.latestReleaseURL
    }
    private static let downloadsDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.dingdangnao.snoopy.companion/Updates", isDirectory: true)

    func start() {
        removeInstalledPackages()
        guard environment["SNOOPY_DISABLE_UPDATE_CHECK"] != "1", timer == nil else { return }
        let timer = Timer(timeInterval: 60 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkAutomatically() }
        }
        timer.tolerance = 5 * 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // Leave launch, login and the first weather refresh to themselves.
        let initial = DispatchWorkItem { [weak self] in
            self?.initialCheckWork = nil
            self?.checkAutomatically()
        }
        initialCheckWork = initial
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: initial)
    }

    /// Installers of this version or an older one have done their work. A
    /// newer one may still be open in Installer, and stays until the next download.
    private func removeInstalledPackages() {
        guard let current = SnoopyVersion(currentVersion),
              let entries = try? FileManager.default.contentsOfDirectory(at: Self.downloadsDirectory, includingPropertiesForKeys: nil)
        else { return }
        for entry in entries where SnoopyVersion(entry.lastPathComponent).map({ $0 <= current }) ?? true {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    func stop() {
        stopped = true
        timer?.invalidate()
        timer = nil
        initialCheckWork?.cancel()
        initialCheckWork = nil
        checkTask?.cancel()
        checkTask = nil
        downloadTask?.cancel()
    }

    // MARK: Checking

    private func checkAutomatically() {
        guard !stopped, !isActive, SnoopyUpdate.isAutomaticCheckDue(lastCheck: SnoopyPreferences.lastUpdateCheck, now: .now),
              canPresentAutomatically() else { return }
        isActive = true
        checkPromotedToUser = false
        checkTask = Task { [weak self] in
            guard let self else { return }
            defer { self.checkTask = nil; self.checkPromotedToUser = false; self.finish() }
            do {
                let release = try await self.fetchLatestRelease()
                guard !Task.isCancelled, !self.stopped else { return }
                let userInitiated = self.checkPromotedToUser
                let outcome = SnoopyUpdate.evaluate(
                    release, currentVersion: self.currentVersion, skippedVersion: SnoopyPreferences.skippedUpdateVersion
                )
                switch outcome {
                case .available(let release):
                    if userInitiated || self.canPresentAutomatically() {
                        self.presentUpdate(release, userInitiated: userInitiated)
                    }
                case .skipped(let release):
                    if userInitiated { self.presentUpdate(release, userInitiated: true) }
                case .upToDate:
                    if userInitiated {
                        self.showAlert(L("已是最新版本"), String(format: L("Snoopy %@ 是目前的最新版本。"), self.currentVersion))
                    }
                }
            } catch {
                if self.checkPromotedToUser, !Task.isCancelled, !self.stopped {
                    self.showAlert(L("无法检查更新"), error.localizedDescription)
                }
            }
        }
    }

    /// The menu command: always reports the result, and offers a skipped version again.
    func checkForUpdates() {
        guard !stopped else { return }
        if isActive {
            if checkTask != nil {
                // Promote an in-flight automatic check so the user gets feedback.
                checkPromotedToUser = true
                return
            }
            progressPanel?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        isActive = true
        checkTask = Task { [weak self] in
            guard let self else { return }
            defer { self.checkTask = nil; self.finish() }
            do {
                let release = try await self.fetchLatestRelease()
                guard !Task.isCancelled, !self.stopped else { return }
                switch SnoopyUpdate.evaluate(release, currentVersion: self.currentVersion,
                                             skippedVersion: SnoopyPreferences.skippedUpdateVersion) {
                case .available(let release), .skipped(let release):
                    self.presentUpdate(release, userInitiated: true)
                case .upToDate:
                    self.showAlert(L("已是最新版本"), String(format: L("Snoopy %@ 是目前的最新版本。"), self.currentVersion))
                }
            } catch {
                guard !Task.isCancelled, !self.stopped else { return }
                self.showAlert(L("无法检查更新"), error.localizedDescription)
            }
        }
    }

    private func showAlert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: L("确定"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func finish() {
        guard downloadTask == nil else { return }
        isActive = false
        onIdle()
    }

    private func fetchLatestRelease() async throws -> SnoopyRelease {
        var request = URLRequest(url: feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Snoopy/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: request) } catch { throw UpdateError.network }
        if let http = response as? HTTPURLResponse {
            if [403, 429].contains(http.statusCode) { throw UpdateError.rateLimited }
            guard http.statusCode == 200 else { throw UpdateError.invalidResponse }
        }
        guard let release = try? JSONDecoder().decode(SnoopyRelease.self, from: data) else { throw UpdateError.invalidResponse }
        SnoopyPreferences.lastUpdateCheck = .now
        return release
    }

    // MARK: Prompt

    /// An automatic prompt appears without taking keyboard focus from the
    /// app in use, so that typing there cannot press one of its buttons.
    private func presentUpdate(_ release: SnoopyRelease, userInitiated: Bool) {
        let installer = SnoopyUpdate.publisherTeamIdentifier == nil ? nil : release.verifiableInstaller
        let alert = NSAlert()
        alert.messageText = String(format: L("Snoopy %@ 已推出"), release.version?.description ?? release.tagName)
        alert.informativeText = installer == nil
            ? String(format: L("当前版本为 %@。请从下载页面获取安装包。"), currentVersion)
            : String(format: L("当前版本为 %@。下载后会打开安装器，安装时 Snoopy 会自动退出并重新打开。"), currentVersion)
        let notes = SnoopyUpdate.releaseNotes(release.body ?? "", language: SnoopyLocalization.language)
        if !notes.isEmpty { alert.accessoryView = Self.notesView(notes) }
        alert.addButton(withTitle: installer == nil ? L("前往下载页面") : L("下载并安装"))
        alert.addButton(withTitle: L("稍后"))
        alert.addButton(withTitle: L("跳过此版本"))
        if userInitiated { NSApp.activate(ignoringOtherApps: true) }
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let installer { download(installer, of: release) } else { openReleasePage(release.pageURL) }
        case .alertThirdButtonReturn:
            SnoopyPreferences.skippedUpdateVersion = release.tagName
        default:
            break
        }
    }

    /// Only open verified HTTPS URLs from the release feed.
    private func openReleasePage(_ url: URL) {
        let safeURL = url.scheme?.lowercased() == "https" ? url : SnoopyUpdate.releasesPageURL
        NSWorkspace.shared.open(safeURL)
    }

    private static func notesView(_ notes: String) -> NSView {
        let width: CGFloat = 420
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 220))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        // Overlay scrollers keep the text width, so the height measured below holds.
        scroll.scrollerStyle = .overlay
        scroll.borderType = .bezelBorder
        // An opaque document view keeps AppKit's responsive scrolling, which
        // scrolls smoothly even while the wallpaper keeps the main thread busy;
        // a transparent one is redrawn on the main thread at every step.
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        let contentWidth = scroll.contentSize.width
        // TextKit 1 lays the notes out at once, so their height is exact
        // (TextKit 2 estimates it and keeps growing after the alert appears).
        let text = NSTextView(usingTextLayoutManager: false)
        text.frame = NSRect(x: 0, y: 0, width: contentWidth, height: 220)
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = true
        text.backgroundColor = .textBackgroundColor
        text.textContainerInset = NSSize(width: 6, height: 8)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.minSize = NSSize(width: 0, height: 0)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(width: contentWidth, height: CGFloat.greatestFiniteMagnitude)
        text.textStorage?.setAttributedString(renderedNotes(notes))
        // Short notes fit without scrolling; long ones stop at a height that
        // still leaves the alert on a small display.
        if let layout = text.layoutManager, let container = text.textContainer { layout.ensureLayout(for: container) }
        text.sizeToFit()
        let needed = ceil(text.frame.height)
        let borders = scroll.frame.height - scroll.contentSize.height
        scroll.frame.size.height = min(max(needed, 60), 360) + borders
        scroll.documentView = text
        return scroll
    }

    /// Headings, list items and inline emphasis, code and links of the notes.
    private static func renderedNotes(_ notes: String) -> NSAttributedString {
        let body = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let result = NSMutableAttributedString()
        for (index, rawLine) in notes.components(separatedBy: "\n").enumerated() {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            var font = body
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = 2
            if let heading = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                line.removeSubrange(heading)
                font = NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)
            } else if let bullet = line.range(of: #"^[-*+]\s+"#, options: .regularExpression) {
                line.replaceSubrange(bullet, with: "•\t")
                paragraph.headIndent = 14
                paragraph.tabStops = [NSTextTab(textAlignment: .left, location: 14)]
            }
            if index > 0 { result.append(NSAttributedString(string: "\n")) }
            let inline = (try? AttributedString(markdown: line, options: .init(
                allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible
            ))) ?? AttributedString(line)
            for run in inline.runs {
                var attributes: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph, .foregroundColor: NSColor.labelColor]
                let intent = run.inlinePresentationIntent ?? []
                if intent.contains(.stronglyEmphasized) { attributes[.font] = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
                if intent.contains(.emphasized) { attributes[.font] = NSFontManager.shared.convert(attributes[.font] as! NSFont, toHaveTrait: .italicFontMask) }
                if intent.contains(.code) { attributes[.font] = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular) }
                if let link = run.link, ["https", "http"].contains(link.scheme?.lowercased() ?? "") { attributes[.link] = link }
                result.append(NSAttributedString(string: String(inline[run.range].characters), attributes: attributes))
            }
        }
        return result
    }

    // MARK: Download and install

    private func download(_ asset: SnoopyRelease.Asset, of release: SnoopyRelease) {
        showProgress(String(format: L("正在下载 Snoopy %@…"), release.version?.description ?? release.tagName))
        isDownloading = true
        let relay = ProgressRelay { [weak self] fraction in
            MainActor.assumeIsolated {
                guard let self, self.isDownloading else { return }
                self.progressIndicator?.isIndeterminate = false
                self.progressIndicator?.doubleValue = fraction
            }
        }
        downloadTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isDownloading = false
                self.downloadTask = nil
                self.closeProgress()
                self.finish()
            }
            do {
                let package = try await self.fetch(asset, version: release.tagName, relay: relay)
                self.isDownloading = false
                self.progressLabel?.stringValue = L("正在验证安装包…")
                self.progressIndicator?.isIndeterminate = true
                self.progressIndicator?.startAnimation(nil)
                try await Self.verify(package, asset: asset)
                try Task.checkCancellation()
                try await self.open(package)
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: Self.downloadsDirectory)
            } catch {
                try? FileManager.default.removeItem(at: Self.downloadsDirectory)
                self.closeProgress()
                let alert = NSAlert()
                alert.messageText = L("无法安装更新")
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: L("确定"))
                alert.addButton(withTitle: L("前往下载页面"))
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertSecondButtonReturn { self.openReleasePage(release.pageURL) }
            }
        }
    }

    private func fetch(_ asset: SnoopyRelease.Asset, version: String, relay: ProgressRelay) async throws -> URL {
        let manager = FileManager.default
        let name = URL(fileURLWithPath: version).lastPathComponent
        let directory = Self.downloadsDirectory.appendingPathComponent(name.hasPrefix(".") ? "release" : name, isDirectory: true)
        try? manager.removeItem(at: Self.downloadsDirectory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var request = URLRequest(url: asset.downloadURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("Snoopy/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let location: URL, response: URLResponse
        do {
            (location, response) = try await URLSession.shared.download(for: request, delegate: relay)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw UpdateError.download
        }
        let package = directory.appendingPathComponent(URL(fileURLWithPath: asset.name).lastPathComponent)
        do { try manager.moveItem(at: location, to: package) } catch {
            try? manager.removeItem(at: location)
            throw UpdateError.download
        }
        guard (response as? HTTPURLResponse)?.statusCode ?? 200 == 200,
              let size = (try? manager.attributesOfItem(atPath: package.path))?[.size] as? NSNumber,
              size.intValue == asset.size else { throw UpdateError.download }
        return package
    }

    private nonisolated static func verify(_ package: URL, asset: SnoopyRelease.Asset) async throws {
        try await Task.detached(priority: .userInitiated) {
            do { try SnoopyUpdate.verifyInstaller(at: package, asset: asset) }
            catch SnoopyUpdate.VerificationError.digest { throw UpdateError.digest }
            catch { throw UpdateError.signature }
        }.value
    }

    private func open(_ package: URL) async throws {
        let installer = URL(fileURLWithPath: "/System/Library/CoreServices/Installer.app")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do { _ = try await NSWorkspace.shared.open([package], withApplicationAt: installer, configuration: configuration) }
        catch { throw UpdateError.installer }
    }

    // MARK: Progress window

    private func showProgress(_ title: String) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 104),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = L("Snoopy 更新")
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        let label = NSTextField(labelWithString: title)
        label.lineBreakMode = .byTruncatingMiddle
        let indicator = NSProgressIndicator()
        indicator.style = .bar
        indicator.isIndeterminate = true
        indicator.minValue = 0
        indicator.maxValue = 1
        indicator.startAnimation(nil)
        let cancel = NSButton(title: L("取消"), target: self, action: #selector(cancelDownload(_:)))
        cancel.keyEquivalent = "\u{1b}"
        let stack = NSStackView(views: [label, indicator, cancel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = NSView()
        panel.contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: panel.contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: panel.contentView!.bottomAnchor),
            indicator.widthAnchor.constraint(equalToConstant: 320),
            cancel.trailingAnchor.constraint(equalTo: indicator.trailingAnchor),
        ])
        stack.setCustomSpacing(14, after: indicator)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        progressPanel = panel
        progressIndicator = indicator
        progressLabel = label
    }

    private func closeProgress() {
        progressPanel?.orderOut(nil)
        progressPanel = nil
        progressIndicator = nil
        progressLabel = nil
    }

    @objc private func cancelDownload(_ sender: Any?) { downloadTask?.cancel() }
}

/// Reports the progress of one download task to the main thread.
private final class ProgressRelay: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let update: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(update: @escaping @Sendable (Double) -> Void) { self.update = update }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted, options: [.new]) { [update] progress, _ in
            let fraction = progress.fractionCompleted
            DispatchQueue.main.async { update(fraction) }
        }
    }
}
