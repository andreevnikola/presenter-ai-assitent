import Foundation

/// Bulgarian spell-corrector used to post-process Whisper output.
/// - Hash-set vocab for O(1) hits
/// - Buckets by first letter + length±1 for fuzzy
/// - Optional hotwords (deck terms) are preferred
/// - Frequency tie-break via line order in bg_words.txt (earlier = more common)
/// - “Skeleton” index (vowel-stripped, щ→ш, ю→у, я→а) for tough misspellings
/// - Tiny LRU cache
final class BGSpellCorrector {

    // MARK: Stored data
    fileprivate let vocab: Set<String>
    private let rank: [String: Int]                    // lower is better (more common)
    private var buckets: [String: [String]] = [:]      // "first_len"
    private var skeletonIndex: [String: [String]] = [:]
    private var hot: Set<String> = []                  // boosted words (deck)
    private let cache = NSCache<NSString, NSString>()  // correction cache

    // MARK: Init / Loader
    private init(words: [String]) {
        self.vocab = Set(words)
        var r: [String: Int] = [:]
        r.reserveCapacity(words.count)
        // earlier in list = more frequent
        for (i, w) in words.enumerated() { r[w] = i + 1 }
        self.rank = r

        // build buckets + skeletons
        for w in words {
            guard let f = w.first else { continue }
            let key0 = "\(f)_\(w.count)"
            let keyP = "\(f)_\(w.count+1)"
            let keyM = "\(f)_\(w.count-1)"
            buckets[key0, default: []].append(w)
            buckets[keyP, default: []].append(w)
            buckets[keyM, default: []].append(w)
            let sk = BGSpellCorrector.skeleton(w)
            skeletonIndex[sk, default: []].append(w)
        }

        cache.countLimit = 2000
    }

    /// Load from bundle (Resources/bg_words.txt or bundle root)
    static func loadFromBundle(fileName: String = "bg_words",
                               ext: String = "txt",
                               bundle: Bundle = .main) -> BGSpellCorrector? {
        // Try Resources/ then root
        if let u = bundle.url(forResource: fileName, withExtension: ext, subdirectory: "Resources"),
           let words = BGSpellCorrector.readWords(u) {
            return BGSpellCorrector(words: words)
        }
        if let u = bundle.url(forResource: fileName, withExtension: ext),
           let words = BGSpellCorrector.readWords(u) {
            return BGSpellCorrector(words: words)
        }
        return nil
    }

    private static func readWords(_ url: URL) -> [String]? {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text.split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    // MARK: Public helpers
    func isKnown(_ tokenLower: String) -> Bool { vocab.contains(tokenLower) }

    /// Set / replace hotwords (e.g., current slide’s title + bullets)
    func setHotwords(_ words: [String]) {
        hot = Set(words.map { $0.lowercased() })
        cache.removeAllObjects() // small cache, easy to reset
    }

    // MARK: Correction
    func correct(_ tokenLower: String) -> String {
        if tokenLower.count <= 2 { return tokenLower }         // tiny words: don’t touch
        if let hit = cache.object(forKey: tokenLower as NSString) {
            return hit as String
        }
        if vocab.contains(tokenLower) {
            cache.setObject(tokenLower as NSString, forKey: tokenLower as NSString)
            return tokenLower
        }

        guard let f = tokenLower.first else { return tokenLower }

        // 1) distance candidates (first letter + len±1)
        var cands: [String] = []
        cands += buckets["\(f)_\(tokenLower.count)"] ?? []
        cands += buckets["\(f)_\(tokenLower.count+1)"] ?? []
        cands += buckets["\(f)_\(tokenLower.count-1)"] ?? []

        var best = tokenLower
        var bestScore = 1_000_000.0

        // tuning
        let maxDist = tokenLower.count <= 4 ? 2 : 3

        for c in cands {
            let d = BGSpellCorrector.damerau(tokenLower, c, maxDist: maxDist)
            if d < 0 { continue }
            var score = Double(d)

            // hotword bonus
            if hot.contains(c) { score -= 0.75 }

            // frequency tie-break
            if let rk = rank[c] {
                // earlier lines (more common) get tiny bonus; bounded
                score -= min(0.50, 2000.0 / Double(rk + 100))
            }

            if score < bestScore {
                bestScore = score
                best = c
                if bestScore <= 0 { break }
            }
        }

        // 2) skeleton fallback (for heavy misspells) if nothing good
        if best == tokenLower {
            let sk = BGSpellCorrector.skeleton(tokenLower)
            if let list = skeletonIndex[sk] {
                for c in list {
                    let d = BGSpellCorrector.damerau(tokenLower, c, maxDist: maxDist + 1)
                    if d < 0 { continue }
                    var score = Double(d) + 0.4 // slightly penalize skeleton path
                    if hot.contains(c) { score -= 0.75 }
                    if let rk = rank[c] { score -= min(0.50, 2000.0 / Double(rk + 100)) }
                    if score < bestScore { bestScore = score; best = c }
                }
            }
        }

        cache.setObject(best as NSString, forKey: tokenLower as NSString)
        return best
    }

    // MARK: Internals

    /// Bulgarian-ish skeleton: remove vowels/й/ь/ъ; normalize щ→ш, ю→у, я→а.
    private static func skeleton(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            switch u {
            case "а","е","и","о","у","ъ","ь","й","А","Е","И","О","У","Ъ","Ь","Й":
                continue
            case "щ","Щ":
                out.append("ш")
            case "ю","Ю":
                out.append("у")
            case "я","Я":
                out.append("а")
            default:
                out.append(UnicodeScalar(u.value)!)
            }
        }
        return String(out).lowercased()
    }

    /// Damerau-Levenshtein with early abort (returns −1 if > maxDist)
    private static func damerau(_ a: String, _ b: String, maxDist: Int) -> Int {
        if a == b { return 0 }
        let n = a.count, m = b.count
        if abs(n - m) > maxDist { return -1 }
        let A = Array(a), B = Array(b)
        var prev = Array(0...m)
        var curr = Array(repeating: 0, count: m + 1)
        var prevPrev = prev
        for i in 1...n {
            curr[0] = i
            var rowMin = curr[0]
            for j in 1...m {
                let cost = (A[i-1] == B[j-1]) ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j-1] + 1, prev[j-1] + cost)
                if i > 1 && j > 1 && A[i-1] == B[j-2] && A[i-2] == B[j-1] {
                    curr[j] = min(curr[j], prevPrev[j-2] + cost)
                }
                rowMin = min(rowMin, curr[j])
            }
            if rowMin > maxDist { return -1 }
            prevPrev = prev; prev = curr
        }
        return prev[m] > maxDist ? -1 : prev[m]
    }
}
