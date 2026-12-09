import SwiftUI

/// S0ixStandby: a menu bar app that shows what the S0ixStandby kext measured
/// in the last sleep and what to try next. Read-only; no root.
@main
struct S0ixStandbyApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContent().environmentObject(model)
        } label: {
            Group {
                if let img = model.menuImage {
                    Image(nsImage: img)
                } else {
                    Image(systemName: model.menuSymbol)
                }
            }
            .accessibilityLabel("S0ixStandby")
        }
        .menuBarExtraStyle(.window)

        Window("S0ixStandby", id: "main") {
            MainWindow()
                .environmentObject(model)
                .frame(minWidth: 820, minHeight: 560)
        }
        .defaultSize(width: 980, height: 720)
    }
}
