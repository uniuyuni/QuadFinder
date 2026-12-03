import Foundation

enum PaneSelectionPolicy {
    static func contextTargets(clicked: URL, selection: Set<URL>) -> Set<URL> {
        selection.contains(clicked) ? selection : [clicked]
    }

    /// A selected folder already carries its selected descendants in a recursive operation.
    static func recursiveOperationRoots(_ urls: [URL]) -> [URL] {
        let paths = Set(urls.map { $0.standardizedFileURL.path })
        var seen = Set<String>()
        return urls.filter { url in
            let path = url.standardizedFileURL.path
            guard seen.insert(path).inserted else { return false }
            var directory = path
            var ancestors: [String] = []
            while directory != "/", !directory.isEmpty {
                directory = (directory as NSString).deletingLastPathComponent
                ancestors.append(directory)
                if paths.contains(directory) {
                    return ancestors.contains { ancestor in
                        let folder = URL(fileURLWithPath: ancestor)
                        return (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
                    }
                }
            }
            return true
        }
    }

    static func range(
        anchor: URL, clicked: URL, orderedItems: [URL]
    ) -> Set<URL> {
        guard let first = orderedItems.firstIndex(of: anchor),
              let second = orderedItems.firstIndex(of: clicked) else { return [clicked] }
        return Set(orderedItems[min(first, second)...max(first, second)])
    }
}
