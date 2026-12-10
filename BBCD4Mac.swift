import AppKit
import Darwin
import SwiftUI
import Combine
import UniformTypeIdentifiers
import UserNotifications

enum AppResources {
    static var isAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app" && Bundle.main.bundleIdentifier != nil
    }

    static func url(forResource name: String, withExtension fileExtension: String) -> URL? {
        let bundledResource = Bundle.main.resourceURL?
            .appendingPathComponent("BBCD4Mac_BBCD4Mac.bundle", isDirectory: true)
        let resourceBundle = bundledResource.flatMap(Bundle.init(url:))

        return Bundle.main.url(forResource: name, withExtension: fileExtension)
            ?? resourceBundle?.url(forResource: name, withExtension: fileExtension)
            ?? Bundle.allBundles.lazy
                .compactMap { $0.url(forResource: name, withExtension: fileExtension) }
                .first
    }
}

enum AppAppearance: String, CaseIterable, Hashable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    @MainActor func apply() {
        let appearance: NSAppearance?
        switch self {
        case .system: appearance = nil
        case .light: appearance = NSAppearance(named: .aqua)
        case .dark: appearance = NSAppearance(named: .darkAqua)
        }
        NSApp.appearance = appearance
        for window in NSApp.windows {
            window.appearance = appearance
        }
    }
}

@main
struct BBCD4Mac {
    static func main() {
        let isAppBundle = AppResources.isAppBundle

        if isAppBundle,
           let bundleIdentifier = Bundle.main.bundleIdentifier,
           !SingleInstance.claim(bundleIdentifier: bundleIdentifier) {
            SingleInstance.activateExistingApp()
            exit(0)
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        if isAppBundle {
            let showInFinderAction = UNNotificationAction(
                identifier: DownloadNotificationAction.showInFinderIdentifier,
                title: "Show in Finder",
                options: []
            )
            let completionCategory = UNNotificationCategory(
                identifier: DownloadNotificationAction.completionCategoryIdentifier,
                actions: [showInFinderAction],
                intentIdentifiers: [],
                options: []
            )
            let center = UNUserNotificationCenter.current()
            center.setNotificationCategories([completionCategory])
            center.delegate = delegate
        }
        app.setActivationPolicy(.regular)
        app.run()
    }
}

private enum SingleInstance {
    static let activationNotification = Notification.Name("uk.co.bbcd4.activateExistingInstance")
    private nonisolated(unsafe) static var lockFileDescriptor: Int32 = -1

    static func claim(bundleIdentifier: String) -> Bool {
        let fileManager = FileManager.default
        let supportDirectory = fileManager
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
        try? fileManager.createDirectory(at: supportDirectory, withIntermediateDirectories: true)

        let lockURL = supportDirectory.appendingPathComponent("instance.lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return true }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return false
        }

        lockFileDescriptor = descriptor
        return true
    }

    static func activateExistingApp() {
        DistributedNotificationCenter.default().post(
            name: activationNotification,
            object: nil,
            userInfo: nil
        )
    }
}

enum AppMenuCommand: Int {
    case openMedia = 100, mainWindow, downloadQueue, checkForUpdates, outputEditor
}

@MainActor
final class AppMenuController: NSObject, NSMenuItemValidation {
    let actions = PassthroughSubject<AppMenuCommand, Never>()
    let downloadController: DownloadController
    var isCheckingUpdates = false
    var isOpeningMedia = false
    var openMedia: (() -> Void)?
    var showMainWindow: (() -> Void)?
    private(set) var windowMenu = NSMenu(title: "Window")

    init(downloadController: DownloadController) { self.downloadController = downloadController }

    func makeMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let menu = NSMenu(title: title)
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = menu
            main.addItem(item)
            return menu
        }
        func command(_ title: String, _ action: AppMenuCommand, in menu: NSMenu, key: String = "") {
            let item = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: key)
            item.target = self
            item.tag = action.rawValue
            menu.addItem(item)
        }
        let app = submenu("BBCD4")
        app.addItem(withTitle: "About BBCD4", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        command("Check for Updates", .checkForUpdates, in: app)
        app.addItem(.separator())
        app.addItem(withTitle: "Hide BBCD4", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit BBCD4", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let file = submenu("File")
        command("Open…", .openMedia, in: file, key: "o")
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let edit = submenu("Edit")
        edit.addItem(withTitle: "Undo", action: #selector(EditingWindow.undoContent(_:)), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: #selector(EditingWindow.redoContent(_:)), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")

        windowMenu = submenu("Window")
        command("Main Window", .mainWindow, in: windowMenu)
        command("Output Editor", .outputEditor, in: windowMenu)
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        return main
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let command = AppMenuCommand(rawValue: item.tag) else { return false }
        switch command {
        case .openMedia: return !isOpeningMedia
        case .checkForUpdates:
            item.title = isCheckingUpdates ? "Checking for Updates…" : "Check for Updates"
            return !isCheckingUpdates
        case .outputEditor: return downloadController.activeEditID != nil
        default: return true
        }
    }

    @objc func invoke(_ item: NSMenuItem) {
        guard validateMenuItem(item), let command = AppMenuCommand(rawValue: item.tag) else { return }
        switch command {
        case .openMedia: openMedia?()
        case .mainWindow: showMainWindow?()
        case .outputEditor: MediaTrimWindow.focusCurrent()
        default:
            if command == .checkForUpdates { showMainWindow?() }
            actions.send(command)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow?
    private let streamStore = StreamStore()
    private let downloadController = DownloadController()
    private lazy var menuController = AppMenuController(downloadController: downloadController)
    private var mediaImportTask: Task<Void, Never>?
    private var startupCleanupTask: Task<Void, Never>?
    private var quitTask: Task<Void, Never>?
    private var quitTimeoutTask: Task<Void, Never>?
    private var isTerminating = false
    private var hasRepliedToTermination = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let temporaryMedia = TemporaryMediaFiles.shared
        let includeUnleasedPreviews = TemporaryMediaFiles.canCleanUnleasedPreviews
        startupCleanupTask = Task {
            _ = await temporaryMedia.removeAbandonedSessions(includeUnleasedPreviews: includeUnleasedPreviews)
        }
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(activateExistingApp),
            name: SingleInstance.activationNotification,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

        UpdateCheckFrequency.migratePreferences()
        DownloadNotifications.migrateLegacyPreferenceIfNeeded()
        (AppAppearance(rawValue: UserDefaults.standard.string(forKey: "appearanceMode") ?? "") ?? .system).apply()
        installMainMenu()
        let rootView = ContentView(downloadController: downloadController, menuController: menuController)
            .environmentObject(streamStore)
        let controller = NSHostingController(rootView: rootView)
        let contentSize = NSSize(width: ControlMetrics.mainWindowWidth, height: ControlMetrics.mainWindowHeight)
        let window = MainInputWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "BBCD4"
        window.titleVisibility = .hidden
        window.collectionBehavior = [.managed]
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.contentMinSize = contentSize
        window.contentMaxSize = contentSize
        window.contentViewController = controller
        window.appearance = NSApp.appearance
        window.setContentSize(contentSize)
        window.delegate = self
        window.center()
        controller.view.layoutSubtreeIfNeeded()
        window.initialFirstResponder = controller.view
        window.makeFirstResponder(controller.view)
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func activateExistingApp() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func installMainMenu() {
        menuController.openMedia = { [weak self] in self?.openMedia() }
        menuController.showMainWindow = { [weak self] in self?.activateExistingApp() }
        NSApp.mainMenu = menuController.makeMenu()
        NSApp.windowsMenu = menuController.windowMenu
    }

    private func openMedia() {
        guard !isTerminating, mediaImportTask == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Open media to edit or encode"
        panel.prompt = "Open"
        panel.allowedContentTypes = [.mpeg4Movie, .mpeg4Audio]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        menuController.isOpeningMedia = true
        mediaImportTask = Task { [weak self] in
            guard let self else { return }
            defer { menuController.isOpeningMedia = false; mediaImportTask = nil }
            for url in urls {
                do { _ = try await downloadController.openLocalMedia(url) }
                catch is CancellationError { return }
                catch {
                    guard !Task.isCancelled else { return }
                    let alert = NSAlert()
                    alert.messageText = "Couldn’t open media"
                    alert.informativeText = "\(url.lastPathComponent)\n\n\(error.localizedDescription)"
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
            }
            if downloadController.pendingEdits.count > 1 { menuController.actions.send(.downloadQueue) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        activateExistingApp()
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        guard confirmBeforeQuitting() else { return .terminateCancel }
        isTerminating = true
        var work = downloadController.prepareToQuit()
        if downloadController.isDownloading { downloadController.cancelCurrentDownload() }
        if let mediaImportTask { mediaImportTask.cancel(); work.append(mediaImportTask) }
        if let startupCleanupTask { work.append(startupCleanupTask) }
        quitTask = Task { [weak self] in
            await TemporaryMediaFiles.shared.shutdown(waitingFor: work)
            self?.finishTermination()
        }
        // Unstructured timeout: a worker that ignores cancellation must not prevent quitting.
        quitTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.finishTermination()
        }
        return .terminateLater
    }

    private func finishTermination() {
        guard !hasRepliedToTermination else { return }
        hasRepliedToTermination = true
        quitTimeoutTask?.cancel()
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    private func confirmBeforeQuitting() -> Bool {
        let scheduledCount = downloadController.scheduledDownloads.count
        let editorWarning = MediaTrimWindow.quitWarning
        guard downloadController.isDownloading || scheduledCount > 0 || editorWarning != nil else { return true }

        let alert = NSAlert()
        alert.messageText = downloadController.isDownloading ? "Cancel download and quit?"
            : scheduledCount > 0 ? "Quit with scheduled downloads?" : "Discard editor changes and quit?"
        var messages: [String] = []
        if downloadController.isDownloading { messages.append("The current download will be cancelled.") }
        if let editorWarning { messages.append(editorWarning) }
        if scheduledCount > 0 {
            let summary = scheduledCount == 1 ? "There is 1 scheduled download." : "There are \(scheduledCount) scheduled downloads."
            messages.append(summary + " Scheduled downloads cannot run while BBCD4 is closed. Your schedule will be kept.")
        }
        alert.informativeText = messages.joined(separator: "\n\n")
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit").hasDestructiveAction = downloadController.isDownloading || editorWarning != nil

        guard alert.runModal() == .alertSecondButtonReturn else { return false }
        return true
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        guard response.actionIdentifier == DownloadNotificationAction.showInFinderIdentifier else {
            completionHandler()
            return
        }

        let completedOutputPath = response.notification.request.content.userInfo["completedOutputPath"] as? String
        Task { @MainActor in
            if let completedOutputPath,
               FileManager.default.fileExists(atPath: completedOutputPath) {
                NSWorkspace.shared.activateFileViewerSelecting([
                    URL(fileURLWithPath: completedOutputPath)
                ])
            }
        }
        completionHandler()
    }
}

@MainActor
final class DockDownloadProgress {
    static let shared = DockDownloadProgress()

    private let progressView = DockDownloadProgressView()
    private var isVisible = false

    func show(progress: Double) {
        guard let app = NSApp else { return }
        let dockTile = app.dockTile

        if !isVisible {
            progressView.frame = NSRect(origin: .zero, size: dockTile.size)
            dockTile.contentView = progressView
            isVisible = true
        }

        progressView.progress = min(1, max(0, progress))
        dockTile.display()
    }

    func hide() {
        guard isVisible else { return }

        if let app = NSApp {
            app.dockTile.contentView = nil
            app.dockTile.display()
        }
        isVisible = false
    }
}

private final class DockDownloadProgressView: NSView {
    var progress = 0.0 {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSApp.applicationIconImage.draw(
            in: bounds,
            from: .zero,
            operation: .sourceOver,
            fraction: 1,
            respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high]
        )

        let height = max(8, bounds.height * 0.150)
        let horizontalInset = max(2, bounds.width * 0.015)
        let track = NSRect(
            x: horizontalInset,
            y: bounds.height * 0.010,
            width: bounds.width - (horizontalInset * 2),
            height: height
        )

        let trackPath = NSBezierPath(roundedRect: track, xRadius: height / 2, yRadius: height / 2)
        NSColor.black.withAlphaComponent(0.65).setFill()
        trackPath.fill()
        NSColor.white.withAlphaComponent(0.20).setStroke()
        trackPath.lineWidth = 4
        trackPath.stroke()

        let completed = NSRect(
            x: track.minX,
            y: track.minY,
            width: track.width * progress,
            height: track.height
        )
        guard !completed.isEmpty else { return }

        NSColor.systemBlue.setFill()
        NSBezierPath(roundedRect: completed, xRadius: height / 2, yRadius: height / 2).fill()
    }
}

@MainActor
private final class MainInputWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        clearTextFocusIfClickedOutside(event)
        super.sendEvent(event)
    }
}
