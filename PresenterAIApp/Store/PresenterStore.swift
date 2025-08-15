import Foundation
import Combine

final class PresenterStore: ObservableObject {
    @Published private(set) var deck: Deck
    @Published var currentIndex: Int = 0
    @Published var missedFromPrev: [Bullet] = []
    @Published var autoAdvanceEnabled: Bool = true
    @Published var liveTranscript: String = ""
    @Published var micRunning: Bool = false
    @Published var lastError: String?

    // Warm-up overlay
    @Published var warmingUp: Bool = false
    let warmupSec: Double = 2.0   // ⬅️ longer cooldown to match engine

    var hasSlides: Bool { !deck.slides.isEmpty }
    var currentSlide: Slide? { deck.slides[safe: currentIndex] }
    var nextSlide: Slide? { deck.slides[safe: currentIndex + 1] }

    private let asr: ASREngine
    private let embedder: EmbeddingProvider = SimpleHashingEmbeddingProvider(dim: 384, useBigrams: true)

    private var bulletVectors: [String: [Float]] = [:]
    private let coveredThreshold: Double = 0.72
    private let partialThreshold: Double = 0.55
    private let minHitsForCovered: Int = 2
    private let shiftDelta: Float = 0.08
    private let shiftSustainSec: TimeInterval = 3.0

    private var recentChunkVectors: [[Float]] = []
    private var lastShiftCheck: TimeInterval = 0
    private var shiftCandidateBegan: TimeInterval?

    private var cancellables = Set<AnyCancellable>()

    // Hotword / hints
    @Published private(set) var recentContext: [String] = []

    init(deck: Deck) {
        self.deck = deck

        if let modelURL = WhisperSpeechEngine.findBundledModelURL() {
            self.asr = WhisperSpeechEngine(modelURL: modelURL)
        } else {
            self.asr = DummyASREngine()
            self.lastError = "Missing Whisper model. Add ggml-*.bin and *-encoder.mlmodelc under a blue 'Models' folder."
        }

        self.asr.onPartial = { text in
            TranscriptBuffer.shared.push(text: text)
        }
        self.asr.onFinal = { [weak self] chunk in
            TranscriptBuffer.shared.pushLineBreak()
            self?.noteFinalChunk(chunk)
        }

        prepareBulletVectors()
        normalizeIndex()
        setupBindings()
        refreshHintsForCurrentSlide()
        asr.setLanguage("bg")
    }

    deinit { asr.stop() }

    func load(deck: Deck) {
        self.deck = deck
        prepareBulletVectors()
        normalizeIndex()
        TranscriptBuffer.shared.clear()
        recentChunkVectors.removeAll()
        missedFromPrev.removeAll()
        recentContext.removeAll()
        refreshHintsForCurrentSlide()
        if deck.language.lowercased().hasPrefix("bg") { asr.setLanguage("bg") }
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
                bulletVectors["\(s.id):\(b.id)"] = embedder.embed(b.text) // BG text
            }
        }
    }

    // MARK: Mic
    func startMic() {
        do {
            try asr.start()
            micRunning = true
            warmingUp = true
            DispatchQueue.main.asyncAfter(deadline: .now() + warmupSec) { [weak self] in
                self?.warmingUp = false
            }
        } catch {
            lastError = error.localizedDescription
            micRunning = false
            warmingUp = false
        }
    }

    func stopMic() {
        asr.stop()
        micRunning = false
        warmingUp = false
    }

    // MARK: Hints from context/slide
    func noteFinalChunk(_ text: String) {
        let tokens = text.split(whereSeparator: { !$0.isLetter })
                         .map { String($0).lowercased() }
        recentContext = Array((recentContext + tokens).suffix(2))
        refreshHintsForCurrentSlide()
    }

    func refreshHintsForCurrentSlide() {
        guard let slide = currentSlide else { asr.setContextHints([]); return }
        let slideWords =
            ([slide.title] + slide.bullets.map(\.text))
                .flatMap { $0.split(whereSeparator: { $0.isWhitespace }) }
                .map { String($0).lowercased() }
        let merged = Array(Set(slideWords + recentContext))
        asr.setContextHints(merged)
    }

    // MARK: Bindings / processing
    private func setupBindings() {
        NotificationCenter.default.addObserver(forName: .transcriptUpdated, object: nil, queue: .main) { [weak self] _ in
            self?.liveTranscript = TranscriptBuffer.shared.text
        }

        Timer.publish(every: 4.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.processWindow() }
            .store(in: &cancellables)

        $currentIndex
            .removeDuplicates()
            .sink { [weak self] _ in self?.refreshHintsForCurrentSlide() }
            .store(in: &cancellables)
    }

    private func processWindow() {
        let text = TranscriptBuffer.shared.text
        guard !text.isEmpty, let slide = currentSlide else { return }

        let chunk = recentTail(text: text, maxChars: 480)
        let chunkVec = embedder.embed(chunk)

        recentChunkVectors.append(chunkVec)
        if recentChunkVectors.count > 12 { recentChunkVectors.removeFirst() }

        for (i, b) in slide.bullets.enumerated() {
            if let v = bulletVectors["\(slide.id):\(b.id)"] {
                let sim = Double(cosine(chunkVec, v))
                let hit = sim > partialThreshold
                updateBulletState(slideIdx: currentIndex, bulletIdx: i, evidence: sim, hit: hit)
            }
        }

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
            if let v = bulletVectors["\(slide.id):\(b.id)"] { sims.append(cosine(vec, v)) }
        }
        sims.sort(by: >)
        let cnt = max(1, min(k, sims.count))
        return sims.prefix(cnt).reduce(0, +) / Float(cnt)
    }

    private func recentTail(text: String, maxChars: Int) -> String {
        text.count <= maxChars ? text : String(text.suffix(maxChars))
    }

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
    }
}

// Dummy engine keeps UI usable if no model is present
private final class DummyASREngine: ASREngine {
    var isRunning: Bool = false
    var onPartial: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    func start() throws { isRunning = true }
    func stop() { isRunning = false }
    func setLanguage(_ id: String) {}
    func setContextHints(_ hints: [String]) {}
}
