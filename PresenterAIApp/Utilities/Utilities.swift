import Foundation

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

@inline(__always)
func ema(old: Double, new: Double, alpha: Double) -> Double {
    alpha * new + (1 - alpha) * old
}
