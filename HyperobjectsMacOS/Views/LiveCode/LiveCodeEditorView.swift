//
//  LiveCodeEditorView.swift
//  HyperobjectsMacOS
//
//  One render window's view of a live-code buffer. Both windows attach their text view to the
//  session's shared NSTextStorage, so typing, undo and the caret are the same in either window
//  while each lays the code out at its own size. Whichever editor took the keyboard focus last
//  is active: its selection is the shared caret and its scrolling is followed by the other.
//

import SwiftUI
import AppKit
import Combine

extension Notification.Name {
    /// Focuses the active editor (or the editor in the window used last).
    static let liveCodeFocusEditor = Notification.Name("liveCodeFocusEditor")
    /// Posted by the parameter search. `object` is the session's
    /// `LiveCodeParameterSearchModel`, so only that session's editors react, and of those only
    /// the active one inserts; the `LiveCodeParameterInsertion` is in `userInfo` under
    /// `LiveCodeParameterInsertion.userInfoKey`.
    static let liveCodeInsertParameter = Notification.Name("liveCodeInsertParameter")
}

/// A parameter picked in the search panel, to be written at the editor's caret.
struct LiveCodeParameterInsertion {
    static let userInfoKey = "insertion"

    let match: ScriptParameterMatch
    /// Also write the default value: `"Width": 0.5`.
    let withDefault: Bool
}

/// NSTextView subclass: tab inserts spaces. Cmd+Return / Cmd+S are menu key equivalents
/// (LiveCodeCommands), so they work regardless of which view has focus.
final class LiveCodeTextView: NSTextView {
    /// Set by the coordinator: this editor took the keyboard focus.
    var onBecomeFirstResponder: (() -> Void)?
    /// The text storage this view moves to when it leaves the session's shared buffer, kept
    /// here so its layout manager and container stay valid until the view is gone.
    var privateStorage: NSTextStorage?

    override func insertTab(_ sender: Any?) {
        insertText("    ", replacementRange: selectedRange())
    }

    override var acceptsFirstResponder: Bool { isEditable }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onBecomeFirstResponder?() }
        return accepted
    }

    /// Cmd+/ (sent through the responder chain by LiveCodeCommands, so it only acts on the
    /// focused editor). Goes through shouldChangeText/didChangeText so it is undoable and
    /// updates the session like normal typing.
    @objc func toggleLineComment(_ sender: Any?) {
        guard isEditable,
              let edit = LiveCodeCommenting.toggle(text: string, selection: selectedRange()),
              shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
        textStorage?.replaceCharacters(in: edit.range, with: edit.replacement)
        didChangeText()
        undoManager?.setActionName("Toggle Comment")
        setSelectedRange(edit.selection)
    }

    /// Writes a script parameter name at the caret (parameter search). Inside a string literal
    /// that is still open, the name replaces what was typed of it so far and gets no quotes.
    /// One undoable edit, and it updates the session like normal typing.
    func insertParameter(_ insertion: LiveCodeParameterInsertion) {
        guard isEditable else { return }
        let ns = string as NSString
        let selection = selectedRange()
        guard selection.location != NSNotFound, NSMaxRange(selection) <= ns.length else { return }
        let lineStart = ns.lineRange(for: NSRange(location: selection.location, length: 0)).location
        let linePrefix = ns.substring(with: NSRange(location: lineStart, length: selection.location - lineStart))

        var range = selection
        var insideString = false
        if let contentStart = LiveCodeParameterSnippet.openStringContentStart(in: linePrefix) {
            insideString = true
            let start = lineStart + contentStart
            range = NSRange(location: start, length: NSMaxRange(selection) - start)
        }
        let snippet = LiveCodeParameterSnippet.text(for: insertion.match, withDefault: insertion.withDefault, insideString: insideString)

        guard shouldChangeText(in: range, replacementString: snippet) else { return }
        textStorage?.replaceCharacters(in: range, with: snippet)
        didChangeText()
        undoManager?.setActionName("Insert Parameter")
        setSelectedRange(NSRange(location: range.location + (snippet as NSString).length, length: 0))
    }
}

/// Reports the scrolls the performer makes (wheel, trackpad), as opposed to the editor
/// scrolling itself (caret follow, scroll sync).
final class LiveCodeScrollView: NSScrollView {
    var onUserScroll: (() -> Void)?

    override func scrollWheel(with event: NSEvent) {
        onUserScroll?()
        super.scrollWheel(with: event)
    }
}

struct LiveCodeEditorView: NSViewRepresentable {
    @ObservedObject var session: LiveCodeSession
    /// Observed so the editors switch between their real caret and the shared-caret marker
    /// when another editor becomes active.
    @ObservedObject var editorFocus: LiveCodeEditorFocus
    /// The render window this editor is in.
    let window: CodeOverlayRole
    /// Read-only: shows the shared caret and follows the scrolling, takes no input.
    let isEditable: Bool
    /// Burned-in mode: the Metal rasterizer draws the code; this view stays as an invisible
    /// input surface (typing, selection, undo, IME keep working).
    var isInvisibleInputSurface: Bool = false
    var features = LiveCodeOverlayFeatures()
    /// Burned-in mode: where this window's snapshot goes (laid out at this window's size).
    var windowOverlay: LiveCodeWindowOverlay? = nil

    init(session: LiveCodeSession, window: CodeOverlayRole, isEditable: Bool,
         isInvisibleInputSurface: Bool = false, features: LiveCodeOverlayFeatures = LiveCodeOverlayFeatures(),
         windowOverlay: LiveCodeWindowOverlay? = nil) {
        _session = ObservedObject(wrappedValue: session)
        _editorFocus = ObservedObject(wrappedValue: session.editorFocus)
        self.window = window
        self.isEditable = isEditable
        self.isInvisibleInputSurface = isInvisibleInputSurface
        self.features = features
        self.windowOverlay = windowOverlay
    }

    func makeCoordinator() -> Coordinator { Coordinator(session: session) }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        coordinator.parent = self

        let scrollView = LiveCodeScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder

        // TextKit 1 on purpose: the shared buffer (one text storage, a layout manager per
        // window), the line-number ruler and the Metal rasterizer all rely on NSLayoutManager.
        let textView = LiveCodeTextView(usingTextLayoutManager: false)
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isEditable = isEditable
        textView.isSelectable = isEditable
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.insertionPointColor = .white
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.selectedTextAttributes = [.backgroundColor: NSColor.systemBlue.withAlphaComponent(0.5)]

        textView.delegate = coordinator
        scrollView.documentView = textView
        // Edit the session's buffer: this view's layout manager moves from the storage the
        // text view made for itself onto the shared one (which the session highlights). After
        // the view is in the (flipped) clip view: a text view that grows to fit text without a
        // flipped superview keeps its bottom edge and ends up with a negative origin.
        textView.layoutManager?.replaceTextStorage(session.textStorage)

        let ruler = LiveCodeLineNumberRuler(textView: textView, scrollView: scrollView)
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = features.lineNumbers

        coordinator.textView = textView
        coordinator.scrollView = scrollView
        coordinator.ruler = ruler
        coordinator.attach()
        textView.setSelectedRange(coordinator.clampedSharedSelection())
        windowOverlay?.geometryDidChange = { [weak coordinator] in coordinator?.publishSnapshotIfNeeded() }
        // The first publish (end of updateNSView) comes before the view is in its window and
        // has nothing to measure; publish again once it is, so a window that has just opened
        // shows the code without waiting for an edit.
        DispatchQueue.main.async { [weak coordinator] in coordinator?.publishSnapshotIfNeeded() }

        coordinator.applyStyle(session.style)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        c.isUpdatingFromSwiftUI = true
        defer { c.isUpdatingFromSwiftUI = false }

        c.applyStyle(session.style)
        c.applyEditability(isEditable)

        if scrollView.rulersVisible != features.lineNumbers {
            scrollView.rulersVisible = features.lineNumbers
        }
        c.ruler?.errorLine = session.errorLine

        if c.isActive {
            c.removeCaretMarker()
            c.adoptSharedSelectionIfNeeded()
        } else {
            c.followSharedSelection()
        }
        c.showErrorLine(session.errorLine)
        c.runFlashIfNeeded(session.flash)

        let alpha: CGFloat = isInvisibleInputSurface ? 0 : 1
        if scrollView.alphaValue != alpha { scrollView.alphaValue = alpha }

        c.publishSnapshotIfNeeded()
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, NSTextViewDelegate {
        let session: LiveCodeSession
        var parent: LiveCodeEditorView?
        weak var textView: LiveCodeTextView?
        weak var scrollView: NSScrollView?
        weak var ruler: LiveCodeLineNumberRuler?

        var isUpdatingFromSwiftUI = false
        private var appliedStyle: LiveCodeOverlayStyle?
        private var appliedErrorLine: Int?
        private var errorNeedsRefresh = true
        /// Where the shared-caret marker is drawn (inactive editors only); nil: not drawn.
        private var caretMarker: NSRange?
        private var caretMarkerNeedsRefresh = false
        /// Set while scrolling to another editor's anchor, so that scroll is not published back.
        private var isApplyingScrollAnchor = false
        private var lastFlashID: UUID?
        private var flashTimer: Timer?
        private var flashTint: NSColor?
        private var observers: [NSObjectProtocol] = []
        private var subscriptions: Set<AnyCancellable> = []

        init(session: LiveCodeSession) {
            self.session = session
        }

        /// This editor's selection is the shared caret.
        var isActive: Bool { textView.map { session.editorFocus.isActive($0) } ?? false }

        func clampedSharedSelection() -> NSRange {
            let length = session.textStorage.length
            let range = session.selectedRange
            let location = min(max(range.location == NSNotFound ? 0 : range.location, 0), length)
            return NSRange(location: location, length: min(range.length, length - location))
        }

        // MARK: Attach / detach

        func attach() {
            guard let textView, let scrollView, let parent else { return }
            session.editorFocus.register(textView, window: parent.window, session: session)
            textView.onBecomeFirstResponder = { [weak self] in self?.activate() }
            (scrollView as? LiveCodeScrollView)?.onUserScroll = { [weak self] in
                guard let self else { return }
                self.session.scrollLeader = self
            }

            let center = NotificationCenter.default

            observers.append(center.addObserver(forName: .liveCodeFocusEditor, object: nil, queue: .main) { [weak self] _ in
                guard let self, let tv = self.textView, self.session.editorFocus.target(for: self.session) === tv else { return }
                tv.window?.makeKeyAndOrderFront(nil)
                tv.window?.makeFirstResponder(tv)
            })

            observers.append(center.addObserver(forName: .liveCodeInsertParameter, object: session.parameterSearch, queue: .main) { [weak self] note in
                guard let self, let tv = self.textView, self.session.editorFocus.target(for: self.session) === tv,
                      let insertion = note.userInfo?[LiveCodeParameterInsertion.userInfoKey] as? LiveCodeParameterInsertion else { return }
                tv.window?.makeFirstResponder(tv)
                tv.insertParameter(insertion)
            })

            // Switching windows (title bar, Cmd+`) keeps each window's first responder: the
            // editor becomes active again when its window becomes key.
            observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let tv = self.textView, let window = tv.window,
                      note.object as? NSWindow === window, window.firstResponder === tv else { return }
                self.activate()
            })

            // An edit from either window: refresh the markers drawn over the text.
            observers.append(center.addObserver(forName: NSTextStorage.didProcessEditingNotification,
                                                object: session.textStorage, queue: .main) { [weak self] _ in
                self?.errorNeedsRefresh = true
                self?.caretMarkerNeedsRefresh = true
            })

            // Scrolling and resizing move the text inside the overlay: republish for Metal.
            scrollView.contentView.postsBoundsChangedNotifications = true
            observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification,
                                                object: scrollView.contentView, queue: .main) { [weak self] _ in
                self?.publishSnapshotIfNeeded()
                self?.publishScrollAnchorIfLeading()
            })
            scrollView.postsFrameChangedNotifications = true
            observers.append(center.addObserver(forName: NSView.frameDidChangeNotification,
                                                object: scrollView, queue: .main) { [weak self] _ in
                self?.publishSnapshotIfNeeded()
            })

            // Console / readout changes only matter to the burned-in snapshot.
            session.info.objectWillChange.sink { [weak self] _ in
                // objectWillChange fires before the value changes; read it on the next turn.
                DispatchQueue.main.async { self?.publishSnapshotIfNeeded() }
            }
            .store(in: &subscriptions)

            session.scrollAnchors.sink { [weak self] anchor in self?.applyScrollAnchor(anchor) }
                .store(in: &subscriptions)
        }

        func detach() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            subscriptions.removeAll()
            flashTimer?.invalidate()
            guard let tv = textView else { return }
            session.editorFocus.unregister(tv)
            if session.scrollLeader === self { session.scrollLeader = nil }
            tv.onBecomeFirstResponder = nil
            // Leave the shared buffer (so its edits no longer lay out this view) for a private
            // storage the view keeps, so its text system stays valid while AppKit tears it down.
            // Not replaceTextStorage: that would move the other window's layout manager too.
            if let layoutManager = tv.layoutManager, layoutManager.textStorage === session.textStorage {
                let own = NSTextStorage()
                tv.privateStorage = own
                session.textStorage.removeLayoutManager(layoutManager)
                own.addLayoutManager(layoutManager)
            }
        }

        // MARK: Focus

        /// This editor took the keyboard focus: it starts at the shared caret and becomes the
        /// editor whose selection and scrolling the other window follows.
        func activate() {
            guard let tv = textView, tv.isEditable else { return }
            let range = clampedSharedSelection()
            if tv.selectedRange() != range { tv.setSelectedRange(range) }   // not active yet: not published
            removeCaretMarker()
            session.editorFocus.activate(tv)
            session.scrollLeader = self
        }

        func applyEditability(_ editable: Bool) {
            guard let tv = textView, tv.isEditable != editable else { return }
            tv.isEditable = editable
            tv.isSelectable = editable
            guard !editable else { return }
            session.editorFocus.deactivate(tv)
            if session.scrollLeader === self { session.scrollLeader = nil }
            if tv.window?.firstResponder === tv { tv.window?.makeFirstResponder(nil) }
        }

        // MARK: Text and selection

        /// One undo history for the buffer, whichever window an edit is made in.
        func undoManager(for view: NSTextView) -> UndoManager? { session.undoManager }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            if session.text != tv.string { session.text = tv.string }
            publishSnapshotIfNeeded()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = textView, tv.isEditable else { return }
            // The active editor owns the shared caret. TextKit also moves the other editors'
            // selections when text is edited elsewhere; those are not the performer's. Undo and
            // redo are carried out by the editor that made the edit, which may be the other
            // window's: its selection then places the caret.
            let undoing = session.undoManager.isUndoing || session.undoManager.isRedoing
            guard isActive || undoing else { return }
            if isActive { session.scrollLeader = self }
            let range = tv.selectedRange()
            if isUpdatingFromSwiftUI {
                // Don't publish from inside a SwiftUI view update.
                DispatchQueue.main.async { [weak self] in
                    if self?.session.selectedRange != range { self?.session.selectedRange = range }
                }
            } else if session.selectedRange != range {
                session.selectedRange = range
            }
            publishSnapshotIfNeeded()
        }

        /// The active editor takes the shared caret when something else moved it (a reload, an
        /// undo carried out by the other window's editor).
        func adoptSharedSelectionIfNeeded() {
            guard let tv = textView else { return }
            let range = clampedSharedSelection()
            guard tv.selectedRange() != range else { return }
            tv.setSelectedRange(range)
            tv.scrollRangeToVisible(range)
        }

        /// An editor that is not active shows the shared caret and keeps it in view. An editable
        /// one also moves its own selection there, so typing in it after switching windows
        /// continues where the performer was.
        func followSharedSelection() {
            guard let tv = textView else { return }
            let range = clampedSharedSelection()
            if tv.isEditable, tv.selectedRange() != range { tv.setSelectedRange(range) }
            showCaretMarker(at: range)
        }

        // MARK: Style

        /// The session styles the shared buffer; this view only needs the attributes for new
        /// text and its ruler.
        func applyStyle(_ style: LiveCodeOverlayStyle) {
            guard style != appliedStyle, let tv = textView else { return }
            appliedStyle = style
            tv.typingAttributes = session.highlighter.baseAttributes
            ruler?.font = LiveCodePanelMetrics.font(size: style.fontSize * 0.75)
            ruler?.backdrop = NSColor.black.withAlphaComponent(style.lineBackdropOpacity)
            ruler?.textOpacity = style.textOpacity
        }

        // MARK: Markers (temporary attributes: per window, no undo entries, no re-highlight)

        func showErrorLine(_ line: Int?) {
            guard errorNeedsRefresh || line != appliedErrorLine,
                  let tv = textView, let lm = tv.layoutManager else { return }
            appliedErrorLine = line
            errorNeedsRefresh = false
            let full = NSRange(location: 0, length: (tv.string as NSString).length)
            lm.removeTemporaryAttribute(.underlineStyle, forCharacterRange: full)
            lm.removeTemporaryAttribute(.underlineColor, forCharacterRange: full)
            guard let line, let range = Self.characterRange(ofLine: line, in: tv.string) else { return }
            lm.addTemporaryAttributes([
                .underlineStyle: NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue,
                .underlineColor: NSColor.systemRed
            ], forCharacterRange: range)
        }

        /// The shared caret in an editor that is not active (which draws no caret of its own).
        func showCaretMarker(at range: NSRange) {
            guard caretMarkerNeedsRefresh || range != caretMarker,
                  let tv = textView, let lm = tv.layoutManager else { return }
            caretMarker = range
            caretMarkerNeedsRefresh = false
            let length = (tv.string as NSString).length
            lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
            guard length > 0 else { return }
            let caret = range.length > 0
                ? NSIntersectionRange(range, NSRange(location: 0, length: length))
                : NSRange(location: min(range.location, length - 1), length: 1)
            lm.addTemporaryAttribute(.backgroundColor, value: NSColor.white.withAlphaComponent(0.55), forCharacterRange: caret)
            tv.scrollRangeToVisible(caret)
        }

        /// The active editor draws its own caret.
        func removeCaretMarker() {
            guard caretMarker != nil, let tv = textView, let lm = tv.layoutManager else { return }
            caretMarker = nil
            lm.removeTemporaryAttribute(.backgroundColor,
                                        forCharacterRange: NSRange(location: 0, length: (tv.string as NSString).length))
        }

        func runFlashIfNeeded(_ flash: LiveCodeEvalFlash?) {
            guard let flash, flash.id != lastFlashID, let tv = textView, let lm = tv.layoutManager else { return }
            lastFlashID = flash.id
            let base = flash.succeeded ? NSColor.systemGreen : NSColor.systemRed
            var strength: CGFloat = 0.6
            flashTimer?.invalidate()
            flashTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self, weak tv] timer in
                guard let self, let tv else { timer.invalidate(); return }
                let full = NSRange(location: 0, length: (tv.string as NSString).length)
                strength -= 0.05
                if strength <= 0 {
                    lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
                    self.flashTint = nil
                    timer.invalidate()
                } else {
                    // Tint the glyphs; the per-line backdrop keeps them readable.
                    let tint = base.blended(withFraction: 1 - strength, of: .white) ?? base
                    lm.addTemporaryAttribute(.foregroundColor,
                                             value: self.session.highlighter.textColor(tint),
                                             forCharacterRange: full)
                    self.flashTint = base.withAlphaComponent(strength * 0.6)
                }
                self.publishSnapshotIfNeeded()
            }
        }

        static func characterRange(ofLine line: Int, in text: String) -> NSRange? {
            let ns = text as NSString
            var current = 1
            var found: NSRange?
            ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length),
                                   options: [.byLines, .substringNotRequired]) { _, range, _, stop in
                if current == line { found = range; stop.pointee = true }
                current += 1
            }
            return found
        }

        // MARK: Scroll sync

        /// The top of this editor's visible text, when it is the editor the others follow.
        private func publishScrollAnchorIfLeading() {
            guard session.scrollLeader === self, !isApplyingScrollAnchor, let anchor = currentScrollAnchor() else { return }
            session.publishScrollAnchor(anchor)
        }

        private func currentScrollAnchor() -> LiveCodeScrollAnchor? {
            guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer,
                  let sv = scrollView, session.textStorage.length > 0 else { return nil }
            // Visible top in text container coordinates (negative inside the top inset). The
            // clip view is flipped, like the text view.
            let top = sv.contentView.bounds.minY - tv.frame.minY - tv.textContainerOrigin.y
            guard lm.textStorage === session.textStorage else { return nil }
            let glyph = lm.glyphIndex(for: NSPoint(x: 0, y: max(top, 0)), in: tc)
            let fragment = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            return LiveCodeScrollAnchor(characterIndex: lm.characterIndexForGlyph(at: glyph),
                                        offset: top - fragment.minY,
                                        source: ObjectIdentifier(self))
        }

        /// Scrolls so the line fragment holding the anchor's character is where it is in the
        /// editor that scrolled. The windows wrap at different widths, so the same character
        /// can sit in a differently numbered fragment; it still lines up the same code.
        private func applyScrollAnchor(_ anchor: LiveCodeScrollAnchor) {
            guard anchor.source != ObjectIdentifier(self), session.scrollLeader !== self,
                  let tv = textView, let lm = tv.layoutManager, lm.textStorage === session.textStorage,
                  let sv = scrollView else { return }
            let length = session.textStorage.length
            guard length > 0 else { return }
            let glyph = lm.glyphIndexForCharacter(at: min(anchor.characterIndex, length - 1))
            let fragment = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let clip = sv.contentView
            let wanted = NSRect(x: clip.bounds.minX,
                                y: tv.frame.minY + tv.textContainerOrigin.y + fragment.minY + anchor.offset,
                                width: clip.bounds.width, height: clip.bounds.height)
            let y = clip.constrainBoundsRect(wanted).minY   // within the document
            guard abs(clip.bounds.minY - y) > 0.5 else { return }
            isApplyingScrollAnchor = true
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
            sv.reflectScrolledClipView(clip)
            isApplyingScrollAnchor = false
        }

        // MARK: Burned-in snapshot

        /// Each window publishes its own layout, with the shared caret and its own scroll
        /// position.
        func publishSnapshotIfNeeded() {
            guard let parent, parent.isInvisibleInputSurface, let windowOverlay = parent.windowOverlay,
                  let tv = textView, let storage = tv.textStorage, let sv = scrollView,
                  let geometry = windowOverlay.geometry,
                  let textRect = visibleTextRectInRenderView(geometry: geometry) else { return }
            let text = storage.copy() as? NSAttributedString ?? NSAttributedString()
            let style = session.style
            let features = parent.features
            let snapshotFields = (
                caret: isActive ? tv.selectedRange() : session.selectedRange,
                inset: tv.textContainerInset,
                containerWidth: tv.textContainer?.size.width ?? textRect.width,
                padding: tv.textContainer?.lineFragmentPadding ?? 5,
                scrollY: sv.contentView.bounds.origin.y,
                gutter: sv.rulersVisible ? (sv.verticalRulerView?.ruleThickness ?? 0) : 0
            )
            let errorMessage = session.errorMessage
            let errorLine = session.errorLine
            let console = features.console ? session.info.consoleTail : []
            let readout = features.inputReadout ? session.info.inputReadout : []
            let tint = flashTint
            windowOverlay.state.publish { version in
                LiveCodeOverlaySnapshot(
                    version: version,
                    attributedText: text,
                    caretRange: snapshotFields.caret,
                    errorLine: errorLine,
                    errorMessage: errorMessage,
                    viewSize: geometry.viewSize,
                    textRect: textRect,
                    textInset: snapshotFields.inset,
                    containerWidth: snapshotFields.containerWidth,
                    lineFragmentPadding: snapshotFields.padding,
                    scrollOffsetY: snapshotFields.scrollY,
                    fontSize: style.fontSize,
                    backdropOpacity: style.lineBackdropOpacity,
                    textOpacity: style.textOpacity,
                    flashTint: tint,
                    gutterWidth: snapshotFields.gutter,
                    consoleTail: console,
                    inputReadout: readout
                )
            }
        }

        /// The scroll view's visible text area (clip view, excluding the ruler) in the
        /// RenderView's point space with a top-left origin.
        private func visibleTextRectInRenderView(geometry: LiveCodeOverlayGeometry) -> CGRect? {
            guard let sv = scrollView, let content = sv.window?.contentView,
                  geometry.viewSize.width > 0 else { return nil }
            let clip = sv.contentView
            var rect = clip.convert(clip.bounds, to: content)
            if !content.isFlipped {
                rect.origin.y = content.bounds.height - rect.maxY
            }
            rect.origin.x -= geometry.origin.x
            rect.origin.y -= geometry.origin.y
            return rect
        }
    }
}
