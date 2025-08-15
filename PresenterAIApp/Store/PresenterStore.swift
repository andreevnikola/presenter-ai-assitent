import Foundation
import Combine

final class PresenterStore: ObservableObject {
    // MARK: - Published state
    @Published private(set) var deck: Deck
    @Published var currentIndex: Int = 0
    @Published var missedFromPrev: [Bullet] = []
    @Published var autoAdvanceEnabled: Bool = true
    @Published var liveTranscript: String = ""
    @Published var micRunning: Bool = false
    @Published var lastError: String?

    // MARK: - Safe accessors
    var hasSlides: Bool { !deck.slides.isEmpty }
    var currentSlide: Slide? { deck.slides[safe: currentIndex] }
    var nextSlide: Slide? { deck.slides[safe: currentIndex + 1] }

    // MARK: - Services
    private let asr: ASREngine
    private let embedder: EmbeddingProvider = SimpleHashingEmbeddingProvider(dim: 384, useBigrams: true)

    // MARK: - Scoring caches/params
    private var bulletVectors: [String: [Float]] = [:] // "slideId:bulletId"
    private let coveredThreshold: Double = 0.72
    private let partialThreshold: Double = 0.55
    private let minHitsForCovered: Int = 2
    private let shiftDelta: Float = 0.08
    private let shiftSustainSec: TimeInterval = 3.0

    private var recentChunkVectors: [[Float]] = []
    private var lastShiftCheck: TimeInterval = 0
    private var shiftCandidateBegan: TimeInterval?

    private var cancellables = Set<AnyCancellable>()

    // Short-lived context (last 1–2 final words) used to boost hotwords
    @Published private(set) var recentContext: [String] = []

    // MARK: - Init
    init(deck: Deck) {
        self.deck = deck

        // --- ASR: Whisper on-device (Bulgarian) ---
        if let modelURL = WhisperSpeechEngine.findBundledModelURL() {
            let whisper = WhisperSpeechEngine(modelURL: modelURL)
            self.asr = whisper
        } else {
            // Hard fail early so users know to include the model
            self.asr = DummyASREngine()
            self.lastError = "Missing Whisper model. Add a ggml model under a blue ‘Models’ folder."
        }

        // Feed transcript buffer from ASR
        self.asr.onPartial = { text in
            TranscriptBuffer.shared.push(text: text)
        }
        self.asr.onFinal = { [weak self] chunk in
            // finalize line in the rolling buffer (your UI already observes it)
            TranscriptBuffer.shared.pushLineBreak()
            // use the final chunk to update short-lived context & hotwords
            self?.noteFinalChunk(chunk)
        }
        // --- end ASR ---

        prepareBulletVectors()
        normalizeIndex()
        setupBindings()
    }

    // MARK: - Hotwords wiring
    /// Forwarder so views & store don’t need to know concrete ASR type.
    func setHotwords(_ words: [String]) {
        if let w = asr as? WhisperSpeechEngine {
            w.setHotwords(words)
        } else {
            // Fallback path for other engines (uses generic context hints)
            asr.setContextHints(words)
        }
    }

    /// Rebuild hotwords from current slide + the last 1–2 decoded words.
    func refreshHotwordsForCurrentSlide() {
        guard let slide = currentSlide else { return }
            let texts = [slide.title] + slide.bullets.map(\.text)

            // split to words
            let words = texts
                .flatMap { $0.split(whereSeparator: { $0.isWhitespace }) }
                .map(String.init)

            // make bigrams from each original text line (keep order-local)
            var bigrams: [String] = []
            for t in texts {
                let ws = t.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if ws.count >= 2 {
                    for i in 0..<(ws.count - 1) {
                        bigrams.append(ws[i].lowercased() + " " + ws[i+1].lowercased())
                    }
                }
            }

            // merge slide words + bigrams + last 1–2 context words
            let merged = Array(Set(words.map { $0.lowercased() } + bigrams + recentContext))
            setHotwords(merged)
    }

    /// Keep last 1–2 words and refresh hotwords (slide words + recent context).
    func noteFinalChunk(_ text: String) {
        let newTokens = text
            .split(whereSeparator: { !$0.isLetter })
            .map { String($0).lowercased() }

        recentContext = Array((recentContext + newTokens).suffix(2))   // keep last 2 words
        refreshHotwordsForCurrentSlide()
    }

    /// Adds a final chunk to the visible transcript (if you want manual appends).
    func appendToTranscript(_ chunk: String) {
        liveTranscript += (liveTranscript.isEmpty ? "" : " ") + chunk
    }

    // MARK: - Bindings & lifecycle
    private func setupBindings() {
        NotificationCenter.default.addObserver(
            forName: .transcriptUpdated, object: nil, queue: .main
        ) { [weak self] _ in
            self?.liveTranscript = TranscriptBuffer.shared.text
        }

        // Periodic processing: score bullets & auto-advance
        Timer.publish(every: 4.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.processWindow() }
            .store(in: &cancellables)
    }

    deinit { asr.stop() }

    // MARK: - Deck loading
    func load(deck: Deck) {
        self.deck = deck
        prepareBulletVectors()
        normalizeIndex()
        TranscriptBuffer.shared.clear()
        recentChunkVectors.removeAll()
        missedFromPrev.removeAll()

        // Update language if provided (normalize to "bg")
        if deck.language.lowercased().hasPrefix("bg") {
            asr.setLanguage("bg")
        }

        // Refresh slide-specific hotwords on new deck
        refreshHotwordsForCurrentSlide()
    }

    private func normalizeIndex() {
        if deck.slides.isEmpty { currentIndex = 0 }
        else if !deck.slides.indices.contains(currentIndex) {
            currentIndex = min(currentIndex, deck.slides.count - 1)
        }
    }

    private func prepareBulletVectors() {
        bulletVectors.removeAll()
        for s in deck.slides {
            for b in s.bullets {
                bulletVectors["\(s.id):\(b.id)"] = embedder.embed(b.text)
            }
        }
    }

    // MARK: - Mic control
    func startMic() {
        do {
            try asr.start()
            micRunning = true
        } catch {
            lastError = error.localizedDescription
            micRunning = false
        }
    }

    func stopMic() {
        asr.stop()
        micRunning = false
    }

    // MARK: - Processing
    private func processWindow() {
        let text = TranscriptBuffer.shared.text
        guard !text.isEmpty, let slide = currentSlide else { return }

        let chunk = recentTail(text: text, maxChars: 480)
        let chunkVec = embedder.embed(chunk)

        recentChunkVectors.append(chunkVec)
        if recentChunkVectors.count > 12 { recentChunkVectors.removeFirst() }

        // Score bullets
        for (i, b) in slide.bullets.enumerated() {
            if let v = bulletVectors["\(slide.id):\(b.id)"] {
                let sim = Double(cosine(chunkVec, v))
                let hit = sim > partialThreshold
                updateBulletState(slideIdx: currentIndex, bulletIdx: i, evidence: sim, hit: hit)
            }
        }

        // Auto-advance
        if autoAdvanceEnabled, shouldAdvance(using: chunkVec) {
            let missed = (currentSlide?.bullets ?? []).filter { $0.status != .covered }
            advance(missed: missed)
        }
    }

    private func updateBulletState(slideIdx: Int, bulletIdx: Int, evidence: Double, hit: Bool) {
        guard deck.slides.indices.contains(slideIdx) else { return }
        var s = deck.slides[slideIdx]
        var b = s.bullets[bulletIdx]

        let prev = b.evidence ?? 0
        let newE = ema(old: prev, new: evidence, alpha: 0.6)
        b.evidence = max(prev, newE)
        if hit { b.hits += 1 }

        let e = b.evidence ?? 0
        if e >= coveredThreshold, b.hits >= minHitsForCovered { b.status = .covered }
        else if e >= partialThreshold { b.status = .partial }
        else { b.status = .notYet }

        s.bullets[bulletIdx] = b
        deck.slides[slideIdx] = s
    }

    private func shouldAdvance(using chunkVec: [Float]) -> Bool {
        guard let current = currentSlide, let next = nextSlide else { return false }
        let now = Date().timeIntervalSince1970
        if now - lastShiftCheck < 1.0 { return false }
        lastShiftCheck = now

        let sCur = topKAvg(chunkVec, slide: current, k: 2)
        let sNext = topKAvg(chunkVec, slide: next, k: 2)
        let delta = sNext - sCur

        if delta >= shiftDelta {
            if shiftCandidateBegan == nil { shiftCandidateBegan = now }
            if let began = shiftCandidateBegan, now - began >= shiftSustainSec {
                shiftCandidateBegan = nil
                return true
            }
        } else {
            shiftCandidateBegan = nil
        }
        return false
    }

    private func topKAvg(_ vec: [Float], slide: Slide, k: Int) -> Float {
        var sims: [Float] = []
        for b in slide.bullets {
            if let v = bulletVectors["\(slide.id):\(b.id)"] {
                sims.append(cosine(vec, v))
            }
        }
        sims.sort(by: >)
        let cnt = max(1, min(k, sims.count))
        return sims.prefix(cnt).reduce(0, +) / Float(cnt)
    }

    private func recentTail(text: String, maxChars: Int) -> String {
        text.count <= maxChars ? text : String(text.suffix(maxChars))
    }

    // MARK: - Slide nav
    func manualAdvance() {
        guard let slide = currentSlide else { return }
        let missed = slide.bullets.filter { $0.status != .covered }
        advance(missed: missed)
    }

    func advance(missed: [Bullet]) {
        guard currentIndex + 1 < deck.slides.count else { return }
        missedFromPrev = missed
        currentIndex += 1
        recentChunkVectors.removeAll()
        // refresh hotwords for the new slide
        refreshHotwordsForCurrentSlide()
    }
}

/// Minimal stub so PresenterStore still initializes even if no model is found.
private final class DummyASREngine: ASREngine {
    var isRunning: Bool = false
    var onPartial: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    func start() throws { isRunning = true }
    func stop() { isRunning = false }
    func setLanguage(_ id: String) {}
    func setContextHints(_ hints: [String]) {}
}
