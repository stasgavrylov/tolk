import AppKit
import SwiftUI
import TolkCore
import UniformTypeIdentifiers

/// Text view for a pane. Selecting a word or phrase with the mouse in the translation pane asks for alternatives.
final class PaneTextView: NSTextView {
    var pane: Pane = .source
    weak var sharedUndoManager: UndoManager?
    var interactionEnabled = true
    override var undoManager: UndoManager? { sharedUndoManager ?? super.undoManager }
    override var acceptsFirstResponder: Bool { interactionEnabled && super.acceptsFirstResponder }
    /// Called after a mouse gesture (drag, double/triple click, shift-click) leaves a selection.
    var onMouseSelection: ((PaneTextView) -> Void)?
    var placeholder: String = "" { didSet { if placeholder != oldValue { needsDisplay = true } } }
    var onImageText: ((String) -> Void)? {
        didSet {
            if onImageText != nil {
                registerForDraggedTypes(Self.imageTypes + [.fileURL])
            }
        }
    }
    var onImagePasteStatus: ((String?) -> Void)?
    var onImageReadingChange: ((Bool) -> Void)?
    var onImageDragChange: ((Bool) -> Void)?
    private var imagePasteTask: Task<Void, Never>?
    private var imagePasteGeneration = 0
    private static let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff, .init("public.jpeg"), .init("public.heic")]

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes + (onImageText == nil ? [] : Self.imageTypes)
    }

    static func containsImage(on pasteboard: NSPasteboard) -> Bool {
        if pasteboard.availableType(from: imageTypes) != nil { return true }
        return imageFileURL(from: pasteboard) != nil
    }

    private static func imageFileURL(from pasteboard: NSPasteboard) -> URL? {
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                                options: [.urlReadingFileURLsOnly: true]) as? [URL] else { return nil }
        return urls.first { url in
            url.isFileURL && UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
        }
    }

    private static func imageSource(from pasteboard: NSPasteboard,
                                    preferredType: NSPasteboard.PasteboardType? = nil) -> ImageTextRecognizer.Source? {
        if let preferredType, imageTypes.contains(preferredType), let data = pasteboard.data(forType: preferredType) {
            return .data(data)
        }
        if let match = pasteboard.availableType(from: imageTypes), let data = pasteboard.data(forType: match) {
            return .data(data)
        }
        if let url = imageFileURL(from: pasteboard) {
            return .fileURL(url)
        }
        return nil
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard onImageText != nil, isEditable, interactionEnabled, Self.imageTypes.contains(type) else {
            return super.readSelection(from: pasteboard, type: type)
        }
        return acceptImage(from: pasteboard, preferredType: type, replacementRange: selectedRange())
    }

    @discardableResult
    func acceptImage(from pasteboard: NSPasteboard,
                     preferredType: NSPasteboard.PasteboardType? = nil,
                     replacementRange: NSRange? = nil) -> Bool {
        guard onImageText != nil, isEditable, interactionEnabled else { return false }
        cancelImageReading()
        guard let source = Self.imageSource(from: pasteboard, preferredType: preferredType) else {
            showImagePasteStatus("Couldn’t read the pasted image.")
            return true
        }
        let draft = string
        let range = replacementRange ?? selectedRange()
        guard NSMaxRange(range) <= (draft as NSString).length else { return true }
        imagePasteGeneration += 1
        let generation = imagePasteGeneration
        showImagePasteStatus(nil)
        onImageReadingChange?(true)
        imagePasteTask = Task { @MainActor [weak self] in
            let text = try? await ImageTextRecognizer.recognize(source)
            guard let self, self.imagePasteGeneration == generation else { return }
            imagePasteTask = nil
            onImageReadingChange?(false)
            guard !Task.isCancelled, isEditable, interactionEnabled,
                  window?.isVisible == true, string == draft else { return }
            guard let text else { showImagePasteStatus("Couldn’t read the pasted image."); return }
            guard !text.isEmpty else { showImagePasteStatus("No text found in the image."); return }
            let updated = (draft as NSString).replacingCharacters(in: range, with: text)
            onImageText?(updated)
            displayModelText(updated, appendingStream: false)
            setSelectedRange(NSRange(location: range.location + (text as NSString).length, length: 0))
        }
        return true
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if onImageText != nil, isEditable, interactionEnabled, Self.containsImage(on: sender.draggingPasteboard) {
            onImageDragChange?(true)
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if onImageText != nil, isEditable, interactionEnabled, Self.containsImage(on: sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onImageDragChange?(false)
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if onImageText != nil, isEditable, interactionEnabled, Self.containsImage(on: sender.draggingPasteboard) {
            return true
        }
        return super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onImageDragChange?(false)
        if onImageText != nil, isEditable, interactionEnabled, Self.containsImage(on: sender.draggingPasteboard) {
            let point = convert(sender.draggingLocation, from: nil)
            let insertion = min(characterIndexForInsertion(at: point), (string as NSString).length)
            return acceptImage(from: sender.draggingPasteboard,
                               replacementRange: NSRange(location: insertion, length: 0))
        }
        return super.performDragOperation(sender)
    }

    private func cancelImageReading() {
        imagePasteGeneration += 1
        imagePasteTask?.cancel()
        imagePasteTask = nil
        onImageReadingChange?(false)
    }

    override func didChangeText() {
        cancelImageReading()
        super.didChangeText()
        if onImageText != nil { showImagePasteStatus(nil) }
    }

    private func showImagePasteStatus(_ message: String?) {
        setAccessibilityHelp(message ?? placeholder)
        onImagePasteStatus?(message)
    }

    override func mouseDown(with event: NSEvent) {
        let before = selectedRange()
        super.mouseDown(with: event)
        // super runs the tracking loop until mouse-up, so this is the final selection. A plain click
        // inside an existing selection (e.g. starting a text drag) leaves it unchanged and is ignored;
        // a triple click re-fires with the wider selection.
        let after = selectedRange()
        if after.length > 0, after != before || event.clickCount > 1 { onMouseSelection?(self) }
    }

    var selectedText: String {
        let r = selectedRange()
        guard r.length > 0, NSMaxRange(r) <= (string as NSString).length else { return "" }
        return (string as NSString).substring(with: r)
    }

    func displayModelText(_ text: String, appendingStream: Bool) {
        let previous = string
        guard !previous.utf16.elementsEqual(text.utf16) else { return }
        cancelImageReading()
        let selection = selectedRange()
        if appendingStream, let storage = textStorage, storage.length > 0,
           text.utf16.starts(with: previous.utf16) {
            // Work in UTF-16: a later chunk may extend the previous grapheme.
            let suffix = (text as NSString).substring(from: storage.length)
            let selections = selectedRanges
            storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: suffix)
            selectedRanges = selections
            return
        }
        string = text
        let length = (text as NSString).length
        setSelectedRange(NSRange(location: min(selection.location, length), length: 0))
        needsDisplay = true
    }

    /// Screen-independent rect of the selection in this view's coordinates.
    func selectionRect() -> NSRect {
        guard let layoutManager, let textContainer else { return bounds }
        let glyphs = layoutManager.glyphRange(forCharacterRange: selectedRange(), actualCharacterRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        rect.origin.x += textContainerOrigin.x
        rect.origin.y += textContainerOrigin.y
        return rect.isEmpty ? NSRect(x: rect.minX, y: rect.minY, width: 1, height: max(rect.height, 16)) : rect
    }

    /// Screen-independent rect of the visible translation text for anchoring whole-translation alternatives.
    func translationAnchorRect() -> NSRect {
        guard let layoutManager, let textContainer else { return visibleRect }
        layoutManager.ensureLayout(for: textContainer)
        var rect = layoutManager.usedRect(for: textContainer)
        rect.origin.x += textContainerOrigin.x
        rect.origin.y += textContainerOrigin.y
        let visible = visibleRect
        if !visible.isEmpty {
            let clamped = rect.intersection(visible)
            if !clamped.isNull && !clamped.isEmpty {
                let maxHeight = max(visible.height * 0.45, 40)
                rect = NSRect(x: clamped.minX, y: clamped.minY,
                              width: max(clamped.width, 1), height: min(clamped.height, maxHeight))
            } else {
                rect = NSRect(x: visible.minX + textContainerOrigin.x, y: visible.minY + textContainerOrigin.y,
                              width: max(visible.width - textContainerOrigin.x * 2, 1), height: 24)
            }
        }
        return rect.isEmpty ? NSRect(x: rect.minX, y: rect.minY, width: 1, height: max(rect.height, 16)) : rect
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? .systemFont(ofSize: 20), .foregroundColor: NSColor.placeholderTextColor,
        ]
        let origin = NSPoint(x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0), y: textContainerOrigin.y)
        (placeholder as NSString).draw(at: origin, withAttributes: attrs)
    }
}

/// Tracks both pane text views so menu commands can focus or anchor popovers on them.
@MainActor
final class PaneRegistry {
    weak var source: PaneTextView?
    weak var translation: PaneTextView?

    func focusEditor() {
        guard let source, source.interactionEnabled else { return }
        source.window?.makeFirstResponder(source)
    }

    func restoreEditorFocus() {
        guard let source, source.interactionEnabled, let window = source.window,
              !(window.firstResponder is PaneTextView) else { return }
        let previous = window.firstResponder
        // Wait for the disappearing control to leave the tree; do not steal focus if it has moved elsewhere.
        Task { @MainActor [weak window, weak source] in
            await Task.yield()
            guard let window, let source, source.interactionEnabled,
                  window.firstResponder === previous || window.firstResponder === window else { return }
            window.makeFirstResponder(source)
        }
    }
}

struct PaneEditor: NSViewRepresentable {
    let pane: Pane
    let text: String
    var editable = true
    var interactionEnabled = true
    var stream: (revision: Int, isStreaming: Bool)?
    let undoManager: UndoManager
    var placeholder = ""
    var fontSize: CGFloat = 20
    var textInset = NSSize(width: 14, height: 16)
    var accessibilityLabel: String?
    var accessibilityIdentifier: String?
    let registry: PaneRegistry
    var onChange: (String) -> Void
    var onMouseSelection: ((PaneTextView) -> Void)?
    var onImageText: ((String) -> Void)?
    var onImagePasteStatus: ((String?) -> Void)?
    var onImageReadingChange: ((Bool) -> Void)?
    var onImageDragChange: ((Bool) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = PaneTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        // Replace the default text view with our subclass, keeping its configuration.
        let original = scroll.documentView as! NSTextView
        let tv = PaneTextView(frame: original.frame, textContainer: original.textContainer)
        tv.autoresizingMask = original.autoresizingMask
        tv.isVerticallyResizable = true
        tv.minSize = original.minSize
        tv.maxSize = original.maxSize
        scroll.documentView = tv
        tv.pane = pane
        tv.sharedUndoManager = undoManager
        tv.interactionEnabled = interactionEnabled
        tv.delegate = context.coordinator
        tv.font = .systemFont(ofSize: fontSize)
        tv.textContainerInset = textInset
        tv.drawsBackground = false
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.setAccessibilityIdentifier(accessibilityIdentifier ?? (pane == .source ? "sourcePane" : "translationPane"))
        tv.setAccessibilityLabel(accessibilityLabel ?? (pane == .source ? "Source text" : "Translation"))
        tv.string = text
        tv.placeholder = placeholder
        tv.isEditable = editable && interactionEnabled
        tv.isSelectable = interactionEnabled
        tv.setAccessibilityHelp(placeholder)
        tv.onMouseSelection = onMouseSelection
        tv.onImageText = onImageText
        tv.onImagePasteStatus = onImagePasteStatus
        tv.onImageReadingChange = onImageReadingChange
        tv.onImageDragChange = onImageDragChange
        switch pane {
        case .source: registry.source = tv
        case .translation: registry.translation = tv
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let previous = context.coordinator.parent
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? PaneTextView else { return }
        tv.onMouseSelection = onMouseSelection
        tv.onImageText = onImageText
        tv.onImagePasteStatus = onImagePasteStatus
        tv.onImageReadingChange = onImageReadingChange
        tv.onImageDragChange = onImageDragChange
        tv.sharedUndoManager = undoManager
        tv.interactionEnabled = interactionEnabled
        tv.isEditable = editable && interactionEnabled
        tv.isSelectable = interactionEnabled
        if tv.font?.pointSize != fontSize { tv.font = .systemFont(ofSize: fontSize) }
        if tv.textContainerInset != textInset { tv.textContainerInset = textInset }
        if tv.placeholder != placeholder {
            tv.placeholder = placeholder
            tv.setAccessibilityHelp(placeholder)
        }
        // SwiftUI may deliver the last chunk and the end of streaming in one update.
        let canAppend = previous.stream?.isStreaming == true && previous.stream?.revision == stream?.revision
        tv.displayModelText(text, appendingStream: canAppend)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PaneEditor
        init(_ parent: PaneEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            parent.onChange(tv.string)
        }
    }
}

/// Shows the alternatives popover anchored to the translation pane or a selected phrase.
@MainActor
final class SuggestionPresenter: NSObject, NSPopoverDelegate {
    private let translator: TranslatorModel
    private let popover = NSPopover()
    private var range = NSRange(location: NSNotFound, length: 0)
    private var target: SuggestionTarget = .translation
    private var revisionAtOpen = 0
    private weak var hostWindow: NSWindow?
    private weak var previousFirstResponder: NSResponder?
    private var focusRestoreTask: Task<Void, Never>?
    private var isReplacingPopover = false

    init(translator: TranslatorModel) {
        self.translator = translator
        super.init()
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
    }

    /// ⌘E: open whole-translation alternatives anchored to the translation pane without requiring a selection.
    func presentTranslationAlternatives(from textView: PaneTextView) {
        guard translator.canSuggestAlternatives else { NSSound.beep(); return }
        prepareForPresentation(from: textView)
        target = .translation
        range = NSRange(location: NSNotFound, length: 0)
        revisionAtOpen = translator.translationRevision
        translator.requestTranslationAlternatives()
        showPopover(relativeTo: textView.translationAnchorRect(), of: textView)
    }

    /// Mouse selection in the translation pane: open quietly for a word or phrase, ignore anything else.
    func presentForMouseSelection(from textView: PaneTextView) {
        guard PhraseSuggestion.opensOnSelection(textView.selectedText),
              translator.canSuggestAlternatives, translator.effectiveSource != nil else { return }
        present(from: textView)
    }

    func present(from textView: PaneTextView) {
        let selection = textView.selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selection.isEmpty, textView.pane == .translation, translator.canSuggestAlternatives,
              translator.effectiveSource != nil else { NSSound.beep(); return }
        prepareForPresentation(from: textView)
        target = .phrase(selection)
        range = textView.selectedRange()
        revisionAtOpen = translator.translationRevision
        translator.requestPhraseAlternatives(selection: selection)
        showPopover(relativeTo: textView.selectionRect(), of: textView)
    }

    private func prepareForPresentation(from textView: PaneTextView) {
        cancelFocusRestore()
        if popover.isShown {
            // Preserve the original host responder across an in-place reopen without scheduling focus restoration.
            isReplacingPopover = true
            popover.performClose(nil)
            isReplacingPopover = false
        } else {
            hostWindow = textView.window
            previousFirstResponder = textView.window?.firstResponder
        }
    }

    private func cancelFocusRestore() {
        focusRestoreTask?.cancel()
        focusRestoreTask = nil
    }

    private func showPopover(relativeTo rect: NSRect, of textView: PaneTextView) {
        if hostWindow == nil { hostWindow = textView.window }
        let controller = NSHostingController(rootView: SuggestionsView(
            translator: translator, onPick: { [weak self] in self?.pick($0) }, onClose: { [weak self] in self?.close() }))
        // Pre-size the hosting controller before showing: otherwise NSPopover anchors using an uninitialized placeholder height.
        controller.sizingOptions = .preferredContentSize
        let initialSize = controller.view.fittingSize
        controller.preferredContentSize = initialSize
        popover.contentViewController = controller
        popover.contentSize = initialSize
        popover.show(relativeTo: rect, of: textView, preferredEdge: .maxY)
    }

    func pickForDev(_ suggestion: PhraseSuggestion) { pick(suggestion) }

    private func pick(_ suggestion: PhraseSuggestion) {
        guard translator.translationRevision == revisionAtOpen else { NSSound.beep(); close(); return }
        switch target {
        case .translation:
            translator.applyTranslationAlternative(suggestion)
        case .phrase:
            translator.applySuggestion(suggestion, range: range)
        }
        close()
    }

    func close() {
        popover.performClose(nil)
    }

    nonisolated func popoverDidClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            translator.dismissSuggestions()
            cancelFocusRestore()
            guard !isReplacingPopover else { return }
            let window = hostWindow
            let previous = previousFirstResponder
            hostWindow = nil
            previousFirstResponder = nil
            guard let window, let previous else { return }
            focusRestoreTask = Task { @MainActor [weak self, weak window, weak previous] in
                await Task.yield()
                guard let self, !Task.isCancelled, !self.popover.isShown,
                      let window, let previous, window.isVisible else { return }
                // Only restore when nothing else (e.g. translationPane or HistorySearchField) claimed focus.
                if window.firstResponder === window || window.firstResponder == nil {
                    window.makeFirstResponder(previous)
                }
            }
        }
    }
}
