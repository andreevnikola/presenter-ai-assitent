import Foundation

protocol ASREngine: AnyObject {
    var isRunning: Bool { get }
    var onPartial: ((String) -> Void)? { get set }
    var onFinal: ((String) -> Void)? { get set }

    func start() throws
    func stop()
    func setLanguage(_ id: String)
    func setContextHints(_ hints: [String])  // no-op for Whisper, kept for API parity
}
