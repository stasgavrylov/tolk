import SwiftUI
import TolkCore

struct PhraseFinderView: View {
    @Bindable var app: AppState
    let registry: PaneRegistry
    let openSettings: () -> Void
    @State private var copiedText: String?
    @State private var copyFeedback: String?

    private var finder: PhraseFinderModel { app.finder }
    private var enabled: Bool { app.screen == .phraseFinder }

    var body: some View {
        VStack(spacing: 0) {
            composer
            Divider()
            results.frame(maxWidth: .infinity, maxHeight: .infinity).background(EditorPalette.result)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: copyFeedback) {
            guard copyFeedback != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            copyFeedback = nil
            copiedText = nil
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                PaneEditor(pane: .source, text: finder.query, interactionEnabled: enabled, undoManager: finder.undoManager,
                           placeholder: "Describe a word, a feeling, or a situation…", fontSize: 16.5,
                           textInset: NSSize(width: 10, height: 9), accessibilityLabel: "What would you like to say?",
                           accessibilityIdentifier: "phraseDescription", registry: registry, onChange: { finder.query = $0 })
                    .frame(height: 58)
                Divider().opacity(0.55)
                ViewThatFits(in: .horizontal) {
                    composerControls(compact: false)
                    composerControls(compact: true)
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color(nsColor: .separatorColor)))

            HStack(spacing: 7) {
                if finder.isSearching { ProgressView().controlSize(.small) }
                Text(copyFeedback ?? status)
                    .font(.system(size: 12)).foregroundStyle(finder.failure == nil ? Color.secondary : Color.red)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    .help(finder.failure?.message ?? "")
                    .accessibilityIdentifier("phraseStatus")
            }
            .frame(minHeight: 16, alignment: .leading)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func composerControls(compact: Bool) -> some View {
        HStack(spacing: 8) {
            if !compact {
                Text("In").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Menu {
                Picker("Phrase language", selection: Binding(get: { finder.targetLanguage }, set: { finder.targetLanguage = $0 })) {
                    ForEach(app.settings.enabledLanguages) { Text($0.name).tag($0.code) }
                }.pickerStyle(.inline)
            } label: { Text(app.settings.language(finder.targetLanguage).name).fontWeight(.semibold) }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .font(.system(size: 12.5))
            .accessibilityLabel("Phrase language: \(app.settings.language(finder.targetLanguage).name)")
            .accessibilityIdentifier("phraseTarget")

            ToneSegmentedControl(selection: Binding(get: { finder.tone }, set: { finder.tone = $0 }),
                                 identifier: "phraseTone")

            Spacer(minLength: 4)

            if !compact, let shortcut = app.settings.bindings[.translate] {
                Text(shortcut.displayString).font(.system(size: 11.5)).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            Button(searchTitle) {
                if app.primaryActionRequiresSignIn { openSettings() }
                else { app.performPrimaryAction() }
            }
            .buttonStyle(.borderedProminent).controlSize(.small)
            .disabled(!finder.canSearch && !finder.isSearching)
            .accessibilityIdentifier("phraseSearch")
        }
    }

    private var results: some View {
        VStack(spacing: 0) {
            if let result = finder.result {
                HStack {
                    Text(finder.resultIsCurrent ? "Suggestions" : "Previous suggestions").fontWeight(.semibold)
                    Spacer()
                    Text("\(result.items.count) expressions · \(app.settings.language(result.targetLanguage).name)")
                        .foregroundStyle(.secondary)
                }
                .font(.system(size: 12)).padding(.horizontal, 18).padding(.top, 12).padding(.bottom, 6)
                if result.items.isEmpty {
                    emptyMessage("No fitting expressions", detail: "Try adding what you mean or who you’re speaking to.")
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(result.items.enumerated()), id: \.element.id) { index, phrase in
                                if index > 0 { Divider() }
                                phraseRow(phrase, index: index, targetLanguage: result.targetLanguage)
                            }
                        }.padding(.horizontal, 18)
                    }
                    .accessibilityIdentifier("phraseResults")
                }
            } else if finder.isSearching {
                emptyMessage("Finding expressions…", detail: "Your options will appear here.")
            } else if finder.failure != nil {
                emptyMessage("Your description is still here", detail: "Use the action above to continue.")
            } else if finder.isStopped {
                emptyMessage("Search stopped", detail: "Edit your description or find again when you’re ready.")
            } else {
                VStack(spacing: 8) {
                    Text("What are you trying to express?").font(.system(size: 16, weight: .medium))
                    Text("Describe it in your own words, in any language. You don’t need to know the phrase already.")
                        .font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                    HStack(spacing: 14) {
                        example("Happy for someone", query: "How do I say I’m very happy for someone?", id: "happy")
                        example("Good meal", query: "How do I wish someone a good meal?", id: "meal")
                        example("Get well", query: "How do I wish someone to get well?", id: "well")
                    }
                    .padding(.top, 7).font(.system(size: 12))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding(18)
            }
        }
    }

    private func phraseRow(_ phrase: PhraseSuggestion, index: Int, targetLanguage: String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(phrase.text).font(.system(size: 19, weight: .medium)).textSelection(.enabled)
                    .accessibilityIdentifier("phraseOption-\(index)")
                Text(phrase.note).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                Button("Translate") {
                    app.loadTranslation(text: phrase.text, source: .language(targetLanguage))
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .help("Open this phrase in Translate")
                .accessibilityLabel("Translate \(phrase.text)")
                .accessibilityIdentifier("phraseTranslate-\(index)")

                Button {
                    let copied = app.copyPhrase(phrase)
                    copiedText = copied ? phrase.text : nil
                    copyFeedback = copied ? "Phrase copied" : "Clipboard unavailable. Select the phrase and use Copy."
                } label: {
                    let isCopied = copiedText == phrase.text
                    Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(isCopied ? EditorPalette.accent : Color(nsColor: .controlBackgroundColor),
                                    in: RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(isCopied ? EditorPalette.accentForeground : Color.primary)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isCopied ? Color.clear : Color(nsColor: .separatorColor)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy \(phrase.text)")
                .accessibilityIdentifier("phraseCopy-\(index)")
            }
        }
        .padding(.vertical, 11)
    }

    private func emptyMessage(_ title: String, detail: String) -> some View {
        VStack(spacing: 7) {
            Text(title).font(.system(size: 16, weight: .medium))
            Text(detail).font(.system(size: 13)).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center).padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func example(_ title: String, query: String, id: String) -> some View {
        Button(title) {
            guard let editor = registry.source else { return }
            editor.breakUndoCoalescing()
            editor.insertText(query, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            editor.breakUndoCoalescing()
            registry.focusEditor()
        }
        .buttonStyle(.borderless).accessibilityIdentifier("phraseExample-\(id)")
    }

    private var searchTitle: String {
        if finder.isSearching { return "Stop" }
        if let failure = finder.failure { return failure.requiresSignIn ? "Sign in" : "Retry" }
        return "Find phrases"
    }

    private var status: String {
        if finder.isSearching { return "Finding expressions…" }
        if let failure = finder.failure {
            return failure.requiresSignIn ? "Sign in to continue. Your description is still here."
                : "Couldn’t find expressions. Your description and previous suggestions are kept."
        }
        if finder.isStopped { return "Search stopped. Find again when you’re ready." }
        if finder.result != nil && !finder.resultIsCurrent { return "Description or preferences changed. Find again to update the suggestions." }
        return "Describe it in any language. The options will be in \(app.settings.language(finder.targetLanguage).name)."
    }
}
