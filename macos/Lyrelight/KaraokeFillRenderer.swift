import SwiftUI

/// L1 Karaoke fill: colour sweeps left-to-right across the current line.
struct KaraokeFillRenderer: TextRenderer {
    var words: [OverlayWord]
    var wordIndex: Int?
    var fill: Double

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let filled = filledWidth(in: layout)
        for line in layout {
            let bounds = line.typographicBounds.rect
            var done = context
            done.clip(to: Path(CGRect(x: bounds.minX, y: bounds.minY - 8, width: max(0, filled - bounds.minX), height: bounds.height + 16)))
            var rest = context
            rest.clip(to: Path(CGRect(x: filled, y: bounds.minY - 8, width: max(0, bounds.maxX - filled + 8), height: bounds.height + 16)))
            done.opacity = 1
            rest.opacity = 0.38
            for run in line {
                done.draw(run)
                rest.draw(run)
            }
        }
    }

    private func filledWidth(in layout: Text.Layout) -> CGFloat {
        let full = layout.map(\.typographicBounds.rect.width).max() ?? 0
        guard let wordIndex, !words.isEmpty else { return 0 }
        let totalChars = max(1, words.reduce(0) { $0 + $1.text.count })
        let before = words.prefix(wordIndex).reduce(0) { $0 + $1.text.count }
        let current = words.indices.contains(wordIndex) ? words[wordIndex].text.count : 0
        let progressed = Double(before) + Double(current) * min(max(fill, 0), 1)
        return full * CGFloat(progressed / Double(totalChars))
    }
}
