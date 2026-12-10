import AppKit
import Darwin
import Foundation
import OSLog

final class TemporaryMediaFiles: @unchecked Sendable {
    static let shared = TemporaryMediaFiles()
    private static let logger = Logger(subsystem: "uk.co.bbcd4.app", category: "TemporaryMedia")
    private static let sessionPrefix = "bbcd4-session-"
    private static let lockName = ".owner.lock"
    private static let unleasedPreviewPrefixes = ["bbcd4-archive-", "bbcd4-trim-preview-", "bbcd4-frame-", "bbcd4-archive-capture-"]
    private let mutex = NSLock()
    let temporaryRoot: URL
    let sessionRoot: URL?
    private let lease: Int32
    private var closing = false
    private var fallbackDirectories = Set<URL>()
    private var actions: [UUID: @Sendable () async -> Void] = [:]
    private var pending: [UUID: Task<Void, Never>] = [:]

    init(temporaryRoot: URL = FileManager.default.temporaryDirectory) {
        let root = temporaryRoot.resolvingSymlinksInPath().standardizedFileURL
        self.temporaryRoot = root
        let session = Self.makeSession(in: root)
        sessionRoot = session?.directory
        lease = session?.descriptor ?? -1
    }

    private static func makeSession(in root: URL) -> (directory: URL, descriptor: Int32)? {
        let directory = root.appendingPathComponent(sessionPrefix + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let descriptor = Darwin.open(directory.appendingPathComponent(lockName).path,
                                         O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                let code = errno
                Darwin.close(descriptor)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            return (directory, descriptor)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            logger.error("Could not create a temporary media session: \(error.localizedDescription)")
            return nil
        }
    }

    deinit { if lease >= 0 { Darwin.close(lease) } }

    func directoryURL(prefix: String, in parent: URL = FileManager.default.temporaryDirectory) -> URL {
        mutex.withLock {
            let isSystemRoot = parent.resolvingSymlinksInPath().standardizedFileURL == temporaryRoot
            let base = isSystemRoot ? sessionRoot ?? temporaryRoot : parent
            let directory = base.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
            if isSystemRoot, sessionRoot == nil { fallbackDirectories.insert(directory) }
            return directory
        }
    }

    func createDirectory(at url: URL) throws {
        try mutex.withLock {
            guard !closing else { throw CancellationError() }
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    @discardableResult
    func registerShutdownAction(_ action: @escaping @Sendable () async -> Void) -> UUID {
        let id = UUID()
        let alreadyClosing = mutex.withLock { actions[id] = action; return closing }
        if alreadyClosing { trackCleanup(Task { await action() }) }
        return id
    }

    func unregisterShutdownAction(_ id: UUID?) {
        guard let id else { return }
        _ = mutex.withLock { actions.removeValue(forKey: id) }
    }

    func trackCleanup(_ task: Task<Void, Never>) {
        let id = UUID()
        mutex.withLock { pending[id] = task }
        Task { [weak self] in
            await task.value
            guard let self else { return }
            _ = mutex.withLock { pending.removeValue(forKey: id) }
        }
    }

    func shutdown(waitingFor work: [Task<Void, Never>] = []) async {
        let callbacks = mutex.withLock { closing = true; return Array(actions.values) }
        await withTaskGroup(of: Void.self) { group in
            for callback in callbacks { group.addTask { await callback() } }
            for task in work { group.addTask { await task.value } }
        }
        while true {
            let cleanup = mutex.withLock { pending }
            guard !cleanup.isEmpty else { break }
            for task in cleanup.values { await task.value }
            mutex.withLock { for id in cleanup.keys { pending[id] = nil } }
        }
        await removeOwnedDirectories()
    }

    @concurrent
    private func removeOwnedDirectories() async {
        let owned = mutex.withLock { fallbackDirectories }
        for directory in owned { Self.remove(directory) }
        if let sessionRoot { Self.remove(sessionRoot) }
    }

    struct SweepResult: Sendable {
        var removed: [URL] = []
        var failures: [URL] = []
    }

    @concurrent
    func removeAbandonedSessions(includeUnleasedPreviews: Bool = false, now: Date = Date()) async -> SweepResult {
        var result = SweepResult()
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(at: temporaryRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]) else { return result }
        for directory in entries {
            guard let info = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  info.isDirectory == true, info.isSymbolicLink != true,
                  let attributes = try? manager.attributesOfItem(atPath: directory.path),
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { continue }
            if Self.hasUUIDName(directory.lastPathComponent, prefix: Self.sessionPrefix) {
                let fd = Darwin.open(directory.appendingPathComponent(Self.lockName).path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else { continue }
                defer { Darwin.close(fd) }
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { continue }
                do { try manager.removeItem(at: directory); result.removed.append(directory) }
                catch { result.failures.append(directory); Self.logRemovalError(error) }
            } else if includeUnleasedPreviews,
                      Self.unleasedPreviewPrefixes.contains(where: { Self.hasUUIDName(directory.lastPathComponent, prefix: $0) }),
                      Self.isOlderThan(directory, cutoff: now.addingTimeInterval(-86_400)) {
                do { try manager.removeItem(at: directory); result.removed.append(directory) }
                catch { result.failures.append(directory); Self.logRemovalError(error) }
            }
        }
        return result
    }

    @MainActor
    static var canCleanUnleasedPreviews: Bool {
        let apps = NSWorkspace.shared.runningApplications
        let pid = ProcessInfo.processInfo.processIdentifier
        guard apps.contains(where: { $0.processIdentifier == pid }) else { return false }
        return !apps.contains { app in
            app.processIdentifier != pid &&
                ((app.executableURL?.lastPathComponent.lowercased().hasPrefix("bbcd4") == true) ||
                 (app.bundleIdentifier?.lowercased().hasPrefix("uk.co.bbcd4") == true))
        }
    }

    private static func hasUUIDName(_ name: String, prefix: String) -> Bool {
        name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
    }

    private static func isOlderThan(_ directory: URL, cutoff: Date) -> Bool {
        var enumerationFailed = false
        guard let info = try? directory.resourceValues(forKeys: [.contentModificationDateKey]),
              let modified = info.contentModificationDate, modified < cutoff,
              let entries = FileManager.default.enumerator(at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey, .isSymbolicLinkKey],
                errorHandler: { _, _ in enumerationFailed = true; return false }) else { return false }
        for case let file as URL in entries {
            guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true, let date = values.contentModificationDate, date < cutoff else { return false }
        }
        return !enumerationFailed
    }

    private static func remove(_ directory: URL) {
        do { try FileManager.default.removeItem(at: directory) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {}
        catch { logRemovalError(error) }
    }

    private static func logRemovalError(_ error: Error) {
        logger.error("Temporary media cleanup failed \(error.localizedDescription)")
    }
}
