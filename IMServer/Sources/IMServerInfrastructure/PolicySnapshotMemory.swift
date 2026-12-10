import Foundation
import Synchronization
import IMActorContracts
import IMServerApplication

/// Shared by published facts, so retiring a control generation invalidates all
/// of its readers immediately. Control messages never revive expired authority.
final class PolicySnapshotSession: Sendable {
    let wire: PolicyControlSessionWire
    private struct State: Sendable {
        var deadline: ContinuousClock.Instant
        var sequence: UInt64 = 0
        var retired = false
    }
    private let state: Mutex<State>
    init(_ wire: PolicyControlSessionWire, now: ContinuousClock.Instant) {
        self.wire = wire
        state = Mutex(State(deadline: now + .seconds(10)))
    }
    func ready(at instant: ContinuousClock.Instant) -> Bool {
        state.withLock {
            if instant >= $0.deadline { $0.retired = true }
            return !$0.retired
        }
    }
    func advance(sequence: UInt64, at instant: ContinuousClock.Instant) throws {
        try state.withLock {
            if instant >= $0.deadline { $0.retired = true }
            guard !$0.retired else { throw PolicyAuthorizationLifecycleError.ownerChanged }
            if sequence > $0.sequence {
                $0.sequence = sequence
                $0.deadline = instant + .seconds(10)
            }
        }
    }
    func retire() { state.withLock { $0.retired = true } }
}

/// One bounded fact store for cold/control writers and synchronous warm reads.
/// Publication includes the exact session that authorized the baseline. The
/// control Actor alone changes facts; readers only update the LRU links.
final class PolicySnapshotMemory: Sendable {
    private static let stripeCount = 32
    private typealias Key = PolicyAuthorizationScope
    private struct Entry: Sendable {
        let snapshot: PolicyFactsSnapshot
        let session: PolicySnapshotSession?
        var lastTouch: UInt64
    }
    private struct StripeState: Sendable {
        var entries: [Key: Entry] = [:]
        var order = IndexedFIFO<Key, Key>()
        var closed = false
    }
    private final class Stripe: Sendable {
        private let mutex = Mutex(StripeState())
        @inline(__always)
        func withLock<R: Sendable, E: Error>(_ body: (inout sending StripeState) throws(E) -> sending R) throws(E) -> sending R {
            try mutex.withLock(body)
        }
    }
    private let maximumEntries: Int
    private let stripes: [Stripe]
    private let totalEntries = Atomic<Int>(0)
    private let accessClock = Atomic<UInt64>(0)

    init(maximumEntries: Int) {
        self.maximumEntries = maximumEntries
        self.stripes = (0..<Self.stripeCount).map { _ in Stripe() }
    }

    private func nextTouch() -> UInt64 {
        accessClock.wrappingAdd(1, ordering: .relaxed).oldValue
    }

    /// Deterministic FNV-1a 64-bit stripe hash matching `scope.key.utf8` byte-for-byte
    /// without allocating intermediate lowercase UUID strings on the hot send path.
    private static func stripeIndex(for scope: PolicyAuthorizationScope) -> Int {
        let canonical = scope.canonical
        var hash: UInt64 = 14_695_981_039_346_656_037
        @inline(__always)
        func feedByte(_ byte: UInt8) {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        @inline(__always)
        func feedASCII(_ literal: StaticString) {
            literal.withUTF8Buffer { buffer in
                for byte in buffer { feedByte(byte) }
            }
        }
        @inline(__always)
        func hexASCII(_ nibble: UInt8) -> UInt8 {
            nibble < 10 ? (0x30 &+ nibble) : (0x61 &+ nibble &- 10)
        }
        @inline(__always)
        func feedUUID(_ uuid: UUID) {
            var raw = uuid.uuid
            withUnsafeBytes(of: &raw) { bytes in
                for index in 0..<16 {
                    if index == 4 || index == 6 || index == 8 || index == 10 {
                        feedByte(0x2D) // '-'
                    }
                    let byte = bytes[index]
                    feedByte(hexASCII(byte >> 4))
                    feedByte(hexASCII(byte & 0x0F))
                }
            }
        }
        switch canonical {
        case .stranger(let user):
            feedASCII("stranger:")
            feedUUID(user)
        case .account(let user):
            feedASCII("account:")
            feedUUID(user)
        case .pair(let first, let second):
            feedASCII("pair:")
            feedUUID(first)
            feedByte(0x3A) // ':'
            feedUUID(second)
        }
        return Int((hash ^ (hash >> 32)) & UInt64(Self.stripeCount - 1))
    }

    subscript(key: PolicyAuthorizationScope) -> PolicyFactsSnapshot? {
        let canonical = key.canonical
        return stripes[Self.stripeIndex(for: canonical)].withLock { $0.entries[canonical]?.snapshot }
    }

    func cached(scopes: [PolicyAuthorizationScope], at instant: ContinuousClock.Instant) throws -> [PolicyFactsSnapshot]? {
        try Task.checkCancellation()
        // Validate caller-owned inputs before competing with other rooms for the fact store.
        let valid = !scopes.isEmpty && scopes.count <= 4 && scopes.allSatisfy(\.isValid)
        let keys = valid ? scopes.map(\.canonical) : []
        var distinct = valid
        if distinct {
            for i in 0..<keys.count {
                for j in (i + 1)..<keys.count where keys[i] == keys[j] {
                    distinct = false
                    break
                }
                if !distinct { break }
            }
        }
        guard distinct else {
            return try stripes[0].withLock { stripe in
                guard !stripe.closed else { throw PolicyAuthorizationLifecycleError.closed }
                throw PolicyAuthorizationLifecycleError.invalidRequest
            }
        }

        if keys.count == 1 {
            let key = keys[0]
            let s0 = Self.stripeIndex(for: key)
            return try stripes[s0].withLock { stripe in
                guard !stripe.closed else { throw PolicyAuthorizationLifecycleError.closed }
                guard var entry = stripe.entries[key],
                      entry.session?.ready(at: instant) ?? true else { return nil }
                entry.lastTouch = nextTouch()
                stripe.entries[key] = entry
                let moved = stripe.order.moveToLast(key)
                precondition(moved)
                return [entry.snapshot]
            }
        }

        let keyStripes = keys.map(Self.stripeIndex(for:))
        var uniqueStripes: [Int] = []
        uniqueStripes.reserveCapacity(keys.count)
        for idx in keyStripes where !uniqueStripes.contains(idx) {
            uniqueStripes.append(idx)
        }
        uniqueStripes.sort()

        func touchHit(_ key: Key, in stripe: inout StripeState) -> PolicyFactsSnapshot {
            var entry = stripe.entries[key]!
            entry.lastTouch = nextTouch()
            stripe.entries[key] = entry
            let moved = stripe.order.moveToLast(key)
            precondition(moved)
            return entry.snapshot
        }

        switch uniqueStripes.count {
        case 1:
            let s0 = uniqueStripes[0]
            return try stripes[s0].withLock { a in
                guard !a.closed else { throw PolicyAuthorizationLifecycleError.closed }
                for key in keys {
                    guard let entry = a.entries[key],
                          entry.session?.ready(at: instant) ?? true else { return nil }
                }
                return keys.map { touchHit($0, in: &a) }
            }
        case 2:
            let s0 = uniqueStripes[0], s1 = uniqueStripes[1]
            return try stripes[s0].withLock { a in
                try stripes[s1].withLock { b in
                    guard !a.closed, !b.closed else { throw PolicyAuthorizationLifecycleError.closed }
                    for (offset, key) in keys.enumerated() {
                        let entry = keyStripes[offset] == s0 ? a.entries[key] : b.entries[key]
                        guard let entry, entry.session?.ready(at: instant) ?? true else { return nil }
                    }
                    return keys.enumerated().map { offset, key in
                        keyStripes[offset] == s0 ? touchHit(key, in: &a) : touchHit(key, in: &b)
                    }
                }
            }
        case 3:
            let s0 = uniqueStripes[0], s1 = uniqueStripes[1], s2 = uniqueStripes[2]
            return try stripes[s0].withLock { a in
                try stripes[s1].withLock { b in
                    try stripes[s2].withLock { c in
                        guard !a.closed, !b.closed, !c.closed else { throw PolicyAuthorizationLifecycleError.closed }
                        for (offset, key) in keys.enumerated() {
                            let idx = keyStripes[offset]
                            let entry = idx == s0 ? a.entries[key] : (idx == s1 ? b.entries[key] : c.entries[key])
                            guard let entry, entry.session?.ready(at: instant) ?? true else { return nil }
                        }
                        return keys.enumerated().map { offset, key in
                            let idx = keyStripes[offset]
                            if idx == s0 { return touchHit(key, in: &a) }
                            if idx == s1 { return touchHit(key, in: &b) }
                            return touchHit(key, in: &c)
                        }
                    }
                }
            }
        default:
            let s0 = uniqueStripes[0], s1 = uniqueStripes[1], s2 = uniqueStripes[2], s3 = uniqueStripes[3]
            return try stripes[s0].withLock { a in
                try stripes[s1].withLock { b in
                    try stripes[s2].withLock { c in
                        try stripes[s3].withLock { d in
                            guard !a.closed, !b.closed, !c.closed, !d.closed else {
                                throw PolicyAuthorizationLifecycleError.closed
                            }
                            for (offset, key) in keys.enumerated() {
                                let idx = keyStripes[offset]
                                let entry = idx == s0 ? a.entries[key]
                                    : (idx == s1 ? b.entries[key] : (idx == s2 ? c.entries[key] : d.entries[key]))
                                guard let entry, entry.session?.ready(at: instant) ?? true else { return nil }
                            }
                            return keys.enumerated().map { offset, key in
                                let idx = keyStripes[offset]
                                if idx == s0 { return touchHit(key, in: &a) }
                                if idx == s1 { return touchHit(key, in: &b) }
                                if idx == s2 { return touchHit(key, in: &c) }
                                return touchHit(key, in: &d)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Eviction precedes release bookkeeping on the control Actor. That work
    /// can retire a session or reset interests before a new fact is published.
    func evictIfNeeded(for key: PolicyAuthorizationScope) -> PolicyAuthorizationScope? {
        let canonical = key.canonical
        let targetStripe = Self.stripeIndex(for: canonical)
        if stripes[targetStripe].withLock({ $0.entries[canonical] != nil }) {
            return nil
        }
        guard totalEntries.load(ordering: .relaxed) >= maximumEntries else {
            return nil
        }
        for _ in 0..<2 {
            guard totalEntries.load(ordering: .relaxed) >= maximumEntries else { return nil }
            var bestStripe: Int?
            var bestTouch = UInt64.max
            for idx in 0..<Self.stripeCount {
                let headTouch: UInt64? = stripes[idx].withLock { stripe in
                    guard let head = stripe.order.first else { return nil }
                    return stripe.entries[head]?.lastTouch
                }
                if let headTouch, bestStripe == nil || headTouch < bestTouch {
                    bestTouch = headTouch
                    bestStripe = idx
                }
            }
            guard let chosen = bestStripe else { return nil }
            let evicted: PolicyAuthorizationScope? = stripes[chosen].withLock { stripe in
                guard totalEntries.load(ordering: .relaxed) >= maximumEntries,
                      let victim = stripe.order.removeFirst() else { return nil }
                if stripe.entries.removeValue(forKey: victim) != nil {
                    _ = totalEntries.wrappingSubtract(1, ordering: .relaxed)
                }
                return victim
            }
            if let evicted { return evicted }
        }
        return nil
    }

    func publish(_ snapshot: PolicyFactsSnapshot, session: PolicySnapshotSession?) {
        let key = snapshot.scope.canonical
        let touch = nextTouch()
        stripes[Self.stripeIndex(for: key)].withLock { stripe in
            let isNew = stripe.entries[key] == nil
            precondition(!stripe.closed && (!isNew || totalEntries.load(ordering: .relaxed) < maximumEntries))
            stripe.entries[key] = Entry(snapshot: snapshot, session: session, lastTouch: touch)
            if !stripe.order.moveToLast(key) { stripe.order.append(key, key: key) }
            if isNew {
                _ = totalEntries.wrappingAdd(1, ordering: .relaxed)
            }
        }
    }

    func rebind(_ key: PolicyAuthorizationScope, session: PolicySnapshotSession?) {
        let canonical = key.canonical
        stripes[Self.stripeIndex(for: canonical)].withLock { stripe in
            if let old = stripe.entries[canonical] {
                stripe.entries[canonical] = Entry(snapshot: old.snapshot, session: session, lastTouch: old.lastTouch)
            }
        }
    }

    func removeValue(forKey key: PolicyAuthorizationScope) {
        let canonical = key.canonical
        stripes[Self.stripeIndex(for: canonical)].withLock { stripe in
            if stripe.entries.removeValue(forKey: canonical) != nil {
                stripe.order.remove(canonical)
                _ = totalEntries.wrappingSubtract(1, ordering: .relaxed)
            }
        }
    }

    func close() {
        var removed: [([Key: Entry], IndexedFIFO<Key, Key>)] = []
        removed.reserveCapacity(Self.stripeCount)
        for idx in 0..<Self.stripeCount {
            let chunk = stripes[idx].withLock { stripe -> ([Key: Entry], IndexedFIFO<Key, Key>) in
                stripe.closed = true
                let count = stripe.entries.count
                if count > 0 {
                    _ = totalEntries.wrappingSubtract(count, ordering: .relaxed)
                }
                let old = (stripe.entries, stripe.order)
                stripe.entries = [:]
                stripe.order = .init()
                return old
            }
            removed.append(chunk)
        }
        withExtendedLifetime(removed) {}
    }
}
