import SwiftUI
import UniformTypeIdentifiers

struct PresenterView: View {
    @EnvironmentObject var store: PresenterStore
    @State private var showMissed = false
    @State private var showingImporter = false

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

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(.systemBackground), Color(.secondarySystemBackground)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()

            if !store.hasSlides {
                VStack(spacing: 12) {
                    Text("Няма зареден дек")
                        .font(.title2).bold()
                    Text("Натисни иконата с документ (горе вляво), за да импортираш deck.json")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Зареди примерен дек") { loadSampleDeck() }
                        .buttonStyle(.borderedProminent)
                }
                .padding()
            } else {
                VStack(spacing: 14) {
                    if !store.missedFromPrev.isEmpty && showMissed {
                        MissedBanner(bullets: store.missedFromPrev)
                            .transition(.move(edge: .top).combined(with: .opacity))
                            .padding(.horizontal)
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(store.deck.title)
                                .font(.footnote).foregroundStyle(.secondary)
                            Spacer()
                            Toggle(isOn: $store.autoAdvanceEnabled) {
                                Label("Auto", systemImage: "arrow.right.circle")
                            }
                            .toggleStyle(.switch)
                            .labelsHidden()
                        }

                        Text(store.currentSlide?.title ?? "—")
                            .font(.largeTitle.weight(.bold))
                            .padding(.bottom, 4)

                        ScrollView {
                            VStack(spacing: 10) {
                                ForEach(store.currentSlide?.bullets ?? []) { b in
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
                    .padding(.horizontal)

                    HStack(spacing: 12) {
                        Button(action: { if store.currentIndex > 0 { store.currentIndex -= 1 } }) {
                            Label("Назад", systemImage: "chevron.left")
                        }
                        .buttonStyle(.bordered)

                        Spacer()

                        Button(action: { store.manualAdvance() }) {
                            Label("Напред", systemImage: "chevron.right")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.horizontal)

                    DualTranscriptStrip(bgText: store.liveTranscriptBG,
                                        enText: store.liveTranscriptEN)
                        .padding(.horizontal)
                }
            }
        }
        .onChange(of: store.currentIndex) { _, _ in
            withAnimation { showMissed = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                withAnimation { showMissed = false }
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button { showingImporter = true } label: { Image(systemName: "doc") }
                    .accessibilityLabel("Импортиране на дек")
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    store.micRunning ? store.stopMic() : store.startMic()
                } label: {
                    Image(systemName: store.micRunning ? "mic.fill" : "mic")
                }
                .accessibilityLabel(store.micRunning ? "Спри микрофона" : "Стартирай микрофона")
            }
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [UTType.json],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                do {
                    let data = try Data(contentsOf: url)
                    if let strict = try? JSONDecoder().decode(Deck.self, from: data) {
                        store.load(deck: strict)
                    } else {
                        store.lastError = "Import expects strict Deck schema."
                    }
                } catch {
                    store.lastError = "Import failed: \(error.localizedDescription)"
                }
            }
        }
        .alert(item: Binding(
            get: { store.lastError.map { LocalErr(id: UUID(), message: $0) } },
            set: { _ in store.lastError = nil })
        ) { local in
            Alert(title: Text("Грешка"),
                  message: Text(local.message),
                  dismissButton: .default(Text("OK")))
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}

// helpers

private struct LocalErr: Identifiable { let id: UUID; let message: String }

private struct BulletRow: View {
    let bullet: Bullet
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StatusDot(status: bullet.status)
            VStack(alignment: .leading, spacing: 4) {
                Text(bullet.text) // BG display text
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
    var color: Color {
        switch status {
        case .notYet: return .gray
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

private struct DualTranscriptStrip: View {
    let bgText: String
    let enText: String
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Разпознато (BG)").font(.caption).foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(bgText.isEmpty ? "(очакване…)" : bgText)
                        .font(.footnote).padding(.vertical, 4)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Translation (EN)").font(.caption).foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(enText.isEmpty ? "(waiting for final…)" : enText)
                        .font(.footnote).padding(.vertical, 4)
                }
            }
        }
        .padding(12)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.05), radius: 6, y: 3)
    }
}
