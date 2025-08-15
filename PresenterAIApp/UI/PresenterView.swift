import SwiftUI
import UniformTypeIdentifiers

struct PresenterView: View {
    @EnvironmentObject var store: PresenterStore

    @State private var showMissed = false
    @State private var showImporter = false
    @State private var showErrorAlert = false
    @State private var errorText: String = ""

    var body: some View {
        ZStack {
            backgroundLayer
            content

            // Overlay: dictation warm-up
            if store.warmingUp {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Подготовка за диктовка…")
                        .font(.headline)
                    Text("Моля, изчакайте една секунда преди да говорите.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(18)
                .background(.ultraThinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(radius: 10, y: 4)
            }
        }
        .navigationTitle(store.deck.title.isEmpty ? "Презентация" : store.deck.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false,
            onCompletion: handleImport
        )
        .onChange(of: store.currentIndex) { _ in
            withAnimation { showMissed = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                withAnimation { showMissed = false }
            }
        }
        .onChange(of: store.lastError ?? "") { newVal in
            guard !newVal.isEmpty else { return }
            errorText = newVal
            showErrorAlert = true
        }
        .alert("Грешка", isPresented: $showErrorAlert, actions: {
            Button("OK", role: .cancel) {}
        }, message: {
            Text(errorText)
        })
    }

    // MARK: - Layers

    private var backgroundLayer: some View {
        LinearGradient(
            gradient: Gradient(colors: [Color(.systemBackground), Color(.secondarySystemBackground)]),
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var content: some View {
        if let slide = store.currentSlide {
            VStack(spacing: 14) {
                if showMissed && !store.missedFromPrev.isEmpty {
                    MissedBanner(bullets: store.missedFromPrev)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .padding(.horizontal)
                }

                SlideCard(slide: slide)
                    .padding(.horizontal)

                ControlsRow()
                    .padding(.horizontal)

                TranscriptStrip(text: store.liveTranscript)
                    .padding(.horizontal)
            }
        } else {
            EmptyStateView(loadSampleDeck: loadSampleDeck)
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            Button {
                showImporter = true
            } label: {
                Label("Импорт на deck.json", systemImage: "doc.badge.plus")
            }
        }

        ToolbarItem(placement: .navigationBarTrailing) {
            Button {
                if store.micRunning { store.stopMic() } else { store.startMic() }
            } label: {
                Label(store.micRunning ? "Спри микрофона" : "Старт микрофон",
                      systemImage: store.micRunning ? "mic.slash" : "mic")
            }
        }
    }

    // MARK: - Actions

    private func loadSampleDeck() {
        do {
            let (deck, url) = try DeckBundleLoader.loadDeck(named: "deck")
            print("✅ Loaded deck from:", url.path)
            store.load(deck: deck)
        } catch {
            DeckBundleLoader.debugDumpBundle()
            store.lastError = error.localizedDescription
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let err):
            store.lastError = err.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            importDeck(from: url)
        }
    }

    private func importDeck(from url: URL) {
        var needsStop = false
        if url.startAccessingSecurityScopedResource() { needsStop = true }
        defer { if needsStop { url.stopAccessingSecurityScopedResource() } }

        do {
            let data = try Data(contentsOf: url)
            let ld = try JSONDecoder().decode(LooseDeck.self, from: data)
            let deck = DeckParsing.normalize(ld)
            store.load(deck: deck)
        } catch {
            store.lastError = "Неуспешно зареждане на deck.json: \(error.localizedDescription)"
        }
    }
}

// MARK: - Subviews

private struct EmptyStateView: View {
    let loadSampleDeck: () -> Void
    var body: some View {
        VStack(spacing: 12) {
            Text("Няма зареден дек")
                .font(.title2).bold()
            Text("Докоснете иконата на документ (горе вляво), за да заредите deck.json")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Button("Зареди примерен дек") { loadSampleDeck() }
                .buttonStyle(.borderedProminent)
        }
        .padding()
    }
}

private struct SlideCard: View {
    @EnvironmentObject var store: PresenterStore
    let slide: Slide

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(store.deck.title)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle(isOn: $store.autoAdvanceEnabled) {
                    Label("Auto", systemImage: "arrow.right.circle")
                }
                .toggleStyle(.switch)
                .labelsHidden()
            }

            Text(slide.title)
                .font(.largeTitle.weight(.bold))
                .padding(.bottom, 4)

            ScrollView {
                VStack(spacing: 10) {
                    ForEach(slide.bullets) { b in
                        BulletRow(bullet: b)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .padding(18)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(radius: 12, y: 6)
    }
}

private struct ControlsRow: View {
    @EnvironmentObject var store: PresenterStore
    var body: some View {
        HStack(spacing: 12) {
            Button {
                if store.currentIndex > 0 { store.currentIndex -= 1 }
            } label: {
                Label("Prev", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)

            Spacer()

            Button { store.manualAdvance() } label: {
                Label("Next", systemImage: "chevron.right")
            }
            .buttonStyle(.borderedProminent)
        }
    }
}

private struct BulletRow: View {
    let bullet: Bullet
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StatusDot(status: bullet.status)
            VStack(alignment: .leading, spacing: 4) {
                Text(bullet.text)
                    .font(.title3)
                    .strikethrough(bullet.status == .covered, color: .secondary)
                if let e = bullet.evidence {
                    ProgressView(value: min(max(e, 0), 1))
                        .progressViewStyle(.linear)
                        .opacity(0.5)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.05), radius: 8, y: 4)
    }
}

private struct StatusDot: View {
    let status: BulletStatus
    private var color: Color {
        switch status {
        case .notYet:  return .gray
        case .partial: return .orange
        case .covered: return .green
        }
    }
    var body: some View {
        Circle().fill(color)
            .frame(width: 12, height: 12)
            .overlay(Circle().stroke(Color.white, lineWidth: 2))
            .padding(.top, 6)
    }
}

struct TranscriptStrip: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Жив транскрипт").font(.caption).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text.isEmpty ? "(очаквам реч…)" : text)
                    .font(.footnote)
                    .padding(.vertical, 4)
            }
        }
        .padding(12)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.05), radius: 6, y: 3)
    }
}

private struct MissedBanner: View {
    let bullets: [Bullet]
    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text("Пропуснати точки: " + bullets.map { $0.text }.joined(separator: " · "))
                .font(.footnote).bold()
                .lineLimit(3)
        }
        .padding(10)
        .background(Color.yellow.opacity(0.25))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
