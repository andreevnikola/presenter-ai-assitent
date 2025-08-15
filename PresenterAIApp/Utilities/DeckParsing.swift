import Foundation

// Loose models (what might be in JSON)
private struct LooseDeck: Codable {
    var language: String?
    var title: String?
    var enTitle: String?
    var slides: [LooseSlide]?
}

private struct LooseSlide: Codable {
    var id: String?
    var title: String?
    var enTitle: String?
    var bullets: [LooseBullet]?
}

private struct LooseBullet: Codable {
    var id: String?
    var text: String?
    var enText: String?
}

enum DeckParsing {
    static func parse(data: Data) throws -> Deck {
        let loose = try JSONDecoder().decode(LooseDeck.self, from: data)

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
}
