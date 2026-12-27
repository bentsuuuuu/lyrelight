use std::collections::HashSet;

use icu_segmenter::options::WordBreakInvariantOptions;
use icu_segmenter::{WordSegmenter, WordSegmenterBorrowed};
use serde::{Deserialize, Serialize};
use unicode_segmentation::UnicodeSegmentation;

use crate::icu4c_ffi::SystemIcu4c;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum EngineKind {
    /// ICU4X default (`WordSegmenter::new_auto` / `new_lstm`): pure-Rust neural LSTM for Thai.
    Icu4xLstm,
    /// ICU4X dictionary (`WordSegmenter::new_dictionary`): pure-Rust trie dictionary for Thai.
    Icu4xDictionary,
    /// System ICU4C (`ubrk_open(UBRK_WORD, "th")`): C++ ICU `ThaiBreakEngine` dictionary (macOS libicucore / Linux libicuuc).
    Icu4cDictionary,
}

impl EngineKind {
    pub fn slug(&self) -> &'static str {
        match self {
            EngineKind::Icu4xLstm => "icu4x-lstm",
            EngineKind::Icu4xDictionary => "icu4x-dict",
            EngineKind::Icu4cDictionary => "icu4c-dict",
        }
    }

    pub fn display_name(&self) -> &'static str {
        match self {
            EngineKind::Icu4xLstm => "ICU4X LSTM (auto)",
            EngineKind::Icu4xDictionary => "ICU4X Dictionary",
            EngineKind::Icu4cDictionary => "ICU4C Dictionary (system)",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RawSegment {
    pub text: String,
    pub byte_start: usize,
    pub byte_end: usize,
    /// Word-like derived from segment characters (alphanumeric/letter).
    /// NOTE: `icu_segmenter` 2.1.2's `WordBreakIterator::is_word_like()` has an upstream bug
    /// where the final word of any Thai/complex-script run returns `WordType::None` once
    /// `result_cache` drains. We record the raw iterator flag separately in `icu_reported_word_like`.
    pub is_word_like: bool,
    pub icu_reported_word_like: bool,
}

pub struct SegmenterSuite {
    icu4x_lstm: WordSegmenterBorrowed<'static>,
    icu4x_dict: WordSegmenterBorrowed<'static>,
    icu4c: Option<SystemIcu4c>,
}

impl SegmenterSuite {
    pub fn new() -> Self {
        let opts = WordBreakInvariantOptions::default();
        Self {
            icu4x_lstm: WordSegmenter::new_lstm(opts),
            icu4x_dict: WordSegmenter::new_dictionary(opts),
            icu4c: SystemIcu4c::load(),
        }
    }

    pub fn has_icu4c(&self) -> bool {
        self.icu4c.is_some()
    }

    pub fn icu4c_library(&self) -> Option<&str> {
        self.icu4c.as_ref().map(|c| c.library_name.as_str())
    }

    pub fn available_engines(&self) -> Vec<EngineKind> {
        let mut engines = vec![EngineKind::Icu4xLstm, EngineKind::Icu4xDictionary];
        if self.icu4c.is_some() {
            engines.push(EngineKind::Icu4cDictionary);
        }
        engines
    }

    pub fn segment(&self, engine: EngineKind, text: &str) -> Vec<RawSegment> {
        match engine {
            EngineKind::Icu4xLstm => collect_icu4x(&self.icu4x_lstm, text),
            EngineKind::Icu4xDictionary => collect_icu4x(&self.icu4x_dict, text),
            EngineKind::Icu4cDictionary => match &self.icu4c {
                Some(icu4c) => icu4c
                    .segment_word_th(text)
                    .into_iter()
                    .map(|(s, e, icu_word_like)| {
                        let slice = &text[s..e];
                        RawSegment {
                            text: slice.to_string(),
                            byte_start: s,
                            byte_end: e,
                            is_word_like: is_word_like_text(slice),
                            icu_reported_word_like: icu_word_like,
                        }
                    })
                    .collect(),
                None => Vec::new(),
            },
        }
    }
}

impl Default for SegmenterSuite {
    fn default() -> Self {
        Self::new()
    }
}

fn collect_icu4x(segmenter: &WordSegmenterBorrowed<'_>, text: &str) -> Vec<RawSegment> {
    let mut iter = segmenter.segment_str(text);
    let mut out = Vec::new();
    let Some(mut prev) = iter.next() else {
        return out;
    };
    while let Some(next) = iter.next() {
        let icu_word_like = iter.is_word_like();
        if next > prev {
            let slice = &text[prev..next];
            out.push(RawSegment {
                text: slice.to_string(),
                byte_start: prev,
                byte_end: next,
                is_word_like: is_word_like_text(slice),
                icu_reported_word_like: icu_word_like,
            });
        }
        prev = next;
    }
    out
}

/// Classify a segment as word-like directly from its Unicode characters.
/// Any segment containing a letter, number, or Thai character (excluding bare punctuation/spaces)
/// is treated as word-like. Mai yamok (`ๆ`, U+0E46, category Lm) is handled explicitly in post-processing.
pub fn is_word_like_text(s: &str) -> bool {
    s.chars()
        .any(|c| c.is_alphanumeric() || (is_thai_char(c) && !matches!(c, '฿' | 'ฯ' | 'ๆ' | '๏' | '๚' | '๛')))
}

/// Returns any byte offsets where `segments` split inside a Unicode extended grapheme cluster
/// (e.g., separating a Thai vowel or tone mark from its base consonant).
pub fn find_grapheme_splits(text: &str, segments: &[RawSegment]) -> Vec<usize> {
    let mut valid_boundaries: HashSet<usize> = text.grapheme_indices(true).map(|(i, _)| i).collect();
    valid_boundaries.insert(text.len());

    let mut violations = Vec::new();
    for seg in segments {
        if !valid_boundaries.contains(&seg.byte_start) {
            violations.push(seg.byte_start);
        }
        if !valid_boundaries.contains(&seg.byte_end) {
            violations.push(seg.byte_end);
        }
    }
    violations.sort_unstable();
    violations.dedup();
    violations
}

pub fn is_thai_char(c: char) -> bool {
    ('\u{0E00}'..='\u{0E7F}').contains(&c)
}

pub fn is_thai_consonant(c: char) -> bool {
    ('\u{0E01}'..='\u{0E2E}').contains(&c)
}

pub fn is_thai_combining_mark(c: char) -> bool {
    matches!(
        c,
        '\u{0E31}'
            | '\u{0E34}'..='\u{0E3A}'
            | '\u{0E47}'..='\u{0E4E}'
    )
}

pub fn contains_thai(s: &str) -> bool {
    s.chars().any(is_thai_char)
}

pub fn contains_latin(s: &str) -> bool {
    s.chars().any(|c| c.is_ascii_alphabetic())
}
