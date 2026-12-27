#if os(macOS)
import AlpineSimPoolCore
import SwiftUI

@main
struct AlpineSimPoolApp: App {
    @State private var model = DashboardModel(launch: Launch.parse(CommandLine.arguments))

    init() { Alpine.registerFonts() }

    var body: some Scene {
        WindowGroup {
            DashboardView()
                .environment(model)
                .task { await model.run() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 840)
        .commands { HelpCommands() }

        Window("AlpineSimPool Help", id: HelpView.window) { HelpView() }
            .defaultSize(width: 880, height: 640)
    }
}

#Preview("Dashboard") {
    let model = DashboardModel(launch: .preview)
    DashboardView()
        .environment(model)
        .frame(width: 1280, height: 840)
}
#endif
