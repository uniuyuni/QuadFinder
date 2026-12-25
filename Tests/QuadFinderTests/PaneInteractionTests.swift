import AppKit
import SwiftUI
import Foundation
import Testing
@testable import QuadFinder

@Suite("Pane interaction policies")
struct PaneInteractionTests {
    @MainActor
    @Test func dividerReceivesDragsAcrossItsTargetOnBothAxes() throws {
        for axis in [Axis.horizontal, .vertical] {
            var result = 0.0
            let width = axis == .horizontal ? DividerMetrics.pointerHitThickness : 100
            let height = axis == .vertical ? DividerMetrics.pointerHitThickness : 100
            let host = NSHostingView(rootView: DividerHandle(axis: axis, ratio: 0.5, containerExtent: 100,
                                                            changed: { result = $0 }, reset: {})
                .frame(width: width, height: height))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            let point = NSPoint(x: axis == .horizontal ? 2 : 50, y: axis == .vertical ? 2 : 50)
            let hit = try #require(host.hitTest(point))
            let view = try #require(hit as? DividerInteractionNSView, "Hit \(type(of: hit))")
            func event(_ type: NSEvent.EventType, _ location: NSPoint) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                   windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            view.mouseDown(with: event(.leftMouseDown, point))
            let moved = axis == .horizontal ? NSPoint(x: point.x + 20, y: point.y) : NSPoint(x: point.x, y: point.y - 20)
            view.mouseDragged(with: event(.leftMouseDragged, moved))
            #expect(abs(result - 0.7) < 0.0001)
        }
    }

    @MainActor
    @Test(arguments: [PaneLayout.leading, .trailing, .top, .bottom])
    func threePaneDividersAreMountedAndDraggable(layout: PaneLayout) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent(String(repeating: "long-filename-", count: 8) + ".txt"))
        let storage = MemoryWorkspacePersistence.Storage()
        var state = WorkspaceState.initial(homeURL: root)
        for slot in [PaneSlot.topRight, .bottomLeft] {
            let pane = PaneState(currentURL: root)
            state.panes.append(pane)
            state.slots[slot] = pane.id
        }
        state.layout = layout
        if layout == .trailing {
            state.verticalRatio = 0.34
            state.horizontalRatio = 0.46
            for index in state.panes.indices { state.panes[index].viewStyle = .tree }
        }
        try MemoryWorkspacePersistence(storage: storage).save(state)
        let workspace = WorkspaceStore(persistence: MemoryWorkspacePersistence(storage: storage))
        let host = NSHostingView(rootView: PaneGridView().environmentObject(workspace).frame(width: 600, height: 400))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let mounted = ContinuousClock.now + .seconds(30)
        repeat {
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
        } while descendants(host).filter({ $0 is DividerInteractionNSView }).count < 2 && ContinuousClock.now < mounted
        let handles = descendants(host).compactMap { $0 as? DividerInteractionNSView }
        #expect(handles.count == 2)
        for axis in [Axis.horizontal, .vertical] {
            let view = try #require(handles.first { $0.axis == axis })
            let rect = host.convert(view.bounds, from: view)
            #expect(rect.width >= (axis == .horizontal ? 9 : 150), "\(layout): \(axis) \(rect)")
            #expect(rect.height >= (axis == .vertical ? 9 : 150), "\(layout): \(axis) \(rect)")
            let location = NSPoint(x: rect.midX, y: rect.midY)
            let hit = try #require(host.hitTest(host.convert(location, to: host.superview)), "\(layout): no hit at \(location)")
            #expect(hit === view, "\(layout): \(axis) hit \(type(of: hit)) at \(location), handle \(rect), hit bounds \(host.convert(hit.bounds, from: hit)), parent \(String(describing: hit.superview))")
            guard hit === view else { continue }
            let windowPoint = host.convert(location, to: nil)
            func event(_ type: NSEvent.EventType, _ location: NSPoint) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                   windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                   clickCount: 1, pressure: 1)!
            }
            window.sendEvent(event(.leftMouseDown, windowPoint))
            let moved = axis == .horizontal ? NSPoint(x: windowPoint.x + 60, y: windowPoint.y)
                : NSPoint(x: windowPoint.x, y: windowPoint.y - 40)
            window.sendEvent(event(.leftMouseDragged, moved))
            window.sendEvent(event(.leftMouseUp, moved))
            let actual = axis == .horizontal ? workspace.state.verticalRatio : workspace.state.horizontalRatio
            let original = axis == .horizontal ? state.verticalRatio : state.horizontalRatio
            #expect(abs(actual - (original + 0.1)) < 0.001, "\(layout): \(axis) ratio \(actual)")
            var updatedRect = rect
            var displacement = 0.0
            let redrawn = ContinuousClock.now + .seconds(30)
            repeat {
                try await Task.sleep(for: .milliseconds(30))
                host.layoutSubtreeIfNeeded()
                let updatedHandles = descendants(host).compactMap { $0 as? DividerInteractionNSView }
                let updated = try #require(updatedHandles.first { $0.axis == axis })
                updatedRect = host.convert(updated.bounds, from: updated)
                displacement = axis == .horizontal ? abs(updatedRect.midX - rect.midX) : abs(updatedRect.midY - rect.midY)
            } while displacement <= 30 && ContinuousClock.now < redrawn
            #expect(displacement > 30, "\(layout): \(axis) divider did not move: \(rect) -> \(updatedRect)")
        }
    }

    @Test func contextClickKeepsWholeSelectionOnlyWhenClickedInsideIt() {
        let a = URL(fileURLWithPath: "/a")
        let b = URL(fileURLWithPath: "/b")
        let c = URL(fileURLWithPath: "/c")
        #expect(PaneSelectionPolicy.contextTargets(clicked: b, selection: [a, b]) == [a, b])
        #expect(PaneSelectionPolicy.contextTargets(clicked: c, selection: [a, b]) == [c])
    }

    @Test func shiftRangeWorksInBothDirections() {
        let urls = (0..<5).map { URL(fileURLWithPath: "/\($0)") }
        #expect(PaneSelectionPolicy.range(anchor: urls[1], clicked: urls[3], orderedItems: urls) == Set(urls[1...3]))
        #expect(PaneSelectionPolicy.range(anchor: urls[3], clicked: urls[1], orderedItems: urls) == Set(urls[1...3]))
    }

    @MainActor
    @Test func columnNavigationDropsStaleRightColumns() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = base.appendingPathComponent("first")
        let second = base.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let rootItems = [
            FileItem(url: first, isDirectory: true, size: nil, modificationDate: nil, isUbiquitous: false, cloudDownloadStatus: nil),
            FileItem(url: second, isDirectory: true, size: nil, modificationDate: nil, isUbiquitous: false, cloudDownloadStatus: nil)
        ]
        let model = ColumnBrowserModel()
        model.setRoot(url: base, items: rootItems)
        model.select(rootItems[0], in: 0, bookmark: nil)
        await model.waitForLoad()
        #expect(model.levels.count == 2)
        model.select(rootItems[1], in: 0, bookmark: nil)
        await model.waitForLoad()
        #expect(model.levels.count == 2)
        #expect(model.levels[1].directoryURL == second)
    }

    @MainActor
    @Test func columnRefreshUpdatesAlreadyVisibleChildDirectory() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let child = base.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let childItem = FileItem(url: child, isDirectory: true, size: nil,
                                 modificationDate: nil, isUbiquitous: false,
                                 cloudDownloadStatus: nil)
        let model = ColumnBrowserModel(fileSystem: FileSystemService(listingCache: DirectoryListingCache()))
        model.setRoot(url: base, items: [childItem])
        model.select(childItem, in: 0, bookmark: nil)
        await model.waitForLoad()
        #expect(model.levels[1].items.isEmpty)

        let added = child.appendingPathComponent("visible.txt")
        try Data("visible".utf8).write(to: added)
        // DirectoryMonitoringCenter reports the displayed root for descendant
        // FSEvents, so root notification must refresh every visible column.
        model.reloadVisibleDirectories(changedURL: base, rootURL: base,
                                       showsHiddenFiles: false, bookmark: nil)
        await model.waitForRefresh()
        #expect(model.levels[1].items.contains { FileURLIdentity.isSame($0.url, added) })

        try FileManager.default.removeItem(at: added)
        model.reloadVisibleDirectories(changedURL: child, rootURL: base,
                                       showsHiddenFiles: false, bookmark: nil)
        await model.waitForRefresh()
        #expect(!model.levels[1].items.contains { FileURLIdentity.isSame($0.url, added) })
    }

    @MainActor
    @Test func continuousColumnEventsStillPublishFinalChildSnapshot() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let child = base.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let childItem = FileItem(url: child, isDirectory: true, size: nil,
                                 modificationDate: nil, isUbiquitous: false,
                                 cloudDownloadStatus: nil)
        let model = ColumnBrowserModel(fileSystem: FileSystemService(listingCache: DirectoryListingCache()))
        model.setRoot(url: base, items: [childItem])
        model.select(childItem, in: 0, bookmark: nil)
        await model.waitForLoad()
        let final = child.appendingPathComponent("final.txt")
        try Data("final".utf8).write(to: final)

        for _ in 0..<60 {
            model.reloadVisibleDirectories(changedURL: base, rootURL: base,
                                           showsHiddenFiles: false, bookmark: nil)
            try await Task.sleep(for: .milliseconds(5))
        }
        await model.waitForRefresh()
        #expect(model.levels[1].items.contains { FileURLIdentity.isSame($0.url, final) })
    }
}
