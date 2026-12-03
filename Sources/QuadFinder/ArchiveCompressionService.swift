import Darwin
import Foundation

enum ArchiveCompressionService {
    private static let queue = DispatchQueue(label: "QuadFinder.zip-compression", qos: .userInitiated)

    static func compress(_ urls: [URL], paneRoot: URL, bookmark: Data?) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    let directories = [paneRoot] + urls.map { $0.deletingLastPathComponent() }
                    var scope = SecurityScopeSession()
                    try scope.add(bookmark: bookmark, requestedURLs: directories)
                    defer { scope.stop() }
                    return try compressSynchronously(urls, paneRoot: paneRoot)
                })
            }
        }
    }

    private static func compressSynchronously(_ urls: [URL], paneRoot: URL) throws -> URL {
        let root = paneRoot.standardizedFileURL
        let rootPath = root.pathComponents
        let sources = PaneSelectionPolicy.recursiveOperationRoots(urls).map(\.standardizedFileURL)
        guard let first = sources.first else { throw FinderActionError.noSelection }
        for source in sources {
            let path = source.pathComponents
            guard path.count > rootPath.count, path.starts(with: rootPath) else {
                throw CocoaError(.fileReadInvalidFileName, userInfo: [NSURLErrorKey: source])
            }
            var parent = root
            for component in path.dropFirst(rootPath.count).dropLast() {
                parent.appendPathComponent(component, isDirectory: true)
                let values = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else {
                    throw CocoaError(.fileReadInvalidFileName, userInfo: [NSURLErrorKey: parent])
                }
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
            if attributes[.type] as? FileAttributeType == .typeRegular {
                let descriptor = open(source.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
                guard descriptor >= 0 else { throw posixError(errno, at: source) }
                close(descriptor)
            }
        }

        let firstParent = first.deletingLastPathComponent()
        let directory = sources.allSatisfy { $0.deletingLastPathComponent().path == firstParent.path }
            ? firstParent : root
        let name = (sources.count == 1 ? first.lastPathComponent : L10n.tr("アーカイブ")) + ".zip"
        return try withStaging(in: directory) { stage, stageFD in
            try writeArchive(sources, named: name, in: directory, stage: stage, stageFD: stageFD)
        }
    }

    static func withStaging(in directory: URL, _ work: (URL, Int32) throws -> URL) throws -> URL {
        let stageName = ".quadfinder-zip-\(UUID().uuidString)"
        let stage = directory.appendingPathComponent(stageName, isDirectory: true)
        let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw posixError(errno, at: directory) }
        defer { close(parent) }
        guard mkdirat(parent, stageName, 0o700) == 0 else { throw posixError(errno, at: stage) }
        let stageFD = openat(parent, stageName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if stageFD < 0 {
            let cause = posixError(errno, at: stage)
            guard unlinkat(parent, stageName, AT_REMOVEDIR) == 0 else {
                throw CleanupFailure(stage: stage, cause: cause, cleanup: posixError(errno, at: stage), output: nil)
            }
            throw cause
        }
        defer { close(stageFD) }
        let result = Result { try work(stage, stageFD) }
        // The parent and staging descriptors remain valid if the folder is renamed during compression.
        var cleanupError: Error?
        for name in ["contents.zip", "inputs", "diagnostics"] {
            if unlinkat(stageFD, name, 0) != 0, errno != ENOENT, cleanupError == nil {
                cleanupError = posixError(errno, at: stage.appendingPathComponent(name))
            }
        }
        if unlinkat(parent, stageName, AT_REMOVEDIR) != 0, errno != ENOENT, cleanupError == nil {
            cleanupError = posixError(errno, at: stage)
        }
        if let cleanupError {
            switch result {
            case .success(let output):
                throw CleanupFailure(stage: stage, cause: nil, cleanup: cleanupError, output: output)
            case .failure(let cause):
                throw CleanupFailure(stage: stage, cause: cause, cleanup: cleanupError, output: nil)
            }
        }
        return try result.get()
    }

    private static func writeArchive(_ sources: [URL], named name: String, in directory: URL, stage: URL,
                                     stageFD: Int32) throws -> URL {
        func create(_ name: String) throws -> FileHandle {
            let fd = openat(stageFD, name, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw posixError(errno, at: stage.appendingPathComponent(name)) }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        let archive = stage.appendingPathComponent("contents.zip")
        let directoryDepth = directory.pathComponents.count
        var entries = Data()
        for source in sources {
            entries.append(contentsOf: "./".utf8)
            entries.append(contentsOf: source.pathComponents.dropFirst(directoryDepth).joined(separator: "/").utf8)
            entries.append(0)
        }
        let inputs = try create("inputs")
        defer { try? inputs.close() }
        try inputs.write(contentsOf: entries)
        try inputs.seek(toOffset: 0)
        let zip = try create("contents.zip")
        defer { try? zip.close() }
        let log = try create("diagnostics")
        defer { try? log.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.currentDirectoryURL = directory
        process.arguments = ["-c", "--format", "zip", "--null", "-f", "-", "-T", "-"]
        process.standardInput = inputs
        process.standardOutput = zip
        process.standardError = log
        try process.run()
        process.waitUntilExit()
        try log.seek(toOffset: 0)
        let diagnostic = try log.read(upToCount: 4096) ?? Data()
        guard process.terminationStatus == 0, diagnostic.isEmpty else {
            let reason = diagnostic.isEmpty
                ? L10n.format("圧縮ツールが終了コード %d を返しました。", process.terminationStatus)
                : String(decoding: diagnostic, as: UTF8.self)
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSURLErrorKey: directory,
                NSLocalizedDescriptionKey: reason + "\n\n" + FileAccessFailure.guidance
            ])
        }
        return try ArchiveFilePlacement.moveWithoutReplacing(archive, named: name, into: directory)
    }

    private static func posixError(_ code: Int32, at url: URL) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSURLErrorKey: url])
    }

    struct CleanupFailure: LocalizedError {
        let stage: URL
        let cause: Error?
        let cleanup: Error
        let output: URL?

        var errorDescription: String? {
            [cause?.localizedDescription,
             L10n.format("圧縮後の一時フォルダ「%@」を片付けられませんでした: %@", stage.lastPathComponent, cleanup.localizedDescription)]
                .compactMap { $0 }.joined(separator: "\n\n")
        }
    }

    @MainActor
    static func withAccessRetry(
        bookmark: Data?, recover: (Error) -> (bookmark: Data?, granted: Bool),
        attempt: (Data?) async throws -> URL
    ) async throws -> URL? {
        do {
            return try await attempt(bookmark)
        } catch where FileAccessFailure.isPermissionDenied(error) {
            let grant = recover(error)
            guard grant.granted else { return nil }
            return try await attempt(grant.bookmark)
        }
    }
}

extension WorkspaceStore {
    func compressArchive(_ urls: [URL], in pane: PaneState) {
        let title = L10n.tr("圧縮できません")
        let recoveryDirectories = [pane.currentURL] + urls.map { $0.deletingLastPathComponent() }
        Task {
            do {
                let output = try await ArchiveCompressionService.withAccessRetry(bookmark: pane.accessBookmark) { error in
                    guard let grant = recoverFolderAccess(for: recoveryDirectories, title: title, cause: error) else {
                        return (nil, false)
                    }
                    rememberFolderGrant(grant, in: pane.id)
                    return (grant.bookmark, true)
                } attempt: { bookmark in
                    try await ArchiveCompressionService.compress(urls, paneRoot: pane.currentURL, bookmark: bookmark)
                }
                if let output {
                    NotificationCenter.default.post(
                        name: .quadFinderDirectoryDidChange, object: output.deletingLastPathComponent()
                    )
                }
            } catch let failure as ArchiveCompressionService.CleanupFailure {
                if let output = failure.output {
                    NotificationCenter.default.post(
                        name: .quadFinderDirectoryDidChange, object: output.deletingLastPathComponent()
                    )
                }
                report(L10n.tr("圧縮の後片付けに失敗しました"), error: failure)
            } catch {
                reportFileAccessFailure(title, error: error)
            }
        }
    }
}
