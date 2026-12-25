import AppKit
import Darwin
import Foundation
import XCTest
@testable import QuadFinder

final class DiskUsageTests: XCTestCase {
    private func withVolume(_ body: (DiskUsageScope, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let holding = root.appendingPathComponent(".holding", isDirectory: true)
        let scope = try DiskUsageScope(root: root, name: "Fixture", holdingDirectory: holding)
        try body(scope, holding)
    }

    private func entry(_ name: String, in directory: URL, scope: DiskUsageScope) throws -> DiskUsageEntry {
        try XCTUnwrap(DiskUsageInventory.entries(in: directory, scope: scope).first { $0.name == name })
    }

    func testHiddenAndPackageContentsAndLinks() throws {
        try withVolume { scope, holding in
            let package = scope.root.appendingPathComponent("Sample.app", isDirectory: true)
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: holding, withIntermediateDirectories: false)
            let hidden = scope.root.appendingPathComponent(".hidden")
            let nested = package.appendingPathComponent("contents")
            let hiddenData = Data((0..<65_536).map { UInt8(truncatingIfNeeded: $0) })
            try hiddenData.write(to: hidden)
            try Data(repeating: 13, count: 16_384).write(to: nested)
            try hiddenData.write(to: holding.appendingPathComponent("excluded"))
            try FileManager.default.createSymbolicLink(at: scope.root.appendingPathComponent("link"),
                                                       withDestinationURL: package)
            let totals = try DiskUsageInventory.scan(scope: scope)
            let packageEntry = try entry("Sample.app", in: scope.root, scope: scope)
            let hiddenEntry = try entry(".hidden", in: scope.root, scope: scope)
            XCTAssertNotNil(try entry(".holding", in: scope.root, scope: scope).note)
            XCTAssertTrue(packageEntry.opens)
            XCTAssertFalse(try entry("link", in: scope.root, scope: scope).opens)
            XCTAssertEqual(totals[scope.root]?.logical, Int64(hiddenData.count + 16_384))
            XCTAssertEqual(totals[scope.root]?.measured, 2)
            XCTAssertEqual(totals[packageEntry.url]?.logical, 16_384)
            XCTAssertEqual(DiskUsageInventory.ordered([packageEntry, hiddenEntry], totals: totals).first?.url, hidden)
        }
    }

    func testClonesCountSharedDataOnceWhenRequested() throws {
        try withVolume { scope, _ in
            let original = scope.root.appendingPathComponent("original")
            let folder = scope.root.appendingPathComponent("Clones", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let clone = folder.appendingPathComponent("clone")
            try Data(repeating: 7, count: 262_144).write(to: original)
            // clonefile(2) needs APFS; the temporary directory is on the startup volume.
            guard clonefile(original.path, clone.path, 0) == 0 else { throw XCTSkip("clonefile unavailable: \(errno)") }
            let single = DiskUsageSize.regularFile(original).allocated
            XCTAssertGreaterThan(single, 0)

            let full = try DiskUsageInventory.scan(scope: scope)
            XCTAssertEqual(full[scope.root]?.allocated, single * 2)
            let once = try DiskUsageInventory.scan(scope: scope, countsClonesOnce: true)
            XCTAssertEqual(once[scope.root]?.allocated, single)
            XCTAssertEqual(once[scope.root]?.logical, full[scope.root]?.logical)

            // A partly rewritten clone gets its own clone id and a reference count of 1. Telling its shared
            // blocks apart would need the physical extents (opening every file), so it is counted in full.
            let handle = try FileHandle(forWritingTo: clone)
            try handle.write(contentsOf: Data(repeating: 9, count: 4_096))
            try handle.close()
            XCTAssertEqual(try DiskUsageInventory.scan(scope: scope, countsClonesOnce: true)[scope.root]?.allocated,
                           single * 2)
        }
    }

    func testInspectionReportsFolderBeforeResultsAndIdentifiesExcludedRows() throws {
        try withVolume { scope, holding in
            let folder = scope.root.appendingPathComponent("Documents", isDirectory: true)
            let link = scope.root.appendingPathComponent("Link")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: holding, withIntermediateDirectories: false)
            try Data([9]).write(to: folder.appendingPathComponent("document"))
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)

            var inspections: [URL] = []
            var inspectedBeforeResult = false
            let totals = try DiskUsageInventory.scan(scope: scope, reportInterval: .zero, inspecting: {
                inspections.append($0)
            }, progress: { updates in
                if updates[folder]?.isPartial == false {
                    inspectedBeforeResult = inspections.contains(folder)
                }
            })

            XCTAssertEqual(inspections.first, scope.root)
            XCTAssertTrue(inspectedBeforeResult)
            XCTAssertFalse(inspections.contains(link))
            XCTAssertFalse(inspections.contains(holding))
            XCTAssertEqual(totals[scope.root]?.logical, 1)
            XCTAssertEqual(try entry("Link", in: scope.root, scope: scope).note, .symbolicLink)
            XCTAssertEqual(try entry(".holding", in: scope.root, scope: scope).note, .excluded)
        }
    }

    func testPriorityReportsUserAndVisibleFoldersBeforeDeferredWork() throws {
        try withVolume { scope, _ in
            let paths = ["Users/A/.Hidden", "Users/A/Library/Preferences", "Users/A/Photos",
                         "Users/B/Movies", "Users/B/Invisible", "Applications/Shared", ".Other", "System/Files"]
            let folders = try paths.map { path in
                let folder = scope.root.appendingPathComponent(path, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data([1]).write(to: folder.appendingPathComponent("data"))
                return folder
            }
            let invisible = folders[4]
            let flagResult = invisible.withUnsafeFileSystemRepresentation { name in
                name.map { chflags($0, UInt32(UF_HIDDEN)) } ?? -1
            }
            XCTAssertEqual(flagResult, 0)
            var completionOrder: [URL] = []
            var usersWasPartial = false
            let users = scope.root.appendingPathComponent("Users", isDirectory: true)
            let totals = try DiskUsageInventory.scan(scope: scope, reportInterval: .zero, progress: { updates in
                if let update = updates[users], update.isPartial && update.size.measured > 0 {
                    usersWasPartial = true
                }
                for folder in folders where updates[folder]?.isPartial == false && !completionOrder.contains(folder) {
                    completionOrder.append(folder)
                }
            })
            XCTAssertTrue(usersWasPartial)
            XCTAssertEqual(Set(completionOrder), Set(folders))
            func assertBefore(_ first: Int, _ second: Int) throws {
                let earlier = try XCTUnwrap(completionOrder.firstIndex(of: folders[first]))
                let later = try XCTUnwrap(completionOrder.firstIndex(of: folders[second]))
                XCTAssertLessThan(earlier, later)
            }
            try assertBefore(2, 0)
            try assertBefore(3, 4)
            try assertBefore(3, 1)
            try assertBefore(0, 1)
            try assertBefore(1, 5)
            try assertBefore(5, 6)
            try assertBefore(6, 7)
            XCTAssertEqual(totals[users]?.logical, 5)
            XCTAssertEqual(totals[scope.root]?.logical, Int64(paths.count))
            XCTAssertEqual(totals[scope.root]?.measured, paths.count)
        }
    }

    func testFastFileSizeMatchesFoundationForSparseFilesAndResourceForks() throws {
        try withVolume { scope, _ in
            let sparse = scope.root.appendingPathComponent("sparse")
            try Data([1, 2, 3]).write(to: sparse)
            let handle = try FileHandle(forWritingTo: sparse)
            try handle.truncate(atOffset: 1024 * 1024)
            try handle.close()
            let forked = scope.root.appendingPathComponent("forked")
            try Data([1, 2, 3]).write(to: forked)
            let fork = Data(repeating: 7, count: 10_000)
            let result = forked.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return fork.withUnsafeBytes { bytes in
                    setxattr(path, "com.apple.ResourceFork", bytes.baseAddress, bytes.count, 0, 0)
                }
            }
            XCTAssertEqual(result, 0)
            for file in [sparse, forked] {
                let expected = try file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
                let measured = DiskUsageSize.regularFile(file)
                XCTAssertEqual(measured.measured, 1)
                XCTAssertEqual(measured.allocated, Int64(try XCTUnwrap(expected.totalFileAllocatedSize)))
                XCTAssertEqual(measured.logical, Int64(try XCTUnwrap(expected.fileSize)))
            }
        }
    }

    func testHoldingSurvivesReopenAndRestoresParentFirst() throws {
        try withVolume { scope, _ in
            let folder = scope.root.appendingPathComponent("Parent", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let child = folder.appendingPathComponent("child")
            try Data([1, 2, 3]).write(to: child)
            let store = DiskUsageHolding(scope: scope)
            let fileEntry = try entry("child", in: folder, scope: scope)
            try store.hold(fileEntry, size: fileEntry.size)
            try store.hold(entry("Parent", in: scope.root, scope: scope), size: DiskUsageSize())
            let reopened = DiskUsageHolding(scope: scope)
            let entries = try reopened.items()
            XCTAssertEqual(entries.count, 2)
            XCTAssertThrowsError(try Data(contentsOf: child))
            let result = reopened.resolve(Array(entries.reversed()), action: .restore)
            XCTAssertTrue(result.failures.isEmpty, result.failures.joined(separator: "\n"))
            XCTAssertEqual(try Data(contentsOf: child), Data([1, 2, 3]))
            XCTAssertTrue(try reopened.items().isEmpty)
        }
    }

    func testRestoreCollisionLeavesOriginalAndContinues() throws {
        try withVolume { scope, _ in
            let first = scope.root.appendingPathComponent("a")
            let second = scope.root.appendingPathComponent("b")
            try Data([1]).write(to: first)
            try Data([2]).write(to: second)
            let store = DiskUsageHolding(scope: scope)
            try store.hold(entry("a", in: scope.root, scope: scope), size: nil)
            try store.hold(entry("b", in: scope.root, scope: scope), size: nil)
            try FileManager.default.createSymbolicLink(at: first, withDestinationURL: scope.root.appendingPathComponent("missing"))
            let result = try store.resolve(store.items(), action: .restore)
            XCTAssertEqual(result.failures.count, 1)
            XCTAssertTrue(try DiskUsageMetadata.read(first).isSymbolicLink)
            XCTAssertEqual(try Data(contentsOf: second), Data([2]))
            XCTAssertEqual(try store.items().map(\.name), ["a"])
        }
    }

    func testStaleSelectionAndReplacedParentAreRejected() throws {
        try withVolume { scope, _ in
            let folder = scope.root.appendingPathComponent("Parent", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let child = folder.appendingPathComponent("child")
            let store = DiskUsageHolding(scope: scope)
            try Data([1]).write(to: child)
            let stale = try entry("child", in: folder, scope: scope)
            try FileManager.default.moveItem(at: child, to: folder.appendingPathComponent("old"))
            try Data([2]).write(to: child)
            XCTAssertThrowsError(try store.hold(stale, size: nil))
            try store.hold(entry("child", in: folder, scope: scope), size: nil)
            try FileManager.default.moveItem(at: folder, to: scope.root.appendingPathComponent("replaced"))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            XCTAssertEqual(try store.resolve(store.items(), action: .restore).failures.count, 1)
            XCTAssertEqual(try store.items().count, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: child.path))
        }
    }

    func testRecalculateAfterMoveUpdatesAncestors() throws {
        try withVolume { scope, _ in
            let top = scope.root.appendingPathComponent("Top", isDirectory: true)
            let child = top.appendingPathComponent("Child", isDirectory: true)
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            try Data(repeating: 3, count: 4096).write(to: child.appendingPathComponent("data"))
            let before = try DiskUsageInventory.scan(scope: scope)
            let store = DiskUsageHolding(scope: scope)
            let file = try entry("data", in: child, scope: scope)
            try store.hold(file, size: file.size)
            let after = try DiskUsageInventory.updating(scope: scope, previous: before, changed: [child])
            XCTAssertEqual(before[scope.root]?.logical, 4096)
            XCTAssertEqual(after[scope.root]?.logical, 0)
            XCTAssertEqual(after.first(where: { $0.key.path == top.path })?.value.logical, 0)
            XCTAssertEqual(after, try DiskUsageInventory.scan(scope: scope))
        }
    }

    func testInterruptedRestoreAndUnreadableRecordKeepFiles() throws {
        try withVolume { scope, _ in
            let original = scope.root.appendingPathComponent("file")
            let other = scope.root.appendingPathComponent("other")
            try Data([1, 2]).write(to: original)
            try Data([3, 4]).write(to: other)
            let store = DiskUsageHolding(scope: scope)
            try store.hold(entry("file", in: scope.root, scope: scope), size: nil)
            try store.hold(entry("other", in: scope.root, scope: scope), size: nil)
            let items = try store.items()
            let restored = try XCTUnwrap(items.first { $0.name == "file" })
            let restoredRecord = restored.id.appendingPathComponent("record.json")
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: restoredRecord)) as? [String: Any])
            json["phase"] = "restore"
            try JSONSerialization.data(withJSONObject: json).write(to: restoredRecord, options: .atomic)
            try FileManager.default.moveItem(at: restored.id.appendingPathComponent("item/file"), to: original)
            let corrupted = try XCTUnwrap(items.first { $0.name == "other" })
            try Data([0]).write(to: corrupted.id.appendingPathComponent("record.json"))
            let reopened = try DiskUsageHolding(scope: scope).items()
            XCTAssertEqual(try Data(contentsOf: original), Data([1, 2]))
            XCTAssertEqual(reopened.map(\.status), [.needsReview])
            XCTAssertEqual(try Data(contentsOf: corrupted.id.appendingPathComponent("item/other")), Data([3, 4]))
        }
    }

    func testTrashBatchKeepsFailureAndContinuesWithNextItem() throws {
        try withVolume { scope, _ in
            let disposableTrash = scope.root.appendingPathComponent("test-trash", isDirectory: true)
            try FileManager.default.createDirectory(at: disposableTrash, withIntermediateDirectories: false)
            for name in ["a", "b"] { try Data([1]).write(to: scope.root.appendingPathComponent(name)) }
            let store = DiskUsageHolding(scope: scope) { url in
                guard url.lastPathComponent != "a" else { throw DiskUsageError.noTrash }
                let destination = disposableTrash.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: destination)
                return .trashed(original: url, trashURL: destination)
            }
            try store.hold(entry("a", in: scope.root, scope: scope), size: nil)
            try store.hold(entry("b", in: scope.root, scope: scope), size: nil)
            let result = try store.resolve(store.items(), action: .trash)
            XCTAssertEqual(result.failures.count, 1)
            XCTAssertEqual(try store.items().map(\.name), ["a"])
            XCTAssertEqual(try Data(contentsOf: disposableTrash.appendingPathComponent("b")), Data([1]))
        }
    }

    func testStartupDataMountIsItsOwnExpandableScope() throws {
        let data = URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true)
        let systemRoot = URL(fileURLWithPath: "/")
        guard FileManager.default.fileExists(atPath: data.path) else { throw XCTSkip("No startup Data mount") }
        XCTAssertEqual(DiskUsageScope.mountRoot(for: data), data.path)
        let device = SidebarLocation(section: .devices, name: "Startup", url: systemRoot,
                                     systemImage: "internaldrive")
        let target = try DiskUsageTarget(device: device)
        XCTAssertFalse(target.reportsMissingDataScope)
        XCTAssertEqual(target.scopes.map { $0.root.path }, ["/", data.path])
        XCTAssertTrue(target.scopes.first?.readOnly ?? false)
        XCTAssertNotEqual(target.scopes.first?.mountPath, target.scopes.last?.mountPath)
        if let system = target.scopes.first {
            let users = URL(fileURLWithPath: "/Users", isDirectory: true)
            let metadata = try DiskUsageMetadata.read(users)
            XCTAssertFalse(system.acceptsDirectory(users, info: metadata))
        }
    }

    func testSelectedFolderIsMeasuredFirstWithTheSameTotals() throws {
        try withVolume { scope, _ in
            for name in ["a", "b", "c", ".hidden"] {
                for inner in ["x", "y"] {
                    let folder = scope.root.appendingPathComponent("\(name)/\(inner)", isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try Data(repeating: 1, count: 4096).write(to: folder.appendingPathComponent("file"))
                    try FileManager.default.createDirectory(at: folder.appendingPathComponent(".deferred"),
                                                            withIntermediateDirectories: false)
                    try Data(repeating: 2, count: 8192).write(to: folder.appendingPathComponent(".deferred/file"))
                }
            }
            let plain = try DiskUsageInventory.scan(scope: scope)
            // A path spelled differently from the traversal's must still be found again.
            for requested in ["c/y", ".hidden/x", "c/y/.deferred", "a"] {
                var pending: URL? = URL(fileURLWithPath: scope.root.path + "/" + requested)
                var visited: [String] = []
                let totals = try DiskUsageInventory.scan(scope: scope, inspecting: { visited.append($0.path) },
                                                         prioritized: { accepts in
                    defer { pending = nil }
                    return pending.flatMap { accepts($0) ? $0 : nil }
                })
                XCTAssertEqual(totals, plain, requested)
                let target = scope.root.appendingPathComponent(requested).path
                XCTAssertLessThanOrEqual(visited.firstIndex(of: target) ?? .max, 3, "\(requested): \(visited.prefix(6))")
            }
        }
    }

    @MainActor
    func testMoveDuringScanKeepsScanningAndCorrectsTotals() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            for i in 0..<40 {
                for j in 0..<40 {
                    let folder = root.appendingPathComponent("big/\(i)/\(j)", isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try Data(repeating: 1, count: 4096).write(to: folder.appendingPathComponent("file"))
                }
            }
            try Data(repeating: 3, count: 65_536).write(to: root.appendingPathComponent("move-me"))
            let device = SidebarLocation(section: .devices, name: "Fixture", url: root, systemImage: "externaldrive")
            let target = try DiskUsageTarget(device: device)
            let model = DiskUsageWindowModel(target: target) { _ in }
            model.start()
            var entry: DiskUsageEntry?
            for _ in 0..<6000 where entry == nil {
                entry = model.columns.last?.entries.first { $0.name == "move-me" }
                if entry == nil { try await Task.sleep(for: .milliseconds(5)) }
            }
            model.select(try XCTUnwrap(entry), column: 0)
            XCTAssertTrue(model.isScanning)
            model.moveSelection(toHolding: true)
            for _ in 0..<3000 where model.isBusy { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(model.operationError)
            XCTAssertTrue(model.isScanning, "a move must not restart the scan")
            for _ in 0..<6000 where model.isScanning || model.holdCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(model.isScanning)
            XCTAssertEqual(model.holdCount, 1)
            let scope = try XCTUnwrap(target.scopes.first)
            let fresh = try DiskUsageInventory.scan(scope: scope)
            XCTAssertEqual(model.size(of: .scope(scope, size: nil)), fresh[scope.root])
        }
    }

    /// Foundation's resolvingSymlinksInPath turns /System/Volumes/Data/... into /var/... or /Users/...,
    /// which made every move on the startup disk fail with "changed".
    func testHoldAndRestoreInsideStartupDataScope() throws {
        let device = SidebarLocation(section: .devices, name: "Startup", url: URL(fileURLWithPath: "/"),
                                     systemImage: "internaldrive")
        let target = try DiskUsageTarget(device: device)
        guard target.scopes.count == 2, let startup = target.scopes.last else { throw XCTSkip("No startup Data mount") }
        let temporary = "/private" + FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let directory = startup.root.appendingPathComponent(String(temporary.dropFirst()), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Keep the user's real holding folder out of the test.
        let data = try DiskUsageScope(root: startup.root, name: startup.name,
                                      holdingDirectory: directory.appendingPathComponent(".holding", isDirectory: true))
        let original = directory.appendingPathComponent("held.bin")
        try Data([5]).write(to: original)
        let service = DiskUsageHolding(scope: data)
        try service.hold(entry("held.bin", in: directory, scope: data), size: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        let held = try service.items()
        XCTAssertEqual(held.map(\.status), [DiskUsageHeldItem.Status.held], "\(held)")
        XCTAssertTrue(service.resolve(held, action: .restore).failures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: original), Data([5]))
    }

    @MainActor
    func testDiskUsageWindowRestoresLastContentSize() throws {
        _ = NSApplication.shared
        try withVolume { scope, _ in
            let suite = "QuadFinder.DiskUsageWindowTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let device = SidebarLocation(section: .devices, name: "Fixture", url: scope.root, systemImage: "externaldrive")
            let model = DiskUsageWindowModel(target: try DiskUsageTarget(device: device)) { _ in }
            let first = DiskUsageWindow(model: model, sizeDefaults: defaults, onClose: {})
            first.orderFront(nil)
            let requested = NSSize(width: 910, height: 500)
            first.setContentSize(requested)
            XCTAssertEqual(first.contentRect(forFrameRect: first.frame).size, requested)
            first.close()

            let reopened = DiskUsageWindow(model: model, sizeDefaults: defaults, onClose: {})
            reopened.orderFront(nil)
            XCTAssertEqual(reopened.contentRect(forFrameRect: reopened.frame).size, requested)
            reopened.close()
        }
    }

    @MainActor
    func testNativeCloseSheetCanCancelThenRestore() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let device = SidebarLocation(section: .devices, name: "Fixture", url: root, systemImage: "externaldrive")
        let target = try DiskUsageTarget(device: device)
        let scope = try XCTUnwrap(target.scopes.first)
        let original = root.appendingPathComponent("original")
        try Data([7]).write(to: original)
        try DiskUsageHolding(scope: scope).hold(entry("original", in: root, scope: scope), size: nil)
        let model = DiskUsageWindowModel(target: target) { _ in }
        var closed = false
        let suite = "QuadFinder.DiskUsageWindowTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let window = DiskUsageWindow(model: model, sizeDefaults: defaults) { closed = true }
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) }
            if !closed { window.close() }
        }
        window.makeKeyAndOrderFront(nil)
        model.start()
        for _ in 0..<1500 where !model.holdingLoaded { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(model.holdingLoaded)
        XCTAssertEqual(model.holdCount, 1)

        window.performClose(nil)
        let canceled = try XCTUnwrap(window.attachedSheet)
        XCTAssertEqual(canceled.defaultButtonCell?.title, L10n.tr("ウィンドウに戻る"))
        window.endSheet(canceled, returnCode: .alertFirstButtonReturn)
        for _ in 0..<1500 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(closed)
        XCTAssertEqual(model.holdCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))

        window.performClose(nil)
        let restored = try XCTUnwrap(window.attachedSheet)
        window.endSheet(restored, returnCode: .alertSecondButtonReturn)
        for _ in 0..<1500 where !closed { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(closed)
        XCTAssertEqual(try Data(contentsOf: original), Data([7]))
    }

    @MainActor
    func testCloseDispositions() {
        XCTAssertEqual(DiskUsageWindow.CloseDisposition.decide(busy: false, attachedSheet: false, holds: 0, loading: false), .close)
        XCTAssertEqual(DiskUsageWindow.CloseDisposition.decide(busy: false, attachedSheet: false, holds: 1, loading: false), .prompt)
        XCTAssertEqual(DiskUsageWindow.CloseDisposition.decide(busy: false, attachedSheet: true, holds: 1, loading: false), .wait)
        XCTAssertEqual(DiskUsageWindow.CloseDisposition.decide(busy: true, attachedSheet: false, holds: 1, loading: false), .wait)
        XCTAssertEqual(DiskUsageWindow.CloseDisposition.decide(busy: false, attachedSheet: false, holds: 0, loading: true), .wait)
    }
}
