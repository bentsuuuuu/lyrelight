use serde::{Deserialize, Serialize};

use crate::segmenters::{
    contains_thai, is_thai_char, is_thai_combining_mark, is_thai_consonant, RawSegment,
};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PostProcessConfig {
    /// Merge dangling Thanthakhat (karan `์`) fragments like `น์`, `ด์`, `ค์` into the previous Thai word.
    pub merge_dangling_karan: bool,
    /// Merge stranded Thai leading vowels (`เ`, `แ`, `โ`, `ใ`, `ไ`) into the following token.
    pub merge_stranded_leading_vowel: bool,
    /// Merge stretched repeated Thai tail characters (`ยยย`, `าาา`, `ววว`) into the preceding word.
    pub merge_stretched_chars: bool,
    /// Merge `ๆ` (mai yamok) and repeated `ๆๆ` onto the preceding word (including across a single space like `ผ่าน ๆ`).
    pub attach_mai_yamok: bool,
    /// Merge hyphenated Latin words (`Pop-Rock`) into a single highlight unit.
    pub merge_hyphenated_latin: bool,
    /// Repair orphan single-codepoint bare Thai consonants (e.g. `ต|ราบ` -> `ตราบ`, `มา|ก` -> `มาก`,
    /// `เวิร์|ค` -> `เวิร์ค`, `จตุจัก|ร` -> `จตุจักร`) while preserving `ณ` and abbreviations like `ม.ต้น`.
    pub merge_orphan_single_thai_consonant: bool,
}

impl Default for PostProcessConfig {
    fn default() -> Self {
        Self {
            merge_dangling_karan: true,
            merge_stranded_leading_vowel: true,
            merge_stretched_chars: true,
            attach_mai_yamok: true,
            merge_hyphenated_latin: false,
            merge_orphan_single_thai_consonant: true,
        }
    }
}

/// A lossless karaoke display token.
/// Concatenating `display_text()` across all tokens reproduces the original line byte-for-byte.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KaraokeToken {
    pub leading_punct: String,
    pub word: String,
    pub trailing: String,
    pub byte_start: usize,
    pub byte_end: usize,
}

impl KaraokeToken {
    pub fn display_text(&self) -> String {
        let mut s = String::with_capacity(
            self.leading_punct.len() + self.word.len() + self.trailing.len(),
        );
        s.push_str(&self.leading_punct);
        s.push_str(&self.word);
        s.push_str(&self.trailing);
        s
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PostProcessStats {
    pub merged_karan: usize,
    pub merged_leading_vowel: usize,
    pub merged_stretched: usize,
    pub merged_mai_yamok: usize,
    pub merged_hyphenated_latin: usize,
    pub merged_orphan_consonant_fwd: usize,
    pub merged_orphan_consonant_bwd: usize,
    pub attached_punct_or_ws: usize,
}

pub fn postprocess_for_karaoke(
    line: &str,
    raw: &[RawSegment],
    cfg: &PostProcessConfig,
) -> (Vec<KaraokeToken>, PostProcessStats) {
    let mut stats = PostProcessStats::default();
    if raw.is_empty() {
        return (Vec::new(), stats);
    }

    // Step 1: Forward-directed Thai phonological repairs (preserving exact byte adjacency).
    let mut segs: Vec<RawSegment> = raw.to_vec();

    // 1a. Stranded leading Thai vowel (`เ`, `แ`, `โ`, `ใ`, `ไ`) merges forward.
    if cfg.merge_stranded_leading_vowel {
        let mut i = 0;
        while i + 1 < segs.len() {
            if is_only_thai_leading_vowel(&segs[i].text) && contains_thai(&segs[i + 1].text) {
                let next = segs.remove(i + 1);
                segs[i].text.push_str(&next.text);
                segs[i].byte_end = next.byte_end;
                segs[i].is_word_like = true;
                stats.merged_leading_vowel += 1;
            } else {
                i += 1;
            }
        }
    }

    // 1b. Orphan initial cluster consonant (`ต | ราบ` -> `ตราบ`, `ก | ร่อน` -> `กร่อน`).
    // Only triggers when a single bare Thai consonant is immediately followed (no space, no `.`)
    // by a Thai token beginning with a Thai cluster liquid (`ร`, `ล`, `ว`) + vowel/mark.
    if cfg.merge_orphan_single_thai_consonant {
        let mut i = 0;
        while i + 1 < segs.len() {
            let is_abbrev = segs.get(i + 1).is_some_and(|n| n.text.starts_with('.'));
            if !is_abbrev && can_merge_orphan_cluster_forward(&segs[i], &segs[i + 1]) {
                let next = segs.remove(i + 1);
                segs[i].text.push_str(&next.text);
                segs[i].byte_end = next.byte_end;
                segs[i].is_word_like = true;
                stats.merged_orphan_consonant_fwd += 1;
            } else {
                i += 1;
            }
        }
    }

    // Step 2: Backward-directed repairs (dangling karan, combining marks, stretched runs,
    // mai yamok, orphan coda consonants, optional hyphenated Latin).
    let mut merged: Vec<RawSegment> = Vec::with_capacity(segs.len());
    let mut idx = 0;
    while idx < segs.len() {
        let cur = segs[idx].clone();
        let next_is_dot = segs.get(idx + 1).is_some_and(|n| n.text.starts_with('.'));

        // Check `word + " " + ๆ` pattern if attach_mai_yamok is enabled.
        if cfg.attach_mai_yamok
            && is_single_space(&cur.text)
            && idx + 1 < segs.len()
            && is_only_mai_yamok(&segs[idx + 1].text)
            && merged
                .last()
                .is_some_and(|p| p.is_word_like && contains_thai(&p.text))
        {
            let prev = merged.last_mut().unwrap();
            prev.text.push_str(&cur.text);
            prev.text.push_str(&segs[idx + 1].text);
            prev.byte_end = segs[idx + 1].byte_end;
            stats.merged_mai_yamok += 1;
            idx += 2;
            continue;
        }

        // Check `Latin + "-" + Latin` if merge_hyphenated_latin is enabled.
        if cfg.merge_hyphenated_latin
            && cur.text == "-"
            && idx + 1 < segs.len()
            && merged
                .last()
                .is_some_and(|p| p.is_word_like && is_ascii_word(&p.text))
            && segs[idx + 1].is_word_like
            && is_ascii_word(&segs[idx + 1].text)
        {
            let prev = merged.last_mut().unwrap();
            prev.text.push_str(&cur.text);
            prev.text.push_str(&segs[idx + 1].text);
            prev.byte_end = segs[idx + 1].byte_end;
            stats.merged_hyphenated_latin += 1;
            idx += 2;
            continue;
        }

        let mut did_merge = false;
        if let Some(prev) = merged.last_mut() {
            let directly_adjacent = prev.byte_end == cur.byte_start;
            if prev.is_word_like && directly_adjacent {
                if cfg.merge_dangling_karan
                    && is_dangling_karan(&cur.text)
                    && contains_thai(&prev.text)
                {
                    prev.text.push_str(&cur.text);
                    prev.byte_end = cur.byte_end;
                    stats.merged_karan += 1;
                    did_merge = true;
                } else if cur.text.chars().next().is_some_and(is_thai_combining_mark) {
                    prev.text.push_str(&cur.text);
                    prev.byte_end = cur.byte_end;
                    did_merge = true;
                } else if cfg.merge_stretched_chars
                    && is_stretched_continuation(&prev.text, &cur.text)
                {
                    prev.text.push_str(&cur.text);
                    prev.byte_end = cur.byte_end;
                    stats.merged_stretched += 1;
                    did_merge = true;
                } else if cfg.attach_mai_yamok
                    && is_only_mai_yamok(&cur.text)
                    && contains_thai(&prev.text)
                {
                    prev.text.push_str(&cur.text);
                    prev.byte_end = cur.byte_end;
                    stats.merged_mai_yamok += 1;
                    did_merge = true;
                } else if cfg.merge_orphan_single_thai_consonant
                    && !next_is_dot
                    && is_orphan_single_thai_consonant(&cur.text)
                    && contains_thai(&prev.text)
                {
                    prev.text.push_str(&cur.text);
                    prev.byte_end = cur.byte_end;
                    stats.merged_orphan_consonant_bwd += 1;
                    did_merge = true;
                }
            }
        }

        if !did_merge {
            merged.push(cur);
        }
        idx += 1;
    }

    // Step 3: Build display tokens by attaching non-word punctuation and whitespace losslessly.
    let mut tokens: Vec<KaraokeToken> = Vec::new();
    let mut pending_leading = String::new();
    let mut pending_start: Option<usize> = None;

    for seg in merged {
        let treat_as_word = seg.is_word_like || is_only_mai_yamok(&seg.text);
        if treat_as_word {
            let byte_start = pending_start.unwrap_or(seg.byte_start);
            tokens.push(KaraokeToken {
                leading_punct: std::mem::take(&mut pending_leading),
                word: seg.text,
                trailing: String::new(),
                byte_start,
                byte_end: seg.byte_end,
            });
            pending_start = None;
        } else {
            stats.attached_punct_or_ws += 1;
            if is_opening_punct(&seg.text) || tokens.is_empty() {
                if pending_start.is_none() {
                    pending_start = Some(seg.byte_start);
                }
                pending_leading.push_str(&seg.text);
            } else {
                let last = tokens.last_mut().unwrap();
                last.trailing.push_str(&seg.text);
                last.byte_end = seg.byte_end;
            }
        }
    }

    if !pending_leading.is_empty() {
        if let Some(last) = tokens.last_mut() {
            last.trailing.push_str(&pending_leading);
            last.byte_end = line.len();
        } else {
            tokens.push(KaraokeToken {
                leading_punct: String::new(),
                word: pending_leading,
                trailing: String::new(),
                byte_start: pending_start.unwrap_or(0),
                byte_end: line.len(),
            });
        }
    }

    debug_assert_eq!(
        tokens.iter().map(|t| t.display_text()).collect::<String>(),
        line,
        "postprocess_for_karaoke must be byte-for-byte lossless"
    );

    (tokens, stats)
}

fn can_merge_orphan_cluster_forward(cur: &RawSegment, next: &RawSegment) -> bool {
    if !is_orphan_single_thai_consonant(&cur.text) || cur.byte_end != next.byte_start {
        return false;
    }
    let Some(c) = cur.text.chars().next() else {
        return false;
    };
    let Some(n0) = next.text.chars().next() else {
        return false;
    };
    // Valid Thai onset consonant cluster pairs: stop/fricative + liquid (ร, ล, ว), e.g. ตร-, กร-, กล-, ปร-, พล-, คร-, ขว-.
    let valid_cluster_head = matches!(
        c,
        'ก' | 'ข' | 'ค' | 'ต' | 'ป' | 'ผ' | 'พ' | 'ฝ' | 'ฟ' | 'บ' | 'ด' | 'ส' | 'ห'
    );
    let valid_cluster_second = matches!(n0, 'ร' | 'ล' | 'ว');
    valid_cluster_head && valid_cluster_second && next.text.chars().count() >= 2
}

fn is_only_thai_leading_vowel(s: &str) -> bool {
    !s.is_empty() && s.chars().all(|c| matches!(c, 'เ' | 'แ' | 'โ' | 'ใ' | 'ไ'))
}

fn is_only_mai_yamok(s: &str) -> bool {
    !s.is_empty() && s.chars().all(|c| c == 'ๆ')
}

fn is_single_space(s: &str) -> bool {
    s == " "
}

fn is_dangling_karan(s: &str) -> bool {
    if !s.contains('\u{0E4C}') {
        return false;
    }
    let base_chars = s.chars().filter(|c| !is_thai_combining_mark(*c)).count();
    base_chars <= 2
}

fn is_stretched_continuation(prev: &str, cur: &str) -> bool {
    let Some(last_prev) = prev.chars().last() else {
        return false;
    };
    if !is_thai_char(last_prev) || cur.is_empty() || last_prev == 'ๆ' {
        return false;
    }
    cur.chars().all(|c| c == last_prev)
}

fn is_orphan_single_thai_consonant(s: &str) -> bool {
    let mut chars = s.chars();
    let Some(c) = chars.next() else {
        return false;
    };
    chars.next().is_none() && is_thai_consonant(c) && c != 'ณ'
}

fn is_ascii_word(s: &str) -> bool {
    !s.is_empty() && s.chars().all(|c| c.is_ascii_alphanumeric())
}

fn is_opening_punct(s: &str) -> bool {
    !s.is_empty()
        && s.chars()
            .all(|c| matches!(c, '(' | '[' | '{' | '“' | '‘' | '«'))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::segmenters::{EngineKind, SegmenterSuite};

    #[test]
    fn lossless_reconstruction_on_mixed_thai_english() {
        let suite = SegmenterSuite::new();
        let samples = [
            "(ในคืนที่ฝนโปรยลงมา)",
            "ฝนตกอีกแล้ว คืนนี้คงหนาวกว่าคืนไหน ๆ",
            "คิด(แต่ไม่)ถึงเธอเลย... จริงๆ นะ (Yeah!)",
            "ณเดชน์กับญาญ่าเดินเล่นแถวจตุจักร",
            "โอ๊ยยยย อาาาาา ฮู้วววว เย้ๆๆๆ",
            "ตราบใดที่ปลายท้องฟ้า",
            "ไอ้แมนตอน ม.ต้น เป็นคนดี",
            "รักเธอมาก",
        ];
        for line in samples {
            let raw = suite.segment(EngineKind::Icu4xLstm, line);
            let (tokens, _) = postprocess_for_karaoke(line, &raw, &PostProcessConfig::default());
            let reconstructed: String = tokens.iter().map(|t| t.display_text()).collect();
            assert_eq!(reconstructed, line);
        }
    }

    #[test]
    fn repairs_lstm_orphan_consonants_and_preserves_abbreviations() {
        let suite = SegmenterSuite::new();
        let cfg = PostProcessConfig::default();

        let words_of = |line: &str| -> Vec<String> {
            let raw = suite.segment(EngineKind::Icu4xLstm, line);
            postprocess_for_karaoke(line, &raw, &cfg)
                .0
                .into_iter()
                .map(|t| t.word)
                .collect()
        };

        assert_eq!(words_of("รักเธอมาก"), vec!["รัก", "เธอ", "มาก"]);
        assert_eq!(words_of("ตราบใดที่ปลายท้องฟ้า")[0], "ตราบ");
        assert!(words_of("มันคงจริงที่ทางยาวไกล กร่อนหัวใจ").contains(&"กร่อน".to_string()));
        assert!(words_of("สงสัยไม่เวิร์ค").contains(&"เวิร์ค".to_string()));
        // Abbreviation `ม.` must NOT be glued into `ต้น` or `ตอน`.
        let abbrev = words_of("ไอ้แมนตอน ม.ต้น เป็นคนดี");
        assert!(abbrev.contains(&"ม".to_string()));
        assert!(abbrev.contains(&"ต้น".to_string()));
    }

    #[test]
    fn merges_stretched_chars_and_mai_yamok() {
        let suite = SegmenterSuite::new();
        let cfg = PostProcessConfig::default();

        let raw = suite.segment(EngineKind::Icu4xLstm, "โอ๊ยยยย อาาาาา ฮู้วววว เย้ๆๆๆ");
        let (toks, _) = postprocess_for_karaoke("โอ๊ยยยย อาาาาา ฮู้วววว เย้ๆๆๆ", &raw, &cfg);
        let words: Vec<&str> = toks.iter().map(|t| t.word.as_str()).collect();
        assert_eq!(words, vec!["โอ๊ยยยย", "อาาาาา", "ฮู้วววว", "เย้ๆๆๆ"]);

        let raw2 = suite.segment(EngineKind::Icu4xLstm, "แค่ผ่าน ๆ ไป");
        let (toks2, _) = postprocess_for_karaoke("แค่ผ่าน ๆ ไป", &raw2, &cfg);
        let words2: Vec<&str> = toks2.iter().map(|t| t.word.as_str()).collect();
        assert_eq!(words2, vec!["แค่", "ผ่าน ๆ", "ไป"]);
    }
}
