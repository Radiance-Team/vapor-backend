@testable import VaporBackend
import Fluent
import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor

struct DatabaseReadCacheTests {
    @Test func expiredValuesAreReleasedWithoutAnyFurtherCacheAccess() async throws {
        let released = NIOLockedValueBox(false)
        let cache = DatabaseReadCache<String, CacheRetainedValue>(ttl: .milliseconds(20), cost: { _ in 8 })
        _ = try await cache.read("idle") { CacheRetainedValue(released: released) }
        // Observing deallocation cannot trigger lazy expiry or another cache read.
        try await eventually { released.withLockedValue { $0 } }
        #expect(await cache.statistics.loads == 1)
    }

    @Test func idleExpiryPreservesLaterEntriesAndDoesNotSlideOnHits() async throws {
        let clock = CacheTestClock()
        let sleeper = CacheTestSleeper()
        let firstReleased = NIOLockedValueBox(false)
        let secondReleased = NIOLockedValueBox(false)
        let cache = DatabaseReadCache<String, CacheRetainedValue>(now: { clock.now },
            sleepUntil: { try await sleeper.sleep(until: $0) }, cost: { _ in 8 })
        _ = try await cache.read("first") { CacheRetainedValue(released: firstReleased) }
        try await eventually { await sleeper.deadlines.count == 1 }
        clock.advance(.seconds(100))
        _ = try await cache.read("second") { CacheRetainedValue(released: secondReleased) }
        clock.advance(.seconds(199))
        _ = try await cache.read("first") { throw Abort(.internalServerError) }
        #expect(!firstReleased.withLockedValue { $0 } && !secondReleased.withLockedValue { $0 })
        clock.advance(.seconds(1))
        await sleeper.wakeNext()
        try await eventually { firstReleased.withLockedValue { $0 } }
        #expect(!secondReleased.withLockedValue { $0 })
        try await eventually { await sleeper.deadlines == [clock.now.advanced(by: .seconds(100))] }
        clock.advance(.seconds(100))
        await sleeper.wakeNext()
        try await eventually { secondReleased.withLockedValue { $0 } }
        #expect(await sleeper.deadlines.isEmpty)
    }

    @Test func writesReleaseValuesAndCancelTheIdleTimer() async throws {
        let clock = CacheTestClock()
        let sleeper = CacheTestSleeper()
        let oldReleased = NIOLockedValueBox(false)
        let newReleased = NIOLockedValueBox(false)
        let cache = DatabaseReadCache<String, CacheRetainedValue>(now: { clock.now },
            sleepUntil: { try await sleeper.sleep(until: $0) }, cost: { _ in 8 })
        _ = try await cache.read("query") { CacheRetainedValue(released: oldReleased) }
        try await eventually { await sleeper.deadlines.count == 1 }
        await cache.beginWrite()
        await cache.endWrite()
        try await eventually { oldReleased.withLockedValue { $0 } }
        try await eventually { await sleeper.deadlines.isEmpty }
        _ = try await cache.read("query") { CacheRetainedValue(released: newReleased) }
        try await eventually { await sleeper.deadlines.count == 1 }
        #expect(!newReleased.withLockedValue { $0 })
        clock.advance(.seconds(300))
        await sleeper.wakeNext()
        try await eventually { newReleased.withLockedValue { $0 } }
    }

    @Test func evictionReschedulesTheTimerWithoutRemovingNewerValues() async throws {
        let clock = CacheTestClock()
        let sleeper = CacheTestSleeper()
        let oldReleased = NIOLockedValueBox(false)
        let newReleased = NIOLockedValueBox(false)
        let cache = DatabaseReadCache<String, CacheRetainedValue>(maximumEntries: 1, now: { clock.now },
            sleepUntil: { try await sleeper.sleep(until: $0) }, cost: { _ in 8 })
        _ = try await cache.read("first") { CacheRetainedValue(released: oldReleased) }
        try await eventually { await sleeper.deadlines.count == 1 }
        clock.advance(.seconds(100))
        _ = try await cache.read("second") { CacheRetainedValue(released: newReleased) }
        try await eventually { oldReleased.withLockedValue { $0 } }
        let newDeadline = clock.now.advanced(by: .seconds(300))
        try await eventually { await sleeper.deadlines == [newDeadline] }
        // Even an early wake must preserve unexpired values and rearm the timer.
        clock.advance(.seconds(200))
        await sleeper.wakeNext()
        try await eventually { await sleeper.deadlines == [newDeadline] }
        #expect(!newReleased.withLockedValue { $0 })
        clock.advance(.seconds(100))
        await sleeper.wakeNext()
        try await eventually { newReleased.withLockedValue { $0 } }
    }

    @Test func theExpirationTaskDoesNotKeepTheCacheAlive() async throws {
        let released = NIOLockedValueBox(false)
        try await populateTemporaryCache(released: released)
        try await eventually { released.withLockedValue { $0 } }
    }

    @Test func batchReadsLoadOnlyUniqueMissesAndShareIndividualRecords() async throws {
        let clock = CacheTestClock()
        let cache = integerCache(now: { clock.now })
        _ = try await cache.read("first") { 1 }
        let values = try await cache.readMany(["first", "second", "second", "absent"]) { keys in
            #expect(Set(keys) == ["second", "absent"])
            return ["second": 2]
        }
        #expect(values == ["first": 1, "second": 2])
        #expect(try await cache.read("second") { 3 } == 2)
        #expect(try await cache.readMany(["first", "second"]) { _ in throw Abort(.internalServerError) } == values)
        #expect(try await cache.readMany(["absent"]) { _ in ["absent": 4] } == ["absent": 4])
        #expect(try await cache.readMany([]) { _ in throw Abort(.internalServerError) }.isEmpty)
        clock.advance(.seconds(300))
        let expired = try await cache.readMany(["first", "second"]) { keys in
            #expect(Set(keys) == ["first", "second"])
            return ["first": 5, "second": 6]
        }
        #expect(expired == ["first": 5, "second": 6])
    }

    @Test func batchReadsBypassDuringWritesAndDoNotStorePreWriteResults() async throws {
        let cache = integerCache()
        let started = CacheTestSignal()
        let release = CacheTestSignal()
        let oldRead = Task {
            try await cache.readMany(["query"]) { _ in
                await started.open()
                await release.wait()
                return ["query": 1]
            }
        }
        await started.wait()
        await cache.beginWrite()
        #expect(try await cache.readMany(["query"]) { _ in ["query": 2] } == ["query": 2])
        await cache.endWrite()
        #expect(try await cache.read("query") { 3 } == 3)
        await release.open()
        #expect(try await oldRead.value == ["query": 1])
        #expect(try await cache.read("query") { 4 } == 3)
    }

    @Test func failedBatchReadsAreRetriedWithoutCachingPartialResults() async throws {
        let cache = integerCache()
        for _ in 0..<2 {
            await #expect(throws: (any Error).self) {
                try await cache.readMany(["query"]) { _ in throw Abort(.serviceUnavailable) }
            }
        }
        #expect(await cache.statistics.loads == 2)
        #expect(try await cache.read("query") { 1 } == 1)
    }

    @Test func fiveMinuteTTLDoesNotSlideOnHits() async throws {
        let clock = CacheTestClock()
        let cache = integerCache(now: { clock.now })
        let loader = CacheTestLoader()
        #expect(try await read(cache, loader) == 1)
        clock.advance(.seconds(299))
        #expect(try await read(cache, loader) == 1)
        clock.advance(.seconds(1))
        #expect(try await read(cache, loader) == 2)
    }

    @Test func recordsDoNotRetainMutableModelsOrGroupedFields() async throws {
        let id = UUID()
        let model = User(id: id, clerkID: "private-identity", name: "Stored name",
                         imageURL: URL(string: "https://example.test/avatar.png")!, color: "blue",
                         socials: .init(website: "https://example.test"), authorizedPublishers: [UUID()])
        let record = try PublicUserRecord(model)
        let cache = DatabaseReadCache<UUID, PublicUserRecord>(cost: { $0.cacheCost })
        _ = try await cache.read(id) { record }
        model.name = "Unsaved edit"
        model.socials.website = "https://changed.test"
        let hit = try await cache.read(id) { throw Abort(.internalServerError) }
        #expect(hit.name == "Stored name" && hit.socials.website == "https://example.test")
        #expect(hit.toDTO().authorizedPublishers == nil)
    }

    @Test func typedQueryKeysSeparateOperationsAndNormalizeInputs() async throws {
        let cache = DatabaseReadCache<PublicUserPageKey, Int>(cost: { _ in 8 })
        let page = try PublicReadPagination(.init(page: 1, per: 10))
        let normalized = try PublicReadPagination(.init(page: -1, per: 10))
        #expect(page == normalized)
        #expect(try await cache.read(.index(page)) { 1 } == 1)
        #expect(try await cache.read(.team(page)) { 2 } == 2)
        #expect(try await cache.read(.index(normalized)) { 3 } == 1)
        let filterA = PublicCollectionFilters(.init(tag: "Blue", artistName: "Artist", adventYear: nil, sort: nil))
        let filterB = PublicCollectionFilters(.init(tag: "blue", artistName: "artist", adventYear: nil, sort: .createdAt))
        #expect(filterA == filterB)
        #expect(throws: (any Error).self) { try PublicReadPagination(.init(page: Int.max, per: 100)) }
    }

    @Test func leastRecentlyUsedEntriesAreEvicted() async throws {
        let cache = DatabaseReadCache<String, Int>(maximumEntries: 2, cost: { _ in 8 })
        #expect(try await cache.read("first") { 1 } == 1)
        #expect(try await cache.read("second") { 2 } == 2)
        #expect(try await cache.read("first") { 3 } == 1)
        #expect(try await cache.read("third") { 4 } == 4)
        #expect(try await cache.read("first") { 5 } == 1)
        #expect(try await cache.read("second") { 6 } == 6)
    }

    @Test func oversizedValuesBypassStorage() async throws {
        let cache = DatabaseReadCache<String, String>(maximumEntryCost: 32, cost: { $0.utf8.count })
        let loader = CacheTestLoader()
        for _ in 0..<2 {
            let value = try await cache.read("large") {
                _ = await loader.next()
                return String(repeating: "x", count: 33)
            }
            #expect(value.count == 33)
        }
        #expect(await loader.count == 2)
    }

    @Test func failuresAreRetried() async {
        let cache = integerCache()
        let loader = CacheTestLoader()
        for _ in 0..<2 {
            do {
                _ = try await cache.read("failure") {
                    _ = await loader.next()
                    throw Abort(.serviceUnavailable)
                }
                Issue.record("Expected a failed database read")
            } catch {}
        }
        #expect(await loader.count == 2)
    }

    @Test func writesEvictAndBypassUntilEveryWriteFinishes() async throws {
        let cache = integerCache()
        let loader = CacheTestLoader()
        #expect(try await read(cache, loader) == 1)
        await cache.beginWrite()
        await cache.beginWrite()
        #expect(try await read(cache, loader) == 2)
        await cache.endWrite()
        #expect(try await read(cache, loader) == 3)
        await cache.endWrite()
        #expect(try await read(cache, loader) == 4)
        #expect(try await read(cache, loader) == 4)
    }

    @Test func inFlightReadCannotOverwriteAnEntryFromAfterWrite() async throws {
        let cache = integerCache()
        let started = CacheTestSignal()
        let release = CacheTestSignal()
        let oldRead = Task {
            try await cache.read("query") {
                await started.open()
                await release.wait()
                return 1
            }
        }
        await started.wait()
        await cache.beginWrite()
        await cache.endWrite()
        #expect(try await cache.read("query") { 2 } == 2)
        await release.open()
        #expect(try await oldRead.value == 1)
        #expect(try await cache.read("query") { 3 } == 2)
    }

    @Test func concurrentMissesReuseTheSameRead() async throws {
        let cache = integerCache()
        let started = CacheTestSignal()
        let release = CacheTestSignal()
        let loader = CacheTestLoader()
        let first = Task {
            try await cache.read("shared") {
                let value = await loader.next()
                await started.open()
                await release.wait()
                return value
            }
        }
        await started.wait()
        let second = Task { try await cache.read("shared") { await loader.next() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await cache.statistics.coalescedReads == 0, ContinuousClock.now < deadline { await Task.yield() }
        #expect(await cache.statistics.coalescedReads == 1)
        #expect(await loader.count == 1)
        await release.open()
        #expect(try await first.value == 1)
        #expect(try await second.value == 1)
    }

    private func integerCache(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) -> DatabaseReadCache<String, Int> {
        DatabaseReadCache(now: now, cost: { _ in 8 })
    }

    private func read(_ cache: DatabaseReadCache<String, Int>, _ loader: CacheTestLoader) async throws -> Int {
        try await cache.read("query") { await loader.next() }
    }

    private func populateTemporaryCache(released: NIOLockedValueBox<Bool>) async throws {
        let cache = DatabaseReadCache<String, CacheRetainedValue>(cost: { _ in 8 })
        _ = try await cache.read("query") { CacheRetainedValue(released: released) }
    }

    private func eventually(_ condition: @Sendable () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await condition())
    }
}

private final class CacheRetainedValue: Sendable {
    let released: NIOLockedValueBox<Bool>
    init(released: NIOLockedValueBox<Bool>) { self.released = released }
    deinit { released.withLockedValue { $0 = true } }
}

/// A controllable monotonic sleeper, including cancellation of superseded timers.
private actor CacheTestSleeper {
    private struct Waiter {
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Void, any Error>
    }
    private var waiters: [UUID: Waiter] = [:]
    var deadlines: [ContinuousClock.Instant] { waiters.values.map(\.deadline).sorted() }

    func sleep(until deadline: ContinuousClock.Instant) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[id] = .init(deadline: deadline, continuation: continuation)
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func wakeNext() {
        guard let (id, waiter) = waiters.min(by: { $0.value.deadline < $1.value.deadline }) else { return }
        waiters.removeValue(forKey: id)
        waiter.continuation.resume()
    }

    private func cancel(_ id: UUID) {
        waiters.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }
}

private actor CacheTestLoader {
    private(set) var count = 0
    func next() -> Int { count += 1; return count }
}

private final class CacheTestClock: Sendable {
    let instant = NIOLockedValueBox(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLockedValue { $0 } }
    func advance(_ duration: Duration) { instant.withLockedValue { $0 = $0.advanced(by: duration) } }
}

private actor CacheTestSignal {
    var opened = false
    var waiters: [CheckedContinuation<Void, Never>] = []
    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}
