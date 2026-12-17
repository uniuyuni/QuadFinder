import AppKit
import Testing
import UniformTypeIdentifiers
@testable import QuadFinder

@Suite("Native file drag bridge")
struct NativeFileDragBridgeTests {
    @Test func pasteboardIncludesNativeURLAndPrivatePayload() throws {
        let payload = PaneFileDragPayload(sourcePaneID: UUID(), url: URL(fileURLWithPath: "/tmp/example"))
        let item = NativeFileDragPasteboard.item(for: payload)
        #expect(item.types.contains(.fileURL))
        #expect(item.types.contains(NativeFileDragPasteboard.paneItemType))
        #expect(item.string(forType: .fileURL) == payload.url.absoluteString)
        let data = try #require(item.data(forType: NativeFileDragPasteboard.paneItemType))
        #expect(try JSONDecoder().decode(PaneFileDragPayload.self, from: data).url == payload.url)
    }

    @Test func singleAndMultipleSelectionRoundTripEveryNativeItem() throws {
        let paneID = UUID()
        for count in [1, 3] {
            let payloads = (0..<count).map {
                PaneFileDragPayload(sourcePaneID: paneID, url: URL(fileURLWithPath: "/tmp/item-\($0)"))
            }
            let items = NativeFileDragPasteboard.items(for: payloads)
            #expect(items.count == count)
            #expect(items.allSatisfy { $0.types.contains(.fileURL) })
            let decoded = NativeFileDragPasteboard.payloads(from: items)
            #expect(decoded.map(\.url) == payloads.map(\.url))
            #expect(decoded.allSatisfy { $0.sourcePaneID == paneID })
        }
    }

    @Test func hitTestedBatchProviderRoundTripsAllInternalURLs() async throws {
        let paneID = UUID()
        let payloads = (0..<3).map { PaneFileDragPayload(sourcePaneID: paneID, url: URL(fileURLWithPath: "/tmp/batch-\($0)")) }
        let provider = PaneDragItemProvider.makeBatch(payloads)
        #expect(provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier))
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            readPaneBatch(from: provider, continuation: continuation)
        }
        let decoded = try JSONDecoder().decode(PaneFileDragBatchPayload.self, from: data)
        #expect(decoded.payloads.map(\.url) == payloads.map(\.url))
    }


    @Test func operationMasksAdvertiseSupportedOperationsForTheWholeDrag() {
        #expect(NativeFileDragOperationPolicy.mask(isInsideApplication: false) == [.copy, .move, .link, .generic, .delete])
        #expect(NativeFileDragOperationPolicy.mask(isInsideApplication: true) == [.copy, .move, .link, .generic])
    }

    @Test func finderDestinationSemanticsMatchVolumeAndModifiers() {
        #expect(FinderDragOperationPolicy.operation(modifiers: [], sameVolume: true) == .move)
        #expect(FinderDragOperationPolicy.operation(modifiers: [.option], sameVolume: true) == .copy)
        #expect(FinderDragOperationPolicy.operation(modifiers: [.command, .option], sameVolume: true) == .link)
        #expect(FinderDragOperationPolicy.operation(modifiers: [], sameVolume: false) == .copy)
        #expect(FinderDragOperationPolicy.operation(modifiers: [.command], sameVolume: false) == .move)
        #expect(FinderDragOperationPolicy.operation(modifiers: [.command, .option], sameVolume: false) == .link)
    }

    @Test func volumeComparisonRequiresEverySourceOnTargetVolume() {
        let sources = [URL(fileURLWithPath: "/a"), URL(fileURLWithPath: "/b")]
        let target = URL(fileURLWithPath: "/target")
        let ids: [String: AnyHashable] = ["/a": 1, "/b": 1, "/target": 1]
        #expect(FinderDragOperationPolicy.sameVolume(sourceURLs: sources, targetDirectory: target,
            resourceValues: { ids[$0.path] }))
        let mixed: [String: AnyHashable] = ["/a": 1, "/b": 2, "/target": 1]
        #expect(!FinderDragOperationPolicy.sameVolume(sourceURLs: sources, targetDirectory: target,
            resourceValues: { mixed[$0.path] }))
    }

    @Test func validatedIntentOnlyMatchesTheDropThatProducedTheCursor() {
        let source = URL(fileURLWithPath: "/tmp/source")
        let target = URL(fileURLWithPath: "/tmp/target", isDirectory: true)
        let validation = NativeValidatedDrop(sourceURLs: [source], targetDirectory: target, intent: .move)

        #expect(validation.matches(sourceURLs: [source], targetDirectory: target))
        #expect(validation.intent == .move)
        #expect(!validation.matches(sourceURLs: [source], targetDirectory: URL(fileURLWithPath: "/tmp/other")))
        #expect(!validation.matches(sourceURLs: [URL(fileURLWithPath: "/tmp/other-source")], targetDirectory: target))
    }

    @Test @MainActor func acceptanceUsesTheLastBadgeForThisSession() {
        let source = URL(fileURLWithPath: "/tmp/source")
        let target = URL(fileURLWithPath: "/tmp/folder-row", isDirectory: true)
        var drop = NativeFileDropSession()
        let allowed: NSDragOperation = [.copy, .move, .link]

        #expect(drop.propose(sequence: 1, urls: [source], target: target,
                             allowed: allowed, modifiers: [.option]) == .copy)
        #expect(drop.propose(sequence: 1, urls: [source], target: target,
                             allowed: allowed, modifiers: [.command, .option]) == .link)
        let accepted = drop.accept(sequence: 1, urls: [source])
        #expect(accepted?.targetDirectory == FileURLIdentity.canonical(target))
        #expect(accepted?.intent == .link)
        #expect(drop.accept(sequence: 1, urls: [source]) == nil)

        #expect(drop.propose(sequence: 2, urls: [source], target: target,
                             allowed: allowed, modifiers: [.command]) == .move)
        #expect(drop.accept(sequence: 3, urls: [source]) == nil)
    }

    /// AppKit hands the destination the source mask narrowed by the held keys:
    /// Command leaves only `.generic`, Option only `.copy`. Command to another
    /// device (move) and Command+Option (link) must still go through.
    @Test func modifierNarrowedMaskStillAllowsMoveAndLink() {
        let mask = NativeFileDragOperationPolicy.mask(isInsideApplication: true)
        #expect(NativeFileDropSession.offeredOperation(.move, allowed: mask.intersection(.generic),
                                                       modifiers: [.command]) == .move)
        for narrowed: NSDragOperation in [.generic, .copy, [.copy, .generic], .link] {
            #expect(NativeFileDropSession.offeredOperation(.link, allowed: mask.intersection(narrowed),
                                                           modifiers: [.command, .option]) == .link)
        }
        #expect(NativeFileDropSession.offeredOperation(.copy, allowed: mask.intersection(.copy),
                                                       modifiers: [.option]) == .copy)
    }

    /// Answering `.move` to a Command-narrowed `.generic` mask makes AppKit refuse the drop.
    @Test @MainActor func commandMoveAnswersWithinTheNarrowedMask() {
        let source = URL(fileURLWithPath: "/tmp/source")
        let target = URL(fileURLWithPath: "/tmp/target", isDirectory: true)
        var drop = NativeFileDropSession()
        let mask = NativeFileDragOperationPolicy.mask(isInsideApplication: true)
        #expect(drop.propose(sequence: 1, urls: [source], target: target,
                             allowed: mask.intersection(.generic), modifiers: [.command]) == .generic)
        #expect(drop.accept(sequence: 1, urls: [source])?.intent == .move)
        #expect(drop.propose(sequence: 2, urls: [source], target: target,
                             allowed: mask.intersection(.generic), modifiers: [.command, .option]) == .generic)
        #expect(drop.accept(sequence: 2, urls: [source])?.intent == .link)
        #expect(NativeFileDropSession.reportedOperation(.link, allowed: .copy) == .copy)
    }

    @Test func operationMatchesWhatTheSourceAllows() {
        #expect(NativeFileDropSession.offeredOperation(.move, allowed: .copy, modifiers: []) == .copy)
        #expect(NativeFileDropSession.offeredOperation(.move, allowed: .copy, modifiers: [.command]) == [])
        #expect(NativeFileDropSession.offeredOperation(.link, allowed: [], modifiers: [.command, .option]) == [])
        #expect(NativeFileDropSession.offeredOperation(.copy, allowed: .move, modifiers: []) == [])
        #expect(NativeFileDropSession.offeredOperation(.copy, allowed: .delete, modifiers: []) == [])
    }
}

// File scope keeps the callback free of any actor isolation: NSItemProvider calls it on its own queue.
private func readPaneBatch(from provider: NSItemProvider, continuation: CheckedContinuation<Data, any Error>) {
    // An explicit nonisolated type: an inferred @MainActor closure traps when called off the main queue.
    let handler: @Sendable (Data?, (any Error)?) -> Void = { data, error in
        if let data { continuation.resume(returning: data) }
        else { continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
    }
    provider.loadDataRepresentation(forTypeIdentifier: UTType.quadFinderPaneBatch.identifier, completionHandler: handler)
}
