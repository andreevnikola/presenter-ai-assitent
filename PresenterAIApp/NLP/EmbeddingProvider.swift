import Foundation

public protocol EmbeddingProvider {
    func embed(_ text: String) -> [Float] // L2-normalized
}

public final class SimpleHashingEmbeddingProvider: EmbeddingProvider {
    private let dim: Int
    private let useBigrams: Bool
    private let lowercased: Bool

    public init(dim: Int = 384, useBigrams: Bool = true, lowercased: Bool = true) {
        precondition(dim > 0)
        self.dim = dim
        self.useBigrams = useBigrams
        self.lowercased = lowercased
    }

    public func embed(_ text: String) -> [Float] {
        let tokens = tokenize(text, lowercased: lowercased)
        if tokens.isEmpty { return unitVector(of: dim) }

        var vec = Array<Float>(repeating: 0, count: dim)

        // Unigrams
        for tok in tokens {
            vec[hashToSlot(tok, dim: dim)] += 1
        }
        // Bigrams
        if useBigrams, tokens.count >= 2 {
            for i in 0..<(tokens.count - 1) {
                let bigram = tokens[i] + " " + tokens[i+1]
                vec[hashToSlot(bigram, dim: dim)] += 0.7
            }
        }
        normalizeL2(&vec)
        return vec
    }
}

public func cosine(_ a: [Float], _ b: [Float]) -> Float {
    guard a.count == b.count, !a.isEmpty else { return 0 }
    var dot: Float = 0, aa: Float = 0, bb: Float = 0
    for i in 0..<a.count { dot += a[i]*b[i]; aa += a[i]*a[i]; bb += b[i]*b[i] }
    let denom = (aa.squareRoot() * bb.squareRoot())
    return denom > 0 ? (dot/denom) : 0
}

// MARK: - Tokenization (Unicode-aware, no regex)
private func tokenize(_ text: String, lowercased: Bool) -> [String] {
    let src = lowercased ? text.lowercased() : text
    var tokens: [String] = []
    var current = String.UnicodeScalarView()

    func flush() {
        if !current.isEmpty {
            tokens.append(String(String.UnicodeScalarView(current)))
            current.removeAll()
        }
    }

    for s in src.unicodeScalars {
        if CharacterSet.letters.contains(s) || CharacterSet.decimalDigits.contains(s) {
            current.append(s)
        } else {
            flush()
        }
    }
    flush()
    return tokens
}

private func hashToSlot(_ token: String, dim: Int) -> Int {
    precondition(dim > 0, "dim must be > 0")
    var hasher = Hasher()
    hasher.combine(token)
    let h = hasher.finalize()                       // Int, may be negative
    let idx = Int(UInt(bitPattern: h) % UInt(dim))  // no trap; always 0..<dim
    return idx
}

private func normalizeL2(_ v: inout [Float]) {
    var sum: Float = 0; for x in v { sum += x*x }
    let norm = sum.squareRoot()
    if norm > 0 { for i in 0..<v.count { v[i] /= norm } }
}

private func unitVector(of dim: Int) -> [Float] {
    var v = Array<Float>(repeating: 0, count: dim)
    if dim > 0 { v[0] = 1 }
    return v
}
