import Foundation

/// Tiny Bulgarian spell-corrector for Whisper post-processing.
/// - Loads a word list from Resources/bg_words.txt (one word per line, UTF-8)
/// - Buckets by first letter + length to keep it fast on-device
/// - Corrects tokens within small edit distance (Damerau-Levenshtein)
final class BGSpellCorrector {

    private let vocab: Set<String>
    private var buckets: [String: [String]] = [:]

    private init(words: [String]) {
        self.vocab = Set(words)
        for w in words {
            guard let f = w.first else { continue }
            let key = "\(f)_\(w.count)"
            buckets[key, default: []].append(w)
            // Add +/-1 length buckets to widen search a bit
            buckets["\(f)_\(w.count+1)", default: []].append(w)
            buckets["\(f)_\(w.count-1)", default: []].append(w)
        }
    }
    
    func isKnown(_ tokenLower: String) -> Bool { vocab.contains(tokenLower) }

    /// Load from Resources/bg_words.txt (UTF-8). If missing, returns nil (safe).
    static func loadFromBundle(fileName: String = "bg_words", ext: String = "txt", bundle: Bundle = .main) -> BGSpellCorrector? {
        guard let url = bundle.url(forResource: fileName, withExtension: ext) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let words = text.split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        return BGSpellCorrector(words: words)
    }
    
    private let cache = NSCache<NSString, NSString>()

    /// Correct a single lowercase token; returns original if already valid or no good candidate.
    func correct(_ tokenLower: String) -> String {
        if let hit = cache.object(forKey: tokenLower as NSString) {
                    return hit as String
                }
                if vocab.contains(tokenLower) {
                    cache.setObject(tokenLower as NSString, forKey: tokenLower as NSString)
                    return tokenLower
                }
        
        if tokenLower.count <= 2 { return tokenLower } 

        guard let f = tokenLower.first else { return tokenLower }
        // Pull candidates from buckets with similar first letter and length±1
        var candidates: [String] = []
        candidates += buckets["\(f)_\(tokenLower.count)"] ?? []
        candidates += buckets["\(f)_\(tokenLower.count+1)"] ?? []
        candidates += buckets["\(f)_\(tokenLower.count-1)"] ?? []
        if candidates.isEmpty { return tokenLower }

        var best = tokenLower
        var bestDist = 3 // max distance we’ll accept (2 for short words)
        if tokenLower.count <= 4 { bestDist = 2 }

        for c in candidates {
            let d = damerauLevenshtein(tokenLower, c, maxDist: bestDist)
            if d >= 0 && d < bestDist {
                bestDist = d
                best = c
                if bestDist == 0 { break }
            }
        }
        let result = best
                cache.setObject(result as NSString, forKey: tokenLower as NSString)
                return result
    }

    // MARK: - Damerau-Levenshtein with early abort
    private func damerauLevenshtein(_ a: String, _ b: String, maxDist: Int) -> Int {
        if a == b { return 0 }
        let n = a.count, m = b.count
        if abs(n - m) > maxDist { return -1 }

        let aArr = Array(a), bArr = Array(b)
        var prev = Array(0...m)
        var curr = Array(repeating: 0, count: m + 1)
        var prevPrev = prev

        for i in 1...n {
            curr[0] = i
            var rowMin = curr[0]
            for j in 1...m {
                let cost = (aArr[i-1] == bArr[j-1]) ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,          // deletion
                    curr[j-1] + 1,        // insertion
                    prev[j-1] + cost      // substitution
                )
                if i > 1 && j > 1 && aArr[i-1] == bArr[j-2] && aArr[i-2] == bArr[j-1] {
                    curr[j] = min(curr[j], prevPrev[j-2] + cost) // transposition
                }
                rowMin = min(rowMin, curr[j])
            }
            if rowMin > maxDist { return -1 } // early abort
            prevPrev = prev
            prev = curr
        }
        return prev[m] > maxDist ? -1 : prev[m]
    }
}
