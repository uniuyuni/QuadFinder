import Darwin
import Foundation
import os

struct PaneFileSearchQuery: Sendable {
    private let terms: [String]

    init?(_ input: String) {
        guard !input.allSatisfy(\.isWhitespace) else { return nil }
        terms = input.split { $0 == " " || $0 == "　" }.map { Self.normalized(String($0)) }
    }

    func matches(_ name: String) -> Bool {
        let normalizedName = Self.normalized(name)
        return terms.allSatisfy { normalizedName.contains($0) }
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }
}

struct PaneFileSearchOrigin: Hashable, Sendable {
    let paneID: UUID
    let tabID: UUID
    let root: URL

    init(_ pane: PaneState) {
        paneID = pane.id
        tabID = pane.activeTabID
        root = pane.currentURL.standardizedFileURL
    }
}

struct PaneFileSearchRequest: Sendable {
    let id = UUID()
    let origin: PaneFileSearchOrigin
    let query: PaneFileSearchQuery
    let showsHiddenFiles: Bool
    let bookmark: Data?
}

struct PaneFileSearchResult: Identifiable, Sendable {
    struct Identity: Equatable, Sendable {
        let device: Int32
        let object: DiskUsageObject

        static func read(_ url: URL) throws -> Self? {
            let metadata = try DiskUsageMetadata.read(url)
            guard metadata.object.inode != 0,
                  metadata.object.birthSecond != 0 || metadata.object.birthNanosecond != 0 else { return nil }
            return .init(device: metadata.device, object: metadata.object)
        }
    }

    enum Action: Sendable { case open, openFolder, showFolder }
    enum Kind: Sendable { case file, folder, package, symbolicLink }
    enum Validation: Equatable, Sendable { case verified(URL), changed, unverified }

    let url: URL
    let parent: URL
    let relativePath: String
    let fileIdentity: Identity?
    let parentIdentity: Identity?
    let isArchive: Bool
    var kind = Kind.file
    var fileSize: Int64?
    var modificationDate: Date?
    var typeDescription: String?
    /// Sort values, built once here (off the main thread while scanning).
    let name: String
    /// Parent folder relative to the search root; empty for items directly under it.
    let locationPath: String
    let nameKey: PaneSearchSortKey
    let locationKey: PaneSearchSortKey

    init(url: URL, parent: URL, relativePath: String, fileIdentity: Identity?, parentIdentity: Identity?,
         isArchive: Bool, kind: Kind = .file, fileSize: Int64? = nil, modificationDate: Date? = nil,
         typeDescription: String? = nil) {
        self.url = url
        self.parent = parent
        self.relativePath = relativePath
        self.fileIdentity = fileIdentity
        self.parentIdentity = parentIdentity
        self.isArchive = isArchive
        self.kind = kind
        self.fileSize = fileSize
        self.modificationDate = modificationDate
        self.typeDescription = typeDescription
        name = url.lastPathComponent
        let location = relativePath.dropLast(name.count)
        locationPath = String(location.last == "/" ? location.dropLast() : location)
        nameKey = PaneSearchSortKey(name)
        locationKey = PaneSearchSortKey(locationPath)
    }

    var id: URL { url }

    func validate(_ action: Action, bookmark: Data?) async -> Validation {
        let target = action == .showFolder ? parent : url
        let expected = action == .showFolder ? parentIdentity : fileIdentity
        return (try? await SecurityScopeAccess().withAccess(to: parent, bookmark: bookmark) { _ in
            Self.validate(target, expected: expected)
        }) ?? .unverified
    }

    private static func validate(_ target: URL, expected: Identity?) -> Validation {
        guard let expected else { return .unverified }
        do {
            guard let actual = try Identity.read(target) else { return .unverified }
            return actual == expected ? .verified(target) : .changed
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain
            && [Int(ENOENT), Int(ENOTDIR)].contains(error.code) {
            return .changed
        } catch {
            return .unverified
        }
    }
}

enum PaneFileSearchCompletion: Equatable, Sendable {
    case complete, partial(unreadableFolders: Int), rootFailed, interrupted(unreadableFolders: Int)
}

struct PaneFileSearchScanner: Sendable {
    typealias Reader = @Sendable (URL, [URLResourceKey]) throws -> [URL]
    typealias Publish = @MainActor @Sendable ([PaneFileSearchResult]) -> Void

    private static let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isHiddenKey]
    private static let attributeKeys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .localizedTypeDescriptionKey]
    private let queue = DispatchQueue(label: "QuadFinder.paneFileSearch", qos: .userInitiated)
    private let readDirectory: Reader

    init(readDirectory: @escaping Reader = { directory, keys in
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
    }) {
        self.readDirectory = readDirectory
    }

    func scan(_ request: PaneFileSearchRequest, publish: @escaping Publish) async -> PaneFileSearchCompletion {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            (try? await SecurityScopeAccess().withAccess(to: request.origin.root, bookmark: request.bookmark) { root in
                await withCheckedContinuation { continuation in
                    queue.async {
                        let outcome = walk(root: root, request: request, cancelled: cancelled, publish: publish)
                        continuation.resume(returning: outcome)
                    }
                }
            }) ?? .rootFailed
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private func walk(root: URL, request: PaneFileSearchRequest, cancelled: OSAllocatedUnfairLock<Bool>,
                      publish: @escaping Publish) -> PaneFileSearchCompletion {
        var folders = [(url: root, prefix: "")]
        var unreadable = 0
        var batch: [PaneFileSearchResult] = []
        var sentFirst = false
        let clock = ContinuousClock()
        var nextDelivery = clock.now

        func flush() {
            guard !batch.isEmpty, !cancelled.withLock({ $0 }) else { return }
            let rows = batch
            batch.removeAll(keepingCapacity: true)
            // Backpressure keeps a slow UI from accumulating queued batches.
            let delivered = DispatchSemaphore(value: 0)
            Task { @MainActor in
                if !cancelled.withLock({ $0 }) { publish(rows) }
                delivered.signal()
            }
            delivered.wait()
            sentFirst = true
            nextDelivery = clock.now.advanced(by: .milliseconds(70))
        }

        while let folder = folders.popLast() {
            guard !cancelled.withLock({ $0 }) else { return .interrupted(unreadableFolders: unreadable) }
            let entries: [URL]
            do {
                if !folder.prefix.isEmpty {
                    // Fetch again just before descent in case an entry was replaced.
                    let current = URL(fileURLWithPath: folder.url.path, isDirectory: true)
                    let values = try current.resourceValues(forKeys: Self.keys)
                    guard values.isDirectory == true, values.isSymbolicLink != true, values.isPackage != true,
                          request.showsHiddenFiles || (values.isHidden != true && !current.lastPathComponent.hasPrefix(".")) else { continue }
                }
                entries = try readDirectory(folder.url, Array(Self.keys))
            } catch {
                if folder.prefix.isEmpty { return .rootFailed }
                unreadable += 1
                continue
            }
            // Resolve the parent identity once, and only when this folder has a match.
            var parentIdentity: PaneFileSearchResult.Identity?
            var readParentIdentity = false
            for var entry in entries {
                // Rows and queued folders keep the URL; its cached values would cost memory per row.
                defer { entry.removeAllCachedResourceValues() }
                guard !cancelled.withLock({ $0 }) else { return .interrupted(unreadableFolders: unreadable) }
                let name = entry.lastPathComponent
                if !request.showsHiddenFiles, name.hasPrefix(".") { continue }
                guard let values = try? entry.resourceValues(forKeys: Self.keys) else {
                    if entry.hasDirectoryPath { unreadable += 1 }
                    continue
                }
                if !request.showsHiddenFiles, values.isHidden == true { continue }
                let relativePath = folder.prefix + name
                let isFolder = values.isDirectory == true && values.isPackage != true && values.isSymbolicLink != true
                if isFolder { folders.append((entry, relativePath + "/")) }
                if request.query.matches(name) {
                    if !readParentIdentity {
                        parentIdentity = try? .read(folder.url)
                        readParentIdentity = true
                    }
                    let kind: PaneFileSearchResult.Kind = isFolder ? .folder
                        : values.isSymbolicLink == true ? .symbolicLink : values.isPackage == true ? .package : .file
                    let attributes = try? entry.resourceValues(forKeys: Self.attributeKeys)
                    batch.append(.init(url: entry, parent: folder.url, relativePath: relativePath,
                                       fileIdentity: try? .read(entry), parentIdentity: parentIdentity,
                                       isArchive: values.isDirectory != true && ArchiveExtractionService.supports(entry),
                                       kind: kind, fileSize: kind == .file ? attributes?.fileSize.map(Int64.init) : nil,
                                       modificationDate: attributes?.contentModificationDate,
                                       typeDescription: attributes?.localizedTypeDescription))
                }
                if !sentFirst || batch.count >= 24 || clock.now >= nextDelivery { flush() }
            }
            flush()
        }
        guard !cancelled.withLock({ $0 }) else { return .interrupted(unreadableFolders: unreadable) }
        return unreadable == 0 ? .complete : .partial(unreadableFolders: unreadable)
    }
}
