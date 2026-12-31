import CoreGraphics

/// Compare all four edges with the last accepted board, never the previous noisy sample.
struct BoardAnchor {
    private(set) var rect: CGRect?
    private var pending: CGRect?

    mutating func update(_ sample: CGRect) -> CGRect {
        let next = CGRect(x: sample.minX.rounded(), y: sample.minY.rounded(),
                          width: sample.maxX.rounded() - sample.minX.rounded(),
                          height: sample.maxY.rounded() - sample.minY.rounded())
        if let rect {
            let drift = distance(rect, next)
            if drift <= 4 {
                pending = nil
                return rect
            }
            if drift < 16, pending.map({ distance($0, next) <= 4 }) != true {
                pending = next
                return rect
            }
        }
        pending = nil
        rect = next
        return next
    }

    private func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(abs(a.minX - b.minX), abs(a.minY - b.minY),
            abs(a.maxX - b.maxX), abs(a.maxY - b.maxY))
    }
}
