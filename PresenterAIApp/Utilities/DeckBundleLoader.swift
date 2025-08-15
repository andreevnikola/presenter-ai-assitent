import Foundation

enum DeckLoadError: LocalizedError {
    case notFound
    case decodeFailed(Error)
    var errorDescription: String? {
        switch self {
        case .notFound: return "deck.json not found in app bundle."
        case .decodeFailed(let e): return "Failed to decode deck.json: \(e.localizedDescription)"
        }
    }
}

struct DeckBundleLoader {
    /// Search order: bundle root, Resources/, Decks/
    static func loadDeck(named fileName: String = "deck", bundle: Bundle = .main) throws -> (Deck, URL) {
        let candidates: [URL?] = [
            bundle.url(forResource: fileName, withExtension: "json"),
            bundle.url(forResource: fileName, withExtension: "json", subdirectory: "Resources"),
            bundle.url(forResource: fileName, withExtension: "json", subdirectory: "Decks")
        ]

        for u in candidates {
            if let url = u {
                return (try decode(url: url), url)
            }
        }
        throw DeckLoadError.notFound
    }

    private static func decode(url: URL) throws -> Deck {
        do {
            let data = try Data(contentsOf: url)
            // First decode loose/tolerant…
            let ld = try JSONDecoder().decode(LooseDeck.self, from: data)
            // …then normalize to strict Bulgarian-only Deck.
            return DeckParsing.normalize(ld)
        } catch {
            throw DeckLoadError.decodeFailed(error)
        }
    }

    /// Helpful when you get "not found" at runtime.
    static func debugDumpBundle(bundle: Bundle = .main) {
        print("Bundle path:", bundle.bundlePath)
        let jsons = (try? FileManager.default.contentsOfDirectory(atPath: bundle.bundlePath))?
            .filter { $0.lowercased().hasSuffix(".json") } ?? []
        print("JSONs in bundle:", jsons)
    }
}
