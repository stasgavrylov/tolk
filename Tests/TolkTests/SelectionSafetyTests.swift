import AppKit
import ApplicationServices
import KeyboardShortcuts
import Testing
@testable import Tolk

@MainActor @Suite struct SelectionSafetyTests {
    @Test(arguments: ["same", "pid", "field", "range", "text", "value", "missingRange", "missingText", "missingField"])
    func replacementRequiresTheSameAppFieldRangeAndContent(change: String) {
        let field = AXUIElementCreateApplication(12345)
        let original = SelectionService.Origin(pid: 12345, element: field, range: NSRange(location: 4, length: 5),
                                              text: "world", value: "Hey world")
        let current = SelectionService.Origin(
            pid: change == "pid" ? 54321 : 12345,
            element: change == "missingField" ? nil : change == "field" ? AXUIElementCreateSystemWide() : field,
            range: change == "missingRange" ? nil : NSRange(location: change == "range" ? 14 : 4, length: 5),
            text: change == "missingText" ? nil : change == "text" ? "other" : "world",
            value: change == "value" ? "New world" : "Hey world")
        #expect(original.matches(current) == (change == "same"))
    }

    @Test func selectionAccessRejectsAnAccessibilitySecureField() {
        let field = AXUIElementCreateApplication(12345)
        let eligible = SelectionService.focusedSelectionElement(focused: { field }, subrole: { _ in nil })
        #expect(eligible.map { CFEqual($0, field) } == true)
        let secure = SelectionService.focusedSelectionElement(focused: { field }, subrole: { _ in "AXSecureTextField" })
        #expect(secure == nil)
    }

    @Test func doubleCopySecureFieldGateRequiresAPositiveMatch() {
        let element = AXUIElementCreateApplication(getpid())
        #expect(!SelectionService.isSecureField(nil))
        #expect(!SelectionService.isSecureField(element, subrole: { _ in nil }))
        #expect(SelectionService.isSecureField(element, subrole: { _ in kAXSecureTextFieldSubrole }))
    }

    @Test(arguments: [nil, " \t\n", "  Selected words  "] as [String?])
    func selectionHotkeyUsesOnlyAccessibilityText(text: String?) {
        let field = AXUIElementCreateApplication(getpid())
        let observed = SelectionService.readSelection(focused: { field }, text: { element in
            #expect(CFEqual(element, field))
            return text
        })
        #expect(observed == (text == "  Selected words  " ? text : nil))
    }

    @Test func selectedTextAndRangeCanBeVerifiedWithoutTheWholeFieldValue() {
        let field = AXUIElementCreateApplication(12345)
        let original = SelectionService.Origin(pid: 12345, element: field, range: NSRange(location: 0, length: 5), text: "Hello", value: nil)
        #expect(original.matches(original))
        let unverifiable = SelectionService.Origin(pid: nil, element: nil, range: nil, text: nil, value: nil)
        #expect(!unverifiable.matches(unverifiable))
    }

    @Test(arguments: [false, true])
    func punctuationShortcutIsAssignedOnlyOnceAndPreservesCustomBindings(alreadyBound: Bool) {
        let defaults = UserDefaults(suiteName: "tolk-shortcut-default-tests-\(UUID().uuidString)")!
        let custom = KeyboardShortcuts.Shortcut(.k, modifiers: [.control, .option])
        var binding: KeyboardShortcuts.Shortcut? = alreadyBound ? custom : nil
        GlobalHotkeyController.initializePunctuationShortcut(defaults: defaults, current: { binding }, assign: { binding = $0 })
        #expect(binding == (alreadyBound ? custom : KeyboardShortcuts.Shortcut(.p, modifiers: [.command, .option, .control])))
        // Clearing the recorder must survive restarting the app, not reinstall its default.
        binding = nil
        GlobalHotkeyController.initializePunctuationShortcut(defaults: defaults, current: { binding }, assign: { binding = $0 })
        #expect(binding == nil)
    }
}
