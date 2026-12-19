import SwiftUI

@main
struct XzApp: App {
    @StateObject private var xz = XiaoZhi()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(xz)
                .preferredColorScheme(.dark)
                .onAppear { xz.start() }
        }
    }
}
