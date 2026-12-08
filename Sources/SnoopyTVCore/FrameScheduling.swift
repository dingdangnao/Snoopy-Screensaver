import Foundation
import os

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
        // Reset cleanly if the display host clock ever jumps backwards.
        if time < deadline - interval * 2 {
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
    private struct State {
        var cadence = FrameCadence()
        var generation: UInt64 = 0
        var active = false
        var pending = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func start() {
        state.withLock {
            $0.generation &+= 1
            $0.cadence = FrameCadence()
            $0.pending = false
            $0.active = true
        }
    }

    public func stop() {
        state.withLock {
            $0.generation &+= 1
            $0.pending = false
            $0.active = false
        }
    }

    public func takeTick(at time: TimeInterval) -> UInt64? {
        state.withLock {
            guard $0.active, !$0.pending, $0.cadence.consume(at: time) else { return nil }
            $0.pending = true
            return $0.generation
        }
    }

    public func isCurrent(_ token: UInt64) -> Bool {
        state.withLock { $0.active && $0.generation == token }
    }

    public func complete(_ token: UInt64) {
        state.withLock {
            if $0.generation == token { $0.pending = false }
        }
    }

    public var pendingCount: Int {
        state.withLock { $0.pending ? 1 : 0 }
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

/// Hard byte/count limits, LRU eviction, and generation tickets make
/// stop/pressure cleanup final even when an ImageIO decode was already
/// executing during cleanup. Evicted values are released outside the lock so
/// multi-megabyte CGImage teardown never stalls the display thread.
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

    private struct State {
        var generation: UInt64 = 0
        var entries: [DecodedFrameKey: Entry] = [:]
        var order: [DecodedFrameKey] = []
        var pending: Set<DecodedFrameKey> = []
        var bytes = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let byteLimit: Int
    private let countLimit: Int

    public init(byteLimit: Int, countLimit: Int) {
        self.byteLimit = max(0, byteLimit)
        self.countLimit = max(1, countLimit)
    }

    public func value(for key: DecodedFrameKey) -> Value? {
        state.withLock { s in
            guard let entry = s.entries[key] else { return nil }
            // Refresh recency for LRU eviction (cache holds only a few frames).
            if s.order.last != key, let idx = s.order.firstIndex(of: key) {
                s.order.remove(at: idx)
                s.order.append(key)
            }
            return entry.value
        }
    }

    public func request(_ key: DecodedFrameKey) -> Ticket? {
        state.withLock { s in
            guard s.entries[key] == nil, s.pending.count < countLimit,
                  s.pending.insert(key).inserted else { return nil }
            return Ticket(key: key, generation: s.generation)
        }
    }

    public func isCurrent(_ ticket: Ticket) -> Bool {
        state.withLock { s in
            s.generation == ticket.generation && s.pending.contains(ticket.key)
        }
    }

    public func finish(_ ticket: Ticket, value: Value?, cost: Int = 0) {
        // Return evicted entries from `withLock` so large image buffers are
        // deallocated after the lock is released without blocking callers.
        let evicted: [Entry] = state.withLock { s in
            guard s.generation == ticket.generation, s.pending.remove(ticket.key) != nil,
                  let value, cost >= 0, cost <= byteLimit else { return [] }
            var removedEntries: [Entry] = []
            while s.entries.count >= countLimit || cost > byteLimit - s.bytes {
                guard !s.order.isEmpty else { break }
                let oldest = s.order.removeFirst()
                if let removed = s.entries.removeValue(forKey: oldest) {
                    s.bytes -= removed.cost
                    removedEntries.append(removed)
                }
            }
            if let replaced = s.entries.updateValue(Entry(value: value, cost: cost), forKey: ticket.key) {
                s.bytes -= replaced.cost
                removedEntries.append(replaced)
                if let idx = s.order.firstIndex(of: ticket.key) { s.order.remove(at: idx) }
            }
            s.order.append(ticket.key)
            s.bytes += cost
            return removedEntries
        }
        _ = evicted
    }

    public func invalidate(clearCache: Bool) {
        let cleared: [DecodedFrameKey: Entry]? = state.withLock { s in
            s.generation &+= 1
            s.pending.removeAll()
            guard clearCache else { return nil }
            let previous = s.entries
            s.entries = [:]
            s.order.removeAll()
            s.bytes = 0
            return previous
        }
        _ = cleared
    }

    public var statistics: Statistics {
        state.withLock { s in
            Statistics(bytes: s.bytes, count: s.entries.count, pending: s.pending.count)
        }
    }
}
