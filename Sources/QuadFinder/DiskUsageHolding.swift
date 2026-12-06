import Darwin
import Foundation

struct DiskUsageHeldItem: Identifiable, Sendable {
    enum Status: Sendable {
        case held, needsReview
    }

    let id: URL
    let original: URL?
    let name: String
    let size: DiskUsageSize?
    let status: Status
}

enum DiskUsageHoldAction: Sendable {
    case restore, trash
}

struct DiskUsageHoldBatch: Sendable {
    var changed: [URL] = []
    var failures: [String] = []
}

struct DiskUsageHolding: Sendable {
    // Write the intended operation before touching the payload. Reopening compares the record with both paths.
    private enum Phase: String, Codable { case hold, restore, trash, completed }

    private struct Record: Codable {
        let volume: String
        let relativePath: String
        let originalParent: DiskUsageObject
        let item: DiskUsageObject
        let size: DiskUsageSize?
        var phase: Phase
    }

    let scope: DiskUsageScope
    private let trashItem: @Sendable (URL) throws -> HistoryStep
    private var fileManager: FileManager { .default }

    init(scope: DiskUsageScope, trashItem: @escaping @Sendable (URL) throws -> HistoryStep = DiskUsageHolding.systemTrash) {
        self.scope = scope
        self.trashItem = trashItem
    }

    static func systemTrash(_ url: URL) throws -> HistoryStep {
        let outcome = try FinderActionService().moveToTrashRecording([url])
        guard let step = outcome.historySteps.first else { throw DiskUsageError.noTrash }
        return step
    }

    func items() throws -> [DiskUsageHeldItem] {
        guard let base = scope.holdingDirectory,
              try DiskUsageMetadata.existing(base) != nil else { return [] }
        try validateDirectory(base)
        return try fileManager.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
            .compactMap { directory in
                do { return try reconcile(directory) }
                catch {
                    return DiskUsageHeldItem(id: directory, original: nil, name: directory.lastPathComponent,
                                             size: nil, status: .needsReview)
                }
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func hold(_ entry: DiskUsageEntry, size: DiskUsageSize?) throws {
        guard let base = scope.holdingDirectory, let uuid = scope.uuid else { throw DiskUsageError.holdingUnavailable }
        try verify(entry)
        try createBase(base)
        let originalParent = entry.url.deletingLastPathComponent()
        let parent = try DiskUsageMetadata.read(originalParent)
        guard let item = entry.metadata?.object, scope.contains(entry.url) else { throw DiskUsageError.changed }
        let scopePrefix = scope.root.path == "/" ? "/" : scope.root.path + "/"
        guard entry.url.path.hasPrefix(scopePrefix) else { throw DiskUsageError.changed }
        let measuredSize = if size == nil, entry.metadata?.isDirectory == true {
            try DiskUsageInventory.scan(scope: scope, directory: entry.url)[entry.url]
        } else {
            size
        }
        let directory = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        let record = Record(volume: uuid, relativePath: String(entry.url.path.dropFirst(scopePrefix.count)),
                            originalParent: parent.object, item: item, size: measuredSize, phase: .hold)
        let payload = payloadURL(in: directory, original: entry.url)
        do {
            try save(record, in: directory)
            try move(entry.url, to: payload, item: item, sourceParent: parent.object)
        } catch {
            if (try? DiskUsageMetadata.read(entry.url).object) == item,
               (try? DiskUsageMetadata.existing(payload)) == nil {
                try? cleanEmptyRecord(directory, payload: payload)
            }
            throw error
        }
    }

    func sendToTrash(_ entry: DiskUsageEntry) throws -> HistoryStep {
        try verify(entry)
        return try trashItem(entry.url)
    }

    func resolve(_ items: [DiskUsageHeldItem], action: DiskUsageHoldAction) -> DiskUsageHoldBatch {
        let ordered = action == .restore
            ? items.sorted { ($0.original?.pathComponents.count ?? 0) < ($1.original?.pathComponents.count ?? 0) }
            : items
        var result = DiskUsageHoldBatch()
        for item in ordered {
            do {
                let original = try resolve(item, action: action)
                result.changed.append(original.deletingLastPathComponent())
            } catch {
                result.failures.append("\(item.name): \(error.localizedDescription)")
            }
        }
        return result
    }

    private func resolve(_ item: DiskUsageHeldItem, action: DiskUsageHoldAction) throws -> URL {
        try scope.verify()
        guard item.status == .held else { throw DiskUsageError.unverified }
        let directory = item.id
        var record = try load(from: directory)
        let original = try originalURL(for: record)
        let payload = payloadURL(in: directory, original: original)
        try verifyObject(payload, expected: record.item)
        switch action {
        case .restore:
            let parent = original.deletingLastPathComponent()
            guard (try? DiskUsageMetadata.read(parent).object) == record.originalParent else {
                throw DiskUsageError.originalUnavailable
            }
            record.phase = .restore
            try save(record, in: directory)
            try move(payload, to: original, item: record.item, targetParent: record.originalParent)
        case .trash:
            record.phase = .trash
            try save(record, in: directory)
            try verifyObject(payload, expected: record.item)
            _ = try trashItem(payload)
        }
        record.phase = .completed
        try save(record, in: directory)
        try cleanEmptyRecord(directory, payload: payload)
        return original
    }

    private func reconcile(_ directory: URL) throws -> DiskUsageHeldItem? {
        let record = try load(from: directory)
        let original = try originalURL(for: record)
        let payload = payloadURL(in: directory, original: original)
        let currentPayload = try DiskUsageMetadata.existing(payload)
        if currentPayload?.device == scope.device, currentPayload?.object == record.item,
           record.phase != .completed {
            return DiskUsageHeldItem(id: directory, original: original, name: original.lastPathComponent,
                                     size: record.size, status: .held)
        }
        if currentPayload == nil {
            let currentOriginal = try? DiskUsageMetadata.read(original)
            if record.phase == .completed ||
                (record.phase != .trash && currentOriginal?.device == scope.device && currentOriginal?.object == record.item) {
                return nil
            }
        }
        return DiskUsageHeldItem(id: directory, original: original, name: original.lastPathComponent,
                                 size: record.size, status: .needsReview)
    }

    private func verify(_ entry: DiskUsageEntry) throws {
        try scope.verify()
        guard entry.canMove, scope.moveAllowed(at: entry.url), let expected = entry.metadata?.object else {
            throw DiskUsageError.protectedItem
        }
        let realParent = entry.url.deletingLastPathComponent().resolvingSymlinksInPath()
        guard DiskUsageScope.contains(scope.root.resolvingSymlinksInPath(), realParent),
              scope.acceptsDirectory(realParent, info: try DiskUsageMetadata.read(realParent)) else {
            throw DiskUsageError.changed
        }
        try verifyObject(entry.url, expected: expected)
    }

    private func verifyObject(_ url: URL, expected: DiskUsageObject) throws {
        let info = try DiskUsageMetadata.read(url)
        guard info.device == scope.device, info.object == expected, !info.isProtected,
              !info.isDirectory || scope.acceptsDirectory(url, info: info) else {
            throw DiskUsageError.changed
        }
    }

    private func createBase(_ base: URL) throws {
        let root = scope.root.resolvingSymlinksInPath()
        var ancestor = base.deletingLastPathComponent()
        while try DiskUsageMetadata.existing(ancestor) == nil {
            ancestor = ancestor.deletingLastPathComponent()
        }
        guard DiskUsageScope.contains(root, ancestor.resolvingSymlinksInPath()),
              scope.acceptsDirectory(ancestor, info: try DiskUsageMetadata.read(ancestor)) else {
            throw DiskUsageError.holdingUnavailable
        }
        try fileManager.createDirectory(at: base, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try validateDirectory(base)
    }

    private func validateDirectory(_ directory: URL) throws {
        try scope.verify()
        let info = try DiskUsageMetadata.read(directory)
        guard scope.acceptsDirectory(directory, info: info), info.info.st_uid == getuid(),
              DiskUsageScope.contains(scope.root.resolvingSymlinksInPath(), directory.resolvingSymlinksInPath()) else {
            throw DiskUsageError.holdingUnavailable
        }
    }

    private func originalURL(for record: Record) throws -> URL {
        let components = record.relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard record.volume == scope.uuid, !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw DiskUsageError.unverified }
        let original = components.reduce(scope.root) { $0.appendingPathComponent(String($1)) }
        guard scope.moveAllowed(at: original) else { throw DiskUsageError.unverified }
        return original
    }

    private func payloadURL(in directory: URL, original: URL) -> URL {
        directory.appendingPathComponent("item", isDirectory: true).appendingPathComponent(original.lastPathComponent)
    }

    private func recordURL(in directory: URL) -> URL { directory.appendingPathComponent("record.json") }

    private func save(_ record: Record, in directory: URL) throws {
        try validateDirectory(directory)
        let container = directory.appendingPathComponent("item", isDirectory: true)
        try fileManager.createDirectory(at: container, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try validateDirectory(container)
        try JSONEncoder().encode(record).write(to: recordURL(in: directory), options: .atomic)
        let handle = try FileHandle(forWritingTo: recordURL(in: directory))
        defer { try? handle.close() }
        try handle.synchronize()
    }

    private func load(from directory: URL) throws -> Record {
        try validateDirectory(directory)
        let url = recordURL(in: directory)
        let info = try DiskUsageMetadata.read(url)
        guard info.isRegular, info.device == scope.device, info.info.st_size < 65_536 else {
            throw DiskUsageError.unverified
        }
        let container = directory.appendingPathComponent("item", isDirectory: true)
        if try DiskUsageMetadata.existing(container) != nil { try validateDirectory(container) }
        return try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
    }

    private func cleanEmptyRecord(_ directory: URL, payload: URL) throws {
        try validateDirectory(directory)
        guard try DiskUsageMetadata.existing(payload) == nil else { throw DiskUsageError.unverified }
        let container = payload.deletingLastPathComponent()
        if try DiskUsageMetadata.existing(container) != nil {
            try removeEmptyDirectory(container)
        }
        let record = recordURL(in: directory)
        let removed = record.withUnsafeFileSystemRepresentation { path in path.map { unlink($0) } ?? -1 }
        guard removed == 0 || errno == ENOENT else { throw DiskUsageError.posix(errno, at: record) }
        try removeEmptyDirectory(directory)
    }

    private func removeEmptyDirectory(_ url: URL) throws {
        let result = url.withUnsafeFileSystemRepresentation { path in path.map { rmdir($0) } ?? -1 }
        guard result == 0 else { throw DiskUsageError.posix(errno, at: url) }
    }

    private func move(_ source: URL, to target: URL, item: DiskUsageObject,
                      sourceParent: DiskUsageObject? = nil, targetParent: DiskUsageObject? = nil) throws {
        func openDirectory(_ url: URL, expected: DiskUsageObject?) throws -> Int32 {
            let real = url.resolvingSymlinksInPath()
            guard DiskUsageScope.contains(scope.root.resolvingSymlinksInPath(), real),
                  DiskUsageScope.mountRoot(for: real) == scope.mountPath else { throw DiskUsageError.changed }
            let descriptor = url.withUnsafeFileSystemRepresentation { path in
                path.map { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
            }
            guard descriptor >= 0 else { throw DiskUsageError.posix(errno, at: url) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_dev == scope.device,
                  expected.map({ $0 == DiskUsageObject(info) }) ?? true else {
                close(descriptor)
                throw DiskUsageError.changed
            }
            return descriptor
        }

        let from = try openDirectory(source.deletingLastPathComponent(), expected: sourceParent)
        defer { close(from) }
        let to = try openDirectory(target.deletingLastPathComponent(), expected: targetParent)
        defer { close(to) }
        var current = stat()
        guard fstatat(from, source.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_dev == scope.device, DiskUsageObject(current) == item else {
            throw DiskUsageError.changed
        }
        guard renameatx_np(from, source.lastPathComponent, to, target.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            throw DiskUsageError.posix(errno, at: target)
        }
    }
}
