import AppKit
import Foundation

enum TransferConflictPolicy: String, CaseIterable, Sendable {
    case missingOnly = "存在しない項目のみ"
    case newerOnly = "新しい項目のみ"
    case differentContents = "内容が異なるファイルのみ（バイナリ比較）"
    case replace = "上書き"
    case synchronize = "同期（ターゲットを一致）"
    case autoRename = "自動で名前を変更"

    var localizedTitle: String { L10n.tr(rawValue) }
}

enum TransferPlanActionKind: String, Sendable {
    case copy = "コピー"
    case merge = "フォルダを統合"
    case replace = "上書き"
    case trashTarget = "ターゲットから削除"
    case skip = "変更なし"
    case autoRename = "名前を変更"

    var localizedTitle: String { L10n.tr(rawValue) }

    var isDestructive: Bool { self == .replace || self == .trashTarget }
    var isExecutable: Bool { self != .skip && self != .merge }
}

struct TransferItemFingerprint: Equatable, Sendable {
    let isDirectory: Bool
    let isSymbolicLink: Bool
    let isRegularFile: Bool
    let size: Int64?
    let modificationDate: Date?
    var isPackage: Bool = false
    var package: PackageSnapshot?
}

struct TransferPlanAction: Identifiable, Sendable {
    let id: UUID
    let kind: TransferPlanActionKind
    let sourceURL: URL?
    let targetURL: URL
    let sourceFingerprint: TransferItemFingerprint?
    let targetFingerprint: TransferItemFingerprint?
    var isSelected: Bool

    init(
        id: UUID = UUID(), kind: TransferPlanActionKind, sourceURL: URL?, targetURL: URL,
        sourceFingerprint: TransferItemFingerprint?, targetFingerprint: TransferItemFingerprint?,
        isSelected: Bool
    ) {
        self.id = id
        self.kind = kind
        self.sourceURL = sourceURL
        self.targetURL = targetURL
        self.sourceFingerprint = sourceFingerprint
        self.targetFingerprint = targetFingerprint
        self.isSelected = isSelected
    }
}

struct TransferExecutionPlan: Sendable {
    let kind: FileOperationKind
    let policy: TransferConflictPolicy
    let sourceURLs: [URL]
    let targetDirectoryURL: URL
    let sourceAccessBookmark: Data?
    let targetAccessBookmark: Data?
    var actions: [TransferPlanAction]
    var confirmationStage: Int

    var selectedActions: [TransferPlanAction] { actions.filter { $0.isSelected && $0.kind.isExecutable } }
    var hasDestructiveActions: Bool { selectedActions.contains { $0.kind.isDestructive } }
    var copyCount: Int { selectedActions.count { $0.kind == .copy || $0.kind == .autoRename } }
    var mergeCount: Int { actions.count { $0.kind == .merge } }
    var replaceCount: Int { selectedActions.count { $0.kind == .replace } }
    var deleteCount: Int { selectedActions.count { $0.kind == .trashTarget } }
    var sourceDeleteCount: Int {
        kind == .move
            ? selectedActions.count { $0.sourceURL != nil && ($0.kind == .copy || $0.kind == .autoRename || $0.kind == .replace) }
            : 0
    }
    var skipCount: Int { actions.count { $0.kind == .skip || ($0.kind.isExecutable && !$0.isSelected) } }
}

struct TransferPlanRequest: Sendable {
    let kind: FileOperationKind
    let sourceURLs: [URL]
    let targetDirectoryURL: URL
    let sourceAccessBookmark: Data?
    let targetAccessBookmark: Data?
}

enum TransferPlanError: LocalizedError, Equatable {
    case noSources
    case sourceUnavailable(URL)
    case destinationNotDirectory(URL)
    case duplicateTarget(URL)
    case selfCopy(URL)
    case sourceInsideDestination(URL)
    case stalePlan
    case confirmationRequired
    case overwriteNotConfirmed
    case deletionNotConfirmed
    case trashUnavailable(URL)
    case insufficientSpace(required: Int64, available: Int64)

    var errorDescription: String? {
        switch self {
        case .noSources: L10n.tr("操作対象がありません。")
        case .sourceUnavailable(let url): L10n.format("操作元が見つかりません: %@", url.path)
        case .destinationNotDirectory(let url): L10n.format("コピー先がフォルダではありません: %@", url.path)
        case .duplicateTarget(let url): L10n.format("複数の項目が同じコピー先になります: %@", url.path)
        case .selfCopy(let url): L10n.format("項目を同じ場所へコピーまたは移動できません: %@", url.path)
        case .sourceInsideDestination(let url): L10n.format("フォルダをその内部へコピーまたは移動できません: %@", url.path)
        case .stalePlan: L10n.tr("確認後にファイル構成が変化しました。プレビューを作り直してください。")
        case .confirmationRequired: L10n.tr("実行前の確認が完了していません。")
        case .overwriteNotConfirmed: L10n.tr("上書きが明示的に確認されていません。")
        case .deletionNotConfirmed: L10n.tr("削除が明示的に確認されていません。")
        case .insufficientSpace(let required, let available): L10n.format("空き容量が不足しています（必要: %1$lld バイト、空き: %2$lld バイト）。", required, available)
        case .trashUnavailable(let url): L10n.format("項目をゴミ箱へ移動できません。完全削除は行いません: %@", url.path)
        }
    }
}

struct TransferPlanningService: Sendable {
    func makePlan(_ request: TransferPlanRequest, policy: TransferConflictPolicy,
                  expandsPackages: Bool = false) async throws -> TransferExecutionPlan {
        let worker = Task.detached(priority: .userInitiated) {
            var scopes = SecurityScopeSession()
            defer { scopes.stop() }
            try scopes.add(bookmark: request.sourceAccessBookmark, requestedURLs: request.sourceURLs)
            try scopes.add(bookmark: request.targetAccessBookmark, requestedURLs: [request.targetDirectoryURL])
            return try Self.makePlanSynchronously(request, policy: policy, expandsPackages: expandsPackages)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func makePlanSynchronously(
        _ request: TransferPlanRequest, policy: TransferConflictPolicy, expandsPackages: Bool
    ) throws -> TransferExecutionPlan {
        guard !request.sourceURLs.isEmpty else { throw TransferPlanError.noSources }
        guard try checkedFingerprint(request.targetDirectoryURL.resolvingSymlinksInPath(), includesPackageContents: false)?.isDirectory == true else {
            throw TransferPlanError.destinationNotDirectory(request.targetDirectoryURL)
        }

        let targetDirectory = request.targetDirectoryURL.standardizedFileURL
        let canonicalTargetDirectory = targetDirectory.resolvingSymlinksInPath().standardizedFileURL
        var targets = Set<URL>()
        var actions: [TransferPlanAction] = []
        for rawSource in request.sourceURLs {
            try Task.checkCancellation()
            let source = rawSource.standardizedFileURL
            guard let sourceFingerprint = try checkedFingerprint(source, includesPackageContents: false) else {
                throw TransferPlanError.sourceUnavailable(source)
            }
            let target = targetDirectory.appendingPathComponent(source.lastPathComponent).standardizedFileURL
            guard targets.insert(target).inserted else { throw TransferPlanError.duplicateTarget(target) }
            let canonicalSource = source.resolvingSymlinksInPath().standardizedFileURL
            let canonicalTarget = target.resolvingSymlinksInPath().standardizedFileURL
            if canonicalSource == canonicalTarget { throw TransferPlanError.selfCopy(source) }
            if sourceFingerprint.isDirectory && !sourceFingerprint.isSymbolicLink &&
                canonicalTargetDirectory.path.hasPrefix(canonicalSource.path + "/") {
                // Preserve the caller's URL spelling in diagnostics (including
                // its directory-slash form) while using canonical URLs for the
                // safety comparison above.
                throw TransferPlanError.sourceInsideDestination(rawSource)
            }
            try appendActions(source: source, target: target, policy: policy, expandsPackages: expandsPackages, actions: &actions)
        }
        return TransferExecutionPlan(
            kind: request.kind, policy: policy, sourceURLs: request.sourceURLs.map(\.standardizedFileURL),
            targetDirectoryURL: targetDirectory, sourceAccessBookmark: request.sourceAccessBookmark,
            targetAccessBookmark: request.targetAccessBookmark, actions: actions, confirmationStage: 1
        )
    }

    private static func appendActions(
        source: URL, target: URL, policy: TransferConflictPolicy, expandsPackages: Bool,
        actions: inout [TransferPlanAction]
    ) throws {
        try Task.checkCancellation()
        guard let sourceFingerprint = try checkedFingerprint(source) else { throw TransferPlanError.sourceUnavailable(source) }
        guard let targetFingerprint = try checkedFingerprint(target) else {
            actions.append(TransferPlanAction(
                kind: .copy, sourceURL: source, targetURL: target, sourceFingerprint: sourceFingerprint,
                targetFingerprint: nil, isSelected: true
            ))
            return
        }

        let mergeableDirectories = sourceFingerprint.isDirectory && !sourceFingerprint.isSymbolicLink
            && targetFingerprint.isDirectory && !targetFingerprint.isSymbolicLink
            && ((!sourceFingerprint.isPackage && !targetFingerprint.isPackage)
                || (expandsPackages && sourceFingerprint.isPackage && targetFingerprint.isPackage))
        if mergeableDirectories && policy != .autoRename {
            actions.append(TransferPlanAction(
                kind: .merge, sourceURL: source, targetURL: target,
                sourceFingerprint: sourceFingerprint, targetFingerprint: targetFingerprint,
                isSelected: false
            ))
            let sourceChildren = try children(source)
            let targetChildren = try children(target)
            let sourceByName = Dictionary(uniqueKeysWithValues: sourceChildren.map { ($0.lastPathComponent, $0) })
            let targetByName = Dictionary(uniqueKeysWithValues: targetChildren.map { ($0.lastPathComponent, $0) })
            for name in sourceByName.keys.sorted() {
                try appendActions(
                    source: sourceByName[name]!, target: target.appendingPathComponent(name),
                    policy: policy, expandsPackages: expandsPackages, actions: &actions
                )
            }
            if policy == .synchronize {
                let kept = targetNamesHeld(by: Array(sourceByName.keys), in: target, existing: targetByName)
                for name in targetByName.keys.filter({ !kept.contains($0) }).sorted() {
                    let extra = targetByName[name]!
                    actions.append(TransferPlanAction(
                        kind: .trashTarget, sourceURL: nil, targetURL: extra,
                        sourceFingerprint: nil, targetFingerprint: try checkedFingerprint(extra), isSelected: true
                    ))
                }
            }
            return
        }

        // A file with the same name as a destination folder must not
        // replace that folder or its contents during a comparison transfer.
        let replacesPackage = sourceFingerprint.isPackage && targetFingerprint.isPackage
        if policy == .autoRename || (targetFingerprint.isDirectory && !replacesPackage && policy == .replace)
            || (targetFingerprint.isPackage && !replacesPackage && policy == .synchronize) {
            let renamedTarget = availableRenameTarget(for: target)
            actions.append(TransferPlanAction(
                kind: .autoRename, sourceURL: source, targetURL: renamedTarget,
                sourceFingerprint: sourceFingerprint, targetFingerprint: nil, isSelected: true
            ))
            return
        }
        let actionKind: TransferPlanActionKind
        let selected: Bool
        switch policy {
        case .missingOnly:
            actionKind = .skip; selected = false
        case .newerOnly:
            let sourceDate = sourceFingerprint.modificationDate ?? .distantPast
            let targetDate = targetFingerprint.modificationDate ?? .distantPast
            if let sourcePackage = sourceFingerprint.package, let targetPackage = targetFingerprint.package {
                selected = sourcePackage.dates.contains { path, date in
                    !path.isEmpty && date > (targetPackage.dates[path] ?? .distantPast)
                } || (sourcePackage.dates.count == 1 && sourceDate > targetDate)
            } else {
                selected = !targetFingerprint.isDirectory && sourceDate > targetDate
            }
            actionKind = selected ? .replace : .skip
        case .differentContents:
            if sourceFingerprint.isRegularFile, targetFingerprint.isRegularFile {
                selected = try !binaryEqual(source, target, sourceSize: sourceFingerprint.size, targetSize: targetFingerprint.size)
            } else if let sourcePackage = sourceFingerprint.package, let targetPackage = targetFingerprint.package {
                selected = sourcePackage.digest != targetPackage.digest
            } else {
                selected = false
            }
            actionKind = selected ? .replace : .skip
        case .replace, .synchronize:
            actionKind = .replace; selected = true
        case .autoRename:
            return
        }
        actions.append(TransferPlanAction(
            kind: actionKind, sourceURL: source, targetURL: target, sourceFingerprint: sourceFingerprint,
            targetFingerprint: targetFingerprint, isSelected: selected
        ))
    }

    /// The target items which the source names refer to. On a case-insensitive volume
    /// "A.txt" is the existing "a.txt", so the file system is asked, not the spelling.
    private static func targetNamesHeld(by sourceNames: [String], in target: URL,
                                        existing: [String: URL]) -> Set<String> {
        var held = Set(sourceNames.filter { existing[$0] != nil })
        func identity(_ url: URL) -> String? {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            return "\(info.st_dev):\(info.st_ino)"
        }
        var byIdentity: [String: [String]]?
        for name in sourceNames.sorted() where existing[name] == nil {
            guard let wanted = identity(target.appendingPathComponent(name)) else { continue }
            if byIdentity == nil {
                byIdentity = Dictionary(grouping: existing.keys) { identity(existing[$0]!) ?? "" }
            }
            let candidates = (byIdentity?[wanted] ?? []).filter { !held.contains($0) }
            // Hard links share an identity; take the one spelled like the source.
            if let match = candidates.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) ?? candidates.first {
                held.insert(match)
            }
        }
        return held
    }

    private static func binaryEqual(_ source: URL, _ target: URL, sourceSize: Int64?, targetSize: Int64?) throws -> Bool {
        guard let sourceSize, let targetSize, sourceSize == targetSize else { return false }
        let left = try FileHandle(forReadingFrom: source)
        defer { try? left.close() }
        let right = try FileHandle(forReadingFrom: target)
        defer { try? right.close() }
        while true {
            try Task.checkCancellation()
            let a = try left.read(upToCount: 1024 * 1024) ?? Data()
            let b = try right.read(upToCount: 1024 * 1024) ?? Data()
            if a != b { return false }
            if a.isEmpty { return true }
        }
    }

    /// Finder-like conflict names. The candidate is part of the preview. If it is
    /// taken by the time of execution, the copy or move refuses to replace the
    /// existing item and the next free name is tried.
    static func availableRenameTarget(for target: URL) -> URL {
        let directory = target.deletingLastPathComponent()
        let ext = target.pathExtension
        let stem = ext.isEmpty ? target.lastPathComponent : target.deletingPathExtension().lastPathComponent
        var sequence = 1
        while true {
            let suffix = sequence == 1 ? " copy" : " copy \(sequence)"
            let name = ext.isEmpty ? stem + suffix : stem + suffix + "." + ext
            let candidate = directory.appendingPathComponent(name)
            // Not fileExists: it follows links and would call a broken link's name free.
            if (try? FileManager.default.attributesOfItem(atPath: candidate.path)) == nil { return candidate }
            sequence += 1
        }
    }

    private static func children(_ directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
        )
    }

    static func checkedFingerprint(_ url: URL, includesPackageContents: Bool = true) throws -> TransferItemFingerprint? {
        // Transfer validation must query the filesystem afresh.
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        let fileType = attributes[.type] as? FileAttributeType
        let isPackage = fileType == .typeDirectory && ((try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true)
        return TransferItemFingerprint(
            isDirectory: fileType == .typeDirectory,
            isSymbolicLink: fileType == .typeSymbolicLink,
            isRegularFile: fileType == .typeRegular,
            size: (attributes[.size] as? NSNumber)?.int64Value,
            modificationDate: attributes[.modificationDate] as? Date,
            isPackage: isPackage, package: isPackage && includesPackageContents ? try PackageSnapshot.capture(url) : nil
        )
    }
}

struct TransferExecutionService: Sendable {
    func execute(
        _ plan: TransferExecutionPlan, allowsOverwrite: Bool, allowsDelete: Bool,
        progress: @escaping @Sendable (FileOperationProgress) -> Void = { _ in }
    ) async throws -> OperationOutcome {
        let worker = Task.detached(priority: .userInitiated) {
            var scopedURLs: [URL] = []
            for bookmark in [plan.sourceAccessBookmark, plan.targetAccessBookmark].compactMap({ $0 }) {
                let url = try FileSystemService.resolveBookmark(bookmark)
                if url.startAccessingSecurityScopedResource() { scopedURLs.append(url) }
            }
            defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }
            try Self.validate(plan, allowsOverwrite: allowsOverwrite, allowsDelete: allowsDelete)
            let sources = try plan.selectedActions.compactMap { action -> URL? in
                guard action.kind != .trashTarget, let source = action.sourceURL else { return nil }
                if plan.kind == .move && action.kind != .replace {
                    if try FileSystemService.isSameVolume(source.deletingLastPathComponent(), action.targetURL.deletingLastPathComponent()) {
                        return nil
                    }
                }
                return source
            }
            let required = try FileSystemService.measure(sources).bytes
            try FileSystemService.checkAvailableSpace(required: required, at: plan.targetDirectoryURL)
            return try Self.executeSynchronously(plan, progress: progress)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    static func validate(
        _ plan: TransferExecutionPlan, allowsOverwrite: Bool, allowsDelete: Bool
    ) throws {
        guard plan.confirmationStage >= 2 else { throw TransferPlanError.confirmationRequired }
        if plan.selectedActions.contains(where: { $0.kind == .replace }) && !allowsOverwrite {
            throw TransferPlanError.overwriteNotConfirmed
        }
        if plan.selectedActions.contains(where: { $0.kind == .trashTarget }) && !allowsDelete {
            throw TransferPlanError.deletionNotConfirmed
        }
        // Merge rows are descriptive rather than executable, but their
        // directory fingerprints guard against children being added or removed
        // after preview. Executable selected rows protect their own endpoints.
        for action in plan.actions where action.isSelected || action.kind == .merge {
            try Task.checkCancellation()
            if let source = action.sourceURL,
               try TransferPlanningService.checkedFingerprint(source) != action.sourceFingerprint {
                throw TransferPlanError.stalePlan
            }
            if action.kind != .autoRename,
               try TransferPlanningService.checkedFingerprint(action.targetURL) != action.targetFingerprint {
                throw TransferPlanError.stalePlan
            }
        }
    }

    private static func executeSynchronously(
        _ plan: TransferExecutionPlan, progress: @escaping @Sendable (FileOperationProgress) -> Void
    ) throws -> OperationOutcome {
        var steps: [HistoryStep] = []
        var resultingURLs: [URL] = []
        let total = plan.selectedActions.count
        let totalBytes = (try? FileSystemService.measure(plan.selectedActions.compactMap(\.sourceURL)).bytes) ?? 0
        var completedBytes: Int64 = 0
        progress(.init(completedBytes: 0, totalBytes: totalBytes, completedItems: 0, totalItems: total,
                       currentURL: plan.selectedActions.first?.sourceURL ?? plan.selectedActions.first?.targetURL))
        for action in plan.selectedActions {
            do {
              try Task.checkCancellation()
              let actionBytes = action.sourceURL.flatMap { try? FileSystemService.measure([$0]).bytes } ?? 0
              switch action.kind {
            case .copy:
                guard let source = action.sourceURL else { throw TransferPlanError.stalePlan }
                if plan.kind == .move {
                    try FileManager.default.moveItem(at: source, to: action.targetURL)
                    steps.append(.moved(from: source, to: action.targetURL))
                } else {
                    try stagedCopy(source, to: action.targetURL)
                    guard let sourceFP = HistoryFingerprint.capture(source), let targetFP = HistoryFingerprint.capture(action.targetURL) else {
                        throw TransferPlanError.stalePlan
                    }
                    steps.append(.copied(source: source, target: action.targetURL, sourceFingerprint: sourceFP, targetFingerprint: targetFP))
                }
                resultingURLs.append(action.targetURL)
            case .autoRename:
                guard let source = action.sourceURL else { throw TransferPlanError.stalePlan }
                var destination = action.targetURL
                let originalTarget = destination.deletingLastPathComponent().appendingPathComponent(source.lastPathComponent)
                while true {
                    try Task.checkCancellation()
                    if FileManager.default.fileExists(atPath: destination.path) {
                        destination = TransferPlanningService.availableRenameTarget(for: originalTarget)
                    }
                    do {
                        if plan.kind == .move {
                            try FileManager.default.moveItem(at: source, to: destination)
                            steps.append(.moved(from: source, to: destination))
                        } else {
                            try stagedCopy(source, to: destination)
                            guard let sourceFP = HistoryFingerprint.capture(source),
                                  let targetFP = HistoryFingerprint.capture(destination) else {
                                throw TransferPlanError.stalePlan
                            }
                            steps.append(.copied(source: source, target: destination,
                                                 sourceFingerprint: sourceFP, targetFingerprint: targetFP))
                        }
                        resultingURLs.append(destination)
                        break
                    } catch {
                        // A different process can claim the previewed name
                        // between existence check and copy/move. Retry only
                        // that collision; propagate every other filesystem error.
                        let failure = error as NSError
                        guard (failure.domain == NSCocoaErrorDomain && failure.code == CocoaError.fileWriteFileExists.rawValue)
                            || (failure.domain == NSPOSIXErrorDomain && failure.code == Int(EEXIST)) else { throw error }
                        destination = TransferPlanningService.availableRenameTarget(for: originalTarget)
                    }
                }
            case .replace:
                guard let source = action.sourceURL else { throw TransferPlanError.stalePlan }
                guard let sourceFP = HistoryFingerprint.capture(source, includesPackageContents: true) else {
                    throw TransferPlanError.stalePlan
                }
                let staging = action.targetURL.deletingLastPathComponent()
                    .appendingPathComponent(".quadfinder-stage-\(UUID().uuidString)")
                var replacedTrashURL: URL?
                var published = false
                do {
                    try FileManager.default.copyItem(at: source, to: staging)
                    try Task.checkCancellation()
                    guard try TransferPlanningService.checkedFingerprint(source) == action.sourceFingerprint,
                          try TransferPlanningService.checkedFingerprint(action.targetURL) == action.targetFingerprint else {
                        throw TransferPlanError.stalePlan
                    }
                    replacedTrashURL = try trash(action.targetURL)
                    try FileManager.default.moveItem(at: staging, to: action.targetURL)
                    published = true
                    guard let newFP = HistoryFingerprint.capture(action.targetURL, includesPackageContents: true) else {
                        throw TransferPlanError.stalePlan
                    }
                    if plan.kind == .move { try FileManager.default.removeItem(at: source) }
                    steps.append(.replaced(source: source, target: action.targetURL, oldTrashURL: replacedTrashURL,
                                           sourceFingerprint: sourceFP, newFingerprint: newFP, movesSource: plan.kind == .move))
                    resultingURLs.append(action.targetURL)
                } catch {
                    try? FileManager.default.removeItem(at: staging)
                    if let replacedTrashURL {
                        // Keep the fully staged destination if removing a
                        // source directory failed partway through.
                        if published, plan.kind != .move || sourceFP.type != FileAttributeType.typeDirectory.rawValue {
                            try? FileManager.default.removeItem(at: action.targetURL)
                        }
                        if !FileManager.default.fileExists(atPath: action.targetURL.path) {
                            try? FileManager.default.moveItem(at: replacedTrashURL, to: action.targetURL)
                        }
                    }
                    throw error
                }
            case .trashTarget:
                let trashed = try trash(action.targetURL)
                steps.append(.trashed(original: action.targetURL, trashURL: trashed))
            case .merge, .skip:
                break
              }
              completedBytes += actionBytes
              progress(.init(completedBytes: completedBytes, totalBytes: totalBytes, completedItems: steps.count,
                             totalItems: total, currentURL: action.targetURL))
            } catch {
                throw PartialOperationFailure(outcome: .init(completedBytes: completedBytes, completedItems: steps.count,
                                                              resultingURLs: resultingURLs, historySteps: steps), underlying: error)
            }
        }
        progress(.init(completedBytes: totalBytes, totalBytes: totalBytes, completedItems: total,
                       totalItems: total, currentURL: plan.selectedActions.last?.targetURL))
        if plan.kind == .move {
            // Work from the deepest folder up so undo can restore parent
            // directories before returning their children.
            let mergedDirectories = plan.actions.filter { $0.kind == .merge }.compactMap(\.sourceURL)
            for directory in mergedDirectories.reversed() {
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path),
                      let mode = attributes[.posixPermissions] as? NSNumber,
                      FileSystemService.removeEmptyDirectory(directory) else { continue }
                steps.append(.removedEmptyDirectory(directory, permissions: mode.intValue))
            }
        }
        return OperationOutcome(completedBytes: completedBytes, completedItems: total,
                                resultingURLs: resultingURLs, historySteps: steps)
    }

    static func stagedCopy(_ source: URL, to destination: URL) throws {
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".quadfinder-stage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: source, to: staging)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: staging, to: destination)
    }

    private static func trash(_ url: URL) throws -> URL? {
        do {
            return try UserLocations.trashItem(at: url)
        } catch {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSURLErrorKey: url, NSUnderlyingErrorKey: error,
                NSLocalizedDescriptionKey: TransferPlanError.trashUnavailable(url).localizedDescription + "\n" + error.localizedDescription,
            ])
        }
    }
}
