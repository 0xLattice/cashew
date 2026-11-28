import Testing
import Foundation
@testable import cashew

/// `updating` gives the dictionary `proof` then `transform` give for the same
/// writes, refuses what they refuse, and reports exactly the nodes it
/// replaced and created.
@Suite("Updating a dictionary in one walk")
struct UpdatingTests {
    typealias Dict = VolumeMerkleDictionaryImpl<UInt64>
    typealias Root = VolumeImpl<Dict>

    enum Op: Equatable { case keep, insert(UInt64), update(UInt64), delete }

    /// A seeded generator, so a failing trial can be replayed.
    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Few characters, so keys share prefixes and nodes split and merge.
    static let alphabet: [Character] = ["a", "b", "c", "d"]

    static func key(_ rng: inout SplitMix) -> String {
        String((0..<Int.random(in: 1...6, using: &rng)).map { _ in alphabet.randomElement(using: &rng)! })
    }

    /// Every CID in the dictionary, counted, with every node fetched.
    static func census(_ root: Root, _ fetcher: Fetcher) async throws -> [String: Int] {
        let resolved = try await root.resolveRecursive(fetcher: fetcher)
        var counts: [String: Int] = [resolved.rawCID: 1]
        func visit(_ header: VolumeRadixHeaderImpl<UInt64>) {
            counts[header.rawCID, default: 0] += 1
            for child in header.node!.children.values { visit(child) }
        }
        for child in resolved.node!.children.values { visit(child) }
        return counts
    }

    /// The old path: resolve, then proof, then transform.
    static func proved(_ root: Root, _ ops: [String: Op], _ fetcher: Fetcher) async throws -> Root {
        var proofs: [[String]: SparseMerkleProof] = [:]
        var transforms: [[String]: Transform] = [:]
        for (key, op) in ops {
            switch op {
            case .keep: continue
            case .insert(let value): proofs[[key]] = .insertion; transforms[[key]] = .insert(String(value))
            case .update(let value): proofs[[key]] = .mutation; transforms[[key]] = .update(String(value))
            case .delete: proofs[[key]] = .deletion; transforms[[key]] = .delete
            }
        }
        if proofs.isEmpty { return root }
        let proven = try await root.proof(paths: proofs, fetcher: fetcher)
        return try #require(try proven.transform(transforms: transforms))
    }

    /// Odd seeds write mostly deletes, so nodes merge often.
    @Test("Matches proof and transform on random tries and writes", arguments: 0..<4000)
    func matchesProofAndTransform(seed: Int) async throws {
        var rng = SplitMix(state: UInt64(seed))
        let deleting = seed % 2 == 1
        var start = Dict()
        var present: [String: UInt64] = [:]
        for _ in 0..<Int.random(in: 0...(deleting ? 60 : 40), using: &rng) {
            let key = Self.key(&rng)
            if present[key] != nil { continue }
            let value = UInt64.random(in: 1...9, using: &rng)
            start = try start.inserting(key: key, value: value)
            present[key] = value
        }
        let fetcher = TestStoreFetcher()
        let stored = try Root(node: start)
        try await stored.storeRecursively(storer: fetcher)
        let root = Root(rawCID: stored.rawCID)

        // Mostly writes the rules allow; one in eight may not be.
        var ops: [String: Op] = [:]
        for _ in 0..<Int.random(in: 1...25, using: &rng) {
            let existing = !present.isEmpty && Bool.random(using: &rng)
            let key = existing ? present.keys.sorted().randomElement(using: &rng)! : Self.key(&rng)
            let holds = present[key] != nil
            let lawful = Int.random(in: 0..<8, using: &rng) != 0
            let value = UInt64.random(in: 1...9, using: &rng)
            switch (holds == lawful, Int.random(in: 0..<(deleting ? 10 : 3), using: &rng)) {
            case (true, 0): ops[key] = .keep
            case (true, 1): ops[key] = .update(value)
            case (true, _): ops[key] = .delete
            case (false, 0): ops[key] = .keep
            case (false, _): ops[key] = .insert(value)
            }
        }

        let expected: Result<Root, Error>
        do { expected = .success(try await Self.proved(root, ops, fetcher)) } catch { expected = .failure(error) }
        var seen: [String: UInt64?] = [:]
        let actual: Result<DictionaryUpdate<Root>, Error>
        do {
            actual = .success(try await root.updating(keys: ops.keys, fetcher: fetcher) { key, current in
                seen[key] = current
                switch ops[key]! {
                case .keep: return .keep
                case .insert(let value): return .insert(value)
                case .update(let value): return .update(value)
                case .delete: return .delete
                }
            })
        } catch { actual = .failure(error) }

        switch (expected, actual) {
        case (.failure, .failure):
            break
        case (.success(let old), .success(let update)):
            #expect(update.header.rawCID == old.rawCID, "seed \(seed)")
            #expect(try await update.header.resolve(fetcher: fetcher).node?.count == (try await old.resolve(fetcher: fetcher)).node?.count, "seed \(seed)")
            for (key, current) in seen { #expect(current == present[key], "seed \(seed): value read for \(key)") }
            #expect(Set(seen.keys) == Set(ops.keys), "seed \(seed): every key is read once")
            let before = try await Self.census(root, fetcher)
            let after = try await Self.census(update.header, fetcher)
            var changes: [String: Int] = [:]
            for cid in Set(before.keys).union(after.keys) {
                let change = after[cid, default: 0] - before[cid, default: 0]
                if change != 0 { changes[cid] = change }
            }
            #expect(update.cidChanges == changes, "seed \(seed)")
            let reversed = try await root.updating(keys: ops.keys.sorted().reversed(), fetcher: fetcher) { key, _ in
                switch ops[key]! {
                case .keep: .keep
                case .insert(let value): .insert(value)
                case .update(let value): .update(value)
                case .delete: .delete
                }
            }
            #expect(reversed.header.rawCID == update.header.rawCID, "seed \(seed): key order changes nothing")
        case (.success, .failure(let error)):
            Issue.record("seed \(seed): proof and transform accept \(ops), updating throws \(error)")
        case (.failure(let error), .success):
            Issue.record("seed \(seed): proof and transform refuse \(ops) (\(error)), updating accepts")
        }
    }

    @Test("A key that holds a value refuses an insert")
    func insertOnPresentKeyThrows() async throws {
        let root = try Root(node: try Dict().inserting(key: "abc", value: 1))
        await #expect(throws: ProofErrors.self) {
            _ = try await root.updating(keys: ["abc"], fetcher: TestStoreFetcher()) { _, _ in .insert(2) }
        }
    }

    @Test("The empty key reads as absent and takes no write")
    func emptyKey() async throws {
        let root = try Root(node: try Dict().inserting(key: "abc", value: 1))
        var read: UInt64?? = .none
        let kept = try await root.updating(keys: [""], fetcher: TestStoreFetcher()) { _, current in read = current; return .keep }
        #expect(read == .some(nil))
        #expect(kept.header.rawCID == root.rawCID)
        await #expect(throws: ProofErrors.self) {
            _ = try await root.updating(keys: [""], fetcher: TestStoreFetcher()) { _, _ in .insert(1) }
        }
    }

    /// Bytes are compared one for one only where each is a Character of
    /// its own: printable ASCII. "\r\n" is one Character of two bytes.
    @Test("A key that is not printable ASCII is refused", arguments: ["\u{E9}", "a\r\n", "\t"])
    func nonPrintableKeyThrows(key: String) async throws {
        let root = try Root(node: try Dict().inserting(key: "abc", value: 1))
        await #expect(throws: TransformErrors.self) {
            _ = try await root.updating(keys: [key], fetcher: TestStoreFetcher()) { _, _ in .insert(2) }
        }
    }

    @Test("The empty key given twice is read once")
    func emptyKeyOnce() async throws {
        let root = try Root(node: try Dict().inserting(key: "abc", value: 1))
        var reads = 0
        _ = try await root.updating(keys: ["", ""], fetcher: TestStoreFetcher()) { _, _ in reads += 1; return .keep }
        #expect(reads == 1)
    }

    @Test("Keys left as they are leave the dictionary as it is")
    func keepsChangeNothing() async throws {
        let root = try Root(node: try Dict().inserting(key: "abc", value: 1))
        let update = try await root.updating(keys: ["abc", "abd"], fetcher: TestStoreFetcher()) { _, _ in .keep }
        #expect(update.header.rawCID == root.rawCID)
        #expect(update.cidChanges.isEmpty)
    }
}
