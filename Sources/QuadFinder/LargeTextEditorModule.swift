import AppKit
import SwiftUI

@MainActor
final class LargeTextEditorController: ObservableObject {
    static let windowBytes: UInt64 = 2 * 1_024 * 1_024
    @Published private(set) var url: URL?
    @Published private(set) var size: UInt64 = 0
    @Published private(set) var offset: UInt64 = 0
    @Published var text = ""
    @Published private(set) var isLoading = false
    @Published private(set) var isEditing = false
    @Published private(set) var isDirty = false
    @Published private(set) var error: String?
    @Published var searchText = ""
    @Published private(set) var searchProgress: Double?
    @Published private(set) var matches: [LargeTextSearchMatch] = []
    @Published private(set) var currentMatch = 0
    @Published private(set) var lineIndex: LargeTextLineIndex?
    /// The shown page has bytes the text cannot hold, so writing it back would change them.
    @Published private(set) var isLossyWindow = false
    /// The shown page of a Japanese encoding has a line which is slow to lay out in several fonts.
    @Published private(set) var hasLongLine = false

    private let reader = LargeTextPageReader()
    private let scanner = LargeTextScanner()
    private var table: LargeTextPieceTable?
    private var windowRange: Range<UInt64> = 0..<0
    private var loadedText = ""
    private var bomPrefix = Data()
    private var stamp: ExternalFileStamp?
    private var task: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var documentEncoding: TextDocumentEncoding = .utf8
    /// The shown text has edits which are not yet in the piece table.
    private var windowChanged = false
    private var pendingSave: Task<TextSaveHistoryOutcome?, Error>?
    /// Counts the page loads; only the newest one may show its result.
    private var request = 0
    /// Where the shown page of a Japanese encoding was cut at its end: later cuts need not look further back.
    private var pageEnd: (position: UInt64, escape: Data)?

    var canEdit: Bool { size < 1_000_000_000 && (documentEncoding == .utf8 || documentEncoding == .utf8BOM) }
    var hasPrevious: Bool { offset > 0 }
    var hasNext: Bool { windowRange.upperBound < (table == nil ? size : max(size, windowRange.upperBound)) }

    deinit { task?.cancel(); scanTask?.cancel() }

    func select(_ newURL: URL?, encoding: TextDocumentEncoding) async {
        guard url != newURL else { return }
        reset(to: newURL)
        documentEncoding = encoding
        guard let newURL else { return }
        do {
            let captured = try? ExternalFileStamp.capture(at: newURL)
            let snapshot = try await reader.snapshot(of: newURL)
            guard url == newURL else { return }
            size = snapshot.size; table = LargeTextPieceTable(originalLength: snapshot.size)
            stamp = captured
            await loadWindow(at: 0)
        } catch { self.error = error.localizedDescription }
    }

    /// Forgets the document with its unsaved edits, so selecting it again reads the disk.
    func discard() { reset(to: nil) }

    private func reset(to newURL: URL?) {
        task?.cancel(); scanTask?.cancel(); url = newURL; table = nil
        text = ""; loadedText = ""; isDirty = false; windowChanged = false
        isEditing = false; isLossyWindow = false; error = nil
        hasLongLine = false; pageEnd = nil
    }

    func enableEditing() { guard canEdit else { return }; isEditing = true }
    func userChanged(_ value: String) {
        text = value
        if isEditing && !isLossyWindow && value != loadedText { windowChanged = true; isDirty = true }
    }

    func loadWindow(at requested: UInt64) async {
        request += 1
        let current = request
        isLoading = true; defer { if current == request { isLoading = false } }
        do {
            while true {
                // A running save reads the file at the offsets of the current table.
                if let pendingSave { _ = try? await pendingSave.value }
                guard current == request, let url, let table else { return }
                if windowChanged {
                    await commitWindow()
                    guard current == request else { return }
                } else if !isDirty, let stamp, ExternalFileState.compare(expected: stamp, url: url) != .unchanged {
                    await reader.removeAllCachedPages()
                    guard current == request else { return }
                    guard url == self.url, table === self.table, !isDirty else { continue }
                    try adoptFileOnDisk(url)
                    continue
                }
                let window = try await Self.window(at: requested, of: table, url: url, reader: reader,
                                                   encoding: documentEncoding, after: pageEnd)
                guard current == request, url == self.url else { return }
                // Typed or saved while reading: keep the edit and read again.
                if windowChanged || table !== self.table { continue }
                windowRange = window.range; offset = window.range.lowerBound; pageEnd = window.end
                var body = window.data
                bomPrefix = Data()
                if window.range.lowerBound == 0, body.starts(with: [0xEF, 0xBB, 0xBF]) {
                    bomPrefix = Data(body.prefix(3)); body = body.dropFirst(3)
                }
                let decoded = Self.decode(body, as: documentEncoding)
                isLossyWindow = decoded.isLossy
                hasLongLine = Self.isJapanese(documentEncoding) && Self.hasLongLine(body)
                text = decoded.text; loadedText = text; error = nil
                return
            }
        } catch is CancellationError {
        } catch { if current == request { self.error = error.localizedDescription } }
    }

    private func adoptFileOnDisk(_ url: URL) throws {
        let current = try ExternalFileStamp.capture(at: url)
        stamp = current; size = current.size; table = LargeTextPieceTable(originalLength: current.size)
        pageEnd = nil
    }

    private static func isJapanese(_ encoding: TextDocumentEncoding) -> Bool {
        [.shiftJIS, .eucJP, .iso2022JP].contains(encoding)
    }

    /// More than 8 KiB without a line break; in these encodings neither byte is part of a character.
    private static func hasLongLine(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            var length = 0
            for byte in bytes {
                if byte == 0x0A || byte == 0x0D { length = 0; continue }
                length += 1
                if length > 8_192 { return true }
            }
            return false
        }
    }

    /// At most `windowBytes` around `requested`, starting and ending between characters.
    /// `after` is a known cut of the same file, which spares reading in front of it.
    private static func window(at requested: UInt64, of table: LargeTextPieceTable, url: URL,
                               reader: LargeTextPageReader, encoding: TextDocumentEncoding,
                               after: (position: UInt64, escape: Data)?) async throws
    -> (range: Range<UInt64>, data: Data, end: (position: UInt64, escape: Data)?) {
        let length = await table.length
        let safe = min(requested, length)
        if isJapanese(encoding) {
            var floor: (position: UInt64, escape: Data) = (0, Data())
            if let after, after.position <= safe { floor = after }
            let start = try await cut(at: safe, of: table, url: url, reader: reader, encoding: encoding, floor: floor)
            var end = (position: length, escape: Data())
            let isCut = start.position + windowBytes < length
            if isCut {
                end = try await cut(at: start.position + windowBytes, of: table, url: url,
                                    reader: reader, encoding: encoding, floor: start)
            }
            let body = try await table.read(start.position..<end.position, originalURL: url, reader: reader)
            var data = body.first == 0x1B ? Data() : start.escape // the page may bring its own
            data.append(body)
            if !end.escape.isEmpty { data.append(contentsOf: [0x1B, 0x28, 0x42]) } // back to ASCII
            return (start.position..<end.position, data, isCut ? end : nil)
        }
        // UTF characters are at most four bytes.
        let from = safe - min(safe, 4)
        let data = try await table.read(from..<min(length, safe + windowBytes + 1), originalURL: url, reader: reader)
        let lower = boundary(in: data, from: from, at: safe, encoding: encoding)
        var upper = length
        if lower + windowBytes < length {
            upper = boundary(in: data, from: from, at: lower + windowBytes, encoding: encoding)
            if upper <= lower { upper = lower + windowBytes }
        }
        return (lower..<upper, data.subdata(in: Int(lower - from)..<Int(upper - from)), nil)
    }

    /// The last character start at or before `position`; `data` holds the bytes from `from`.
    private static func boundary(in data: Data, from: UInt64, at position: UInt64,
                                 encoding: TextDocumentEncoding) -> UInt64 {
        var index = Int(position - from)
        guard position > 0, index < data.count else { return position }
        func byte(_ i: Int) -> UInt8 { data[data.startIndex + i] }
        switch encoding {
        case .utf8, .utf8BOM:
            var start = index
            while start > 0, index - start < 3, byte(start) & 0xC0 == 0x80 { start -= 1 }
            if byte(start) & 0xC0 != 0x80 { index = start }
        case .utf16LE, .utf16BE:
            index -= Int(position % 2)
            let high = encoding == .utf16LE ? index + 1 : index
            if index >= 2, high < data.count, (0xDC...0xDF).contains(byte(high)) { index -= 2 }
        case .utf32LE, .utf32BE:
            index -= Int(position % 4)
        case .shiftJIS, .eucJP, .iso2022JP:
            break // see cut(at:)
        }
        return from + UInt64(max(0, index))
    }

    /// Where a page of a Japanese encoding may be cut at or before `position`: after a line end
    /// if one is near, otherwise between two characters. `escape` is the ISO-2022-JP sequence
    /// in force there, which the page needs in front of it; empty means ASCII.
    /// Off the main actor: a long line without an ASCII byte is read back to `floor`, a known
    /// boundary at or before the cut with the ISO-2022-JP sequence in force there.
    nonisolated private static func cut(at position: UInt64, of table: LargeTextPieceTable, url: URL,
                            reader: LargeTextPageReader, encoding: TextDocumentEncoding,
                            floor: (position: UInt64, escape: Data)) async throws
    -> (position: UInt64, escape: Data) {
        let chunkBytes: UInt64 = 64 * 1_024
        // A little less than a chunk, so that a cut made inside a line is found again.
        // Not limited by `floor`, so that the cut is the same as without one.
        let near = position - min(position, chunkBytes - 8)
        let line = try await table.read(near..<position, originalURL: url, reader: reader)
        if let newline = line.lastIndex(of: 0x0A) {
            return (near + UInt64(newline - line.startIndex + 1), Data())
        }
        var cursor = position
        var run = 0 // bytes before `position` which can be the first of a two-byte character
        var after: [UInt8] = [] // ISO-2022-JP: the bytes following the one looked at
        var end = position
        while cursor > floor.position {
            // Chunks start on page boundaries of the reader, so that each page is read once.
            let lower = max(floor.position, (cursor - 1) / chunkBytes * chunkBytes)
            let chunk = try await table.read(lower..<cursor, originalURL: url, reader: reader)
            try Task.checkCancellation()
            switch encoding {
            case .shiftJIS:
                // Any other byte ends a character, so pairs are counted from after it.
                if let stop = lastIndex(in: chunk, before: chunk.count, where: {
                    !((0x81...0x9F).contains($0) || (0xE0...0xFC).contains($0))
                }) {
                    run += chunk.count - 1 - stop
                    return (position - UInt64(run % 2), Data())
                }
                run += chunk.count
            case .eucJP:
                if let stop = lastIndex(in: chunk, before: chunk.count, where: { !(0xA1...0xFE).contains($0) }) {
                    run += chunk.count - 1 - stop
                    let byte = chunk[chunk.startIndex + stop]
                    // 0x8E takes one of the following bytes and 0x8F two.
                    let taken = byte == 0x8E ? 1 : byte == 0x8F ? 2 : 0
                    if run < taken { return (lower + UInt64(stop), Data()) }
                    return (position - UInt64((run - taken) % 2), Data())
                }
                run += chunk.count
            default:
                var upper = chunk.count
                while let stop = lastIndex(in: chunk, before: upper, where: { $0 == 0x1B || $0 == 0x0A }) {
                    if chunk[chunk.startIndex + stop] == 0x0A { return (end, Data()) }
                    after = Array((Array(chunk.dropFirst(stop + 1).prefix(min(3, upper - stop - 1))) + after).prefix(3))
                    let index = lower + UInt64(stop)
                    let twoByte = after.first == 0x24 // ESC $
                    let count = twoByte && after.dropFirst().first == 0x28 ? 4 : 3
                    let start = index + UInt64(count)
                    if twoByte, end > start { end -= (end - start) % 2 }
                    // Inside or right after the sequence: cut in front of it and look further back.
                    // Foundation cannot always read a sequence with no character after it.
                    if end <= start { end = index; after = []; upper = stop; continue }
                    let escape = Data([0x1B] + after.prefix(count - 1))
                    return (end, escape == Data([0x1B, 0x28, 0x42]) ? Data() : escape)
                }
                after = Array((Array(chunk.prefix(min(3, upper))) + after).prefix(3))
            }
            cursor = lower
        }
        // The floor, at the latest the start of the file, is a character boundary.
        switch encoding {
        case .shiftJIS, .eucJP: return (position - UInt64(run % 2), Data())
        default:
            if floor.escape.dropFirst().first == 0x24 { end -= (end - floor.position) % 2 }
            return (end, floor.escape)
        }
    }

    /// The offset in `data` of the last byte in front of `upper` which `stops`.
    @inline(__always)
    nonisolated private static func lastIndex(in data: Data, before upper: Int, where stops: (UInt8) -> Bool) -> Int? {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int? in
            var index = upper - 1
            while index >= 0 {
                if stops(bytes[index]) { return index }
                index -= 1
            }
            return nil
        }
    }

    /// `isLossy` means the text cannot be written back to the same bytes.
    private static func decode(_ body: Data, as encoding: TextDocumentEncoding) -> (text: String, isLossy: Bool) {
        if encoding == .utf8 || encoding == .utf8BOM {
            var text = String(decoding: body, as: UTF8.self)
            // memcmp: comparing the views byte by byte is far too slow for a whole page.
            let exact = text.withUTF8 { written in
                body.withUnsafeBytes { read in
                    written.count == read.count && (read.isEmpty || memcmp(written.baseAddress!, read.baseAddress!, read.count) == 0)
                }
            }
            return (text, !exact)
        }
        // Read-only. A damaged file may still be cut inside a character.
        for head in 0...1 {
            for tail in 0...1 {
                if let text = String(data: body.dropFirst(head).dropLast(tail), encoding: encoding.stringEncoding) {
                    return (text, head + tail > 0)
                }
            }
        }
        return (String(decoding: body, as: UTF8.self), true)
    }

    func previous() {
        let step = Self.windowBytes - 3 // overlap rather than skip when the start moves back to a character
        show(offset > step ? offset - step : 0)
    }
    func next() { show(windowRange.upperBound) }
    func goToOffset(_ value: UInt64) { show(value) }

    /// A page asked for by hand; it stops reading for the one asked for before.
    private func show(_ offset: UInt64) {
        task?.cancel(); task = Task { await loadWindow(at: offset) }
    }

    func buildIndexAndGo(to line: Int) {
        guard let url else { return }; scanTask?.cancel()
        scanTask = Task {
            do {
                let generation = await scanner.beginGeneration()
                let index = try await scanner.buildLineIndex(url: url, reader: reader, generation: generation) { [weak self] done, total in
                    await MainActor.run { self?.searchProgress = total == 0 ? 1 : Double(done) / Double(total) }
                }
                guard !Task.isCancelled else { return }
                lineIndex = index; searchProgress = nil
                let number = min(max(1, line), index.lineCount)
                await loadWindow(at: index.lineStarts[number - 1])
            } catch is CancellationError { searchProgress = nil }
            catch { self.error = error.localizedDescription; searchProgress = nil }
        }
    }

    func search() {
        guard let url, let query = searchText.data(using: documentEncoding.stringEncoding), !query.isEmpty else { return }
        scanTask?.cancel(); matches = []; currentMatch = 0; searchProgress = 0
        scanTask = Task {
            do {
                let generation = await scanner.beginGeneration()
                let found = try await scanner.search(url: url, query: query, reader: reader, generation: generation) { [weak self] done, total in
                    await MainActor.run { self?.searchProgress = total == 0 ? 1 : Double(done) / Double(total) }
                }
                guard !Task.isCancelled else { return }
                matches = found; searchProgress = nil
                if let first = found.first { await loadWindow(at: first.byteRange.lowerBound) }
            } catch is CancellationError { searchProgress = nil }
            catch { self.error = error.localizedDescription; searchProgress = nil }
        }
    }

    func nextMatch() {
        guard !matches.isEmpty else { return }; currentMatch = (currentMatch + 1) % matches.count
        show(matches[currentMatch].byteRange.lowerBound)
    }
    func cancelScan() { scanTask?.cancel(); scanTask = nil; searchProgress = nil }

    private func commitWindow() async {
        guard let table, windowChanged else { return }
        var bytes = bomPrefix; bytes.append(text.data(using: .utf8) ?? Data(text.utf8))
        let replaced = windowRange
        windowRange = replaced.lowerBound..<(replaced.lowerBound + UInt64(bytes.count))
        loadedText = text; windowChanged = false // the document stays dirty until the file is replaced
        await table.replace(replaced, with: bytes)
    }

    /// Saves run one after another: each reads the file which the one before it wrote.
    func save() async throws -> TextSaveHistoryOutcome? {
        guard let requested = url else { return nil }
        let previous = pendingSave
        let current = Task { () throws -> TextSaveHistoryOutcome? in
            _ = try? await previous?.value
            return try await write(requested)
        }
        pendingSave = current
        return try await current.value
    }

    private func write(_ requested: URL) async throws -> TextSaveHistoryOutcome? {
        guard let url, url == requested, let table else { return nil }
        guard isEditing, canEdit else { throw CocoaError(.fileWriteNoPermission) }
        await commitWindow()
        let stamp = self.stamp
        if let stamp, ExternalFileState.compare(expected: stamp, url: url) != .unchanged {
            throw SafeTextSaveError.externalConflict(ExternalFileState.compare(expected: stamp, url: url))
        }
        let beforeFP = HistoryFingerprint.capture(url)
        let before = try Self.backup(url, "before")
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).large-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        FileManager.default.createFile(atPath: temp.path, contents: nil)
        let handle = try FileHandle(forWritingTo: temp)
        do { try await table.write(originalURL: url, reader: reader, to: handle); try handle.synchronize(); try handle.close() }
        catch { try? handle.close(); throw error }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) { try? FileManager.default.setAttributes(attrs, ofItemAtPath: temp.path) }
        if let stamp, ExternalFileState.compare(expected: stamp, url: url) != .unchanged { throw SafeTextSaveError.externalConflict(.modified(stamp)) }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        // The saved file can have the old size and date, which the page cache would take for unchanged.
        await reader.removeAllCachedPages()
        if self.url == url, self.table === table {
            try adoptFileOnDisk(url)
            isDirty = windowChanged
        }
        guard let afterFP = HistoryFingerprint.capture(url) else { throw CocoaError(.fileWriteUnknown) }
        let after = try Self.backup(url, "after")
        return .init(target: url, beforeBackup: before, afterBackup: after, beforeFingerprint: beforeFP,
                     afterFingerprint: afterFP, byteCount: afterFP.size)
    }

    nonisolated private static func backup(_ url: URL, _ suffix: String) throws -> URL {
        let base = UserLocations.applicationSupport!
            .appendingPathComponent("QuadFinder/TextEditHistory", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let result = base.appendingPathComponent("\(UUID().uuidString)-\(suffix)")
        try FileManager.default.copyItem(at: url, to: result); return result
    }
}

struct LargeTextEditorView: View {
    let url: URL
    let encoding: TextDocumentEncoding
    let history: OperationHistoryStore
    @ObservedObject var controller: LargeTextEditorController
    @State private var offset = "0"
    @State private var line = ""
    @State private var requestedLine: Int?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Label(L10n.tr(controller.size >= 1_000_000_000 ? "1GB以上：読み取り専用" : (controller.isEditing ? "大容量編集モード" : "大容量読み取りモード")), systemImage: "doc.text.magnifyingglass")
                Spacer()
                if !controller.isEditing && controller.canEdit { Button(L10n.tr("編集モードへ切り替える")) { controller.enableEditing() } }
                Button(L10n.tr("保存")) { save() }.disabled(!controller.isEditing)
            }.font(.caption)
            HStack {
                Button(L10n.tr("前")) { controller.previous() }.disabled(!controller.hasPrevious)
                Button(L10n.tr("次")) { controller.next() }
                TextField("byte offset", text: $offset).frame(width: 90).onSubmit { if let n = UInt64(offset) { controller.goToOffset(n) } }
                TextField(L10n.tr("行"), text: $line).frame(width: 55).onSubmit { if let n = Int(line) { controller.buildIndexAndGo(to: n) } }
                TextField(L10n.tr("全体を検索"), text: $controller.searchText).onSubmit { controller.search() }
                Button(L10n.tr("検索")) { controller.search() }
                if controller.searchProgress != nil { Button(L10n.tr("中止")) { controller.cancelScan() } }
                if !controller.matches.isEmpty { Button(L10n.format("次 %1$lld/%2$lld", Int64(controller.currentMatch + 1), Int64(controller.matches.count))) { controller.nextMatch() } }
            }.controlSize(.small)
            if let progress = controller.searchProgress { ProgressView(value: progress) }
            NativePlainTextEditor(text: $controller.text, wraps: false, fontSize: 11, tabWidth: 4, showsInvisibles: false,
                onChange: controller.userChanged, onSelection: { _,_,_ in },
                onSave: { if controller.isDirty { save() } }, requestedLine: $requestedLine,
                // One font for all characters: layout time explodes with the number of font runs in a line.
                font: controller.hasLongLine ? NSFont(name: "HiraginoSans-W3", size: 11) : nil)
                .disabled(!controller.isEditing || controller.isLossyWindow)
            if controller.isLossyWindow && controller.canEdit {
                Text(L10n.tr("このページには UTF-8 として読めないバイトがあるため編集できません")).font(.caption).foregroundStyle(.orange)
            }
            if let failure = controller.error { Text(failure).font(.caption).foregroundStyle(.red) }
            HStack { Text("byte \(controller.offset) / \(controller.size)"); Spacer(); Text(L10n.tr("64KiB page・64MB LRU")) }.font(.caption2).foregroundStyle(.secondary)
        }
        .task(id: url) { await controller.select(url, encoding: encoding) }
        .onChange(of: controller.offset) { _, value in offset = String(value) }
        .alert(L10n.tr("大容量ファイルを保存できません"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button(L10n.tr("OK")) {} } message: { Text(error ?? "") }
    }

    private func save() { Task { do { if let result = try await controller.save() { record(result) } } catch { self.error = error.localizedDescription } } }
    private func record(_ result: TextSaveHistoryOutcome) {
        guard let before = result.beforeBackup, let after = result.afterBackup, let beforeFP = result.beforeFingerprint else { return }
        history.record(.init(kind: .textEdit, summary: L10n.format("大容量テキストを保存: %@", result.target.lastPathComponent),
            steps: [.edited(file: result.target, beforeBackup: before, afterBackup: after,
                            beforeFingerprint: beforeFP, afterFingerprint: result.afterFingerprint)],
            itemCount: 1, byteCount: result.byteCount))
    }
}
