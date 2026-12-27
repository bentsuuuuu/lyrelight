use serde::Deserialize;

use crate::model::{LyricLine, LyricWord, LyricsDocument, LyricsError, LyricsSource, TimingKind};

const DEFAULT_LAST_LINE_DURATION_MS: u64 = 4_000;
const MIN_WORD_DURATION_MS: u64 = 40;

/// Parse standard LRC or Enhanced LRC (ELRC with inline `<mm:ss.xx>` word timestamps).
pub fn parse_lrc_or_elrc(
    raw: &str,
    fallback_title: &str,
    fallback_artist: &str,
    fallback_duration_ms: Option<u64>,
    source: LyricsSource,
) -> Result<LyricsDocument, LyricsError> {
    let cleaned = raw.strip_prefix('\u{feff}').unwrap_or(raw);

    let mut artist = fallback_artist.to_string();
    let mut title = fallback_title.to_string();
    let mut album: Option<String> = None;
    let mut duration_ms = fallback_duration_ms;
    let mut offset_ms: i64 = 0;

    struct RawEntry {
        start_ms: u64,
        content: String,
    }

    let mut entries: Vec<RawEntry> = Vec::new();

    for raw_line in cleaned.lines() {
        let line = raw_line.trim_end_matches('\r');
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }

        // Parse leading `[...]` tags.
        let mut cursor = trimmed;
        let mut timestamps: Vec<u64> = Vec::new();

        while cursor.starts_with('[') {
            let Some(close_idx) = cursor.find(']') else {
                break;
            };
            let tag = &cursor[1..close_idx];
            if let Some(ts_ms) = parse_timestamp_ms(tag) {
                timestamps.push(ts_ms);
                cursor = &cursor[close_idx + 1..];
            } else {
                if timestamps.is_empty() {
                    parse_metadata_tag(
                        tag,
                        &mut artist,
                        &mut title,
                        &mut album,
                        &mut duration_ms,
                        &mut offset_ms,
                    );
                    cursor = "";
                }
                break;
            }
        }

        if timestamps.is_empty() {
            continue;
        }

        // Keep exact spacing after a single optional separator space following `]`.
        let content = cursor.strip_prefix(' ').unwrap_or(cursor).to_string();
        for ts in timestamps {
            entries.push(RawEntry {
                start_ms: ts,
                content: content.clone(),
            });
        }
    }

    if entries.is_empty() {
        return Err(LyricsError::Parse {
            message: "no timestamped LRC/ELRC lines found".to_string(),
        });
    }

    entries.sort_by_key(|e| e.start_ms);

    let mut lines: Vec<LyricLine> = Vec::with_capacity(entries.len());
    let mut any_word_synced = false;

    for idx in 0..entries.len() {
        let entry = &entries[idx];
        let next_start_ms = entries.get(idx + 1).map(|e| e.start_ms);

        // Empty timestamp line marks an explicit instrumental gap / end boundary for previous line.
        if entry.content.trim().is_empty() {
            continue;
        }

        let fallback_end_ms = next_start_ms
            .filter(|&n| n > entry.start_ms)
            .unwrap_or_else(|| {
                duration_ms
                    .filter(|&d| d > entry.start_ms)
                    .unwrap_or(entry.start_ms + DEFAULT_LAST_LINE_DURATION_MS)
            });

        if let Some((text, words, explicit_end_ms)) =
            parse_elrc_words(&entry.content, entry.start_ms, fallback_end_ms)
        {
            any_word_synced = true;
            let line_end_ms = explicit_end_ms
                .or_else(|| words.last().map(|w| w.end_ms))
                .unwrap_or(fallback_end_ms)
                .max(entry.start_ms + MIN_WORD_DURATION_MS);

            lines.push(LyricLine {
                start_ms: entry.start_ms,
                end_ms: line_end_ms,
                text,
                words,
                is_word_synced: true,
            });
        } else {
            let text = entry.content.trim().to_string();
            let line_end_ms = fallback_end_ms.max(entry.start_ms + MIN_WORD_DURATION_MS);
            let words = estimate_words_for_line(&text, entry.start_ms, line_end_ms);
            lines.push(LyricLine {
                start_ms: entry.start_ms,
                end_ms: line_end_ms,
                text,
                words,
                is_word_synced: false,
            });
        }
    }

    if lines.is_empty() {
        return Err(LyricsError::Parse {
            message: "LRC/ELRC contained only empty timestamp markers".to_string(),
        });
    }

    let timing_kind = if any_word_synced {
        TimingKind::WordExact
    } else {
        TimingKind::LineEstimated
    };

    Ok(LyricsDocument {
        artist,
        title,
        album,
        duration_ms,
        offset_ms,
        timing_kind,
        source,
        lines,
    })
}

#[derive(Debug, Deserialize)]
struct LyricsFileYaml {
    metadata: Option<LyricsFileMetadata>,
    lines: Vec<LyricsFileLine>,
}

#[derive(Debug, Deserialize)]
struct LyricsFileMetadata {
    title: Option<String>,
    artist: Option<String>,
    album: Option<String>,
    duration_ms: Option<u64>,
}

#[derive(Debug, Deserialize)]
struct LyricsFileLine {
    text: String,
    start_ms: u64,
    end_ms: Option<u64>,
    words: Option<Vec<LyricsFileWord>>,
}

#[derive(Debug, Deserialize)]
struct LyricsFileWord {
    text: String,
    start_ms: u64,
    end_ms: Option<u64>,
}

/// Parse LRCLIB's YAML v1.0 `lyricsfile` payload (native word-level timestamps).
pub fn parse_lrclib_lyricsfile(
    yaml_str: &str,
    fallback_title: &str,
    fallback_artist: &str,
    fallback_duration_ms: Option<u64>,
    source: LyricsSource,
) -> Result<LyricsDocument, LyricsError> {
    let parsed: LyricsFileYaml = serde_yaml::from_str(yaml_str).map_err(|e| LyricsError::Parse {
        message: format!("failed to parse LRCLIB lyricsfile YAML: {e}"),
    })?;

    let meta = parsed.metadata.as_ref();
    let title = meta
        .and_then(|m| m.title.clone())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| fallback_title.to_string());
    let artist = meta
        .and_then(|m| m.artist.clone())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| fallback_artist.to_string());
    let album = meta.and_then(|m| m.album.clone()).filter(|s| !s.is_empty());
    let duration_ms = meta.and_then(|m| m.duration_ms).or(fallback_duration_ms);

    let mut raw_lines = parsed.lines;
    raw_lines.sort_by_key(|l| l.start_ms);

    let mut lines: Vec<LyricLine> = Vec::with_capacity(raw_lines.len());
    let mut multi_word_synced_lines = 0usize;

    for idx in 0..raw_lines.len() {
        let item = &raw_lines[idx];
        if item.text.trim().is_empty() {
            continue;
        }
        let next_start_ms = raw_lines.get(idx + 1).map(|l| l.start_ms);
        let line_end_ms = item
            .end_ms
            .filter(|&e| e > item.start_ms)
            .or_else(|| next_start_ms.filter(|&n| n > item.start_ms))
            .unwrap_or(item.start_ms + DEFAULT_LAST_LINE_DURATION_MS);

        if let Some(raw_words) = item.words.as_ref().filter(|w| !w.is_empty()) {
            if raw_words.len() > 1 {
                multi_word_synced_lines += 1;
            }
            let mut words = Vec::with_capacity(raw_words.len());
            for (w_idx, w) in raw_words.iter().enumerate() {
                let w_end = w
                    .end_ms
                    .filter(|&e| e > w.start_ms)
                    .or_else(|| {
                        raw_words
                            .get(w_idx + 1)
                            .map(|nw| nw.start_ms)
                            .filter(|&ns| ns > w.start_ms)
                    })
                    .unwrap_or(line_end_ms)
                    .max(w.start_ms + MIN_WORD_DURATION_MS);
                words.push(LyricWord {
                    text: w.text.clone(),
                    start_ms: w.start_ms,
                    end_ms: w_end,
                });
            }
            let is_word_synced = raw_words.len() > 1;
            lines.push(LyricLine {
                start_ms: item.start_ms,
                end_ms: line_end_ms.max(words.last().map(|w| w.end_ms).unwrap_or(line_end_ms)),
                text: item.text.clone(),
                words,
                is_word_synced,
            });
        } else {
            let words = estimate_words_for_line(&item.text, item.start_ms, line_end_ms);
            lines.push(LyricLine {
                start_ms: item.start_ms,
                end_ms: line_end_ms,
                text: item.text.clone(),
                words,
                is_word_synced: false,
            });
        }
    }

    if lines.is_empty() {
        return Err(LyricsError::Parse {
            message: "LRCLIB lyricsfile contained no lyric lines".to_string(),
        });
    }

    let timing_kind = if multi_word_synced_lines > 0 {
        TimingKind::WordExact
    } else {
        TimingKind::LineEstimated
    };

    Ok(LyricsDocument {
        artist,
        title,
        album,
        duration_ms,
        offset_ms: 0,
        timing_kind,
        source,
        lines,
    })
}

fn parse_metadata_tag(
    tag: &str,
    artist: &mut String,
    title: &mut String,
    album: &mut Option<String>,
    duration_ms: &mut Option<u64>,
    offset_ms: &mut i64,
) {
    let Some((key, val)) = tag.split_once(':') else {
        return;
    };
    let val = val.trim();
    match key.trim().to_ascii_lowercase().as_str() {
        "ar" if !val.is_empty() => *artist = val.to_string(),
        "ti" if !val.is_empty() => *title = val.to_string(),
        "al" if !val.is_empty() => *album = Some(val.to_string()),
        "length" => {
            if let Some(ms) = parse_timestamp_ms(val) {
                *duration_ms = Some(ms);
            }
        }
        "offset" => {
            if let Ok(parsed) = val.parse::<i64>() {
                *offset_ms = parsed;
            }
        }
        _ => {}
    }
}

/// Parses `mm:ss.xx`, `mm:ss.xxx`, `mm:ss:xx`, or `mm:ss` into milliseconds.
pub fn parse_timestamp_ms(input: &str) -> Option<u64> {
    let s = input.trim();
    let (min_part, rest) = s.split_once(':')?;
    if min_part.is_empty() || !min_part.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let minutes: u64 = min_part.parse().ok()?;

    let (sec_part, frac_part) = if let Some((sec, frac)) = rest.split_once('.') {
        (sec, Some(frac))
    } else if let Some((sec, frac)) = rest.split_once(':') {
        (sec, Some(frac))
    } else {
        (rest, None)
    };

    if sec_part.is_empty() || !sec_part.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let seconds: u64 = sec_part.parse().ok()?;

    let millis: u64 = match frac_part {
        None => 0,
        Some(f) if f.is_empty() || !f.chars().all(|c| c.is_ascii_digit()) => return None,
        Some(f) => match f.len() {
            1 => f.parse::<u64>().ok()? * 100,
            2 => f.parse::<u64>().ok()? * 10,
            3 => f.parse::<u64>().ok()?,
            _ => f[..3].parse::<u64>().ok()?,
        },
    };

    Some(minutes * 60_000 + seconds * 1_000 + millis)
}

/// Parse inline ELRC `<mm:ss.xx>` word timestamps, preserving exact spacing (safe for EN + TH).
fn parse_elrc_words(
    content: &str,
    line_start_ms: u64,
    fallback_end_ms: u64,
) -> Option<(String, Vec<LyricWord>, Option<u64>)> {
    if !content.contains('<') || !content.contains('>') {
        return None;
    }

    let mut segments: Vec<(u64, String)> = Vec::new();
    let mut explicit_trailing_end_ms: Option<u64> = None;
    let mut found_any_tag = false;
    let mut cursor = content;

    // Optional text before first `<...>` tag inherits `line_start_ms`.
    if let Some(first_lt) = cursor.find('<') {
        if first_lt > 0 {
            let prefix = &cursor[..first_lt];
            if !prefix.is_empty() {
                segments.push((line_start_ms, prefix.to_string()));
            }
            cursor = &cursor[first_lt..];
        }
    }

    while !cursor.is_empty() {
        if let Some(rest) = cursor.strip_prefix('<') {
            if let Some(gt_idx) = rest.find('>') {
                let tag = &rest[..gt_idx];
                if let Some(ts_ms) = parse_timestamp_ms(tag) {
                    found_any_tag = true;
                    let after_tag = &rest[gt_idx + 1..];
                    let next_tag_pos = after_tag.find('<').unwrap_or(after_tag.len());
                    let text_chunk = &after_tag[..next_tag_pos];
                    if text_chunk.is_empty() && next_tag_pos == after_tag.len() {
                        explicit_trailing_end_ms = Some(ts_ms);
                    } else if !text_chunk.is_empty() {
                        segments.push((ts_ms, text_chunk.to_string()));
                    }
                    cursor = &after_tag[next_tag_pos..];
                    continue;
                }
            }
        }
        // Not a valid timestamp tag; append literally to previous segment or break.
        if let Some(last) = segments.last_mut() {
            last.1.push_str(cursor);
        }
        break;
    }

    if !found_any_tag || segments.is_empty() {
        return None;
    }

    let mut full_text = String::new();
    let mut words: Vec<LyricWord> = Vec::with_capacity(segments.len());

    for idx in 0..segments.len() {
        let (start_ms, ref text) = segments[idx];
        full_text.push_str(text);
        let end_ms = segments
            .get(idx + 1)
            .map(|(next_start, _)| *next_start)
            .or(explicit_trailing_end_ms)
            .unwrap_or(fallback_end_ms)
            .max(start_ms + MIN_WORD_DURATION_MS);

        words.push(LyricWord {
            text: text.clone(),
            start_ms,
            end_ms,
        });
    }

    Some((full_text, words, explicit_trailing_end_ms))
}

/// For standard line-timed LRC, split on whitespace while preserving trailing spaces
/// and distribute the line duration proportionally by character count.
fn estimate_words_for_line(text: &str, start_ms: u64, end_ms: u64) -> Vec<LyricWord> {
    let duration_ms = end_ms.saturating_sub(start_ms).max(MIN_WORD_DURATION_MS);
    let mut tokens: Vec<String> = Vec::new();

    let mut current = String::new();
    let mut chars = text.chars().peekable();
    while let Some(ch) = chars.next() {
        current.push(ch);
        if ch.is_whitespace() {
            while let Some(&next) = chars.peek() {
                if next.is_whitespace() {
                    current.push(chars.next().unwrap());
                } else {
                    break;
                }
            }
            tokens.push(std::mem::take(&mut current));
        }
    }
    if !current.is_empty() {
        tokens.push(current);
    }

    if tokens.is_empty() {
        return vec![LyricWord {
            text: text.to_string(),
            start_ms,
            end_ms: start_ms + duration_ms,
        }];
    }

    let weights: Vec<usize> = tokens
        .iter()
        .map(|t| t.trim().chars().count().max(1))
        .collect();
    let total_weight: usize = weights.iter().sum::<usize>().max(1);

    let mut words = Vec::with_capacity(tokens.len());
    let mut acc_weight = 0usize;
    for (idx, (tok, w)) in tokens.into_iter().zip(weights).enumerate() {
        let w_start = start_ms + (duration_ms * acc_weight as u64) / total_weight as u64;
        acc_weight += w;
        let w_end = if idx + 1 == total_weight || acc_weight >= total_weight {
            start_ms + duration_ms
        } else {
            start_ms + (duration_ms * acc_weight as u64) / total_weight as u64
        };
        words.push(LyricWord {
            text: tok,
            start_ms: w_start,
            end_ms: w_end.max(w_start + 1),
        });
    }

    words
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_elrc_english_and_thai_without_injecting_spaces() {
        let raw = "\
[ar:Lyrelight]
[ti:Test]
[offset:+50]
[00:01.00]<00:01.00>Hello <00:01.50>world<00:02.10>
[00:03.00]<00:03.00>แสงไฟ<00:03.40>ริมจอ<00:03.90>
";
        let doc = parse_lrc_or_elrc(raw, "Fallback", "Artist", None, LyricsSource::LocalFolder)
            .expect("should parse ELRC");
        assert_eq!(doc.timing_kind, TimingKind::WordExact);
        assert_eq!(doc.offset_ms, 50);
        assert_eq!(doc.lines.len(), 2);
        assert_eq!(doc.lines[0].text, "Hello world");
        assert_eq!(doc.lines[0].words.len(), 2);
        assert_eq!(doc.lines[0].words[0].start_ms, 1000);
        assert_eq!(doc.lines[0].words[0].end_ms, 1500);
        assert_eq!(doc.lines[0].words[1].end_ms, 2100);
        assert_eq!(doc.lines[1].text, "แสงไฟริมจอ");
        assert_eq!(doc.lines[1].words[0].text, "แสงไฟ");
        assert_eq!(doc.lines[1].words[1].text, "ริมจอ");
    }

    #[test]
    fn parses_multi_timestamp_lrc_and_sorts() {
        let raw = "[00:10.00][00:02.50]Repeated chorus\n[00:06.00]Verse line\n";
        let doc = parse_lrc_or_elrc(raw, "Song", "Artist", None, LyricsSource::LrclibNetwork)
            .expect("should parse LRC");
        assert_eq!(doc.timing_kind, TimingKind::LineEstimated);
        assert_eq!(doc.lines.len(), 3);
        assert_eq!(doc.lines[0].start_ms, 2500);
        assert_eq!(doc.lines[1].start_ms, 6000);
        assert_eq!(doc.lines[2].start_ms, 10000);
    }

    #[test]
    fn parses_lrclib_yaml_lyricsfile() {
        let yaml = r#"
version: '1.0'
metadata:
  title: Yellow
  artist: Coldplay
  duration_ms: 267000
lines:
- text: Look at the stars
  start_ms: 33370
  end_ms: 34667
  words:
  - text: 'Look '
    start_ms: 33370
  - text: 'at '
    start_ms: 33803
  - text: 'the '
    start_ms: 33944
  - text: stars
    start_ms: 34152
"#;
        let doc = parse_lrclib_lyricsfile(yaml, "Fallback", "Fallback", None, LyricsSource::LrclibNetwork)
            .expect("should parse lyricsfile");
        assert_eq!(doc.timing_kind, TimingKind::WordExact);
        assert_eq!(doc.lines.len(), 1);
        assert_eq!(doc.lines[0].words.len(), 4);
        assert_eq!(doc.lines[0].words[0].end_ms, 33803);
        assert_eq!(doc.lines[0].words[3].end_ms, 34667);
    }
}
