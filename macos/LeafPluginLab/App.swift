import SwiftUI

@main
struct LeafPluginLabApp: App {
    @StateObject private var lab = Lab()

    var body: some Scene {
        WindowGroup("Leaf Plugin Lab") {
            ContentView()
                .environmentObject(lab)
                .frame(minWidth: 980, minHeight: 720)
                .onAppear { SelfTest.runIfAsked(lab) }
        }
    }
}
