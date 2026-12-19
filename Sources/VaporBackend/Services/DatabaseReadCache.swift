import Foundation

/// Caches a bounded number of results with a fixed lifetime measured from insertion.
/// A monotonic timer releases expired entries even when the cache is idle.
actor DatabaseReadCache<Key: Hashable & Sendable, Value: Sendable> {
    struct Statistics: Sendable {
        var hits = 0
        var loads = 0
        var coalescedReads = 0
    }

    private(set) var statistics = Statistics()

    private struct Entry {
        let value: Value
        let expiresAt: ContinuousClock.Instant
        var lastAccess: UInt64
    }

    private let ttl: Duration
    private let maximumEntries: Int
    private let maximumEntryCost: Int
    private let cost: @Sendable (Value) -> Int
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void
    private var entries: [Key: Entry] = [:]
    private var inFlight: [Key: Task<Value, any Error>] = [:]
    private var generation: UInt64 = 0
    private var accessSequence: UInt64 = 0
    private var activeWrites = 0
    private var expirationTask: Task<Void, Never>?
    private var scheduledExpiration: ContinuousClock.Instant?
    private var expirationGeneration: UInt64 = 0

    init(ttl: Duration = .seconds(300), maximumEntries: Int = 40,
         maximumEntryCost: Int = 256 * 1024,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         sleepUntil: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
             try await ContinuousClock().sleep(until: $0)
         },
         cost: @escaping @Sendable (Value) -> Int) {
        precondition(ttl > .zero && maximumEntries > 0 && maximumEntryCost > 0)
        self.ttl = ttl
        self.maximumEntries = maximumEntries
        self.maximumEntryCost = maximumEntryCost
        self.now = now
        self.sleepUntil = sleepUntil
        self.cost = cost
    }

    deinit { expirationTask?.cancel() }

    /// Reuses a cached value or shares an in-flight load for the same key.
    /// Loads directly while a write is active or the in-flight limit is reached.
    func read(_ key: Key, load: @escaping @Sendable () async throws -> Value) async throws -> Value {
        guard activeWrites == 0 else {
            statistics.loads &+= 1
            return try await load()
        }
        if let value = cachedValue(for: key) { return value }
        if let task = inFlight[key] {
            statistics.coalescedReads &+= 1
            return try await task.value
        }
        statistics.loads &+= 1
        // Bound the work retained by the cache as well as completed entries.
        guard inFlight.count < maximumEntries else { return try await load() }

        let expectedGeneration = generation
        let task = Task { try await load() }
        inFlight[key] = task
        do {
            let value = try await task.value
            // After a write, a newer task may already own this key.
            guard activeWrites == 0, generation == expectedGeneration else { return value }
            inFlight.removeValue(forKey: key)
            store(value, for: key)
            return value
        } catch {
            if generation == expectedGeneration { inFlight.removeValue(forKey: key) }
            throw error
        }
    }

    /// Reuses individual records and fetches all misses in one database query.
    /// Missing rows and errors are not cached. Batch loads are independent of in-flight
    /// single-record loads so a batch never waits on another request's transaction.
    func readMany(_ keys: [Key], load: @Sendable ([Key]) async throws -> [Key: Value]) async throws -> [Key: Value] {
        let uniqueKeys = Array(Set(keys))
        guard !uniqueKeys.isEmpty else { return [:] }
        guard activeWrites == 0 else {
            statistics.loads &+= 1
            return try await load(uniqueKeys)
        }
        var values: [Key: Value] = [:]
        var missing: [Key] = []
        for key in uniqueKeys {
            if let value = cachedValue(for: key) { values[key] = value } else { missing.append(key) }
        }
        guard !missing.isEmpty else { return values }
        let expectedGeneration = generation
        statistics.loads &+= 1
        let loaded = try await load(missing)
        for key in missing {
            guard let value = loaded[key] else { continue }
            values[key] = value
            if activeWrites == 0, generation == expectedGeneration { store(value, for: key) }
        }
        return values
    }

    private func cachedValue(for key: Key) -> Value? {
        guard var entry = entries[key], entry.expiresAt > now() else {
            entries.removeValue(forKey: key)
            scheduleExpiration()
            return nil
        }
        statistics.hits &+= 1
        accessSequence &+= 1
        entry.lastAccess = accessSequence
        entries[key] = entry
        return entry.value
    }

    private func store(_ value: Value, for key: Key) {
        guard cost(value) <= maximumEntryCost else { return }
        let instant = now()
        entries = entries.filter { $0.value.expiresAt > instant }
        if entries[key] == nil, entries.count >= maximumEntries,
           let leastUsed = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key {
            entries.removeValue(forKey: leastUsed)
        }
        accessSequence &+= 1
        entries[key] = Entry(value: value, expiresAt: instant.advanced(by: ttl), lastAccess: accessSequence)
        scheduleExpiration()
    }

    /// Schedules expiration at the earliest entry deadline.
    private func scheduleExpiration() {
        let deadline = entries.values.map(\.expiresAt).min()
        guard deadline != scheduledExpiration else { return }
        expirationTask?.cancel()
        expirationTask = nil
        scheduledExpiration = deadline
        expirationGeneration &+= 1
        guard let deadline else { return }
        let expectedGeneration = expirationGeneration
        let sleepUntil = self.sleepUntil
        // Capture the cache weakly so the timer can be cancelled when the cache is released.
        expirationTask = Task { [weak self] in
            do {
                try await sleepUntil(deadline)
            } catch {
                return
            }
            await self?.removeExpiredEntries(expectedGeneration: expectedGeneration)
        }
    }

    private func removeExpiredEntries(expectedGeneration: UInt64) {
        // A cancelled timer may already be waiting to enter the actor.
        guard expirationGeneration == expectedGeneration else { return }
        expirationTask = nil
        scheduledExpiration = nil
        let instant = now()
        entries = entries.filter { $0.value.expiresAt > instant }
        if entries.isEmpty { entries.removeAll() }
        scheduleExpiration()
    }

    func beginWrite() {
        activeWrites += 1
        invalidate()
    }

    func endWrite() {
        precondition(activeWrites > 0)
        activeWrites -= 1
        invalidate()
    }

    private func invalidate() {
        generation &+= 1
        entries.removeAll()
        scheduleExpiration()
        // Let existing callers finish their read, but prevent new callers from joining it after a write.
        inFlight.removeAll()
    }
}
