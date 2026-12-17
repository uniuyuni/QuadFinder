import AppKit
import Testing
@testable import QuadFinder

@Suite("Native Finder context menu")
struct NativeFinderContextMenuTests {
    final class Target: NSObject {
        @objc func invoke(_ sender: NSMenuItem) {}
    }

    @Test @MainActor func trashIsInASeparateFinalSectionAndOpenWithIsASubmenu() throws {
        let directory = FileManager.default.temporaryDirectory
        let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("txt")
        try Data("test".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let target = Target()
        let configuration = NativeFinderContextMenuConfiguration(
            model: { _, _ in FinderContextActionModel(context: FinderContext(
                selectedURLs: [url], clickedURL: url, currentDirectory: directory,
                otherPaneCount: 0, clipboardContainsFiles: false)) },
            perform: { _, _, _ in }, openWith: { _, _, _ in },
            currentDirectory: FileManager.default.temporaryDirectory, performGit: { _, _, _ in }
        )
        let menu = makeNativeFinderContextMenu(clickedURL: url, selection: [url],
            configuration: configuration, target: target, action: #selector(Target.invoke(_:)))
        let trashIndex = try #require(menu.items.firstIndex { $0.title == "ゴミ箱に入れる" })
        #expect(trashIndex == menu.items.count - 1)
        #expect(trashIndex > 0 && menu.items[trashIndex - 1].isSeparatorItem)
        #expect(trashIndex < 2 || !menu.items[trashIndex - 2].isSeparatorItem)
        let openWith = try #require(menu.items.first { $0.title == "このアプリケーションで開く" })
        #expect(openWith.submenu?.items.last?.title == "その他…")
    }

    @Test @MainActor func packageContentsIsImmediatelyAboveGetInfo() throws {
        let package = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".app", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: package) }
        let target = Target()
        let configuration = NativeFinderContextMenuConfiguration(
            model: { clicked, selection in FinderContextActionModel(context: FinderContext(
                selectedURLs: Array(selection), clickedURL: clicked, currentDirectory: package.deletingLastPathComponent(),
                otherPaneCount: 0, clipboardContainsFiles: false)) },
            perform: { _, _, _ in }, openWith: { _, _, _ in },
            currentDirectory: FileManager.default.temporaryDirectory, performGit: { _, _, _ in }
        )
        let menu = makeNativeFinderContextMenu(clickedURL: package, selection: [package],
            configuration: configuration, target: target, action: #selector(Target.invoke(_:)))
        let commands = menu.items.map { $0.representedObject as? String }
        let packageIndex = try #require(commands.firstIndex(of: FinderContextAction.showPackageContents.rawValue))
        #expect(commands.dropFirst(packageIndex + 1).first == FinderContextAction.getInfo.rawValue)
    }

    @Test @MainActor func gitGroupSitsRightAboveTrash() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("file.txt")
        try Data("x".utf8).write(to: url)
        let configuration = NativeFinderContextMenuConfiguration(
            model: { _, _ in FinderContextActionModel(context: FinderContext(
                selectedURLs: [url], clickedURL: url, currentDirectory: directory,
                otherPaneCount: 0, clipboardContainsFiles: false)) },
            perform: { _, _, _ in }, openWith: { _, _, _ in },
            currentDirectory: directory, performGit: { _, _, _ in }
        )
        let menu = makeNativeFinderContextMenu(clickedURL: url, selection: [url],
            configuration: configuration, target: Target(), action: #selector(Target.invoke(_:)))
        let titles = menu.items.map(\.title)
        let git = try #require(titles.firstIndex(of: "Git"))
        #expect(titles[git - 1].hasPrefix("Git コミット…"))
        #expect(menu.items[git + 1].isSeparatorItem && titles[git + 2] == "ゴミ箱に入れる")
    }
}
