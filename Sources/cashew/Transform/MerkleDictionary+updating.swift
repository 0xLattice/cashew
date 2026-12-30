/// What a batched update does to one key, given the value the key holds.
public enum KeyChange<Value> {
    /// Leave the key as it is.
    case keep
    /// Give the absent key a value. The key must not hold one.
    case insert(Value)
    /// Replace the key's value. The key must hold one.
    case update(Value)
    /// Remove the key. The key must hold a value.
    case delete
}

/// A dictionary after ``Header/updating(keys:fetcher:_:)``, and the nodes the
/// update replaced and created.
public struct DictionaryUpdate<H: Header>: Sendable {
    /// The updated dictionary: every node it changed is loaded.
    public let header: H
    /// For each CID, how many more times it appears in the updated
    /// dictionary than in the original: positive for nodes the update
    /// created, negative for nodes it replaced. A CID it both removed and
    /// recreated nets to zero and is left out.
    public let cidChanges: [String: Int]
}

public extension Header where NodeType: MerkleDictionary {
    /// Reads and writes `keys` in one walk of the trie. For each distinct
    /// key, `change` is given the value the key holds (nil when absent) and
    /// returns what to do with it; it is called once per key. The walk goes
    /// down the keys' paths once, fetching a node only when it reaches one
    /// that is not loaded, and hashes each node it changes once, after its
    /// children. The result is the dictionary `transform` gives for the same
    /// writes, and the walk throws `ProofErrors.invalidProofType` where the
    /// `proof` that precedes a `transform` throws: an insert on a key that
    /// holds a value, an update or delete on one that holds none, any write
    /// to the empty key.
    ///
    /// Keys are compared byte for byte, so they must be printable ASCII
    /// (0x20...0x7E), and so must the dictionary's: a key that is not is refused
    /// (`TransformErrors.invalidKey`), and so is reaching a node whose prefix
    /// is not, or an encrypted node (`TransformErrors.transformFailed`).
    func updating(
        keys: some Sequence<String>,
        fetcher: Fetcher,
        _ change: (String, NodeType.ValueType?) throws -> KeyChange<NodeType.ValueType>
    ) async throws -> DictionaryUpdate<Self> {
        typealias Walk = UpdateWalk<NodeType.ChildType>
        var entries: [Walk.Entry] = []
        var readEmpty = false
        for key in keys {
            if key.isEmpty {
                if readEmpty { continue }
                readEmpty = true
                // No entry lives at the empty key: it reads as absent, and
                // only leaving it so is allowed.
                guard case .keep = try change(key, nil) else { throw ProofErrors.invalidProofType("proof on the empty key") }
                continue
            }
            let bytes = Array(key.utf8)
            guard bytes.allSatisfy(Walk.isPrintableASCII) else { throw TransformErrors.invalidKey("key '\(key)' is not printable ASCII") }
            entries.append(Walk.Entry(key: key, bytes: bytes))
        }
        // Sorted, the keys beneath any node are one run, grouped by the
        // byte that picks the child.
        entries.sort { $0.bytes.lexicographicallyPrecedes($1.bytes) }
        var distinct: [Walk.Entry] = []
        distinct.reserveCapacity(entries.count)
        for entry in entries where distinct.last?.bytes != entry.bytes { distinct.append(entry) }
        entries = distinct
        guard !entries.isEmpty else { return DictionaryUpdate(header: self, cidChanges: [:]) }
        guard encryptionInfo == nil else { throw TransformErrors.transformFailed("updating an encrypted dictionary") }
        let dictionary: NodeType
        if let node { dictionary = node } else { dictionary = try await fetchAndDecodeNode(fetcher: fetcher) }

        var walk = Walk(fetcher: fetcher)
        var children = dictionary.children
        guard try await walk.update(&children, entries[...], at: 0, change) else {
            return DictionaryUpdate(header: self, cidChanges: [:])
        }
        let updated = try Self(node: NodeType(children: children, count: dictionary.count + walk.count))
        walk.replaced(rawCID)
        walk.created(updated.rawCID)
        return DictionaryUpdate(header: updated, cidChanges: walk.cidChanges)
    }
}

/// The walk behind `updating`, over the radix nodes beneath a dictionary:
/// the fetcher it reads through, and what it has changed so far.
struct UpdateWalk<H: RadixHeader> {
    typealias N = H.NodeType
    typealias V = N.ValueType
    typealias Decide = (String, V?) throws -> KeyChange<V>

    /// A key on its way down, and its change once its value has been read.
    struct Entry {
        let key: String
        let bytes: [UInt8]
        var change: KeyChange<V>?
    }

    enum Outcome {
        case same
        case node(N)
        case gone
    }

    let fetcher: Fetcher
    private(set) var cidChanges: [String: Int] = [:]
    /// Keys inserted less keys deleted.
    private(set) var count = 0

    init(fetcher: Fetcher) { self.fetcher = fetcher }

    /// A byte that is a Character of its own, as the trie keys its children:
    /// printable ASCII, not a control byte ("\r\n" is one Character).
    static func isPrintableASCII(_ byte: UInt8) -> Bool { (0x20...0x7E).contains(byte) }

    mutating func replaced(_ cid: String) { tally(cid, -1) }
    mutating func created(_ cid: String) { tally(cid, 1) }

    private mutating func tally(_ cid: String, _ change: Int) {
        let total = cidChanges[cid, default: 0] + change
        cidChanges[cid] = total == 0 ? nil : total
    }

    mutating func hashed(_ node: N) throws -> H {
        let header = try H(node: node)
        created(header.rawCID)
        return header
    }

    func loaded(_ header: H) async throws -> N {
        guard header.encryptionInfo == nil else { throw TransformErrors.transformFailed("updating an encrypted node") }
        let node: N
        if let loaded = header.node { node = loaded } else { node = try await header.fetchAndDecodeNode(fetcher: fetcher) }
        guard node.prefix.utf8.allSatisfy(Self.isPrintableASCII) else { throw TransformErrors.transformFailed("prefix '\(node.prefix)' is not printable ASCII") }
        return node
    }

    /// The change for a key that holds no value: kept or inserted.
    mutating func absent(_ entry: inout Entry, _ change: Decide) throws -> Bool {
        if entry.change == nil {
            let decided = try change(entry.key, nil)
            switch decided {
            case .keep: break
            case .insert: count += 1
            case .update, .delete:
                throw ProofErrors.invalidProofType("deletion/mutation proof on non-existent key '\(entry.key)'")
            }
            entry.change = decided
        }
        if case .insert = entry.change { return true }
        return false
    }

    /// `entries` (sorted, all sharing their first `offset` bytes) applied to
    /// the children beneath that point, each child picked by the entry's
    /// byte at `offset`. Whether any child changed.
    mutating func update(
        _ children: inout [Character: H], _ entries: ArraySlice<Entry>, at offset: Int, _ change: Decide
    ) async throws -> Bool {
        var changed = false
        var start = entries.startIndex
        while start < entries.endIndex {
            let byte = entries[start].bytes[offset]
            var end = start + 1
            while end < entries.endIndex, entries[end].bytes[offset] == byte { end += 1 }
            let char = Character(Unicode.Scalar(byte))
            if let child = children[char] {
                switch try await update(loaded(child), entries[start..<end], at: offset, change) {
                case .same:
                    break
                case .node(let updated):
                    replaced(child.rawCID)
                    children[char] = try hashed(updated)
                    changed = true
                case .gone:
                    replaced(child.rawCID)
                    children[char] = nil
                    changed = true
                }
            } else {
                var inserts: [Entry] = []
                for var entry in entries[start..<end] {
                    if try absent(&entry, change) { inserts.append(entry) }
                }
                if !inserts.isEmpty {
                    children[char] = try build(inserts[...], at: offset)
                    changed = true
                }
            }
            start = end
        }
        return changed
    }

    /// `entries` applied to `node`, whose prefix begins at `offset`.
    mutating func update(
        _ node: N, _ entries: ArraySlice<Entry>, at offset: Int, _ change: Decide
    ) async throws -> Outcome {
        let prefix = Array(node.prefix.utf8)
        let end = offset + prefix.count
        var entries = entries
        var split = Int.max
        var exact: Int?
        var beneath = entries.endIndex..<entries.endIndex
        for index in entries.indices {
            let bytes = entries[index].bytes
            var matched = 0
            while matched < prefix.count, offset + matched < bytes.count, bytes[offset + matched] == prefix[matched] {
                matched += 1
            }
            if matched < prefix.count {
                // The key leaves the prefix: it holds no value here.
                if try absent(&entries[index], change) { split = min(split, matched) }
            } else if bytes.count == end {
                exact = index
            } else {
                // Keys holding the whole prefix are one run of the sorted entries.
                if beneath.isEmpty { beneath = index..<index }
                beneath = beneath.lowerBound..<(index + 1)
            }
        }

        if split < prefix.count {
            // An insert leaves the prefix: the node splits where the first
            // one does, its own part beneath the split as a child, and the
            // entries are applied to the head the split makes.
            let tail = try hashed(N(prefix: String(decoding: prefix[split...], as: UTF8.self), value: node.value, children: node.children))
            let head = N(prefix: String(decoding: prefix[..<split], as: UTF8.self), value: nil, children: [Character(Unicode.Scalar(prefix[split])): tail])
            let outcome = try await update(head, entries, at: offset, change)
            if case .same = outcome { return .node(head) }
            return outcome
        }

        var value = node.value
        var changed = false
        if let exact, let decided = entries[exact].change {
            // Decided where it left a longer prefix this node split: an
            // insert already counted.
            if case .insert(let inserted) = decided {
                value = inserted
                changed = true
            }
        } else if let exact {
            let entry = entries[exact]
            switch try change(entry.key, value) {
            case .keep:
                break
            case .insert(let inserted):
                guard value == nil else { throw ProofErrors.invalidProofType("insertion proof on existing value at '\(entry.key)'") }
                value = inserted
                count += 1
                changed = true
            case .update(let updated):
                guard value != nil else { throw ProofErrors.invalidProofType("deletion/mutation proof on non-existent key '\(entry.key)'") }
                value = updated
                changed = true
            case .delete:
                guard value != nil else { throw ProofErrors.invalidProofType("deletion/mutation proof on non-existent key '\(entry.key)'") }
                value = nil
                count -= 1
                changed = true
            }
        }
        var children = node.children
        if try await update(&children, entries[beneath], at: end, change) { changed = true }
        guard changed else { return .same }

        // A node holding no value keeps two children or more: with one, it
        // merges with that child; with none, it is gone.
        if value != nil || children.count > 1 {
            return .node(N(prefix: node.prefix, value: value, children: children))
        }
        guard let only = children.first?.value else { return .gone }
        let child = try await loaded(only)
        replaced(only.rawCID)
        return .node(N(prefix: node.prefix + child.prefix, value: child.value, children: child.children))
    }

    /// A new subtree holding `inserts` (sorted, decided inserts, all sharing
    /// their byte at `offset`).
    mutating func build(_ inserts: ArraySlice<Entry>, at offset: Int) throws -> H {
        // Sorted, the first and last keys share what all of them share.
        let first = inserts.first!.bytes, last = inserts.last!.bytes
        var end = offset
        while end < first.count, end < last.count, first[end] == last[end] { end += 1 }
        var value: V?
        var rest = inserts
        if first.count == end, case .insert(let inserted)? = inserts.first!.change {
            value = inserted
            rest = rest.dropFirst()
        }
        var children: [Character: H] = [:]
        var start = rest.startIndex
        while start < rest.endIndex {
            let byte = rest[start].bytes[end]
            var stop = start + 1
            while stop < rest.endIndex, rest[stop].bytes[end] == byte { stop += 1 }
            let below = rest[start..<stop]
            children[Character(Unicode.Scalar(byte))] = try deep { try build(below, at: end) }
            start = stop
        }
        return try hashed(N(prefix: String(decoding: first[offset..<end], as: UTF8.self), value: value, children: children))
    }
}
