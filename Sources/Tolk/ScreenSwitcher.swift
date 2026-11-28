import SwiftUI

struct ScreenSwitcher: View {
    @Binding var selection: AppState.Screen
    var compact = false

    var body: some View {
        RoundedTabPicker(title: "Screen", choices: AppState.Screen.allCases, selection: $selection) { screen in
            compact && screen == .phraseFinder ? "Phrase" : screen.rawValue
        }
    }
}
