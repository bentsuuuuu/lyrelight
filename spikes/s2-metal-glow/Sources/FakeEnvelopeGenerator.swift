import Foundation

struct AudioEnvelopeSample {
    let beatEnvelope: Float
    let loudness: Float
    let isSilent: Bool
}

/// Deterministic synthetic audio envelope so Spike S2 does not depend on S1.
/// Produces musical 124 BPM beat kicks + chorus/verse loudness contour, or true silence.
final class FakeEnvelopeGenerator {
    var mode: EnvelopeMode
    private let bpm: Double = 124.0

    init(mode: EnvelopeMode = .music) {
        self.mode = mode
    }

    func sample(at elapsedSeconds: Double) -> AudioEnvelopeSample {
        switch mode {
        case .silent:
            return AudioEnvelopeSample(beatEnvelope: 0.0, loudness: 0.0, isSilent: true)

        case .loud:
            // Sustained high-energy beat + high loudness (worst-case PF-02 load).
            let beatPeriod = 60.0 / 128.0
            let phase = elapsedSeconds.truncatingRemainder(dividingBy: beatPeriod)
            let beatEnv = kickEnvelope(phase: phase, attack: 0.008, release: 0.165)
            let loud = Float(0.84 + 0.12 * sin(elapsedSeconds * 1.4))
            return AudioEnvelopeSample(
                beatEnvelope: min(1.0, beatEnv),
                loudness: min(1.0, max(0.0, loud)),
                isSilent: false
            )

        case .music:
            let beatPeriod = 60.0 / bpm
            let beatIndex = Int(floor(elapsedSeconds / beatPeriod))
            let phase = elapsedSeconds - Double(beatIndex) * beatPeriod
            let isDownbeat = (beatIndex % 4 == 0)
            let isSnare = (beatIndex % 4 == 2)

            let accent: Double = isDownbeat ? 1.0 : (isSnare ? 0.82 : 0.68)
            let kick = kickEnvelope(phase: phase, attack: 0.009, release: 0.19) * Float(accent)

            // Slow musical loudness swell simulating verse <-> chorus dynamics.
            let phraseWave = 0.5 + 0.5 * sin(elapsedSeconds * 0.42 - 0.6)
            let microDynamics = 0.08 * sin(elapsedSeconds * 2.1) + 0.05 * cos(elapsedSeconds * 3.7)
            let loudness = Float(max(0.28, min(0.98, 0.38 + 0.52 * phraseWave + microDynamics)))

            return AudioEnvelopeSample(
                beatEnvelope: min(1.0, max(0.0, kick)),
                loudness: loudness,
                isSilent: false
            )

        case .cycle:
            // 8s playing -> 5s true silence -> repeat (for demonstrating idle transition).
            let cyclePos = elapsedSeconds.truncatingRemainder(dividingBy: 13.0)
            if cyclePos >= 8.0 {
                return AudioEnvelopeSample(beatEnvelope: 0.0, loudness: 0.0, isSilent: true)
            }
            let beatPeriod = 60.0 / bpm
            let phase = cyclePos.truncatingRemainder(dividingBy: beatPeriod)
            let fadeOut: Float = cyclePos > 7.4 ? Float(max(0.0, (8.0 - cyclePos) / 0.6)) : 1.0
            let kick = kickEnvelope(phase: phase, attack: 0.009, release: 0.18) * fadeOut
            let loudness = Float(0.65 + 0.25 * sin(cyclePos * 0.9)) * fadeOut
            return AudioEnvelopeSample(
                beatEnvelope: kick,
                loudness: loudness,
                isSilent: fadeOut <= 0.001
            )
        }
    }

    private func kickEnvelope(phase: Double, attack: Double, release: Double) -> Float {
        if phase < 0 { return 0.0 }
        if phase < attack {
            return Float(phase / max(attack, 0.0001))
        }
        return Float(exp(-(phase - attack) / max(release, 0.001)))
    }
}
