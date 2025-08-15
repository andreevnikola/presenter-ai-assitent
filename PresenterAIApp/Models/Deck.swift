import Foundation

public struct Deck: Codable, Equatable {
    public var title: String
    public var language: String
    public var slides: [Slide]

    public static let empty = Deck(title: "Untitled", language: "bg", slides: [])

    // Simple sample so PresenterAIApp.swift can compile when it references Deck.sample
    public static let sample = Deck(
        title: "Примерна презентация",
        language: "bg",
        slides: [
            Slide(id: "s0", title: "Въведение", bullets: [
                Bullet(id: "b0", text: "Кои сме ние"),
                Bullet(id: "b1", text: "Какво ще разгледаме"),
                Bullet(id: "b2", text: "Очаквани резултати")
            ]),
            Slide(id: "s1", title: "Услуги", bullets: [
                Bullet(id: "b0", text: "Планиране на маршрути"),
                Bullet(id: "b1", text: "Партньори в Азия, Африка и Европа"),
                Bullet(id: "b2", text: "Поддръжка 24/7")
            ]),
            Slide(id: "s2", title: "Заключение", bullets: [
                Bullet(id: "b0", text: "Въпроси и отговори"),
                Bullet(id: "b1", text: "Следващи стъпки")
            ])
        ]
    )
}

public struct Slide: Codable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var bullets: [Bullet]
}

public enum BulletStatus: String, Codable {
    case notYet, partial, covered
}

public struct Bullet: Codable, Equatable, Identifiable {
    public var id: String
    public var text: String
    public var status: BulletStatus = .notYet
    public var evidence: Double? = nil
    public var hits: Int = 0

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}
