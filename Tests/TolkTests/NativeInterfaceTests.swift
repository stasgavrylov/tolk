import AppKit
import ApplicationServices
import KeyboardShortcuts
import SwiftUI
import Testing
import TolkCore
import TolkTestSupport
@testable import Tolk

@MainActor @Suite(.serialized) struct NativeInterfaceTests {
    private static let application: NSApplication = {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        application.finishLaunching()
        return application
    }()

    private func makeApp(provider: any LLMProvider = MockProvider { _ in .init(chunks: [], error: LLMError.notSignedIn) },
                         usage: UsageStore? = nil, pasteboard: NSPasteboard = .general) async throws -> AppState {
        _ = Self.application
        // A real AX client request initializes SwiftUI's otherwise-lazy accessibility tree.
        // Query our own test process only, without changing system accessibility preferences.
        let accessibility = await Task.detached {
            var role: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role).rawValue
        }.value
        #expect(accessibility == AXError.success.rawValue, "The native accessibility provider must be available")
        let settings = AppSettings(defaults: UserDefaults(suiteName: "tolk-ui-tests-\(UUID().uuidString)")!)
        settings.liveTranslation = false
        return AppState(settings: settings,
                        auth: AuthController(manager: AuthManager(store: InMemoryCredentialStore())),
                        provider: provider, history: try HistoryStore(inMemory: true), usage: usage, pasteboard: pasteboard)
    }

    @Test func selectionGuardRejectsAnActualAppKitSecureField() async throws {
        _ = Self.application
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Synthetic secure field \(UUID())"
        let field = NSSecureTextField(frame: NSRect(x: 10, y: 20, width: 260, height: 24))
        field.setAccessibilityIdentifier("synthetic-secure-field")
        window.contentView?.addSubview(field)
        window.orderBack(nil)
        defer { window.close() }
        let title = window.title
        let subrole = await Task.detached { () -> String? in
            func get(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
                var result: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success ? result : nil
            }
            let app = AXUIElementCreateApplication(getpid())
            let windows = get(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            guard let window = windows.first(where: { get($0, kAXTitleAttribute) as? String == title }),
                  let children = get(window, kAXChildrenAttribute) as? [AXUIElement],
                  let field = children.first(where: { get($0, kAXIdentifierAttribute) as? String == "synthetic-secure-field" })
            else { return nil }
            return get(field, kAXSubroleAttribute) as? String
        }.value
        let observed = try #require(subrole)
        #expect(observed == kAXSecureTextFieldSubrole)
        let placeholder = AXUIElementCreateApplication(getpid())
        #expect(SelectionService.focusedSelectionElement(focused: { placeholder }, subrole: { _ in observed }) == nil)
    }

    @Test func historyShowMoreLoadsTheNextPageOfResults() async throws {
        let app = try await makeApp()
        let store = try #require(app.history)
        for n in 0...100 {
            store.context.insert(HistoryEntry(sourceText: "History row \(n)", translation: "Translation \(n)",
                                             sourceLanguage: "en", targetLanguage: "nl", tone: .auto,
                                             createdAt: Date(timeIntervalSince1970: Double(n))))
        }
        try store.context.save()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 350, height: 440),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: HistoryView(app: app))
        window.orderBack(nil)
        defer { window.close() }
        func table(in view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap(table).first
        }
        let root = try #require(window.contentView)
        try #require(await eventually { elementIfPresent("historyShowMore", in: window) != nil })
        let button = try element("historyShowMore", in: window)
        try #require(table(in: root)?.numberOfRows == 100)
        #expect(try press(button))
        try #require(await eventually { table(in: root)?.numberOfRows == 101 })
        #expect(await eventually { elementIfPresent("historyShowMore", in: window) == nil })
    }

    @Test func hostedEditorKeepsSelectionWhenFinalChunkAndCompletionArriveTogether() async throws {
        _ = Self.application
        let registry = PaneRegistry()
        let undo = UndoManager()
        var userChanges: [String] = []
        func editor(_ text: String, revision: Int, streaming: Bool) -> PaneEditor {
            PaneEditor(pane: .translation, text: text, stream: (revision, streaming), undoManager: undo,
                       registry: registry, onChange: { userChanges.append($0) })
        }
        let host = NSHostingController(rootView: editor("First words", revision: 1, streaming: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.orderBack(nil)
        defer { window.close() }
        try #require(await eventually { registry.translation?.string == "First words" })
        let native = try #require(registry.translation)
        let selection = NSRange(location: 0, length: 5)
        native.setSelectedRange(selection)
        host.rootView = editor("First words and final chunk", revision: 1, streaming: false)
        try #require(await eventually { native.string == "First words and final chunk" })
        #expect(registry.translation === native)
        #expect(native.selectedRange() == selection)
        host.rootView = editor("Next result", revision: 2, streaming: false)
        try #require(await eventually { native.string == "Next result" })
        #expect(native.selectedRange() == NSRange(location: 0, length: 0))
        #expect(userChanges.isEmpty)
        #expect(!undo.canUndo)
    }

    @Test(arguments: [false, true])
    func imagePasteRecognizesEditableTextWithoutChangingTarget(hasText: Bool) async throws {
        let provider = MockProvider { _ in .init(chunks: ["Waar is het station?"]) }
        let app = try await makeApp(provider: provider)
        app.translator.targetLanguage = "nl"
        app.translator.sourceLanguage = "uk"
        app.translator.sourceText = "Existing draft"
        let registry = PaneRegistry()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: MainView(app: app, registry: registry,
            finderRegistry: PaneRegistry(), presenter: SuggestionPresenter(translator: app.translator), openSettings: {}))
        window.orderBack(nil)
        defer { window.close() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = NSImage(size: NSSize(width: 1000, height: 130), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            if hasText {
                ("Where is the nearest train station?" as NSString).draw(at: NSPoint(x: 30, y: 40),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 46), .foregroundColor: NSColor.black])
            }
            return true
        }
        let data = try #require(image.tiffRepresentation)
        #expect(board.setData(data, forType: .tiff))
        try #require(await eventually { registry.source?.string == "Existing draft" })
        let editor = try #require(registry.source)
        editor.selectAll(nil)
        #expect(editor.readSelection(from: board))
        if hasText {
            try #require(await eventually { editor.string == "Where is the nearest train station?" })
            #expect(app.translator.sourceLanguage == nil)
            #expect(app.translator.detected?.code == "en")
            #expect(app.translator.targetLanguage == "nl")
            #expect(provider.requests.isEmpty)
            app.translator.translateNow()
            try #require(await eventually { app.translator.translation == "Waar is het station?" })
            #expect(provider.requests.first?.input == "Where is the nearest train station?")
            app.translator.undoManager.undo()
        } else {
            try #require(await eventually { editor.accessibilityHelp() == "No text found in the image." })
            #expect(provider.requests.isEmpty)
        }
        #expect(app.translator.sourceText == "Existing draft")
        #expect(app.translator.sourceLanguage == "uk")
        // When the clipboard has both representations, keep the normal text paste path.
        #expect(board.setString("Plain text", forType: .string))
        editor.selectAll(nil)
        #expect(editor.readSelection(from: board))
        #expect(app.translator.sourceText == "Plain text")
        #expect(app.translator.sourceLanguage == "uk")
    }

    @Test func streamingAppendPreservesExistingSelectionButReplacementClampsIt() {
        let editor = PaneTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 300))
        editor.string = "Hello 👍"
        editor.setSelectedRange(NSRange(location: 1, length: 3))
        editor.displayModelText("Hello 👍🏽 world", appendingStream: true)
        #expect(editor.string == "Hello 👍🏽 world")
        #expect(editor.selectedRange() == NSRange(location: 1, length: 3))
        editor.displayModelText("X", appendingStream: true)
        #expect(editor.string == "X")
        #expect(editor.selectedRange() == NSRange(location: 1, length: 0))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TOLK_BENCH_EDITOR"] == "1"))
    func streamingEditorBenchmark() throws {
        let editor = PaneTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 300))
        let layout = try #require(editor.layoutManager)
        let container = try #require(editor.textContainer)
        let chunk = "A fixed native streaming fixture. "
        var output = ""
        let elapsed = ContinuousClock().measure {
            for _ in 0..<500 {
                output += chunk
                editor.displayModelText(output, appendingStream: true)
                layout.ensureLayout(for: container)
            }
        }
        #expect(editor.string == output)
        print("Native editor: 500 stepped updates in \(elapsed)")
    }

    @Test func textEditorsUseTheSameUndoHistoryAsHistoryRestoreAndPhraseReplacement() async throws {
        let app = try await makeApp()
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        #expect(controller.window.undoManager === app.translator.undoManager)
        let source = try #require(controller.registry.source)
        let translation = try #require(controller.registry.translation)
        #expect(source.undoManager === app.translator.undoManager)
        #expect(translation.undoManager === app.translator.undoManager)
    }

    @Test func historyDrawerNavigatesWithArrowsAndRestoresOnReturn() async throws {
        let app = try await makeApp()
        try app.history?.record(HistoryCandidate(sourceText: "First source", translation: "Eerste",
                                                 sourceLanguage: "en", targetLanguage: "nl", tone: .auto))
        try await Task.sleep(for: .milliseconds(20))
        try app.history?.record(HistoryCandidate(sourceText: "Second source", translation: "Tweede",
                                                 sourceLanguage: "en", targetLanguage: "nl", tone: .formal))
        app.showHistory = true
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.setContentSize(NSSize(width: 440, height: 560))
        controller.window.orderBack(nil)
        func searchField(in view: NSView) -> NSSearchField? {
            (view as? NSSearchField) ?? view.subviews.lazy.compactMap(searchField).first
        }
        func table(in view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap(table).first
        }
        let root = try #require(controller.window.contentView)
        try #require(await eventually { searchField(in: root) != nil && table(in: root)?.numberOfRows == 2 })

        // Verify navigation bounds helper and drive real AppKit command selectors on the search field.
        #expect(HistoryNavigation.nextIndex(current: 0, delta: 1, count: 2) == 1)
        #expect(HistoryNavigation.nextIndex(current: 1, delta: 1, count: 2) == 1)
        #expect(HistoryNavigation.nextIndex(current: 0, delta: -1, count: 2) == 0)

        let field = try #require(searchField(in: root))
        controller.window.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        let delegate = try #require(field.delegate as? NSControlTextEditingDelegate)
        #expect(delegate.control?(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))) == true)
        try await Task.sleep(for: .milliseconds(40))
        #expect(delegate.control?(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))) == true)
        #expect(await eventually { !app.showHistory && app.translator.sourceText == "First source" })
        #expect(app.translator.translation == "Eerste")
    }

    @Test func phraseFinderSpotlightSupportsIdiomStyleBackTranslationAndMultilineEditing() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let provider = ControlledProvider()
        let app = try await makeApp(provider: provider, pasteboard: board)
        app.finder.query = "How do I say I’m very happy for someone?"
        app.finder.targetLanguage = "nl"
        app.screen = .phraseFinder
        app.finder.find()
        #expect(await eventually { provider.requests.count == 1 })
        provider.finish(0, text: #"{"suggestions":[{"text":"Wat fijn voor je!","note":"Warm and natural.","back":"How nice for you!"},{"text":"Ik ben zo blij voor je!","note":"Direct and heartfelt.","back":"I’m so genuinely happy and thrilled for you about this wonderful news!"}]}"#)
        #expect(await eventually { app.finder.result != nil })

        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.setContentSize(NSSize(width: 440, height: 560))
        controller.window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(160))
        #expect(controller.window.frame.width <= 442)

        // Row 0 is selected by default and reveals its literal back-translation.
        let back0 = try element("phraseBack-0", in: controller.window)
        #expect((attribute("accessibilityValue", of: back0) as? String)?.contains("How nice for you!") == true)

        // Selecting row 1 via its accessible control reveals its long back-translation and Copy/Translate actions.
        let select1 = try element("phraseOption-1", in: controller.window)
        #expect(try press(select1))
        try #require(await eventually { elementIfPresent("phraseBack-1", in: controller.window) != nil })
        try capture(controller.window, named: "finder-light-440-long-back")
        #expect(try press(try element("phraseCopy-1", in: controller.window)))
        #expect(board.string(forType: .string) == "Ik ben zo blij voor je!")

        // Multiline editing in the description box keeps normal Return newline insertion even with results shown.
        let description = try #require(controller.finderRegistry.source)
        controller.window.makeFirstResponder(description)
        description.setSelectedRange(NSRange(location: (description.string as NSString).length, length: 0))
        description.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        description.insertText("More context", replacementRange: description.selectedRange())
        #expect(description.string.hasSuffix("\nMore context"))
        try #require(await eventually { !app.finder.resultIsCurrent && elementIfPresent("phraseFooterHint", in: controller.window) != nil })
        let staleHint = try element("phraseFooterHint", in: controller.window)
        #expect((attribute("accessibilityValue", of: staleHint) as? String)?.contains("↩ Copy") == false)

        // Global shortcut lookup also detects ⌘T conflicts across every configured global hotkey.
        let commandT = KeyboardShortcuts.Shortcut(.t, modifiers: .command)
        #expect(!KeyboardShortcuts.Name.isAssigned(commandT, lookup: { _ in nil }))
        #expect(KeyboardShortcuts.Name.isAssigned(commandT, lookup: { $0 == .toggleWindow ? commandT : nil }))
        #expect(KeyboardShortcuts.Name.isAssigned(commandT, lookup: { $0 == .globalPairs.first ? commandT : nil }))

        // User binding on ⌘T suppresses the Finder's ⌘T hint cleanly.
        app.settings.bindings[.translate] = KeyCombo("t", .command)
        try await Task.sleep(for: .milliseconds(50))
        let suppressedHint = try element("phraseFooterHint", in: controller.window)
        #expect((attribute("accessibilityValue", of: suppressedHint) as? String)?.contains("⌘T") == false)

        // Idiom style is the 4th segment in the tone control.
        let tone = try element("phraseTone", in: controller.window)
        let buttons = descendants(tone).filter { attribute("accessibilityRole", of: $0) as? String == "AXRadioButton" }
        #expect(buttons.count == 4)
        #expect(try press(try #require(buttons.last)))
        #expect(app.finder.tone == .idiom)

        let jump = try element("phraseTranslate-1", in: controller.window)
        #expect(try press(jump))
        #expect(await eventually { app.screen == .translation && app.translator.sourceText == "Ik ben zo blij voor je!" })
        #expect(app.translator.sourceLanguage == "nl")
    }

    @Test func pinToggleSwitchesWindowLevelBetweenNormalAndFloating() async throws {
        let app = try await makeApp()
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(120))

        #expect(!app.isPinned)
        #expect(controller.window.level == .normal)
        let pin = try #require(descendants(controller.window).last { attribute("accessibilityIdentifier", of: $0) as? String == "pinToggle" })
        #expect(attribute("accessibilityRole", of: pin) as? String == "AXButton")
        _ = try press(pin)
        #expect(await eventually { app.isPinned && controller.window.level == .floating })
        let pinAgain = try #require(descendants(controller.window).last { attribute("accessibilityIdentifier", of: $0) as? String == "pinToggle" })
        _ = try press(pinAgain)
        #expect(await eventually { !app.isPinned && controller.window.level == .normal })
    }

    @Test func imageFilePasteOrDropRecognizesTextAndUpdatesReadingState() async throws {
        let app = try await makeApp()
        app.translator.sourceLanguage = "uk"
        app.translator.targetLanguage = "nl"
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.orderBack(nil)
        try #require(await eventually { controller.registry.source != nil })
        let editor = try #require(controller.registry.source)

        // Render a synthetic PNG to a temporary file URL to exercise file-drop image loading.
        let image = NSImage(size: NSSize(width: 900, height: 120), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            ("Hello from dropped image" as NSString).draw(at: NSPoint(x: 24, y: 34),
                withAttributes: [.font: NSFont.systemFont(ofSize: 44), .foregroundColor: NSColor.black])
            return true
        }
        let tiff = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tolk-drop-\(UUID().uuidString).png")
        try png.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(board.writeObjects([url as NSURL]))

        #expect(PaneTextView.containsImage(on: board))
        // Pre-populate unrelated text and select part of it; dropping at the end must not overwrite the selection.
        app.translator.sourceText = "Keep this. "
        try #require(await eventually { editor.string == "Keep this. " })
        editor.setSelectedRange(NSRange(location: 0, length: 4))
        let dropRange = NSRange(location: (editor.string as NSString).length, length: 0)
        #expect(editor.acceptImage(from: board, replacementRange: dropRange))
        try #require(await eventually { editor.string == "Keep this. Hello from dropped image" })
        #expect(app.translator.sourceLanguage == nil)
        #expect(elementIfPresent("imageReadingStatus", in: controller.window) == nil)

        // Bounded file reader rejects files exceeding the byte cap without loading the whole file.
        let oversizedURL = FileManager.default.temporaryDirectory.appendingPathComponent("tolk-oversize-\(UUID().uuidString).png")
        try Data(repeating: 0x41, count: 2048).write(to: oversizedURL)
        defer { try? FileManager.default.removeItem(at: oversizedURL) }
        #expect(throws: ImageTextRecognizer.ReadError.unsupportedImage) {
            _ = try ImageTextRecognizer.readBoundedFile(at: oversizedURL, maxBytes: 1024)
        }

        // Non-regular files (e.g. a named pipe with an image extension) are rejected without blocking.
        let fifoURL = FileManager.default.temporaryDirectory.appendingPathComponent("tolk-fifo-\(UUID().uuidString).png")
        #expect(mkfifo(fifoURL.path, 0o600) == 0)
        defer { try? FileManager.default.removeItem(at: fifoURL) }
        #expect(throws: ImageTextRecognizer.ReadError.unsupportedImage) {
            _ = try ImageTextRecognizer.readBoundedFile(at: fifoURL, maxBytes: 1024)
        }
    }

    @Test func adaptiveTranslateLayoutStacksBelow680AndKeepsEditorIdentity() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let app = try await makeApp(provider: MockProvider { _ in .init(chunks: ["Де найближча станція?"]) }, pasteboard: board)
        app.settings.liveTranslation = false
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(150))

        let source = try #require(controller.registry.source)
        let target = try #require(controller.registry.translation)
        controller.window.makeFirstResponder(source)
        source.insertText("Where is the nearest train station?", replacementRange: NSRange(location: 0, length: 0))
        let selection = NSRange(location: 6, length: 5)
        source.setSelectedRange(selection)
        app.translator.targetLanguage = "en"
        app.translator.translateNow()
        #expect(await eventually { app.translator.translation == "Де найближча станція?" })
        try await Task.sleep(for: .milliseconds(80))

        // Wide split: source is to the left of translation.
        let wideSourceFrame = source.convert(source.bounds, to: nil)
        let wideTargetFrame = target.convert(target.bounds, to: nil)
        #expect(wideSourceFrame.midX < wideTargetFrame.midX)
        _ = try element("autoSwitchedBadge", in: controller.window)

        // Resize below 680 pt: stacks vertically without recreating the text views or losing selection.
        controller.window.setContentSize(NSSize(width: 440, height: 560))
        controller.window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(180))
        #expect(controller.window.frame.width <= 442)
        #expect(controller.registry.source === source)
        #expect(controller.registry.translation === target)
        #expect(source.selectedRange() == selection)
        let narrowSourceFrame = source.convert(source.bounds, to: nil)
        let narrowTargetFrame = target.convert(target.bounds, to: nil)
        // In AppKit window coordinates, higher Y is visually above.
        #expect(narrowSourceFrame.midY > narrowTargetFrame.midY)
        _ = try element("screenPicker", in: controller.window)
        _ = try element("pinToggle", in: controller.window)
        _ = try element("historyToggle", in: controller.window)
        try capture(controller.window, named: "adaptive-440-stacked")

        // Inline tone picker switches directly without a dropdown menu.
        let tonePicker = try element("tone", in: controller.window)
        let toneButtons = descendants(tonePicker).filter { attribute("accessibilityRole", of: $0) as? String == "AXRadioButton" }
        #expect(toneButtons.count == 3)
        #expect(try press(try #require(toneButtons.last)))
        #expect(app.translator.tone == .informal)
        #expect(await eventually { app.translator.canCopyTranslation })
        #expect(elementIfPresent("autoSwitchedBadge", in: controller.window) == nil)

        // Pressing Copy updates the pasteboard and shows transient Copied confirmation.
        let copy = try element("copy", in: controller.window)
        #expect(try press(copy))
        #expect(board.string(forType: .string) == "Де найближча станція?")
        #expect(await eventually {
            (attribute("accessibilityLabel", of: elementIfPresent("copy", in: controller.window) ?? copy) as? String) == "Copied translation"
        })
    }

    @Test func pairsAreAnAccessibleMenuInTheTitlebarRatherThanAPermanentShortcutStrip() async throws {
        let app = try await makeApp()
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        controller.window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(150))
        let elements = descendants(controller.window)
        #expect(controller.window.frame.width == 960, "The content host must not shrink the default window to its minimum")
        try capture(controller.window, named: "translation-initial-toolbar")
        let pairs = try #require(elements.first { attribute("accessibilityIdentifier", of: $0) as? String == "pairsMenu" },
                                 "Frame: \(controller.window.frame); AX identifiers: \(elements.compactMap { attribute("accessibilityIdentifier", of: $0) as? String })")
        #expect((attribute("accessibilityLabel", of: pairs) as? String)?.isEmpty == false)
        #expect(!elements.contains { attribute("accessibilityIdentifier", of: $0) as? String == "pair-0" })
    }

    @Test(arguments: ["light", "dark"])
    func screenSwitcherGivesBothDestinationsEqualHitRegions(appearance: String) async throws {
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let app = try await makeApp()
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        controller.window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(150))
        try capture(controller.window, named: "switcher-\(appearance)-initial")
        let picker = try element("screenPicker", in: controller.window)
        let segments = descendants(picker).filter { attribute("accessibilityRole", of: $0) as? String == "AXRadioButton" }
        let frames = segments.compactMap { (attribute("accessibilityFrame", of: $0) as? NSValue)?.rectValue }
        #expect(frames.count == 2, "Switcher roles: \(descendants(picker).compactMap { attribute("accessibilityRole", of: $0) })")
        if frames.count == 2 {
            #expect(abs(frames[0].width - frames[1].width) <= 1, "Both destinations need equal clickable widths, allowing pixel rounding: \(frames)")
            #expect(abs(frames[0].height - frames[1].height) < 1)
        }
        #expect(!controller.window.isKeyWindow)
        #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost)
    }

    @Test func screenSwitcherRoutesAccessibleSelectionAndKeepsItInSync() async throws {
        let app = try await makeApp()
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        let window = controller.window
        defer { window.close() }
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(100))
        func selectedScreens() throws -> [Bool?] {
            descendants(try element("screenPicker", in: window))
                .filter { attribute("accessibilityRole", of: $0) as? String == "AXRadioButton" }
                .map { (attribute("isAccessibilitySelected", of: $0) as? NSNumber)?.boolValue }
        }
        #expect(try selectedScreens() == [true, false])
        let picker = try element("screenPicker", in: window)
        let segments = descendants(picker).filter { attribute("accessibilityRole", of: $0) as? String == "AXRadioButton" }
        #expect(segments.count == 2)
        let find = try #require(segments.last)
        #expect(try press(find))
        #expect(app.screen == .phraseFinder)
        try await Task.sleep(for: .milliseconds(50))
        #expect(try selectedScreens() == [false, true])
        app.screen = .translation
        try await Task.sleep(for: .milliseconds(50))
        #expect(try selectedScreens() == [true, false])
        #expect(!window.isKeyWindow)
    }

    @Test func typingAndHistoryRestoreRemainSeparateNativeUndoSteps() async throws {
        let app = try await makeApp()
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        let source = try #require(controller.registry.source)
        controller.window.makeFirstResponder(source)
        source.insertText("An unfinished draft", replacementRange: NSRange(location: 0, length: 0))
        source.breakUndoCoalescing()
        try await Task.sleep(for: .milliseconds(50))
        #expect(app.translator.sourceText == "An unfinished draft")
        app.translator.load(text: "Привет", source: .language("ru"), target: "nl", translation: "Hallo")
        try await Task.sleep(for: .milliseconds(50))
        #expect(source.tryToPerform(Selector(("undo:")), with: nil))
        try await Task.sleep(for: .milliseconds(50))
        #expect(source.string == "An unfinished draft")
        #expect(app.translator.sourceText == "An unfinished draft")
        #expect(app.translator.translation.isEmpty)
        #expect(source.tryToPerform(Selector(("undo:")), with: nil))
        try await Task.sleep(for: .milliseconds(50))
        #expect(source.string.isEmpty)
        #expect(app.translator.sourceText.isEmpty)
    }

    @Test func restoringHistoryDismissesThePanelAndReturnsFocusWithoutLosingTheDraft() async throws {
        let app = try await makeApp()
        app.translator.sourceText = "unfinished draft"
        app.showHistory = true
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        app.restore(HistoryEntry(sourceText: "Привет", translation: "Goedendag", sourceLanguage: "ru",
                                 targetLanguage: "nl", tone: .formal))
        #expect(!app.showHistory)
        try await Task.sleep(for: .milliseconds(100))
        #expect(controller.window.firstResponder === controller.registry.source)
        #expect(app.translator.tone == .formal)
        app.translator.undoManager.undo()
        #expect(app.translator.sourceText == "unfinished draft")
        #expect(app.translator.translation.isEmpty)
    }

    @Test(arguments: ["light", "dark"])
    func layoutsKeepEditorSpaceAndRestoreFocusAfterHistory(appearance: String) async throws {
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let app = try await makeApp()
        app.settings.liveTranslation = true
        app.translator.load(text: "Не сумуй,\nусе буде добре.", source: .language("uk"), target: "nl",
                            translation: "Kop op,\nalles komt goed.")
        app.translator.undoManager.removeAllActions()
        try app.history?.record(HistoryCandidate(sourceText: "Дякую за допомогу.", translation: "Bedankt voor je hulp.",
                                                sourceLanguage: "uk", targetLanguage: "nl", tone: .auto))
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        controller.window.orderBack(nil)
        for width in [960, 720] {
            controller.window.setContentSize(NSSize(width: width, height: width == 720 ? 380 : 520))
            controller.window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            #expect(controller.window.frame.height <= CGFloat(width == 720 ? 380 : 520))
            #expect(controller.window.frame.width <= CGFloat(width + 2))
            _ = try element("pairsMenu", in: controller.window)
            _ = try element("historyToggle", in: controller.window)
            let source = try #require(controller.registry.source)
            let readyWidth = source.frame.width
            #expect(readyWidth > 280)
            try capture(controller.window, named: "\(appearance)-\(width)-ready")
            app.showHistory = true
            try await Task.sleep(for: .milliseconds(150))
            if width == 720 {
                #expect(abs(source.frame.width - readyWidth) < 1)
                #expect(!source.acceptsFirstResponder)
            } else {
                #expect(source.frame.width < readyWidth)
                #expect(source.frame.width > 260)
            }
            let historyElements = descendants(controller.window)
            #expect(historyElements.contains { attribute("accessibilityIdentifier", of: $0) as? String == "historySearch" },
                    "AX identifiers: \(historyElements.compactMap { attribute("accessibilityIdentifier", of: $0) as? String })")
            try capture(controller.window, named: "\(appearance)-\(width)-history")
            app.showHistory = false
            try await Task.sleep(for: .milliseconds(150))
            #expect(controller.window.firstResponder === source)
        }
        #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost)
    }

    @Test func manualStreamingAndFailureStatesKeepTheirNativeActionsAndDrafts() async throws {
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let provider = MockProvider { _ in .init(chunks: ["Kop op,", " alles komt goed."], chunkDelay: .milliseconds(500)) }
        let app = try await makeApp(provider: provider)
        app.translator.targetLanguage = "nl"
        app.translator.sourceText = "Не вешай нос, всё будет хорошо."
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.setContentSize(NSSize(width: 720, height: 380))
        controller.window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(100))
        _ = try element("translate", in: controller.window)
        try capture(controller.window, named: "light-720-manual")
        app.translator.translateNow()
        #expect(await eventually { app.translator.translation == "Kop op," })
        try await Task.sleep(for: .milliseconds(50))
        _ = try element("stop", in: controller.window)
        let copy = try element("copy", in: controller.window)
        #expect(attribute("isAccessibilityEnabled", of: copy) as? Bool == false)
        try capture(controller.window, named: "light-720-streaming")
        app.translator.stop()
        app.translator.provider = MockProvider { _ in .init(chunks: [], error: LLMError.http(status: 503, message: "offline")) }
        app.translator.translateNow()
        #expect(await eventually { app.translator.failure != nil })
        try await Task.sleep(for: .milliseconds(50))
        _ = try element("recover", in: controller.window)
        _ = try element("resultStatus", in: controller.window)
        #expect(app.translator.translation == "Kop op,")
        #expect(app.translator.sourceText == "Не вешай нос, всё будет хорошо.")
        try capture(controller.window, named: "light-720-connection-error")
        app.translator.provider = MockProvider { _ in .init(chunks: [], error: LLMError.unauthorized) }
        app.translator.retryLastFailure()
        #expect(await eventually { app.translator.failure?.requiresSignIn == true })
        try await Task.sleep(for: .milliseconds(50))
        let signIn = try element("recover", in: controller.window)
        #expect(attribute("accessibilityLabel", of: signIn) as? String == "Sign in")
        try capture(controller.window, named: "light-720-session-expired")
        #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost)
    }

    @Test func failedAdjustmentKeepsReplacementAndOffersBothRetryAndUndo() async throws {
        let app = try await makeApp(provider: MockProvider { _ in .init(chunks: [], error: LLMError.http(status: 503, message: "offline")) })
        app.translator.load(text: "Привет, мир!", source: .language("ru"), target: "nl", translation: "Hallo wereld!")
        app.translator.undoManager.removeAllActions()
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.setContentSize(NSSize(width: 720, height: 380))
        controller.window.orderBack(nil)
        app.translator.applySuggestion(.init(text: "Hoi", note: "", back: ""), range: NSRange(location: 0, length: 5))
        #expect(await eventually { app.translator.failure?.operation == .smoothing })
        try await Task.sleep(for: .milliseconds(100))
        let retry = try element("recover", in: controller.window)
        #expect(attribute("accessibilityLabel", of: retry) as? String == "Retry adjustment")
        _ = try element("undoEdit", in: controller.window)
        #expect(app.translator.translation == "Hoi wereld!")
        let status = try element("resultStatus", in: controller.window)
        #expect((attribute("accessibilityValue", of: status) as? String)?.contains("Replacement kept") == true)
        try capture(controller.window, named: "light-720-adjustment-error")
        let target = try #require(controller.registry.translation)
        #expect(target.tryToPerform(Selector(("undo:")), with: nil))
        try await Task.sleep(for: .milliseconds(50))
        #expect(app.translator.translation == "Hallo wereld!")
        #expect(target.string == "Hallo wereld!")
    }

    @Test(arguments: ["light", "dark"])
    func phraseFinderHasItsOwnScreenAndScrollableNativeResults(appearance: String) async throws {
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let provider = ControlledProvider()
        let app = try await makeApp(provider: provider)
        app.finder.query = "How do I say I’m very happy for someone?"
        app.finder.targetLanguage = "nl"
        app.screen = .phraseFinder
        app.finder.find()
        #expect(await eventually { provider.requests.count == 1 })
        provider.finish(0, text: #"{"suggestions":[{"text":"Wat fijn voor je!","note":"Warm and natural when something good happens to someone.","back":"How nice for you!"},{"text":"Ik ben zo blij voor je!","note":"Direct and heartfelt.","back":"I’m so happy for you!"},{"text":"Wat geweldig nieuws!","note":"Focuses on their good news.","back":"What wonderful news!"},{"text":"Ik ben heel blij voor u.","note":"A polite, more formal option.","back":"I’m very happy for you."}]}"#)
        #expect(await eventually { app.finder.result != nil })
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        controller.window.orderBack(nil)
        for width in [960, 720] {
            controller.window.setContentSize(NSSize(width: width, height: width == 720 ? 380 : 520))
            controller.window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            _ = try element("screenPicker", in: controller.window)
            _ = try element("phraseDescription", in: controller.window)
            _ = try element("phraseTarget", in: controller.window)
            _ = try element("phraseTone", in: controller.window)
            _ = try element("phraseSearch", in: controller.window)
            _ = try element("phraseOption-0", in: controller.window)
            _ = try element("phraseCopy-0", in: controller.window)
            let identifiers = descendants(controller.window).compactMap { attribute("accessibilityIdentifier", of: $0) as? String }
            #expect(!identifiers.contains("pairsMenu"))
            #expect(!identifiers.contains("historyToggle"))
            #expect(!identifiers.contains("sourcePane"))
            #expect(controller.registry.source?.acceptsFirstResponder == false)
            #expect(controller.window.frame.width <= CGFloat(width + 2))
            #expect(controller.window.frame.height <= CGFloat(width == 720 ? 380 : 520))
            try capture(controller.window, named: "finder-\(appearance)-\(width)-results")
        }
        #expect(!controller.window.isKeyWindow)
        #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost)
    }

    @Test func switchingScreensKeepsNativeTextSelectionAndIndependentUndoHistories() async throws {
        let app = try await makeApp()
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(150))
        let source = try #require(controller.registry.source)
        controller.window.makeFirstResponder(source)
        source.insertText("Translation draft", replacementRange: NSRange(location: 0, length: 0))
        source.breakUndoCoalescing()
        let selected = NSRange(location: 2, length: 5)
        source.setSelectedRange(selected)
        app.screen = .phraseFinder
        try await Task.sleep(for: .milliseconds(100))
        let description = try #require(descendants(controller.window).first { attribute("accessibilityIdentifier", of: $0) as? String == "phraseDescription" } as? PaneTextView)
        controller.window.makeFirstResponder(description)
        description.insertText("Finder draft", replacementRange: NSRange(location: 0, length: 0))
        description.breakUndoCoalescing()
        #expect(description.undoManager === app.finder.undoManager)
        #expect(controller.window.undoManager === app.finder.undoManager)
        app.screen = .translation
        try await Task.sleep(for: .milliseconds(100))
        #expect(controller.registry.source === source)
        #expect(source.selectedRange() == selected)
        #expect(controller.window.undoManager === app.translator.undoManager)
        app.screen = .phraseFinder
        try await Task.sleep(for: .milliseconds(100))
        #expect(description.string == "Finder draft")
        #expect(description.tryToPerform(Selector(("undo:")), with: nil))
        try await Task.sleep(for: .milliseconds(50))
        #expect(app.finder.query.isEmpty)
        #expect(app.translator.sourceText == "Translation draft")
        app.screen = .translation
        try await Task.sleep(for: .milliseconds(100))
        #expect(source.tryToPerform(Selector(("undo:")), with: nil))
        try await Task.sleep(for: .milliseconds(50))
        #expect(app.translator.sourceText.isEmpty)
    }

    @Test func theReboundPrimaryShortcutSearchesFromTheNativeDescriptionEditor() async throws {
        let provider = ControlledProvider()
        let app = try await makeApp(provider: provider)
        app.settings.bindings[.translate] = KeyCombo("k", [.command, .option])
        app.screen = .phraseFinder
        app.finder.query = "How do I wish someone well?"
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(150))
        let delegate = AppDelegate(app: app)
        let previousMenu = NSApp.mainMenu
        defer { NSApp.mainMenu = previousMenu }
        delegate.buildMainMenu()
        let description = try #require(controller.finderRegistry.source)
        controller.window.makeFirstResponder(description)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option],
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: controller.window.windowNumber, context: nil,
                                                characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40))
        #expect(NSApp.mainMenu?.performKeyEquivalent(with: event) == true)
        #expect(await eventually { provider.requests.count == 1 })
        #expect(app.finder.isSearching)
        #expect(app.translator.sourceText.isEmpty)
        app.finder.stop()
        #expect(!controller.window.isKeyWindow)
    }

    @Test func phraseFinderEmptySearchAndRecoveryStatesStayNativeAndPreserveTheDescription() async throws {
        let provider = ControlledProvider()
        let app = try await makeApp(provider: provider)
        app.screen = .phraseFinder
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.setContentSize(NSSize(width: 720, height: 380))
        controller.window.appearance = NSAppearance(named: .aqua)
        controller.window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(150))
        _ = try element("phraseExample-happy", in: controller.window)
        let search = try element("phraseSearch", in: controller.window)
        #expect(attribute("isAccessibilityEnabled", of: search) as? Bool == false)
        try capture(controller.window, named: "finder-light-720-empty")
        app.finder.query = "How do I wish someone a good meal?"
        app.performPrimaryAction()
        #expect(await eventually { provider.requests.count == 1 })
        try await Task.sleep(for: .milliseconds(50))
        let stop = try element("phraseSearch", in: controller.window)
        #expect(attribute("accessibilityLabel", of: stop) as? String == "Stop")
        try capture(controller.window, named: "finder-light-720-searching")
        provider.finish(0, error: LLMError.http(status: 503, message: "offline"))
        #expect(await eventually { app.finder.failure != nil })
        try await Task.sleep(for: .milliseconds(50))
        let retry = try element("phraseSearch", in: controller.window)
        #expect(attribute("accessibilityLabel", of: retry) as? String == "Retry")
        #expect(app.finder.query == "How do I wish someone a good meal?")
        try capture(controller.window, named: "finder-light-720-connection-error")
        app.performPrimaryAction()
        #expect(await eventually { provider.requests.count == 2 })
        provider.finish(1, error: LLMError.unauthorized)
        #expect(await eventually { app.finder.failure?.requiresSignIn == true })
        try await Task.sleep(for: .milliseconds(50))
        let signIn = try element("phraseSearch", in: controller.window)
        #expect(attribute("accessibilityLabel", of: signIn) as? String == "Sign in")
        try capture(controller.window, named: "finder-light-720-session-expired")
    }

    #if DEBUG
    @Test func visibleAISettingsRollsTodayOverWithoutAUsageWrite() async throws {
        let calendar = Calendar(identifier: .gregorian)
        let dayOne = Date(timeIntervalSince1970: 1_700_000_000)
        let dayTwo = try #require(calendar.date(byAdding: .day, value: 1, to: dayOne))
        let usage = try UsageStore(inMemory: true, calendar: calendar)
        let app = try await makeApp(usage: usage)
        usage.record(UsageObservation(model: "synthetic", report: .reported(try TokenUsage(inputTokens: 7, outputTokens: 3)),
                                      finishedAt: dayOne))
        var now = dayOne
        SettingsActivityProbe.usageNow = { now }
        let previousTab = SettingsTab.requested
        SettingsTab.requested = .ai
        let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 620),
                                    styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.close()
            SettingsTab.requested = previousTab
            SettingsActivityProbe.usageNow = nil
        }
        window.contentViewController = NSHostingController(rootView: SettingsView(app: app))
        window.showSettings(inBackground: true)
        try #require(await eventually { elementIfPresent("usage-total", in: window) != nil })
        let revision = usage.revision
        now = dayTwo
        await Task.detached { NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil) }.value
        try #require(await eventually { elementIfPresent("usage-empty", in: window) != nil })
        #expect(elementIfPresent("usage-total", in: window) == nil)
        #expect(usage.revision == revision)
    }

    @Test func closedSettingsDoesNotRepeatTrustChecksOrUsageFetches() async throws {
        let app = try await makeApp(usage: UsageStore(inMemory: true))
        let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let previousTab = SettingsTab.requested
        SettingsTab.requested = .shortcuts
        var trust = 0, usage = 0
        SettingsActivityProbe.onTrustCheck = { trust += 1 }
        SettingsActivityProbe.onUsageFetch = { usage += 1 }
        defer {
            SettingsActivityProbe.onTrustCheck = nil
            SettingsActivityProbe.onUsageFetch = nil
            SettingsTab.requested = previousTab
            window.close()
        }
        window.contentViewController = NSHostingController(rootView: SettingsView(app: app))
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(300))
        NotificationCenter.default.post(name: .selectSettingsTab, object: SettingsTab.ai)
        #expect(await eventually { usage > 0 })
        window.close()
        try await Task.sleep(for: .milliseconds(250))
        trust = 0
        usage = 0
        try await Task.sleep(for: .milliseconds(2300))
        print("Closed retained Settings (2.3 s): \(trust) trust polls, \(usage) usage fetches")
        #expect(trust == 0)
        #expect(usage == 0)

        window.showSettings(inBackground: true)
        #expect(await eventually { usage > 0 })
        #expect(trust == 0, "The Shortcuts page is inactive")
        NotificationCenter.default.post(name: .selectSettingsTab, object: SettingsTab.shortcuts)
        #expect(await eventually { trust > 0 })
        usage = 0
        try await Task.sleep(for: .milliseconds(100))
        app.usage?.record(UsageObservation(model: "synthetic", report: .notReported))
        try await Task.sleep(for: .milliseconds(100))
        #expect(usage == 0, "A usage update must not fetch a summary on the inactive AI page")
    }
    #endif

    @Test(arguments: ["light", "dark"])
    func aiSettingsRouteToAccountModelsAndLiveUsageWithoutInventingMissingCounts(appearance: String) async throws {
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let usage = try UsageStore(inMemory: true)
        let app = try await makeApp(usage: usage)
        await app.auth.refreshStatus()
        let previousTab = SettingsTab.requested
        SettingsTab.requested = .general
        defer { SettingsTab.requested = previousTab }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Tolk Settings"
        window.contentViewController = NSHostingController(rootView: SettingsView(app: app))
        window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        defer { window.close() }
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(150))
        let picker = try element("settingsTabs", in: window)
        let tabs = descendants(picker).filter { attribute("accessibilityRole", of: $0) as? String == "AXRadioButton" }
        #expect(tabs.count == 4)
        let frames = tabs.compactMap { (attribute("accessibilityFrame", of: $0) as? NSValue)?.rectValue }
        #expect(frames.count == 4)
        #expect(frames.allSatisfy { $0.width > 60 && $0.height >= 24 })
        #expect(try press(#require(tabs.last)))
        try await Task.sleep(for: .milliseconds(150))
        #expect(try press(#require(tabs.first)))
        try await Task.sleep(for: .milliseconds(50))
        NotificationCenter.default.post(name: .selectSettingsTab, object: SettingsTab.ai)
        try await Task.sleep(for: .milliseconds(150))
        let labels = descendants(window).compactMap { attribute("accessibilityLabel", of: $0) as? String }
        #expect(labels.contains("Sign in with ChatGPT…"))
        #expect(labels.contains("Live translation"))
        #expect(labels.contains("Phrase suggestions"))
        try capture(window, named: "ai-\(appearance)-account-models")
        try scrollToBottom(window)
        try await Task.sleep(for: .milliseconds(100))
        _ = try element("usage-empty", in: window)
        #expect(!descendants(window).contains { attribute("accessibilityIdentifier", of: $0) as? String == "usage-total" })
        usage.record(UsageObservation(model: "gpt-5.6-luna", report: .notReported))
        try await Task.sleep(for: .milliseconds(100))
        try scrollToBottom(window)
        try await Task.sleep(for: .milliseconds(100))
        _ = try element("usage-empty", in: window)
        let missing = try element("usage-unreported", in: window)
        #expect((attribute("accessibilityValue", of: missing) as? String)?.contains("1") == true)
        usage.record(UsageObservation(model: "gpt-5.6-luna", report: .reported(try TokenUsage(inputTokens: 100, outputTokens: 25, cachedInputTokens: 40, reasoningOutputTokens: 10))))
        usage.record(UsageObservation(model: "gpt-5.4-mini", report: .reported(try TokenUsage(inputTokens: 10, outputTokens: 5))))
        try await Task.sleep(for: .milliseconds(150))
        try scrollToBottom(window)
        try await Task.sleep(for: .milliseconds(100))
        let total = try element("usage-total", in: window)
        #expect(attribute("accessibilityValue", of: total) as? String == "140")
        let input = try element("usage-input", in: window)
        #expect(attribute("accessibilityValue", of: input) as? String == "110")
        let output = try element("usage-output", in: window)
        #expect(attribute("accessibilityValue", of: output) as? String == "30")
        let cached = try element("usage-cached", in: window)
        #expect((attribute("accessibilityValue", of: cached) as? String)?.contains("partial") == true)
        let modelCached = try element("usage-model-gpt-5.6-luna-cached", in: window)
        #expect((attribute("accessibilityValue", of: modelCached) as? String)?.contains("40") == true)
        let modelReasoning = try element("usage-model-gpt-5.6-luna-reasoning", in: window)
        #expect((attribute("accessibilityValue", of: modelReasoning) as? String)?.contains("10") == true)
        try capture(window, named: "ai-\(appearance)-usage")
        #expect(!window.isKeyWindow)
        #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost)
    }

    private func makeAlternativesApp() async throws -> (AppState, ControlledProvider) {
        let provider = ControlledProvider()
        let app = try await makeApp(provider: provider)
        app.translator.load(text: "Усе заспокоїлося.", source: .language("uk"), target: "en",
                            translation: "Everything has calmed down.")
        app.translator.requestPhraseAlternatives(selection: "Everything has calmed down.")
        try #require(await eventually { provider.requests.count == 1 })
        provider.finish(0, text: #"{"suggestions":[{"text":"Things have settled down.","note":"Нейтрально.","back":"Усе вляглося."},{"text":"Everything is back to normal.","note":"Розмовний вислів про повернення до звичного стану.","back":"Усе повернулося до норми."}]}"#)
        try #require(await eventually { if case .loaded = app.translator.suggestions { true } else { false } })
        return (app, provider)
    }

    @Test(arguments: ["light", "dark"])
    func refreshingOneAlternativeDoesNotPickItAndKeepsAnAccessibleRetry(appearance: String) async throws {
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let (app, provider) = try await makeAlternativesApp()
        var picked: PhraseSuggestion?
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Alternatives"
        window.contentViewController = NSHostingController(rootView: SuggestionsView(
            translator: app.translator, onPick: { picked = $0 }, onClose: {}))
        window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        defer { app.translator.dismissSuggestions(); window.close() }
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(150))
        let refresh = try element("suggestion-refresh-1", in: window)
        #expect(attribute("accessibilityLabel", of: refresh) as? String == "Another like this")
        let frame = try #require(attribute("accessibilityFrame", of: refresh) as? NSValue).rectValue
        #expect(frame.width >= 24 && frame.height >= 24, "Small glyphs must retain a usable target")
        #expect(try press(refresh))
        try #require(await eventually { provider.requests.count == 2 })
        #expect(app.translator.suggestionRefreshStates[1] == .loading)
        #expect(picked == nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(attribute("isAccessibilityEnabled", of: try element("suggestion-refresh-1", in: window)) as? Bool == false)
        try capture(window, named: "alternatives-\(appearance)-refreshing")
        provider.finish(1, error: LLMError.http(status: 503, message: "Temporarily unavailable"))
        try #require(await eventually { if case .failed = app.translator.suggestionRefreshStates[1] { true } else { false } })
        try await Task.sleep(for: .milliseconds(100))
        try capture(window, named: "alternatives-\(appearance)-retry")
        #expect(try press(element("suggestion-refresh-1", in: window)))
        try #require(await eventually { provider.requests.count == 3 })
        provider.finish(2, text: #"{"suggestions":[{"text":"Things are normal again.","note":"Розмовний, нейтральний вислів.","back":"Усе знову нормально."}]}"#)
        try #require(await eventually { app.translator.suggestionRefreshStates.isEmpty })
        try await Task.sleep(for: .milliseconds(100))
        #expect(picked == nil)
        #expect(app.translator.translation == "Everything has calmed down.")
        #expect(try press(element("suggestion-1", in: window)))
        #expect(picked?.text == "Things are normal again.")
        app.translator.requestTranslationAlternatives()
        try #require(await eventually { provider.requests.count == 4 })
        provider.finish(3, text: #"{"suggestions":[{"text":"Things have settled down.","note":"Нейтрально.","back":"Усе вляглося."}]}"#)
        try #require(await eventually { if case .loaded(.translation, _) = app.translator.suggestions { true } else { false } })
        try await Task.sleep(for: .milliseconds(100))
        _ = try element("suggestion-refresh-0", in: window)
        #expect(!window.isKeyWindow)
        #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost)
    }

    @Test(arguments: ["resign", "close", "tab change", "detach"])
    func shortcutRecordingEndsWhenItsWindowOrViewIsNoLongerActive(exit: String) throws {
        _ = Self.application
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let tabs = NSTabView(frame: window.contentView!.bounds)
        let shortcuts = NSTabViewItem(identifier: "shortcuts")
        let general = NSTabViewItem(identifier: "general")
        let button = ShortcutRecorderField.RecorderButton()
        shortcuts.view = NSView()
        shortcuts.view?.addSubview(button)
        general.view = NSView()
        tabs.addTabViewItem(shortcuts)
        tabs.addTabViewItem(general)
        window.contentView = tabs
        tabs.selectTabViewItem(shortcuts)
        try #require(button.window === window)
        button.performClick(nil)
        try #require(button.recording)

        switch exit {
        case "resign": NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        case "close": window.close()
        case "tab change": tabs.selectTabViewItem(general)
        default: button.removeFromSuperview()
        }
        #expect(!button.recording)
    }

    @Test func alternativesPopoverAnchorsDirectlyUnderSelectionBeforeAndAfterLoading() async throws {
        let provider = ControlledProvider()
        let app = try await makeApp(provider: provider)
        app.translator.load(text: "sss", source: .language("nl"), target: "en", translation: "sss")
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(150))

        let target = try #require(controller.registry.translation)
        target.setSelectedRange(NSRange(location: 0, length: 3))
        let selectionRect = target.selectionRect()
        let screenSelection = controller.window.convertToScreen(target.convert(selectionRect, to: nil))

        controller.presenter.present(from: target)
        defer { controller.presenter.close() }
        #expect(await eventually { provider.requests.count == 1 })
        try await Task.sleep(for: .milliseconds(100))

        let popoverWindow = try #require(NSApplication.shared.windows.first {
            $0 !== controller.window && $0.isVisible && $0.className.contains("Popover")
        })
        // Before the fix, uninitialized NSHostingController sizing pushed the popover ~240–280 pt below the selection.
        #expect(abs(popoverWindow.frame.maxY - screenSelection.minY) <= 32,
                "Loading popover drifted from selection: maxY=\(popoverWindow.frame.maxY), selection minY=\(screenSelection.minY)")

        provider.finish(0, text: #"{"suggestions":[{"text":"three S’s","note":"Neutral","back":"drie s’en"},{"text":"three lowercase s’s","note":"Specific","back":"drie kleine s’en"},{"text":"the letters sss","note":"Explicit","back":"de letters sss"},{"text":"a sequence of three s’s","note":"Sequence","back":"een reeks van drie s’en"}]}"#)
        try #require(await eventually { if case .loaded = app.translator.suggestions { true } else { false } })
        try await Task.sleep(for: .milliseconds(120))
        #expect(abs(popoverWindow.frame.maxY - screenSelection.minY) <= 32,
                "Loaded popover drifted from selection: maxY=\(popoverWindow.frame.maxY), selection minY=\(screenSelection.minY)")
        #expect(popoverWindow.frame.height > 200)
    }

    @Test func suggestionPopoverCanPickRowsBeyondSingleDigitShortcuts() async throws {
        let provider = ControlledProvider()
        let app = try await makeApp(provider: provider)
        app.translator.load(text: "Усе заспокоїлося.", source: .language("uk"), target: "en",
                            translation: "Everything has calmed down.")
        app.translator.requestPhraseAlternatives(selection: "Everything has calmed down.")
        try #require(await eventually { provider.requests.count == 1 })
        let suggestions = (1...10).map { ["text": "Alternative \($0)", "note": "", "back": ""] }
        let reply = try JSONEncoder().encode(["suggestions": suggestions])
        provider.finish(0, text: String(decoding: reply, as: UTF8.self))
        try #require(await eventually { if case .loaded = app.translator.suggestions { true } else { false } })

        var picked: PhraseSuggestion?
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: SuggestionsView(
            translator: app.translator, onPick: { picked = $0 }, onClose: {}))
        defer { window.close() }
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(150))
        #expect(try press(element("suggestion-9", in: window)))
        #expect(picked?.text == "Alternative 10")
    }

    @Test func wholeTranslationAlternativesOpenWithoutSelectionAnchorToTranslationPaneAndReplaceWithoutSmoothing() async throws {
        let provider = ControlledProvider()
        let app = try await makeApp(provider: provider)
        app.translator.load(text: "Привет, мир", source: .language("ru"), target: "nl", translation: "Hallo wereld")
        app.translator.undoManager.removeAllActions()
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(150))

        let source = try #require(controller.registry.source)
        let target = try #require(controller.registry.translation)
        source.setSelectedRange(NSRange(location: 0, length: 0))
        target.setSelectedRange(NSRange(location: 0, length: 0))

        let anchorRect = target.translationAnchorRect()
        let screenAnchor = controller.window.convertToScreen(target.convert(anchorRect, to: nil))

        controller.presenter.presentTranslationAlternatives(from: target)
        defer { controller.presenter.close() }
        #expect(await eventually { provider.requests.count == 1 })
        try await Task.sleep(for: .milliseconds(100))

        let popoverWindow = try #require(NSApplication.shared.windows.first {
            $0 !== controller.window && $0.isVisible && $0.className.contains("Popover")
        })
        #expect(abs(popoverWindow.frame.maxY - screenAnchor.minY) <= 32,
                "Loading popover drifted from translation text: maxY=\(popoverWindow.frame.maxY), anchor minY=\(screenAnchor.minY)")

        provider.finish(0, text: #"{"suggestions":[{"text":"Dag wereld","note":"Тепліше","back":"Добрий день, світе"},{"text":"Hoi wereld","note":"Неформально","back":"Привіт, світе"}]}"#)
        try #require(await eventually { if case .loaded(.translation, _) = app.translator.suggestions { true } else { false } })
        try await Task.sleep(for: .milliseconds(120))
        #expect(abs(popoverWindow.frame.maxY - screenAnchor.minY) <= 32)
        #expect(try press(element("suggestion-1", in: popoverWindow)))
        #expect(app.translator.translation == "Hoi wereld")
        #expect(!app.translator.isSmoothing)
        #expect(provider.requests.count == 1)
        try await Task.sleep(for: .milliseconds(100))
        _ = try element("undoEdit", in: controller.window)
        app.translator.undoManager.undo()
        #expect(app.translator.translation == "Hallo wereld")
    }

    @Test func suggestionPopoverFocusRestorationRespectsReopenClickAwayAndHistory() async throws {
        let provider = ControlledProvider()
        let app = try await makeApp(provider: provider)
        app.translator.load(text: "Привет, мир", source: .language("ru"), target: "nl", translation: "Hallo wereld")
        let controller = MainWindowController(app: app, autosaveName: nil, openSettings: {})
        defer { controller.window.close() }
        controller.window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(150))

        let source = try #require(controller.registry.source)
        let target = try #require(controller.registry.translation)

        // 1. Escape / plain close restores sourcePane when nothing else claimed focus (firstResponder == window).
        controller.window.makeFirstResponder(source)
        controller.presenter.presentTranslationAlternatives(from: target)
        try #require(await eventually { provider.requests.count == 1 })
        controller.window.makeFirstResponder(nil) // simulates window losing responder on popover close
        #expect(controller.window.firstResponder === controller.window)
        controller.presenter.close()
        try await Task.sleep(for: .milliseconds(50))
        #expect(controller.window.firstResponder === source)

        // 2. Click-away to translationPane must NOT yank focus back to sourcePane.
        controller.window.makeFirstResponder(source)
        controller.presenter.presentTranslationAlternatives(from: target)
        try #require(await eventually { provider.requests.count == 2 })
        controller.window.makeFirstResponder(target)
        controller.presenter.close()
        try await Task.sleep(for: .milliseconds(50))
        #expect(controller.window.firstResponder === target)

        // 3. Reopening while shown cancels pending focus-restore from the old popover and keeps the new popover open.
        controller.window.makeFirstResponder(source)
        controller.presenter.presentTranslationAlternatives(from: target)
        try #require(await eventually { provider.requests.count == 3 })
        controller.presenter.presentTranslationAlternatives(from: target)
        try #require(await eventually { provider.requests.count == 4 })
        try await Task.sleep(for: .milliseconds(80))
        let reopenedPopover = NSApplication.shared.windows.first {
            $0 !== controller.window && $0.isVisible && $0.className.contains("Popover")
        }
        #expect(reopenedPopover != nil)
        #expect(app.translator.suggestions == .loading(target: .translation))

        // 4. Opening History closes an open alternatives popover.
        app.showHistory = true
        try #require(await eventually { app.translator.suggestions == .idle })
        controller.presenter.close()
    }

    @Test func suggestionKeyboardNavigationResolvesReturnForListPickAndRefreshFocus() {
        #expect(SuggestionKeyboard.returnAction(focus: .list, selectedIndex: 1, count: 3) == .pick(1))
        #expect(SuggestionKeyboard.returnAction(focus: .pick(2), selectedIndex: 0, count: 3) == .pick(2))
        #expect(SuggestionKeyboard.returnAction(focus: .refresh(2), selectedIndex: 0, count: 3) == .refresh(2))
        #expect(SuggestionKeyboard.returnAction(focus: .list, selectedIndex: 0, count: 0) == nil)
        #expect(SuggestionKeyboard.shortcutRangeLabel(count: 1) == "1")
        #expect(SuggestionKeyboard.shortcutRangeLabel(count: 5) == "1–5")
        #expect(SuggestionKeyboard.shortcutRangeLabel(count: 12) == "1–9")
    }

    @Test func closingALoadedPopoverCancelsItsPendingRowRefresh() async throws {
        let (app, provider) = try await makeAlternativesApp()
        let presenter = SuggestionPresenter(translator: app.translator)
        app.translator.refreshSuggestion(at: 1)
        try #require(await eventually { provider.requests.count == 2 })
        presenter.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
        #expect(app.translator.suggestions == .idle)
        #expect(app.translator.suggestionRefreshStates.isEmpty)
        provider.finish(1, text: #"{"suggestions":[]}"#)
    }

    @Test(arguments: ["light", "dark"])
    func punctuationShortcutHasAnAccessibleRecorderInGlobalSettings(appearance: String) async throws {
        let app = try await makeApp()
        let previousTab = SettingsTab.requested
        SettingsTab.requested = .shortcuts
        defer { SettingsTab.requested = previousTab }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Tolk Shortcuts"
        window.contentViewController = NSHostingController(rootView: SettingsView(app: app))
        window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        defer { window.close() }
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(150))
        try scrollToBottom(window)
        try await Task.sleep(for: .milliseconds(80))
        _ = try element("punctuationShortcut", in: window)
        #expect(descendants(window).contains { attribute("accessibilityLabel", of: $0) as? String == "Fix punctuation in place" })
        #expect(!window.isKeyWindow)
        try capture(window, named: "punctuation-shortcut-\(appearance)")
    }

    private func press(_ element: NSObject) throws -> Bool {
        let action = NSSelectorFromString("accessibilityPerformPress")
        try #require(element.responds(to: action))
        // SwiftUI exposes this BOOL action without declaring the accessibility protocol.
        // NSObject.perform expects an object return and would use the wrong signature.
        typealias Press = @convention(c) (NSObject, Selector) -> Bool
        return unsafeBitCast(element.method(for: action), to: Press.self)(element, action)
    }

    private func scrollToBottom(_ window: NSWindow) throws {
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let root = try #require(window.contentView)
        let scroll = try #require(views(root).compactMap { $0 as? NSScrollView }.first {
            ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height
        })
        let document = try #require(scroll.documentView)
        let y = document.isFlipped ? max(0, document.frame.height - scroll.contentView.bounds.height) : 0
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func elementIfPresent(_ identifier: String, in window: NSWindow) -> NSObject? {
        descendants(window).first { attribute("accessibilityIdentifier", of: $0) as? String == identifier }
    }

    private func element(_ identifier: String, in window: NSWindow) throws -> NSObject {
        try #require(elementIfPresent(identifier, in: window),
                     "Missing accessible control: \(identifier)")
    }

    private func capture(_ window: NSWindow, named name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["TOLK_UI_EVIDENCE_DIR"] else { return }
        _ = try #require(CGPreflightScreenCaptureAccess(), "Screen recording is unavailable; never prompt during background checks")
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.appendingPathComponent("\(name).png").path]
        try capture.run()
        capture.waitUntilExit()
        #expect(capture.terminationStatus == 0)
        #expect(!window.isKeyWindow)
    }

    private func descendants(_ root: NSObject) -> [NSObject] {
        [root] + ((attribute("accessibilityChildren", of: root) as? [NSObject]) ?? []).flatMap(descendants)
    }

    // AppKit's private SwiftUI accessibility elements implement the getters without declaring the full protocol.
    private func attribute(_ name: String, of element: NSObject) -> Any? {
        guard element.responds(to: NSSelectorFromString(name)) else { return nil }
        return element.value(forKey: name)
    }
}
