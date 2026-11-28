import SwiftUI
import TolkCore

enum HistoryNavigation {
    static func nextIndex(current: Int, delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(current + delta, 0), count - 1)
    }
}

struct HistoryView: View {
    @Bindable var app: AppState
    @State private var query = ""
    @State private var starredOnly = false
    @State private var confirmClear = false
    @State private var entries: [HistoryEntry] = []
    @State private var loadedQuery: String?
    @State private var limit = 100
    @State private var hasMore = false
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var selectedIndex = 0
    @State private var focusSearchTrigger = 0

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("History").font(.headline)
                Spacer()
                Button { app.showHistory = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("Close history")
                    .accessibilityLabel("Close history").accessibilityIdentifier("closeHistory")
            }
            HStack {
                HistorySearchField(
                    text: $query,
                    focusTrigger: focusSearchTrigger,
                    onMove: { _ = moveSelection(by: $0) },
                    onSubmit: { _ = restoreSelected() },
                    onCancel: { app.showHistory = false }
                )
                .frame(height: 24)
                .accessibilityIdentifier("historySearch")
                Toggle(isOn: $starredOnly) { Image(systemName: starredOnly ? "star.fill" : "star") }
                    .toggleStyle(.button).help("Starred only")
                    .accessibilityLabel("Show starred translations only")
            }
            if let message = app.historyError ?? loadError ?? actionError {
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("historyError")
            }
            if app.settings.historyPaused {
                Label("History is paused", systemImage: "pause.circle").font(.caption).foregroundStyle(.secondary)
            }
            if loadedQuery != query {
                Spacer()
                ProgressView().controlSize(.small).accessibilityLabel("Searching history")
                Spacer()
            } else if loadError != nil {
                Spacer()
            } else if entries.isEmpty {
                Spacer()
                Text(query.isEmpty ? (starredOnly ? "No starred translations" : "No translations yet") : "No matches")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    List {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            HistoryRow(entry: entry, index: index, selected: index == selectedIndex,
                                       onHoverSelect: { selectedIndex = index },
                                       onRestore: { app.restore(entry) },
                                       onStar: { perform { try app.history?.toggleStar(entry) } },
                                       onDelete: { perform { try app.history?.delete(entry) } })
                                .id(entry.id)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .accessibilityIdentifier("historyList")
                    .onChange(of: selectedIndex) { _, newIndex in
                        guard entries.indices.contains(newIndex) else { return }
                        proxy.scrollTo(entries[newIndex].id)
                    }
                }
                if hasMore {
                    Button("Show more") { limit += 100; reload() }
                        .accessibilityIdentifier("historyShowMore")
                }
            }
            HStack {
                Text("↑↓ Navigate · ↩ Restore")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            HStack {
                Toggle("Pause history", isOn: Binding(get: { app.settings.historyPaused }, set: { app.settings.historyPaused = $0 }))
                    .toggleStyle(.checkbox)
                Spacer()
                Button("Clear…", role: .destructive) { confirmClear = true }
                    .disabled(loadedQuery != query || entries.isEmpty || loadError != nil)
            }
            .font(.caption)
        }
        .padding(12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Translation history")
        .accessibilityIdentifier("historyPanel")
        .onAppear { focusSearchTrigger += 1 }
        .task(id: query) {
            if !query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            reload()
        }
        .onChange(of: starredOnly) { limit = 100; reload() }
        .onChange(of: app.historyRevision) { reload() }
        .onKeyPress(.downArrow) { moveSelection(by: 1) }
        .onKeyPress(.upArrow) { moveSelection(by: -1) }
        .onKeyPress(.return) {
            guard restoreSelected() else { return .ignored }
            return .handled
        }
        .onExitCommand { app.showHistory = false }
        .confirmationDialog("Clear history?", isPresented: $confirmClear) {
            Button("Clear all except starred", role: .destructive) { perform { try app.history?.clearAll(keepStarred: true) } }
            Button("Clear everything", role: .destructive) { perform { try app.history?.clearAll() } }
        }
    }

    private func moveSelection(by delta: Int) -> KeyPress.Result {
        guard !entries.isEmpty else { return .ignored }
        selectedIndex = HistoryNavigation.nextIndex(current: selectedIndex, delta: delta, count: entries.count)
        return .handled
    }

    @discardableResult
    private func restoreSelected() -> Bool {
        guard loadedQuery == query, entries.indices.contains(selectedIndex) else { return false }
        app.restore(entries[selectedIndex])
        return true
    }

    private func reload() {
        let queryChanged = loadedQuery != query
        if queryChanged { limit = 100 }
        loadedQuery = query
        guard let store = app.history else {
            entries = []
            selectedIndex = 0
            loadError = app.historyError ?? "History isn’t available."
            return
        }
        do {
            let results = try store.entries(matching: query, starredOnly: starredOnly, limit: limit + 1)
            entries = Array(results.prefix(limit))
            hasMore = results.count > limit
            selectedIndex = queryChanged ? 0 : min(selectedIndex, max(0, entries.count - 1))
            loadError = nil
        } catch {
            entries = []
            selectedIndex = 0
            loadError = "Couldn’t load history: \(error.localizedDescription)"
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); actionError = nil } catch { actionError = error.localizedDescription }
        app.historyChanged()
    }
}

private struct HistoryRow: View {
    let entry: HistoryEntry
    let index: Int
    let selected: Bool
    let onHoverSelect: () -> Void
    let onRestore: () -> Void
    let onStar: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: onRestore) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(entry.sourceLanguage.isEmpty ? "AUTO" : entry.sourceLanguage.uppercased()) → \(entry.targetLanguage.uppercased())")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(selected ? EditorPalette.accent : Color.secondary)
                    Text(entry.sourceText).lineLimit(2)
                    Text(entry.translation).lineLimit(2).foregroundStyle(.secondary)
                    Text(entry.createdAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Restore translation: \(entry.sourceText)")
            .accessibilityIdentifier("historyRow-\(index)")
            Button(action: onStar) { Image(systemName: entry.starred ? "star.fill" : "star") }
                .buttonStyle(.borderless).foregroundStyle(entry.starred ? Color.accentColor : .secondary)
                .accessibilityLabel(entry.starred ? "Unstar translation" : "Star translation")
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7)
            .fill(selected ? EditorPalette.accent.opacity(0.11) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 7)
            .strokeBorder(selected ? EditorPalette.accent.opacity(0.32) : Color.clear))
        .onHover { hovering in if hovering { onHoverSelect() } }
        .contextMenu {
            Button("Restore", action: onRestore)
            Button(entry.starred ? "Unstar" : "Star", action: onStar)
            Divider()
            Button("Delete", role: .destructive, action: onDelete)
        }
    }
}

/// Native search field that forwards ↑/↓/↩/Esc to History navigation instead of moving the text caret.
private struct HistorySearchField: NSViewRepresentable {
    @Binding var text: String
    let focusTrigger: Int
    let onMove: (Int) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Search history"
        field.delegate = context.coordinator
        field.sendsSearchStringImmediately = true
        field.setAccessibilityIdentifier("historySearch")
        field.setAccessibilityLabel("Search history")
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        if context.coordinator.lastFocusTrigger != focusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            Task { @MainActor [weak field] in
                guard let field, let window = field.window, window.isVisible else { return }
                window.makeFirstResponder(field)
            }
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: HistorySearchField
        var lastFocusTrigger = -1
        init(_ parent: HistorySearchField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveDown(_:)):
                parent.onMove(1)
                return true
            case #selector(NSResponder.moveUp(_:)):
                parent.onMove(-1)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }
}
