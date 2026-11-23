import AppKit
import ApplicationServices
import KeyboardShortcuts
import TolkCore

extension KeyboardShortcuts.Name {
    // Install the punctuation default at app startup, not here: rendering Settings must not register a global hotkey.
    static let toggleWindow = Self("toggleWindow")
    static let translateSelection = Self("translateSelection")
    static let replaceSelection = Self("replaceSelection")
    static let fixPunctuation = Self("fixPunctuation")
    static let globalPairs: [Self] = (1...9).map { Self("globalPair\($0)") }

    static var selectionReading: [Self] { [.translateSelection, .replaceSelection, .fixPunctuation] + globalPairs }
}

/// Reads and replaces the selected text in the frontmost app.
@MainActor
enum SelectionService {
    private static var pendingClipboard: Task<Void, Never>?
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Prompts for Accessibility permission if missing; returns current trust.
    @discardableResult
    static func requestTrust() -> Bool {
        // Value of kAXTrustedCheckOptionPrompt (the global is not concurrency-safe to reference).
        let key = "AXTrustedCheckOptionPrompt"
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    /// An exact selection, not just a focused field: the user may move the selection while the AI works.
    @MainActor struct Origin {
        let pid: pid_t?
        let element: AXUIElement?
        let range: NSRange?
        let text: String?
        let value: String?

        func matches(_ current: Origin) -> Bool {
            guard let pid, pid == current.pid, let element, let field = current.element, CFEqual(element, field),
                  let range, range.length > 0, range == current.range,
                  let text, text == current.text, value == current.value else { return false }
            return true
        }

        static func current() -> Origin {
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let element = SelectionService.focusedElement()
            let range = element.flatMap(SelectionService.selectedRange)
            let value = element.flatMap { SelectionService.stringAttribute(kAXValueAttribute as CFString, of: $0) }
            var text = element.flatMap(SelectionService.selectedText)
            if text == nil, let value, let range, let indices = Range(range, in: value) { text = String(value[indices]) }
            return Origin(pid: pid, element: element, range: range, text: text, value: value)
        }

        var isUnchanged: Bool { matches(.current()) }
    }

    static func captureInPlaceSelection() async -> InPlaceTextController.Selection? {
        await waitForClipboard()
        guard isTrusted, !Task.isCancelled else { return nil }
        let origin = Origin.current()
        // Clipboard-only capture cannot prove which range would be overwritten. In-place actions fail closed.
        guard let text = origin.text else { return nil }
        return .init(text: text, isCurrent: { origin.isUnchanged }, replace: { text in
            await replaceSelection(with: text, at: origin)
        })
    }

    private static func waitForClipboard() async {
        while let pendingClipboard { await pendingClipboard.value }
    }

    /// Copy and paste both temporarily own the clipboard. Cancellation may skip a queued operation,
    /// but cannot abandon an already-posted event before its clipboard restoration finishes.
    private static func clipboardTransaction<Value: Sendable>(
        cancelled: Value, _ operation: @escaping @MainActor () async -> Value
    ) async -> Value {
        await waitForClipboard()
        guard !Task.isCancelled else { return cancelled }
        let work = Task { @MainActor in
            guard !Task.isCancelled else { return cancelled }
            return await operation()
        }
        pendingClipboard = Task { @MainActor in
            _ = await work.value
            pendingClipboard = nil
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    private static func waitForPostedEvent(_ duration: Duration) async {
        let settling = Task { try? await Task.sleep(for: duration) }
        await settling.value
    }

    static func copiedText(on pasteboard: NSPasteboard = .general) async -> String? {
        await waitForClipboard()
        guard !Task.isCancelled else { return nil }
        return pasteboard.string(forType: .string)
    }

    /// Selected text via Accessibility, falling back to a simulated ⌘C (clipboard restored afterwards).
    static func readSelection() async -> String? {
        await waitForClipboard()
        guard !Task.isCancelled else { return nil }
        if let text = focusedElement().flatMap(selectedText), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        return await copy(on: .general, post: { sendKey(8 /* c */, flags: .maskCommand) })
    }

    static func copy(on pasteboard: NSPasteboard, post: @escaping @MainActor () -> Bool,
                     read: @escaping @MainActor (NSPasteboard) -> String? = { $0.string(forType: .string) }) async -> String? {
        await clipboardTransaction(cancelled: nil) {
            let saved = snapshot(pasteboard)
            let before = pasteboard.changeCount
            guard post() else { return nil }
            var text: String?
            var copied: Int?
            for _ in 0..<25 {
                await waitForPostedEvent(.milliseconds(20))
                let observed = pasteboard.changeCount
                if observed != before {
                    copied = observed
                    text = read(pasteboard)
                    break
                }
            }
            if let copied { restore(saved, to: pasteboard, ifStill: copied) }
            return text
        }
    }

    static func replaceSelection(with text: String, at origin: Origin) async -> Bool {
        await paste(text, on: .general, whenCurrent: { isTrusted && origin.isUnchanged },
                    post: { sendKey(9 /* v */, flags: .maskCommand) })
    }

    /// Once a paste starts, finish clipboard restoration even if a newer action cancels its AI task.
    static func paste(_ text: String, on pasteboard: NSPasteboard,
                      whenCurrent: @escaping @MainActor () -> Bool, post: @escaping @MainActor () -> Bool) async -> Bool {
        await clipboardTransaction(cancelled: false) {
            guard whenCurrent(), !Task.isCancelled else { return false }
            let saved = snapshot(pasteboard)
            pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else {
                restore(saved, to: pasteboard, ifStill: pasteboard.changeCount)
                return false
            }
            let written = pasteboard.changeCount
            guard whenCurrent(), !Task.isCancelled, post() else {
                restore(saved, to: pasteboard, ifStill: written)
                return false
            }
            await waitForPostedEvent(.milliseconds(400))
            restore(saved, to: pasteboard, ifStill: written)
            return true
        }
    }

    static func focusedElement() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused, CFGetTypeID(element) == AXUIElementGetTypeID()
        else { return nil }
        return (element as! AXUIElement)
    }

    private static func selectedText(_ element: AXUIElement) -> String? {
        stringAttribute(kAXSelectedTextAttribute as CFString, of: element)
    }

    private static func stringAttribute(_ attribute: CFString, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value as? String
    }

    private static func selectedRange(_ element: AXUIElement) -> NSRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetType(axValue) == .cfRange, AXValueGetValue(axValue, .cfRange, &range),
              range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    private static func sendKey(_ code: CGKeyCode, flags: CGEventFlags) -> Bool {
        let source = CGEventSource(stateID: .combinedSessionState)
        // Ignore modifiers still physically held from the triggering hotkey.
        source?.setLocalEventsFilterDuringSuppressionState([.permitLocalMouseEvents, .permitSystemDefinedEvents], state: .eventSuppressionStateSuppressionInterval)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    private static func snapshot(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pasteboard.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in item.data(forType: type).map { (type, $0) } })
        }
    }

    /// Restores the snapshot unless something else wrote to the clipboard after Tolk's own change.
    private static func restore(_ items: [[NSPasteboard.PasteboardType: Data]], to pasteboard: NSPasteboard, ifStill changeCount: Int) {
        guard pasteboard.changeCount == changeCount else { return }
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        pasteboard.writeObjects(items.map { dict in
            let item = NSPasteboardItem()
            for (type, data) in dict { item.setData(data, forType: type) }
            return item
        })
    }
}

/// Registers global hotkeys and the optional ⌘C⌘C trigger.
@MainActor
final class GlobalHotkeyController {
    private let app: AppState
    private let window: MainWindowController
    private let hud: HUD
    private var copyMonitor: Any?
    private var lastCopy: Date?
    private lazy var inPlace = InPlaceTextController(app: app, capture: SelectionService.captureInPlaceSelection) { [weak self] feedback in
        guard let self else { return }
        switch feedback {
        case .working(let message): hud.show(message, sticky: true)
        case .message(let message): hud.show(message)
        case .error(let message): hud.show(message, isError: true)
        case .hidden: hud.hide()
        }
    }

    static func initializePunctuationShortcut(
        defaults: UserDefaults = .standard,
        current: () -> KeyboardShortcuts.Shortcut? = { KeyboardShortcuts.getShortcut(for: .fixPunctuation) },
        assign: (KeyboardShortcuts.Shortcut) -> Void = { KeyboardShortcuts.setShortcut($0, for: .fixPunctuation) }
    ) {
        let marker = "tolk.punctuationShortcutInitialized"
        guard defaults.object(forKey: marker) == nil else { return }
        if current() == nil { assign(.init(.p, modifiers: [.command, .option, .control])) }
        // Use the global binding's defaults domain, not profile-specific translation settings.
        // Deleting the binding must not reinstall it on relaunch or a developer-profile launch.
        defaults.set(true, forKey: marker)
    }

    init(app: AppState, window: MainWindowController) {
        self.app = app
        self.window = window
        hud = HUD()
        Self.initializePunctuationShortcut()
        KeyboardShortcuts.onKeyUp(for: .fixPunctuation) { [weak self] in self?.fixPunctuation() }
        KeyboardShortcuts.onKeyUp(for: .toggleWindow) { [weak self] in self?.window.toggle() }
        KeyboardShortcuts.onKeyUp(for: .translateSelection) { [weak self] in self?.translateSelection(pair: nil) }
        KeyboardShortcuts.onKeyUp(for: .replaceSelection) { [weak self] in self?.replaceSelection() }
        for (index, name) in KeyboardShortcuts.Name.globalPairs.enumerated() {
            KeyboardShortcuts.onKeyUp(for: name) { [weak self] in self?.translateSelection(pair: index) }
        }
        updateDoubleCopyMonitor()
    }

    func updateDoubleCopyMonitor() {
        if let copyMonitor { NSEvent.removeMonitor(copyMonitor) }
        copyMonitor = nil
        guard app.settings.doubleCopyTrigger else { return }
        SelectionService.requestTrust()
        copyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 8, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return }
            MainActor.assumeIsolated { self?.copyPressed() }
        }
    }

    private func copyPressed() {
        let now = Date()
        defer { lastCopy = now }
        guard let last = lastCopy, now.timeIntervalSince(last) < 0.45 else { return }
        lastCopy = nil
        Task {
            // Let the source app finish writing the second copy.
            try? await Task.sleep(for: .milliseconds(120))
            guard let text = await SelectionService.copiedText(), !text.isEmpty else { return }
            self.window.show()
            self.app.loadTranslation(text: text)
        }
    }

    private func ensureTrusted() -> Bool {
        if SelectionService.isTrusted { return true }
        SelectionService.requestTrust()
        hud.show("Allow Tolk in System Settings → Privacy & Security → Accessibility", isError: true)
        return false
    }

    func translateSelection(pair: Int?) {
        guard ensureTrusted() else { return }
        Task {
            guard let text = await SelectionService.readSelection(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                hud.show("No text selected", isError: true)
                return
            }
            window.show()
            if let pair, app.settings.quickPairs.indices.contains(pair) {
                let p = app.settings.quickPairs[pair]
                app.loadTranslation(text: text, source: p.source.map { .language($0) } ?? .detect, target: p.target)
            } else {
                app.loadTranslation(text: text)
            }
        }
    }

    /// Translates the selection with the window's current target and pastes the result over it.
    func replaceSelection() { performInPlace(.translation) }

    func fixPunctuation() { performInPlace(.punctuation) }

    private func performInPlace(_ operation: InPlaceTextController.Operation) {
        guard ensureTrusted() else { return }
        inPlace.perform(operation)
    }
}

/// Small non-activating status panel for background hotkey actions.
@MainActor
final class HUD {
    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?

    func show(_ message: String, isError: Bool = false, sticky: Bool = false) {
        hideTask?.cancel()
        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = isError ? .systemRed : .labelColor
        label.lineBreakMode = .byTruncatingTail
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 10
        label.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            label.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            label.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
        ])
        let width = min(max(label.intrinsicContentSize.width + 28, 160), 520)
        let panel = self.panel ?? NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = effect
        let screen = NSScreen.main?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: screen.midX - width / 2, y: screen.minY + 80, width: width, height: 40), display: true)
        panel.orderFrontRegardless()
        self.panel = panel
        if !sticky {
            hideTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(isError ? 3 : 1.5))
                guard !Task.isCancelled else { return }
                self?.hide()
            }
        }
    }

    func hide() {
        hideTask?.cancel()
        panel?.orderOut(nil)
    }
}
