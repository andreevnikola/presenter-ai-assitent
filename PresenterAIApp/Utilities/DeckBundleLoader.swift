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

enum DeckBundleLoader {

    /// Load `deck.json` from either a blue **Resources** folder or the bundle root.
    /// Returns the decoded `Deck` and the file URL it was loaded from.
    static func loadDeck(named fileName: String = "deck", bundle: Bundle = .main) throws -> (Deck, URL) {
        // 1) Try Resources subfolder (blue folder reference)
        if let url = bundle.url(forResource: fileName, withExtension: "json", subdirectory: "Resources") {
            return (try decode(url: url), url)
        }
        // 2) Try root (yellow group)
        if let url = bundle.url(forResource: fileName, withExtension: "json") {
            return (try decode(url: url), url)
        }
        // 3) Fallback: scan all jsons for exact name match (defensive)
        let allRoot = bundle.urls(forResourcesWithExtension: "json", subdirectory: nil) ?? []
        let allRes  = bundle.urls(forResourcesWithExtension: "json", subdirectory: "Resources") ?? []
        if let url = (allRoot + allRes).first(where: { $0.deletingPathExtension().lastPathComponent == fileName }) {
            return (try decode(url: url), url)
        }
        throw DeckLoadError.notFound
    }

    private static func decode(url: URL) throws -> Deck {
        do {
            let data = try Data(contentsOf: url)
            // Try strict decode first
            if let strict = try? JSONDecoder().decode(Deck.self, from: data) {
                return strict
            }
            // Fallback: accept looser JSON (IDs optional, etc.)
            return try parseLoose(data: data)
        } catch {
            throw DeckLoadError.decodeFailed(error)
        }
    }

    // MARK: - Loose parsing (keeps this file self-contained)

    private struct LDeck: Codable {
        var language: String?
        var title: String?
        var enTitle: String?
        var slides: [LSlide]?
    }
    private struct LSlide: Codable {
        var id: String?
        var title: String?
        var enTitle: String?
        var bullets: [LBullet]?
    }
    private struct LBullet: Codable {
        var id: String?
        var text: String?
        var enText: String?
    }

    static func parseLoose(data: Data) throws -> Deck {
        let loose = try JSONDecoder().decode(LDeck.self, from: data)
        let language = loose.language ?? "bg"
        let title    = loose.title ?? "Untitled"
        let enTitle  = loose.enTitle

        let slides: [Slide] = (loose.slides ?? []).enumerated().map { idx, s in
            let sid = s.id ?? "s\(idx+1)"
            let st  = s.title ?? "Slide \(idx+1)"
            let set = s.enTitle
            let bullets: [Bullet] = (s.bullets ?? []).enumerated().map { j, b in
                Bullet(
                    id: b.id ?? "b\(j+1)",
                    text: b.text ?? "",
                    enText: b.enText
                )
            }
            return Slide(id: sid, title: st, enTitle: set, bullets: bullets)
        }

        return Deck(language: language, title: title, enTitle: enTitle, slides: slides)
    }

    // MARK: - Debug helpers

    static func debugDumpBundle(bundle: Bundle = .main) {
        print("Bundle path:", bundle.bundlePath)
        let root = bundle.urls(forResourcesWithExtension: "json", subdirectory: nil) ?? []
        let res  = bundle.urls(forResourcesWithExtension: "json", subdirectory: "Resources") ?? []
        let names = (root + res).map { $0.lastPathComponent }
        print("JSONs in bundle:", names)
    }
}
