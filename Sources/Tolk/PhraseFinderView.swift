import AppKit
import KeyboardShortcuts
import SwiftUI
import TolkCore

struct PhraseFinderView: View {
    @Bindable var app: AppState
    let registry: PaneRegistry
    let openSettings: () -> Void
    var isGlobalCommandTAssigned: () -> Bool = {
        KeyboardShortcuts.Name.isAssigned(.init(.t, modifiers: .command))
    }
    @State private var selectedIndex = 0
    @State private var copiedText: String?
    @State private var copyFeedback: String?
    @State private var globalCommandTAssigned = false
    @FocusState private var resultsFocused: Bool

    private var finder: PhraseFinderModel { app.finder }
    private var enabled: Bool { app.screen == .phraseFinder }
    private var items: [PhraseSuggestion] { finder.result?.items ?? [] }
    private var canUseTranslateShortcut: Bool {
        !globalCommandTAssigned && !app.settings.bindings.values.contains(KeyCombo("t", .command))
    }

    var body: some View {
        VStack(spacing: 0) {
            commandHeader
            Divider()
            resultsArea
            if let result = finder.result, !result.items.isEmpty {
                Divider()
                keyboardFooter(result: result)
            }
        }
        .background(EditorPalette.result)
        .onAppear { globalCommandTAssigned = isGlobalCommandTAssigned() }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("KeyboardShortcuts_shortcutByNameDidChange"))) { _ in
            globalCommandTAssigned = isGlobalCommandTAssigned()
        }
        .onChange(of: finder.query) { _, _ in
            copyFeedback = nil
            copiedText = nil
        }
        .onChange(of: finder.result) { _, newResult in
            selectedIndex = 0
            if enabled, let newResult, !newResult.items.isEmpty {
                resultsFocused = true
            }
        }
        .task(id: copyFeedback) {
            guard copyFeedback != nil else { return }
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            copyFeedback = nil
            copiedText = nil
        }
    }

    // MARK: Command header

    private var commandHeader: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(EditorPalette.accent)
                        .padding(.top, 10)
                        .accessibilityHidden(true)
                    PaneEditor(pane: .source, text: finder.query, interactionEnabled: enabled, undoManager: finder.undoManager,
                               placeholder: "Describe a word, a feeling, or a situation…", fontSize: 18,
                               textInset: NSSize(width: 2, height: 7), accessibilityLabel: "What would you like to say?",
                               accessibilityIdentifier: "phraseDescription", registry: registry,
                               onChange: { finder.query = $0 })
                        .frame(height: 50)
                }

                ViewThatFits(in: .horizontal) {
                    headerControls(compact: false)
                    headerControls(compact: true)
                }

                if let bannerStatus {
                    HStack(spacing: 6) {
                        if finder.isSearching { ProgressView().controlSize(.mini) }
                        Text(bannerStatus)
                            .font(.system(size: 11.5))
                            .foregroundStyle(finder.failure == nil ? Color.secondary : Color.red)
                            .lineLimit(2)
                            .help(finder.failure?.message ?? "")
                            .accessibilityIdentifier("phraseStatus")
                    }
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18).padding(.top, 10).padding(.bottom, 12)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func headerControls(compact: Bool) -> some View {
        HStack(spacing: 8) {
            Menu {
                Picker("Phrase language", selection: Binding(get: { finder.targetLanguage }, set: { finder.targetLanguage = $0 })) {
                    ForEach(app.settings.enabledLanguages) { Text($0.name).tag($0.code) }
                }.pickerStyle(.inline)
            } label: {
                Text(app.settings.language(finder.targetLanguage).name)
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Phrase language: \(app.settings.language(finder.targetLanguage).name)")
            .accessibilityIdentifier("phraseTarget")

            StyleSegmentedControl(title: "Style", choices: PhraseStyle.allCases,
                                  selection: Binding(get: { finder.tone }, set: { finder.tone = $0 }),
                                  label: \.title,
                                  helpText: "Style of suggested expressions",
                                  accessibilityPrefix: "Phrase style",
                                  identifier: "phraseTone")

            Spacer(minLength: 4)

            if !compact, let shortcut = app.settings.bindings[.translate] {
                Text(shortcut.displayString).font(.system(size: 11.5)).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            Button(compact && searchTitle == "Find phrases" ? "Find" : searchTitle) {
                if app.primaryActionRequiresSignIn { openSettings() }
                else { app.performPrimaryAction() }
            }
            .buttonStyle(.borderedProminent).controlSize(.small)
            .disabled(!finder.canSearch && !finder.isSearching)
            .accessibilityLabel(searchTitle)
            .accessibilityIdentifier("phraseSearch")
        }
    }

    // MARK: Results area

    private var resultsArea: some View {
        Group {
            if let result = finder.result {
                if result.items.isEmpty {
                    emptyMessage("No fitting expressions", detail: "Try adding what you mean or who you’re speaking to.")
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            HStack(spacing: 0) {
                                Spacer(minLength: 0)
                                VStack(spacing: 6) {
                                    if !finder.resultIsCurrent {
                                        HStack {
                                            Text("Previous suggestions · \(app.settings.language(result.targetLanguage).name)")
                                                .font(.system(size: 11.5, weight: .medium))
                                                .foregroundStyle(.secondary)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 4).padding(.bottom, 2)
                                    }
                                    ForEach(Array(result.items.enumerated()), id: \.element.id) { index, phrase in
                                        spotlightRow(phrase, index: index, total: result.items.count,
                                                     targetLanguage: result.targetLanguage)
                                            .id(phrase.id)
                                    }
                                }
                                .frame(maxWidth: 680)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 18).padding(.vertical, 14)
                        }
                        // Explicit keyboard focus target keeps multiline editing in the description intact.
                        .focusable()
                        .focusEffectDisabled()
                        .focused($resultsFocused)
                        .onKeyPress(.downArrow) { moveSelection(by: 1) }
                        .onKeyPress(.upArrow) { moveSelection(by: -1) }
                        .onKeyPress(.return) { copySelectedViaKeyboard() ? .handled : .ignored }
                        .onExitCommand { registry.focusEditor() }
                        .accessibilityIdentifier("phraseResults")
                        .onChange(of: selectedIndex) { _, newIndex in
                            guard result.items.indices.contains(newIndex) else { return }
                            proxy.scrollTo(result.items[newIndex].id)
                        }
                    }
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
                    HStack(spacing: 8) {
                        example("Happy for someone", query: "How do I say I’m very happy for someone?", id: "happy")
                        example("Good meal", query: "How do I wish someone a good meal?", id: "meal")
                        example("Get well", query: "How do I wish someone to get well?", id: "well")
                    }
                    .padding(.top, 8).font(.system(size: 12))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding(18)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func spotlightRow(_ phrase: PhraseSuggestion, index: Int, total: Int, targetLanguage: String) -> some View {
        let isSelected = index == selectedIndex
        let isCopied = copiedText == phrase.text
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                selectedIndex = index
                resultsFocused = true
            } label: {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(phrase.text)
                            .font(.system(size: 18, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if index == 0, total > 1 {
                            Text("Most natural")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(isSelected ? EditorPalette.accent : Color.secondary)
                        }
                    }

                    if !phrase.note.isEmpty {
                        Text(phrase.note)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 3)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(phrase.text)\(phrase.note.isEmpty ? "" : ", \(phrase.note)")")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier("phraseOption-\(index)")

            if isSelected {
                Divider().opacity(0.6).padding(.vertical, 8)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        backTranslationLabel(phrase, index: index)
                        Spacer(minLength: 8)
                        rowActions(phrase, index: index, isCopied: isCopied, targetLanguage: targetLanguage)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        backTranslationLabel(phrase, index: index)
                        HStack {
                            Spacer(minLength: 0)
                            rowActions(phrase, index: index, isCopied: isCopied, targetLanguage: targetLanguage)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10)
            .fill(isSelected ? Color(nsColor: .textBackgroundColor) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(isSelected ? EditorPalette.accent.opacity(0.36) : Color.clear))
        .shadow(color: isSelected ? .black.opacity(0.05) : .clear, radius: 8, y: 2)
    }

    @ViewBuilder
    private func backTranslationLabel(_ phrase: PhraseSuggestion, index: Int) -> some View {
        if !phrase.back.isEmpty {
            Text("≈ \(phrase.back)")
                .font(.system(size: 12).italic())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("phraseBack-\(index)")
        }
    }

    private func rowActions(_ phrase: PhraseSuggestion, index: Int, isCopied: Bool, targetLanguage: String) -> some View {
        HStack(spacing: 8) {
            Button("Translate") {
                app.loadTranslation(text: phrase.text, source: .language(targetLanguage))
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
            .keyboardShortcut(canUseTranslateShortcut ? KeyboardShortcut("t", modifiers: .command) : nil)
            .help(canUseTranslateShortcut ? "Open this phrase in Translate (⌘T)" : "Open this phrase in Translate")
            .accessibilityLabel("Translate \(phrase.text)")
            .accessibilityIdentifier("phraseTranslate-\(index)")

            Button { copy(phrase) } label: {
                Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11.5, weight: .semibold))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(EditorPalette.accent, in: RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(EditorPalette.accentForeground)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy \(phrase.text)")
            .accessibilityIdentifier("phraseCopy-\(index)")
        }
        .fixedSize()
    }

    private func keyboardFooter(result: PhraseFinderModel.Result) -> some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                if let copyFeedback {
                    Text(copyFeedback)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(EditorPalette.accent)
                } else {
                    Text(footerHint)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("phraseFooterHint")
                }
                Spacer(minLength: 8)
                Text("\(result.items.count) expressions · \(app.settings.language(result.targetLanguage).name)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: 680)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18).frame(height: 34)
    }

    private var footerHint: String {
        var parts = ["↑↓ Select"]
        if finder.resultIsCurrent { parts.append("↩ Copy") }
        if canUseTranslateShortcut { parts.append("⌘T Translate") }
        return parts.joined(separator: " · ")
    }

    // MARK: Keyboard actions & helpers

    private func moveSelection(by delta: Int) -> KeyPress.Result {
        guard !items.isEmpty else { return .ignored }
        selectedIndex = HistoryNavigation.nextIndex(current: selectedIndex, delta: delta, count: items.count)
        return .handled
    }

    @discardableResult
    private func copySelectedViaKeyboard() -> Bool {
        guard finder.resultIsCurrent, items.indices.contains(selectedIndex) else { return false }
        copy(items[selectedIndex])
        return true
    }

    private func copy(_ phrase: PhraseSuggestion) {
        let copied = app.copyPhrase(phrase)
        copiedText = copied ? phrase.text : nil
        copyFeedback = copied ? "Copied “\(phrase.text)”" : "Clipboard unavailable. Select the phrase and use Copy."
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
        .buttonStyle(.plain)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Color(nsColor: .textBackgroundColor), in: Capsule())
        .overlay(Capsule().strokeBorder(Color(nsColor: .separatorColor)))
        .accessibilityIdentifier("phraseExample-\(id)")
    }

    private var searchTitle: String {
        if finder.isSearching { return "Stop" }
        if let failure = finder.failure { return failure.requiresSignIn ? "Sign in" : "Retry" }
        return "Find phrases"
    }

    private var bannerStatus: String? {
        if finder.isSearching { return "Finding expressions…" }
        if let failure = finder.failure {
            return failure.requiresSignIn ? "Sign in to continue. Your description is still here."
                : "Couldn’t find expressions. Your description and previous suggestions are kept."
        }
        if finder.isStopped { return "Search stopped. Find again when you’re ready." }
        if finder.result != nil && !finder.resultIsCurrent { return "Description or preferences changed. Find again to update." }
        return nil
    }
}
