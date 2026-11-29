import ArrayTrie

public extension Node {
    func resolveRecursive(fetcher: Fetcher) async throws -> Self {
        let newProperties = try await withThrowingTaskGroup(of: (PathSegment, any Header).self) { group in
            for property in properties() {
                group.addTask {
                    guard let address = get(property: property) else { throw ResolutionErrors.typeError("missing property during resolution") }
                    if let volume = address as? any Volume {
                        return (property, try await volume.resolveRecursive(fetcher: fetcher))
                    }
                    let resolved = try await address.resolveRecursive(fetcher: fetcher)
                    return (property, resolved)
                }
            }
            var result = [PathSegment: any Header]()
            for try await (key, value) in group {
                result[key] = value
            }
            return result
        }
        return set(properties: newProperties)
    }

    /// Resolves the properties `paths` names: a property on no path keeps
    /// its address, and is given no task. Several properties to resolve
    /// resolve concurrently.
    func resolve(paths: ArrayTrie<ResolutionStrategy>, fetcher: Fetcher) async throws -> Self {
        var properties = [PathSegment: any Header]()
        var resolutions: [(PathSegment, @Sendable () async throws -> any Header)] = []
        for property in self.properties() {
            guard let address = get(property: property) else { continue }
            properties[property] = address
            if let resolution = Self.resolution(of: address, at: property, paths: paths, fetcher: fetcher) {
                resolutions.append((property, resolution))
            }
        }
        if resolutions.isEmpty { return self }
        if resolutions.count == 1, let (property, resolution) = resolutions.first {
            properties[property] = try await resolution()
            return set(properties: properties)
        }
        try await withThrowingTaskGroup(of: (PathSegment, any Header).self) { group in
            for (property, resolution) in resolutions {
                group.addTask { (property, try await resolution()) }
            }
            for try await (property, resolved) in group {
                properties[property] = resolved
            }
        }
        return set(properties: properties)
    }

    /// How `paths` resolves `address` at `property`, or nil when it leaves it.
    private static func resolution(
        of address: any Header, at property: PathSegment, paths: ArrayTrie<ResolutionStrategy>, fetcher: Fetcher
    ) -> (@Sendable () async throws -> any Header)? {
        if paths.get([property]) == .recursive {
            return {
                if let volume = address as? any Volume { return try await volume.resolveRecursive(fetcher: fetcher) }
                return try await address.resolveRecursive(fetcher: fetcher)
            }
        }
        guard let nextPaths = paths.traverse([property]) else { return nil }
        if !nextPaths.isEmpty {
            return {
                if let volume = address as? any Volume { return try await volume.resolve(paths: nextPaths, fetcher: fetcher) }
                return try await address.resolve(paths: nextPaths, fetcher: fetcher)
            }
        }
        guard paths.get([property]) == .targeted else { return nil }
        return {
            if let volume = address as? any Volume { return try await volume.resolve(fetcher: fetcher) }
            return try await address.resolve(fetcher: fetcher)
        }
    }
}
