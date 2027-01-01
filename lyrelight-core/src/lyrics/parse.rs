//! LRC, Enhanced LRC, TTML, and LRCLIB lyricsfile parsers (FR-LY-07).

use super::model::{LyricLine, LyricWord, LyricsDocument, TimingKind};

/// Detected lyrics serialisation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LyricsFormat {
    Lrc,
    Ttml,
    Lyricsfile,
}

/// Parser failure. Callers treat this as a provider miss.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParseError {
    pub message: String,
}

impl ParseError {
    fn new(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
        }
    }
}

impl std::fmt::Display for ParseError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for ParseError {}

/// Guess the format from the payload.
pub fn detect_lyrics_format(input: &str) -> LyricsFormat {
    let trimmed = strip_bom(input).trim_start();
    if trimmed.starts_with('<') || trimmed.contains("<tt") {
        LyricsFormat::Ttml
    } else if trimmed.starts_with("version:") || trimmed.contains("\nlines:") {
        LyricsFormat::Lyricsfile
    } else {
        LyricsFormat::Lrc
    }
}

/// Parse lyrics from any supported format.
pub fn parse_lyrics(input: &str) -> Result<LyricsDocument, ParseError> {
    parse_lyrics_as(input, detect_lyrics_format(input))
}

/// Parse lyrics as a known format.
pub fn parse_lyrics_as(input: &str, format: LyricsFormat) -> Result<LyricsDocument, ParseError> {
    let input = strip_bom(input);
    let mut document = match format {
        LyricsFormat::Lrc => parse_lrc(input)?,
        LyricsFormat::Ttml => parse_ttml(input)?,
        LyricsFormat::Lyricsfile => parse_lyricsfile(input)?,
    };
    document.lines.sort_by_key(|line| line.start_ms);
    fill_missing_ends(&mut document.lines);
    if document.lines.is_empty() {
        return Err(ParseError::new("lyrics contained no timed lines"));
    }
    Ok(document)
}

fn strip_bom(input: &str) -> &str {
    input.strip_prefix('\u{feff}').unwrap_or(input)
}

fn parse_lrc(input: &str) -> Result<LyricsDocument, ParseError> {
    let mut offset_ms: i64 = 0;
    let mut lines = Vec::new();
    let mut saw_word_tags = false;

    for raw in input.lines() {
        let line = raw.trim();
        if line.is_empty() {
            continue;
        }
        if let Some(offset) = parse_offset_tag(line) {
            offset_ms = offset;
            continue;
        }
        if is_id_tag(line) {
            continue;
        }

        let (stamps, rest) = take_line_timestamps(line);
        if stamps.is_empty() {
            continue;
        }
        let (words, text, line_has_words) = parse_enhanced_words(rest, offset_ms);
        if line_has_words {
            saw_word_tags = true;
        }
        for stamp in stamps {
            let start_ms = apply_offset(stamp, offset_ms);
            let mut line_words = words.clone();
            if line_has_words {
                for word in &mut line_words {
                    if word.end_ms < word.start_ms {
                        word.end_ms = word.start_ms;
                    }
                }
            }
            lines.push(LyricLine {
                start_ms,
                end_ms: start_ms,
                text: text.clone(),
                words: line_words,
                agent: None,
                background: false,
                estimated: false,
            });
        }
    }

    Ok(LyricsDocument {
        lines,
        timing: if saw_word_tags {
            TimingKind::Word
        } else {
            TimingKind::Line
        },
        estimated: false,
        provider_id: String::new(),
    })
}

fn parse_offset_tag(line: &str) -> Option<i64> {
    let lower = line.to_ascii_lowercase();
    let inner = lower.strip_prefix("[offset:")?.strip_suffix(']')?;
    inner.trim().parse().ok()
}

fn is_id_tag(line: &str) -> bool {
    let Some(inner) = line.strip_prefix('[').and_then(|s| s.strip_suffix(']')) else {
        return false;
    };
    let Some((key, _)) = inner.split_once(':') else {
        return false;
    };
    key.chars().all(|c| c.is_ascii_alphabetic()) && parse_timestamp_body(inner).is_none()
}

fn take_line_timestamps(line: &str) -> (Vec<u64>, &str) {
    let mut stamps = Vec::new();
    let mut rest = line;
    loop {
        let Some(after) = rest.strip_prefix('[') else {
            break;
        };
        let Some(end) = after.find(']') else {
            break;
        };
        let body = &after[..end];
        let Some(ms) = parse_timestamp_body(body) else {
            break;
        };
        stamps.push(ms);
        rest = &after[end + 1..];
    }
    (stamps, rest)
}

fn parse_timestamp_body(body: &str) -> Option<u64> {
    // mm:ss, mm:ss.xx, mm:ss.xxx, mm:ss:xx
    let (minutes, rest) = body.split_once(':')?;
    if !minutes.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let minutes: u64 = minutes.parse().ok()?;
    let (seconds, frac_ms) = if let Some((sec, frac)) = rest.split_once('.') {
        (sec, fraction_to_ms(frac)?)
    } else if let Some((sec, frac)) = rest.split_once(':') {
        (sec, fraction_to_ms(frac)?)
    } else {
        (rest, 0)
    };
    if seconds.len() != 2 || !seconds.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let seconds: u64 = seconds.parse().ok()?;
    if seconds >= 60 {
        return None;
    }
    Some(minutes * 60_000 + seconds * 1_000 + frac_ms)
}

fn fraction_to_ms(frac: &str) -> Option<u64> {
    if frac.is_empty() || !frac.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let value: u64 = frac.parse().ok()?;
    Some(match frac.len() {
        1 => value * 100,
        2 => value * 10,
        _ => {
            let digits = frac.len() as u32;
            value * 10u64.pow(3u32.saturating_sub(digits.min(3)))
                / 10u64.pow(digits.saturating_sub(3))
        }
    })
}

fn apply_offset(stamp_ms: u64, offset_ms: i64) -> u64 {
    let adjusted = stamp_ms as i64 + offset_ms;
    adjusted.max(0) as u64
}

fn parse_enhanced_words(rest: &str, offset_ms: i64) -> (Vec<LyricWord>, String, bool) {
    if !rest.contains('<') {
        let text = rest.trim().to_string();
        return (Vec::new(), text, false);
    }

    let mut words: Vec<LyricWord> = Vec::new();
    let mut text = String::new();
    let mut cursor = rest;
    let mut pending_start: Option<u64> = None;
    let mut saw = false;

    while !cursor.is_empty() {
        if let Some(after) = cursor.strip_prefix('<') {
            if let Some(end) = after.find('>') {
                if let Some(ms) = parse_timestamp_body(&after[..end]) {
                    saw = true;
                    let stamped = apply_offset(ms, offset_ms);
                    if let Some(start) = pending_start {
                        if let Some(last) = words.last_mut() {
                            last.end_ms = stamped;
                        } else {
                            let _ = start;
                        }
                    }
                    pending_start = Some(stamped);
                    cursor = &after[end + 1..];
                    continue;
                }
            }
        }

        let next_tag = cursor.find('<').unwrap_or(cursor.len());
        let chunk = &cursor[..next_tag];
        if !chunk.is_empty() {
            text.push_str(chunk);
            if let Some(start) = pending_start {
                words.push(LyricWord {
                    text: chunk.to_string(),
                    start_ms: start,
                    end_ms: start,
                });
            }
        }
        cursor = &cursor[next_tag..];
        if next_tag == 0 && !cursor.starts_with('<') {
            break;
        }
        if next_tag == 0 && cursor.starts_with('<') {
            // Unparsed '<' that is not a timestamp.
            text.push('<');
            cursor = &cursor[1..];
        }
    }

    let display = if text.trim().is_empty() {
        rest.replace(|c| c == '<' || c == '>', "")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
    } else {
        collapse_ws_keep(&text)
    };
    (words, display, saw)
}

fn collapse_ws_keep(text: &str) -> String {
    text.trim().to_string()
}

fn parse_ttml(input: &str) -> Result<LyricsDocument, ParseError> {
    let doc = roxmltree::Document::parse(input)
        .map_err(|err| ParseError::new(format!("TTML parse error: {err}")))?;
    let mut agents = std::collections::HashMap::new();
    for node in doc.descendants().filter(|n| n.has_tag_name("agent")) {
        if let Some(id) = xml_attr(node, "id") {
            let name = node
                .descendants()
                .find(|n| n.has_tag_name("name"))
                .and_then(|n| n.text())
                .unwrap_or(id)
                .to_string();
            agents.insert(id.to_string(), name);
        }
    }

    let mut lines = Vec::new();
    let mut saw_words = false;
    for p in doc.descendants().filter(|n| n.has_tag_name("p")) {
        let start_ms = xml_attr(p, "begin").and_then(parse_ttml_time).unwrap_or(0);
        let end_ms = xml_attr(p, "end")
            .and_then(parse_ttml_time)
            .unwrap_or(start_ms);
        let agent = xml_attr(p, "agent")
            .map(|id| agents.get(id).cloned().unwrap_or_else(|| id.to_string()));

        let mut lead_words = Vec::new();
        let mut lead_text = String::new();
        let mut bg_words = Vec::new();
        let mut bg_text = String::new();
        let mut bg_start = None;
        let mut bg_end = None;

        let spans: Vec<_> = p
            .children()
            .filter(|n| n.is_element() && n.has_tag_name("span"))
            .collect();
        if spans.is_empty() {
            lead_text = collect_text(p);
        } else {
            saw_words = true;
            for span in spans {
                let role = xml_attr(span, "role").unwrap_or("");
                if role == "x-bg" {
                    let (words, text, start, end) = collect_span_words(span);
                    if bg_start.is_none() {
                        bg_start =
                            start.or_else(|| xml_attr(span, "begin").and_then(parse_ttml_time));
                    }
                    bg_end = end
                        .or_else(|| xml_attr(span, "end").and_then(parse_ttml_time))
                        .or(bg_end);
                    bg_words.extend(words);
                    bg_text.push_str(&text);
                } else {
                    let word_text = collect_text(span);
                    let w_start = xml_attr(span, "begin")
                        .and_then(parse_ttml_time)
                        .unwrap_or(start_ms);
                    let w_end = xml_attr(span, "end")
                        .and_then(parse_ttml_time)
                        .unwrap_or(end_ms);
                    lead_text.push_str(&word_text);
                    if !word_text.trim().is_empty() {
                        lead_words.push(LyricWord {
                            text: word_text,
                            start_ms: w_start,
                            end_ms: w_end.max(w_start),
                        });
                    }
                }
            }
        }

        let lead_text = lead_text.trim().to_string();
        if !lead_text.is_empty() {
            lines.push(LyricLine {
                start_ms,
                end_ms: end_ms.max(start_ms),
                text: lead_text,
                words: lead_words,
                agent: agent.clone(),
                background: false,
                estimated: false,
            });
        }
        let bg_text = bg_text.trim().to_string();
        if !bg_text.is_empty() {
            lines.push(LyricLine {
                start_ms: bg_start.unwrap_or(start_ms),
                end_ms: bg_end.unwrap_or(end_ms).max(bg_start.unwrap_or(start_ms)),
                text: bg_text,
                words: bg_words,
                agent,
                background: true,
                estimated: false,
            });
        }
    }

    Ok(LyricsDocument {
        lines,
        timing: if saw_words {
            TimingKind::Word
        } else {
            TimingKind::Line
        },
        estimated: false,
        provider_id: String::new(),
    })
}

fn collect_span_words(
    span: roxmltree::Node<'_, '_>,
) -> (Vec<LyricWord>, String, Option<u64>, Option<u64>) {
    let inner: Vec<_> = span
        .children()
        .filter(|n| n.is_element() && n.has_tag_name("span"))
        .collect();
    if inner.is_empty() {
        let text = collect_text(span);
        let start = xml_attr(span, "begin").and_then(parse_ttml_time);
        let end = xml_attr(span, "end").and_then(parse_ttml_time);
        let words = if text.trim().is_empty() {
            Vec::new()
        } else {
            vec![LyricWord {
                text: text.clone(),
                start_ms: start.unwrap_or(0),
                end_ms: end.unwrap_or(start.unwrap_or(0)),
            }]
        };
        return (words, text, start, end);
    }
    let mut words = Vec::new();
    let mut text = String::new();
    let mut start = None;
    let mut end = None;
    for child in inner {
        let piece = collect_text(child);
        let w_start = xml_attr(child, "begin").and_then(parse_ttml_time);
        let w_end = xml_attr(child, "end").and_then(parse_ttml_time);
        if start.is_none() {
            start = w_start;
        }
        if w_end.is_some() {
            end = w_end;
        }
        text.push_str(&piece);
        if !piece.trim().is_empty() {
            words.push(LyricWord {
                text: piece,
                start_ms: w_start.unwrap_or(0),
                end_ms: w_end.unwrap_or(w_start.unwrap_or(0)),
            });
        }
    }
    (words, text, start, end)
}

fn collect_text(node: roxmltree::Node<'_, '_>) -> String {
    let mut out = String::new();
    for child in node.children() {
        if child.is_text() {
            if let Some(text) = child.text() {
                out.push_str(text);
            }
        } else if child.is_element() && !child.has_tag_name("span") {
            out.push_str(&collect_text(child));
        } else if child.is_element() && xml_attr(child, "role") != Some("x-bg") {
            out.push_str(&collect_text(child));
        }
    }
    out
}

fn xml_attr<'a>(node: roxmltree::Node<'a, 'a>, local: &str) -> Option<&'a str> {
    node.attributes()
        .find(|attr| attr.name() == local)
        .map(|attr| attr.value())
}

fn parse_ttml_time(raw: &str) -> Option<u64> {
    let raw = raw.trim();
    if let Some(stripped) = raw.strip_suffix('s') {
        let seconds: f64 = stripped.parse().ok()?;
        return Some((seconds * 1000.0).round() as u64);
    }
    if raw.contains(':') {
        let parts: Vec<&str> = raw.split(':').collect();
        let (hours, minutes, seconds) = match parts.as_slice() {
            [m, s] => (0.0, m.parse::<f64>().ok()?, parse_seconds(s)?),
            [h, m, s] => (
                h.parse::<f64>().ok()?,
                m.parse::<f64>().ok()?,
                parse_seconds(s)?,
            ),
            _ => return None,
        };
        return Some(((hours * 3600.0 + minutes * 60.0 + seconds) * 1000.0).round() as u64);
    }
    let seconds: f64 = raw.parse().ok()?;
    Some((seconds * 1000.0).round() as u64)
}

fn parse_seconds(raw: &str) -> Option<f64> {
    raw.parse().ok()
}

fn parse_lyricsfile(input: &str) -> Result<LyricsDocument, ParseError> {
    let mut lines = Vec::new();
    let mut current: Option<LyricLine> = None;
    let mut in_words = false;
    let mut pending_word: Option<LyricWord> = None;
    let mut saw_words = false;

    let flush_word = |line: &mut LyricLine, word: &mut Option<LyricWord>| {
        if let Some(word) = word.take() {
            line.words.push(word);
        }
    };

    for raw in input.lines() {
        let line = raw.trim_end();
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if trimmed == "lines:"
            || trimmed.starts_with("version:")
            || trimmed.starts_with("metadata:")
        {
            continue;
        }
        if trimmed.starts_with("title:")
            || trimmed.starts_with("artist:")
            || trimmed.starts_with("album:")
            || trimmed.starts_with("duration_ms:")
            || trimmed.starts_with("instrumental:")
            || trimmed.starts_with("language:")
        {
            continue;
        }

        // LRCLIB lyricsfile uses column-0 `- text:` for lines and indented
        // `- text:` for words. Word objects often omit `end_ms`.
        let indented = raw.starts_with(' ') || raw.starts_with('\t');
        if !indented && trimmed.starts_with("- text:") {
            if let Some(mut done) = current.take() {
                flush_word(&mut done, &mut pending_word);
                finish_word_ends(&mut done);
                lines.push(done);
            }
            in_words = false;
            current = Some(LyricLine {
                start_ms: 0,
                end_ms: 0,
                text: yaml_value(trimmed.trim_start_matches("- text:")),
                words: Vec::new(),
                agent: None,
                background: false,
                estimated: false,
            });
            continue;
        }

        if trimmed == "words:" {
            in_words = true;
            saw_words = true;
            continue;
        }

        if indented && in_words && trimmed.starts_with("- text:") {
            if let Some(line) = current.as_mut() {
                flush_word(line, &mut pending_word);
            }
            pending_word = Some(LyricWord {
                text: yaml_value(trimmed.trim_start_matches("- text:")),
                start_ms: 0,
                end_ms: 0,
            });
            continue;
        }

        if let Some(value) = trimmed.strip_prefix("start_ms:") {
            let ms = value.trim().parse::<u64>().unwrap_or(0);
            if in_words {
                if let Some(word) = pending_word.as_mut() {
                    word.start_ms = ms;
                }
            } else if let Some(line) = current.as_mut() {
                line.start_ms = ms;
            }
            continue;
        }
        if let Some(value) = trimmed.strip_prefix("end_ms:") {
            let ms = value.trim().parse::<u64>().unwrap_or(0);
            if in_words {
                if let Some(word) = pending_word.as_mut() {
                    word.end_ms = ms;
                }
            } else if let Some(line) = current.as_mut() {
                line.end_ms = ms;
                in_words = false;
            }
            continue;
        }

        if trimmed.starts_with("- text:") {
            in_words = false;
        }
    }

    if let Some(mut done) = current.take() {
        flush_word(&mut done, &mut pending_word);
        finish_word_ends(&mut done);
        lines.push(done);
    }

    if lines.is_empty() {
        return Err(ParseError::new("lyricsfile contained no lines"));
    }

    Ok(LyricsDocument {
        lines,
        timing: if saw_words {
            TimingKind::Word
        } else {
            TimingKind::Line
        },
        estimated: false,
        provider_id: String::new(),
    })
}

fn yaml_value(raw: &str) -> String {
    let value = raw.trim();
    if (value.starts_with('\'') && value.ends_with('\''))
        || (value.starts_with('"') && value.ends_with('"'))
    {
        value[1..value.len() - 1].replace("''", "'")
    } else {
        value.to_string()
    }
}

fn finish_word_ends(line: &mut LyricLine) {
    for i in 0..line.words.len() {
        if line.words[i].end_ms == 0 || line.words[i].end_ms < line.words[i].start_ms {
            let end = line
                .words
                .get(i + 1)
                .map(|next| next.start_ms)
                .unwrap_or(line.end_ms.max(line.words[i].start_ms));
            line.words[i].end_ms = end.max(line.words[i].start_ms);
        }
    }
    if line.end_ms == 0 {
        line.end_ms = line
            .words
            .last()
            .map(|word| word.end_ms)
            .unwrap_or(line.start_ms);
    }
}

fn fill_missing_ends(lines: &mut [LyricLine]) {
    for i in 0..lines.len() {
        if lines[i].end_ms <= lines[i].start_ms {
            let next_start = lines.get(i + 1).map(|line| line.start_ms);
            lines[i].end_ms = next_start.unwrap_or(lines[i].start_ms + 4_000);
        }
        if lines[i].words.is_empty() {
            continue;
        }
        let line_end = lines[i].end_ms;
        let word_count = lines[i].words.len();
        for w in 0..word_count {
            if lines[i].words[w].end_ms <= lines[i].words[w].start_ms {
                let end = lines[i]
                    .words
                    .get(w + 1)
                    .map(|next| next.start_ms)
                    .unwrap_or(line_end);
                lines[i].words[w].end_ms = end.max(lines[i].words[w].start_ms);
            }
        }
    }
}
