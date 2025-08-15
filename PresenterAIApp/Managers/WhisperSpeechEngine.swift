import Foundation
import AVFoundation
import AVFAudio
import SwiftWhisper

final class WhisperSpeechEngine: NSObject, ASREngine, @unchecked Sendable {

    // MARK: - ASREngine
    var isRunning: Bool { running }
    var onPartial: ((String) -> Void)?
    var onFinal:   ((String) -> Void)?

    func setLanguage(_ id: String) { /* locked to BG */ }

    func setContextHints(_ hints: [String]) {
        contextHints = Set(hints.map { $0.lowercased() }.filter { !$0.isEmpty })
    }

    // MARK: - Stored
    private let modelURL: URL
    private var whisper: Whisper
    private var corrector = BGWordCorrector.loadFromBundle()
    private var contextHints: Set<String> = []

    init(modelURL: URL) {
        self.modelURL = modelURL
        self.whisper = WhisperSpeechEngine.loadModel(at: modelURL)
        super.init()
        applyParamsForBulgarian()
    }

    // MARK: - Start / Stop
    func start() throws {
        guard !running else { return }

        // Permissions (iOS 16/17)
        if #available(iOS 17.0, *) {
            let perm = AVAudioApplication.shared.recordPermission
            switch perm {
            case .undetermined:
                AVAudioApplication.requestRecordPermission { _ in }
                throw NSError(domain: "ASR", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Разрешете микрофона и стартирайте отново."])
            case .denied:
                throw NSError(domain: "ASR", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Достъпът до микрофона е отказан."])
            case .granted: break
            @unknown default: break
            }
        } else {
            let s = AVAudioSession.sharedInstance()
            switch s.recordPermission {
            case .undetermined:
                s.requestRecordPermission { _ in }
                throw NSError(domain: "ASR", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Разрешете микрофона и стартирайте отново."])
            case .denied:
                throw NSError(domain: "ASR", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Достъпът до микрофона е отказан."])
            case .granted: break
            @unknown default: break
            }
        }

        // Session
        let session = AVAudioSession.sharedInstance()
        #if targetEnvironment(simulator)
        let mode: AVAudioSession.Mode = .measurement
        #else
        let mode: AVAudioSession.Mode = .voiceChat
        #endif

        do {
            try session.setCategory(.playAndRecord, mode: mode,
                                    options: [.duckOthers, .allowBluetooth, .defaultToSpeaker])
        } catch {
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.duckOthers, .allowBluetooth, .defaultToSpeaker])
        }
        _ = try? session.setPreferredSampleRate(sampleRate)
        _ = try? session.setPreferredIOBufferDuration(0.01)
        _ = try? session.setPreferredInputNumberOfChannels(1)
        try session.setActive(true, options: [])

        let input = audioEngine.inputNode
        let inFormat = input.inputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
            throw NSError(domain: "ASR", code: 3, userInfo: [NSLocalizedDescriptionKey: "Невалиден входен формат."])
        }

        let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                      sampleRate: sampleRate, channels: 1, interleaved: false)!
        guard let conv = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw NSError(domain: "ASR", code: 4, userInfo: [NSLocalizedDescriptionKey: "Конверторът не може да се създаде."])
        }
        converter = conv

        resetState()

        // --- Warm-up: skip all work for the first N seconds ---
        warmupActive = true
        warmupUntil  = CACurrentMediaTime() + warmupSec
        // ------------------------------------------------------

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: inFormat) { [weak self] buffer, _ in
            guard let self else { return }

            // Skip everything while warming up (no CPU load)
            if self.warmupActive {
                if CACurrentMediaTime() >= self.warmupUntil { self.warmupActive = false }
                return
            }

            guard let converter = self.converter else { return }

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

            // Pre-emphasis
            var prev = self.preEmphasisPrev
            for i in 0..<n {
                let x = p[i]
                let y = x - self.preEmphasisAlpha * prev
                p[i] = y
                prev = x
            }
            self.preEmphasisPrev = prev

            // Light RMS normalization
            var sum: Float = 0
            for i in 0..<n { let s = p[i]; sum += s * s }
            let rms = sqrt(sum / Float(max(1, n)))
            let target: Float = 0.1
            if rms > 1e-4 {
                var g = target / rms
                if g > 5.0 { g = 5.0 }
                for i in 0..<n { p[i] = max(-1, min(1, p[i] * g)) }
            }

            // VAD (adaptive thresholds)
            var eSum: Float = 0
            for i in 0..<n { let s = p[i]; eSum += s * s }
            let rms2 = sqrt(eSum / Float(max(1, n)))
            let db  = 20.0 * log10(Double(rms2) + 1e-12)
            self.emaDb = 0.18 * db + 0.82 * self.emaDb
            if !self.vadActive {
                self.ambientDb = min(-20.0, max(-90.0, 0.05 * db + 0.95 * self.ambientDb))
            }

            let startThresh = max(self.ambientDb + 12.0, -65.0)
            let stopThresh  = max(self.ambientDb +  6.0, -75.0)

            if !self.vadActive {
                if self.emaDb > startThresh {
                    self.vadVoiceCount += 1
                    if self.vadVoiceCount >= self.vadAttackFrames {
                        self.vadActive = true
                        self.vadSilenceCount = 0
                        self.vadStartAt = CACurrentMediaTime()   // for early-partial mute
                        self.finalSentThisUtterance = false
                        self.ringLock.lock(); self.ring.removeAll(); self.ringLock.unlock()
                        self.lastPartialBG = ""
                    }
                } else {
                    self.vadVoiceCount = 0
                }
            } else {
                if self.emaDb < stopThresh {
                    self.vadSilenceCount += 1
                    if self.vadSilenceCount >= self.vadReleaseFrames {
                        self.vadActive = false
                        self.vadVoiceCount = 0
                        if !self.finalSentThisUtterance {
                            self.finalSentThisUtterance = true
                            self.process(emitFinal: true)          // exactly once per utterance
                        }
                    }
                } else {
                    self.vadSilenceCount = 0
                }
            }

            // Feed ring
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
        warmupActive = false
    }

    // MARK: - Private

    private let audioEngine = AVAudioEngine()
    private var converter: AVAudioConverter?

    private var ring: [Float] = []
    private let ringLock = NSLock()
    private var running = false
    private var timer: DispatchSourceTimer?

    private let decodeQueue = DispatchQueue(label: "asr.decode.queue", qos: .userInitiated)
    private var isDecoding = false

    // decode windows — a bit smaller to reduce repeats
    private let sampleRate: Double = 16_000
    private let windowSec: Double  = 6.0
    private let overlapSec: Double = 0.6
    private let hopSec: Double     = 0.6

    // pre-emphasis
    private var preEmphasisPrev: Float = 0
    private let preEmphasisAlpha: Float = 0.95

    // VAD + early-partial gating
    private var vadActive = false
    private var emaDb: Double = -80
    private var ambientDb: Double = -80
    private let vadAttackFrames = 2
    private let vadReleaseFrames = 8
    private var vadVoiceCount = 0
    private var vadSilenceCount = 0
    private var vadStartAt: CFTimeInterval = 0
    private var finalSentThisUtterance = false

    private let partialMuteAtStartSec: Double = 1.0
    private let minPartialChars: Int = 8
    private let minCyrRatio: Double = 0.60

    // Warm-up (mic start)
    private var warmupActive = false
    private var warmupUntil: CFTimeInterval = 0
    private let warmupSec: Double = 2.0    // ⬅️ longer cooldown

    // deduper
    private var lastPartialBG = ""
    private var lastFinalBG   = ""

    private func resetState() {
        vadActive = false; emaDb = -80; ambientDb = -80
        vadVoiceCount = 0; vadSilenceCount = 0
        preEmphasisPrev = 0
        ringLock.lock(); ring.removeAll(); ringLock.unlock()
        lastPartialBG = ""; lastFinalBG = ""
        finalSentThisUtterance = false
    }

    private func applyParamsForBulgarian() {
        var p = whisper.params
        p.language    = .bulgarian
        p.translate   = false
        p.temperature = 0
        whisper.params = p
    }

    private func cyrillicRatio(_ s: String) -> Double {
        let scalars = s.unicodeScalars.filter { !$0.properties.isWhitespace }
        guard !scalars.isEmpty else { return 0 }
        let cyr = scalars.filter { ("А"..."я").contains(Character($0)) }
        return Double(cyr.count) / Double(scalars.count)
    }

    private func postProcessBG(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return s }

        // token-by-token correction
        let pieces = s.split(separator: " ").map(String.init)
        var out: [String] = []
        for t in pieces {
            let clean = t.trimmingCharacters(in: .punctuationCharacters)
            if clean.isEmpty { out.append(t); continue }
            let fixed = corrector.correct(token: clean, hints: contextHints)
            if t.hasSuffix(".") || t.hasSuffix(",") || t.hasSuffix("!") || t.hasSuffix("?") {
                out.append(fixed + String(t.last!))
            } else {
                out.append(fixed)
            }
        }
        return out.joined(separator: " ")
    }

    private func suffixDelta(old oldText: String, new newText: String) -> String {
        if newText.count <= oldText.count { return "" }
        var i = 0
        let a = Array(oldText), b = Array(newText)
        let n = min(a.count, b.count)
        while i < n && a[i] == b[i] { i += 1 }
        return String(b.dropFirst(i))
    }

    private func snapshotWindow() -> [Float]? {
        let baseWindow = Int(windowSec * sampleRate)
        let overlap    = Int(overlapSec * sampleRate)
        ringLock.lock()
        let take = min(ring.count, baseWindow)
        if take <= 0 { ringLock.unlock(); return nil }
        let start = max(0, take - (baseWindow - overlap))
        let primary = Array(ring[start..<take])
        ringLock.unlock()
        return primary
    }

    private func trimRingToTail(_ sec: Double) {
        ringLock.lock()
        let keep = Int(sec * sampleRate)
        if ring.count > keep { ring = Array(ring.suffix(keep)) }
        ringLock.unlock()
    }

    private func process(emitFinal: Bool) {
        if isDecoding { return }
        if !emitFinal && !vadActive { return }
        guard let primary = snapshotWindow() else { return }

        isDecoding = true
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer { self.isDecoding = false }
            do {
                self.applyParamsForBulgarian()
                let segs = try await self.whisper.transcribe(audioFrames: primary)
                let rawBG = segs.map(\.text).joined()
                let textBG = self.postProcessBG(rawBG)
                guard !textBG.isEmpty else { return }

                if emitFinal {
                    // Emit whole final once
                    if self.lastFinalBG != textBG {
                        self.lastFinalBG = textBG
                        DispatchQueue.main.async { self.onFinal?(textBG) }
                    }
                    self.decodeQueue.async { [weak self] in
                        guard let self else { return }
                        self.ringLock.lock(); self.ring.removeAll(); self.ringLock.unlock()
                    }
                    self.lastPartialBG = ""
                } else {
                    // Early-partial gates
                    let now = CACurrentMediaTime()
                    if now - self.vadStartAt < self.partialMuteAtStartSec { return }
                    guard textBG.count >= self.minPartialChars else { return }
                    guard self.cyrillicRatio(textBG) >= self.minCyrRatio else { return }

                    if self.lastPartialBG.isEmpty {
                        self.lastPartialBG = textBG
                        DispatchQueue.main.async { self.onPartial?(textBG) }
                        self.trimRingToTail(3.0) // don’t keep old audio → fewer repeats
                    } else {
                        let d = self.suffixDelta(old: self.lastPartialBG, new: textBG)
                        if !d.isEmpty {
                            self.lastPartialBG = textBG
                            DispatchQueue.main.async { self.onPartial?(d) }
                            if d.count >= 12 { self.trimRingToTail(3.0) }
                        }
                    }
                }
            } catch {
                // ignore; next tick will try again
            }
        }
    }

    // MARK: - Model loader / finder
    private static func loadModel(at url: URL) -> Whisper {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value {
            print("🔎 Whisper .bin:", url.path, "size:", size, "bytes")
        }
        let encURL = guessEncoderURL(forModelURL: url)
        let exists = (try? encURL.checkResourceIsReachable()) ?? false
        if exists { print("✅ Found Core ML encoder at:", encURL.path) }
        let dir = url.deletingLastPathComponent()
        _ = fm.changeCurrentDirectoryPath(dir.path) // allows C loader to find the file by name
        return Whisper(fromFileURL: url)
    }

    private static func guessEncoderURL(forModelURL url: URL) -> URL {
        let baseName = url.deletingPathExtension().lastPathComponent
        let trunk: String
        if let r = baseName.range(of: "-q") { trunk = String(baseName[..<r.lowerBound]) } else { trunk = baseName }
        return url.deletingLastPathComponent().appendingPathComponent(trunk + "-encoder.mlmodelc", isDirectory: true)
    }

    static func findBundledModelURL(bundle: Bundle = .main) -> URL? {
        let names = ["ggml-small-q5_1","ggml-small","ggml-base-q5_1","ggml-base","ggml-tiny-q5_1","ggml-tiny"]
        for sub in ["Models", nil as String?] {
            let urls = bundle.urls(forResourcesWithExtension: "bin", subdirectory: sub) ?? []
            for name in names {
                if let u = urls.first(where: { $0.deletingPathExtension().lastPathComponent == name }) { return u }
            }
        }
        return nil
    }
}
