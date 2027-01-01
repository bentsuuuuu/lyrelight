import Foundation
import SwiftUI

/// Custom TextAttribute tagging each word run for SwiftUI `TextRenderer` karaoke fill.
struct KaraokeWordAttribute: TextAttribute {
    let wordIndex: Int
}

/// Optional collector for measuring `TextRenderer.draw` execution time in microseconds.
final class RenderMetricsCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var drawTimesUs: [Double] = []
    private var frameCount: Int = 0

    func record(drawUs: Double) {
        lock.lock()
        frameCount += 1
        drawTimesUs.append(drawUs)
        lock.unlock()
    }

    func snapshot() -> (frames: Int, samplesUs: [Double]) {
        lock.lock()
        defer { lock.unlock() }
        return (frameCount, drawTimesUs)
    }

    func reset() {
        lock.lock()
        frameCount = 0
        drawTimesUs.removeAll(keepingCapacity: true)
        lock.unlock()
    }
}

/// L1 Karaoke Fill implemented with macOS 15+ SwiftUI `TextRenderer`.
///
/// Draws each glyph run based on its `KaraokeWordAttribute`:
/// - Completed words (`idx < activeWordIndex`): 100% filled with subtle luminous glow.
/// - Active word (`idx == activeWordIndex`): dimmed base run + horizontally clipped bright fill
///   at `activeWordProgress` (`0.0...1.0`), with generous vertical padding so Thai stacked vowels
///   and tone marks (`ั ิ ี ุ ู ่ ้ ๊ ๋`) are never clipped.
/// - Upcoming words (`idx > activeWordIndex`): dimmed base run.
struct KaraokeFillTextRenderer: TextRenderer {
    let activeWordIndex: Int
    let activeWordProgress: Double
    let fillColor: Color
    let unfilledColor: Color
    let glowColor: Color
    let enableGlow: Bool
    let metrics: RenderMetricsCollector?

    var animatableData: Double {
        get { activeWordProgress }
        set { _ = newValue }
    }

    var displayPadding: EdgeInsets {
        EdgeInsets(top: 14, leading: 12, bottom: 14, trailing: 12)
    }

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        let t0 = DispatchTime.now().uptimeNanoseconds

        for line in layout {
            for run in line {
                let wordIdx = run[KaraokeWordAttribute.self]?.wordIndex ?? -1
                if wordIdx < 0 {
                    ctx.draw(run)
                    continue
                }

                if wordIdx < activeWordIndex {
                    var filled = ctx
                    filled.addFilter(.colorMultiply(fillColor))
                    filled.draw(run)
                } else if wordIdx > activeWordIndex {
                    var dimmed = ctx
                    dimmed.addFilter(.colorMultiply(unfilledColor))
                    dimmed.draw(run)
                } else {
                    // Base dimmed layer for the active word
                    var dimmed = ctx
                    dimmed.addFilter(.colorMultiply(unfilledColor))
                    dimmed.draw(run)

                    // Smooth left-to-right karaoke fill clipped to wordProgress
                    let progress = min(max(activeWordProgress, 0.0), 1.0)
                    if progress > 0.001 {
                        let bounds = run.typographicBounds.rect
                        // Expand vertically to protect Thai tone marks / descenders from clipping
                        let clipRect = CGRect(
                            x: bounds.minX - 2.0,
                            y: bounds.minY - 14.0,
                            width: bounds.width * progress + 2.0,
                            height: bounds.height + 28.0
                        )
                        if enableGlow {
                            ctx.drawLayer { layer in
                                layer.clip(to: Path(clipRect))
                                layer.addFilter(.shadow(color: glowColor.opacity(0.65), radius: 6, x: 0, y: 0))
                                layer.addFilter(.colorMultiply(fillColor))
                                layer.draw(run)
                            }
                        } else {
                            var filled = ctx
                            filled.clip(to: Path(clipRect))
                            filled.addFilter(.colorMultiply(fillColor))
                            filled.draw(run)
                        }
                    }
                }
            }
        }

        if let metrics {
            let t1 = DispatchTime.now().uptimeNanoseconds
            let us = (t1 >= t0) ? Double(t1 - t0) / 1000.0 : 0.0
            metrics.record(drawUs: us)
        }
    }
}

/// Memoizes the concatenated per-word SwiftUI `Text` across frames when the active line has not changed.
final class KaraokeTextCache {
    private var cachedLineIndex: UInt32? = nil
    private var cachedLineText: String = ""
    private var cachedWordCount: Int = -1
    private var cachedText: Text = Text("")
    private var hasValue: Bool = false

    func text(for snapshot: SyncSnapshot, fallbackText: String) -> Text {
        if hasValue,
           cachedLineIndex == snapshot.activeLineIndex,
           cachedLineText == snapshot.currentLineText,
           cachedWordCount == snapshot.currentWords.count {
            return cachedText
        }
        let built = buildKaraokeAttributedText(words: snapshot.currentWords, fallbackText: fallbackText)
        cachedLineIndex = snapshot.activeLineIndex
        cachedLineText = snapshot.currentLineText
        cachedWordCount = snapshot.currentWords.count
        cachedText = built
        hasValue = true
        return built
    }

    func invalidate() {
        hasValue = false
    }
}

/// Builds a concatenated SwiftUI `Text` with per-word `KaraokeWordAttribute` runs.
/// Preserves exact word substrings (so English keeps spaces and Thai keeps zero-space continuity).
func buildKaraokeAttributedText(words: [LyricWord], fallbackText: String) -> Text {
    guard !words.isEmpty else {
        return Text(fallbackText)
    }
    var combined = Text("")
    for (idx, word) in words.enumerated() {
        let segment = Text(word.text).customAttribute(KaraokeWordAttribute(wordIndex: idx))
        combined = Text("\(combined)\(segment)")
    }
    return combined
}
