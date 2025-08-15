import Foundation

enum BulletStatus: String, Codable {
    case notYet, partial, covered
}

struct Deck: Codable {
    var language: String          // "bg"
    var title: String             // BG title (not used for scoring)
    var enTitle: String?          // optional EN title
    var slides: [Slide]
}

struct Slide: Codable, Identifiable {
    var id: String
    var title: String             // BG
    var enTitle: String?          // optional EN
    var bullets: [Bullet]
}

struct Bullet: Codable, Identifiable {
    var id: String
    var text: String              // BG (fallback only)
    var enText: String?           // EN used for scoring

    // runtime (not in JSON)
    var evidence: Double?
    var hits: Int = 0
    var status: BulletStatus = .notYet
}

// --- Convenience sample deck (fixes 'Deck.sample' error) ---
extension Deck {
    static var sample: Deck {
        Deck(
            language: "bg",
            title: "Демо палуба",
            enTitle: "Demo deck",
            slides: [
                Slide(
                    id: "s1",
                    title: "За нас",
                    enTitle: "About us",
                    bullets: [
                        Bullet(id: "b1", text: "Работим в Азия, Африка и Европа", enText: "We operate in Asia, Africa, and Europe"),
                        Bullet(id: "b2", text: "Фокус: приключенски турове",        enText: "Focus: adventure tours"),
                        Bullet(id: "b3", text: "Партньори и местни водачи",          enText: "Partners and local guides")
                    ]
                ),
                Slide(
                    id: "s2",
                    title: "Услуги",
                    enTitle: "Services",
                    bullets: [
                        Bullet(id: "b1", text: "Персонализирани маршрути", enText: "Customized itineraries"),
                        Bullet(id: "b2", text: "Визова помощ и застраховки", enText: "Visa assistance and insurance"),
                        Bullet(id: "b3", text: "Поддръжка 24/7",            enText: "24/7 support")
                    ]
                )
            ]
        )
    }
}
