import AppKit
import Darwin
import Foundation

enum ArchiveExtractionService {
    private enum Format {
        case archive
        case xip
        case compressed(tool: String)
    }

    private static let suffixes: [(suffix: String, format: Format)] = [
        (".tar.gz", .archive), (".tar.bz2", .archive), (".tar.xz", .archive),
        (".tar.zst", .archive), (".tar.z", .archive), (".tbz2", .archive),
        (".tgz", .archive), (".tbz", .archive), (".txz", .archive),
        (".zip", .archive), (".tar", .archive), (".cpio", .archive), (".cpgz", .archive), (".pax", .archive),
        (".7z", .archive), (".rar", .archive),
        (".xip", .xip),
        (".gz", .compressed(tool: "/usr/bin/gzip")),
        (".bz2", .compressed(tool: "/usr/bin/bzip2")),
        (".z", .compressed(tool: "/usr/bin/gzip")),
    ]

    static func supports(_ source: URL) -> Bool {
        format(for: source) != nil
    }

    static func extract(_ source: URL, bookmark: Data?) async throws -> URL {
        try await SecurityScopeAccess().withAccess(to: source, bookmark: bookmark) { source in
            try await Task.detached(priority: .userInitiated) {
                try extractSynchronously(source)
            }.value
        }
    }

    private static func format(for source: URL) -> (name: String, format: Format)? {
        let name = source.lastPathComponent
        guard let match = suffixes.first(where: { name.lowercased().hasSuffix($0.suffix) }) else { return nil }
        let stem = String(name.dropLast(match.suffix.count))
        guard !stem.isEmpty, stem != ".", stem != ".." else { return nil }
        return (stem, match.format)
    }

    private static func extractSynchronously(_ source: URL) throws -> URL {
        guard let (name, format) = format(for: source) else { throw CocoaError(.fileReadUnsupportedScheme) }
        try FileHandle(forReadingFrom: source).close()
        let manager = FileManager.default
        let directory = source.deletingLastPathComponent()
        let stage = directory.appendingPathComponent(".quadfinder-extract-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: stage, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: stage) }

        let payload = stage.appendingPathComponent("contents", isDirectory: true)
        try manager.createDirectory(at: payload, withIntermediateDirectories: false)
        let diagnosticsURL = stage.appendingPathComponent("diagnostics")
        try Data().write(to: diagnosticsURL)
        let diagnostics = try FileHandle(forWritingTo: diagnosticsURL)
        defer { try? diagnostics.close() }

        let process = Process()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = diagnostics
        var output: FileHandle?
        defer { try? output?.close() }
        switch format {
        case .archive:
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            // bsdtar's default extraction checks reject '..' and escaping
            // symlink paths. Keep those checks enabled and keep existing entries.
            process.arguments = ["-xkf", source.path, "-C", payload.path]
        case .xip:
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xip")
            process.currentDirectoryURL = payload
            process.arguments = ["--expand", source.path]
        case .compressed(let tool):
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = ["-dc", source.path]
            let outputURL = payload.appendingPathComponent(name)
            try Data().write(to: outputURL)
            let handle = try FileHandle(forWritingTo: outputURL)
            output = handle
            process.standardOutput = handle
        }

        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let reader = try FileHandle(forReadingFrom: diagnosticsURL)
            defer { try? reader.close() }
            let message = String(decoding: try reader.read(upToCount: 4096) ?? Data(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw CocoaError(.fileReadCorruptFile, userInfo: [
                NSURLErrorKey: source,
                NSLocalizedFailureReasonErrorKey: message.isEmpty
                    ? L10n.format("展開ツールが終了コード %d を返しました。", process.terminationStatus) : message,
            ])
        }

        let children = try manager.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)
        let item = children.count == 1 ? children[0] : payload
        let outputName = children.count == 1 ? item.lastPathComponent : name
        try preserveQuarantine(from: source, on: item)
        return try ArchiveFilePlacement.moveWithoutReplacing(item, named: outputName, into: directory)
    }

    private static func preserveQuarantine(from source: URL, on item: URL) throws {
        let attribute = "com.apple.quarantine"
        let size = getxattr(source.path, attribute, nil, 0, 0, 0)
        if size < 0 {
            let error = errno
            if error == ENOATTR || error == ENOTSUP { return }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error), userInfo: [NSURLErrorKey: source])
        }
        var value = Data(count: size)
        let count = value.withUnsafeMutableBytes { getxattr(source.path, attribute, $0.baseAddress, size, 0, 0) }
        guard count >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: source])
        }
        func tag(_ url: URL) throws {
            guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { return }
            let result = value.withUnsafeBytes { setxattr(url.path, attribute, $0.baseAddress, count, 0, XATTR_NOFOLLOW) }
            guard result == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: url])
            }
        }
        try tagQuarantinedTree(item, tag: tag)
    }

    private static func tagQuarantinedTree(_ item: URL, tag: (URL) throws -> Void) throws {
        try tag(item)
        let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { return }
        for child in try FileManager.default.contentsOfDirectory(at: item, includingPropertiesForKeys: nil) {
            try tagQuarantinedTree(child, tag: tag)
        }
    }
}

enum ArchiveFilePlacement {
    static func moveWithoutReplacing(_ item: URL, named name: String, into directory: URL) throws -> URL {
        let url = URL(fileURLWithPath: name)
        let isDirectory = (try item.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true
        let ext = isDirectory ? "" : url.pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var number = 1
        while true {
            let candidate = number == 1 ? name : "\(stem) \(number)" + (ext.isEmpty ? "" : ".\(ext)")
            let destination = directory.appendingPathComponent(candidate)
            let result = item.withUnsafeFileSystemRepresentation { sourcePath in
                destination.withUnsafeFileSystemRepresentation { destinationPath in
                    guard let sourcePath, let destinationPath else { return Int32(-1) }
                    return renamex_np(sourcePath, destinationPath, UInt32(RENAME_EXCL))
                }
            }
            if result == 0 { return destination }
            let error = errno
            guard error == EEXIST else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(error), userInfo: [NSURLErrorKey: destination])
            }
            number += 1
        }
    }
}

extension WorkspaceStore {
    func openFile(_ url: URL, bookmark: Data?, paneID: UUID, extractsArchives: Bool = true) {
        if extractsArchives, ArchiveExtractionService.supports(url),
           (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
            Task { await extractArchive(url, bookmark: bookmark, paneID: paneID) }
        } else {
            performFileAction(title: L10n.tr("ファイルを開けません"),
                              directories: [url.deletingLastPathComponent()], requestedURLs: [url],
                              paneID: paneID, bookmark: bookmark) { bookmark in
                // Read access checks preserve Cocoa's permission error, which
                // NSWorkspace's boolean result cannot distinguish.
                _ = try FileManager.default.attributesOfItem(atPath: url.path)
                if !FileManager.default.isReadableFile(atPath: url.path) {
                    throw CocoaError(.fileReadNoPermission, userInfo: [NSURLErrorKey: url])
                }
                guard NSWorkspace.shared.open(url) else { throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: url]) }
                recordOpenedFile(url, bookmark: bookmark)
            }
        }
    }

    private func extractArchive(_ url: URL, bookmark: Data?, paneID: UUID) async {
        let title = L10n.tr("アーカイブを展開できません")
        let directory = url.deletingLastPathComponent()
        var activeBookmark = bookmark
        do {
            do { _ = try await ArchiveExtractionService.extract(url, bookmark: activeBookmark) }
            catch where FileAccessFailure.isPermissionDenied(error) {
                guard let grant = recoverFolderAccess(for: [directory], title: title, cause: error) else { return }
                rememberFolderGrant(grant, in: paneID)
                activeBookmark = grant.bookmark
                _ = try await ArchiveExtractionService.extract(url, bookmark: activeBookmark)
            }
            recordOpenedFile(url, bookmark: activeBookmark)
            NotificationCenter.default.post(name: .quadFinderDirectoryDidChange, object: directory)
        } catch {
            reportFileAccessFailure(title, error: error)
        }
    }

    private func recordOpenedFile(_ url: URL, bookmark: Data?) {
        var info: [String: Any] = ["kind": SidebarRecentItem.Kind.file.rawValue]
        if let bookmark { info["bookmark"] = bookmark }
        NotificationCenter.default.post(name: .quadFinderRecentAccess, object: url, userInfo: info)
    }
}
