import Foundation
import AVFoundation
import AVFAudio
import SwiftWhisper

/// Whisper engine:
///  • Voice processing on device when possible
///  • Pre-emphasis + light RMS normalization
///  • VAD-gated sliding window
///  • Two-pass: BG transcription + EN translation
///  • Loads model from bundle (no /tmp) and chdir() to bundle dir so C loader sees the file & encoder
final class WhisperSpeechEngine: NSObject, ASREngine, @unchecked Sendable {

    // MARK: ASREngine contract
    var isRunning: Bool { running }
    var onPartial: ((String) -> Void)?
    var onFinal:   ((String) -> Void)?

    // Extra for EN
    var onTranslatedPartial: ((String) -> Void)?
    var onTranslatedFinal:   ((String) -> Void)?

    // MARK: Stored
    private let modelURL: URL
    private var whisper: Whisper

    // Init — load from bundle path (no copy), chdir to its folder
    init(modelURL: URL) {
        self.modelURL = modelURL
        self.whisper = WhisperSpeechEngine.loadModel(at: modelURL)
        super.init()
        applyParamsForBulgarian()
    }

    // MARK: Lifecycle
    func start() throws {
        guard !running else { return }

        // Mic permission
        if #available(iOS 17.0, *) {
            let perm = AVAudioApplication.shared.recordPermission
            switch perm {
            case .undetermined:
                AVAudioApplication.requestRecordPermission { _ in }
                throw NSError(domain: "ASR", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Permission requested. Allow mic, then tap Start again."])
            case .denied:
                throw NSError(domain: "ASR", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Microphone permission denied."])
            case .granted: break
            @unknown default: break
            }
        } else {
            let s = AVAudioSession.sharedInstance()
            switch s.recordPermission {
            case .undetermined:
                s.requestRecordPermission { _ in }
                throw NSError(domain: "ASR", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Permission requested. Allow mic, then tap Start again."])
            case .denied:
                throw NSError(domain: "ASR", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Microphone permission denied."])
            case .granted: break
            @unknown default: break
            }
        }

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
            throw NSError(domain: "ASR", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid mic format."])
        }

        let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                      sampleRate: sampleRate, channels: 1, interleaved: false)!
        guard let conv = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw NSError(domain: "ASR", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to create format converter."])
        }
        converter = conv

        resetState()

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

            // --- Pre-emphasis ---
            var prev = self.preEmphasisPrev
            for i in 0..<n {
                let x = p[i]
                let y = x - self.preEmphasisAlpha * prev
                p[i] = y
                prev = x
            }
            self.preEmphasisPrev = prev

            // --- Light RMS normalization (~ -20 dBFS) ---
            var sum: Float = 0
            for i in 0..<n { let s = p[i]; sum += s * s }
            let rms = sqrt(sum / Float(max(1, n)))
            let target: Float = 0.1
            if rms > 1e-4 {
                var g = target / rms
                if g > 5.0 { g = 5.0 }
                for i in 0..<n { p[i] = max(-1, min(1, p[i] * g)) }
            }

            // --- VAD ---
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
                        self.ringLock.lock(); self.ring.removeAll(); self.ringLock.unlock()
                        self.lastPartialBG = ""
                        self.lastPartialEN = ""
                    }
                } else { self.vadVoiceCount = 0 }
            } else {
                if self.emaDb < stopThresh {
                    self.vadSilenceCount += 1
                    if self.vadSilenceCount >= self.vadReleaseFrames {
                        self.vadActive = false
                        self.vadVoiceCount = 0
                        self.process(emitFinal: true)
                    }
                } else { self.vadSilenceCount = 0 }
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

        // decode ticker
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

    func setLanguage(_ id: String) { /* fixed to BG */ }
    func setContextHints(_ hints: [String]) { /* no-op */ }

    // MARK: Private

    private let audioEngine = AVAudioEngine()
    private var converter: AVAudioConverter?

    private var ring: [Float] = []
    private let ringLock = NSLock()
    private var running = false
    private var timer: DispatchSourceTimer?

    private let decodeQueue = DispatchQueue(label: "asr.decode.queue", qos: .userInitiated)
    private var isDecoding = false

    // windows
    private let sampleRate: Double = 16_000
    private let windowSec: Double  = 8.0
    private let overlapSec: Double = 0.8
    private let hopSec: Double     = 0.8

    // pre-emphasis
    private var preEmphasisPrev: Float = 0
    private let preEmphasisAlpha: Float = 0.95

    // VAD
    private var vadActive = false
    private var emaDb: Double = -80
    private var ambientDb: Double = -80
    private let vadAttackFrames = 2
    private let vadReleaseFrames = 8
    private var vadVoiceCount = 0
    private var vadSilenceCount = 0

    // dedupers
    private var lastPartialBG = ""
    private var lastFinalBG   = ""
    private var lastPartialEN = ""
    private var lastFinalEN   = ""

    private var lastENEmit: CFAbsoluteTime = 0
    private let enEmitInterval: Double = 1.0

    private func resetState() {
        vadActive = false; emaDb = -80; ambientDb = -80
        vadVoiceCount = 0; vadSilenceCount = 0
        preEmphasisPrev = 0
        ringLock.lock(); ring.removeAll(); ringLock.unlock()
        lastPartialBG = ""; lastFinalBG = ""
        lastPartialEN = ""; lastFinalEN = ""
        lastENEmit = 0
    }

    private func applyParamsForBulgarian() {
        var p = whisper.params
        p.language    = .bulgarian
        p.translate   = false
        p.temperature = 0
        whisper.params = p
    }

    private func applyParamsForEnglish() {
        var p = whisper.params
        p.language    = .bulgarian   // source
        p.translate   = true         // to EN
        p.temperature = 0
        whisper.params = p
    }

    private func postProcessBG(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)

        let tokens = s.split(separator: " ").map(String.init)
        var out: [String] = []
        for t in tokens {
            if needsSplit(t) {
                let arr = Array(t.lowercased())
                var best: String? = nil
                for i in 2..<max(3, arr.count - 1) {
                    let a = String(arr[0..<i]); let b = String(arr[i..<arr.count])
                    if shortCommonBG.contains(a) && shortCommonBG.contains(b) { best = a + " " + b; break }
                    if shortCommonBG.contains(a), b.count == 1, ["й","ь"].contains(b) { best = a; break }
                }
                out.append(best ?? t)
            } else {
                out.append(t)
            }
        }
        return out.joined(separator: " ")
    }

    private func postProcessEN(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"\s{2,}"#, with: " ",
                                 options: .regularExpression)
           .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func needsSplit(_ t: String) -> Bool {
        if t.count < 4 || t.count > 8 { return false }
        if t.rangeOfCharacter(from: .decimalDigits) != nil { return false }
        if t.contains("-") { return false }
        let scalars = t.unicodeScalars
        let cyr = scalars.filter { ("А"..."я").contains(Character($0)) }.count
        return Double(cyr) / Double(max(1, scalars.count)) > 0.8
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

    private func process(emitFinal: Bool) {
        if isDecoding { return }
        if !emitFinal && !vadActive { return }
        guard let primary = snapshotWindow() else { return }

        isDecoding = true
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer { self.isDecoding = false }
            do {
                // Pass 1: BG
                self.applyParamsForBulgarian()
                let segsBG = try await self.whisper.transcribe(audioFrames: primary)
                let rawBG = segsBG.map(\.text).joined()
                let textBG = self.postProcessBG(rawBG)

                if !textBG.isEmpty {
                    if emitFinal {
                        let deltaBG = self.lastFinalBG.isEmpty ? textBG : self.suffixDelta(old: self.lastFinalBG, new: textBG)
                        if !deltaBG.isEmpty {
                            self.lastFinalBG += deltaBG
                            DispatchQueue.main.async { self.onFinal?(deltaBG) }
                        }
                    } else {
                        if self.lastPartialBG.isEmpty {
                            self.lastPartialBG = textBG
                            DispatchQueue.main.async { self.onPartial?(textBG) }
                        } else {
                            let d = self.suffixDelta(old: self.lastPartialBG, new: textBG)
                            if !d.isEmpty {
                                self.lastPartialBG = textBG
                                DispatchQueue.main.async { self.onPartial?(d) }
                            }
                        }
                    }
                }

                // Pass 2: EN
                self.applyParamsForEnglish()
                let now = CFAbsoluteTimeGetCurrent()
                let shouldEmitENPartial = !emitFinal && (now - self.lastENEmit >= self.enEmitInterval)

                if emitFinal || shouldEmitENPartial {
                    let segsEN = try await self.whisper.transcribe(audioFrames: primary)
                    let textEN = self.postProcessEN(segsEN.map(\.text).joined())
                    if !textEN.isEmpty {
                        if emitFinal {
                            let dEN = self.lastFinalEN.isEmpty ? textEN : self.suffixDelta(old: self.lastFinalEN, new: textEN)
                            if !dEN.isEmpty {
                                self.lastFinalEN += dEN
                                DispatchQueue.main.async { self.onTranslatedFinal?(dEN) }
                            }
                            self.decodeQueue.async { [weak self] in
                                guard let self else { return }
                                self.ringLock.lock(); self.ring.removeAll(); self.ringLock.unlock()
                            }
                            self.lastPartialEN = ""
                        } else {
                            if self.lastPartialEN.isEmpty {
                                self.lastPartialEN = textEN
                                DispatchQueue.main.async { self.onTranslatedPartial?(textEN) }
                            } else {
                                let d = self.suffixDelta(old: self.lastPartialEN, new: textEN)
                                if !d.isEmpty {
                                    self.lastPartialEN = textEN
                                    DispatchQueue.main.async { self.onTranslatedPartial?(d) }
                                }
                            }
                            self.lastENEmit = now
                        }
                    }
                }

            } catch {
                // swallow
            }
        }
    }

    // MARK: Model loader / finder

    private static func loadModel(at url: URL) -> Whisper {
        // Log and sanity-check
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value {
            print("🔎 Whisper .bin:", url.path, "size:", size, "bytes")
        } else {
            print("❌ Could not stat model at:", url.path)
        }

        // Ensure CoreML encoder folder is next to the .bin
        let encURL = guessEncoderURL(forModelURL: url)
        let exists = (try? encURL.checkResourceIsReachable()) ?? false
        if exists {
            print("✅ Found Core ML encoder at:", encURL.path)
        } else {
            print("⚠️ Encoder not found next to .bin. Expected at:", encURL.path)
        }

        // CRITICAL: set working directory to the folder that contains the .bin and encoder,
        // because the C loader is using only the filename internally.
        let dir = url.deletingLastPathComponent()
        let ok = fm.changeCurrentDirectoryPath(dir.path)
        print("📁 chdir -> \(dir.path): \(ok)")

        // Load directly from bundle path
        return Whisper(fromFileURL: url)
    }

    private static func guessEncoderURL(forModelURL url: URL) -> URL {
        let baseName = url.deletingPathExtension().lastPathComponent
        let trunk: String
        if let range = baseName.range(of: "-q") {
            trunk = String(baseName[..<range.lowerBound])
        } else {
            trunk = baseName
        }
        return url.deletingLastPathComponent()
            .appendingPathComponent(trunk + "-encoder.mlmodelc", isDirectory: true)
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

// Very common short Bulgarian words for split heuristic
private let shortCommonBG: Set<String> = [
    "аз","ти","той","тя","то","ние","вие","те",
    "и","в","с","за","на","по","от","до","при","към","над","под","между",
    "не","да","ли","ще","съм","си","са","сме","сте","го","ми","ви","ни","ги",
    "как","си","се","що","той","тая","това","тук","там","няма"
]
