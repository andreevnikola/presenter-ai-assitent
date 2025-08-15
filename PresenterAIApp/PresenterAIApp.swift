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
            .environmentObject(store) 
        }
    }
}

struct RootView: View {
    @EnvironmentObject var store: PresenterStore
    @State private var showingLoader = false

    var body: some View {
        PresenterView()
            .toolbar {
                // Left: load JSON deck
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { showingLoader = true } label: {
                        Image(systemName: "doc.badge.plus")
                    }
                    .accessibilityLabel("Load Deck")
                }
                // Right: mic toggle
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        store.micRunning ? store.stopMic() : store.startMic()
                    } label: {
                        Image(systemName: store.micRunning ? "mic.fill" : "mic.slash")
                    }
                    .accessibilityLabel("Toggle Microphone")
                }
                // Right: transcript screen
                ToolbarItem(placement: .navigationBarTrailing) {
                    NavigationLink { LiveTranscriptView().environmentObject(store) } label: {
                        Image(systemName: "text.bubble")
                    }
                    .accessibilityLabel("Transcript")
                }
            }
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
