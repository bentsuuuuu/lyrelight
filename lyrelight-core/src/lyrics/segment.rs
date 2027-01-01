//! Thai / CJK word segmentation for line-timed karaoke (FR-LY-14).
//!
//! Engine: ICU4X `WordSegmenter::new_lstm`. Dictionary mode is not used.
//! Word-likeness comes from Unicode properties, never `is_word_like()`.

use icu_segmenter::options::WordBreakInvariantOptions;
use icu_segmenter::WordSegmenter;

/// One display token after the six S5a post-processing rules.
#[derive(Clone, Debug, PartialEq)]
pub struct SegmentedToken {
    pub text: String,
    pub word_like: bool,
    pub phonetic_weight: f64,
}

/// Split a lyric line into highlightable tokens.
pub fn segment_line(line: &str) -> Vec<SegmentedToken> {
    if line.is_empty() {
        return Vec::new();
    }
    let raw = lstm_breaks(line);
    let repaired = apply_orphan_and_stretch_rules(line, raw);
    let attached = attach_punctuation_and_spaces(line, repaired);
    attached
        .into_iter()
        .map(|text| {
            let word_like = is_word_like_token(&text);
            let phonetic_weight = phonetic_weight(&text);
            SegmentedToken {
                text,
                word_like,
                phonetic_weight,
            }
        })
        .collect()
}

/// Word-like tokens only, in order. Used by karaoke highlighting.
pub fn segment_words(line: &str) -> Vec<String> {
    segment_line(line)
        .into_iter()
        .filter(|token| token.word_like)
        .map(|token| token.text)
        .collect()
}

fn lstm_breaks(line: &str) -> Vec<(usize, usize)> {
    let segmenter = WordSegmenter::new_lstm(WordBreakInvariantOptions::default());
    let mut bounds: Vec<usize> = segmenter.segment_str(line).collect();
    if bounds.first().copied() != Some(0) {
        bounds.insert(0, 0);
    }
    if bounds.last().copied() != Some(line.len()) {
        bounds.push(line.len());
    }
    bounds
        .windows(2)
        .filter_map(|pair| {
            if pair[0] < pair[1] {
                Some((pair[0], pair[1]))
            } else {
                None
            }
        })
        .collect()
}

fn apply_orphan_and_stretch_rules(line: &str, spans: Vec<(usize, usize)>) -> Vec<(usize, usize)> {
    let mut spans = merge_orphan_consonants(line, spans);
    spans = merge_stretched_tails(line, spans);
    attach_mai_yamok(line, spans)
}

fn merge_orphan_consonants(line: &str, spans: Vec<(usize, usize)>) -> Vec<(usize, usize)> {
    if spans.is_empty() {
        return spans;
    }
    let mut out: Vec<(usize, usize)> = Vec::new();
    let mut i = 0;
    while i < spans.len() {
        let (start, end) = spans[i];
        let piece = &line[start..end];
        if is_bare_thai_consonant(piece) {
            // Forward cluster repair: ต | ราบ → ตราบ
            if i + 1 < spans.len() {
                let next = &line[spans[i + 1].0..spans[i + 1].1];
                if starts_with_liquid(next) && spans[i + 1].0 == end {
                    out.push((start, spans[i + 1].1));
                    i += 2;
                    continue;
                }
            }
            // Backward coda repair, except ณ and abbreviations like ม.
            if piece != "ณ" && !next_is_dot(line, end) {
                if let Some(prev) = out.last_mut() {
                    if prev.1 == start && contains_thai(&line[prev.0..prev.1]) {
                        prev.1 = end;
                        i += 1;
                        continue;
                    }
                }
            }
        }
        if is_thanthakhat_shard(piece) {
            if let Some(prev) = out.last_mut() {
                if prev.1 == start {
                    prev.1 = end;
                    i += 1;
                    continue;
                }
            }
        }
        if is_stranded_leading_vowel(piece) && i + 1 < spans.len() && spans[i + 1].0 == end {
            out.push((start, spans[i + 1].1));
            i += 2;
            continue;
        }
        out.push((start, end));
        i += 1;
    }
    out
}

fn merge_stretched_tails(line: &str, spans: Vec<(usize, usize)>) -> Vec<(usize, usize)> {
    let mut out: Vec<(usize, usize)> = Vec::new();
    for (start, end) in spans {
        let piece = &line[start..end];
        if let Some(prev) = out.last() {
            let prev_text = &line[prev.0..prev.1];
            if let Some(last) = prev_text.chars().last() {
                if !piece.is_empty()
                    && piece.chars().all(|c| c == last)
                    && is_thai_char(last)
                    && prev.1 == start
                {
                    let last_idx = out.len() - 1;
                    out[last_idx].1 = end;
                    continue;
                }
            }
        }
        out.push((start, end));
    }
    out
}

fn attach_mai_yamok(line: &str, spans: Vec<(usize, usize)>) -> Vec<(usize, usize)> {
    let mut out: Vec<(usize, usize)> = Vec::new();
    let mut i = 0;
    while i < spans.len() {
        let (start, end) = spans[i];
        let piece = &line[start..end];
        if is_mai_yamok_run(piece) {
            if let Some(prev) = out.last_mut() {
                prev.1 = end;
                i += 1;
                continue;
            }
        }
        // Attach across a single space: ผ่าน ๆ
        if piece.chars().all(|c| c.is_whitespace())
            && piece.chars().count() == 1
            && i + 1 < spans.len()
            && is_mai_yamok_run(&line[spans[i + 1].0..spans[i + 1].1])
        {
            if let Some(prev) = out.last_mut() {
                prev.1 = spans[i + 1].1;
                i += 2;
                continue;
            }
        }
        out.push((start, end));
        i += 1;
    }
    out
}

fn attach_punctuation_and_spaces(line: &str, spans: Vec<(usize, usize)>) -> Vec<String> {
    if spans.is_empty() {
        return vec![line.to_string()];
    }
    let mut tokens: Vec<String> = spans
        .iter()
        .map(|(start, end)| line[*start..*end].to_string())
        .collect();

    // Opening punctuation attaches to the next token.
    let mut i = 0;
    while i < tokens.len() {
        if is_opening_punct(&tokens[i]) && i + 1 < tokens.len() {
            let prefix = tokens.remove(i);
            tokens[i].insert_str(0, &prefix);
            continue;
        }
        i += 1;
    }

    // Closing punctuation and whitespace attach to the previous token.
    let mut i = 0;
    while i < tokens.len() {
        if (is_closing_or_space(&tokens[i])) && i > 0 {
            let suffix = tokens.remove(i);
            tokens[i - 1].push_str(&suffix);
            continue;
        }
        i += 1;
    }

    // Guarantee lossless reconstruction.
    if tokens.concat() != line {
        return vec![line.to_string()];
    }
    tokens
}

fn is_word_like_token(text: &str) -> bool {
    text.chars().any(|c| {
        if c.is_alphanumeric() {
            return true;
        }
        is_thai_char(c) && !is_thai_mark(c)
    })
}

fn phonetic_weight(text: &str) -> f64 {
    let mut weight: f64 = 0.0;
    let mut latin_vowels = 0;
    let mut in_latin = false;
    for c in text.chars() {
        if is_mai_yamok_char(c) {
            weight += 1.5;
            continue;
        }
        if is_thai_char(c) {
            in_latin = false;
            if !is_thai_mark(c) && c != '์' {
                weight += 1.0;
            }
            continue;
        }
        if c.is_ascii_alphabetic() {
            in_latin = true;
            if is_latin_vowel(c) {
                latin_vowels += 1;
            }
            continue;
        }
        if in_latin && latin_vowels > 0 {
            weight += latin_vowels.max(1) as f64;
            latin_vowels = 0;
            in_latin = false;
        }
    }
    if in_latin {
        weight += latin_vowels.max(1) as f64;
    }
    if weight <= 0.0 && is_word_like_token(text) {
        1.0
    } else {
        weight.max(0.0)
    }
}

fn is_bare_thai_consonant(piece: &str) -> bool {
    let mut chars = piece.chars();
    match (chars.next(), chars.next()) {
        (Some(c), None) => is_thai_consonant(c),
        _ => false,
    }
}

fn starts_with_liquid(piece: &str) -> bool {
    matches!(piece.chars().next(), Some('ร' | 'ล' | 'ว'))
}

fn next_is_dot(line: &str, end: usize) -> bool {
    line[end..].starts_with('.')
}

fn is_thanthakhat_shard(piece: &str) -> bool {
    piece.contains('์') && piece.chars().all(|c| is_thai_char(c) || c == '์')
}

fn is_stranded_leading_vowel(piece: &str) -> bool {
    matches!(piece, "เ" | "แ" | "โ" | "ใ" | "ไ")
}

fn is_mai_yamok_run(piece: &str) -> bool {
    !piece.is_empty() && piece.chars().all(is_mai_yamok_char)
}

fn is_mai_yamok_char(c: char) -> bool {
    c == 'ๆ'
}

fn is_opening_punct(piece: &str) -> bool {
    matches!(piece, "(" | "[" | "“" | "‘" | "«")
}

fn is_closing_or_space(piece: &str) -> bool {
    !piece.is_empty()
        && piece.chars().all(|c| {
            c.is_whitespace()
                || matches!(
                    c,
                    ')' | ']' | '”' | '’' | '»' | '.' | ',' | '!' | '?' | ':' | ';' | '…'
                )
        })
}

fn contains_thai(text: &str) -> bool {
    text.chars().any(is_thai_char)
}

fn is_thai_char(c: char) -> bool {
    ('\u{0E00}'..='\u{0E7F}').contains(&c)
}

fn is_thai_consonant(c: char) -> bool {
    ('\u{0E01}'..='\u{0E2E}').contains(&c)
}

fn is_thai_mark(c: char) -> bool {
    matches!(
        c,
        '\u{0E30}'..='\u{0E3A}' | '\u{0E47}'..='\u{0E4E}'
    )
}

fn is_latin_vowel(c: char) -> bool {
    matches!(c.to_ascii_lowercase(), 'a' | 'e' | 'i' | 'o' | 'u' | 'y')
}
