import Foundation

@inline(__always)
func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
    let n = min(a.count, b.count)
    var dot: Float = 0
    var na: Float = 0
    var nb: Float = 0
    for i in 0..<n { dot += a[i]*b[i]; na += a[i]*a[i]; nb += b[i]*b[i] }
    let denom = (sqrt(na) * sqrt(nb))
    return denom > 0 ? dot / denom : 0
}

@inline(__always)
func ema(old: Double, new: Double, alpha: Double) -> Double {
    return alpha * new + (1 - alpha) * old
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
