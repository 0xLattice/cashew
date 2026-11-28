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
    /// Reads and writes `keys` in one walk of the trie. For each distinct key,
    /// `change` is given the value the key holds (nil when absent) and
    /// returns what to do with it; it is called once per key, in no
    /// particular order. Only the nodes on the keys' paths are read: a node
    /// not loaded is fetched once, when the walk reaches it, and every node
    /// the update changes is hashed once, after its children. The result is
    /// the dictionary `transform` gives for the same writes, and the walk
    /// throws `ProofErrors.invalidProofType` where the `proof` that precedes
    /// a `transform` throws: an insert on a key that holds a value, an update
    /// or delete on one that holds none, any write to the empty key. An encrypted node is refused
    /// (`TransformErrors.transformFailed`).
    func updating(
        keys: some Sequence<String>,
        fetcher: Fetcher,
        _ change: (String, NodeType.ValueType?) throws -> KeyChange<NodeType.ValueType>
    ) async throws -> DictionaryUpdate<Self> {
        typealias Walk = UpdateWalk<NodeType.ChildType>
        var seen = Set<String>()
        var entries: [Walk.Entry] = []
        for key in keys where seen.insert(key).inserted {
            if key.isEmpty {
                // No entry lives at the empty key: it reads as absent, and
                // only leaving it so is allowed.
                guard case .keep = try change(key, nil) else { throw ProofErrors.invalidProofType("proof on the empty key") }
                continue
            }
            entries.append(Walk.Entry(key: key))
        }
        guard !entries.isEmpty else { return DictionaryUpdate(header: self, cidChanges: [:]) }
        guard encryptionInfo == nil else { throw TransformErrors.transformFailed("updating an encrypted dictionary") }
        let dictionary: NodeType
        if let node { dictionary = node } else { dictionary = try await fetchAndDecodeNode(fetcher: fetcher) }

        var ledger = UpdateLedger()
        var children = dictionary.children
        var changed = false
        for (char, group) in Walk.grouped(entries, at: 0) {
            if let child = children[char] {
                switch try await Walk.update(child, group, offset: 0, fetcher: fetcher, change, &ledger) {
                case .same: continue
                case .header(let updated): children[char] = updated
                case .gone: children[char] = nil
                }
            } else {
                let inserts = try Walk.absent(group, change, &ledger)
                if inserts.isEmpty { continue }
                children[char] = try Walk.build(inserts, offset: 0, &ledger)
            }
            changed = true
        }
        guard changed else { return DictionaryUpdate(header: self, cidChanges: [:]) }
        let updated = try Self(node: NodeType(children: children, count: dictionary.count + ledger.count))
        ledger.replaced(rawCID)
        ledger.created(updated.rawCID)
        return DictionaryUpdate(header: updated, cidChanges: ledger.net)
    }
}

/// The CIDs an update replaced and created, and how it moved the count.
struct UpdateLedger {
    var net: [String: Int] = [:]
    var count = 0

    mutating func replaced(_ cid: String) { add(cid, -1) }
    mutating func created(_ cid: String) { add(cid, 1) }

    private mutating func add(_ cid: String, _ change: Int) {
        let total = net[cid, default: 0] + change
        net[cid] = total == 0 ? nil : total
    }
}

/// The walk behind `updating`, over the radix nodes beneath a dictionary.
enum UpdateWalk<H: RadixHeader> {
    typealias N = H.NodeType
    typealias V = N.ValueType
    typealias Decide = (String, V?) throws -> KeyChange<V>

    /// A key on its way down, and its change once its value has been read.
    struct Entry {
        let key: String
        let chars: [Character]
        var change: KeyChange<V>?

        init(key: String) {
            self.key = key
            self.chars = Array(key)
        }
    }

    enum Outcome {
        case same
        case header(H)
        case gone
    }

    enum NodeOutcome {
        case same
        case node(N)
        case gone
    }

    /// Entries by their character at `offset`; every entry has one there.
    static func grouped(_ entries: [Entry], at offset: Int) -> [Character: [Entry]] {
        var groups: [Character: [Entry]] = [:]
        for entry in entries { groups[entry.chars[offset], default: []].append(entry) }
        return groups
    }

    /// How many characters of `prefix` the key matches from `offset`.
    static func matched(_ chars: [Character], from offset: Int, _ prefix: [Character]) -> Int {
        var length = 0
        while length < prefix.count, offset + length < chars.count, chars[offset + length] == prefix[length] {
            length += 1
        }
        return length
    }

    static func loaded(_ header: H, fetcher: Fetcher) async throws -> N {
        guard header.encryptionInfo == nil else { throw TransformErrors.transformFailed("updating an encrypted node") }
        if let node = header.node { return node }
        return try await header.fetchAndDecodeNode(fetcher: fetcher)
    }

    /// The change for a key that holds no value: kept or inserted.
    static func decideAbsent(_ entry: Entry, _ change: Decide, _ ledger: inout UpdateLedger) throws -> KeyChange<V> {
        if let decided = entry.change { return decided }
        let decided = try change(entry.key, nil)
        switch decided {
        case .keep: break
        case .insert: ledger.count += 1
        case .update, .delete: throw ProofErrors.invalidProofType("deletion/mutation proof on non-existent key '\(entry.key)'")
        }
        return decided
    }

    /// The inserts among entries whose keys hold no value.
    static func absent(_ entries: [Entry], _ change: Decide, _ ledger: inout UpdateLedger) throws -> [Entry] {
        var inserts: [Entry] = []
        for entry in entries {
            var entry = entry
            entry.change = try decideAbsent(entry, change, &ledger)
            if case .insert = entry.change { inserts.append(entry) }
        }
        return inserts
    }

    /// `entries` applied beneath `header`, whose node begins at `offset`.
    static func update(
        _ header: H, _ entries: [Entry], offset: Int, fetcher: Fetcher,
        _ change: Decide, _ ledger: inout UpdateLedger
    ) async throws -> Outcome {
        let node = try await loaded(header, fetcher: fetcher)
        switch try await update(node, entries, offset: offset, fetcher: fetcher, change, &ledger) {
        case .same:
            return .same
        case .gone:
            ledger.replaced(header.rawCID)
            return .gone
        case .node(let updated):
            ledger.replaced(header.rawCID)
            return .header(try hashed(updated, &ledger))
        }
    }

    static func hashed(_ node: N, _ ledger: inout UpdateLedger) throws -> H {
        let header = try H(node: node)
        ledger.created(header.rawCID)
        return header
    }

    static func update(
        _ node: N, _ entries: [Entry], offset: Int, fetcher: Fetcher,
        _ change: Decide, _ ledger: inout UpdateLedger
    ) async throws -> NodeOutcome {
        let prefix = Array(node.prefix)
        let end = offset + prefix.count
        var exact: Entry?
        var beneath: [Entry] = []
        var diverging: [Entry] = []
        var split = Int.max
        for entry in entries {
            let length = matched(entry.chars, from: offset, prefix)
            if length < prefix.count {
                // The key leaves this node's prefix: it holds no value.
                var entry = entry
                entry.change = try decideAbsent(entry, change, &ledger)
                guard case .insert = entry.change else { continue }
                diverging.append(entry)
                split = min(split, length)
            } else if entry.chars.count == end {
                exact = entry
            } else {
                beneath.append(entry)
            }
        }

        if !diverging.isEmpty {
            // An insert leaves the prefix: the node splits where the first
            // one does, its own part beneath the split as a child.
            let head = String(prefix[..<split])
            let tail = N(prefix: String(prefix[split...]), value: node.value, children: node.children)
            var value: V?
            var below: [Entry] = []
            for entry in diverging + (exact.map { [$0] } ?? []) + beneath {
                if entry.chars.count == offset + split, case .insert(let inserted)? = entry.change {
                    value = inserted
                } else {
                    below.append(entry)
                }
            }
            var children: [Character: H] = [:]
            let tailChar = prefix[split]
            for (char, group) in grouped(below, at: offset + split) {
                if char == tailChar {
                    switch try await update(tail, group, offset: offset + split, fetcher: fetcher, change, &ledger) {
                    case .same: children[char] = try hashed(tail, &ledger)
                    case .node(let updated): children[char] = try hashed(updated, &ledger)
                    case .gone: break
                    }
                } else {
                    children[char] = try build(group, offset: offset + split, &ledger)
                }
            }
            if children[tailChar] == nil, !below.contains(where: { $0.chars[offset + split] == tailChar }) {
                children[tailChar] = try hashed(tail, &ledger)
            }
            return try await normalized(prefix: head, value: value, children: children, fetcher: fetcher, &ledger)
        }

        var value = node.value
        var changed = false
        if let exact {
            let decided = try exact.change ?? change(exact.key, value)
            switch decided {
            case .keep:
                break
            case .insert(let inserted):
                guard value == nil else { throw ProofErrors.invalidProofType("insertion proof on existing value at '\(exact.key)'") }
                value = inserted
                ledger.count += 1
                changed = true
            case .update(let updated):
                guard value != nil else { throw ProofErrors.invalidProofType("deletion/mutation proof on non-existent key '\(exact.key)'") }
                value = updated
                changed = true
            case .delete:
                guard value != nil else { throw ProofErrors.invalidProofType("deletion/mutation proof on non-existent key '\(exact.key)'") }
                value = nil
                ledger.count -= 1
                changed = true
            }
        }
        var children = node.children
        for (char, group) in grouped(beneath, at: end) {
            if let child = children[char] {
                switch try await update(child, group, offset: end, fetcher: fetcher, change, &ledger) {
                case .same: continue
                case .header(let updated): children[char] = updated
                case .gone: children[char] = nil
                }
            } else {
                let inserts = try absent(group, change, &ledger)
                if inserts.isEmpty { continue }
                children[char] = try build(inserts, offset: end, &ledger)
            }
            changed = true
        }
        guard changed else { return .same }
        return try await normalized(prefix: node.prefix, value: value, children: children, fetcher: fetcher, &ledger)
    }

    /// The node a prefix, value and children make: none when it holds
    /// nothing, merged with its child when it holds no value and one child.
    static func normalized(
        prefix: String, value: V?, children: [Character: H], fetcher: Fetcher, _ ledger: inout UpdateLedger
    ) async throws -> NodeOutcome {
        if value != nil || children.count > 1 {
            return .node(N(prefix: prefix, value: value, children: children))
        }
        guard let only = children.first?.value else { return .gone }
        let child = try await loaded(only, fetcher: fetcher)
        ledger.replaced(only.rawCID)
        return .node(N(prefix: prefix + child.prefix, value: child.value, children: child.children))
    }

    /// A new subtree holding the inserts, whose keys share their character
    /// at `offset`.
    static func build(_ inserts: [Entry], offset: Int, _ ledger: inout UpdateLedger) throws -> H {
        let first = inserts[0].chars
        var end = first.count
        for entry in inserts.dropFirst() {
            end = offset + matched(entry.chars, from: offset, Array(first[offset..<end]))
        }
        var value: V?
        var below: [Entry] = []
        for entry in inserts {
            if entry.chars.count == end, case .insert(let inserted)? = entry.change {
                value = inserted
            } else {
                below.append(entry)
            }
        }
        var children: [Character: H] = [:]
        for (char, group) in grouped(below, at: end) {
            children[char] = try build(group, offset: end, &ledger)
        }
        return try hashed(N(prefix: String(first[offset..<end]), value: value, children: children), &ledger)
    }
}
