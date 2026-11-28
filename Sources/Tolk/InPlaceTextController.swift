import Foundation
import TolkCore

/// One pending in-place action across translation and punctuation, so they cannot paste over each other.
@MainActor
final class InPlaceTextController {
    enum Operation { case translation, punctuation }
    enum Feedback: Equatable { case working(String), message(String), error(String), hidden }
    struct Selection {
        let text: String
        let isCurrent: @MainActor () -> Bool
        let replace: @MainActor (String) async throws -> Bool
    }

    private let app: AppState
    private let capture: @MainActor () async -> Selection?
    private let feedback: (Feedback) -> Void
    private var task: Task<Void, Never>?
    private var generation = 0

    init(app: AppState, capture: @escaping @MainActor () async -> Selection?, feedback: @escaping (Feedback) -> Void) {
        self.app = app
        self.capture = capture
        self.feedback = feedback
    }

    @discardableResult
    func perform(_ operation: Operation) -> Task<Void, Never> {
        task?.cancel()
        generation += 1
        let session = generation
        let task = Task { [weak self] in
            guard let self else { return }
            defer { if generation == session { self.task = nil } }
            do {
                try Task.checkCancellation()
                let captured = await capture()
                try Task.checkCancellation()
                guard let selection = captured, !selection.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    feedback(.error("No text selected"))
                    return
                }
                guard selection.isCurrent() else {
                    feedback(.error("Could not verify the original selection. Nothing was replaced."))
                    return
                }
                let result: String
                var translationPlan: TranslationPlan?
                switch operation {
                case .punctuation:
                    feedback(.working("Fixing punctuation…"))
                    result = try await PunctuationCorrector.correct(selection.text, model: app.settings.liveModel,
                                                                   using: app.translator.provider)
                case .translation:
                    let plan = TranslationPlanner.plan(text: selection.text, source: nil,
                                                       target: app.translator.targetLanguage, settings: app.settings)
                    translationPlan = plan
                    feedback(.working("Translating \(plan.source?.shortLabel ?? "…") → \(plan.target.shortLabel)…"))
                    let translated = try await app.translator.provider.complete(plan.request)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !translated.isEmpty else { throw LLMError.invalidResponse("The translation was empty. Nothing was replaced.") }
                    let leading = String(selection.text.prefix { $0.isWhitespace })
                    let trailing = String(selection.text.reversed().prefix { $0.isWhitespace }.reversed())
                    result = leading + translated + trailing
                }
                try Task.checkCancellation()
                guard generation == session else { return }
                if operation == .punctuation, result == selection.text {
                    feedback(.message("No punctuation changes"))
                    return
                }
                guard selection.isCurrent() else {
                    notPasted(result, selection: selection, plan: translationPlan)
                    return
                }
                let pasted: Bool
                do {
                    pasted = try await selection.replace(result)
                } catch let error as SelectionService.ClipboardError {
                    if error == .restoreFailed(pastePosted: true) {
                        if let plan = translationPlan { recordTranslation(result, text: selection.text, plan: plan) }
                        if generation == session { feedback(.error(error.localizedDescription)) }
                    } else if generation == session, !Task.isCancelled {
                        notPasted(result, selection: selection, plan: translationPlan, reason: error.localizedDescription)
                    }
                    return
                }
                // A paste that already happened still belongs in history if a newer action starts during clipboard restoration.
                if pasted, let plan = translationPlan { recordTranslation(result, text: selection.text, plan: plan) }
                guard generation == session, !Task.isCancelled else { return }
                if pasted { feedback(.hidden) }
                else { notPasted(result, selection: selection, plan: translationPlan) }
            } catch {
                guard generation == session else { return }
                feedback(Task.isCancelled ? .hidden : .error(error.localizedDescription))
            }
        }
        self.task = task
        return task
    }

    private func notPasted(_ result: String, selection: Selection, plan: TranslationPlan?, reason: String? = nil) {
        if let plan {
            app.loadTranslation(text: selection.text, source: plan.source.map { .language($0.code) } ?? .detect,
                                target: plan.target.code, translation: result.trimmingCharacters(in: .whitespacesAndNewlines))
            feedback(.error(reason.map { $0 + " Translation is in Tolk." }
                ?? "Not pasted: the original selection changed. The translation is in the Tolk window."))
        } else {
            feedback(.error(reason ?? "Not replaced: the original selection changed or could not be confirmed."))
        }
    }

    private func recordTranslation(_ result: String, text: String, plan: TranslationPlan) {
        guard !app.settings.historyPaused, let history = app.history else { return }
        do {
            try history.record(HistoryCandidate(sourceText: text, translation: result.trimmingCharacters(in: .whitespacesAndNewlines),
                                                sourceLanguage: plan.source?.code ?? "", targetLanguage: plan.target.code, tone: plan.tone))
            app.historyChanged()
        } catch {
            app.historyError = "Could not save history: \(error.localizedDescription)"
        }
    }
}
