import Foundation

enum DeckLoadError: LocalizedError {
    case notFound
    case decodeFailed(String) // carry a pretty message
    var errorDescription: String? {
        switch self {
        case .notFound: return "deck.json not found in app bundle."
        case .decodeFailed(let msg): return "Failed to decode deck.json. \(msg)"
        }
    }
}

struct DeckBundleLoader {

    /// Loads a deck from the app bundle.
    /// Tries: root/deck.json → Resources/deck.json → any JSON that decodes to Deck (lenient).
    /// Returns (Deck, URL) so we can log where it came from.
    static func loadDeck(named fileName: String = "deck", bundle: Bundle = .main) throws -> (Deck, URL) {
        let base = stripJSONSuffix(fileName)

        // 1) Bundle root (yellow group)
        if let url = bundle.url(forResource: base, withExtension: "json") {
            return try decodeLenient(url: url)
        }
        // 2) "Resources" subdirectory (blue folder reference)
        if let url = bundle.url(forResource: base, withExtension: "json", subdirectory: "Resources") {
            return try decodeLenient(url: url)
        }
        // 3) Try any JSON named <base>.json anywhere
        if let url = find(named: base, in: bundle) {
            return try decodeLenient(url: url)
        }
        // 4) Last resort: iterate all JSONs and decode the first that works
        if let urls = bundle.urls(forResourcesWithExtension: "json", subdirectory: nil) {
            for url in urls {
                if let result = try? decodeLenient(url: url) { return result }
            }
        }
        throw DeckLoadError.notFound
    }

    // MARK: - Helpers

    private static func decodeLenient(url: URL) throws -> (Deck, URL) {
        do {
            let data = try Data(contentsOf: url)

            // Strict first
            if let strict = try? JSONDecoder().decode(Deck.self, from: data) {
                return (strict, url)
            }

            // Lenient fallback
            let loose = try JSONDecoder().decode(LooseDeck.self, from: data)
            let deck = loose.normalized()
            return (deck, url)

        } catch {
            throw DeckLoadError.decodeFailed(prettyDecodeMessage(error))
        }
    }

    private static func stripJSONSuffix(_ name: String) -> String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.lowercased().hasSuffix(".json") ? String(n.dropLast(5)) : n
    }

    private static func find(named base: String, in bundle: Bundle) -> URL? {
        guard let urls = bundle.urls(forResourcesWithExtension: "json", subdirectory: nil) else { return nil }
        let target = (base + ".json").lowercased()
        if let exact = urls.first(where: { $0.lastPathComponent.lowercased() == target }) { return exact }
        return urls.first(where: { $0.lastPathComponent.lowercased().contains(base.lowercased()) })
    }

    /// Helpful error messages instead of “The data couldn’t be read because it is missing.”
    private static func prettyDecodeMessage(_ error: Error) -> String {
        if case let DecodingError.keyNotFound(key, context) = error {
            let path = (context.codingPath.map(\.stringValue) + [key.stringValue]).joined(separator: ".")
            return "Missing key '\(key.stringValue)' at path '\(path)'."
        } else if case let DecodingError.typeMismatch(type, context) = error {
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return "Type mismatch for '\(type)': path '\(path)'."
        } else if case let DecodingError.valueNotFound(type, context) = error {
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return "Value '\(type)' not found at path '\(path)'."
        } else if case let DecodingError.dataCorrupted(context) = error {
            return "Data corrupted: \(context.debugDescription)."
        }
        return error.localizedDescription
    }

    /// Debug: list jsons present in bundle
    static func debugDumpBundle(_ bundle: Bundle = .main) {
        print("Bundle path:", bundle.bundlePath)
        let urls = bundle.urls(forResourcesWithExtension: "json", subdirectory: nil) ?? []
        print("JSONs in bundle:", urls.map(\.lastPathComponent))
    }
}
