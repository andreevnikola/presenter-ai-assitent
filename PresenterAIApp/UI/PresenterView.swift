import SwiftUI

struct PresenterView: View {
    @EnvironmentObject var store: PresenterStore
    @State private var showMissed = false

    // MARK: - Hotwords from the current slide
    private func updateHotwords() {
        guard let slide = store.currentSlide else { return }

        // title + bullets → words
        let words: [String] =
            ([slide.title] + slide.bullets.map(\.text))
                .flatMap { $0.split(whereSeparator: { $0.isWhitespace }) }
                .map(String.init)

        // Forward to the speech engine via the store.
        // (See note below about the one-liner you may need in PresenterStore.)
        store.setHotwords(words)
    }

    private func loadSampleDeck() {
        do {
            let (deck, url) = try DeckBundleLoader.loadDeck(named: "deck")
            print("✅ Loaded deck from:", url.path)
            store.load(deck: deck)
            // refresh hotwords for the just-loaded deck
            updateHotwords()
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
                    Text("No deck loaded").font(.title2).bold()
                    Text("Tap the document icon (top-left) to import a deck.json")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Load sample deck") { loadSampleDeck() }
                        .buttonStyle(.borderedProminent)
                }.padding()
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
                            }.padding(.vertical, 4)
                        }
                    }
                    .padding(18)
                    .background(.ultraThinMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .shadow(radius: 12, y: 6)
                    .padding(.horizontal)

                    HStack(spacing: 12) {
                        Button(action: { if store.currentIndex > 0 { store.currentIndex -= 1 } }) {
                            Label("Prev", systemImage: "chevron.left")
                        }
                        .buttonStyle(.bordered)

                        Spacer()

                        Button(action: { store.manualAdvance() }) {
                            Label("Next", systemImage: "chevron.right")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.horizontal)

                    TranscriptStrip(text: store.liveTranscript)
                        .padding(.horizontal)
                }
            }
        }
        .onAppear {
            if store.hasSlides { updateHotwords() }
        }
        .onChange(of: store.currentIndex) { _ in
            // show missed banner
            withAnimation { showMissed = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                withAnimation { showMissed = false }
            }
            // refresh slide-specific hotwords
            updateHotwords()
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

struct TranscriptStrip: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Live transcript").font(.caption).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text.isEmpty ? "(waiting for speech…)" : text)
                    .font(.footnote).padding(.vertical, 4)
            }
        }
        .padding(12)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.05), radius: 6, y: 3)
    }
}

struct LiveTranscriptView: View {
    @EnvironmentObject var store: PresenterStore
    var body: some View {
        ScrollView { Text(store.liveTranscript).padding() }
            .navigationTitle("Transcript")
    }
}

