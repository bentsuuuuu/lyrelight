use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Instant;

use serde::{Deserialize, Serialize};

use lyrelight_s5a_thai_segmentation::lrc::{parse_lrc, ParsedLrc};
use lyrelight_s5a_thai_segmentation::postprocess::{postprocess_for_karaoke, PostProcessConfig};
use lyrelight_s5a_thai_segmentation::segmenters::{
    contains_latin, contains_thai, find_grapheme_splits, is_thai_consonant, EngineKind,
    SegmenterSuite,
};
use lyrelight_s5a_thai_segmentation::timing::{
    compute_active_duration_ms, max_boundary_shift_ms, phonetic_weight, schedule_line,
    TimingStrategy,
};

#[derive(Debug, Clone, Deserialize, Serialize)]
struct TrackManifestEntry {
    id: u64,
    slug: String,
    artist: String,
    track: String,
    genre: String,
    notes: String,
}

#[derive(Debug, Deserialize)]
struct LrcLibResponse {
    #[serde(rename = "syncedLyrics")]
    synced_lyrics: Option<String>,
}

struct LoadedSong {
    slug: String,
    #[allow(dead_code)]
    label: String,
    genre: String,
    parsed: ParsedLrc,
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mode = args.first().map(|s| s.as_str()).unwrap_or("--full");

    let crate_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let manifest_path = crate_dir.join("corpus/lrclib_tracks.json");
    let cache_dir = crate_dir.join(".cache");
    let edge_lrc_path = crate_dir.join("corpus/edge_cases.lrc");

    let manifest: Vec<TrackManifestEntry> = serde_json::from_str(
        &fs::read_to_string(&manifest_path).expect("read corpus/lrclib_tracks.json"),
    )
    .expect("parse corpus/lrclib_tracks.json");

    if mode == "--fetch" {
        fetch_all(&manifest, &cache_dir);
        return;
    }

    let suite = SegmenterSuite::new();
    println!("=== Lyrelight Spike S5a: Thai ICU Word Segmentation ===");
    println!(
        "Engines available: {:?} | ICU4C: {}",
        suite.available_engines(),
        suite.icu4c_library().unwrap_or("unavailable")
    );
    println!();

    let mut songs = load_cached_songs(&manifest, &cache_dir);
    if songs.is_empty() && mode != "--edge-only" {
        eprintln!("Cache empty; fetching 10 LRCLIB tracks into {}...", cache_dir.display());
        fetch_all(&manifest, &cache_dir);
        songs = load_cached_songs(&manifest, &cache_dir);
    }

    let edge_lrc = parse_lrc(&fs::read_to_string(&edge_lrc_path).expect("read edge_cases.lrc"));
    let edge_song = LoadedSong {
        slug: "00-edge-cases".into(),
        label: "Synthetic Edge-Case Suite".into(),
        genre: "edge-cases".into(),
        parsed: edge_lrc,
    };

    match mode {
        "--edge-only" => {
            print_edge_case_comparison(&suite, &edge_song);
        }
        "--disagreements" => {
            print_engine_disagreements(&suite, &songs, 60);
        }
        "--failure-audit" => {
            print_failure_audit(&suite, &songs, &edge_song);
        }
        "--deep-audit" => {
            print_deep_audit(&suite, &songs);
        }
        "--karaoke-sim" => {
            print_karaoke_timeline_samples(&suite, &songs, &edge_song);
        }
        "--bench" => {
            run_benchmark(&suite, &songs);
        }
        _ => {
            print_corpus_overview(&suite, &songs);
            print_edge_case_comparison(&suite, &edge_song);
            print_failure_audit(&suite, &songs, &edge_song);
            print_timing_analysis(&suite, &songs);
            print_karaoke_timeline_samples(&suite, &songs, &edge_song);
            run_benchmark(&suite, &songs);
        }
    }
}

fn fetch_all(manifest: &[TrackManifestEntry], cache_dir: &Path) {
    fs::create_dir_all(cache_dir).expect("create .cache dir");
    for entry in manifest {
        let dest = cache_dir.join(format!("{}.lrc", entry.slug));
        if dest.exists() {
            println!("CACHED  {}", dest.display());
            continue;
        }
        let url = format!("https://lrclib.net/api/get/{}", entry.id);
        let output = Command::new("curl")
            .args([
                "-sS",
                "--fail",
                "-A",
                "Lyrelight-S5a-Spike/0.1 (https://github.com/bentsuuuuu/lyrelight)",
                &url,
            ])
            .output()
            .expect("invoke curl");
        if !output.status.success() {
            eprintln!(
                "FAILED  id={} ({}): {}",
                entry.id,
                entry.slug,
                String::from_utf8_lossy(&output.stderr)
            );
            continue;
        }
        let resp: LrcLibResponse =
            serde_json::from_slice(&output.stdout).expect("parse LRCLIB json");
        if let Some(lrc) = resp.synced_lyrics {
            fs::write(&dest, lrc).expect("write cached lrc");
            println!("FETCHED id={} -> {}", entry.id, dest.display());
        } else {
            eprintln!("NO SYNCED LYRICS id={}", entry.id);
        }
    }
}

fn load_cached_songs(manifest: &[TrackManifestEntry], cache_dir: &Path) -> Vec<LoadedSong> {
    let mut out = Vec::new();
    for entry in manifest {
        let path = cache_dir.join(format!("{}.lrc", entry.slug));
        if let Ok(raw) = fs::read_to_string(&path) {
            out.push(LoadedSong {
                slug: entry.slug.clone(),
                label: format!("{} - {}", entry.artist, entry.track),
                genre: entry.genre.clone(),
                parsed: parse_lrc(&raw),
            });
        }
    }
    out
}

fn print_corpus_overview(suite: &SegmenterSuite, songs: &[LoadedSong]) {
    println!("## 1. Corpus & Engine Comparison Across 10 Real Thai Songs");
    let total_lines: usize = songs.iter().map(|s| s.parsed.lines.len()).sum();
    let thai_lines: usize = songs
        .iter()
        .flat_map(|s| &s.parsed.lines)
        .filter(|l| contains_thai(&l.text))
        .count();
    let mixed_lines: usize = songs
        .iter()
        .flat_map(|s| &s.parsed.lines)
        .filter(|l| contains_thai(&l.text) && contains_latin(&l.text))
        .count();
    println!(
        "Loaded {} songs | {} non-empty lines ({} with Thai, {} mixed Thai+English)\n",
        songs.len(),
        total_lines,
        thai_lines,
        mixed_lines
    );

    let cfg = PostProcessConfig::default();

    println!(
        "{:<26} {:>7} {:>8} {:>9} {:>9} {:>8} {:>8} {:>8} {:>8}",
        "Engine",
        "RawSegs",
        "WordTok",
        "PostTok",
        "AvgTok/Ln",
        "Raw1Ch",
        "Post1Ch",
        "GraphErr",
        "BadWFlag"
    );
    println!("{}", "-".repeat(103));

    for engine in suite.available_engines() {
        let mut raw_segs = 0usize;
        let mut word_toks = 0usize;
        let mut post_toks = 0usize;
        let mut single_char_thai_raw = 0usize;
        let mut single_char_thai_post = 0usize;
        let mut grapheme_errs = 0usize;
        let mut bad_word_flag = 0usize;

        for song in songs {
            for line in &song.parsed.lines {
                let raw = suite.segment(engine, &line.text);
                grapheme_errs += find_grapheme_splits(&line.text, &raw).len();
                raw_segs += raw.len();
                for s in &raw {
                    if s.is_word_like {
                        word_toks += 1;
                        if !s.icu_reported_word_like {
                            bad_word_flag += 1;
                        }
                        if s.text.chars().count() == 1
                            && s.text.chars().next().is_some_and(is_thai_consonant)
                        {
                            single_char_thai_raw += 1;
                        }
                    }
                }
                let (toks, _stats) = postprocess_for_karaoke(&line.text, &raw, &cfg);
                post_toks += toks.len();
                for t in &toks {
                    if t.word.chars().count() == 1
                        && t.word.chars().next().is_some_and(is_thai_consonant)
                    {
                        single_char_thai_post += 1;
                    }
                }
            }
        }

        println!(
            "{:<26} {:>7} {:>8} {:>9} {:>9.2} {:>8} {:>8} {:>8} {:>8}",
            engine.display_name(),
            raw_segs,
            word_toks,
            post_toks,
            post_toks as f64 / total_lines.max(1) as f64,
            single_char_thai_raw,
            single_char_thai_post,
            grapheme_errs,
            bad_word_flag
        );
    }

    // Pairwise exact-line agreement between engines
    println!("\nPairwise line-level exact boundary agreement (word-like tokens):");
    let engines = suite.available_engines();
    for i in 0..engines.len() {
        for j in (i + 1)..engines.len() {
            let mut same = 0usize;
            for song in songs {
                for line in &song.parsed.lines {
                    let a: Vec<String> = suite
                        .segment(engines[i], &line.text)
                        .into_iter()
                        .filter(|s| s.is_word_like)
                        .map(|s| s.text)
                        .collect();
                    let b: Vec<String> = suite
                        .segment(engines[j], &line.text)
                        .into_iter()
                        .filter(|s| s.is_word_like)
                        .map(|s| s.text)
                        .collect();
                    if a == b {
                        same += 1;
                    }
                }
            }
            println!(
                "  {} vs {}: {}/{} ({:.1}%)",
                engines[i].slug(),
                engines[j].slug(),
                same,
                total_lines,
                100.0 * same as f64 / total_lines.max(1) as f64
            );
        }
    }

    // Per-song breakdown using ICU4X LSTM
    println!("\nPer-song breakdown (ICU4X LSTM + v1 post-process):");
    println!(
        "{:<32} {:<18} {:>5} {:>7} {:>8} {:>8} {:>8}",
        "Song", "Genre", "Lines", "PostTok", "Tok/Ln", "MedDurMs", "MedMs/Tk"
    );
    println!("{}", "-".repeat(94));
    for song in songs {
        let mut tok_total = 0usize;
        let mut durs = Vec::new();
        let mut ms_per_tok = Vec::new();
        for line in &song.parsed.lines {
            let raw = suite.segment(EngineKind::Icu4xLstm, &line.text);
            let (toks, _) = postprocess_for_karaoke(&line.text, &raw, &cfg);
            tok_total += toks.len();
            if let Some(d) = line.raw_duration_ms {
                durs.push(d);
                if !toks.is_empty() {
                    ms_per_tok.push(d / toks.len() as u64);
                }
            }
        }
        durs.sort_unstable();
        ms_per_tok.sort_unstable();
        let med_dur = durs.get(durs.len() / 2).copied().unwrap_or(0);
        let med_mpt = ms_per_tok.get(ms_per_tok.len() / 2).copied().unwrap_or(0);
        println!(
            "{:<32} {:<18} {:>5} {:>7} {:>8.2} {:>8} {:>8}",
            truncate_chars(&song.slug, 32),
            song.genre,
            song.parsed.lines.len(),
            tok_total,
            tok_total as f64 / song.parsed.lines.len().max(1) as f64,
            med_dur,
            med_mpt
        );
    }
    println!();
}

fn print_edge_case_comparison(suite: &SegmenterSuite, edge_song: &LoadedSong) {
    println!("## 2. Targeted Edge-Case Stress Test (Names, English Mix, Repeated Syllables, Slang, Punctuation)");
    let cfg = PostProcessConfig::default();

    for line in &edge_song.parsed.lines {
        println!("\nLine #{:02}: {}", line.index + 1, line.text);
        for engine in suite.available_engines() {
            let raw = suite.segment(engine, &line.text);
            let raw_words: Vec<&str> = raw
                .iter()
                .filter(|s| s.is_word_like || s.text == "ๆ")
                .map(|s| s.text.as_str())
                .collect();
            let (post, _) = postprocess_for_karaoke(&line.text, &raw, &cfg);
            let post_words: Vec<&str> = post.iter().map(|t| t.word.as_str()).collect();
            println!(
                "  {:<12} raw ({:2}): {}",
                engine.slug(),
                raw_words.len(),
                raw_words.join(" | ")
            );
            if engine == EngineKind::Icu4xLstm {
                println!(
                    "  {:<12} v1  ({:2}): {}",
                    "lstm+rules",
                    post_words.len(),
                    post_words.join(" | ")
                );
            }
        }
    }
    println!();
}

fn print_failure_audit(suite: &SegmenterSuite, songs: &[LoadedSong], edge_song: &LoadedSong) {
    println!("## 3. Quantitative Failure-Mode Audit Across All 10 Real Songs");

    let cfg = PostProcessConfig::default();

    for engine in suite.available_engines() {
        let mut single_thai_freq: HashMap<String, usize> = HashMap::new();
        let mut karan_shards: Vec<(String, String)> = Vec::new();
        let mut yamok_raw_isolated = 0usize;
        let mut stretched_fixes = 0usize;
        let mut leading_vowel_fixes = 0usize;
        let mut mixed_no_space_examples: Vec<(String, String)> = Vec::new();
        let mut punct_only_raw = 0usize;
        let mut ws_only_raw = 0usize;

        for song in songs {
            for line in &song.parsed.lines {
                let raw = suite.segment(engine, &line.text);
                for s in &raw {
                    if !s.is_word_like {
                        if s.text.chars().all(|c| c.is_whitespace()) {
                            ws_only_raw += 1;
                        } else {
                            punct_only_raw += 1;
                        }
                    }
                    if s.text.chars().all(|c| c == 'ๆ') {
                        yamok_raw_isolated += 1;
                    }
                    if s.is_word_like
                        && s.text.chars().count() == 1
                        && s.text.chars().next().is_some_and(is_thai_consonant)
                    {
                        *single_thai_freq.entry(s.text.clone()).or_insert(0) += 1;
                    }
                    if s.text.contains('\u{0E4C}') && s.text.chars().count() <= 2 {
                        karan_shards.push((song.slug.clone(), format!("{}  <--  {}", s.text, line.text)));
                    }
                }
                let (_, stats) = postprocess_for_karaoke(&line.text, &raw, &cfg);
                stretched_fixes += stats.merged_stretched;
                leading_vowel_fixes += stats.merged_leading_vowel;

                // Detect Thai adjacent to ASCII letter with no space in raw text
                let chars: Vec<char> = line.text.chars().collect();
                let adjacent_script = chars.windows(2).any(|w| {
                    (contains_thai(&w[0].to_string()) && w[1].is_ascii_alphabetic())
                        || (w[0].is_ascii_alphabetic() && contains_thai(&w[1].to_string()))
                });
                if adjacent_script && mixed_no_space_examples.len() < 8 {
                    let seg_str = raw
                        .iter()
                        .filter(|s| s.is_word_like)
                        .map(|s| s.text.as_str())
                        .collect::<Vec<_>>()
                        .join(" | ");
                    mixed_no_space_examples.push((song.slug.clone(), seg_str));
                }
            }
        }

        let mut top_singles: Vec<(String, usize)> = single_thai_freq.into_iter().collect();
        top_singles.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));

        println!("\n### Engine: {}", engine.display_name());
        println!(
            "  Non-word raw segments emitted: {} whitespace, {} punctuation (must attach for karaoke)",
            ws_only_raw, punct_only_raw
        );
        println!(
            "  Isolated `ๆ` segments: {} | Dangling karan (`์`) shards: {} | Stretched-char merges: {} | Stranded leading-vowel merges: {}",
            yamok_raw_isolated,
            karan_shards.len(),
            stretched_fixes,
            leading_vowel_fixes
        );
        println!(
            "  Single-consonant Thai raw tokens ({} total): {:?}",
            top_singles.iter().map(|(_, c)| *c).sum::<usize>(),
            top_singles.iter().take(15).collect::<Vec<_>>()
        );
        if !karan_shards.is_empty() {
            println!("  Karan shard samples (up to 6):");
            for (slug, ex) in karan_shards.iter().take(6) {
                println!("    [{}] {}", slug, ex);
            }
        }
        if !mixed_no_space_examples.is_empty() {
            println!("  Unspaced Thai+Latin transitions in real songs:");
            for (slug, ex) in &mixed_no_space_examples {
                println!("    [{}] {}", slug, ex);
            }
        }
    }

    // Show concrete real-song samples where LSTM and Dict disagree most strongly
    println!("\n### Real-Song Disagreement Samples (LSTM vs ICU4X-Dict vs ICU4C-Dict)");
    print_engine_disagreements(suite, songs, 25);

    // Also inspect single-consonant occurrences on edge_cases for reference
    let _ = edge_song;
    println!();
}

fn print_engine_disagreements(suite: &SegmenterSuite, songs: &[LoadedSong], limit: usize) {
    let mut shown = 0usize;
    for song in songs {
        for line in &song.parsed.lines {
            if !contains_thai(&line.text) {
                continue;
            }
            let lstm: Vec<String> = suite
                .segment(EngineKind::Icu4xLstm, &line.text)
                .into_iter()
                .filter(|s| s.is_word_like || s.text == "ๆ")
                .map(|s| s.text)
                .collect();
            let dict: Vec<String> = suite
                .segment(EngineKind::Icu4xDictionary, &line.text)
                .into_iter()
                .filter(|s| s.is_word_like || s.text == "ๆ")
                .map(|s| s.text)
                .collect();
            let icu4c: Vec<String> = if suite.has_icu4c() {
                suite
                    .segment(EngineKind::Icu4cDictionary, &line.text)
                    .into_iter()
                    .filter(|s| s.is_word_like || s.text == "ๆ")
                    .map(|s| s.text)
                    .collect()
            } else {
                Vec::new()
            };

            if lstm != dict || (!icu4c.is_empty() && dict != icu4c) {
                println!("  [{}] {}", song.slug, line.text);
                println!("    icu4x-lstm ({:2}): {}", lstm.len(), lstm.join(" | "));
                println!("    icu4x-dict ({:2}): {}", dict.len(), dict.join(" | "));
                if !icu4c.is_empty() && icu4c != dict {
                    println!("    icu4c-dict ({:2}): {}", icu4c.len(), icu4c.join(" | "));
                }
                shown += 1;
                if shown >= limit {
                    return;
                }
            }
        }
    }
}

fn print_timing_analysis(suite: &SegmenterSuite, songs: &[LoadedSong]) {
    println!("## 4. Karaoke Fill Timing Analysis: Even Split vs Phonetic-Weighted vs Gap-Capped");
    let cfg = PostProcessConfig::default();

    let mut even_tok_durs = Vec::new();
    let mut weighted_tok_durs = Vec::new();
    let mut capped_weighted_tok_durs = Vec::new();
    let mut max_shifts = Vec::new();
    let mut weight_ratios = Vec::new();
    let mut gap_distorted_lines = 0usize;
    let mut total_timed_lines = 0usize;
    let mut slow_crawl_lines: Vec<(String, u64, usize, u64, String)> = Vec::new();
    let mut fast_flash_lines = 0usize;

    for song in songs {
        for line in &song.parsed.lines {
            let Some(raw_dur) = line.raw_duration_ms else {
                continue;
            };
            if raw_dur == 0 {
                continue;
            }
            let raw = suite.segment(EngineKind::Icu4xLstm, &line.text);
            let (toks, _) = postprocess_for_karaoke(&line.text, &raw, &cfg);
            if toks.is_empty() {
                continue;
            }
            total_timed_lines += 1;

            let even = schedule_line(
                line.start_ms,
                raw_dur,
                line.has_explicit_end,
                &toks,
                TimingStrategy::EvenRaw,
            );
            let weighted = schedule_line(
                line.start_ms,
                raw_dur,
                line.has_explicit_end,
                &toks,
                TimingStrategy::WeightedRaw,
            );
            let capped_w = schedule_line(
                line.start_ms,
                raw_dur,
                line.has_explicit_end,
                &toks,
                TimingStrategy::WeightedGapCapped,
            );

            for t in &even {
                even_tok_durs.push(t.duration_ms);
            }
            for t in &weighted {
                weighted_tok_durs.push(t.duration_ms);
            }
            for t in &capped_w {
                capped_weighted_tok_durs.push(t.duration_ms);
            }

            let shift = max_boundary_shift_ms(&even, &weighted);
            max_shifts.push(shift);

            let ws: Vec<f64> = toks.iter().map(phonetic_weight).collect();
            let min_w = ws.iter().copied().fold(f64::INFINITY, f64::min);
            let max_w = ws.iter().copied().fold(0.0f64, f64::max);
            if min_w > 0.0 {
                weight_ratios.push(max_w / min_w);
            }

            let capped_dur = compute_active_duration_ms(raw_dur, line.has_explicit_end, &toks);
            if capped_dur < raw_dur {
                gap_distorted_lines += 1;
                if raw_dur.saturating_sub(capped_dur) >= 2000 {
                    slow_crawl_lines.push((
                        song.slug.clone(),
                        raw_dur,
                        toks.len(),
                        capped_dur,
                        line.text.clone(),
                    ));
                }
            }
            if raw_dur / toks.len() as u64 <= 120 {
                fast_flash_lines += 1;
            }
        }
    }

    println!(
        "Analyzed {} timed lines across 10 real songs:\n",
        total_timed_lines
    );
    print_percentiles("EvenRaw token duration (ms)", &mut even_tok_durs);
    print_percentiles("WeightedRaw token duration (ms)", &mut weighted_tok_durs);
    print_percentiles("WeightedGapCapped token dur (ms)", &mut capped_weighted_tok_durs);
    print_percentiles("Max Even-vs-Weighted shift (ms)", &mut max_shifts);

    weight_ratios.sort_by(|a, b| a.total_cmp(b));
    let med_ratio = weight_ratios.get(weight_ratios.len() / 2).copied().unwrap_or(1.0);
    let p90_ratio = weight_ratios
        .get((weight_ratios.len() * 9) / 10)
        .copied()
        .unwrap_or(1.0);
    println!(
        "  Within-line longest/shortest phonetic-weight ratio: p50={:.2}x, p90={:.2}x",
        med_ratio, p90_ratio
    );
    println!(
        "  Lines distorted by unclosed instrumental gaps (raw > active ceiling): {}/{} ({:.1}%)",
        gap_distorted_lines,
        total_timed_lines,
        100.0 * gap_distorted_lines as f64 / total_timed_lines.max(1) as f64
    );
    println!(
        "  Very fast lines (<=120 ms/word even split, mostly rapid rap): {}/{} ({:.1}%)",
        fast_flash_lines,
        total_timed_lines,
        100.0 * fast_flash_lines as f64 / total_timed_lines.max(1) as f64
    );

    slow_crawl_lines.sort_by(|a, b| (b.1 - b.3).cmp(&(a.1 - a.3)));
    println!("\n  Worst unclosed instrumental-gap lines (where naive EvenRaw crawls):");
    for (slug, raw_d, n_tok, cap_d, text) in slow_crawl_lines.iter().take(8) {
        println!(
            "    [{}] raw={:.1}s ({} toks => {:.0}ms/tok) -> capped={:.1}s ({:.0}ms/tok) | {}",
            slug,
            *raw_d as f64 / 1000.0,
            n_tok,
            *raw_d as f64 / *n_tok as f64,
            *cap_d as f64 / 1000.0,
            *cap_d as f64 / *n_tok as f64,
            text
        );
    }
    println!();
}

fn print_karaoke_timeline_samples(
    suite: &SegmenterSuite,
    songs: &[LoadedSong],
    edge_song: &LoadedSong,
) {
    println!("## 5. Side-by-Side Karaoke Fill Timeline Simulation (Even vs Weighted vs Gap-Capped)");
    let cfg = PostProcessConfig::default();

    // Pick 3 illustrative lines from edge_cases (unequal word lengths, instrumental gap, mixed Thai+EN)
    let indices = [13usize, 14, 4];
    for &idx in &indices {
        if let Some(line) = edge_song.parsed.lines.get(idx) {
            let dur = line.raw_duration_ms.unwrap_or(4000);
            let raw = suite.segment(EngineKind::Icu4xLstm, &line.text);
            let (toks, _) = postprocess_for_karaoke(&line.text, &raw, &cfg);
            let even = schedule_line(line.start_ms, dur, line.has_explicit_end, &toks, TimingStrategy::EvenRaw);
            let w_cap = schedule_line(
                line.start_ms,
                dur,
                line.has_explicit_end,
                &toks,
                TimingStrategy::WeightedGapCapped,
            );
            println!(
                "\nSample: \"{}\" (raw_dur={:.2}s, {} tokens)",
                line.text,
                dur as f64 / 1000.0,
                toks.len()
            );
            println!(
                "  {:<20} {:>14} {:>14} {:>10}",
                "Token", "EvenRaw (ms)", "W+Cap (ms)", "Weight"
            );
            for (e, w) in even.iter().zip(w_cap.iter()) {
                println!(
                    "  {:<20} {:>6}..{:<6} {:>6}..{:<6} {:>9.2}",
                    truncate_chars(&e.word, 20),
                    e.start_ms - line.start_ms,
                    e.end_ms - line.start_ms,
                    w.start_ms - line.start_ms,
                    w.end_ms - line.start_ms,
                    w.weight
                );
            }
        }
    }

    // Also inspect one real-song rapid rap line and one ballad line (token count + schedule summary)
    let mut shown_genres = BTreeMap::new();
    for song in songs {
        if shown_genres.contains_key(&song.genre) {
            continue;
        }
        if matches!(song.genre.as_str(), "fast-rap-slang-en" | "pop-ballad") {
            if let Some(line) = song.parsed.lines.iter().find(|l| {
                l.raw_duration_ms.is_some_and(|d| d >= 1200) && contains_thai(&l.text)
            }) {
                let dur = line.raw_duration_ms.unwrap();
                let raw = suite.segment(EngineKind::Icu4xLstm, &line.text);
                let (toks, _) = postprocess_for_karaoke(&line.text, &raw, &cfg);
                let even = schedule_line(line.start_ms, dur, line.has_explicit_end, &toks, TimingStrategy::EvenRaw);
                let w_cap = schedule_line(
                    line.start_ms,
                    dur,
                    line.has_explicit_end,
                    &toks,
                    TimingStrategy::WeightedGapCapped,
                );
                println!(
                    "\nReal-song sample [{}]: \"{}\" (raw_dur={:.2}s, {} tokens)",
                    song.slug,
                    line.text,
                    dur as f64 / 1000.0,
                    toks.len()
                );
                for (e, w) in even.iter().zip(w_cap.iter()) {
                    println!(
                        "  {:<20} even={:>4}ms  w+cap={:>4}ms (start delta={:+}ms)",
                        truncate_chars(&e.word, 20),
                        e.duration_ms,
                        w.duration_ms,
                        w.start_ms as i64 - e.start_ms as i64
                    );
                }
                shown_genres.insert(song.genre.clone(), true);
            }
        }
    }
    println!();
}

fn run_benchmark(suite: &SegmenterSuite, songs: &[LoadedSong]) {
    println!("## 6. Runtime Performance Benchmark (10-song full corpus = 638 lines)");
    let all_lines: Vec<&str> = songs
        .iter()
        .flat_map(|s| &s.parsed.lines)
        .map(|l| l.text.as_str())
        .collect();
    if all_lines.is_empty() {
        return;
    }
    let cfg = PostProcessConfig::default();
    let iters = 50usize;

    for engine in suite.available_engines() {
        // Warmup
        for &l in &all_lines {
            let _ = suite.segment(engine, l);
        }
        let t0 = Instant::now();
        let mut checksum = 0usize;
        for _ in 0..iters {
            for &l in &all_lines {
                let raw = suite.segment(engine, l);
                let (toks, _) = postprocess_for_karaoke(l, &raw, &cfg);
                checksum += toks.len();
            }
        }
        let elapsed = t0.elapsed();
        let total_lines_run = iters * all_lines.len();
        let us_per_line = elapsed.as_secs_f64() * 1e6 / total_lines_run as f64;
        let ms_per_song = us_per_line * (all_lines.len() as f64 / songs.len() as f64) / 1000.0;
        println!(
            "  {:<26}: {:>7.2} µs/line | {:>6.3} ms/song (~64 lines) | checksum={}",
            engine.display_name(),
            us_per_line,
            ms_per_song,
            checksum
        );
    }
}

fn print_deep_audit(suite: &SegmenterSuite, songs: &[LoadedSong]) {
    println!("## Deep Audit Across All 10 Real Thai Songs");

    // 1. Every single-consonant Thai token in ICU4X LSTM and ICU4C Dict
    for engine in [EngineKind::Icu4xLstm, EngineKind::Icu4cDictionary] {
        println!("\n### Single-consonant Thai raw tokens ({})", engine.display_name());
        for song in songs {
            for line in &song.parsed.lines {
                let raw = suite.segment(engine, &line.text);
                let has_single = raw.iter().any(|s| {
                    s.is_word_like
                        && s.text.chars().count() == 1
                        && s.text.chars().next().is_some_and(is_thai_consonant)
                });
                if has_single {
                    let words: Vec<&str> = raw
                        .iter()
                        .filter(|s| s.is_word_like || s.text == "ๆ")
                        .map(|s| s.text.as_str())
                        .collect();
                    println!("  [{}] {}", song.slug, words.join(" | "));
                }
            }
        }
    }

    // 2. Over-glued long Thai tokens (>= 10 chars) in ICU4X LSTM and ICU4C Dict
    for engine in [EngineKind::Icu4xLstm, EngineKind::Icu4cDictionary] {
        println!("\n### Long Thai tokens >= 10 chars ({})", engine.display_name());
        let mut count = 0usize;
        for song in songs {
            for line in &song.parsed.lines {
                let raw = suite.segment(engine, &line.text);
                for s in &raw {
                    if s.is_word_like && contains_thai(&s.text) && s.text.chars().count() >= 10 {
                        count += 1;
                        if count <= 25 {
                            println!("  [{}] len={:2} token={:?} | line: {}", song.slug, s.text.chars().count(), s.text, line.text);
                        }
                    }
                }
            }
        }
        println!("  Total long Thai tokens (>=10 chars): {}", count);
    }

    // 3. Mixed Thai+English lines across real songs (LSTM vs ICU4C)
    println!("\n### Real-Song Mixed Thai + English Lines (sample up to 20)");
    let mut shown = 0usize;
    for song in songs {
        for line in &song.parsed.lines {
            if contains_thai(&line.text) && contains_latin(&line.text) {
                let lstm: Vec<String> = suite
                    .segment(EngineKind::Icu4xLstm, &line.text)
                    .into_iter()
                    .filter(|s| s.is_word_like || s.text == "ๆ")
                    .map(|s| s.text)
                    .collect();
                let icu4c: Vec<String> = suite
                    .segment(EngineKind::Icu4cDictionary, &line.text)
                    .into_iter()
                    .filter(|s| s.is_word_like || s.text == "ๆ")
                    .map(|s| s.text)
                    .collect();
                println!("  [{}] {}", song.slug, line.text);
                println!("    lstm : {}", lstm.join(" | "));
                if icu4c != lstm {
                    println!("    icu4c: {}", icu4c.join(" | "));
                }
                shown += 1;
                if shown >= 20 {
                    break;
                }
            }
        }
        if shown >= 20 {
            break;
        }
    }

    // 4. Repeated syllables / vocalizations / mai yamok lines
    println!("\n### Real-Song Repeated Syllables / Vocalizations / Mai Yamok (sample up to 20)");
    let mut shown = 0usize;
    for song in songs {
        for line in &song.parsed.lines {
            let t = &line.text;
            let interesting = t.contains('ๆ')
                || t.contains("ฮู")
                || t.contains("ฮู้")
                || t.contains("โอ้")
                || t.contains("อา")
                || t.contains("ลา")
                || t.contains("เย้")
                || t.contains("เอ้")
                || t.contains("อ้า");
            if interesting {
                let lstm: Vec<String> = suite
                    .segment(EngineKind::Icu4xLstm, t)
                    .into_iter()
                    .filter(|s| s.is_word_like || s.text == "ๆ")
                    .map(|s| s.text)
                    .collect();
                let icu4c: Vec<String> = suite
                    .segment(EngineKind::Icu4cDictionary, t)
                    .into_iter()
                    .filter(|s| s.is_word_like || s.text == "ๆ")
                    .map(|s| s.text)
                    .collect();
                println!("  [{}] {}", song.slug, t);
                println!("    lstm : {}", lstm.join(" | "));
                if icu4c != lstm {
                    println!("    icu4c: {}", icu4c.join(" | "));
                }
                shown += 1;
                if shown >= 20 {
                    break;
                }
            }
        }
        if shown >= 20 {
            break;
        }
    }

    // 5. Isan / Luk Thung dialect sample (Song 09) and Hip-hop names/slang (Songs 06 & 07)
    for target_slug in [
        "09-monkaen-kham-wa-hak-kan",
        "06-youngohm-that-thong-sound",
        "07-milli-phak-kon",
    ] {
        if let Some(song) = songs.iter().find(|s| s.slug == target_slug) {
            println!("\n### Genre Sample: {} (first 18 unique lines)", song.slug);
            let mut seen = std::collections::HashSet::new();
            for line in &song.parsed.lines {
                if !seen.insert(line.text.clone()) {
                    continue;
                }
                let lstm: Vec<String> = suite
                    .segment(EngineKind::Icu4xLstm, &line.text)
                    .into_iter()
                    .filter(|s| s.is_word_like || s.text == "ๆ")
                    .map(|s| s.text)
                    .collect();
                let icu4c: Vec<String> = suite
                    .segment(EngineKind::Icu4cDictionary, &line.text)
                    .into_iter()
                    .filter(|s| s.is_word_like || s.text == "ๆ")
                    .map(|s| s.text)
                    .collect();
                println!("  {}", line.text);
                println!("    lstm : {}", lstm.join(" | "));
                if icu4c != lstm {
                    println!("    icu4c: {}", icu4c.join(" | "));
                }
                if seen.len() >= 18 {
                    break;
                }
            }
        }
    }
}

fn print_percentiles(label: &str, vals: &mut [u64]) {
    if vals.is_empty() {
        return;
    }
    vals.sort_unstable();
    let pct = |p: usize| vals[(vals.len() - 1) * p / 100];
    println!(
        "  {:<34}: min={:>4}  p10={:>4}  p50={:>4}  p90={:>4}  p95={:>4}  max={:>5}",
        label,
        vals[0],
        pct(10),
        pct(50),
        pct(90),
        pct(95),
        vals[vals.len() - 1]
    );
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    let mut out = String::new();
    for (i, c) in s.chars().enumerate() {
        if i >= max_chars {
            break;
        }
        out.push(c);
    }
    out
}
