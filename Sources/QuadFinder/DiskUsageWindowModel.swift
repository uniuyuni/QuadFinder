import AppKit
import SwiftUI
import os

@MainActor
final class DiskUsageWindowModel: ObservableObject {
    struct Column: Identifiable {
        let id: URL?
        let name: String
        let entries: [DiskUsageEntry]
        let message: String?
    }

    @Published private(set) var target: DiskUsageTarget
    @Published private(set) var selected: DiskUsageEntry?
    @Published private(set) var expanded: [DiskUsageEntry] = []
    @Published private(set) var totals: DiskUsageInventory.Totals = [:]
    @Published private var incompleteSizes: Set<URL> = []
    @Published private var previews: DiskUsagePreviewCache.Snapshots = [:]
    @Published private var freshListings: Set<String> = []
    @Published private(set) var held: [DiskUsageHeldItem] = []
    @Published private(set) var holdingLoaded = false
    @Published private(set) var holdingIssue: String?
    @Published private(set) var isBusy = false
    @Published private(set) var isOnline = true
    @Published private(set) var isScanning = false
    @Published private(set) var scanningFolder: URL?
    @Published private(set) var free: Int64?
    @Published private(set) var capacity: Int64?
    @Published var operationError: String?
    @Published var displaysHolding = false
    /// Counts data shared by APFS clones once instead of once per clone (on by default).
    @Published var countsClonesOnce: Bool {
        didSet {
            guard countsClonesOnce != oldValue else { return }
            settings.set(countsClonesOnce, forKey: Self.countsClonesOnceKey)
            previews = [:]
            start()
        }
    }
    static let countsClonesOnceKey = "diskUsageCountsClonesOnce"
    private let settings: UserDefaults
    @Published private var listings: [URL: [DiskUsageEntry]] = [:]
    @Published private var listingErrors: [URL: String] = [:]

    private var generation = UUID()
    private var progressSteps: [URL: Int] = [:]
    private var scanTask: Task<Void, Never>?
    private var scanStatusTask: Task<Void, Never>?
    private var holdingTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var measuredDirectories: [URL: DiskUsageObject] = [:]
    private var scanDate: Date?
    private let previewCache: DiskUsagePreviewCache
    private var listingTasks: [URL: Task<Void, Never>] = [:]
    /// Folders changed by a move while a scan kept running; their totals are refreshed when it ends.
    private var pendingChanges: [URL] = []
    /// The folder the user selected while the scan runs; the scan measures it next.
    private var priorityRequest = OSAllocatedUnfairLock<URL?>(initialState: nil)
    private let recordTrash: @MainActor (HistoryStep) -> Void

    init(target: DiskUsageTarget, previewCache: DiskUsagePreviewCache = .shared, settings: UserDefaults = .standard,
         recordTrash: @escaping @MainActor (HistoryStep) -> Void) {
        self.target = target
        self.settings = settings
        countsClonesOnce = settings.object(forKey: Self.countsClonesOnceKey) as? Bool ?? true
        self.previewCache = previewCache
        self.recordTrash = recordTrash
        configureRoot(openData: true)
    }

    private var hasScopePicker: Bool { target.deviceURL.path == "/" }
    var holdCount: Int { held.count(where: { $0.status == .held }) }
    var holdBytes: Int64 { held.filter { $0.status == .held }.reduce(0) { $0 + ($1.size?.allocated ?? 0) } }
    var holdBytesPartial: Bool {
        held.contains { $0.status == .held && ($0.size == nil || ($0.size?.errors ?? 0) > 0) }
    }

    var columns: [Column] {
        var result: [Column] = []
        if hasScopePicker {
            let scopes = target.scopes.map { DiskUsageEntry.scope($0, size: totals[$0.root]) }
            result.append(Column(id: nil, name: target.name, entries: orderedForDisplay(scopes),
                                 message: target.reportsMissingDataScope ? L10n.tr("データ領域を確認できません") : nil))
        }
        for folder in expanded {
            let entries = listings[folder.url].map(orderedForDisplay) ?? []
            let message = listingErrors[folder.url] ?? (listings[folder.url] == nil
                ? L10n.tr("読み込み中…") : (entries.isEmpty ? L10n.tr("空のフォルダ") : nil))
            result.append(Column(id: folder.url, name: folder.name, entries: entries, message: message))
        }
        return result
    }

    var breadcrumbs: [DiskUsageEntry] { hasScopePicker ? expanded : Array(expanded.dropFirst()) }

    func size(of entry: DiskUsageEntry) -> DiskUsageSize? { totals[entry.url] ?? entry.size }
    func isIncomplete(_ entry: DiskUsageEntry) -> Bool { incompleteSizes.contains(entry.url) }

    func preview(for entry: DiskUsageEntry) -> DiskUsagePreview? {
        guard entry.opens, entry.note?.sizeLabel == nil,
              progressSteps[entry.scope.root] != Int.max,
              totals[entry.url] == nil || isIncomplete(entry),
              listingErrors[entry.url] == nil,
              entry.isScope || freshListings.contains(entry.url.deletingLastPathComponent().path) else { return nil }
        guard let cached = DiskUsagePreviewCache.matching(entry, in: previews),
              (cached.countsClonesOnce ?? false) == countsClonesOnce else { return nil }
        return cached
    }

    private func orderedForDisplay(_ entries: [DiskUsageEntry]) -> [DiskUsageEntry] {
        if previews.isEmpty { return DiskUsageInventory.ordered(entries, totals: totals) }
        var previous: DiskUsageInventory.Totals = [:]
        for entry in entries {
            if let value = preview(for: entry) { previous[entry.url] = value.size }
        }
        return DiskUsageInventory.ordered(entries, totals: totals, previous: previous)
    }

    func savePreviews() {
        guard isOnline, let measuredAt = scanDate else { return }
        var snapshots: DiskUsagePreviewCache.Snapshots = [:]
        for scope in target.scopes {
            guard let key = DiskUsagePreviewKey(scope) else { continue }
            let root = DiskUsageEntry.scope(scope, size: nil)
            var rows: DiskUsagePreviewCache.Rows = [:]
            func add(_ entry: DiskUsageEntry) {
                guard rows.count < 2048, entry.opens, entry.note?.sizeLabel == nil,
                      let live = totals[entry.url], !isIncomplete(entry),
                      live.errors == 0 || live.measured > 0,
                      let identity = measuredDirectories[entry.url],
                      identity == (entry.isScope ? scope.rootObject : entry.metadata?.object) else { return }
                rows[entry.url.path] = DiskUsagePreview(identity: identity, measuredAt: measuredAt, size: live,
                                                        countsClonesOnce: countsClonesOnce)
            }
            add(root)
            let recent = expanded.reversed().filter { $0.scope.root == scope.root && !$0.isScope }
            for directory in [root] + recent {
                if !directory.isScope { add(directory) }
                guard freshListings.contains(directory.url.path), let entries = listings[directory.url] else { continue }
                for entry in entries.prefix(4096) {
                    add(entry)
                    if rows.count >= 2048 { break }
                }
            }
            if !rows.isEmpty { snapshots[key] = rows }
        }
        previewCache.save(snapshots)
    }

    func start(after changes: [URL] = []) {
        guard isOnline, !isBusy else { return }
        cancelReads()
        holdingLoaded = false
        freshListings = []
        measuredDirectories = [:]
        scanDate = Date()
        let previous = changes.isEmpty ? [:] : totals.filter { !incompleteSizes.contains($0.key) }
        if changes.isEmpty {
            totals = [:]
            incompleteSizes = []
        }
        progressSteps = [:]
        pendingChanges = []
        isScanning = true
        let priority = OSAllocatedUnfairLock<URL?>(initialState: nil)
        priorityRequest = priority
        let token = generation
        let target = target
        let countsClonesOnce = countsClonesOnce
        let keys = Set(target.scopes.compactMap(DiskUsagePreviewKey.init))
        previewTask = Task { [weak self, previewCache] in
            let loaded = await previewCache.load(for: keys)
            guard !Task.isCancelled, let self, token == self.generation else { return }
            self.previews = loaded
        }
        let changesByScope = Dictionary(grouping: changes) { directory in
            target.scopes.last(where: { $0.contains(directory) })?.root
        }
        let scanLocation = OSAllocatedUnfairLock<URL?>(initialState: nil)
        scanStatusTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, token == self.generation else { return }
                let folder = scanLocation.withLock { $0 }
                if self.scanningFolder != folder { self.scanningFolder = folder }
            }
        }
        holdingTask = Task.detached(priority: .utility) { [weak self] in
            let values = try? target.capacityURL.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
            await self?.setCapacity(values?.volumeAvailableCapacity, total: values?.volumeTotalCapacity, token: token)
            await self?.reloadHolding(for: target, token: token)
        }
        scanTask = Task.detached(priority: .utility) { [weak self] in
            let inspecting: (URL) -> Void = { folder in scanLocation.withLock { $0 = folder } }
            for scope in target.scopes.reversed() {
                do {
                    try Task.checkCancellation()
                    let values: DiskUsageInventory.Totals
                    var identities: [URL: DiskUsageObject] = [:]
                    if let affected = changesByScope[scope.root] {
                        inspecting(scope.root)
                        values = try DiskUsageInventory.updating(scope: scope, previous: previous,
                                                                 changed: affected, inspecting: inspecting,
                                                                 countsClonesOnce: countsClonesOnce)
                    } else if previous[scope.root] != nil {
                        continue
                    } else {
                        inspecting(scope.root)
                        var step = 0
                        values = try DiskUsageInventory.scan(scope: scope, inspecting: inspecting,
                                                             prioritized: { accepts in
                            guard let url = priority.withLock({ $0 }), accepts(url) else { return nil }
                            priority.withLock { if $0 == url { $0 = nil } }
                            return url
                        },
                                                             measuredDirectories: { identities = $0 },
                                                             countsClonesOnce: countsClonesOnce,
                                                             progress: { [weak self] changes in
                            step += 1
                            let ordinal = step
                            Task { @MainActor [weak self] in
                                self?.applyProgress(changes, scope: scope, step: ordinal, token: token)
                            }
                        })
                    }
                    await self?.replaceTotals(for: scope, with: values, identities: identities, token: token)
                } catch is CancellationError {
                    return
                } catch {
                    await self?.replaceTotals(for: scope, with: [scope.root: DiskUsageSize(errors: 1)], token: token)
                }
            }
            await self?.finishScan(token: token)
        }
        for scope in target.scopes { load(.scope(scope, size: nil)) }
        for folder in expanded { load(folder) }
    }

    func select(_ entry: DiskUsageEntry, column: Int) {
        guard isOnline, !isBusy else { return }
        selected = entry
        if isScanning, entry.opens, !entry.isScope, totals[entry.url] == nil {
            priorityRequest.withLock { $0 = entry.url }
        }
        let count = max(0, column + (hasScopePicker ? 0 : 1))
        expanded = Array(expanded.prefix(count))
        if entry.opens {
            expanded.append(entry)
            load(entry)
        }
    }

    func navigate(to entry: DiskUsageEntry?) {
        guard isOnline, !isBusy else { return }
        if let entry, let index = expanded.firstIndex(where: { $0.id == entry.id }) {
            expanded = Array(expanded.prefix(index + 1))
            selected = entry
        } else {
            configureRoot()
        }
    }

    func reattach(_ target: DiskUsageTarget) {
        guard !isBusy else { return }
        self.target = target
        isOnline = true
        operationError = nil
        listings = [:]
        listingErrors = [:]
        configureRoot(openData: true)
        start()
    }

    func disconnect(_ volume: URL) {
        guard target.scopes.contains(where: { $0.root.path == volume.path }) ||
                target.deviceURL.path == volume.path else { return }
        isOnline = false
        isScanning = false
        cancelReads()
    }

    func reconnect(_ volume: URL) {
        guard !isOnline, !isBusy, let uuid = target.scopes.first?.uuid,
              let fresh = try? DiskUsageTarget(device: SidebarLocation(
                section: .devices, name: target.name, url: volume, systemImage: "externaldrive")),
              fresh.scopes.first?.uuid == uuid else { return }
        reattach(fresh)
    }

    func cancelReads() {
        generation = UUID()
        scanTask?.cancel()
        previewTask?.cancel()
        clearScanStatus()
        holdingTask?.cancel()
        listingTasks.values.forEach { $0.cancel() }
        listingTasks.removeAll()
    }

    func moveSelection(toHolding: Bool) {
        guard isOnline, !isBusy, let entry = selected, entry.canMove else { return }
        let service = DiskUsageHolding(scope: entry.scope)
        let size = isIncomplete(entry) ? nil : size(of: entry)
        holdingTask?.cancel()
        // The scan keeps running; listings started before the move would show the old contents.
        listingTasks.values.forEach { $0.cancel() }
        listingTasks.removeAll()
        isBusy = true
        operationError = nil
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let history: HistoryStep?
                if toHolding {
                    try service.hold(entry, size: size)
                    history = nil
                } else {
                    history = try service.sendToTrash(entry)
                }
                await self?.didMove(entry, history: history)
            } catch {
                await self?.didFailMutation(error.localizedDescription)
            }
        }
    }

    func resolve(_ action: DiskUsageHoldAction, items: [DiskUsageHeldItem]? = nil,
                 completion: @escaping @MainActor (Bool) -> Void = { _ in }) {
        guard isOnline else {
            operationError = L10n.tr("デバイスが取り外されました")
            completion(false)
            return
        }
        guard !isBusy, let scope = target.scopes.first(where: { $0.holdingDirectory != nil }) else {
            completion(false)
            return
        }
        let requested = items ?? held.filter { $0.status == .held }
        holdingTask?.cancel()
        // The scan keeps running; listings started before the move would show the old contents.
        listingTasks.values.forEach { $0.cancel() }
        listingTasks.removeAll()
        isBusy = true
        operationError = nil
        let service = DiskUsageHolding(scope: scope)
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = service.resolve(requested, action: action)
            let remaining: [DiskUsageHeldItem]
            do { remaining = try service.items() }
            catch {
                await self?.didFailMutation(error.localizedDescription)
                await completion(false)
                return
            }
            await self?.didResolve(result, remaining: remaining)
            await completion(result.failures.isEmpty && remaining.allSatisfy { $0.status != .held })
        }
    }

    private func configureRoot(openData: Bool = false) {
        selected = nil
        if hasScopePicker {
            let data = openData && target.scopes.count > 1 ? target.scopes.last : nil
            expanded = data.map { [.scope($0, size: nil)] } ?? []
        } else {
            expanded = target.scopes.prefix(1).map { .scope($0, size: nil) }
        }
    }

    private func setCapacity(_ free: Int?, total: Int?, token: UUID) {
        guard token == generation else { return }
        self.free = free.map(Int64.init)
        capacity = total.map(Int64.init)
    }

    private nonisolated func reloadHolding(for target: DiskUsageTarget, token: UUID) async {
        do {
            var entries: [DiskUsageHeldItem] = []
            for scope in target.scopes {
                try Task.checkCancellation()
                entries += try DiskUsageHolding(scope: scope).items()
            }
            await setHeld(entries, issue: nil, token: token)
        } catch is CancellationError {
            return
        } catch {
            await setHeld(nil, issue: error.localizedDescription, token: token)
        }
    }

    private func setHeld(_ entries: [DiskUsageHeldItem]?, issue: String?, token: UUID) {
        guard token == generation else { return }
        if let entries { held = entries }
        holdingIssue = issue
        holdingLoaded = entries != nil
    }

    private func applyProgress(_ updates: [URL: DiskUsageInventory.Progress], scope: DiskUsageScope,
                               step: Int, token: UUID) {
        guard token == generation, step > progressSteps[scope.root, default: 0] else { return }
        progressSteps[scope.root] = step
        totals.merge(updates.mapValues(\.size)) { _, new in new }
        var pending = incompleteSizes
        for (url, progress) in updates {
            if progress.isPartial {
                pending.insert(url)
            } else {
                pending.remove(url)
                measuredDirectories[url] = progress.identity
            }
        }
        incompleteSizes = pending
    }

    private func replaceTotals(for scope: DiskUsageScope, with values: DiskUsageInventory.Totals,
                               identities: [URL: DiskUsageObject] = [:], token: UUID) {
        guard token == generation else { return }
        progressSteps[scope.root] = Int.max
        let nestedScopes = target.scopes.filter { $0.root != scope.root && scope.contains($0.root) }
        func keep(_ address: URL) -> Bool {
            !scope.contains(address) || nestedScopes.contains(where: { $0.contains(address) })
        }
        totals = totals.filter { keep($0.key) }
        incompleteSizes = incompleteSizes.filter(keep)
        measuredDirectories = measuredDirectories.filter { keep($0.key) }
        measuredDirectories.merge(identities) { _, updated in updated }
        totals.merge(values) { _, updated in updated }
    }

    private func finishScan(token: UUID) {
        guard token == generation else { return }
        isScanning = false
        clearScanStatus()
        // With moves pending these totals are stale; the scan that corrects them saves instead.
        guard pendingChanges.isEmpty else {
            if !isBusy { afterMutation([]) }
            return
        }
        savePreviews()
    }

    private func clearScanStatus() {
        scanStatusTask?.cancel()
        scanStatusTask = nil
        scanningFolder = nil
    }

    private func load(_ folder: DiskUsageEntry) {
        guard listingTasks[folder.url] == nil else { return }
        let token = generation
        listingTasks[folder.url] = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let entries = try DiskUsageInventory.entries(in: folder.url, scope: folder.scope)
                try Task.checkCancellation()
                await self?.didLoad(folder.url, entries: entries, error: nil, token: token)
            } catch is CancellationError {
                return
            } catch {
                await self?.didLoad(folder.url, entries: [], error: error.localizedDescription, token: token)
            }
        }
    }

    private func didLoad(_ folder: URL, entries: [DiskUsageEntry], error: String?, token: UUID) {
        guard token == generation else { return }
        listingTasks[folder] = nil
        listings[folder] = entries
        listingErrors[folder] = error
        if error == nil {
            freshListings.insert(folder.path)
        } else {
            freshListings.remove(folder.path)
        }
        if let selected, selected.url.deletingLastPathComponent().path == folder.path, !selected.isScope {
            self.selected = entries.first { $0.url == selected.url && $0.metadata?.object == selected.metadata?.object }
        }
    }

    private func didMove(_ entry: DiskUsageEntry, history: HistoryStep?) {
        if let history { recordTrash(history) }
        if let index = expanded.firstIndex(where: { $0.url == entry.url }) {
            expanded.removeSubrange(index...)
        }
        selected = nil
        listings.removeValue(forKey: entry.url.deletingLastPathComponent())
        if history == nil { displaysHolding = true }
        let changed = [entry.url.deletingLastPathComponent()]
        announceChanges(changed)
        isBusy = false
        afterMutation(changed)
    }

    private func didResolve(_ result: DiskUsageHoldBatch, remaining: [DiskUsageHeldItem]) {
        held = remaining
        operationError = result.failures.isEmpty ? nil : result.failures.joined(separator: "\n")
        for directory in result.changed { listings.removeValue(forKey: directory) }
        announceChanges(result.changed)
        isBusy = false
        afterMutation(result.changed)
    }

    private func didFailMutation(_ message: String) {
        operationError = message
        isBusy = false
        if isScanning { afterMutation([]) } else { start() }
    }

    /// A running scan is not restarted by a move: the moved item simply goes missing for it,
    /// and the changed folders are measured again once it ends.
    private func afterMutation(_ changed: [URL]) {
        pendingChanges += changed
        guard isScanning else {
            let changes = pendingChanges
            pendingChanges = []
            start(after: changes)
            return
        }
        let token = generation
        let target = target
        holdingTask = Task.detached(priority: .utility) { [weak self] in
            await self?.reloadHolding(for: target, token: token)
        }
        for scope in target.scopes { load(.scope(scope, size: nil)) }
        for folder in expanded { load(folder) }
    }

    private func announceChanges(_ directories: [URL]) {
        let data = URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true)
        for directory in Set(directories) {
            NotificationCenter.default.post(name: .quadFinderDirectoryDidChange, object: directory)
            if directory.path.hasPrefix(data.path + "/") {
                let visible = URL(fileURLWithPath: String(directory.path.dropFirst(data.path.count)), isDirectory: true)
                NotificationCenter.default.post(name: .quadFinderDirectoryDidChange, object: visible)
            }
        }
    }
}
