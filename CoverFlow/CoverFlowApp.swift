import SwiftUI

@main
struct CoverFlowApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView(
                totalItems: 1_000,
                startIndex: 0,
                reflection: .reflection(ReflectionConfig())
            ) { index in
                Text("\(index)")
                    .font(.system(size: 75,design: .rounded))
            }
        }
    }
}
