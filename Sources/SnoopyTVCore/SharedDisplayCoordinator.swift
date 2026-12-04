import Darwin
import Foundation

/// Coordinates saver hosts through a per-group file lock and atomic snapshots.
/// Call from one serial queue (the saver uses the main queue). The payload is an
/// opaque playback decision; this class never reads or writes user preferences.
public final class SharedDisplayCoordinator {
    /// Apple's saver extension can read the user's files but only write inside
    /// its own container. All display instances of that host share its cache.
    /// Ordinary app hosts keep using the companion's existing runtime folder.
    public static func playbackDirectory(preferred: URL) -> URL {
        guard ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil,
              let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return preferred
        }
        return cache.appendingPathComponent("Snoopy/DisplayPlayback", isDirectory: true)
    }

    public struct Update {
        public let revision: String
        public let payload: Data?
        public let restartRequested: Bool
        public let isLeader: Bool
    }

    private struct Snapshot: Codable {
        let revision: String
        let payload: Data
    }

    private let directory: URL
    private let requestDirectory: URL
    private let snapshotURL: URL
    private var lockDescriptor: Int32 = -1
    private var stopped = false
    private var leadershipChanged = false
    private var lastRevision: String?
    private var ownRequests: Set<URL> = []
    public private(set) var isLeader = false
    public var coordinationDirectory: URL { directory }

    public init(directory: URL, group: String) throws {
        guard !group.isEmpty, group != ".", group != "..",
              group.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...90).contains(byte)
                      || (97...122).contains(byte) || byte == 45 || byte == 95 || byte == 46
              }) else {
            throw NSError(domain: "SharedDisplayCoordinator", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid display group"])
        }
        self.directory = directory.appendingPathComponent(group, isDirectory: true)
        requestDirectory = self.directory.appendingPathComponent("Requests", isDirectory: true)
        snapshotURL = self.directory.appendingPathComponent("snapshot.json")
        try Self.makePrivateDirectory(directory)
        try Self.makePrivateDirectory(self.directory)
        try Self.makePrivateDirectory(requestDirectory)
        lockDescriptor = open(self.directory.appendingPathComponent("leader.lock").path,
                              O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lockDescriptor >= 0 else { throw Self.posixError() }
        do {
            guard fchmod(lockDescriptor, 0o600) == 0 else { throw Self.posixError() }
            if try acquireLeadership() { return }
            try requestRestart()
        } catch {
            stop()
            throw error
        }
    }

    deinit { stop() }

    /// Returns each published revision once. A joining follower waits until its
    /// restart request is consumed, so it cannot replay the previous session.
    public func poll() throws -> Update? {
        guard !stopped else { return nil }
        if !isLeader { _ = try acquireLeadership() }
        if isLeader {
            let requests = try pendingRequests()
            guard leadershipChanged || !requests.isEmpty else { return nil }
            // Remove the old snapshot before acknowledging requests. Followers
            // may then see no snapshot briefly, but will never see the old one.
            try removeIfPresent(snapshotURL)
            for request in requests { try removeIfPresent(request) }
            ownRequests.subtract(requests)
            leadershipChanged = false
            lastRevision = nil
            return Update(revision: UUID().uuidString, payload: nil,
                          restartRequested: true, isLeader: true)
        }
        ownRequests = ownRequests.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard ownRequests.isEmpty else { return nil }
        let data: Data
        do { data = try Data(contentsOf: snapshotURL) }
        catch where Self.isMissingFile(error) { return nil }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        guard snapshot.revision != lastRevision else { return nil }
        lastRevision = snapshot.revision
        return Update(revision: snapshot.revision, payload: snapshot.payload,
                      restartRequested: false, isLeader: false)
    }

    /// Only the lock owner publishes. Recording the revision locally prevents
    /// its own next poll from replaying an already-rendered decision.
    @discardableResult
    public func publish(_ payload: Data) throws -> String {
        guard !stopped, isLeader else {
            throw NSError(domain: "SharedDisplayCoordinator", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Only the active display leader can publish"])
        }
        let snapshot = Snapshot(revision: UUID().uuidString, payload: payload)
        try Self.writePrivately(try JSONEncoder().encode(snapshot), to: snapshotURL)
        lastRevision = snapshot.revision
        return snapshot.revision
    }

    /// True while a restart this instance requested has not yet been
    /// consumed by the leader.
    public func hasPendingRestartRequest() -> Bool {
        ownRequests = ownRequests.filter { FileManager.default.fileExists(atPath: $0.path) }
        return !ownRequests.isEmpty
    }

    public func requestRestart() throws {
        guard !stopped else { return }
        let request = requestDirectory.appendingPathComponent(UUID().uuidString + ".request")
        try Self.writePrivately(Data(), to: request)
        ownRequests.insert(request)
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        ownRequests.forEach { try? removeIfPresent($0) }
        ownRequests.removeAll()
        if lockDescriptor >= 0 {
            // Closing releases flock even if this object exits unexpectedly.
            close(lockDescriptor)
            lockDescriptor = -1
        }
        isLeader = false
    }

    private func acquireLeadership() throws -> Bool {
        if flock(lockDescriptor, LOCK_EX | LOCK_NB) != 0 {
            if errno == EWOULDBLOCK || errno == EAGAIN { return false }
            throw Self.posixError()
        }
        isLeader = true
        // A new owner starts a fresh session, including after a host crashes.
        try removeIfPresent(snapshotURL)
        leadershipChanged = true
        lastRevision = nil
        return true
    }

    private func pendingRequests() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: requestDirectory,
                                                     includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "request" }
    }

    private func removeIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch where Self.isMissingFile(error) { }
    }

    private static func makePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func writePrivately(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".tmp-" + UUID().uuidString)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: temporary)
        }
        try handle.write(contentsOf: data)
        // rename replaces the snapshot atomically on the same filesystem.
        guard rename(temporary.path, url.path) == 0 else { throw posixError() }
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    private static func isMissingFile(_ error: Error) -> Bool {
        let error = error as NSError
        return (error.domain == NSCocoaErrorDomain
                    && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError))
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
    }
}
