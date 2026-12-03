import SwiftUI

@main
struct MagiControlApp: App {
    @StateObject private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(store)
                .onOpenURL { store.handle(url: $0) }
        }
    }
}
