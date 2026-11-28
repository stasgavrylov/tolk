#if DEBUG
import Testing
import TolkCore
@testable import Tolk

@MainActor @Suite struct DevAutomationTests {
    @Test(arguments: ["", "swap", "swap=", "swap=:", "swap=:cmd", "swap=k:unknown", "unknown=k:cmd"])
    func debugShortcutBindingRejectsMalformedInput(argument: String) {
        #expect(DevAutomation.parseBinding(argument) == nil)
    }

    @Test func debugShortcutBindingRetainsSupportedKeyAndModifiers() throws {
        let (action, combo) = try #require(DevAutomation.parseBinding("swap=k:cmd,opt"))
        #expect(action == .swap)
        #expect(combo == KeyCombo("k", [.command, .option]))
    }
}
#endif
