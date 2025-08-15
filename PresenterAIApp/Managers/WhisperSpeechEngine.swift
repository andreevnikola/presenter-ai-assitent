import Foundation
import AVFoundation
import SwiftWhisper

/// On-device Whisper ASR tuned for Bulgarian-only output.
/// - Forces bg language each decode
/// - Dynamic energy-VAD (auto-calibrates to ambient noise)
/// - Pre-emphasis on input audio for clearer consonants
/// - Bulgarian mapping + lexicon spell-correction (BGSpellCorrector)
/// - Hotword support (slide words + recent context)
final class WhisperSpeechEngine: NSObject, ASREngine {

    // MARK: - ASREngine
    var isRunning: Bool { running }
    var onPartial: ((String) -> Void)?
    var onFinal: ((String) -> Void)?

    func setLanguage(_ id: String) {
        let lang = id.lowercased()
        forcedLanguage = lang.hasPrefix("bg") ? .bulgarian : (WhisperLanguage(rawValue: lang) ?? .auto)
    }

    func setContextHints(_ hints: [String]) { corrector?.setHotwords(hints) }
    func setHotwords(_ words: [String])     { corrector?.setHotwords(words) }

    // MARK: - Init
    init(modelURL: URL) {
        self.modelURL = modelURL
        self.whisper  = WhisperSpeechEngine.loadModel(at: modelURL)   // BEFORE super
        super.init()
        applyForcedParams()
        if corrector == nil {
            print("ℹ️ BGSpellCorrector not loaded (no bg_words.txt). Output will be less constrained.")
        }
    }

    // MARK: - Start / Stop
    func start() throws {
        guard !running else { return }

        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .denied:
            throw NSError(domain: "ASR", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Microphone permission denied."])
        case .undetermined:
            session.requestRecordPermission { _ in }
            throw NSError(domain: "ASR", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Permission requested. Allow it, then tap Start again."])
        case .granted: break
        @unknown default: break
        }

        // Prefer .measurement for fidelity; fall back to .voiceChat if needed.
        do {
            try session.setCategory(.playAndRecord,
                                    mode: .measurement,
                                    options: [.duckOthers, .allowBluetooth, .defaultToSpeaker])
        } catch {
            try session.setCategory(.playAndRecord,
                                    mode: .voiceChat,
                                    options: [.duckOthers, .allowBluetooth, .defaultToSpeaker])
        }
        _ = try? session.setPreferredSampleRate(sampleRate)
        _ = try? session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true, options: [])

        let input = audioEngine.inputNode
        let inFormat = input.inputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
            throw NSError(domain: "ASR", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid mic format."])
        }

        let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                      sampleRate: sampleRate, channels: 1, interleaved: false)!
        guard let conv = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw NSError(domain: "ASR", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to create format converter."])
        }
        converter = conv

        // Reset state
        vadActive = false; emaDb = -80; ambientDb = -80; vadVoiceCount = 0; vadSilenceCount = 0
        preEmphasisPrev = 0
        ringLock.lock(); ring.removeAll(); ringLock.unlock()
        lastPartialAccumulated = ""; lastFinalAccumulated = ""

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: inFormat) { [weak self] buffer, _ in
            guard let self, let converter = self.converter else { return }

            var err: NSError?
            let inSR = buffer.format.sampleRate; if inSR <= 0 { return }

            let ratio = self.sampleRate / inSR
            let outCap = AVAudioFrameCount(Double(buffer.frameLength) * max(0.1, ratio)) + 512
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCap) else { return }

            let status = converter.convert(to: outBuf, error: &err) { _, outStatus in
                outStatus.pointee = .haveData
                return buffer
            }
            if status == .error || err != nil { return }
            guard let ch = outBuf.floatChannelData else { return }

            let p = ch[0]
            let n = Int(outBuf.frameLength)

            // -------- PRE-EMPHASIS (y[n] = x[n] - a*x[n-1]) --------
            var prev = self.preEmphasisPrev
            for i in 0..<n {
                let x = p[i]
                let y = x - self.preEmphasisAlpha * prev
                p[i] = y
                prev = x
            }
            self.preEmphasisPrev = prev
            // --------------------------------------------------------

            // Energy on emphasized signal
            var sum: Float = 0
            for i in 0..<n { let s = p[i]; sum += s * s }
            let rms = sqrt(sum / Float(max(1, n)))
            let db  = 20.0 * log10(Double(rms) + 1e-12)
            self.emaDb = 0.18 * db + 0.82 * self.emaDb

            // Track ambient when idle (slow EMA). Clamp to sane range.
            if !self.vadActive {
                self.ambientDb = min(-20.0, max(-90.0, 0.05 * db + 0.95 * self.ambientDb))
            }

            // Dynamic thresholds relative to ambient (with floors)
            let startThresh = max(self.ambientDb + 12.0, -65.0)  // trigger speech
            let stopThresh  = max(self.ambientDb + 6.0,  -75.0)  // trigger silence

            // VAD state machine
            if !self.vadActive {
                if self.emaDb > startThresh {
                    self.vadVoiceCount += 1
                    if self.vadVoiceCount >= self.vadAttackFrames {
                        self.vadActive = true
                        self.vadSilenceCount = 0
                        // start of utterance → drop old buffer so we don't decode silence
                        self.ringLock.lock(); self.ring.removeAll(); self.ringLock.unlock()
                        self.lastPartialAccumulated = ""
                    }
                } else { self.vadVoiceCount = 0 }
            } else {
                if self.emaDb < stopThresh {
                    self.vadSilenceCount += 1
                    if self.vadSilenceCount >= self.vadReleaseFrames {
                        self.vadActive = false
                        self.vadVoiceCount = 0
                        self.process(emitFinal: true)   // flush final on voice end
                    }
                } else { self.vadSilenceCount = 0 }
            }

            // Always feed ring; we only decode partials while VAD is active.
            self.ringLock.lock()
            self.ring.append(contentsOf: UnsafeBufferPointer(start: p, count: n))
            let maxSamples = Int(20 * self.sampleRate)
            if self.ring.count > maxSamples { self.ring.removeFirst(self.ring.count - maxSamples) }
            self.ringLock.unlock()
        }

        audioEngine.prepare()
        try audioEngine.start()
        running = true

        let t = DispatchSource.makeTimerSource(queue: decodeQueue)
        t.schedule(deadline: .now() + hopSec, repeating: hopSec)
        t.setEventHandler { [weak self] in self?.process(emitFinal: false) }
        t.resume()
        timer = t
    }

    func stop() {
        guard running else { return }
        timer?.cancel(); timer = nil
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        try? AVAudioSession.sharedInstance().setActive(false)
        running = false
        ringLock.lock(); ring.removeAll(); ringLock.unlock()
        isDecoding = false
    }

    // MARK: - Private

    private let modelURL: URL
    private var whisper: Whisper
    private let corrector: BGSpellCorrector? = BGSpellCorrector.loadFromBundle()

    private let audioEngine = AVAudioEngine()
    private var converter: AVAudioConverter?

    private var ring: [Float] = []
    private let ringLock = NSLock()
    private var running = false
    private var timer: DispatchSourceTimer?

    private var forcedLanguage: WhisperLanguage = .bulgarian

    private let decodeQueue = DispatchQueue(label: "asr.decode.queue", qos: .userInitiated)
    private var isDecoding = false

    // Audio / decode windows
    private let sampleRate: Double = 16_000
    private let windowSec: Double  = 8.0
    private let overlapSec: Double = 0.8
    private let hopSec: Double     = 1.0

    // Pre-emphasis
    private var preEmphasisPrev: Float = 0
    private let preEmphasisAlpha: Float = 0.97

    // VAD
    private var vadActive = false
    private var emaDb: Double = -80
    private var ambientDb: Double = -80
    private let vadAttackFrames = 3
    private let vadReleaseFrames = 10
    private var vadVoiceCount = 0
    private var vadSilenceCount = 0

    // Deduper state
    private var lastPartialAccumulated = ""
    private var lastFinalAccumulated   = ""

    private func applyForcedParams() {
        var p = whisper.params
        p.language    = forcedLanguage
        p.translate   = false
        p.temperature = 0
        whisper.params = p
    }

    // MARK: Bulgarian-only mapping + correction

    private let bgAlphabet = CharacterSet(charactersIn:
        "абвгдежзийклмнопрстуфхцчшщъьюяАБВГДЕЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЬЮЯ")
    private let allowedPunct = CharacterSet(charactersIn: " -'.,!?…:\"()")

    private func mapForeignCyrillic(_ s: String) -> String {
        var out = ""
        for ch in s {
            switch ch {
            case "э": out.append("е")
            case "Э": out.append("Е")
            case "ы": out.append("и")
            case "Ы": out.append("И")
            case "ё": out.append("йо")
            case "Ё": out.append("Йо")
            case "є": out.append("е")
            case "Є": out.append("Е")
            case "і", "ї", "ґ": out.append("и")
            case "І", "Ї", "Ґ": out.append("И")
            default: out.append(ch)
            }
        }
        return out
    }

    private func preserveCase(original: String, correctedLower: String) -> String {
        if original.first?.isUppercase == true { return correctedLower.capitalized }
        return correctedLower
    }

    private func collapseRepeats(_ text: String) -> String {
        let parts = text.split(separator: " ").map(String.init)
        var out: [String] = []
        var last = ""
        for t in parts { if t != last { out.append(t); last = t } }
        return out.joined(separator: " ")
    }

    /// BG-only filter + optional lexicon correction.
    private func filterAndCorrectBulgarian(_ s: String, correct: Bool) -> String {
        let noTags = s.replacingOccurrences(of: #"\[[^\]]+\]"#, with: "", options: .regularExpression)
        let mapped = mapForeignCyrillic(noTags)

        var kept: [String] = []
        let parts = mapped.split(whereSeparator: { $0.isWhitespace })
        kept.reserveCapacity(parts.count)

        var corrected = 0
        let maxCorrectionsPerSegment = 16

        for raw in parts {
            let token = String(raw)
            if token.unicodeScalars.allSatisfy({ allowedPunct.contains($0) }) {
                kept.append(token); continue
            }
            if token.contains("-") || token.contains("'") { kept.append(token); continue }
            if token.range(of: #"[A-Za-z0-9]"#, options: .regularExpression) != nil { continue }

            let ok = token.unicodeScalars.allSatisfy { bgAlphabet.contains($0) || allowedPunct.contains($0) }
            if ok {
                if correct, let corrector, corrected < maxCorrectionsPerSegment {
                    let low = token.lowercased()
                    let fixedLow = corrector.correct(low)
                    corrected += (fixedLow == low ? 0 : 1)
                    kept.append(preserveCase(original: token, correctedLower: fixedLow))
                } else {
                    kept.append(token)
                }
            }
        }

        var text = kept.joined(separator: " ")
        text = text.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        text = collapseRepeats(text)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func cyrillicRatio(in s: String) -> Double {
        let scalars = s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
        guard !scalars.isEmpty else { return 0 }
        let c = scalars.filter { isCyrillicScalar($0) }.count
        return Double(c) / Double(scalars.count)
    }
    private func isCyrillicScalar(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x0400...0x04FF, 0x0500...0x052F, 0x2DE0...0x2DFF, 0xA640...0xA69F, 0x1C80...0x1C8F, 0xFE2E...0xFE2F: return true
        default: return false
        }
    }

    // Slightly relaxed vs. previous strict pass so text actually appears again
    private let minCyrRatio = 0.35
    private let minBgLetters = 3

    private func oovRate(_ text: String) -> Double {
        guard let corrector else { return 0.5 }
        let words = text.split(whereSeparator: { !$0.isLetter })
        if words.isEmpty { return 1.0 }
        var oov = 0
        for w in words {
            if !corrector.isKnown(w.lowercased()) { oov += 1 }
        }
        return Double(oov) / Double(words.count)
    }

    private func suffixDelta(old oldText: String, new newText: String) -> String {
        if newText.count <= oldText.count { return "" }
        var i = 0
        let a = Array(oldText), b = Array(newText)
        let n = min(a.count, b.count)
        while i < n && a[i] == b[i] { i += 1 }
        return String(b.dropFirst(i))
    }

    private func process(emitFinal: Bool) {
        if isDecoding { return }
        if !emitFinal && !vadActive { return }  // only stream partials during speech
        isDecoding = true

        let baseWindow = Int(windowSec * sampleRate)
        let overlap    = Int(overlapSec * sampleRate)

        ringLock.lock()
        let take = min(ring.count, baseWindow)
        if take <= 0 { ringLock.unlock(); isDecoding = false; return }
        let start = max(0, take - (baseWindow - overlap))
        let primary = Array(ring[start..<take])

        // snapshot for fallback (up to 10s)
        let fbTake = min(ring.count, Int(10.0 * sampleRate))
        let fbStart = max(0, fbTake - (Int(10.0 * sampleRate) - overlap))
        let fallbackSlice = Array(ring[fbStart..<fbTake])
        ringLock.unlock()

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer { self.isDecoding = false }

            do {
                self.applyForcedParams()

                // 1) primary decode
                let seg1 = try await self.whisper.transcribe(audioFrames: primary)
                var out1 = seg1.map(\.text).joined()
                out1 = self.filterAndCorrectBulgarian(out1, correct: emitFinal)
                let score1 = self.oovRate(out1)

                var chosen = out1
                var chosenScore = score1

                // 2) fallback decode if output looks unlikely
                if emitFinal, chosen.isEmpty || chosenScore >= 0.40 {
                    let seg2 = try await self.whisper.transcribe(audioFrames: fallbackSlice)
                    var out2 = seg2.map(\.text).joined()
                    out2 = self.filterAndCorrectBulgarian(out2, correct: true)
                    let score2 = self.oovRate(out2)

                    let len1 = out1.unicodeScalars.filter { self.isCyrillicScalar($0) }.count
                    let len2 = out2.unicodeScalars.filter { self.isCyrillicScalar($0) }.count
                    if score2 + (len2 > len1 ? -0.03 : 0.0) < chosenScore {
                        chosen = out2; chosenScore = score2
                    }
                }

                let text = chosen.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }

                let cyrRatio = self.cyrillicRatio(in: text)
                let cyrCount = text.unicodeScalars.filter { self.isCyrillicScalar($0) }.count
                if cyrRatio < self.minCyrRatio || cyrCount < self.minBgLetters { return }

                if emitFinal {
                    let delta = self.lastFinalAccumulated.isEmpty ? text : self.suffixDelta(old: self.lastFinalAccumulated, new: text)
                    guard !delta.isEmpty else { return }
                    self.lastFinalAccumulated += delta
                    DispatchQueue.main.async { self.onFinal?(delta) }
                    self.ringLock.lock(); self.ring.removeAll(); self.ringLock.unlock()
                } else {
                    if self.lastPartialAccumulated.isEmpty {
                        self.lastPartialAccumulated = text
                        DispatchQueue.main.async { self.onPartial?(text) }
                    } else {
                        let delta = self.suffixDelta(old: self.lastPartialAccumulated, new: text)
                        guard !delta.isEmpty else { return }
                        self.lastPartialAccumulated = text
                        DispatchQueue.main.async { self.onPartial?(delta) }
                    }
                }
            } catch {
                // ignore; next tick
            }
        }
    }

    // MARK: - Model loader / finder

    private static func loadModel(at url: URL) -> Whisper {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = (attrs[ .size ] as? NSNumber)?.int64Value {
            print("🔎 Whisper model at:", url.path, "size:", size, "bytes")
        }
        let tmp = fm.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
        try? fm.removeItem(at: tmp)
        do { try fm.copyItem(at: url, to: tmp); return Whisper(fromFileURL: tmp) }
        catch { return Whisper(fromFileURL: url) }
    }

    static func findBundledModelURL(bundle: Bundle = .main) -> URL? {
        let names = [
            "ggml-base-q5_1",  "ggml-base",
            "ggml-small-q5_1", "ggml-small",
            "ggml-tiny-q5_1",  "ggml-tiny"
        ]
        for sub in ["Models", nil as String?] {
            let urls = bundle.urls(forResourcesWithExtension: "bin", subdirectory: sub) ?? []
            for name in names {
                if let u = urls.first(where: { $0.deletingPathExtension().lastPathComponent == name }) { return u }
            }
        }
        return nil
    }
}
