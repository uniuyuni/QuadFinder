import CryptoKit
import Darwin
import Foundation

struct PackageSnapshot: Equatable, Sendable {
    let digest: String
    let dates: [String: Date]

    static func capture(_ root: URL) throws -> Self {
        var hash = SHA256()
        var dates: [String: Date] = [:]
        func visit(_ url: URL, relativePath: String) throws {
            try Task.checkCancellation()
            let manager = FileManager.default
            let attributes = try manager.attributesOfItem(atPath: url.path)
            let type = attributes[.type] as? FileAttributeType
            dates[relativePath] = attributes[.modificationDate] as? Date ?? .distantPast
            hash.update(data: Data("\(relativePath)\0\(type?.rawValue ?? "")\0".utf8))
            switch type {
            case .typeDirectory:
                for child in try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                    .sorted(by: { $0.lastPathComponent.utf8.lexicographicallyPrecedes($1.lastPathComponent.utf8) }) {
                    let name = child.lastPathComponent
                    try visit(child, relativePath: relativePath.isEmpty ? name : relativePath + "/" + name)
                }
            case .typeSymbolicLink:
                hash.update(data: Data((try manager.destinationOfSymbolicLink(atPath: url.path) + "\0").utf8))
            case .typeRegular:
                let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                guard descriptor >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: url])
                }
                let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                defer { try? handle.close() }
                var status = stat()
                guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
                    throw TransferPlanError.stalePlan
                }
                var contents = SHA256()
                while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                    try Task.checkCancellation()
                    contents.update(data: chunk)
                }
                hash.update(data: Data(contents.finalize()))
            default:
                throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSURLErrorKey: url])
            }
        }
        try visit(root, relativePath: "")
        return Self(digest: hash.finalize().description, dates: dates)
    }
}
