import Foundation

/// Maintains the fractional cadence on displays whose refresh rate is not a
/// multiple of the authored frame rate. Late decoding never skips an image.
public struct FrameCadence: Sendable {
    public let interval: TimeInterval
    private var deadline: TimeInterval?

    public init(framesPerSecond: Double = 24) {
        interval = 1 / max(1, framesPerSecond)
    }

    public mutating func consume(at time: TimeInterval) -> Bool {
        guard let deadline else {
            self.deadline = time + interval
            return false
        }
        guard time + 0.000_000_001 >= deadline else { return false }
        self.deadline = time - deadline >= interval
            ? time + interval : deadline + interval
        return true
    }
}

/// The display callback may run on another thread. At most one main-thread
/// update is queued, and callbacks from a stopped display link stay invalid.
public final class FrameTickGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cadence = FrameCadence()
    private var generation: UInt64 = 0
    private var active = false
    private var pending = false

    public init() {}

    public func start() {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        cadence = FrameCadence()
        pending = false
        active = true
    }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        pending = false
        active = false
    }

    public func takeTick(at time: TimeInterval) -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        guard active, !pending, cadence.consume(at: time) else { return nil }
        pending = true
        return generation
    }

    public func isCurrent(_ token: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return active && generation == token
    }

    public func complete(_ token: UInt64) {
        lock.lock(); defer { lock.unlock() }
        if generation == token { pending = false }
    }

    public var pendingCount: Int {
        lock.lock(); defer { lock.unlock() }
        return pending ? 1 : 0
    }
}

public struct DecodedFrameKey: Hashable, Sendable {
    public let path: String
    public let maximumPixelSize: Int

    public init(path: String, maximumPixelSize: Int) {
        self.path = path
        self.maximumPixelSize = maximumPixelSize
    }
}

/// Hard byte/count limits and generation tickets make stop/pressure cleanup
/// final even when an ImageIO decode was already executing during cleanup.
public final class DecodedFrameCache<Value>: @unchecked Sendable {
    public struct Ticket: Sendable {
        fileprivate let key: DecodedFrameKey
        fileprivate let generation: UInt64
    }

    public struct Statistics: Sendable {
        public let bytes: Int
        public let count: Int
        public let pending: Int
    }

    private struct Entry {
        let value: Value
        let cost: Int
    }

    private let lock = NSLock()
    private let byteLimit: Int
    private let countLimit: Int
    private var generation: UInt64 = 0
    private var entries: [DecodedFrameKey: Entry] = [:]
    private var order: [DecodedFrameKey] = []
    private var pending: Set<DecodedFrameKey> = []
    private var bytes = 0

    public init(byteLimit: Int, countLimit: Int) {
        self.byteLimit = max(0, byteLimit)
        self.countLimit = max(1, countLimit)
    }

    public func value(for key: DecodedFrameKey) -> Value? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]?.value
    }

    public func request(_ key: DecodedFrameKey) -> Ticket? {
        lock.lock(); defer { lock.unlock() }
        guard entries[key] == nil, pending.count < countLimit,
              pending.insert(key).inserted else { return nil }
        return Ticket(key: key, generation: generation)
    }

    public func isCurrent(_ ticket: Ticket) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return generation == ticket.generation && pending.contains(ticket.key)
    }

    public func finish(_ ticket: Ticket, value: Value?, cost: Int = 0) {
        lock.lock(); defer { lock.unlock() }
        guard generation == ticket.generation, pending.remove(ticket.key) != nil,
              let value, cost >= 0, cost <= byteLimit else { return }
        while entries.count >= countLimit || bytes + cost > byteLimit {
            guard !order.isEmpty else { break }
            let oldest = order.removeFirst()
            bytes -= entries.removeValue(forKey: oldest)?.cost ?? 0
        }
        entries[ticket.key] = Entry(value: value, cost: cost)
        order.append(ticket.key)
        bytes += cost
    }

    public func invalidate(clearCache: Bool) {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        pending.removeAll()
        if clearCache {
            entries.removeAll()
            order.removeAll()
            bytes = 0
        }
    }

    public var statistics: Statistics {
        lock.lock(); defer { lock.unlock() }
        return Statistics(bytes: bytes, count: entries.count, pending: pending.count)
    }
}
