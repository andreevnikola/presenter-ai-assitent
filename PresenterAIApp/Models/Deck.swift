import Foundation

struct Deck: Codable, Identifiable {
    var id: String { deckId }
    let deckId: String
    let title: String
    let language: String // e.g., "bg_BG"
    var slides: [Slide]
}

struct Slide: Codable, Identifiable {
    let id: String
    let title: String
    var bullets: [Bullet]
}

struct Bullet: Codable, Identifiable, Hashable {
    let id: String
    let text: String
    let keywords: [String]? // optional, boosts
    // runtime (not serialized)
    var evidence: Double? = nil
    var status: BulletStatus = .notYet
    var hits: Int = 0
}

enum BulletStatus: String, Codable { case notYet, partial, covered }

extension Deck {
    static let sample: Deck = {
        let json = """
        {"deckId":"demo-001","title":"Demo Talk","language":"bg_BG","slides":[
            {"id":"s1","title":"Въведение","bullets":[
                {"id":"b1","text":"Какво е проектът?"},
                {"id":"b2","text":"За кого е?"},
                {"id":"b3","text":"Каква е стойността?"}
            ]},
            {"id":"s2","title":"Проблем","bullets":[
                {"id":"b1","text":"Текущ процес"},
                {"id":"b2","text":"Болки"},
                {"id":"b3","text":"Възможност"}
            ]},
            {"id":"s3","title":"Решение","bullets":[
                {"id":"b1","text":"Основни функции"},
                {"id":"b2","text":"Ползи за клиента"},
                {"id":"b3","text":"Следващи стъпки"}
            ]}
        ]}
        """
        let data = Data(json.utf8)
        return (try? JSONDecoder().decode(Deck.self, from: data))
            ?? Deck(deckId: "empty", title: "Untitled", language: "bg_BG", slides: [])
    }()
}
