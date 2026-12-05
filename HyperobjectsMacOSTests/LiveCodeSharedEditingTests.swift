//
//  LiveCodeSharedEditingTests.swift
//  HyperobjectsMacOSTests
//
//  Both render windows edit one buffer: typing, undo and the caret are shared, scrolling one
//  window scrolls the other to the same top line, and commands that act on "the editor" reach
//  exactly one window (the one used last). Each test drives real overlays in off-screen windows.
//

import Testing
import Foundation
import AppKit
import SwiftUI
@testable import HyperobjectsMacOS

/// Lets a test remove an overlay or make it read-only while its window stays open.
private final class OverlayHostModel: ObservableObject {
    @Published var isShown = true
    @Published var isEditable = true
}

private struct OverlayHost: View {
    @ObservedObject var model: OverlayHostModel
    let session: LiveCodeSession
    let role: CodeOverlayRole
    let output: CodeOverlayOutput
    let windowOverlay: LiveCodeWindowOverlay?

    var body: some View {
        if model.isShown {
            LiveCodeOverlay(session: session, role: role, isEditable: model.isEditable, output: output,
                            features: LiveCodeOverlayFeatures(), windowOverlay: windowOverlay)
        } else {
            Color.clear
        }
    }
}

// Serialized: the "focus editor" notification is app-wide.
@MainActor
@Suite(.serialized)
struct LiveCodeSharedEditingTests {

    private struct Window {
        let window: NSWindow
        let model: OverlayHostModel
        var editor: LiveCodeTextView? { find(LiveCodeTextView.self, in: window.contentView) }
        var scrollView: LiveCodeScrollView? { find(LiveCodeScrollView.self, in: window.contentView) }
    }

    private func makeWindow(_ workspace: LiveCodeWorkspace, _ session: LiveCodeSession, role: CodeOverlayRole,
                            editable: Bool = true, size: CGSize = CGSize(width: 900, height: 600),
                            output: CodeOverlayOutput = .burnedIn) -> Window {
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let model = OverlayHostModel()
        model.isEditable = editable
        window.contentView = NSHostingView(rootView: OverlayHost(
            model: model, session: session, role: role, output: output,
            windowOverlay: workspace.windowOverlay(for: role)))
        window.contentView?.layoutSubtreeIfNeeded()
        return Window(window: window, model: model)
    }

    /// Lets SwiftUI and the main queue catch up (and closes the current undo group).
    private func settle() async {
        for _ in 0..<8 {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    /// Line number (1-based) of the line fragment at the top of an editor's visible text.
    private func topLine(_ editor: NSTextView, _ scrollView: NSScrollView) -> Int {
        guard let lm = editor.layoutManager, let tc = editor.textContainer else { return 0 }
        let y = scrollView.contentView.bounds.minY - editor.frame.minY - editor.textContainerOrigin.y
        let glyph = lm.glyphIndex(for: NSPoint(x: 0, y: max(y, 0)), in: tc)
        let index = lm.characterIndexForGlyph(at: glyph)
        return (editor.string as NSString).substring(to: index).reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
    }

    @Test func typingInEitherWindowEditsTheOneSharedBuffer() async throws {
        let workspace = LiveCodeWorkspace()
        let session = workspace.javascript
        session.text = "var a = 1;"
        let main = makeWindow(workspace, session, role: .main)
        let secondary = makeWindow(workspace, session, role: .secondary, size: CGSize(width: 1400, height: 500))
        defer { main.window.close(); secondary.window.close() }
        await settle()

        let mainEditor = try #require(main.editor)
        let secondaryEditor = try #require(secondary.editor)
        #expect(mainEditor.textStorage === session.textStorage)
        #expect(secondaryEditor.textStorage === session.textStorage)
        #expect(session.textStorage.layoutManagers.count == 2)

        // Type in the secondary window.
        secondary.window.makeFirstResponder(secondaryEditor)
        #expect(workspace.editorFocus.isActive(secondaryEditor))
        secondaryEditor.setSelectedRange(NSRange(location: 10, length: 0))
        secondaryEditor.insertText("\nvar b = 2;", replacementRange: secondaryEditor.selectedRange())
        await settle()

        let afterSecondary = "var a = 1;\nvar b = 2;"
        let caret = NSRange(location: 21, length: 0)
        #expect(session.text == afterSecondary)
        #expect(mainEditor.string == afterSecondary)
        #expect(session.selectedRange == caret)
        // The main window follows the shared caret, in its editor and in its burned-in frame.
        #expect(mainEditor.selectedRange() == caret)
        let mainSnapshot = try #require(workspace.mainWindowOverlay.state.current())
        #expect(mainSnapshot.attributedText.string == afterSecondary)
        #expect(mainSnapshot.caretRange == caret)

        // Switch to the main window: typing continues at the shared caret.
        main.window.makeFirstResponder(mainEditor)
        #expect(workspace.editorFocus.isActive(mainEditor))
        #expect(!workspace.editorFocus.isActive(secondaryEditor))
        mainEditor.insertText("!", replacementRange: mainEditor.selectedRange())
        await settle()

        #expect(session.text == afterSecondary + "!")
        #expect(secondaryEditor.string == session.text)
        #expect(secondaryEditor.selectedRange() == NSRange(location: 22, length: 0))
        let secondarySnapshot = try #require(workspace.secondaryWindowOverlay.state.current())
        #expect(secondarySnapshot.caretRange == NSRange(location: 22, length: 0))
    }

    @Test func undoInOneWindowRevertsAnEditMadeInTheOther() async throws {
        let workspace = LiveCodeWorkspace()
        let session = workspace.javascript
        session.text = "var a = 1;"
        let main = makeWindow(workspace, session, role: .main)
        let secondary = makeWindow(workspace, session, role: .secondary)
        defer { main.window.close(); secondary.window.close() }
        await settle()
        let mainEditor = try #require(main.editor)
        let secondaryEditor = try #require(secondary.editor)

        main.window.makeFirstResponder(mainEditor)
        mainEditor.setSelectedRange(NSRange(location: 0, length: 0))
        mainEditor.insertText("// x\n", replacementRange: mainEditor.selectedRange())
        await settle()
        #expect(session.text == "// x\nvar a = 1;")

        // Undo from the secondary window: one history for the buffer.
        secondary.window.makeFirstResponder(secondaryEditor)
        #expect(mainEditor.undoManager === session.undoManager)
        #expect(secondaryEditor.undoManager === session.undoManager)
        #expect(session.undoManager.canUndo)
        secondaryEditor.undoManager?.undo()
        await settle()

        #expect(session.text == "var a = 1;")
        #expect(mainEditor.string == "var a = 1;")
        // Both windows agree on where the caret ended up.
        #expect(secondaryEditor.selectedRange() == session.selectedRange)
        #expect(mainEditor.selectedRange() == session.selectedRange)

        secondaryEditor.undoManager?.redo()
        await settle()
        #expect(session.text == "// x\nvar a = 1;")
    }

    @Test func externalChangesReplaceTheBufferAndClearTheUndoHistory() async throws {
        let workspace = LiveCodeWorkspace()
        let session = workspace.javascript
        session.text = "var a = 1;"
        let main = makeWindow(workspace, session, role: .main)
        let secondary = makeWindow(workspace, session, role: .secondary)
        defer { main.window.close(); secondary.window.close() }
        await settle()
        let mainEditor = try #require(main.editor)
        let secondaryEditor = try #require(secondary.editor)

        main.window.makeFirstResponder(mainEditor)
        mainEditor.setSelectedRange(NSRange(location: 10, length: 0))
        mainEditor.insertText(" // edited", replacementRange: mainEditor.selectedRange())
        await settle()
        #expect(session.undoManager.canUndo)

        // e.g. the file reloaded from disk.
        session.startScratch("var reloaded = 2;")
        await settle()
        #expect(!session.undoManager.canUndo)
        #expect(mainEditor.string == "var reloaded = 2;")
        #expect(secondaryEditor.string == "var reloaded = 2;")
        // The caret keeps its place (clamped to the new text) in both windows.
        #expect(session.selectedRange == NSRange(location: 17, length: 0))
        #expect(mainEditor.selectedRange() == session.selectedRange)
        #expect(secondaryEditor.selectedRange() == session.selectedRange)
    }

    @Test func parameterSearchOpensAndInsertsInTheActiveWindowOnly() async throws {
        let workspace = LiveCodeWorkspace()
        let session = workspace.javascript
        session.text = "var cube = new Cube();\ncube.set("
        session.parameterSearch.catalogProvider = { ScriptParameterCatalog.parameters(for: .cube) }
        let main = makeWindow(workspace, session, role: .main, output: .screen)
        let secondary = makeWindow(workspace, session, role: .secondary, output: .screen)
        defer { main.window.close(); secondary.window.close() }
        await settle()
        let mainEditor = try #require(main.editor)
        let secondaryEditor = try #require(secondary.editor)

        secondary.window.makeFirstResponder(secondaryEditor)
        secondaryEditor.setSelectedRange(NSRange(location: (session.text as NSString).length, length: 0))
        LiveCodeActions.toggleParameterSearch(session: session, renderConfigs: RenderConfigurations())
        await settle()

        #expect(session.parameterSearch.presentingWindow == .secondary)
        #expect(find(NSTextField.self, in: main.window.contentView) == nil)
        #expect(find(NSTextField.self, in: secondary.window.contentView) != nil)
        let fieldEditor = try #require(secondary.window.firstResponder as? NSTextView)
        fieldEditor.insertText("out spr x", replacementRange: NSRange(location: NSNotFound, length: 0))
        fieldEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await settle()

        // Written once (both editors listen for the insertion), at the shared caret.
        let expected = "var cube = new Cube();\ncube.set(\"Outer Loop Cubes spread x\""
        #expect(session.text == expected)
        #expect(mainEditor.string == expected)
        #expect(secondary.window.firstResponder === secondaryEditor)
    }

    @Test func focusEditorGoesToTheWindowUsedLast() async throws {
        let workspace = LiveCodeWorkspace()
        let session = workspace.javascript
        session.text = "var a = 1;"
        let main = makeWindow(workspace, session, role: .main)
        let secondary = makeWindow(workspace, session, role: .secondary)
        defer { main.window.close(); secondary.window.close() }
        await settle()
        let mainEditor = try #require(main.editor)
        let secondaryEditor = try #require(secondary.editor)

        secondary.window.makeFirstResponder(secondaryEditor)
        secondary.window.makeFirstResponder(nil)
        #expect(workspace.editorFocus.target(for: session) === secondaryEditor)
        NotificationCenter.default.post(name: .liveCodeFocusEditor, object: nil)
        await settle()
        #expect(secondary.window.firstResponder === secondaryEditor)
        #expect(main.window.firstResponder !== mainEditor)

        // A read-only window is never the target.
        secondary.model.isEditable = false
        await settle()
        #expect(!secondaryEditor.isEditable)
        #expect(workspace.editorFocus.activeTextView == nil)
        #expect(secondary.window.firstResponder !== secondaryEditor)
        #expect(workspace.editorFocus.target(for: session) === mainEditor)
    }

    @Test func scrollingEitherWindowScrollsTheOtherToTheSameTopLine() async throws {
        let workspace = LiveCodeWorkspace()
        let session = workspace.javascript
        session.text = (1...200).map { "var line\($0) = \($0);" }.joined(separator: "\n")
        // Different sizes: the windows show a different number of lines.
        let main = makeWindow(workspace, session, role: .main, size: CGSize(width: 900, height: 600))
        let secondary = makeWindow(workspace, session, role: .secondary, size: CGSize(width: 1200, height: 400))
        defer { main.window.close(); secondary.window.close() }
        await settle()
        let mainEditor = try #require(main.editor)
        let secondaryEditor = try #require(secondary.editor)
        let mainScroll = try #require(main.scrollView)
        let secondaryScroll = try #require(secondary.scrollView)

        #expect(mainEditor.frame.origin == .zero && secondaryEditor.frame.origin == .zero)

        // The active editor scrolls: the other window follows.
        main.window.makeFirstResponder(mainEditor)
        mainScroll.contentView.scroll(to: NSPoint(x: 0, y: 1000))
        mainScroll.reflectScrolledClipView(mainScroll.contentView)
        await settle()
        #expect(topLine(mainEditor, mainScroll) > 1)
        #expect(topLine(secondaryEditor, secondaryScroll) == topLine(mainEditor, mainScroll))
        #expect(abs(secondaryScroll.contentView.bounds.minY - mainScroll.contentView.bounds.minY) < 1)
        // The caret did not move.
        #expect(session.selectedRange == NSRange(location: 0, length: 0))

        // The performer scrolls the other window (trackpad / wheel): the active one follows.
        secondaryScroll.onUserScroll?()
        secondaryScroll.contentView.scroll(to: NSPoint(x: 0, y: 2000))
        secondaryScroll.reflectScrolledClipView(secondaryScroll.contentView)
        await settle()
        #expect(topLine(mainEditor, mainScroll) == topLine(secondaryEditor, secondaryScroll))

        // The burned-in frames show the same scroll position.
        let mainSnapshot = try #require(workspace.mainWindowOverlay.state.current())
        let secondarySnapshot = try #require(workspace.secondaryWindowOverlay.state.current())
        #expect(abs(mainSnapshot.scrollOffsetY - secondarySnapshot.scrollOffsetY) < 1)
    }

    @Test func removingAnEditorDetachesItFromTheSharedBuffer() async throws {
        let workspace = LiveCodeWorkspace()
        let session = workspace.javascript
        session.text = "var a = 1;"
        let main = makeWindow(workspace, session, role: .main)
        let secondary = makeWindow(workspace, session, role: .secondary)
        defer { main.window.close(); secondary.window.close() }
        await settle()
        let mainEditor = try #require(main.editor)
        let removed = try #require(secondary.editor)
        secondary.window.makeFirstResponder(removed)
        #expect(session.textStorage.layoutManagers.count == 2)

        secondary.model.isShown = false
        await settle()
        #expect(session.textStorage.layoutManagers.count == 1)
        #expect(removed.textStorage !== session.textStorage)
        #expect(workspace.editorFocus.activeTextView == nil)
        #expect(workspace.editorFocus.target(for: session) === mainEditor)

        // The remaining editor keeps working.
        session.startScratch("var b = 2;")
        await settle()
        #expect(mainEditor.string == "var b = 2;")
        #expect(removed.string != "var b = 2;")
    }
}

private func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
    guard let view else { return nil }
    if let match = view as? T { return match }
    for subview in view.subviews {
        if let match = find(type, in: subview) { return match }
    }
    return nil
}
