import Foundation

final class TranscriptBuffer {
    static let shared = TranscriptBuffer()

    private let queue = DispatchQueue(label: "TranscriptBuffer.queue")
    private(set) var text: String = ""
    var maxChars: Int = 4000

    func clear() {
        queue.async {
            self.text = ""
            NotificationCenter.default.post(name: .transcriptUpdated, object: nil)
        }
    }

    func push(text newText: String) {
        guard !newText.isEmpty else { return }
        queue.async {
            if self.text.isEmpty { self.text = newText }
            else { self.text += " " + newText }
            if self.text.count > self.maxChars {
                self.text = String(self.text.suffix(self.maxChars))
            }
            NotificationCenter.default.post(name: .transcriptUpdated, object: nil)
        }
    }

    func pushLineBreak() {
        queue.async {
            if !self.text.hasSuffix("\n") {
                self.text += "\n"
            }
            NotificationCenter.default.post(name: .transcriptUpdated, object: nil)
        }
    }
}

extension Notification.Name {
    static let transcriptUpdated = Notification.Name("transcriptUpdated")
}
