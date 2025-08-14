import Foundation

// These “loose” types accept multiple shapes and defaults.
// We then normalize to your strict Deck/Slide/Bullet models.

struct LooseDeck: Decodable {
    var deckId: String?
    var title: String?
    var language: String?
    var slides: [LooseSlide]?
}

struct LooseSlide: Decodable {
    var id: String?
    var title: String?
    var bullets: [LooseBullet]?
}

/// A bullet can be a plain string or an object { "id": "...", "text": "..." }
enum LooseBullet: Decodable {
    case string(String)
    case object(LooseBulletObject)

    init(from decoder: Decoder) throws {
        let c = try? decoder.singleValueContainer()
        if let s = try? c?.decode(String.self) {
            self = .string(s)
            return
        }
        let obj = try LooseBulletObject(from: decoder)
        self = .object(obj)
    }

    var text: String {
        switch self {
        case .string(let s): return s
        case .object(let o): return o.text ?? ""
        }
    }

    var id: String? {
        switch self {
        case .string: return nil
        case .object(let o): return o.id
        }
    }
}

struct LooseBulletObject: Decodable {
    var id: String?
    var text: String?
}

extension LooseDeck {
    /// Convert the lenient structure into the strict Deck model with sensible defaults.
    func normalized() -> Deck {
        let deckId = self.deckId ?? "deck-\(UUID().uuidString.prefix(8))"
        let title = self.title ?? "Untitled"
        let language = self.language ?? "bg_BG"

        let slides = (self.slides ?? []).enumerated().map { index, ls in
            let sid = ls.id ?? "s\(index + 1)"
            let stitle = ls.title ?? "Slide \(index + 1)"
            let bullets = (ls.bullets ?? []).enumerated().map { bIndex, lb -> Bullet in
                let text = lb.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let bid = lb.id ?? "b\(bIndex + 1)"
                return Bullet(id: bid, text: text, keywords: nil, evidence: nil, status: .notYet, hits: 0)
            }
            return Slide(id: sid, title: stitle, bullets: bullets)
        }

        return Deck(deckId: deckId, title: title, language: language, slides: slides)
    }
}
