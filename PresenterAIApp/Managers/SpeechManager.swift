import Foundation
import AVFoundation
import Speech

final class SpeechManager: NSObject, ObservableObject {
    @Published var authorizationStatus: SFSpeechRecognizerAuthorizationStatus = .notDetermined
    @Published var isRunning = false
    @Published var latestPartial = ""

    private var recognizer: SFSpeechRecognizer!
    private var localeId: String
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    init(localeIdentifier: String = "bg_BG") {
        self.localeId = localeIdentifier
        super.init()
        rebuildRecognizer()
    }

    func setLocale(_ id: String) {
        localeId = id
        rebuildRecognizer()
        if isRunning {
            stop()
            try? start()
        }
    }

    private func rebuildRecognizer() {
        let loc = Locale(identifier: localeId)
        if SFSpeechRecognizer.supportedLocales().contains(loc) {
            recognizer = SFSpeechRecognizer(locale: loc)
        } else {
            print("⚠️ \(localeId) not in supportedLocales; falling back to default recognizer.")
            recognizer = SFSpeechRecognizer()
        }
    }

    func requestAuthorization() {
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async { self?.authorizationStatus = status }
        }
    }

    /// Start recognition. Provide slide bullet texts as `contextHints`.
    func start(contextHints: [String] = [], onDevicePreferred: Bool = false) throws {
        guard task == nil else { return }
        try AVAudioSession.sharedInstance().setCategory(.record, mode: .measurement, options: [.duckOthers])
        try AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)

        request = SFSpeechAudioBufferRecognitionRequest()
        request!.shouldReportPartialResults = true
        request!.requiresOnDeviceRecognition = onDevicePreferred
        if !contextHints.isEmpty { request!.contextualStrings = contextHints }

        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.request?.append(buffer)
        }

        audioEngine.prepare()
        try audioEngine.start()

        task = recognizer.recognitionTask(with: request!) { [weak self] result, error in
            guard let self = self else { return }
            if let r = result {
                let text = r.bestTranscription.formattedString
                DispatchQueue.main.async { self.latestPartial = text }
                TranscriptBuffer.shared.push(text: text)
            }
            if error != nil {
                self.stop()
            }
        }
        DispatchQueue.main.async { self.isRunning = true }
    }

    func stop() {
        task?.cancel(); task = nil
        request?.endAudio(); request = nil
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        try? AVAudioSession.sharedInstance().setActive(false)
        DispatchQueue.main.async { self.isRunning = false }
    }
}
