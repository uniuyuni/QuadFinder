import AppKit

enum FileAccessFailure {
    static func isPermissionDenied(_ error: Error) -> Bool {
        if let partial = error as? PartialOperationFailure {
            return isPermissionDenied(partial.underlying)
        }
        if let finderError = error as? FinderActionError, case .trashFailed(_, let cause) = finderError {
            return isPermissionDenied(cause)
        }
        if error is SecurityScopeError { return true }
        let value = error as NSError
        if value.domain == NSPOSIXErrorDomain, [Int(EACCES), Int(EPERM)].contains(value.code) { return true }
        if value.domain == NSCocoaErrorDomain,
           [CocoaError.fileReadNoPermission.rawValue, CocoaError.fileWriteNoPermission.rawValue].contains(value.code) {
            return true
        }
        if let underlying = value.userInfo[NSUnderlyingErrorKey] as? Error {
            return isPermissionDenied(underlying)
        }
        return false
    }

    static var guidance: String {
        L10n.tr("アクセスが引き続き拒否される場合は、Finderの「情報を見る」で共有とアクセス権を確認するか、管理者にアクセスを依頼してください。macOSのプライバシー設定でQuadFinderへの許可が必要な場所もあります。")
    }
}

extension WorkspaceStore {
    func performFileAction(
        title: String, directories: [URL], requestedURLs: [URL], paneID: UUID?,
        bookmark: Data?, canRetry: () -> Bool = { true }, action: (Data?) throws -> Void
    ) {
        func run(with bookmark: Data?) throws {
            var scope = SecurityScopeSession()
            defer { scope.stop() }
            try scope.add(bookmark: bookmark, requestedURLs: requestedURLs)
            try action(bookmark)
        }
        do {
            try run(with: bookmark)
        } catch {
            guard canRetry(), FileAccessFailure.isPermissionDenied(error) else {
                reportFileAccessFailure(title, error: error)
                return
            }
            guard let grant = recoverFolderAccess(for: directories, title: title, cause: error) else { return }
            rememberFolderGrant(grant, in: paneID)
            do { try run(with: grant.bookmark) }
            catch { reportFileAccessFailure(title, error: error) }
        }
    }

    func recoverFolderAccess(
        for directories: [URL], title: String, cause: Error? = nil
    ) -> (url: URL, bookmark: Data?)? {
        guard let directory = directories.first else { return nil }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        let prompt = L10n.format("「%@」へのアクセスを許可するには、対象を含むフォルダを選択してください。", directory.path)
        alert.informativeText = [cause?.localizedDescription, prompt].compactMap { $0 }.joined(separator: "\n\n")
        alert.addButton(withTitle: L10n.tr("フォルダを選択…"))
        alert.addButton(withTitle: L10n.tr("キャンセル"))
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return requestFolderGrant(covering: directories, initialURL: directory, message: prompt)
    }

    func rememberFolderGrant(_ grant: (url: URL, bookmark: Data?), in paneID: UUID?) {
        guard let paneID, let pane = pane(id: paneID), let bookmark = grant.bookmark,
              SecurityScopeAccess().contains(scopeURL: grant.url, requestedURL: pane.currentURL) else { return }
        updatePane(id: paneID) { $0.accessBookmark = bookmark }
    }

    func reportFileAccessFailure(_ title: String, error: Error) {
        if FileAccessFailure.isPermissionDenied(error) {
            self.error = UserFacingError(title: title, message: error.localizedDescription + "\n\n" + FileAccessFailure.guidance)
        } else {
            report(title, error: error)
        }
    }

    func handleTransferFailure(_ operation: PendingFileOperation, error: Error, committed: Bool) -> PendingFileOperation? {
        // Undo, redo and synchronization may be started from a place which is closed by the
        // time they fail, or from the history sheet, and the queue panel may be hidden, so
        // say so in an alert, which whichever is in front shows.
        guard operation.kind != .sync, operation.historyReplay == nil,
              operation.transferPlan?.policy != .synchronize else {
            reportFileAccessFailure(L10n.tr("ファイル操作に失敗しました。"), error: error)
            return nil
        }
        guard FileAccessFailure.isPermissionDenied(error) else {
            if operation.transferPlan == nil {
                report(L10n.tr("ファイル操作に失敗しました。"), error: error)
            }
            return nil
        }
        let title = L10n.tr("ファイル操作に必要なアクセス権がありません")
        guard !committed, !operation.didRetryAccess else {
            reportFileAccessFailure(title, error: error)
            return nil
        }
        guard let bookmarks = requestTransferAccess(sourceURLs: operation.sourceURLs, targetURL: operation.targetDirectoryURL,
                                                     sourcePaneID: operation.sourcePaneID, targetPaneID: operation.targetPaneID,
                                                     cause: error) else { return nil }
        let plan = operation.transferPlan.map {
            TransferExecutionPlan(kind: $0.kind, policy: $0.policy, sourceURLs: $0.sourceURLs,
                                  targetDirectoryURL: $0.targetDirectoryURL, sourceAccessBookmark: bookmarks.source,
                                  targetAccessBookmark: bookmarks.target, actions: $0.actions,
                                  confirmationStage: $0.confirmationStage)
        }
        return PendingFileOperation(
            kind: operation.kind, sourcePaneID: operation.sourcePaneID, targetPaneID: operation.targetPaneID,
            sourceURLs: operation.sourceURLs, targetDirectoryURL: operation.targetDirectoryURL,
            sourceAccessBookmark: bookmarks.source, targetAccessBookmark: bookmarks.target,
            transferPlan: plan, clipboardCutReceipt: operation.clipboardCutReceipt, didRetryAccess: true
        )
    }

    func requestTransferAccess(
        sourceURLs: [URL], targetURL: URL, sourcePaneID: UUID?, targetPaneID: UUID?, cause: Error
    ) -> (source: Data?, target: Data?)? {
        let sources = sourceURLs.map { $0.deletingLastPathComponent() }
        let access = SecurityScopeAccess()
        guard let targetGrant = recoverFolderAccess(for: [targetURL],
            title: L10n.tr("ファイル操作に必要なアクセス権がありません"), cause: cause) else { return nil }
        let sourceGrant: (url: URL, bookmark: Data?)
        if sources.allSatisfy({ access.contains(scopeURL: targetGrant.url, requestedURL: $0) }) {
            sourceGrant = targetGrant
        } else {
            guard let grant = requestFolderGrant(covering: sources, initialURL: sources.first,
                                                 message: L10n.tr("操作元を含むフォルダを選択してください。")) else { return nil }
            sourceGrant = grant
        }
        rememberFolderGrant(sourceGrant, in: sourcePaneID)
        rememberFolderGrant(targetGrant, in: targetPaneID)
        return (sourceGrant.bookmark, targetGrant.bookmark)
    }
}
