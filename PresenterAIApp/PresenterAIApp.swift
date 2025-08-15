import SwiftUI

@main
struct PresenterAIApp: App {
    @StateObject private var store = PresenterStore(deck: Deck.sample)

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                RootView()
                    .environmentObject(store)
            }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var store: PresenterStore
    @State private var showingLoader = false

    var body: some View {
        PresenterView()
            .sheet(isPresented: $showingLoader) {
                DeckLoaderView { deck in store.load(deck: deck) }
            }
            .alert("Microphone Error",
                   isPresented: .constant(store.lastError != nil)) {
                Button("OK") { store.lastError = nil }
            } message: {
                Text(store.lastError ?? "")
            }
    }
}
