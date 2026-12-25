import Darwin
import Foundation
import Testing
@testable import QuadFinder

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeFolder(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
}

private func write(_ text: String, to url: URL) throws {
    try Data(text.utf8).write(to: url)
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

private func copyOperation(_ sources: [URL], to target: URL) -> PendingFileOperation {
    PendingFileOperation(kind: .copy, sourcePaneID: nil, targetPaneID: UUID(), sourceURLs: sources, targetDirectoryURL: target)
}

/// Suites which build files of several megabytes. They run one test at a time.
@Suite(.serialized) enum LargeFileTests {}

extension LargeFileTests {
@Suite("Confirmed findings: large text") @MainActor
struct LargeTextFindingTests {
    private func open(_ data: Data) async throws -> (LargeTextEditorController, URL, URL) {
        let folder = try temporaryFolder()
        let url = folder.appendingPathComponent("large.txt")
        try data.write(to: url)
        let controller = LargeTextEditorController()
        await controller.select(url, encoding: .utf8)
        controller.enableEditing()
        return (controller, url, folder)
    }

    private func numberedLines(_ bytes: Int) -> String {
        var text = ""
        var line = 0
        while text.utf8.count < bytes { text += "line \(line)\n"; line += 1 }
        return text
    }

    // F1
    @Test func savingAgainKeepsTheSavedContent() async throws {
        let original = numberedLines(200_000)
        let (controller, url, folder) = try await open(Data(original.utf8))
        defer { try? FileManager.default.removeItem(at: folder) }
        controller.userChanged("XYZ" + controller.text)
        _ = try await controller.save()
        _ = try await controller.save()
        #expect(try Data(contentsOf: url) == Data(("XYZ" + original).utf8))

        // Saves started together, many more than the machine has cores.
        let saves = (0..<30).map { _ in Task { @MainActor in _ = try await controller.save() } }
        for save in saves { try await save.value }
        #expect(try Data(contentsOf: url) == Data(("XYZ" + original).utf8))
    }

    // F1, F5: a same-size edit must not be read back from the page cache.
    @Test func aSameSizeEditSurvivesPagingAndSavingAgain() async throws {
        let original = numberedLines(3_000_000)
        let (controller, url, folder) = try await open(Data(original.utf8))
        defer { try? FileManager.default.removeItem(at: folder) }
        controller.userChanged("LINE" + controller.text.dropFirst(4))
        _ = try await controller.save()
        await controller.loadWindow(at: 0)
        #expect(controller.text.hasPrefix("LINE 0\n"))
        _ = try await controller.save()
        #expect(try Data(contentsOf: url) == Data(("LINE" + original.dropFirst(4)).utf8))
    }

    // F2
    @Test func windowEdgesStayBetweenJapaneseCharacters() async throws {
        let original = String(repeating: "あ", count: 1_000_000)
        let (controller, url, folder) = try await open(Data(original.utf8))
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!controller.text.contains("\u{FFFD}"))
        await controller.loadWindow(at: 1_000_001) // inside a character
        #expect(!controller.text.contains("\u{FFFD}"))
        controller.userChanged(controller.text + "末")
        _ = try await controller.save()
        let saved = try #require(String(data: try Data(contentsOf: url), encoding: .utf8))
        #expect(saved.utf8.count == original.utf8.count + 3)
        #expect(saved.replacingOccurrences(of: "末", with: "") == original)
    }

    // F2: opening files whose first 2 MiB stop inside a character.
    @Test func largeJapaneseFilesAreRecognised() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let utf8 = folder.appendingPathComponent("utf8.txt")
        // Over 1,000,000 lines makes it large. The 2 MiB window ends 2 bytes into a line,
        // which is inside its first character.
        try write(String(repeating: "あああ\n", count: 1_100_000), to: utf8)
        let loaded = try TextModuleIO.load(utf8)
        #expect(loaded.isWindowed && !loaded.isBinary)
        #expect(loaded.encoding == .utf8)
        #expect(loaded.text.allSatisfy { $0 == "あ" || $0.isNewline })

        // 7 bytes a line in Shift_JIS: the window ends 1 byte into a character.
        let shiftJIS = folder.appendingPathComponent("sjis.txt")
        try #require(String(repeating: "あああ\n", count: 1_200_000).data(using: .shiftJIS)).write(to: shiftJIS)
        #expect(try TextModuleIO.load(shiftJIS).encoding == .shiftJIS)
        #expect(try TextModuleIO.load(shiftJIS, forcedEncoding: .shiftJIS).encoding == .shiftJIS)
    }

    // F2: lines longer than 64 KiB, where a page cannot start at a line end.
    @Test(arguments: [TextDocumentEncoding.shiftJIS, .eucJP, .iso2022JP],
          // Every byte of 亜 can start a character in Shift_JIS and in EUC-JP.
          ["亜", "亜あア漢字ｱｲab 表"])
    func longJapaneseLinesAreCutBetweenCharacters(encoding: TextDocumentEncoding, unit: String) async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("large.txt")
        let repeats = 5_000_000 / unit.utf8.count
        // A short line first: the long one must not make the first page end after it.
        let original = "title\n" + String(repeating: unit, count: repeats) + "\nend\n"
        try #require(original.data(using: encoding.stringEncoding)).write(to: url)
        let controller = LargeTextEditorController()
        await controller.select(url, encoding: encoding)

        // Page by page to the end: nothing is lost, repeated or garbled.
        var joined = controller.text
        var pages = 1
        while controller.hasNext, pages < 10 {
            let previous = controller.offset
            controller.next()
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while controller.offset == previous || controller.isLoading, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard controller.offset != previous else { break } // stuck; fails below
            joined += controller.text
            pages += 1
        }
        #expect(pages < 10 && !controller.hasNext)
        let complete = joined == original // the texts are too long to print
        #expect(complete)

        // Anywhere, including inside characters and escape sequences.
        let whole = original as NSString
        for offset in Array(6..<20) + [70_001, 70_002, 1_000_003, 2_500_000, 2_500_001] {
            await controller.loadWindow(at: UInt64(offset))
            let page = controller.text as NSString
            #expect(page.length > 1_000, "\(offset)")
            // Both ends of the page; searching for all of it in repeated text takes very long.
            for end in [NSRange(location: 0, length: min(500, page.length)),
                        NSRange(location: max(0, page.length - 500), length: min(500, page.length))] {
                let found = whole.range(of: page.substring(with: end), options: .literal).location != NSNotFound
                #expect(found, "\(offset)")
            }
            #expect(!controller.text.contains("\u{FFFD}"), "\(offset)")
        }
    }

    // F2: JIS X 0212 takes three bytes in EUC-JP, 0x8F and two more. Foundation cannot decode
    // these, so only the place of the cut is checked.
    @Test func threeByteEUCJPCharactersAreNotCut() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("large.txt")
        var bytes = Data(capacity: 3_000_000)
        for _ in 0..<1_000_000 { bytes.append(contentsOf: [0x8F, 0xB0, 0xA1]) }
        try bytes.write(to: url)
        let controller = LargeTextEditorController()
        await controller.select(url, encoding: .eucJP)

        for offset: UInt64 in [1_000_000, 1_000_001, 1_000_002, 2_999_000] {
            await controller.loadWindow(at: offset)
            #expect(!controller.text.isEmpty, "\(offset)")
            #expect(controller.offset % 3 == 0, "\(offset)")
        }
    }

    // A cut which starts from the end of the shown page is the one found without it.
    @Test(arguments: [TextDocumentEncoding.shiftJIS, .eucJP, .iso2022JP], ["亜", "亜あア漢字ｱｲab 表"])
    func theNextPageIsTheSameAsAfterAJump(encoding: TextDocumentEncoding, unit: String) async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("large.txt")
        let original = String(repeating: unit, count: 5_000_000 / unit.utf8.count)
        try #require(original.data(using: encoding.stringEncoding)).write(to: url)
        let controller = LargeTextEditorController()
        await controller.select(url, encoding: encoding)
        controller.next()
        try await settle(controller)
        #expect(controller.offset > 0)

        let fresh = LargeTextEditorController()
        await fresh.select(url, encoding: encoding)
        await fresh.loadWindow(at: fresh.size - 10) // the last page leaves no known cut behind
        await fresh.loadWindow(at: controller.offset)
        #expect(fresh.offset == controller.offset)
        let same = fresh.text == controller.text
        #expect(same)
    }

    @Test func thePageAskedForLastIsShown() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("large.txt")
        try #require(String(repeating: "亜", count: 10_000_000).data(using: .shiftJIS)).write(to: url)
        let controller = LargeTextEditorController()
        await controller.select(url, encoding: .shiftJIS)

        for _ in 0..<20 {
            await controller.loadWindow(at: 8_000_000)
            controller.goToOffset(19_999_000)
            controller.goToOffset(0)
            try await settle(controller)
            #expect(controller.offset == 0 && controller.error == nil)
        }
    }

    /// Waits for the page loads started by hand: not loading for a few polls in a row.
    private func settle(_ controller: LargeTextEditorController) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        var quiet = 0
        while quiet < 10, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            quiet = controller.isLoading ? 0 : quiet + 1
        }
        #expect(quiet >= 10)
    }

    // F2: the first 2 MiB of a large ISO-2022-JP file stop inside an escape sequence or a character.
    @Test(arguments: [false, true])
    func largeISO2022JPFilesAreRecognised(inOneLine: Bool) throws {
        let original = inOneLine
            ? String(repeating: "\n", count: 1_100_000) + String(repeating: "亜", count: 4_000_000)
            : String(repeating: "亜あ\n", count: 1_100_000)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("jis.txt")
        try #require(original.data(using: .iso2022JP)).write(to: url)
        for forced in [nil, TextDocumentEncoding.iso2022JP] {
            let loaded = try TextModuleIO.load(url, forcedEncoding: forced)
            #expect(loaded.isWindowed && !loaded.isBinary)
            #expect(loaded.encoding == .iso2022JP)
            let isStart = original.hasPrefix(loaded.text) // too long to print
            #expect(isStart)
            #expect(loaded.text.count > 500_000)
        }
    }

    // S1: after "discard" a failed re-read must not leave a choice which does nothing.
    @Test func anEncodingCanBeChosenAgainAfterAFailedReload() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("sjis.txt")
        try #require("日本語の文章".data(using: .shiftJIS)).write(to: url)
        let model = TextEditorDocumentModel()
        await model.select(url)
        try #require(model.encoding == .shiftJIS && model.pickedEncoding == .shiftJIS)
        model.textChanged("edited")
        model.chooseEncoding(.utf8, hasUnsavedChanges: model.isDirty)
        // What "discard" does; the file is not UTF-8.
        model.cancelEncodingChange()
        model.discardChanges()
        await model.reload(forced: .utf8)
        guard case .failed = model.state else { Issue.record("expected a failure"); return }
        #expect(!model.isDirty)
        #expect(model.pickedEncoding == nil)

        await model.chooseEncoding(.shiftJIS, hasUnsavedChanges: model.isDirty)?.value
        #expect(model.state == .ready)
        #expect(model.text == "日本語の文章")
        #expect(model.pickedEncoding == .shiftJIS)
    }

    // F2: bytes which are not UTF-8 are shown, but never written back.
    @Test func aPageWhichIsNotUTF8IsNotRewritten() async throws {
        var data = Data("head\n".utf8); data.append(0xFF); data.append(Data("\ntail\n".utf8))
        let (controller, url, folder) = try await open(data)
        defer { try? FileManager.default.removeItem(at: folder) }
        controller.userChanged("changed")
        _ = try await controller.save()
        #expect(try Data(contentsOf: url) == data)
    }

    // F5
    @Test(arguments: [70_000, 5_000_000, 9_000_000])
    func editingOneCharacterKeepsTheRestOfTheFile(size: Int) async throws {
        let original = String(numberedLines(size).prefix(size))
        let (controller, url, folder) = try await open(Data(original.utf8))
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(controller.text.utf8.count == min(size, Int(LargeTextEditorController.windowBytes)))
        controller.userChanged("!" + controller.text)
        _ = try await controller.save()
        #expect(try Data(contentsOf: url) == Data(("!" + original).utf8))
    }

    // F6
    @Test func editsStayUnsavedUntilTheFileIsReplaced() async throws {
        let (controller, url, folder) = try await open(Data(numberedLines(3_000_000).utf8))
        defer { try? FileManager.default.removeItem(at: folder) }
        controller.userChanged("edited" + controller.text)
        await controller.loadWindow(at: LargeTextEditorController.windowBytes)
        #expect(controller.isDirty)
        try write("changed by another application", to: url)
        await #expect(throws: (any Error).self) { _ = try await controller.save() }
        #expect(controller.isDirty)
        #expect(try String(contentsOf: url, encoding: .utf8) == "changed by another application")
    }
    // F5: the file the pieces point into became shorter.
    @Test func aShortenedOriginalIsNotWrittenAsAShorterDocument() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("large.txt"), copy = folder.appendingPathComponent("copy.txt")
        try Data(repeating: 0x61, count: 70_000).write(to: url)
        try Data().write(to: copy)
        let table = LargeTextPieceTable(originalLength: 100_000)
        let output = try FileHandle(forWritingTo: copy)
        defer { try? output.close() }
        await #expect(throws: (any Error).self) {
            try await table.write(originalURL: url, reader: LargeTextPageReader(), to: output)
        }
    }
}
}

/// Progress arrives on the copying thread only.
private final class Once: @unchecked Sendable {
    private var used = false
    func first() -> Bool { defer { used = true }; return !used }
}

@Suite("Confirmed findings: copy and transfer")
struct CopyFindingTests {
    // F4
    @Test(arguments: [(2, 1), (30, 20)])
    func aFileAppearingDuringACopyIsKept(count: Int, racedIndex: Int) async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("source"), target = base.appendingPathComponent("target")
        try makeFolder(source); try makeFolder(target)
        let files = (0..<count).map { source.appendingPathComponent("file\($0)") }
        for file in files { try write("mine", to: file) }
        let raced = target.appendingPathComponent("file\(racedIndex)")
        // The finding is in the cloning path, so the test must take it.
        try #require(FileCloneStrategy.system.canClone(files[0], raced))
        let appeared = Once() // the other application creates its file only once
        await #expect(throws: PartialOperationFailure.self) {
            _ = try await FileSystemService().perform(copyOperation(files, to: target)) { progress in
                if progress.completedItems == racedIndex, appeared.first() { try? write("theirs", to: raced) }
            }
        }
        #expect(try String(contentsOf: raced, encoding: .utf8) == "theirs")
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).count == racedIndex + 1)
    }

    /// A folder `source` holding 30 files, a link, and a folder `sub` with 30 more.
    private func folderToCopy(in base: URL) throws -> (source: URL, target: URL) {
        let source = base.appendingPathComponent("source"), target = base.appendingPathComponent("target")
        try makeFolder(source.appendingPathComponent("sub")); try makeFolder(target)
        for index in 0..<30 {
            try write("mine", to: source.appendingPathComponent("file\(index)"))
            try write("mine", to: source.appendingPathComponent("sub/file\(index)"))
        }
        try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("link").path,
                                                   withDestinationPath: "file0")
        return (source, target)
    }

    /// The order in which a folder's items are copied.
    private func copyOrder(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map(\.lastPathComponent)
    }

    private func remaining(_ folder: URL) throws -> Set<String> {
        Set(try FileManager.default.subpathsOfDirectory(atPath: folder.path))
    }

    private func strategy(cloning: Bool) -> FileCloneStrategy {
        cloning ? .system : FileCloneStrategy(canClone: { _, _ in false }, clone: { _, _ in false })
    }

    // F4: inside a folder which is being copied.
    @Test(arguments: [true, false], ["", "sub"])
    func aFileAppearingInsideACopiedFolderIsKept(cloning: Bool, level: String) async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let (source, target) = try folderToCopy(in: base)
        let folder = level.isEmpty ? source : source.appendingPathComponent(level)
        let name = try #require(copyOrder(folder).last { $0 != "sub" && $0 != "link" })
        let relative = level.isEmpty ? name : "\(level)/\(name)"
        let raced = target.appendingPathComponent("source/\(relative)")
        let appeared = Once()
        await #expect(throws: PartialOperationFailure.self) {
            _ = try await FileSystemService(cloneStrategy: strategy(cloning: cloning))
                .perform(copyOperation([source], to: target)) { progress in
                    // As soon as the folder which will hold it exists.
                    let holder = raced.deletingLastPathComponent()
                    if progress.completedItems > 0, exists(holder), !exists(raced), appeared.first() {
                        try? write("theirs", to: raced)
                    }
                }
        }
        #expect((try? String(contentsOf: raced, encoding: .utf8)) == "theirs")
        #expect(try remaining(target.appendingPathComponent("source")) == (level.isEmpty ? [relative] : [level, relative]))
    }

    // F4: a file which was already copied and then changed by another application is theirs too.
    @Test(arguments: [true, false])
    func aCopiedFileWhichWasChangedIsKept(cloning: Bool) async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let (source, target) = try folderToCopy(in: base)
        let files = try copyOrder(source).filter { $0 != "sub" && $0 != "link" }
        let copy = target.appendingPathComponent("source")
        let changed = copy.appendingPathComponent(files[0]), raced = copy.appendingPathComponent(files[29])
        let change = Once(), appeared = Once()
        await #expect(throws: PartialOperationFailure.self) {
            _ = try await FileSystemService(cloneStrategy: strategy(cloning: cloning))
                .perform(copyOperation([source], to: target)) { progress in
                    // The report for a file comes once it is complete.
                    if progress.currentURL?.lastPathComponent == files[1], exists(changed), change.first() {
                        try? write("edited by another application", to: changed)
                        if appeared.first() { try? write("theirs", to: raced) }
                    }
                }
        }
        #expect((try? String(contentsOf: changed, encoding: .utf8)) == "edited by another application")
        #expect((try? String(contentsOf: raced, encoding: .utf8)) == "theirs")
        #expect(try remaining(copy) == [files[0], files[29]])
    }

    // F4: with nobody interfering a cancelled copy leaves nothing.
    @Test(arguments: [true, false])
    func aCancelledFolderCopyLeavesNothing(cloning: Bool) async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let (source, target) = try folderToCopy(in: base)
        await #expect(throws: CancellationError.self) {
            _ = try await FileSystemService(cloneStrategy: strategy(cloning: cloning))
                .perform(copyOperation([source], to: target)) { progress in
                    if progress.completedItems == 50 { withUnsafeCurrentTask { $0?.cancel() } }
                }
        }
        #expect(!exists(target.appendingPathComponent("source")))
    }

    private func setAttribute(_ name: String, _ value: String, on url: URL) throws {
        try #require(setxattr(url.path, name, value, value.utf8.count, 0, 0) == 0)
    }

    private func attribute(_ name: String, of url: URL) -> String? {
        var buffer = [UInt8](repeating: 0, count: 256)
        let size = getxattr(url.path, name, &buffer, buffer.count, 0, 0)
        return size < 0 ? nil : String(decoding: buffer.prefix(size), as: UTF8.self)
    }

    // F18: both the cloning copy and the byte copy used for other volumes.
    @Test(arguments: [true, false])
    func copiesKeepTagsAndResourceForks(cloning: Bool) async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = base.appendingPathComponent("folder"), target = base.appendingPathComponent("target")
        try makeFolder(folder); try makeFolder(target)
        try setAttribute("com.example.tag", "folder tag", on: folder)
        for index in 0..<40 {
            let file = folder.appendingPathComponent("file\(index)")
            try write("data", to: file)
            try setAttribute("com.example.tag", "tag \(index)", on: file)
            try setAttribute("com.apple.ResourceFork", "fork \(index)", on: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        }
        let strategy = cloning ? FileCloneStrategy.system
            : FileCloneStrategy(canClone: { _, _ in false }, clone: { _, _ in false })
        _ = try await FileSystemService(cloneStrategy: strategy).perform(copyOperation([folder], to: target)) { _ in }
        let copy = target.appendingPathComponent("folder")
        #expect(attribute("com.example.tag", of: copy) == "folder tag")
        for index in 0..<40 {
            let file = copy.appendingPathComponent("file\(index)")
            #expect(attribute("com.example.tag", of: file) == "tag \(index)")
            #expect(attribute("com.apple.ResourceFork", of: file) == "fork \(index)")
        }
    }

    private func transferPlan(_ source: URL, _ target: URL, policy: TransferConflictPolicy) async throws -> TransferExecutionPlan {
        try await TransferPlanningService().makePlan(TransferPlanRequest(
            kind: .copy, sourceURLs: [source], targetDirectoryURL: target,
            sourceAccessBookmark: nil, targetAccessBookmark: nil), policy: policy)
    }

    // F19 (needs a case-insensitive volume, the macOS default)
    @Test func synchronizingNamesWhichDifferOnlyInCaseTrashesNothingExtra() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("source/folder"), targetRoot = base.appendingPathComponent("target")
        let target = targetRoot.appendingPathComponent("folder")
        try makeFolder(source.appendingPathComponent("Docs")); try makeFolder(target.appendingPathComponent("docs"))
        for index in 0..<50 {
            try write("new \(index)", to: source.appendingPathComponent("File\(index).txt"))
            try write("old", to: target.appendingPathComponent("file\(index).txt"))
        }
        try write("new", to: source.appendingPathComponent("Docs/A.txt"))
        try write("old", to: target.appendingPathComponent("docs/a.txt"))
        var plan = try await transferPlan(source, targetRoot, policy: .synchronize)
        #expect(plan.deleteCount == 0)
        plan.confirmationStage = 2
        _ = try await TransferExecutionService().execute(plan, allowsOverwrite: true, allowsDelete: true)
        #expect(try String(contentsOf: target.appendingPathComponent("Docs/A.txt"), encoding: .utf8) == "new")
        for index in 0..<50 {
            #expect(try String(contentsOf: target.appendingPathComponent("File\(index).txt"), encoding: .utf8) == "new \(index)")
        }
    }

    // F27
    @Test func automaticNamesSkipBrokenLinks() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("source/same.txt"), target = base.appendingPathComponent("target")
        try makeFolder(source.deletingLastPathComponent()); try makeFolder(target)
        try write("source", to: source); try write("old", to: target.appendingPathComponent("same.txt"))
        for name in ["same copy.txt"] + (2...30).map({ "same copy \($0).txt" }) {
            try FileManager.default.createSymbolicLink(atPath: target.appendingPathComponent(name).path,
                                                       withDestinationPath: "/nonexistent")
        }
        var plan = try await transferPlan(source, target, policy: .autoRename)
        // Stops here rather than looping for ever in the execution below.
        try #require(plan.actions.first?.targetURL.lastPathComponent == "same copy 31.txt")
        plan.confirmationStage = 2
        _ = try await TransferExecutionService().execute(plan, allowsOverwrite: false, allowsDelete: false)
        #expect(try String(contentsOf: target.appendingPathComponent("same copy 31.txt"), encoding: .utf8) == "source")
    }

    // F29
    @Test(arguments: [1, 30])
    func foldersHoldingPackagesCanBeSynchronized(packages: Int) async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("source"), target = base.appendingPathComponent("target")
        for root in [source, target] {
            for index in 0..<packages {
                let contents = root.appendingPathComponent("App\(index).app/Contents")
                try makeFolder(contents)
                try write("payload \(index)", to: contents.appendingPathComponent("payload"))
            }
        }
        try write("new", to: source.appendingPathComponent("new.txt"))
        let result = try await FolderComparisonService().compare(ComparisonRequest(
            sourcePaneID: UUID(), targetPaneID: UUID(), sourceURL: source, targetURL: target,
            sourceBookmark: nil, targetBookmark: nil, usesChecksums: false)) { _ in }
        let preview = SyncPreviewBuilder.make(from: result, mode: .missingOnly, allowsOverwrite: false, allowsDelete: false)
        let plan = SyncExecutionPlan(mode: preview.mode, sourceSnapshot: preview.sourceSnapshot,
                                     targetSnapshot: preview.targetSnapshot, sourceBookmark: nil, targetBookmark: nil,
                                     actions: preview.actions, allowsOverwrite: false, allowsDelete: false, confirmationStage: 2)
        _ = try await FileSystemService().perform(PendingFileOperation(
            kind: .sync, sourcePaneID: nil, targetPaneID: UUID(), sourceURLs: plan.actions.compactMap(\.sourceURL),
            targetDirectoryURL: target, syncPlan: plan)) { _ in }
        #expect(exists(target.appendingPathComponent("new.txt")))
    }

    // F31
    @Test func newerOnlyNeverReplacesANewerFileWithAnOlderOne() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("source/same.txt"), target = base.appendingPathComponent("target")
        let existing = target.appendingPathComponent("same.txt")
        try makeFolder(source.deletingLastPathComponent()); try makeFolder(target)
        try write("older", to: source); try write("newer", to: existing)
        for (url, date) in [(source, 100.0), (existing, 300.0)] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: date)], ofItemAtPath: url.path)
        }
        var plan = try await transferPlan(source, target, policy: .newerOnly)
        #expect(plan.actions.map(\.kind) == [.skip])
        #expect(plan.selectedActions.isEmpty)
        plan.confirmationStage = 2
        _ = try await TransferExecutionService().execute(plan, allowsOverwrite: true, allowsDelete: true)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "newer")
    }

    // F32
    @Test func synchronizationReallyMovesExtraItemsToTheTrashOnlyWhenAllowed() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("source/folder"), targetRoot = base.appendingPathComponent("target")
        let extra = targetRoot.appendingPathComponent("folder/extra-\(UUID().uuidString).txt")
        try makeFolder(source); try makeFolder(extra.deletingLastPathComponent())
        try write("extra", to: extra)
        var plan = try await transferPlan(source, targetRoot, policy: .synchronize)
        plan.confirmationStage = 2
        await #expect(throws: TransferPlanError.deletionNotConfirmed) {
            _ = try await TransferExecutionService().execute(plan, allowsOverwrite: true, allowsDelete: false)
        }
        #expect(exists(extra))
        let outcome = try await TransferExecutionService().execute(plan, allowsOverwrite: true, allowsDelete: true)
        #expect(!exists(extra))
        guard case .trashed(let original, let trashed?) = try #require(outcome.historySteps.first) else {
            Issue.record("expected a trashed step"); return
        }
        #expect(original.lastPathComponent == extra.lastPathComponent)
        #expect(try String(contentsOf: trashed, encoding: .utf8) == "extra")
        try? FileManager.default.removeItem(at: trashed)
    }
}

@Suite("Confirmed findings: history, failures and panes") @MainActor
struct HistoryFindingTests {
    private func move(_ from: URL, _ to: URL) throws -> HistoryStep {
        try FileManager.default.moveItem(at: from, to: to)
        return .moved(from: from, to: to)
    }

    private func entry(_ name: String, _ steps: [HistoryStep]) -> OperationHistoryEntry {
        .init(kind: .move, summary: name, steps: steps, itemCount: steps.count)
    }

    // F21
    @Test(arguments: [2, 30])
    func redoRunsInTheOriginalOrder(count: Int) throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = OperationHistoryStore(fileURL: folder.appendingPathComponent("journal.json"))
        let names = (0...count).map { folder.appendingPathComponent("name\($0)") }
        try write("x", to: names[0])
        // A chain of renames: each depends on the one before.
        for index in 0..<count { store.record(entry("\(index)", [try move(names[index], names[index + 1])])) }
        for _ in 0..<count { try store.undo() }
        #expect(exists(names[0]))
        for _ in 0..<count { try store.redo() }
        #expect(exists(names[count]))
    }

    // F22
    @Test(arguments: [false, true])
    func aPartlyFailedUndoDoesNotBlockTheHistory(restoresFolder: Bool) throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = OperationHistoryStore(fileURL: folder.appendingPathComponent("journal.json"))
        let a = folder.appendingPathComponent("A"), b = folder.appendingPathComponent("B")
        let destination = folder.appendingPathComponent("D"), earlier = folder.appendingPathComponent("earlier")
        for directory in [a, b, destination] { try makeFolder(directory) }
        try write("e", to: earlier)
        store.record(entry("earlier", [try move(earlier, folder.appendingPathComponent("renamed"))]))
        var steps: [HistoryStep] = []
        try write("a", to: a.appendingPathComponent("a.txt"))
        steps.append(try move(a.appendingPathComponent("a.txt"), destination.appendingPathComponent("a.txt")))
        for index in 0..<30 {
            try write("b", to: b.appendingPathComponent("b\(index)"))
            steps.append(try move(b.appendingPathComponent("b\(index)"), destination.appendingPathComponent("b\(index)")))
        }
        store.record(entry("two folders", steps))
        try FileManager.default.removeItem(at: a)

        #expect { try store.undo() } throws: { $0.localizedDescription.contains("30") && $0.localizedDescription.contains("31") }
        #expect(exists(b.appendingPathComponent("b29")))
        if restoresFolder {
            try makeFolder(a)
            try store.undo()
            #expect(exists(a.appendingPathComponent("a.txt")))
        } else {
            #expect(throws: (any Error).self) { try store.undo() }
        }
        try store.undo()
        #expect(exists(earlier))
        // What was restored can be redone.
        try store.redo()
        #expect(!exists(earlier))
        if restoresFolder { try store.redo() }
        try store.redo()
        #expect(exists(destination.appendingPathComponent("b29")))
    }

    // F22 (redo)
    @Test func aPartlyFailedRedoRecordsWhatWasDone() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = OperationHistoryStore(fileURL: folder.appendingPathComponent("journal.json"))
        let a = folder.appendingPathComponent("A"), destination = folder.appendingPathComponent("D")
        try makeFolder(a); try makeFolder(destination)
        try write("1", to: a.appendingPathComponent("1")); try write("2", to: folder.appendingPathComponent("2"))
        store.record(entry("two", [try move(folder.appendingPathComponent("2"), destination.appendingPathComponent("2")),
                                   try move(a.appendingPathComponent("1"), a.appendingPathComponent("moved"))]))
        try store.undo()
        // Passes the check before the redo and fails while it runs.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: a.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: a.path) }
        #expect(throws: (any Error).self) { try store.redo() }
        #expect(exists(destination.appendingPathComponent("2")))
        try store.undo()
        #expect(exists(folder.appendingPathComponent("2")))
    }

    /// An entry which replaced `target` without the Trash holding the old item, so it can be locked.
    private func replacedEntry(in folder: URL, movesSource: Bool) throws
        -> (entry: OperationHistoryEntry, source: URL, target: URL, old: URL) {
        let source = folder.appendingPathComponent("source-\(UUID().uuidString)")
        let target = folder.appendingPathComponent("target-\(UUID().uuidString)")
        let old = folder.appendingPathComponent("old-\(UUID().uuidString)")
        try write("new content", to: target); try write("old", to: old)
        if !movesSource { try write("new content", to: source) }
        let fingerprint = try #require(HistoryFingerprint.capture(target))
        let step = HistoryStep.replaced(source: source, target: target, oldTrashURL: old, sourceFingerprint: fingerprint,
                                        newFingerprint: fingerprint, movesSource: movesSource)
        return (entry("replaced", [step]), source, target, old)
    }

    private func lock(_ url: URL, _ locked: Bool) throws {
        try FileManager.default.setAttributes([.immutable: locked], ofItemAtPath: url.path)
    }

    // F22: a single step which fails halfway.
    @Test(arguments: [true, false], [true, false])
    func aReplacementWhichCannotBeUndoneIsPutBack(movesSource: Bool, unlocks: Bool) throws {
        let folder = try temporaryFolder()
        let store = OperationHistoryStore(fileURL: folder.appendingPathComponent("journal.json"))
        let earlier = folder.appendingPathComponent("earlier")
        try write("e", to: earlier)
        store.record(entry("earlier", [try move(earlier, folder.appendingPathComponent("renamed"))]))
        let (replaced, source, target, old) = try replacedEntry(in: folder, movesSource: movesSource)
        store.record(replaced)
        try lock(old, true)
        defer {
            try? lock(old, false); try? lock(target, false)
            try? FileManager.default.removeItem(at: folder)
        }

        #expect { try store.undo() } throws: { !($0 is HistoryError) }
        #expect((try? String(contentsOf: target, encoding: .utf8)) == "new content")
        #expect(exists(source) == !movesSource)
        if unlocks {
            try lock(old, false)
            try store.undo()
            #expect(try String(contentsOf: target, encoding: .utf8) == "old")
            #expect(try String(contentsOf: source, encoding: .utf8) == "new content")
        } else {
            #expect(throws: (any Error).self) { try store.undo() }
            #expect((try? String(contentsOf: target, encoding: .utf8)) == "new content")
        }
        try store.undo()
        #expect(exists(earlier))
    }

    // F22: the replacing item itself cannot be set aside; the undo before it stays possible.
    @Test(arguments: [true, false])
    func aReplacementWhoseTargetIsLockedDoesNotBlockEarlierUndos(movesSource: Bool) throws {
        let folder = try temporaryFolder()
        let store = OperationHistoryStore(fileURL: folder.appendingPathComponent("journal.json"))
        let earlier = folder.appendingPathComponent("earlier")
        try write("e", to: earlier)
        store.record(entry("earlier", [try move(earlier, folder.appendingPathComponent("renamed"))]))
        let (replaced, _, target, _) = try replacedEntry(in: folder, movesSource: movesSource)
        store.record(replaced)
        try lock(target, true)
        defer {
            try? lock(target, false)
            try? FileManager.default.removeItem(at: folder)
        }

        #expect(throws: (any Error).self) { try store.undo() }
        #expect((try? String(contentsOf: target, encoding: .utf8)) == "new content")
        #expect(throws: (any Error).self) { try store.undo() }
        try store.undo()
        #expect(exists(earlier))
        #expect((try? String(contentsOf: target, encoding: .utf8)) == "new content")
    }

    // F22 (redo): the old item is not left in the Trash when the new one cannot be put there.
    @Test(arguments: [true, false])
    func aReplacementWhichCannotBeRedoneLeavesTheOldItem(movesSource: Bool) throws {
        let folder = try temporaryFolder()
        let journal = folder.appendingPathComponent("journal.json")
        let source = folder.appendingPathComponent("source"), target = folder.appendingPathComponent("target-\(UUID().uuidString)")
        try write("new content", to: source); try write("old", to: target)
        let fingerprint = try #require(HistoryFingerprint.capture(source))
        var undone = entry("replaced", [.replaced(source: source, target: target, oldTrashURL: nil, sourceFingerprint: fingerprint,
                                                  newFingerprint: fingerprint, movesSource: movesSource)])
        undone.isUndone = true
        try JSONEncoder().encode([undone]).write(to: journal)
        let store = OperationHistoryStore(fileURL: journal)
        // A locked file cannot be moved, an unreadable one cannot be copied.
        func block(_ blocked: Bool) throws {
            if movesSource { try lock(source, blocked) }
            else { try FileManager.default.setAttributes([.posixPermissions: blocked ? 0 : 0o600], ofItemAtPath: source.path) }
        }
        try block(true)
        defer { try? block(false); try? FileManager.default.removeItem(at: folder) }

        #expect(throws: (any Error).self) { try store.redo() }
        #expect((try? String(contentsOf: target, encoding: .utf8)) == "old")
        try block(false)
        try store.redo()
        #expect(try String(contentsOf: target, encoding: .utf8) == "new content")
    }

    // F23: a synchronizing comparison transfer.
    @Test func aFailedSynchronizingTransferIsShown() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = WorkspaceStore(persistence: MemoryWorkspacePersistence(storage: .init()))
        let plan = TransferExecutionPlan(kind: .copy, policy: .synchronize, sourceURLs: [], targetDirectoryURL: folder,
                                         sourceAccessBookmark: nil, targetAccessBookmark: nil, actions: [], confirmationStage: 1)
        store.operationQueue.enqueue(PendingFileOperation(
            kind: .copy, sourcePaneID: nil, targetPaneID: UUID(), sourceURLs: [], targetDirectoryURL: folder,
            transferPlan: plan))
        await store.operationQueue.waitUntilIdle()
        #expect(store.error != nil)
    }

    // F30: a saved state which names another pane than the active one.
    @Test func aSavedMaximizedPaneFollowsTheActiveOne() throws {
        let store = WorkspaceStore(persistence: MemoryWorkspacePersistence(storage: .init()))
        while store.canAddPane { store.addPane() }
        var state = store.state
        state.maximizedPaneID = try #require(state.orderedPaneIDs.first { $0 != state.activePaneID })
        state.normalize()
        #expect(state.maximizedPaneID == state.activePaneID)
    }

    // F23
    @Test func undoAndSyncFailuresAreShownWithTheQueuePanelClosed() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = WorkspaceStore(persistence: MemoryWorkspacePersistence(storage: .init()))
        store.operationQueue.enqueue(PendingFileOperation(
            kind: .move, sourcePaneID: nil, targetPaneID: UUID(), sourceURLs: [], targetDirectoryURL: folder,
            historyReplay: .init(entryID: UUID(), direction: .undo)))
        await store.operationQueue.waitUntilIdle()
        #expect(store.error != nil)

        store.error = nil
        let empty = DirectorySnapshot(directoryURL: folder, entries: [:])
        store.operationQueue.enqueue(PendingFileOperation(
            kind: .sync, sourcePaneID: nil, targetPaneID: UUID(), sourceURLs: [], targetDirectoryURL: folder,
            syncPlan: SyncExecutionPlan(mode: .missingOnly, sourceSnapshot: empty, targetSnapshot: empty,
                                        sourceBookmark: nil, targetBookmark: nil, actions: [],
                                        allowsOverwrite: false, allowsDelete: false, confirmationStage: 1)))
        await store.operationQueue.waitUntilIdle()
        #expect(store.error != nil)
    }

    // F30
    @Test func theMaximizedPaneIsTheOneBeingOperatedOn() {
        let store = WorkspaceStore(persistence: MemoryWorkspacePersistence(storage: .init()))
        while store.canAddPane { store.addPane() }
        store.toggleMaximize()
        for _ in 0..<8 {
            store.activateNext()
            #expect(store.state.maximizedPaneID == store.state.activePaneID)
        }
        store.activatePane(number: 2)
        #expect(store.state.maximizedPaneID == store.state.activePaneID)
        store.toggleMaximize()
        store.activateNext()
        #expect(store.state.maximizedPaneID == nil)
    }
}

@Suite("Confirmed findings: documents")
struct DocumentationFindingTests {
    private func read(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    // F33
    @Test func commandOptionDragIsDocumentedAsCreatingAliases() throws {
        let readme = try read("README.md")
        #expect(!readme.contains("Command+Optionはsymbolic link"))
        #expect(!readme.contains("symbolic link"))
        #expect(readme.contains("Command+Option+ドラッグで複数項目のFinderエイリアスを作成"))
        #expect(!(try read("STATUS.md")).contains("コピー・移動・シンボリックリンクの操作"))
        #expect(!(try read("docs/implementation_matrix.md")).contains("Command+Option link"))
    }

    // F34
    @Test func theReadmeDoesNotClaimEveryCopyIsConfirmed() throws {
        let readme = try read("README.md")
        #expect(!readme.contains("コピー/移動を明示確認"))
        #expect(readme.contains("同名の項目がなければ確認せずにすぐ実行"))
    }

    // F35
    @Test func theBadgeCommentMentionsTheGreenCheck() throws {
        let source = try read("Sources/QuadFinder/GitMenu.swift")
        #expect(!source.contains("Clean files show none"))
        #expect(source.contains("Committed files show a green"))
    }

    // F36
    @Test func theGitDesignDescribesWhatExists() throws {
        let design = try read("docs/git-gui-design.md")
        for claim in ["既存の操作キューに載せ", "--ignored=no", "`GitService`（actor）", "FileMerge（`opendiff`）を選べる（",
                      "コミットしてプッシュ", "変更のないファイルには出さない", "カラム表示は未対応"] {
            #expect(!design.contains(claim), "\(claim)")
        }
    }

    // F37
    @Test func sidebarSizesInTheDocumentsMatchTheCode() throws {
        let readme = try read("README.md"), matrix = try read("docs/implementation_matrix.md")
        let row = "\(Int(SidebarMetrics.rowHeight))pt行", font = "\(Int(SidebarMetrics.fontSize))pt文字"
        for text in [readme, matrix] {
            #expect(!text.contains("20pt行") && !text.contains("12pt文字"))
            #expect(text.contains("\(row)・\(font)"))
        }
        #expect(!readme.contains("20pt"))
    }

    // F38, F39
    @Test func sourceCommentsDoNotOverstate() throws {
        #expect(!(try read("Sources/QuadFinder/TransferPlan.swift")).contains("checked again immediately before execution"))
        #expect(!(try read("Sources/QuadFinder/Models.swift")).contains("still exactly `localizedStandardCompare`"))
        #expect((try read("Sources/QuadFinder/PaneSearchSortKey.swift")).contains("order, except for the"))
    }

    // F40
    @Test func theFeatureListCoversGitMarkdownAndZip() throws {
        let readme = try read("README.md")
        let start = try #require(readme.range(of: "## 実装済み"))
        let list = readme[start.upperBound...]
        for feature in ["Git連携", "Markdownビューア", "ZIP"] { #expect(list.contains(feature), "\(feature)") }
    }
}
