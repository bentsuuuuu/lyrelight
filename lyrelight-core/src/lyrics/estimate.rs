//! Line-timed word estimation (FR-LY-13, FR-LY-14).
//!
//! Word times are phonetic-weighted and gap-capped. Intra-line pauses stay
//! unrecovered without ELRC.

use super::model::{LyricLine, LyricWord, LyricsDocument, TimingKind};
use super::segment::segment_line;

const GAP_CAP_FLOOR_MS: u64 = 3_000;
const GAP_CAP_MS_PER_WEIGHT: f64 = 850.0;

/// Fill word times on a parsed document. Line-timed lyrics become estimated.
pub fn prepare_document(document: &mut LyricsDocument) {
    let line_timed = document.timing == TimingKind::Line
        || document
            .lines
            .iter()
            .any(|line| line.words.is_empty() && !line.text.trim().is_empty());
    if !line_timed && document.timing == TimingKind::Word {
        document.estimated = false;
        // Still segment any line that arrived without words.
        for i in 0..document.lines.len() {
            if document.lines[i].words.is_empty() && !document.lines[i].text.trim().is_empty() {
                estimate_line(&mut document.lines, i, false);
                document.lines[i].estimated = true;
                document.estimated = true;
            }
        }
        return;
    }

    let explicit_blank_ends: Vec<bool> = document
        .lines
        .iter()
        .map(|line| line.text.trim().is_empty())
        .collect();
    for i in 0..document.lines.len() {
        if document.lines[i].text.trim().is_empty() {
            continue;
        }
        if document.lines[i].words.is_empty() {
            let capped = !explicit_blank_ends.get(i + 1).copied().unwrap_or(false);
            estimate_line(&mut document.lines, i, capped);
            document.lines[i].estimated = true;
        }
    }
    document.timing = TimingKind::Word;
    document.estimated = document.lines.iter().any(|line| line.estimated);
}

/// Estimate word times for one line-timed document already split into lines.
pub fn estimate_line_timed_words(document: &mut LyricsDocument) {
    prepare_document(document);
}

fn estimate_line(lines: &mut [LyricLine], index: usize, apply_gap_cap: bool) {
    let start = lines[index].start_ms;
    let raw_end = lines[index].end_ms.max(start);
    let raw_dur = raw_end.saturating_sub(start).max(1);
    let tokens = segment_line(&lines[index].text);
    let words: Vec<_> = tokens.iter().filter(|token| token.word_like).collect();
    if words.is_empty() {
        lines[index].words = vec![LyricWord {
            text: lines[index].text.clone(),
            start_ms: start,
            end_ms: raw_end,
        }];
        return;
    }

    let total_weight: f64 = words
        .iter()
        .map(|token| token.phonetic_weight.max(0.25))
        .sum();
    let active_dur = if apply_gap_cap {
        let cap = (total_weight * GAP_CAP_MS_PER_WEIGHT).round() as u64;
        raw_dur.min(GAP_CAP_FLOOR_MS.max(cap)).max(1)
    } else {
        raw_dur
    };

    let mut cursor = start;
    let mut built = Vec::new();
    for (i, token) in words.iter().enumerate() {
        let share = token.phonetic_weight.max(0.25) / total_weight;
        let mut dur = ((active_dur as f64) * share).round() as u64;
        if i + 1 == words.len() {
            dur = (start + active_dur).saturating_sub(cursor).max(1);
        }
        let end = (cursor + dur).min(start + active_dur);
        built.push(LyricWord {
            text: token.text.clone(),
            start_ms: cursor,
            end_ms: end.max(cursor),
        });
        cursor = end;
    }
    lines[index].words = built;
}
