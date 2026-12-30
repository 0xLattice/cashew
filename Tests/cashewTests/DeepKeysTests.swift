import Testing
import Foundation
import ArrayTrie
@testable import cashew

/// A key can be any length, and each key that is the start of another puts
/// its entry one level further down.
@Suite("Keys nested thousands deep")
struct DeepKeysTests {
    typealias Dict = VolumeMerkleDictionaryImpl<UInt64>
    typealias Root = VolumeImpl<Dict>

    static let levels = 1500
    static func key(_ levels: Int) -> String { String(repeating: "k", count: levels) }

    @Test("are written, stored, read, changed and proven")
    func deepKeys() async throws {
        let fetcher = TestStoreFetcher()
        let empty = try Root(node: Dict())
        try await empty.storeRecursively(storer: fetcher)

        // All at once: one new subtree as deep as there are keys.
        let keys = (1...Self.levels).map(Self.key)
        let written = try await Root(rawCID: empty.rawCID).updating(keys: keys, fetcher: fetcher) { key, _ in
            .insert(UInt64(key.count))
        }
        try await written.header.storeRecursively(storer: fetcher)
        let root = Root(rawCID: written.header.rawCID)

        let deepest = Self.key(Self.levels)
        var paths = ArrayTrie<ResolutionStrategy>()
        paths.set([deepest], value: .targeted)
        let read = try await root.resolve(paths: paths, fetcher: fetcher)
        #expect(try read.node?.get(key: deepest) == UInt64(Self.levels))

        let whole = try await root.resolveRecursive(fetcher: fetcher)
        #expect(try whole.node?.allKeysAndValues().count == Self.levels)
        #expect(try whole.node?.sortedKeys().count == Self.levels)

        // One at a time: each walks down what is stored.
        let changed = try await root.updating(keys: [deepest, deepest + "k"], fetcher: fetcher) { key, current in
            current == nil ? .insert(0) : .delete
        }
        try await changed.header.storeRecursively(storer: fetcher)
        let after = try await Root(rawCID: changed.header.rawCID).resolveRecursive(fetcher: fetcher)
        #expect(try after.node?.get(key: deepest) == nil)
        #expect(try after.node?.get(key: deepest + "k") == 0)
        #expect(after.node?.count == Self.levels)

        // Asked for together, the keys nest in the request as they do in the tree.
        var every = ArrayTrie<ResolutionStrategy>()
        var each = ArrayTrie<SparseMerkleProof>()
        for key in keys.prefix(400) {
            every.set([key], value: .targeted)
            each.set([key], value: .mutation)
        }
        let all = try await root.resolve(paths: every, fetcher: fetcher)
        #expect(try all.node?.get(key: Self.key(1)) == 1)
        let allProven = try await root.proof(paths: each, fetcher: fetcher)
        #expect(allProven.rawCID == root.rawCID)

        let proven = try await root.proof(paths: [[deepest]: .mutation], fetcher: fetcher)
        #expect(proven.rawCID == root.rawCID)
        #expect(try proven.node?.get(key: deepest) == UInt64(Self.levels))
    }
}
