import SwiftUI

@main
struct LeafPluginLabApp: App {
    @StateObject private var lab = Lab()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(lab)
                .onAppear { SelfTest.runIfAsked(lab) }
        }
    }
}
