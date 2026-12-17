import Darwin
import Foundation

struct DiskUsageObject: Codable, Hashable, Sendable {
    let inode: UInt64
    let birthSecond: Int
    let birthNanosecond: Int
    let kind: UInt16

    init(_ info: stat) {
        inode = info.st_ino
        birthSecond = info.st_birthtimespec.tv_sec
        birthNanosecond = info.st_birthtimespec.tv_nsec
        kind = info.st_mode & UInt16(S_IFMT)
    }
}

struct DiskUsageMetadata: Sendable {
    let info: stat
    var object: DiskUsageObject { DiskUsageObject(info) }
    var device: Int32 { info.st_dev }
    var isDirectory: Bool { object.kind == UInt16(S_IFDIR) }
    var isRegular: Bool { object.kind == UInt16(S_IFREG) }
    var isSymbolicLink: Bool { object.kind == UInt16(S_IFLNK) }
    var isProtected: Bool { info.st_flags & UInt32(SF_RESTRICTED | UF_IMMUTABLE | SF_IMMUTABLE) != 0 }

    static func read(_ url: URL) throws -> Self {
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path in
            path.map { lstat($0, &info) } ?? -1
        }
        guard result == 0 else { throw DiskUsageError.posix(errno, at: url) }
        return Self(info: info)
    }

    static func existing(_ url: URL) throws -> Self? {
        do { return try read(url) }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return nil
        }
    }
}

enum DiskUsageError: LocalizedError {
    case unavailable, changed, protectedItem, holdingUnavailable, originalUnavailable, unverified, noTrash

    var errorDescription: String? {
        switch self {
        case .unavailable: L10n.tr("デバイスにアクセスできません")
        case .changed: L10n.tr("項目またはデバイスが変更されました。再集計してください。")
        case .protectedItem: L10n.tr("この項目は表示専用です")
        case .holdingUnavailable: L10n.tr("このデバイスに保留フォルダを作成できません")
        case .originalUnavailable: L10n.tr("元のフォルダを確認できません")
        case .unverified: L10n.tr("移動結果を確認できません")
        case .noTrash: L10n.tr("ゴミ箱に移動できません")
        }
    }

    static func posix(_ code: Int32, at url: URL) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSURLErrorKey: url])
    }
}

struct DiskUsageScope: Identifiable, Sendable {
    let root: URL
    let name: String
    let device: Int32
    let mountPath: String
    let rootObject: DiskUsageObject
    let uuid: String?
    let readOnly: Bool
    let holdingDirectory: URL?

    var id: URL { root }

    init(root: URL, name: String, readOnly: Bool = false, holdingDirectory: URL? = nil) throws {
        let metadata = try DiskUsageMetadata.read(root)
        let values = try root.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIsReadOnlyKey, .volumeIsLocalKey])
        guard metadata.isDirectory, let mountPath = Self.mountRoot(for: root) else {
            throw DiskUsageError.unavailable
        }
        self.root = root
        self.name = name
        self.device = metadata.device
        self.mountPath = mountPath
        self.rootObject = metadata.object
        self.uuid = values.volumeUUIDString
        self.readOnly = readOnly || values.volumeIsReadOnly == true
        self.holdingDirectory = self.readOnly || uuid == nil || values.volumeIsLocal != true ? nil : holdingDirectory
    }

    func verify() throws {
        let current = try DiskUsageMetadata.read(root)
        guard current.object == rootObject, acceptsDirectory(root, info: current) else {
            throw DiskUsageError.changed
        }
        if let uuid {
            let fresh = URL(fileURLWithPath: root.path, isDirectory: true)
            guard try fresh.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString == uuid else {
                throw DiskUsageError.changed
            }
        }
    }

    static func mountRoot(for url: URL) -> String? {
        var volume = statfs()
        let result = url.withUnsafeFileSystemRepresentation { path in
            path.map { statfs($0, &volume) } ?? -1
        }
        guard result == 0 else { return nil }
        return withUnsafeBytes(of: &volume.f_mntonname) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    func acceptsDirectory(_ url: URL, info: DiskUsageMetadata) -> Bool {
        // APFS System and Data paths can share a device number through firmlinks.
        info.isDirectory && info.device == device && Self.mountRoot(for: url) == mountPath
    }

    func contains(_ url: URL) -> Bool {
        Self.contains(root, url)
    }

    /// The real location of `url` when it lies inside this scope after following links.
    /// realpath(3) keeps firmlinked spellings such as /System/Volumes/Data/Users, which
    /// Foundation's resolvingSymlinksInPath rewrites to /Users (outside the Data scope).
    func realLocation(of url: URL) -> URL? {
        func real(_ url: URL) -> URL? {
            url.withUnsafeFileSystemRepresentation { path in
                guard let path, let resolved = realpath(path, nil) else { return nil }
                defer { free(resolved) }
                return URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: true, relativeTo: nil)
            }
        }
        guard let root = real(root), let location = real(url), Self.contains(root, location) else { return nil }
        return location
    }

    static func contains(_ directory: URL, _ url: URL) -> Bool {
        let parent = directory.standardizedFileURL.path
        let child = url.standardizedFileURL.path
        return parent == child || child.hasPrefix(parent == "/" ? "/" : parent + "/")
    }

    func isManagedLocation(_ url: URL) -> Bool {
        if let holdingDirectory, Self.contains(holdingDirectory, url) { return true }
        let path = url.standardizedFileURL.pathComponents
        return path.contains(".Trash") || path.contains(".Trashes")
    }

    func moveAllowed(at url: URL) -> Bool {
        guard !readOnly, url != root, contains(url), !isManagedLocation(url) else { return false }
        return holdingDirectory.map { !Self.contains(url, $0) } ?? true
    }
}

struct DiskUsageTarget: Sendable {
    let name: String
    let deviceURL: URL
    let scopes: [DiskUsageScope]
    let reportsMissingDataScope: Bool

    var id: String {
        guard let scope = scopes.first else { return deviceURL.path }
        return scope.uuid ?? "\(scope.device):\(scope.root.path)"
    }

    var capacityURL: URL { scopes.last?.root ?? deviceURL }

    init(device: SidebarLocation) throws {
        name = device.name
        deviceURL = device.url.standardizedFileURL
        let storageName = ".QuadFinder-Holding-\(getuid())"
        if deviceURL.path == "/" {
            let system = try DiskUsageScope(root: deviceURL, name: L10n.tr("システム領域"), readOnly: true)
            let dataURL = URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true)
            let dataMount = DiskUsageScope.mountRoot(for: dataURL)
            let userSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("QuadFinder", isDirectory: true)
                .appendingPathComponent("DiskUsageHolding", isDirectory: true)
            let support = userSupport.map { url in
                DiskUsageScope.contains(dataURL, url) ? url : dataURL.appendingPathComponent(String(url.path.dropFirst()))
            }
            if dataMount == dataURL.path,
               let data = try? DiskUsageScope(root: dataURL, name: L10n.tr("データ領域"), holdingDirectory: support),
               data.mountPath != system.mountPath {
                scopes = [system, data]
                reportsMissingDataScope = false
            } else {
                scopes = [system]
                reportsMissingDataScope = true
            }
        } else {
            scopes = [try DiskUsageScope(root: deviceURL, name: device.name,
                                         holdingDirectory: deviceURL.appendingPathComponent(storageName, isDirectory: true))]
            reportsMissingDataScope = false
        }
    }
}

struct DiskUsageSize: Equatable, Codable, Sendable {
    var allocated: Int64 = 0
    var logical: Int64 = 0
    var measured = 0
    var errors = 0

    static func += (left: inout Self, right: Self) {
        left.allocated += right.allocated
        left.logical += right.logical
        left.measured += right.measured
        left.errors += right.errors
    }

    /// Measures one file. With `clones`, an APFS clone whose clone group was already counted adds
    /// only its private (unshared) blocks, so data shared by clones is counted once per scan.
    static func regularFile(_ url: URL, clones: inout Set<UInt64>?) -> Self {
        // Request the data length and allocation for all forks, and the clone details, in one call.
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
        let fields = UInt32(ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH)
        attributes.fileattr = fields
        // With FSOPT_ATTR_CMN_EXTENDED the fork word selects ATTR_CMNEXT_PRIVATESIZE, _CLONEID, _CLONE_REFCNT.
        let cloneFields: UInt32 = 0x08 | 0x100 | 0x1000
        let options = UInt32(FSOPT_NOFOLLOW)
        let wantsClones = clones != nil
        if wantsClones { attributes.forkattr = cloneFields }
        // Darwin packs a length, the returned attribute bitmap, the two 64-bit sizes, then the clone
        // values in bit order: private size (64-bit), clone id (64-bit), clone reference count (32-bit).
        var buffer = (UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        let measured = url.withUnsafeFileSystemRepresentation { path -> (Self, clone: (UInt64, Int64)?)? in
            guard let path else { return nil }
            return withUnsafeMutableBytes(of: &buffer) { bytes in
                let expected = wantsClones ? 60 : 40
                guard getattrlist(path, &attributes, bytes.baseAddress, bytes.count,
                                  options | (wantsClones ? 0x20 : 0)) == 0,
                      bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self) >= UInt32(40),
                      bytes.loadUnaligned(fromByteOffset: 16, as: UInt32.self) & fields == fields else { return nil }
                let allocated = bytes.loadUnaligned(fromByteOffset: 24, as: Int64.self)
                let logical = bytes.loadUnaligned(fromByteOffset: 32, as: Int64.self)
                guard allocated >= 0, logical >= 0 else { return nil }
                var clone: (UInt64, Int64)?
                if wantsClones, bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self) >= UInt32(expected),
                   bytes.loadUnaligned(fromByteOffset: 20, as: UInt32.self) & cloneFields == cloneFields {
                    let privateSize = bytes.loadUnaligned(fromByteOffset: 40, as: Int64.self)
                    let cloneID = bytes.loadUnaligned(fromByteOffset: 48, as: UInt64.self)
                    let references = bytes.loadUnaligned(fromByteOffset: 56, as: UInt32.self)
                    if references > 1, privateSize >= 0, privateSize < allocated { clone = (cloneID, privateSize) }
                }
                return (Self(allocated: allocated, logical: logical, measured: 1), clone)
            }
        }
        if let (measuredSize, clone) = measured {
            var size = measuredSize
            if let (cloneID, privateSize) = clone, clones?.insert(cloneID).inserted == false {
                size.allocated = privateSize
            }
            return size
        }
        guard let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]) else {
            return Self(errors: 1)
        }
        return Self(allocated: Int64(values.totalFileAllocatedSize ?? 0), logical: Int64(values.fileSize ?? 0),
                    measured: values.totalFileAllocatedSize == nil ? 0 : 1,
                    errors: values.totalFileAllocatedSize == nil || values.fileSize == nil ? 1 : 0)
    }

    static func regularFile(_ url: URL) -> Self {
        var clones: Set<UInt64>?
        return regularFile(url, clones: &clones)
    }
}

struct DiskUsageEntry: Identifiable, Sendable {
    enum Note: String, Sendable {
        case unreadable = "読み取り不可"
        case separateMount = "別のマウント先"
        case symbolicLink = "シンボリックリンク"
        case excluded = "集計対象外"
        case readOnly = "表示専用"

        var sizeLabel: String? {
            switch self {
            case .unreadable: L10n.tr("取得不可")
            case .symbolicLink: L10n.tr("リンク")
            case .readOnly: nil
            case .separateMount, .excluded: L10n.tr(rawValue)
            }
        }
    }

    let url: URL
    let name: String
    let scope: DiskUsageScope
    let metadata: DiskUsageMetadata?
    let size: DiskUsageSize?
    let opens: Bool
    let note: Note?
    let isScope: Bool

    var id: URL { url }
    var canMove: Bool {
        guard let metadata else { return false }
        return !isScope && scope.moveAllowed(at: url) && metadata.device == scope.device &&
            !metadata.isProtected && ((metadata.isDirectory && opens) || metadata.isRegular || metadata.isSymbolicLink)
    }

    static func scope(_ scope: DiskUsageScope, size: DiskUsageSize?) -> Self {
        Self(url: scope.root, name: scope.name, scope: scope, metadata: nil, size: size,
             opens: true, note: scope.readOnly ? .readOnly : nil, isScope: true)
    }
}

enum DiskUsageInventory {
    typealias Totals = [URL: DiskUsageSize]

    private static func children(of directory: URL) throws -> [URL] {
        // Foundation can spell a listed child's parent differently (for example /private/var).
        // Keep the selected scope's spelling without resolving the child or following a link.
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).map {
            directory.appendingPathComponent($0.lastPathComponent, isDirectory: $0.hasDirectoryPath)
        }
    }

    struct Progress: Sendable {
        let size: DiskUsageSize
        let isPartial: Bool
        let identity: DiskUsageObject?
    }

    private struct ScanFolder {
        let url: URL
        let parent: URL?
        let depth: Int
        let priority: Int
    }

    private struct ScanTotal {
        var parent: URL?
        var identity: DiskUsageObject?
        var size = DiskUsageSize()
        var deferred = 0
    }

    private static let systemFolders: Set<String> = [
        "System", "Library", "private", "usr", "bin", "sbin", "etc", "var", "dev", "Volumes", "cores"
    ]

    private static func scanPriority(_ name: String, depth: Int, inheriting priority: Int, hidden: Bool) -> Int {
        let outsideUsers = depth == 1 ? (name == "Users" ? 0 : 4) : priority & 4
        let system = (depth == 1 && systemFolders.contains(name)) ||
            (depth == 3 && outsideUsers == 0 && name == "Library")
        return outsideUsers | (system ? 2 : priority & 2) | (hidden || name.hasPrefix(".") ? 1 : priority & 1)
    }

    static func scan(scope: DiskUsageScope, directory: URL? = nil, reportInterval: Duration = .milliseconds(250),
                     inspecting: ((URL) -> Void)? = nil,
                     prioritized: ((_ accepts: (URL) -> Bool) -> URL?)? = nil,
                     measuredDirectories: (([URL: DiskUsageObject]) -> Void)? = nil,
                     countsClonesOnce: Bool = false,
                     progress: (([URL: Progress]) -> Void)? = nil) throws -> Totals {
        try scope.verify()
        // Clone groups already counted in this scan; nil counts every clone in full.
        var clones: Set<UInt64>? = countsClonesOnce ? [] : nil
        var results: [URL: ScanTotal] = [:]
        // Folders measured ahead of their turn; the traversal reuses their totals when it gets there.
        var prescanned: Set<URL> = []
        var deferred: [[ScanFolder]] = Array(repeating: [], count: 8)
        var active: [(url: URL, total: ScanTotal)] = []
        var changes: [URL: Progress] = [:]
        var lastReport: ContinuousClock.Instant?

        func report(force: Bool = false) {
            guard let progress, !changes.isEmpty else { return }
            let now = ContinuousClock.now
            if !force, let lastReport, now - lastReport < reportInterval { return }
            var known = DiskUsageSize()
            for frame in active.reversed() {
                known += frame.total.size
                changes[frame.url] = Progress(size: known, isPartial: true, identity: frame.total.identity)
            }
            lastReport = now
            progress(changes)
            changes.removeAll(keepingCapacity: true)
        }

        func record(_ folder: URL, _ total: ScanTotal) {
            results[folder] = total
            if progress != nil {
                changes[folder] = Progress(size: total.size, isPartial: total.deferred > 0, identity: total.identity)
            }
        }

        func visit(_ folder: ScanFolder, identity: DiskUsageObject?) throws -> ScanTotal? {
            try Task.checkCancellation()
            inspecting?(folder.url)
            return try autoreleasepool {
                let children: [URL]
                do {
                    guard let mount = DiskUsageScope.mountRoot(for: folder.url) else { throw DiskUsageError.changed }
                    guard mount == scope.mountPath else { return nil }
                    children = try Self.children(of: folder.url)
                } catch {
                    let failed = ScanTotal(parent: folder.parent, size: DiskUsageSize(errors: 1))
                    record(folder.url, failed)
                    return failed
                }

                let frame = active.count
                active.append((folder.url, ScanTotal(parent: folder.parent, identity: identity)))
                defer { active.removeLast() }

                for url in children {
                    try Task.checkCancellation()
                    guard !scope.isManagedLocation(url) else { continue }
                    guard let info = try? DiskUsageMetadata.read(url) else {
                        active[frame].total.size.errors += 1
                        continue
                    }
                    guard info.device == scope.device else { continue }
                    if info.isDirectory {
                        try scanPrioritized()
                        let depth = folder.depth + 1
                        let priority = scanPriority(url.lastPathComponent, depth: depth, inheriting: folder.priority,
                                                    hidden: info.info.st_flags & UInt32(UF_HIDDEN) != 0)
                        let child = ScanFolder(url: url, parent: folder.url, depth: depth, priority: priority)
                        if priority > folder.priority {
                            deferred[priority].append(child)
                            active[frame].total.deferred += 1
                        } else {
                            let subtotal = prescanned.remove(url) != nil
                                ? results[url] : try visit(child, identity: info.object)
                            inspecting?(folder.url)
                            if let subtotal {
                                active[frame].total.size += subtotal.size
                                active[frame].total.deferred += subtotal.deferred
                                report()
                            }
                        }
                    } else if info.isRegular {
                        active[frame].total.size += .regularFile(url, clones: &clones)
                        let known = active[frame].total.size
                        if progress != nil, known.measured > 0, known.measured.isMultiple(of: 512) {
                            changes[folder.url] = Progress(size: known, isPartial: true, identity: identity)
                            report()
                        }
                    }
                }
                let total = active[frame].total
                record(folder.url, total)
                return total
            }
        }

        func relativeComponents(_ url: URL) -> ArraySlice<String> {
            url.standardizedFileURL.pathComponents.dropFirst(scope.root.standardizedFileURL.pathComponents.count)
        }
        func folder(_ url: URL, parent: URL?) -> ScanFolder {
            let relative = relativeComponents(url)
            let priority = relative.enumerated().reduce(0) { priority, component in
                scanPriority(component.element, depth: component.offset + 1, inheriting: priority, hidden: false)
            }
            return ScanFolder(url: url, parent: parent, depth: relative.count, priority: priority)
        }

        /// Measures a folder the user selected before the traversal reaches it. Only a full scan
        /// does this, and never for a folder already measured or one the traversal is inside.
        func scanPrioritized() throws {
            guard directory == nil, let prioritized, let requested = prioritized({ url in
                url.path != scope.root.path && scope.contains(url)
            }) else { return }
            // Spell the folder and its parent the way the traversal does, so its total is found again.
            var parent = scope.root
            let components = relativeComponents(requested)
            for component in components.dropLast() { parent = parent.appendingPathComponent(component, isDirectory: true) }
            guard let name = components.last else { return }
            let url = parent.appendingPathComponent(name, isDirectory: true)
            guard results[url] == nil, !scope.isManagedLocation(url),
                  !active.contains(where: { DiskUsageScope.contains(url, $0.url) }),
                  let info = try? DiskUsageMetadata.read(url), info.isDirectory, info.device == scope.device else { return }
            // The active stack nests the traversal's folders; measure this one on a stack of its own.
            let traversal = active
            active = []
            defer { active = traversal }
            if try visit(folder(url, parent: parent), identity: info.object) != nil { prescanned.insert(url) }
            report(force: true)
        }

        let root = directory ?? scope.root
        guard scope.contains(root) else { throw DiskUsageError.changed }
        let rootIdentity = root.path == scope.root.path ? scope.rootObject : (try? DiskUsageMetadata.read(root).object)
        _ = try visit(folder(root, parent: nil), identity: rootIdentity)
        report(force: true)

        for priority in deferred.indices {
            let folders = deferred[priority]
            deferred[priority].removeAll()
            for folder in folders {
                try Task.checkCancellation()
                try scanPrioritized()
                inspecting?(folder.url)
                let additional: ScanTotal
                if prescanned.remove(folder.url) != nil, let measured = results[folder.url] {
                    additional = measured
                } else if let info = try? DiskUsageMetadata.read(folder.url), info.isDirectory, info.device == scope.device {
                    additional = try visit(folder, identity: info.object) ?? ScanTotal()
                } else {
                    additional = ScanTotal(parent: folder.parent, size: DiskUsageSize(errors: 1))
                    record(folder.url, additional)
                }
                var parent = folder.parent
                while let ancestor = parent, var total = results[ancestor] {
                    total.size += additional.size
                    total.deferred += additional.deferred - 1
                    record(ancestor, total)
                    parent = total.parent
                }
                report()
            }
        }
        report(force: true)
        try scope.verify()
        measuredDirectories?(results.compactMapValues(\.identity))
        return results.mapValues(\.size)
    }

    static func updating(scope: DiskUsageScope, previous: Totals, changed: [URL],
                         inspecting: ((URL) -> Void)? = nil, countsClonesOnce: Bool = false) throws -> Totals {
        // shortcut: a refreshed folder starts with no counted clone groups, so a group that also has a
        // member outside it is counted in full there until the next full scan.
        func scan(scope: DiskUsageScope, directory: URL? = nil, inspecting: ((URL) -> Void)?) throws -> Totals {
            try Self.scan(scope: scope, directory: directory, inspecting: inspecting, countsClonesOnce: countsClonesOnce)
        }
        let original = previous.filter { scope.contains($0.key) }
        guard original[scope.root] != nil else { return try scan(scope: scope, inspecting: inspecting) }
        var current = original
        let affected = Set(changed.map(\.standardizedFileURL)).sorted {
            $0.pathComponents.count < $1.pathComponents.count
        }
        for (index, directory) in affected.enumerated() {
            if affected[..<index].contains(where: { DiskUsageScope.contains($0, directory) }) { continue }
            let oldKey = current.keys.first { $0.path == directory.path }
            guard let oldKey, let old = current[oldKey] else { return try scan(scope: scope, inspecting: inspecting) }
            let refreshed = try scan(scope: scope, directory: oldKey, inspecting: inspecting)
            guard let new = refreshed[oldKey] else { return try scan(scope: scope, inspecting: inspecting) }
            current = current.filter { !DiskUsageScope.contains(oldKey, $0.key) }
            let ancestors = Set(sequence(first: oldKey) { child in
                guard child.path != scope.root.path else { return nil }
                return child.deletingLastPathComponent()
            }.dropFirst().map(\.path))
            for key in current.keys.filter({ ancestors.contains($0.path) }) {
                guard var total = current[key] else { continue }
                total.allocated += new.allocated - old.allocated
                total.logical += new.logical - old.logical
                total.measured += new.measured - old.measured
                total.errors += new.errors - old.errors
                current[key] = total
            }
            current.merge(refreshed) { _, new in new }
        }
        return current
    }

    static func entries(in directory: URL, scope: DiskUsageScope) throws -> [DiskUsageEntry] {
        try scope.verify()
        let directoryInfo = try DiskUsageMetadata.read(directory)
        guard scope.acceptsDirectory(directory, info: directoryInfo) else { throw DiskUsageError.changed }
        return try children(of: directory).map { url in
            try Task.checkCancellation()
            let metadata = try? DiskUsageMetadata.read(url)
            let directory = metadata?.isDirectory == true
            let mount = directory ? DiskUsageScope.mountRoot(for: url) : nil
            let unreadable = metadata == nil || (directory && mount == nil)
            let otherVolume = metadata.map {
                $0.device != scope.device || (mount.map { $0 != scope.mountPath } ?? false)
            } ?? false
            let managed = scope.isManagedLocation(url)
            let note: DiskUsageEntry.Note?
            if unreadable { note = .unreadable }
            else if otherVolume { note = .separateMount }
            else if metadata?.isSymbolicLink == true { note = .symbolicLink }
            else if managed || (!directory && metadata?.isRegular != true) { note = .excluded }
            else if !scope.moveAllowed(at: url) || metadata?.isProtected == true { note = .readOnly }
            else { note = nil }
            return DiskUsageEntry(url: url, name: url.lastPathComponent, scope: scope, metadata: metadata,
                                  size: !otherVolume && metadata?.isRegular == true ? .regularFile(url) : nil,
                                  opens: directory && !otherVolume && !unreadable,
                                  note: note, isScope: false)
        }
    }

    static func ordered(_ entries: [DiskUsageEntry], totals: Totals, previous: Totals = [:]) -> [DiskUsageEntry] {
        entries.sorted { left, right in
            let lhs = (previous[left.url] ?? totals[left.url] ?? left.size).flatMap { $0.measured > 0 || $0.errors == 0 ? $0.allocated : nil }
            let rhs = (previous[right.url] ?? totals[right.url] ?? right.size).flatMap { $0.measured > 0 || $0.errors == 0 ? $0.allocated : nil }
            if lhs != rhs { return (lhs ?? -1) > (rhs ?? -1) }
            let comparison = left.name.localizedStandardCompare(right.name)
            if comparison != .orderedSame { return comparison == .orderedAscending }
            return left.url.path < right.url.path
        }
    }
}
