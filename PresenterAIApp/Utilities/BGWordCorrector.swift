//
//  BGWordCorrector.swift
//  PresenterAIApp
//
//  Created by Nikola Andreev on 15.08.25.
//


import Foundation

/// Very small, fast dictionary corrector for Bulgarian tokens.
/// - Uses a lexicon from `bg_words.txt` in the bundle (one word per line, UTF-8).
/// - Candidate set is limited by first letter and length window to stay fast on-device.
/// - Prefers exact/hint matches; otherwise allows edit distance ≤ 2.
final class BGWordCorrector {

    private let lexicon: Set<String>
    private let bucketsByLen: [Int: [String]]
    private let bucketsByFirst: [Character: [String]]

    init(words: [String]) {
        let clean = words.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                         .filter { !$0.isEmpty }
        self.lexicon = Set(clean)
        var byLen: [Int: [String]] = [:]
        var byFirst: [Character: [String]] = [:]
        for w in clean {
            byLen[w.count, default: []].append(w)
            if let f = w.first { byFirst[f, default: []].append(w) }
        }
        self.bucketsByLen = byLen
        self.bucketsByFirst = byFirst
    }

    static func loadFromBundle(resourceName: String = "bg_words", ext: String = "txt", bundle: Bundle = .main) -> BGWordCorrector {
        if let url = bundle.url(forResource: resourceName, withExtension: ext),
           let data = try? Data(contentsOf: url),
           let text = String(data: data, encoding: .utf8) {
            let words = text.components(separatedBy: .newlines)
            return BGWordCorrector(words: words)
        }
        // Fallback: a tiny core set (works without file, just less help)
        let fallback = ["здравей","здравейте","как","си","съм","ние","вие","има","няма",
                        "добре","благодаря","моля","ден","вечер","време","въпрос","отговор",
                        "маршрут","пътуване","клиент","резервация","европа","азия","африка"]
        return BGWordCorrector(words: fallback)
    }

    /// Correct a single token. Returns the original token if it's already good or no better candidate exists.
    func correct(token: String, hints: Set<String>) -> String {
        let w = token.lowercased()

        // Heuristics: keep very short tokens, digits, or tokens with mixed alphabets.
        if w.count <= 2 { return token }
        if w.rangeOfCharacter(from: .decimalDigits) != nil { return token }
        if !isMostlyCyrillic(w) { return token }

        if lexicon.contains(w) { return token }
        if let hit = hints.first(where: { $0 == w }) { return hit } // exact hint wins

        let first = w.first ?? "?"
        let len = w.count

        // Candidate pool: same first letter + near lengths (len-1...len+1)
        var pool: [String] = []
        for L in max(2, len - 1)...(len + 1) {
            if let arr = bucketsByLen[L] { pool.append(contentsOf: arr) }
        }
        if let arr = bucketsByFirst[first] { pool.append(contentsOf: arr) }

        // Merge hints (prefer them) and unique
        pool.append(contentsOf: hints)
        pool = Array(Set(pool))

        var best = w
        var bestScore = Int.max

        for cand in pool {
            // quick filters
            if abs(cand.count - len) > 2 { continue }
            if cand.first != first { continue }

            let d = editDistance(w, cand, limit: 2)
            if d < bestScore {
                bestScore = d
                best = cand
                if d == 0 { break }
            }
        }

        // Only accept small edits
        if bestScore <= 2 {
            // Preserve capitalization if original looked capitalized
            if token.first?.isUppercase == true {
                return best.prefix(1).uppercased() + best.dropFirst()
            }
            return best
        }
        return token
    }

    // MARK: helpers

    private func isMostlyCyrillic(_ s: String) -> Bool {
        let scalars = s.unicodeScalars.filter { !$0.properties.isWhitespace }
        guard !scalars.isEmpty else { return false }
        let cyr = scalars.filter { ("А"..."я").contains(Character($0)) }
        return Double(cyr.count) / Double(scalars.count) > 0.7
    }

    /// Banded Levenshtein with early exit.
    private func editDistance(_ a: String, _ b: String, limit: Int) -> Int {
        if a == b { return 0 }
        let A = Array(a), B = Array(b)
        let n = A.count, m = B.count
        if abs(n - m) > limit { return limit + 1 }

        var prev = Array(0...m)
        var curr = Array(repeating: 0, count: m + 1)

        for i in 1...n {
            curr[0] = i
            var rowMin = curr[0]
            for j in 1...m {
                let cost = (A[i - 1] == B[j - 1]) ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
                rowMin = min(rowMin, curr[j])
            }
            if rowMin > limit { return limit + 1 }
            swap(&prev, &curr)
        }
        return prev[m]
    }
}
