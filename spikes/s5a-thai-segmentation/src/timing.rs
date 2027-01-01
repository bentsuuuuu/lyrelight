use serde::{Deserialize, Serialize};
use unicode_segmentation::UnicodeSegmentation;

use crate::postprocess::KaraokeToken;
use crate::segmenters::{contains_thai, is_thai_char, is_thai_combining_mark};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TimedToken {
    pub word: String,
    pub display_text: String,
    pub start_ms: u64,
    pub end_ms: u64,
    pub duration_ms: u64,
    pub weight: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TimingStrategy {
    /// Split raw line duration evenly across all tokens (`raw_dur / N`).
    EvenRaw,
    /// Split raw line duration proportionally to estimated phonetic/grapheme weight.
    WeightedRaw,
    /// Cap active singing window on unclosed long gaps, then split evenly.
    EvenGapCapped,
    /// Cap active singing window on unclosed long gaps, then split by phonetic weight.
    WeightedGapCapped,
}

impl TimingStrategy {
    pub fn name(&self) -> &'static str {
        match self {
            TimingStrategy::EvenRaw => "even-raw",
            TimingStrategy::WeightedRaw => "weighted-raw",
            TimingStrategy::EvenGapCapped => "even-gap-capped",
            TimingStrategy::WeightedGapCapped => "weighted-gap-capped",
        }
    }
}

/// Estimate sung phonetic weight (roughly proportional to sung syllable/mora count) for a token.
/// Used to compare naive even splitting against length-proportional karaoke fill.
pub fn phonetic_weight(token: &KaraokeToken) -> f64 {
    let w = token.word.trim();
    if w.is_empty() {
        return 1.0;
    }

    if contains_thai(w) {
        // Count Thai base characters (excluding combining vowels/tone marks & silent karan pairs)
        // plus give mai yamok `ๆ` extra syllable weight because it doubles the preceding word.
        let chars: Vec<char> = w.chars().collect();
        let mut base_count = 0.0f64;
        let mut yamok_bonus = 0.0f64;
        let mut i = 0;
        while i < chars.len() {
            let c = chars[i];
            if c == 'ๆ' {
                yamok_bonus += 1.5;
                i += 1;
                continue;
            }
            if is_thai_combining_mark(c) || c.is_whitespace() {
                i += 1;
                continue;
            }
            // Silent consonant before Thanthakhat (`์`) does not add sung duration.
            if i + 1 < chars.len() && chars[i + 1] == '\u{0E4C}' {
                i += 2;
                continue;
            }
            if is_thai_char(c) {
                base_count += 1.0;
            } else if c.is_ascii_alphanumeric() {
                base_count += 0.5;
            }
            i += 1;
        }
        // Approximate Thai syllable count (~2.5 base chars per syllable) mapped smoothly.
        (base_count / 2.5 + yamok_bonus).max(0.75)
    } else {
        // Estimate English/Latin syllables by vowel clusters (min 1.0).
        let lower = w.to_ascii_lowercase();
        let mut syllables = 0usize;
        let mut prev_vowel = false;
        for c in lower.chars() {
            let is_v = matches!(c, 'a' | 'e' | 'i' | 'o' | 'u' | 'y');
            if is_v && !prev_vowel {
                syllables += 1;
            }
            prev_vowel = is_v;
        }
        if lower.ends_with('e') && syllables > 1 {
            syllables -= 1;
        }
        (syllables.max(1) as f64).max(w.graphemes(true).count() as f64 / 4.5)
    }
}

/// Compute active fill window (ms) when an LRC line lacks an explicit blank end marker.
/// Prevents a short line preceding an instrumental solo from stretching across 10–18 seconds.
pub fn compute_active_duration_ms(
    raw_duration_ms: u64,
    has_explicit_end: bool,
    tokens: &[KaraokeToken],
) -> u64 {
    if has_explicit_end || tokens.is_empty() {
        return raw_duration_ms;
    }
    let total_weight: f64 = tokens.iter().map(phonetic_weight).sum();
    // Generous slow-ballad ceiling: ~850 ms per estimated syllable-unit, minimum 3.0 s.
    let ceiling_ms = (total_weight * 850.0).max(3000.0).round() as u64;
    raw_duration_ms.min(ceiling_ms)
}

pub fn schedule_line(
    line_start_ms: u64,
    raw_duration_ms: u64,
    has_explicit_end: bool,
    tokens: &[KaraokeToken],
    strategy: TimingStrategy,
) -> Vec<TimedToken> {
    if tokens.is_empty() {
        return Vec::new();
    }

    let active_dur_ms = match strategy {
        TimingStrategy::EvenRaw | TimingStrategy::WeightedRaw => raw_duration_ms,
        TimingStrategy::EvenGapCapped | TimingStrategy::WeightedGapCapped => {
            compute_active_duration_ms(raw_duration_ms, has_explicit_end, tokens)
        }
    };

    let weights: Vec<f64> = match strategy {
        TimingStrategy::EvenRaw | TimingStrategy::EvenGapCapped => vec![1.0; tokens.len()],
        TimingStrategy::WeightedRaw | TimingStrategy::WeightedGapCapped => {
            tokens.iter().map(phonetic_weight).collect()
        }
    };
    let weight_sum: f64 = weights.iter().sum::<f64>().max(1e-6);

    let mut out = Vec::with_capacity(tokens.len());
    let mut cum_weight = 0.0f64;

    for (i, (tok, w)) in tokens.iter().zip(weights.iter()).enumerate() {
        let start_offset = ((cum_weight / weight_sum) * active_dur_ms as f64).round() as u64;
        cum_weight += *w;
        let end_offset = if i + 1 == tokens.len() {
            active_dur_ms
        } else {
            ((cum_weight / weight_sum) * active_dur_ms as f64).round() as u64
        };
        out.push(TimedToken {
            word: tok.word.clone(),
            display_text: tok.display_text(),
            start_ms: line_start_ms + start_offset,
            end_ms: line_start_ms + end_offset,
            duration_ms: end_offset.saturating_sub(start_offset),
            weight: *w,
        });
    }

    out
}

/// Measure maximum word-start timing divergence (ms) between EvenRaw and WeightedRaw on one line.
pub fn max_boundary_shift_ms(even: &[TimedToken], weighted: &[TimedToken]) -> u64 {
    even.iter()
        .zip(weighted.iter())
        .map(|(a, b)| a.start_ms.abs_diff(b.start_ms))
        .max()
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::postprocess::{postprocess_for_karaoke, PostProcessConfig};
    use crate::segmenters::{EngineKind, SegmenterSuite};

    #[test]
    fn gap_capping_prevents_instrumental_crawl() {
        let suite = SegmenterSuite::new();
        let line = "รักเธอมาก";
        let raw = suite.segment(EngineKind::Icu4xLstm, line);
        let (toks, _) = postprocess_for_karaoke(line, &raw, &PostProcessConfig::default());
        assert_eq!(toks.len(), 3);

        let even_raw = schedule_line(10_000, 14_000, false, &toks, TimingStrategy::EvenRaw);
        let w_capped =
            schedule_line(10_000, 14_000, false, &toks, TimingStrategy::WeightedGapCapped);

        assert_eq!(even_raw.last().unwrap().end_ms, 24_000);
        assert!(w_capped.last().unwrap().end_ms <= 13_500);

        // Explicit blank LRC end marker respects exact duration.
        let explicit =
            schedule_line(10_000, 14_000, true, &toks, TimingStrategy::WeightedGapCapped);
        assert_eq!(explicit.last().unwrap().end_ms, 24_000);
    }

    #[test]
    fn phonetic_weight_gives_longer_words_and_yamok_more_time() {
        let mk = |w: &str| KaraokeToken {
            leading_punct: String::new(),
            word: w.to_string(),
            trailing: " ".to_string(),
            byte_start: 0,
            byte_end: w.len(),
        };
        let toks = vec![mk("ที่"), mk("รูปถ่าย"), mk("ผ่าน ๆ")];
        let scheduled = schedule_line(0, 4_000, true, &toks, TimingStrategy::WeightedRaw);
        assert!(scheduled[1].duration_ms > scheduled[0].duration_ms);
        assert!(scheduled[2].duration_ms > scheduled[0].duration_ms);
    }
}
