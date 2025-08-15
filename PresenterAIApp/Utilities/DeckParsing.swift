import Foundation

// Tolerant loader: accepts bullets as strings or objects with "text"/"title".
// Ignores any previous EN fields; we only keep Bulgarian text.

struct LooseDeck: Decodable {
    var title: String
    var language: String?
    var slides: [LooseSlide]
}

struct LooseSlide: Decodable {
    var id: String?
    var title: String
    var bullets: [LooseBulletItem]
}

enum LooseBulletItem: Decodable {
    case text(String)
    case obj(LooseBullet)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) {
            self = .text(s)
            return
        }
        let o = try c.decode(LooseBullet.self)
        self = .obj(o)
    }

    var textValue: String {
        switch self {
        case .text(let s): return s
        case .obj(let o):  return (o.text ?? o.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

struct LooseBullet: Decodable {
    var id: String?
    var text: String?
    var title: String?
}

enum DeckParsing {
    static func normalize(_ ld: LooseDeck) -> Deck {
        let lang = (ld.language?.isEmpty == false) ? ld.language! : "bg"

        var slides: [Slide] = []
        slides.reserveCapacity(ld.slides.count)

        for (i, ls) in ld.slides.enumerated() {
            let slideId = ls.id ?? "s\(i)"
            let cleanedBullets: [Bullet] = ls.bullets.enumerated().compactMap { (j, item) in
                let t = item.textValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty else { return nil }
                return Bullet(id: "b\(j)", text: t)
            }
            slides.append(Slide(id: slideId, title: ls.title, bullets: cleanedBullets))
        }

        return Deck(title: ld.title, language: lang, slides: slides)
    }
}
