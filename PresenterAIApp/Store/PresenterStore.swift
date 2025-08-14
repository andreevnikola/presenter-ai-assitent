import Foundation
import Combine

final class PresenterStore: ObservableObject {
    // Published state
    @Published private(set) var deck: Deck
    @Published var currentIndex: Int = 0
    @Published var missedFromPrev: [Bullet] = []
    @Published var autoAdvanceEnabled: Bool = true
    @Published var liveTranscript: String = ""
    @Published var speechReady: Bool = false
    @Published var micRunning: Bool = false
    @Published var lastError: String?

    // Safe accessors
    var hasSlides: Bool { !deck.slides.isEmpty }
    var currentSlide: Slide? { deck.slides[safe: currentIndex] }
    var nextSlide: Slide? { deck.slides[safe: currentIndex + 1] }

    // Services
    private let speech: SpeechManager
    private let embedder: EmbeddingProvider = SimpleHashingEmbeddingProvider(dim: 384, useBigrams: true)

    // Caches/params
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

    init(deck: Deck) {
        self.deck = deck
        self.speech = SpeechManager(localeIdentifier: deck.language)

        prepareBulletVectors()
        normalizeIndex()

        NotificationCenter.default.addObserver(forName: .transcriptUpdated, object: nil, queue: .main) { [weak self] _ in
            self?.liveTranscript = TranscriptBuffer.shared.text
        }

        speech.$authorizationStatus
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                self?.speechReady = (status == .authorized)
            }
            .store(in: &cancellables)

        speech.requestAuthorization()

        // Periodic processing
        Timer.publish(every: 4.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.processWindow() }
            .store(in: &cancellables)

        // Initial hints
        refreshASRContextHints(restartIfRunning: false)
    }

    deinit { speech.stop() }

    // MARK: Deck loading
    func load(deck: Deck) {
        self.deck = deck
        speech.setLocale(deck.language)
        prepareBulletVectors()
        normalizeIndex()
        TranscriptBuffer.shared.clear()
        recentChunkVectors.removeAll()
        missedFromPrev.removeAll()
        refreshASRContextHints(restartIfRunning: micRunning)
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

    // MARK: Mic control
    func startMic() {
        guard speechReady || speech.authorizationStatus == .authorized else {
            speech.requestAuthorization(); return
        }
        do {
            let hints = gatherHints()
            try speech.start(contextHints: hints, onDevicePreferred: false)
            micRunning = true
        } catch {
            lastError = error.localizedDescription
            micRunning = false
        }
    }

    func stopMic() {
        speech.stop()
        micRunning = false
    }

    func refreshASRContextHints(restartIfRunning: Bool = true) {
        guard micRunning || restartIfRunning else { return }
        speech.stop()
        do {
            try speech.start(contextHints: gatherHints(), onDevicePreferred: false)
            micRunning = true
        } catch {
            lastError = error.localizedDescription
            micRunning = false
        }
    }

    private func gatherHints() -> [String] {
        let cur = currentSlide?.bullets.map { $0.text } ?? []
        let nxt = nextSlide?.bullets.map { $0.text } ?? []
        // Deduplicate but keep order; cap length to keep request light
        var seen = Set<String>(); var out: [String] = []
        for t in (cur + nxt) where !t.isEmpty && !seen.contains(t) {
            seen.insert(t); out.append(t)
            if out.count >= 64 { break }
        }
        return out
    }

    // MARK: Processing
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

    // Slide nav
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
        refreshASRContextHints(restartIfRunning: micRunning)
    }
}
