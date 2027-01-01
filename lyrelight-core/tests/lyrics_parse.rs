use lyrelight_core::lyrics::{parse_lyrics, TimingKind};
use std::fs;
use std::path::PathBuf;

fn fixture_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/lyrics")
}

fn read_fixture(name: &str) -> String {
    fs::read_to_string(fixture_dir().join(name)).unwrap_or_else(|err| panic!("{name}: {err}"))
}

#[test]
fn parser_covers_at_least_thirty_fixture_files() {
    let mut names: Vec<_> = fs::read_dir(fixture_dir())
        .expect("fixture dir")
        .map(|entry| {
            entry
                .expect("entry")
                .file_name()
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    names.sort();
    assert!(
        names.len() >= 30,
        "FR-LY-07 needs ≥ 30 fixture files, found {}",
        names.len()
    );
    for name in names {
        let body = read_fixture(&name);
        let document = parse_lyrics(&body).unwrap_or_else(|err| panic!("{name}: {err}"));
        assert!(
            document
                .lines
                .iter()
                .any(|line| !line.text.trim().is_empty()),
            "{name} produced no sung lines"
        );
    }
}

#[test]
fn lrc_basic_reads_line_times() {
    let document = parse_lyrics(&read_fixture("01-lrc-basic.lrc")).unwrap();
    assert_eq!(document.timing, TimingKind::Line);
    assert_eq!(document.lines[0].text, "Look at the stars");
    assert_eq!(document.lines[0].start_ms, 12_000);
}

#[test]
fn lrc_multi_timestamp_duplicates_the_line() {
    let document = parse_lyrics(&read_fixture("02-lrc-multi-timestamp.lrc")).unwrap();
    let repeats: Vec<_> = document
        .lines
        .iter()
        .filter(|line| line.text == "Repeat line")
        .collect();
    assert_eq!(repeats.len(), 2);
    assert_eq!(repeats[0].start_ms, 10_000);
    assert_eq!(repeats[1].start_ms, 40_000);
}

#[test]
fn lrc_offset_shifts_timestamps() {
    let document = parse_lyrics(&read_fixture("03-lrc-offset.lrc")).unwrap();
    assert_eq!(document.lines[0].start_ms, 10_500);
}

#[test]
fn enhanced_lrc_reads_word_times() {
    let document = parse_lyrics(&read_fixture("13-elrc-angle-words.lrc")).unwrap();
    assert_eq!(document.timing, TimingKind::Word);
    assert_eq!(document.lines[0].words.len(), 4);
    assert_eq!(document.lines[0].words[0].text.trim(), "Look");
    assert_eq!(document.lines[0].words[0].start_ms, 10_000);
    assert_eq!(document.lines[0].words[1].start_ms, 10_400);
}

#[test]
fn ttml_background_vocal_is_kept() {
    let document = parse_lyrics(&read_fixture("23-ttml-background.ttml")).unwrap();
    assert!(document
        .lines
        .iter()
        .any(|line| line.background && line.text.contains("echo")));
    assert!(document
        .lines
        .iter()
        .any(|line| !line.background && line.text.contains("Lead")));
}

#[test]
fn ttml_duet_keeps_agent_names() {
    let document = parse_lyrics(&read_fixture("24-ttml-duet.ttml")).unwrap();
    assert_eq!(document.lines[0].agent.as_deref(), Some("Alex"));
    assert_eq!(document.lines[1].agent.as_deref(), Some("Sam"));
}

#[test]
fn lyricsfile_word_sync_reads_native_times() {
    let document = parse_lyrics(&read_fixture("31-lyricsfile-words.yaml")).unwrap();
    assert_eq!(document.timing, TimingKind::Word);
    assert_eq!(document.lines[0].words.len(), 4);
    assert_eq!(document.lines[0].words[0].start_ms, 33_370);
}

#[test]
fn lyricsfile_starts_a_new_line_when_words_omit_end_ms() {
    let document = parse_lyrics(&read_fixture("35-lyricsfile-multiline.yaml")).unwrap();
    assert_eq!(document.lines.len(), 2);
    assert_eq!(document.lines[0].text, "Look at the stars");
    assert_eq!(document.lines[0].words.len(), 4);
    assert_eq!(document.lines[1].text, "Look how they shine");
    assert_eq!(document.lines[1].words.len(), 2);
    assert_eq!(document.lines[1].words[0].start_ms, 3_000);
}
