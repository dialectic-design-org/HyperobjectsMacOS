//
//  LiveCodeWindowOverlayTests.swift
//  HyperobjectsMacOSTests
//
//  Burned-in code per render window: the main window and the secondary window each lay out
//  the code at their own size and publish their own snapshot, so resizing one window never
//  rescales the code in the other.
//

import Testing
import Foundation
import AppKit
import SwiftUI
@testable import HyperobjectsMacOS

@MainActor
@Suite(.serialized)
struct LiveCodeWindowOverlayTests {

    private func makeWindow(_ session: LiveCodeSession, role: CodeOverlayRole, editable: Bool = true, size: CGSize,
                            overlay: LiveCodeWindowOverlay?) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LiveCodeOverlay(
            session: session, role: role, isEditable: editable, output: .burnedIn, features: LiveCodeOverlayFeatures(),
            windowOverlay: overlay))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    /// Lets SwiftUI and the main queue catch up.
    private func settle() async {
        for _ in 0..<8 {
            try? await Task.sleep(for: .milliseconds(25))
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

    /// Width of the code panel for the default placement (left, 55% of the inner width).
    private func panelWidth(in size: CGSize, style: LiveCodeOverlayStyle) -> CGFloat {
        style.placement.rect(in: size, fraction: style.sizeFraction).width
    }

    @Test func eachRenderWindowHasItsOwnBurnedInOverlay() {
        let workspace = LiveCodeWorkspace()
        let main = workspace.windowOverlay(for: .main)
        let secondary = workspace.windowOverlay(for: .secondary)
        #expect(main === workspace.mainWindowOverlay)
        #expect(secondary === workspace.secondaryWindowOverlay)
        #expect(main !== secondary)
        #expect(workspace.windowOverlay(for: .none) == nil)

        let snapshot = { (version: UInt64) in
            LiveCodeOverlaySnapshot(version: version, attributedText: NSAttributedString(string: "x"),
                                    caretRange: nil, errorLine: nil, errorMessage: nil,
                                    viewSize: CGSize(width: 10, height: 10), textRect: .zero,
                                    textInset: .zero, containerWidth: 10, lineFragmentPadding: 5,
                                    scrollOffsetY: 0, fontSize: 12, backdropOpacity: 0, textOpacity: 1,
                                    flashTint: nil, gutterWidth: 0, consoleTail: [], inputReadout: [])
        }
        workspace.mainWindowOverlay.state.publish(snapshot)
        workspace.secondaryWindowOverlay.state.publish(snapshot)
        workspace.clearBurnedInOverlays()
        #expect(workspace.mainWindowOverlay.state.current() == nil)
        #expect(workspace.secondaryWindowOverlay.state.current() == nil)
    }

    @Test func eachWindowPublishesTheCodeLaidOutAtItsOwnSize() async throws {
        let workspace = LiveCodeWorkspace()
        let session = workspace.javascript
        session.text = (1...40).map { "var value\($0) = Math.sin(inputState.time * \($0)) * 0.5 + 0.5;" }
            .joined(separator: "\n")

        let mainSize = CGSize(width: 900, height: 600)
        let secondarySize = CGSize(width: 1400, height: 500)
        let mainWindow = makeWindow(session, role: .main, size: mainSize, overlay: workspace.mainWindowOverlay)
        let secondaryWindow = makeWindow(session, role: .secondary, size: secondarySize, overlay: workspace.secondaryWindowOverlay)
        defer { mainWindow.close(); secondaryWindow.close() }
        await settle()

        let main = try #require(workspace.mainWindowOverlay.state.current())
        let secondary = try #require(workspace.secondaryWindowOverlay.state.current())
        #expect(main.viewSize == mainSize)
        #expect(secondary.viewSize == secondarySize)
        // Each window wraps the code at its own panel width.
        #expect(abs(main.textRect.width - panelWidth(in: mainSize, style: session.style)) <= 1)
        #expect(abs(secondary.textRect.width - panelWidth(in: secondarySize, style: session.style)) <= 1)
        #expect(secondary.textRect.maxY <= secondarySize.height)
        #expect(main.attributedText.string == session.text)
        #expect(secondary.attributedText.string == session.text)

        // Resizing the main window relays out the main window's code only.
        let secondaryBefore = (secondary.viewSize, secondary.textRect, secondary.containerWidth)
        let resized = CGSize(width: 700, height: 600)
        mainWindow.setContentSize(resized)
        await settle()

        let mainAfter = try #require(workspace.mainWindowOverlay.state.current())
        let secondaryAfter = try #require(workspace.secondaryWindowOverlay.state.current())
        #expect(mainAfter.viewSize == resized)
        #expect(abs(mainAfter.textRect.width - panelWidth(in: resized, style: session.style)) <= 1)
        #expect(secondaryAfter.viewSize == secondaryBefore.0)
        #expect(secondaryAfter.textRect == secondaryBefore.1)
        #expect(secondaryAfter.containerWidth == secondaryBefore.2)
    }

    @Test func aReadOnlySecondaryWindowShowsTheSharedCaretAndFollowsIt() async throws {
        let workspace = LiveCodeWorkspace()
        let session = workspace.javascript
        session.text = (1...200).map { "var line\($0) = \($0);" }.joined(separator: "\n")

        let mainWindow = makeWindow(session, role: .main, size: CGSize(width: 900, height: 600),
                                    overlay: workspace.mainWindowOverlay)
        let secondaryWindow = makeWindow(session, role: .secondary, editable: false, size: CGSize(width: 900, height: 300),
                                         overlay: workspace.secondaryWindowOverlay)
        defer { mainWindow.close(); secondaryWindow.close() }
        await settle()

        // The read-only window takes no keyboard focus.
        let readOnly = try #require(find(LiveCodeTextView.self, in: secondaryWindow.contentView))
        #expect(!readOnly.acceptsFirstResponder)

        // The performer moves the caret to the end of the script in the main window.
        let editor = try #require(find(LiveCodeTextView.self, in: mainWindow.contentView))
        let end = NSRange(location: (session.text as NSString).length, length: 0)
        mainWindow.makeFirstResponder(editor)
        editor.setSelectedRange(end)
        await settle()

        #expect(session.selectedRange == end)
        // The editors attach to a buffer that already holds the text: they still grow from the
        // top (a negative origin would offset every scroll position).
        #expect(readOnly.frame.origin == .zero)
        #expect(editor.frame.origin == .zero)
        let main = try #require(workspace.mainWindowOverlay.state.current())
        let secondary = try #require(workspace.secondaryWindowOverlay.state.current())
        #expect(main.caretRange == end)
        #expect(secondary.caretRange == end)
        // The secondary window scrolled its own layout to keep the caret in view.
        #expect(secondary.scrollOffsetY > 0)
    }

    @Test func overlaysWithoutAWindowOverlayPublishNothing() async {
        let workspace = LiveCodeWorkspace()
        workspace.javascript.text = "var a = 1;"
        let window = makeWindow(workspace.javascript, role: .main, size: CGSize(width: 600, height: 400), overlay: nil)
        defer { window.close() }
        await settle()
        #expect(workspace.mainWindowOverlay.state.current() == nil)
        #expect(workspace.secondaryWindowOverlay.state.current() == nil)
    }
}
