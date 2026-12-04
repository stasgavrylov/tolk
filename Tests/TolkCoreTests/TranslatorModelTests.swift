import Foundation
import Testing
import TolkTestSupport
@testable import TolkCore

@MainActor @Suite struct TranslatorModelTests {
    func make(_ responder: @escaping @Sendable (LLMRequest) -> MockProvider.Reply = { _ in .init(chunks: ["Hal", "lo"]) })
        -> (TranslatorModel, MockProvider)
    {
        let settings = makeSettings()
        settings.debounceMilliseconds = 30
        let provider = MockProvider(responder: responder)
        let model = TranslatorModel(settings: settings, provider: provider)
        model.historySettleDelay = .milliseconds(30)
        return (model, provider)
    }

    @Test func debouncesTypingIntoOneStreamedRequest() async {
        let (m, p) = make()
        m.targetLanguage = "nl"
        m.sourceText = "При"
        m.sourceText = "Привіт"
        #expect(await eventually { m.translation == "Hallo" && !m.isTranslating })
        #expect(p.requests.count == 1)
        #expect(p.requests[0].input == "Привіт")
        #expect(p.requests[0].instructions.contains("from Ukrainian into Dutch"))
        #expect(m.detected?.code == "uk")
    }

    @Test func manualModeWaitsForTranslateNow() async throws {
        let (m, p) = make()
        m.settings.liveTranslation = false
        m.sourceText = "Привет"
        try await Task.sleep(for: .milliseconds(100))
        #expect(p.requests.isEmpty)
        m.translateNow()
        #expect(await eventually { m.translation == "Hallo" })
    }

    @Test func detectedEnglishSourceUsesTheRemainingDefaultPair() async {
        let (m, p) = make()
        m.targetLanguage = "en"
        m.sourceText = "Where is the nearest train station?"
        #expect(await eventually { !p.requests.isEmpty })
        // The first remaining default from EN is EN→UK.
        #expect(m.targetLanguage == "uk")
        #expect(m.targetWasAutoSwitched)
        #expect(p.requests[0].instructions.contains("into Ukrainian"))
        m.targetLanguage = "nl"
        #expect(!m.targetWasAutoSwitched)
    }

    @Test func autoSwitchedTargetClearsWhenSourceLanguageChangesOrTextClears() async {
        let (m, p) = make()
        m.targetLanguage = "en"
        m.sourceText = "Where is the nearest train station?"
        #expect(await eventually { !p.requests.isEmpty })
        #expect(m.targetLanguage == "uk")
        #expect(m.targetWasAutoSwitched)
        // Dutch does not collide with the Ukrainian target, so no second auto-switch occurs.
        m.sourceText = "Waar is het dichtstbijzijnde treinstation?"
        #expect(await eventually { p.requests.count == 2 })
        #expect(!m.targetWasAutoSwitched)

        m.targetLanguage = "en"
        #expect(await eventually { p.requests.count == 3 })
        m.sourceText = "Where is the nearest train station?"
        #expect(await eventually { p.requests.count == 4 })
        #expect(m.targetWasAutoSwitched)
        m.sourceText = ""
        #expect(!m.targetWasAutoSwitched)

        // Explicit source collision should not claim auto-detection switched the target.
        m.sourceLanguage = "en"
        m.targetLanguage = "en"
        m.sourceText = "Hello"
        #expect(await eventually { p.requests.count == 5 })
        #expect(!m.targetWasAutoSwitched)

        // In manual mode, pasting recognized text in a different language clears a stale auto-switched badge.
        m.settings.liveTranslation = false
        m.sourceText = ""
        m.sourceLanguage = nil
        m.targetLanguage = "en"
        let beforeManual = p.requests.count
        m.sourceText = "Where is the nearest train station?"
        m.translateNow()
        #expect(await eventually { p.requests.count == beforeManual + 1 })
        #expect(m.targetWasAutoSwitched)
        m.pasteRecognizedText("Waar is het dichtstbijzijnde treinstation?")
        #expect(!m.targetWasAutoSwitched)
        #expect(p.requests.count == beforeManual + 1)
    }

    @Test func toneIsStoredPerTargetAndRetranslates() async {
        let (m, p) = make()
        m.targetLanguage = "nl"
        m.sourceText = "Как дела?"
        #expect(await eventually { p.requests.count == 1 && !m.isTranslating })
        m.tone = .formal
        #expect(await eventually { p.requests.count == 2 })
        #expect(p.requests[1].instructions.contains("formal, polite"))
        m.targetLanguage = "en"
        #expect(m.tone == .auto)
        #expect(m.settings.tone(for: "nl") == .formal)
    }

    @Test func swapMovesFinishedTranslationIntoSourceAndRetranslates() async {
        let (m, p) = make { r in .init(chunks: [r.input == "Hallo" ? "\u{417}\u{434}\u{440}\u{430}\u{432}\u{441}\u{442}\u{432}\u{443}\u{439}" : "Hallo"]) }
        m.sourceLanguage = "ru"
        m.targetLanguage = "nl"
        m.sourceText = "Привет"
        #expect(await eventually { m.translation == "Hallo" && !m.isTranslating })
        m.swap()
        #expect(m.sourceText == "Hallo")
        #expect(m.sourceLanguage == "nl")
        #expect(m.targetLanguage == "ru")
        #expect(await eventually { m.translation == "\u{417}\u{434}\u{440}\u{430}\u{432}\u{441}\u{442}\u{432}\u{443}\u{439}" && !m.isTranslating })
        #expect(p.requests.count == 2)
        var recorded: [HistoryCandidate] = []
        m.recordHistory = { recorded.append($0) }
        m.commitHistory()
        #expect(recorded.map(\.sourceText) == ["Hallo"])
    }

    @Test func swapWithDetectPinsOldTargetWhenTranslationUnfinished() async {
        let (m, p) = make { _ in .init(chunks: ["slow"], delay: .seconds(5)) }
        m.settings.enabledLanguages.append(LanguageCatalog.russian)
        m.targetLanguage = "nl"
        m.sourceText = "Привет"
        #expect(await eventually { m.isTranslating })
        m.userEditedTranslation("Hoi")
        m.swap()
        #expect(m.sourceLanguage == "nl")
        #expect(m.targetLanguage == "ru")
        #expect(m.sourceText == "Hoi")
        #expect(await eventually { p.requests.count == 2 })
        #expect(p.requests[1].input == "Hoi")
    }

    @Test func swapBeforeAnyTranslationKeepsSourceTextAndSwapsLanguages() async {
        let (m, p) = make { _ in .init(chunks: ["slow"], delay: .seconds(5)) }
        m.sourceLanguage = "ru"
        m.targetLanguage = "nl"
        m.sourceText = "Привет"
        #expect(await eventually { m.isTranslating })
        m.swap()
        #expect(m.sourceText == "Привет")
        #expect(m.sourceLanguage == "nl")
        #expect(m.targetLanguage == "ru")
        #expect(await eventually { p.requests.count == 2 })
        #expect(p.requests[1].input == "Привет")
    }

    @Test func quickPairSetsLanguagesAndRetranslates() async {
        let (m, p) = make()
        m.settings.quickPairs = [LanguagePair(source: "en", target: "uk"), LanguagePair(source: "uk", target: "nl")]
        m.sourceText = "text"
        #expect(await eventually { p.requests.count == 1 && !m.isTranslating })
        m.applyQuickPair(1) // UK→NL in this custom list, independent of the factory ordering.
        #expect(m.sourceLanguage == "uk")
        #expect(m.targetLanguage == "nl")
        #expect(await eventually { p.requests.count == 2 })
        m.applyQuickPair(42)
        #expect(m.targetLanguage == "nl")
    }

    @Test func disabledQuickPairLeavesItsSlotInactiveWithoutMovingTheNextPair() {
        let (m, _) = make()
        m.settings.enabledLanguages = LanguageCatalog.all.filter { ["en", "nl"].contains($0.code) }
        m.settings.quickPairs = [.init(source: "en", target: "ru"), .init(source: nil, target: "nl")]
        m.sourceLanguage = "nl"
        m.targetLanguage = "en"
        m.applyQuickPair(0)
        #expect(m.sourceLanguage == "nl")
        #expect(m.targetLanguage == "en")
        m.applyQuickPair(1)
        #expect(m.sourceLanguage == nil)
        #expect(m.targetLanguage == "nl")
    }

    @Test func loadingKnownTranslationDuringStreamIsNotOverwrittenByTheCancelledStream() async {
        let (m, _) = make { _ in .init(chunks: ["late"], delay: .milliseconds(150)) }
        m.sourceLanguage = "ru"
        m.targetLanguage = "nl"
        m.sourceText = "\u{43a}\u{43e}\u{442}"
        #expect(await eventually { m.isTranslating })
        m.load(text: "\u{43f}\u{435}\u{441}", source: .language("ru"), target: "nl", translation: "hond")
        var recorded: [HistoryCandidate] = []
        m.recordHistory = { recorded.append($0) }
        try? await Task.sleep(for: .milliseconds(300))
        #expect(m.translation == "hond")
        m.commitHistory()
        #expect(recorded.map(\.translation) == ["hond"])
    }

    @Test func editingTranslationStopsTheStreamFromOverwritingIt() async {
        let (m, _) = make { _ in .init(chunks: ["late"], delay: .milliseconds(150)) }
        m.sourceLanguage = "ru"
        m.targetLanguage = "nl"
        m.sourceText = "\u{43a}\u{43e}\u{442}"
        #expect(await eventually { m.isTranslating })
        m.userEditedTranslation("mijn tekst")
        try? await Task.sleep(for: .milliseconds(300))
        #expect(m.translation == "mijn tekst")
        #expect(!m.isTranslating)
    }

    @Test func externalTextWithDetectIgnoresPinnedSource() async {
        let (m, p) = make()
        m.sourceLanguage = "ru"
        m.targetLanguage = "nl"
        m.load(text: "Where is the nearest train station?", source: .detect)
        #expect(m.sourceLanguage == nil)
        #expect(await eventually { !p.requests.isEmpty })
        #expect(m.detected?.code == "en")
        #expect(p.requests[0].instructions.contains("from English into Dutch"))
    }

    @Test func staleStreamDoesNotOverwriteNewerTranslation() async {
        let (m, _) = make { req in
            req.input == "first" ? .init(chunks: ["OLD"], delay: .milliseconds(300)) : .init(chunks: ["NEW"])
        }
        m.targetLanguage = "nl"
        m.sourceText = "first"
        #expect(await eventually { m.isTranslating })
        m.sourceText = "second"
        #expect(await eventually { m.translation == "NEW" })
        try? await Task.sleep(for: .milliseconds(400))
        #expect(m.translation == "NEW")
    }

    @Test func cancelledStaleRequestDoesNotEndNewerInFlightRequest() async throws {
        let (m, p) = make { req in
            .init(chunks: [req.input == "first" ? "OLD" : "NEW"], delay: .milliseconds(req.input == "first" ? 300 : 250))
        }
        m.targetLanguage = "nl"
        m.sourceText = "first"
        #expect(await eventually { p.requests.count == 1 })
        m.sourceText = "second"
        #expect(await eventually { p.requests.count == 2 })
        try await Task.sleep(for: .milliseconds(80))
        // The cancelled first stream has ended by now; the second is still running.
        #expect(m.isTranslating)
        #expect(await eventually { m.translation == "NEW" && !m.isTranslating })
    }

    @Test func errorsAreShownAndClearingTextResets() async {
        let (m, _) = make { _ in .init(chunks: [], error: LLMError.notSignedIn) }
        m.sourceText = "hello there"
        #expect(await eventually { m.errorMessage != nil })
        #expect(m.errorMessage?.contains("Not signed in") == true)
        m.sourceText = ""
        #expect(m.errorMessage == nil)
        #expect(m.translation == "")
    }

    @Test func historyRecordsOnlySettledTranslationsAndRespectsPause() async throws {
        let (m, _) = make()
        m.settings.enabledLanguages.append(LanguageCatalog.russian)
        var recorded: [HistoryCandidate] = []
        m.recordHistory = { recorded.append($0) }
        m.targetLanguage = "nl"
        m.sourceText = "Привет"
        #expect(await eventually { recorded.count == 1 })
        #expect(recorded[0] == HistoryCandidate(sourceText: "Привет", translation: "Hallo", sourceLanguage: "ru", targetLanguage: "nl", tone: .auto))
        m.settings.historyPaused = true
        m.sourceText = "Привет, мир"
        try await Task.sleep(for: .milliseconds(200))
        #expect(recorded.count == 1)
    }

    @Test func phraseSuggestionsUseStructuredRequestAndExcludeSelection() async throws {
        let json = #"{"suggestions":[{"text":"Hallo","note":"n","back":"b"},{"text":"Hoi","note":"неформально","back":"привет"}]}"#
        let (m, p) = make { req in req.format == nil ? .init(chunks: ["Hallo wereld"]) : .init(chunks: [json]) }
        m.sourceLanguage = "ru"
        m.targetLanguage = "nl"
        m.sourceText = "Привет, мир"
        #expect(await eventually { m.translation == "Hallo wereld" && !m.isTranslating })
        m.requestPhraseAlternatives(selection: " Hallo ")
        #expect(await eventually {
            if case .loaded = m.suggestions { true } else { false }
        })
        #expect(m.suggestions == .loaded(target: .phrase("Hallo"),
                                         items: [PhraseSuggestion(text: "Hoi", note: "неформально", back: "привет")]))
        let req = p.requests[1]
        #expect(req.format?.name == "suggestions")
        let fields = try JSONDecoder().decode([String: String].self, from: Data(req.input.utf8))
        #expect(fields == ["sourceText": "Привет, мир", "translation": "Hallo wereld", "selection": "Hallo"])
        #expect(req.instructions.contains("usage note in Russian"))
    }

    @Test func translationAlternativesRequestWholeTranslationAndExcludeCurrentOutput() async throws {
        let json = #"{"suggestions":[{"text":"Hallo wereld","note":"same","back":"привет мир"},{"text":"Dag wereld","note":"тепліше","back":"добрий день, світе"}]}"#
        let (m, p) = make { _ in .init(chunks: [json]) }
        m.load(text: "Привет, мир", source: .language("ru"), target: "nl", translation: "Hallo wereld")
        m.requestTranslationAlternatives()
        #expect(await eventually {
            if case .loaded = m.suggestions { true } else { false }
        })
        #expect(m.suggestions == .loaded(target: .translation,
                                         items: [PhraseSuggestion(text: "Dag wereld", note: "тепліше", back: "добрий день, світе")]))
        let req = try #require(p.requests.first)
        #expect(req.model == m.settings.suggestionsModel)
        #expect(req.format?.name == "suggestions")
        let fields = try JSONDecoder().decode([String: String].self, from: Data(req.input.utf8))
        #expect(fields == ["sourceText": "Привет, мир", "translation": "Hallo wereld"])
        #expect(req.instructions.contains("Russian"))
        #expect(req.instructions.contains("Dutch"))
    }

    @Test func translationAlternativesWorkWhenSourceLanguageWasNotDetected() async throws {
        let json = #"{"suggestions":[{"text":"Hey there","note":"Casual","back":"Hey"}]}"#
        let (m, p) = make { _ in .init(chunks: [json]) }
        m.load(text: "123", source: .detect, target: "en", translation: "Hello")
        #expect(m.effectiveSource == nil)
        m.requestTranslationAlternatives()
        #expect(await eventually {
            if case .loaded(.translation, let items) = m.suggestions { items.map(\.text) == ["Hey there"] } else { false }
        })
        let req = try #require(p.requests.first)
        #expect(req.instructions.contains("source text"))
    }

    @Test func translationAlternativesAreIgnoredWhenEmptyOrBusy() async throws {
        let (m, p) = make { _ in .init(chunks: ["Hallo"], delay: .milliseconds(200)) }
        m.requestTranslationAlternatives()
        #expect(m.suggestions == .idle)
        #expect(p.requests.isEmpty)

        m.settings.liveTranslation = false
        m.userEditedTranslation("Manual translation without source")
        #expect(!m.canSuggestAlternatives)
        m.requestTranslationAlternatives()
        #expect(m.suggestions == .idle)
        #expect(p.requests.isEmpty)

        m.load(text: "Привет", source: .language("ru"), target: "nl", translation: "Hallo")
        m.translateNow()
        try #require(await eventually { m.isTranslating && p.requests.count == 1 })
        m.requestTranslationAlternatives()
        #expect(m.suggestions == .idle)
        #expect(p.requests.count == 1)
        m.stop()
    }

    @Test func applyingTranslationAlternativeReplacesDirectlyWithoutSmoothingAndSupportsSingleUndoAndHistory() async {
        let (m, p) = make()
        var recorded: [HistoryCandidate] = []
        m.recordHistory = { recorded.append($0) }
        m.load(text: "Привет, мир", source: .language("ru"), target: "nl", translation: "Hallo wereld")
        m.undoManager.removeAllActions()
        let beforeRev = m.translationRevision

        m.applyTranslationAlternative(PhraseSuggestion(text: "Dag wereld", note: "тепліше", back: "привет"))

        #expect(m.translation == "Dag wereld")
        #expect(!m.isSmoothing)
        #expect(!m.translationIsPartial)
        #expect(m.translationRevision == beforeRev + 1)
        #expect(m.suggestions == .idle)
        #expect(p.requests.isEmpty)
        #expect(m.undoManager.canUndo)
        #expect(m.undoManager.undoActionName == "Replace Translation")
        #expect(await eventually { recorded.count == 1 })
        #expect(recorded[0].translation == "Dag wereld")

        m.undoManager.undo()
        #expect(m.translation == "Hallo wereld")
        #expect(!m.undoManager.canUndo)
        m.undoManager.redo()
        #expect(m.translation == "Dag wereld")
        #expect(p.requests.isEmpty)
    }

    @Test func restoringHistoryCanUndoBothPanesAndLanguagesWithoutRetranslating() {
        let (m, p) = make()
        m.settings.liveTranslation = false
        m.sourceLanguage = "en"
        m.targetLanguage = "nl"
        m.sourceText = "An unfinished draft"
        m.userEditedTranslation("Mijn eigen tekst")

        m.load(text: "Привет", source: .language("ru"), target: "en", translation: "Hello")
        #expect(m.sourceText == "Привет")
        #expect(m.translation == "Hello")
        #expect(m.undoManager.canUndo)
        m.undoManager.undo()

        #expect(m.sourceText == "An unfinished draft")
        #expect(m.translation == "Mijn eigen tekst")
        #expect(m.sourceLanguage == "en")
        #expect(m.targetLanguage == "nl")
        #expect(p.requests.isEmpty)
        m.undoManager.redo()
        #expect(m.sourceText == "Привет")
        #expect(m.translation == "Hello")
        #expect(p.requests.isEmpty)
    }

    @Test func replacementAndSmoothingAreOneUndoableEdit() async {
        let (m, p) = make { _ in .init(chunks: ["Hoi, wereld!"]) }
        m.load(text: "Привет, мир", source: .language("ru"), target: "nl", translation: "Hallo wereld")
        m.undoManager.removeAllActions()
        m.applySuggestion(.init(text: "Hoi", note: "", back: ""), range: NSRange(location: 0, length: 5))
        #expect(await eventually { !m.isSmoothing })
        #expect(m.translation == "Hoi, wereld!")
        #expect(m.undoManager.canUndo)
        m.undoManager.undo()
        #expect(m.translation == "Hallo wereld")
        #expect(!m.undoManager.canUndo)
        m.undoManager.redo()
        #expect(m.translation == "Hoi, wereld!")
        #expect(p.requests.count == 1)
    }

    @Test func undoWhileSmoothingPreventsLateCompletionFromChangingTheRestoredText() async {
        let (m, _) = make { _ in .init(chunks: ["late result"], delay: .milliseconds(150)) }
        m.load(text: "Привет", source: .language("ru"), target: "nl", translation: "Hallo")
        m.undoManager.removeAllActions()
        m.applySuggestion(.init(text: "Hoi", note: "", back: ""), range: NSRange(location: 0, length: 5))
        m.undoManager.undo()
        try? await Task.sleep(for: .milliseconds(250))
        #expect(m.translation == "Hallo")
        #expect(!m.isSmoothing)
    }

    @Test func restoringHistoryClearsTheFailureFromThePreviousRequest() async {
        let (m, _) = make { _ in .init(chunks: [], error: LLMError.unauthorized) }
        m.sourceText = "hello there"
        #expect(await eventually { m.errorMessage != nil })
        m.load(text: "Привет", source: .language("ru"), target: "nl", translation: "Hallo")
        #expect(m.errorMessage == nil)
    }

    @Test func editingSourceInManualModeCancelsAnOlderInFlightTranslation() async {
        let (m, _) = make { _ in .init(chunks: ["old result"], delay: .milliseconds(150)) }
        m.settings.liveTranslation = false
        m.sourceText = "first draft"
        m.translateNow()
        #expect(await eventually { m.isTranslating })
        m.sourceText = "new draft"
        try? await Task.sleep(for: .milliseconds(250))
        #expect(m.sourceText == "new draft")
        #expect(m.translation.isEmpty)
        #expect(!m.isTranslating)
    }

    @Test func expiredSessionOffersSignInInsteadOfRepeatingTheFailedRequest() async {
        let (m, p) = make { _ in .init(chunks: [], error: LLMError.unauthorized) }
        m.sourceText = "hello there"
        #expect(await eventually { m.errorMessage != nil })
        #expect(m.failure?.requiresSignIn == true)
        m.retryLastFailure()
        #expect(p.requests.count == 1)
        #expect(m.sourceText == "hello there")
    }

    @Test func failedSmoothingRetriesAdjustmentWithoutTranslatingTheSourceAgain() async {
        let (m, first) = make { _ in .init(chunks: [], error: LLMError.http(status: 503, message: "offline")) }
        m.load(text: "Привет, мир", source: .language("ru"), target: "nl", translation: "Hallo wereld")
        m.undoManager.removeAllActions()
        m.applySuggestion(.init(text: "Hoi", note: "", back: ""), range: NSRange(location: 0, length: 5))
        #expect(await eventually { m.errorMessage != nil })
        #expect(m.translation == "Hoi wereld")
        #expect(m.failure?.operation == .smoothing)
        let retry = MockProvider { _ in .init(chunks: ["Hoi, wereld!"]) }
        m.provider = retry
        m.retryLastFailure()
        #expect(await eventually { m.translation == "Hoi, wereld!" && !m.isSmoothing })
        #expect(m.failure == nil)
        #expect(first.requests.count == 1)
        #expect(retry.requests.count == 1)
        #expect(retry.requests.first?.input == first.requests.first?.input)
        m.undoManager.undo()
        #expect(m.translation == "Hallo wereld")
        #expect(!m.undoManager.canUndo)
    }

    @Test func stopPreservesPartialOutputWithoutRecordingItAsACompletedTranslation() async {
        let (m, _) = make { _ in .init(chunks: ["partial", " complete"], chunkDelay: .milliseconds(150)) }
        var recorded: [HistoryCandidate] = []
        m.recordHistory = { recorded.append($0) }
        m.sourceText = "hello there"
        #expect(await eventually { m.translation == "partial" })
        m.stop()
        try? await Task.sleep(for: .milliseconds(250))
        #expect(m.translation == "partial")
        #expect(!m.isTranslating)
        #expect(m.isStopped)
        m.commitHistory()
        #expect(recorded.isEmpty)
    }

    @Test func restoringHistoryRestoresItsToneAndUndoRecoversTheDraftTone() {
        let (m, p) = make()
        m.settings.liveTranslation = false
        m.targetLanguage = "nl"
        m.tone = .informal
        m.sourceText = "unfinished draft"
        m.load(text: "Привет", source: .language("ru"), target: "nl", translation: "Goedendag", tone: .formal)
        #expect(m.tone == .formal)
        m.undoManager.undo()
        #expect(m.tone == .informal)
        #expect(p.requests.isEmpty)
    }

    @Test func undoHistoryRestoresOnlyTheTonePreferencesThatTheRestoreChanged() {
        let (m, _) = make()
        m.settings.liveTranslation = false
        m.targetLanguage = "nl"
        m.settings.setTone(.informal, for: "nl")
        #expect(m.settings.tonePerTarget["en"] == nil)
        m.load(text: "Привет", source: .language("ru"), target: "en", translation: "Hello", tone: .formal)
        m.settings.setTone(.formal, for: "ru") // An unrelated settings change is not part of this undo.
        m.undoManager.undo()
        #expect(m.settings.tonePerTarget["en"] == nil)
        #expect(m.settings.tone(for: "en") == .auto)
        #expect(m.tone == .informal)
        #expect(m.settings.tone(for: "ru") == .formal)
        m.undoManager.redo()
        #expect(m.tone == .formal)
        #expect(m.settings.tone(for: "ru") == .formal)
    }

    @Test func copyIsUnavailableWhileTranslationOrSentenceAdjustmentIsRunning() async {
        let (m, _) = make { _ in .init(chunks: ["Hallo"], delay: .milliseconds(100)) }
        m.load(text: "Привет", source: .language("ru"), target: "nl", translation: "Hoi")
        #expect(m.canCopyTranslation)
        m.translateNow()
        #expect(!m.canCopyTranslation)
        #expect(await eventually { !m.isTranslating })
        #expect(m.canCopyTranslation)
        m.applySuggestion(.init(text: "Hoi", note: "", back: ""), range: NSRange(location: 0, length: 5))
        #expect(!m.canCopyTranslation)
        #expect(await eventually { !m.isSmoothing })
        #expect(m.canCopyTranslation)
    }

    @Test func directTranslationEditsAreCurrentAndAreSavedWithTheCurrentSource() {
        let (m, _) = make()
        var recorded: [HistoryCandidate] = []
        m.recordHistory = { recorded.append($0) }
        m.load(text: "Привет", source: .language("ru"), target: "nl", translation: "Hallo")
        m.userEditedTranslation("Hoi daar")
        #expect(m.translationIsCurrent)
        m.commitHistory()
        #expect(recorded.last?.sourceText == "Привет")
        #expect(recorded.last?.translation == "Hoi daar")
    }

    @Test func smoothingPreservesLiteralBrackets() async throws {
        let (m, p) = make { _ in .init(chunks: ["⟦Hoi⟧, wereld!"]) }
        m.load(text: "Привет, мир", source: .language("ru"), target: "nl", translation: "⟦Hallo⟧ wereld")
        m.applySuggestion(PhraseSuggestion(text: "Hoi", note: "", back: ""), range: NSRange(location: 1, length: 5))
        #expect(await eventually { !m.isSmoothing })
        #expect(m.translation == "⟦Hoi⟧, wereld!")
        let input = try #require(p.requests.last?.input)
        let fields = try JSONDecoder().decode([String: String].self, from: Data(input.utf8))
        #expect(fields == ["sourceText": "Привет, мир", "before": "⟦", "replacement": "Hoi", "after": "⟧ wereld"])
    }

    @Test func applyingSuggestionReplacesThenSmooths() async throws {
        let (m, p) = make { req in
            if req.instructions.contains("replaced one phrase") { return .init(chunks: ["Hoi, wereld!"]) }
            return .init(chunks: ["Hallo wereld"])
        }
        m.sourceLanguage = "ru"
        m.targetLanguage = "nl"
        m.sourceText = "Привет, мир"
        #expect(await eventually { m.translation == "Hallo wereld" && !m.isTranslating })
        m.applySuggestion(PhraseSuggestion(text: "Hoi", note: "", back: ""), range: NSRange(location: 0, length: 5))
        #expect(m.translation == "Hoi wereld")
        #expect(m.isSmoothing)
        #expect(await eventually { m.translation == "Hoi, wereld!" && !m.isSmoothing })
        let input = try #require(p.requests.last?.input)
        let fields = try JSONDecoder().decode([String: String].self, from: Data(input.utf8))
        #expect(fields == ["sourceText": "Привет, мир", "before": "", "replacement": "Hoi", "after": " wereld"])
    }
}
