import Testing
import Foundation
@testable import cashew

/// Split-heavy differential runs of `updating` against proof + transform:
/// long shared prefixes, inserts that are prefixes of node prefixes or leave
/// them at several depths, deletes beneath, and one closure call per key.
@Suite("Updating: split-heavy differential")
struct UpdatingSplitTests {
    typealias Dict = UpdatingTests.Dict
    typealias Root = UpdatingTests.Root
    typealias Op = UpdatingTests.Op

    @Test("Multi-level splits match proof and transform", arguments: 0..<6000)
    func splits(seed: Int) async throws {
        var rng = UpdatingTests.SplitMix(state: UInt64(seed) &* 0x5851_F42D_4C95_7F2D &+ 17)
        let bases = (0..<Int.random(in: 1...3, using: &rng)).map { _ in
            String((0..<Int.random(in: 4...10, using: &rng)).map { _ in ["a", "b", "c"].randomElement(using: &rng)! })
        }
        func key() -> String {
            let base = bases.randomElement(using: &rng)!
            let cut = Int.random(in: 1...base.count, using: &rng)
            let tail = String((0..<Int.random(in: 0...2, using: &rng)).map { _ in ["a", "b", "c", "d"].randomElement(using: &rng)! })
            return String(base.prefix(cut)) + tail
        }
        var start = Dict()
        var present: [String: UInt64] = [:]
        for _ in 0..<Int.random(in: 0...12, using: &rng) {
            let k = key()
            if present[k] != nil { continue }
            let v = UInt64.random(in: 1...9, using: &rng)
            start = try start.inserting(key: k, value: v); present[k] = v
        }
        let fetcher = TestStoreFetcher()
        let stored = try Root(node: start)
        try await stored.storeRecursively(storer: fetcher)
        let root = Root(rawCID: stored.rawCID)

        var ops: [String: Op] = [:]
        for _ in 0..<Int.random(in: 1...10, using: &rng) {
            let k = (!present.isEmpty && Int.random(in: 0..<3, using: &rng) == 0) ? present.keys.sorted().randomElement(using: &rng)! : key()
            let holds = present[k] != nil
            let lawful = Int.random(in: 0..<10, using: &rng) != 0
            let v = UInt64.random(in: 1...9, using: &rng)
            switch (holds == lawful, Int.random(in: 0..<4, using: &rng)) {
            case (true, 0): ops[k] = .keep
            case (true, 1): ops[k] = .update(v)
            case (true, _): ops[k] = .delete
            case (false, 0): ops[k] = .keep
            case (false, _): ops[k] = .insert(v)
            }
        }

        let expected: Result<Root, Error>
        do { expected = .success(try await UpdatingTests.proved(root, ops, fetcher)) } catch { expected = .failure(error) }
        var calls: [String: Int] = [:]
        var seen: [String: UInt64?] = [:]
        let actual: Result<DictionaryUpdate<Root>, Error>
        do {
            actual = .success(try await root.updating(keys: ops.keys, fetcher: fetcher) { k, current in
                calls[k, default: 0] += 1
                seen[k] = current
                switch ops[k]! {
                case .keep: return .keep
                case .insert(let v): return .insert(v)
                case .update(let v): return .update(v)
                case .delete: return .delete
                }
            })
        } catch { actual = .failure(error) }
        let desc = "seed \(seed) start=\(present.keys.sorted()) ops=\(ops.sorted { $0.key < $1.key })"
        #expect(calls.values.allSatisfy { $0 == 1 }, "closure called more than once: \(calls) \(desc)")
        switch (expected, actual) {
        case (.failure, .failure): break
        case (.success(let old), .success(let update)):
            #expect(update.header.rawCID == old.rawCID, "root: \(desc)")
            let oldCount = try await old.resolve(fetcher: fetcher).node?.count
            let newCount = try await update.header.resolve(fetcher: fetcher).node?.count
            #expect(oldCount == newCount, "count: \(desc)")
            #expect(Set(calls.keys) == Set(ops.keys), "not every key read: \(desc)")
            for (k, v) in seen { #expect(v == present[k], "value read for \(k): \(desc)") }
            let before = try await UpdatingTests.census(root, fetcher)
            let after = try await UpdatingTests.census(update.header, fetcher)
            var changes: [String: Int] = [:]
            for cid in Set(before.keys).union(after.keys) {
                let c = after[cid, default: 0] - before[cid, default: 0]
                if c != 0 { changes[cid] = c }
            }
            #expect(update.cidChanges == changes, "cidChanges: \(desc)")
        case (.success, .failure(let e)): Issue.record("old accepts, new throws \(e): \(desc)")
        case (.failure(let e), .success): Issue.record("old throws \(e), new accepts: \(desc)")
        }
    }
}

extension UpdatingSplitTests {
    /// ASCII passes the key check, but "\r\n" is one Character: the walk's
    /// one-byte child lookup misses the child the trie keys by "\r\n".
}
