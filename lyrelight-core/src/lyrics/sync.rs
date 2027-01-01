//! Sync engine: monotonic interpolation and binary search (FR-LY-11).

use super::model::{LyricWord, LyricsDocument, OverlayFrame};

/// Last player poll used to interpolate between 500 ms observations.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SyncAnchor {
    pub position_ms: f64,
    pub playing: bool,
}

/// Advance position with a monotonic elapsed time since the last poll.
pub fn interpolate_position_ms(anchor: SyncAnchor, elapsed_ms: u64) -> f64 {
    if anchor.playing {
        (anchor.position_ms + elapsed_ms as f64).max(0.0)
    } else {
        anchor.position_ms.max(0.0)
    }
}

/// Index of the current word: last word whose start is ≤ position.
pub fn current_word_index(words: &[LyricWord], position_ms: f64) -> Option<usize> {
    if words.is_empty() {
        return None;
    }
    let position = position_ms.max(0.0) as u64;
    let mut low = 0usize;
    let mut high = words.len();
    while low < high {
        let mid = (low + high) / 2;
        if words[mid].start_ms <= position {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    if low == 0 {
        None
    } else {
        Some(low - 1)
    }
}

fn current_line_index(document: &LyricsDocument, position_ms: f64) -> Option<usize> {
    let sung: Vec<(usize, u64)> = document
        .lines
        .iter()
        .enumerate()
        .filter(|(_, line)| !line.background && !line.text.trim().is_empty())
        .map(|(index, line)| (index, line.start_ms))
        .collect();
    if sung.is_empty() {
        return None;
    }
    let position = position_ms.max(0.0) as u64;
    let mut low = 0usize;
    let mut high = sung.len();
    while low < high {
        let mid = (low + high) / 2;
        if sung[mid].1 <= position {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    if low == 0 {
        None
    } else {
        Some(sung[low - 1].0)
    }
}

/// Build the overlay frame for a playback position.
pub fn query_document(document: &LyricsDocument, position_ms: f64) -> OverlayFrame {
    let Some(line_index) = current_line_index(document, position_ms) else {
        return OverlayFrame {
            line_index: None,
            line_text: String::new(),
            words: Vec::new(),
            word_index: None,
            fill: 0.0,
            estimated: document.estimated,
            background: false,
            agent: None,
            background_text: None,
        };
    };
    let line = &document.lines[line_index];
    let word_index = current_word_index(&line.words, position_ms);
    let fill = word_index
        .and_then(|index| line.words.get(index))
        .map(|word| fill_fraction(word, position_ms))
        .unwrap_or(0.0);
    let background_text = document
        .lines
        .iter()
        .find(|candidate| {
            candidate.background
                && candidate.start_ms <= position_ms.max(0.0) as u64
                && position_ms.max(0.0) as u64 <= candidate.end_ms
        })
        .map(|line| line.text.clone());

    OverlayFrame {
        line_index: Some(line_index),
        line_text: line.text.clone(),
        words: line.words.clone(),
        word_index,
        fill,
        estimated: document.estimated,
        background: line.background,
        agent: line.agent.clone(),
        background_text,
    }
}

fn fill_fraction(word: &LyricWord, position_ms: f64) -> f64 {
    let start = word.start_ms as f64;
    let end = word.end_ms.max(word.start_ms + 1) as f64;
    ((position_ms - start) / (end - start)).clamp(0.0, 1.0)
}
