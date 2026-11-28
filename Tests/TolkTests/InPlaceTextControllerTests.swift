import AppKit
import Testing
import TolkCore
import TolkTestSupport
@testable import Tolk

@MainActor @Suite struct InPlaceTextControllerTests {
    private func makeApp(provider: any LLMProvider) throws -> AppState {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "tolk-in-place-tests-\(UUID().uuidString)")!)
        settings.liveTranslation = false
        settings.liveModel = ModelChoice(model: "inline-test", effort: "low")
        return AppState(settings: settings, auth: AuthController(manager: AuthManager(store: InMemoryCredentialStore())),
                        provider: provider, history: try HistoryStore(inMemory: true))
    }

    @MainActor private final class Field {
        var text: String
        var valid = true
        var canReplace = true
        var pasteAttempts = 0
        init(_ text: String = "Hello world") { self.text = text }
        var selection: InPlaceTextController.Selection {
            let captured = text
            return .init(text: captured, isCurrent: { self.valid && self.text == captured }, replace: { result in
                self.pasteAttempts += 1
                guard self.canReplace else { return false }
                self.text = result
                return true
            })
        }
    }

    @Test func punctuationUsesTheLiveModelWithoutTouchingDraftsToneDirectionOrHistory() async throws {
        let provider = ControlledProvider()
        let app = try makeApp(provider: provider)
        app.translator.load(text: "Unfinished draft", source: .language("en"), target: "nl", translation: "Saved result", tone: .formal)
        app.screen = .phraseFinder
        let field = Field("Привіт друже Як справи")
        var feedback: [InPlaceTextController.Feedback] = []
        let controller = InPlaceTextController(app: app, capture: { field.selection }, feedback: { feedback.append($0) })
        let task = controller.perform(.punctuation)
        try #require(await eventually { provider.requests.count == 1 })
        #expect(provider.requests[0].model == ModelChoice(model: "inline-test", effort: "low"))
        #expect(provider.requests[0].format?.name == "punctuation_correction")
        provider.finish(0, text: #"{"correctedText":"Привіт, друже! Як справи?"}"#)
        await task.value
        #expect(field.text == "Привіт, друже! Як справи?")
        #expect(app.translator.sourceText == "Unfinished draft")
        #expect(app.translator.translation == "Saved result")
        #expect(app.translator.targetLanguage == "nl")
        #expect(app.translator.tone == .formal)
        #expect(app.screen == .phraseFinder)
        #expect(try app.history?.entries().isEmpty == true)
        #expect(feedback.last == .hidden)
    }

    @Test func alreadyCorrectTextDoesNotTouchTheClipboardOrPaste() async throws {
        let provider = MockProvider { _ in .init(chunks: [#"{"correctedText":"Hello, world!"}"#]) }
        let app = try makeApp(provider: provider)
        let field = Field("Hello, world!")
        var feedback: [InPlaceTextController.Feedback] = []
        let controller = InPlaceTextController(app: app, capture: { field.selection }, feedback: { feedback.append($0) })
        await controller.perform(.punctuation).value
        #expect(field.text == "Hello, world!")
        #expect(field.pasteAttempts == 0)
        guard case .message = feedback.last else { Issue.record("No-change feedback must not report an error"); return }
    }

    @Test(arguments: [#"{"correctedText":"Hi, world!"}"#, "not JSON"])
    func badCorrectionsPreserveSelectionAndReportFailure(response: String) async throws {
        let provider = MockProvider { _ in .init(chunks: [response]) }
        let app = try makeApp(provider: provider)
        let field = Field()
        var feedback: [InPlaceTextController.Feedback] = []
        let controller = InPlaceTextController(app: app, capture: { field.selection }, feedback: { feedback.append($0) })
        await controller.perform(.punctuation).value
        #expect(field.text == "Hello world")
        #expect(field.pasteAttempts == 0)
        guard case .error = feedback.last else { Issue.record("Rejected corrections must report failure"); return }
    }

    @Test func signInFailurePreservesTheOriginalSelection() async throws {
        let provider = MockProvider { _ in .init(chunks: [], error: LLMError.unauthorized) }
        let app = try makeApp(provider: provider)
        let field = Field()
        var feedback: [InPlaceTextController.Feedback] = []
        let controller = InPlaceTextController(app: app, capture: { field.selection }, feedback: { feedback.append($0) })
        await controller.perform(.punctuation).value
        #expect(field.text == "Hello world")
        #expect(field.pasteAttempts == 0)
        guard case .error(let message) = feedback.last else { Issue.record("Sign-in recovery must remain visible"); return }
        #expect(message.contains("Sign in"))
    }

    @Test func changedSelectionIsNeverPastedOverOrLoadedIntoTranslationForPunctuation() async throws {
        let provider = ControlledProvider()
        let app = try makeApp(provider: provider)
        let field = Field()
        let controller = InPlaceTextController(app: app, capture: { field.selection }, feedback: { _ in })
        let task = controller.perform(.punctuation)
        try #require(await eventually { provider.requests.count == 1 })
        field.valid = false
        field.text = "The user's newer text"
        provider.finish(0, text: #"{"correctedText":"Hello, world!"}"#)
        await task.value
        #expect(field.text == "The user's newer text")
        #expect(field.pasteAttempts == 0)
        #expect(app.translator.sourceText.isEmpty)
        #expect(app.translator.translation.isEmpty)
    }

    @Test func missingOrUnverifiableSelectionDoesNotStartANetworkRequest() async throws {
        let provider = MockProvider()
        let app = try makeApp(provider: provider)
        let missing = InPlaceTextController(app: app, capture: { nil }, feedback: { _ in })
        await missing.perform(.punctuation).value
        let field = Field()
        field.valid = false
        let unverified = InPlaceTextController(app: app, capture: { field.selection }, feedback: { _ in })
        await unverified.perform(.punctuation).value
        #expect(provider.requests.isEmpty)
        #expect(field.pasteAttempts == 0)
    }

    @Test(arguments: [InPlaceTextController.Operation.translation, .punctuation])
    func newerActionsCancelOldResultsWithoutClearingTheirProgress(operation: InPlaceTextController.Operation) async throws {
        let provider = ControlledProvider()
        let app = try makeApp(provider: provider)
        let field = Field()
        var feedback: [InPlaceTextController.Feedback] = []
        let controller = InPlaceTextController(app: app, capture: { field.selection }, feedback: { feedback.append($0) })
        let old = controller.perform(operation)
        try #require(await eventually { provider.requests.count == 1 })
        let current = controller.perform(.punctuation)
        try #require(await eventually { provider.requests.count == 2 })
        let pendingFeedback = feedback.last
        provider.finish(0, text: operation == .translation ? "Hallo wereld" : #"{"correctedText":"Hello, world."}"#)
        await old.value
        #expect(field.text == "Hello world")
        #expect(field.pasteAttempts == 0)
        #expect(feedback.last == pendingFeedback)
        provider.finish(1, text: #"{"correctedText":"Hello, world!"}"#)
        await current.value
        #expect(field.text == "Hello, world!")
        #expect(field.pasteAttempts == 1)
        #expect(feedback.last == .hidden)
        #expect(try app.history?.entries().isEmpty == true)
    }

    @Test func cancellingWhileReadingSelectionCannotStartAnOldRequest() async throws {
        let provider = MockProvider { _ in .init(chunks: [#"{"correctedText":"Hello, world!"}"#]) }
        let app = try makeApp(provider: provider)
        let field = Field()
        var captures: [CheckedContinuation<InPlaceTextController.Selection?, Never>] = []
        let controller = InPlaceTextController(app: app, capture: {
            await withCheckedContinuation { captures.append($0) }
        }, feedback: { _ in })
        let old = controller.perform(.translation)
        try #require(await eventually { captures.count == 1 })
        let current = controller.perform(.punctuation)
        try #require(await eventually { captures.count == 2 })
        captures[1].resume(returning: field.selection)
        await current.value
        captures[0].resume(returning: field.selection)
        await old.value
        #expect(provider.requests.count == 1)
        #expect(provider.requests[0].format?.name == "punctuation_correction")
        #expect(field.text == "Hello, world!")
    }

    @Test func translationStillPreservesWhitespaceAndRecordsItsSuccessfulReplacement() async throws {
        let provider = MockProvider { _ in .init(chunks: [" Hallo wereld \n"]) }
        let app = try makeApp(provider: provider)
        app.translator.targetLanguage = "nl"
        let field = Field(" \tHello world\n")
        let controller = InPlaceTextController(app: app, capture: { field.selection }, feedback: { _ in })
        await controller.perform(.translation).value
        #expect(field.text == " \tHallo wereld\n")
        #expect(try app.history?.entries().first?.translation == "Hallo wereld")
        #expect(app.historyRevision == 1)
    }

    @Test func unpastedTranslationsRemainAvailableInTolkWithoutAddingHistory() async throws {
        let provider = ControlledProvider()
        let app = try makeApp(provider: provider)
        app.translator.targetLanguage = "nl"
        let field = Field()
        let controller = InPlaceTextController(app: app, capture: { field.selection }, feedback: { _ in })
        let task = controller.perform(.translation)
        try #require(await eventually { provider.requests.count == 1 })
        field.valid = false
        provider.finish(0, text: "Hallo wereld")
        await task.value
        #expect(field.text == "Hello world")
        #expect(app.translator.sourceText == "Hello world")
        #expect(app.translator.translation == "Hallo wereld")
        #expect(try app.history?.entries().isEmpty == true)
    }

    @Test(arguments: [false, true])
    func clipboardFailuresKeepUnpastedTranslationsAndExplainWhatFailed(refuseBackup: Bool) async throws {
        let app = try makeApp(provider: MockProvider { _ in .init(chunks: ["Hallo wereld"]) })
        app.translator.targetLanguage = "nl"
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original", forType: .string)
        var feedback: [InPlaceTextController.Feedback] = []
        let controller = InPlaceTextController(app: app, capture: {
            .init(text: "Hello world", isCurrent: { true }, replace: { result in
                try await SelectionService.paste(result, on: board, whenCurrent: { true },
                    restoreFormat: { item, type, data in !refuseBackup && item.setData(data, forType: type) },
                    writeRestore: { _, _ in false }, post: { false })
            })
        }, feedback: { feedback.append($0) })
        await controller.perform(.translation).value
        #expect(app.translator.sourceText == "Hello world")
        #expect(app.translator.translation == "Hallo wereld")
        #expect(try app.history?.entries().isEmpty == true)
        guard case .error(let message) = feedback.last else { Issue.record("Expected clipboard feedback"); return }
        #expect(message.contains(refuseBackup ? "Clipboard backup failed." : "Clipboard restore failed."))
        #expect(message.contains("Translation is in Tolk."))
        #expect(!message.contains("selection changed"))

        let application = NSApplication.shared
        let existingWindows = Set(application.windows.map(ObjectIdentifier.init))
        let hud = HUD()
        defer { hud.hide() }
        hud.show(message, isError: true, sticky: true)
        let panel = try #require(application.windows.first {
            $0 is NSPanel && !existingWindows.contains(ObjectIdentifier($0))
        })
        #expect(panel.isVisible)
        let content = try #require(panel.contentView)
        content.layoutSubtreeIfNeeded()
        let label = try #require(content.subviews.compactMap { $0 as? NSTextField }.first)
        #expect(label.stringValue == message)
        let requiredWidth = label.intrinsicContentSize.width
        let availableWidth = min(label.frame.maxX, content.bounds.maxX) - label.frame.minX
        print("Clipboard recovery HUD: \(requiredWidth) pt needed, \(availableWidth) pt visible, \(panel.frame.width) pt panel")
        #expect(requiredWidth <= availableWidth)
        #expect(panel.frame.width <= 520)
    }

    @Test func aLastMomentPasteRefusalDoesNotRecordASuccess() async throws {
        let provider = MockProvider { _ in .init(chunks: [#"{"correctedText":"Hello, world!"}"#]) }
        let app = try makeApp(provider: provider)
        let field = Field()
        field.canReplace = false
        var feedback: [InPlaceTextController.Feedback] = []
        let controller = InPlaceTextController(app: app, capture: { field.selection }, feedback: { feedback.append($0) })
        await controller.perform(.punctuation).value
        #expect(field.text == "Hello world")
        #expect(try app.history?.entries().isEmpty == true)
        guard case .error = feedback.last else { Issue.record("A refused paste must not report success"); return }
    }
}
