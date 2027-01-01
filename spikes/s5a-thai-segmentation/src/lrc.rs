use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LrcLine {
    pub index: usize,
    pub start_ms: u64,
    /// Duration until the next LRC timestamp (including blank end-marker lines).
    pub raw_duration_ms: Option<u64>,
    pub text: String,
    /// True if the next timestamped entry in the LRC was explicitly blank (marking line end).
    pub has_explicit_end: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ParsedLrc {
    pub lines: Vec<LrcLine>,
    pub blank_markers: usize,
    pub inline_translation_lines: usize,
}

/// Parse standard synced LRC text into ordered, non-empty lyric lines with durations.
pub fn parse_lrc(input: &str) -> ParsedLrc {
    let mut raw_entries: Vec<(u64, String)> = Vec::new();

    for raw_line in input.lines() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut rest = trimmed;
        let mut timestamps = Vec::new();
        while rest.starts_with('[') {
            if let Some(close_idx) = rest.find(']') {
                let tag = &rest[1..close_idx];
                if let Some(ms) = parse_timestamp_ms(tag) {
                    timestamps.push(ms);
                    rest = &rest[close_idx + 1..];
                } else {
                    // Metadata tag like [ti:...], [ar:...], [length:...]
                    timestamps.clear();
                    break;
                }
            } else {
                break;
            }
        }
        if timestamps.is_empty() {
            continue;
        }
        let text = rest.trim().to_string();
        for ts in timestamps {
            raw_entries.push((ts, text.clone()));
        }
    }

    raw_entries.sort_by_key(|(ts, _)| *ts);

    let mut lines = Vec::new();
    let mut blank_markers = 0usize;
    let mut inline_translation_lines = 0usize;

    for i in 0..raw_entries.len() {
        let (start_ms, ref text) = raw_entries[i];
        if text.is_empty() {
            blank_markers += 1;
            continue;
        }
        if text.contains('^') {
            inline_translation_lines += 1;
        }
        let (raw_duration_ms, has_explicit_end) = if i + 1 < raw_entries.len() {
            let (next_ts, ref next_text) = raw_entries[i + 1];
            (
                Some(next_ts.saturating_sub(start_ms)),
                next_text.is_empty(),
            )
        } else {
            (None, false)
        };

        lines.push(LrcLine {
            index: lines.len(),
            start_ms,
            raw_duration_ms,
            text: text.clone(),
            has_explicit_end,
        });
    }

    ParsedLrc {
        lines,
        blank_markers,
        inline_translation_lines,
    }
}

fn parse_timestamp_ms(tag: &str) -> Option<u64> {
    let (min_str, sec_str) = tag.split_once(':')?;
    let mins: u64 = min_str.parse().ok()?;
    let (whole_str, frac_str) = match sec_str.split_once('.') {
        Some((w, f)) => (w, f),
        None => (sec_str, "0"),
    };
    let secs: u64 = whole_str.parse().ok()?;
    let frac_ms: u64 = match frac_str.len() {
        0 => 0,
        1 => frac_str.parse::<u64>().ok()? * 100,
        2 => frac_str.parse::<u64>().ok()? * 10,
        _ => frac_str[..3].parse::<u64>().ok()?,
    };
    Some(mins * 60_000 + secs * 1_000 + frac_ms)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_timestamps_and_blank_end_markers() {
        let sample = "\
[ti:Test]
[00:01.50] ฝนตกอีกแล้ว
[00:05.00]
[00:12.00] คืนนี้คงหนาว
";
        let parsed = parse_lrc(sample);
        assert_eq!(parsed.lines.len(), 2);
        assert_eq!(parsed.blank_markers, 1);
        assert_eq!(parsed.lines[0].start_ms, 1500);
        assert_eq!(parsed.lines[0].raw_duration_ms, Some(3500));
        assert!(parsed.lines[0].has_explicit_end);
        assert_eq!(parsed.lines[1].raw_duration_ms, None);
    }
}
