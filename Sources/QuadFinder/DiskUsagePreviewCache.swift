import Foundation

struct DiskUsagePreviewKey: Codable, Equatable, Hashable, Sendable {
    let volume: String
    let root: String
    let identity: DiskUsageObject

    init?(_ scope: DiskUsageScope) {
        guard let uuid = scope.uuid else { return nil }
        volume = uuid
        root = scope.root.path
        identity = scope.rootObject
    }
}

struct DiskUsagePreview: Codable, Equatable, Sendable {
    let identity: DiskUsageObject
    let measuredAt: Date
    let size: DiskUsageSize
    /// Whether clone-shared data was counted once; nil for caches written before the option existed.
    var countsClonesOnce: Bool? = nil
}

@MainActor
final class DiskUsagePreviewCache {
    typealias Rows = [String: DiskUsagePreview]
    typealias Snapshots = [DiskUsagePreviewKey: Rows]

    static let shared = DiskUsagePreviewCache(
        directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.quadfinder.app/DiskUsage", isDirectory: true)
    )

    private struct Archive: Codable {
        var version = 1
        var snapshots: Snapshots
    }

    private let file: URL?
    private let maximumFileBytes: Int
    private let availableCapacity: @Sendable (URL) -> Int64?
    private var pending: Task<Snapshots, Never>?

    init(directory: URL?, maximumFileBytes: Int = 8 * 1024 * 1024,
         availableCapacity: (@Sendable (URL) -> Int64?)? = nil) {
        file = directory?.appendingPathComponent("previous.json")
        self.maximumFileBytes = maximumFileBytes
        self.availableCapacity = availableCapacity ?? Self.freeBytes
    }

    func load(for keys: Set<DiskUsagePreviewKey>) async -> Snapshots {
        guard !keys.isEmpty else { return [:] }
        let snapshots = await snapshot().value
        return snapshots.filter { keys.contains($0.key) }
    }

    static func matching(_ entry: DiskUsageEntry, in snapshots: Snapshots) -> DiskUsagePreview? {
        guard let key = DiskUsagePreviewKey(entry.scope),
              let cached = snapshots[key]?[entry.url.path],
              cached.identity == (entry.isScope ? entry.scope.rootObject : entry.metadata?.object) else { return nil }
        return cached
    }

    func save(_ updates: Snapshots) {
        guard !updates.isEmpty else { return }
        let latest = snapshot()
        let file = file
        let maximum = maximumFileBytes
        let capacity = availableCapacity
        pending = Task.detached(priority: .utility) {
            let before = await latest.value
            var merged = before
            for (key, rows) in updates {
                let combined = (merged[key] ?? [:]).merging(rows) { previous, updated in
                    previous.measuredAt > updated.measuredAt ? previous : updated
                }
                merged[key] = Dictionary(uniqueKeysWithValues: combined.sorted { left, right in
                    if (left.key == key.root) != (right.key == key.root) { return left.key == key.root }
                    if left.value.measuredAt != right.value.measuredAt { return left.value.measuredAt > right.value.measuredAt }
                    if (rows[left.key] != nil) != (rows[right.key] != nil) { return rows[left.key] != nil }
                    return left.key < right.key
                }.prefix(2048).map { ($0.key, $0.value) })
            }
            guard let file, let data = Self.encodedWithinLimit(&merged, maximum: maximum) else { return merged }
            let directory = file.deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                guard let free = capacity(directory), free >= 64 * 1024 * 1024 + Int64(data.count) else { return merged }
                try data.write(to: file, options: .atomic)
            } catch {
                // The previous archive remains usable if this write fails.
            }
            return merged
        }
    }

    private func snapshot() -> Task<Snapshots, Never> {
        if let pending { return pending }
        let file = file
        let maximum = maximumFileBytes
        let read = Task.detached(priority: .utility) { () -> Snapshots in
            guard let file, let handle = try? FileHandle(forReadingFrom: file) else { return [:] }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: maximum + 1), data.count <= maximum,
                  let archive = try? JSONDecoder().decode(Archive.self, from: data), archive.version == 1 else { return [:] }
            return archive.snapshots
        }
        pending = read
        return read
    }

    nonisolated private static func encodedWithinLimit(_ snapshots: inout Snapshots, maximum: Int) -> Data? {
        let encoder = JSONEncoder()
        let oldestFirst = snapshots.keys.sorted { first, second in
            newestDate(snapshots[first]) < newestDate(snapshots[second])
        }
        for key in oldestFirst {
            guard let encoded = try? encoder.encode(Archive(snapshots: snapshots)) else { return nil }
            if encoded.count <= maximum { return encoded }
            snapshots[key] = nil
        }
        guard let encoded = try? encoder.encode(Archive(snapshots: snapshots)), encoded.count <= maximum else { return nil }
        return encoded
    }

    nonisolated private static func newestDate(_ rows: Rows?) -> Date {
        rows?.values.map(\.measuredAt).max() ?? .distantPast
    }

    nonisolated private static func freeBytes(_ url: URL) -> Int64? {
        guard let available = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        else { return nil }
        return Int64(available)
    }
}
