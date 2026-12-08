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
        /// For the leader: displays asked to join, or it has just taken the lead.
        public let restartRequested: Bool
        public let isLeader: Bool
        /// This instance has just become the leader.
        public let tookLeadership: Bool
    }

    private struct Snapshot: Codable {
        let revision: String
        let payload: Data
        /// Counts amendments of this revision; absent from earlier versions.
        var amendment: Int?
    }

    private let directory: URL
    private let requestDirectory: URL
    private let snapshotURL: URL
    private var lockDescriptor: Int32 = -1
    private var stopped = false
    private var leadershipChanged = false
    private var lastRevision: String?
    private var lastAmendment: Int?
    /// The snapshot file a follower last read. Every publish renames a new
    /// file into place, so an unchanged identity means unchanged contents and
    /// the 4 Hz poll need not read and decode it again.
    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: UInt64
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = UInt64(info.st_ino)
            size = info.st_size
            mtimeSec = info.st_mtimespec.tv_sec
            mtimeNsec = info.st_mtimespec.tv_nsec
        }
    }

    private var lastSnapshotIdentity: FileIdentity?
    /// The revision in the snapshot file, while this leader wrote it.
    private var publishedRevision: String?
    private var publishedAmendment = 0
    private var ownRequests: Set<URL> = []
    /// An instance that does not prefer the lead leaves it this long to one
    /// that does, so the main display leads when the displays start together.
    private let leadershipEligibleAt: TimeInterval
    public private(set) var isLeader = false
    public var coordinationDirectory: URL { directory }

    public init(directory: URL, group: String, prefersLeadership: Bool = true,
                leadershipDelay: TimeInterval = 2) throws {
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
        leadershipEligibleAt = ProcessInfo.processInfo.systemUptime + (prefersLeadership ? 0 : leadershipDelay)
        try Self.makePrivateDirectory(directory)
        try Self.makePrivateDirectory(self.directory)
        try Self.makePrivateDirectory(requestDirectory)
        lockDescriptor = open(self.directory.appendingPathComponent("leader.lock").path,
                              O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lockDescriptor >= 0 else { throw Self.posixError() }
        do {
            guard fchmod(lockDescriptor, 0o600) == 0 else { throw Self.posixError() }
            if prefersLeadership, try acquireLeadership() { return }
            try requestRestart()
        } catch {
            stop()
            throw error
        }
    }

    deinit { stop() }

    /// Returns each published revision once. A joining follower waits until its
    /// restart request is consumed. A leader that restarts the session for it
    /// (`restartingSession`) first removes the snapshot, so the joiner cannot
    /// replay the previous session; one that does not keeps it for the others.
    public func poll(restartingSession: Bool = true) throws -> Update? {
        guard !stopped else { return nil }
        if !isLeader, ProcessInfo.processInfo.systemUptime >= leadershipEligibleAt {
            _ = try acquireLeadership()
        }
        if isLeader {
            let requests = try pendingRequests()
            guard leadershipChanged || !requests.isEmpty else { return nil }
            // Remove the old snapshot before acknowledging requests. Followers
            // may then see no snapshot briefly, but will never see the old one.
            if restartingSession {
                try removeIfPresent(snapshotURL)
                publishedRevision = nil
            }
            for request in requests { try removeIfPresent(request) }
            ownRequests.subtract(requests)
            let tookLeadership = leadershipChanged
            leadershipChanged = false
            lastRevision = nil
            lastAmendment = nil
            lastSnapshotIdentity = nil
            return Update(revision: UUID().uuidString, payload: nil,
                          restartRequested: true, isLeader: true, tookLeadership: tookLeadership)
        }
        ownRequests = ownRequests.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard ownRequests.isEmpty else { return nil }
        guard let statIdentity = Self.fileIdentity(snapshotURL) else { return nil }
        if statIdentity == lastSnapshotIdentity { return nil }
        guard let (data, readIdentity) = try Self.readFileWithIdentity(snapshotURL) else { return nil }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        lastSnapshotIdentity = readIdentity
        guard snapshot.revision != lastRevision || snapshot.amendment != lastAmendment else { return nil }
        lastRevision = snapshot.revision
        lastAmendment = snapshot.amendment
        return Update(revision: snapshot.revision, payload: snapshot.payload,
                      restartRequested: false, isLeader: false, tookLeadership: false)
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
        publishedRevision = snapshot.revision
        publishedAmendment = 0
        return snapshot.revision
    }

    /// Replaces the payload of the current revision. Every follower receives
    /// it again under the same revision: one that applied the revision
    /// ignores it, one still waiting to join can use the new payload.
    public func amend(_ payload: Data) throws {
        guard !stopped, isLeader, let revision = publishedRevision else { return }
        publishedAmendment += 1
        let snapshot = Snapshot(revision: revision, payload: payload, amendment: publishedAmendment)
        try Self.writePrivately(try JSONEncoder().encode(snapshot), to: snapshotURL)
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
        publishedRevision = nil
        leadershipChanged = true
        lastRevision = nil
        lastAmendment = nil
        lastSnapshotIdentity = nil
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
        var renamed = false
        defer {
            try? handle.close()
            if !renamed { try? FileManager.default.removeItem(at: temporary) }
        }
        try handle.write(contentsOf: data)
        // rename replaces the snapshot atomically on the same filesystem.
        guard rename(temporary.path, url.path) == 0 else { throw posixError() }
        renamed = true
    }

    /// Device, inode, size and modification time; nil when the file is
    /// missing. Snapshots are only ever renamed into place, never rewritten.
    private static func fileIdentity(_ url: URL) -> FileIdentity? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return FileIdentity(info)
    }

    /// Opens, stats, and reads the same file descriptor so the recorded
    /// identity is guaranteed to match the bytes decoded (no stat-then-open
    /// TOCTOU across concurrent renames).
    private static func readFileWithIdentity(_ url: URL) throws -> (Data, FileIdentity)? {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        let data = try handle.readToEnd() ?? Data()
        return (data, FileIdentity(info))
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
