import AppKit
import Testing
@testable import QuadFinder

@Suite("Pane input routing")
struct PaneInputRoutingTests {
    @Test func searchBlocksFileCommandsInTheActivePane() {
        #expect(PaneInputRoutingPolicy.allowsFileCommands(isActivePane: true, isShowingSearch: false))
        #expect(!PaneInputRoutingPolicy.allowsFileCommands(isActivePane: true, isShowingSearch: true))
        #expect(!PaneInputRoutingPolicy.allowsFileCommands(isActivePane: false, isShowingSearch: false))
    }

    @Test func finderKeysDistinguishOpeningRenamingAndOrdinaryNavigation() {
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        #expect(PaneInputRoutingPolicy.finderKeyAction(characters: down, modifiers: .command) == .open)
        #expect(PaneInputRoutingPolicy.finderKeyAction(characters: down, modifiers: []) == nil)
        #expect(PaneInputRoutingPolicy.finderKeyAction(characters: "\r", modifiers: []) == .rename)
        #expect(PaneInputRoutingPolicy.finderKeyAction(characters: "\r", modifiers: .shift) == nil)
    }

    @Test func pointerOpeningRequiresAnExplicitContentURL() {
        let url = URL(fileURLWithPath: "/tmp/selected")
        #expect(PointerOpenRequest(url: url, hitRegion: .content).contentURL == url)
        for region in [PointerOpenRequest.HitRegion.disclosure, .rowWhitespace,
                       .metadataColumn, .background, .chrome] {
            #expect(PointerOpenRequest(url: url, hitRegion: region).contentURL == nil)
        }
    }

    @Test func spaceIsHandledOnlyByActivePaneOutsideTextEditing() {
        #expect(PaneInputRoutingPolicy.shouldHandleQuickLook(isActivePane: true, isTextEditing: false))
        #expect(!PaneInputRoutingPolicy.shouldHandleQuickLook(isActivePane: false, isTextEditing: false))
        #expect(!PaneInputRoutingPolicy.shouldHandleQuickLook(isActivePane: true, isTextEditing: true))
    }

    @Test func selectAllFallsBackOnlyForTheActivePaneWhenResponderDidNotHandleIt() {
        #expect(PaneInputRoutingPolicy.shouldSelectAllInPane(isActivePane: true, firstResponderHandledAction: false))
        #expect(!PaneInputRoutingPolicy.shouldSelectAllInPane(isActivePane: false, firstResponderHandledAction: false))
        #expect(!PaneInputRoutingPolicy.shouldSelectAllInPane(isActivePane: true, firstResponderHandledAction: true))
    }

    @Test func functionKeyTransferLeavesJapaneseConversionKeysWithTheEditor() {
        let f5 = String(UnicodeScalar(NSF5FunctionKey)!)
        let f6 = String(UnicodeScalar(NSF6FunctionKey)!)
        #expect(PaneInputRoutingPolicy.keyboardTransferKind(characters: f5, isActivePane: true, isTextEditing: false) == .copy)
        #expect(PaneInputRoutingPolicy.keyboardTransferKind(characters: f6, isActivePane: true, isTextEditing: false) == .move)
        #expect(PaneInputRoutingPolicy.keyboardTransferKind(characters: f6, isActivePane: true, isTextEditing: true) == nil)
        #expect(PaneInputRoutingPolicy.keyboardTransferKind(characters: f6, isActivePane: false, isTextEditing: false) == nil)
    }
}
