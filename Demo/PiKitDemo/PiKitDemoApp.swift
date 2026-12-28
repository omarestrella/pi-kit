import SwiftUI

@main
struct PiKitDemoApp: App {
  @State private var shopping = ShoppingAgent()

  var body: some Scene {
    WindowGroup {
      ContentView()
        .environment(shopping)
        .tint(.green)
        .task { await shopping.restore() }
    }
    #if os(macOS)
    .defaultSize(width: 520, height: 720)
    #endif
  }
}
