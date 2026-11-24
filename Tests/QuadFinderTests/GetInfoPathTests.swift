import AppKit
import SwiftUI
import Testing
@testable import QuadFinder

struct GetInfoPathTests {
    @Test @MainActor func longPathStaysOnOneLineAndCanBeScrolledAndCopied() throws {
        let leaf = "選択したいファイル.txt"
        let path = "/" + Array(repeating: "long parent folder", count: 12).joined(separator: "/") + "/" + leaf
        let host = NSHostingView(rootView: SelectablePathView(path: path).frame(width: 160, height: 28))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 160, height: 28),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        func findText(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView { return text }
            return view.subviews.lazy.compactMap { findText($0) }.first
        }
        let text = try #require(findText(host))
        let scroll = try #require(text.enclosingScrollView)
        let layout = try #require(text.layoutManager)
        #expect(!text.isEditable && text.isSelectable && scroll.hasHorizontalScroller)
        #expect(text.string == path)
        #expect(text.frame.width > scroll.contentSize.width)
        var firstLine = NSRange()
        _ = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: &firstLine)
        #expect(firstLine.length == layout.numberOfGlyphs)

        let range = (path as NSString).range(of: leaf)
        #expect(window.makeFirstResponder(text))
        text.setSelectedRange(range)
        text.scrollRangeToVisible(range)
        #expect(scroll.contentView.bounds.minX > 0)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let types = text.writablePasteboardTypes
        #expect(!types.isEmpty)
        #expect(text.writeSelection(to: pasteboard, types: types), "\(types)")
        #expect(pasteboard.string(forType: .string) == leaf)
        #expect(text.selectedRange() == range)
    }
}
