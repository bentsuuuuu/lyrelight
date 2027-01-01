use std::sync::Mutex;
use std::time::Instant;

use crate::model::{
    LyricsDocument, PlaybackUpdate, ResyncReason, ResyncReport, SyncSnapshot, TimingKind,
};

const DEFAULT_SEEK_THRESHOLD_MS: f64 = 350.0;
const DEFAULT_DRIFT_DEADBAND_MS: f64 = 15.0;
const DEFAULT_DRIFT_BLEND_ALPHA: f64 = 0.35;

struct SyncState {
    document: Option<LyricsDocument>,
    initialized: bool,
    anchor_position_ms: f64,
    anchor_monotonic_ns: u64,
    is_playing: bool,
    playback_rate: f64,
    user_offset_ms: f64,
    seek_threshold_ms: f64,
    drift_deadband_ms: f64,
    drift_blend_alpha: f64,
}

impl SyncState {
    fn new() -> Self {
        Self {
            document: None,
            initialized: false,
            anchor_position_ms: 0.0,
            anchor_monotonic_ns: 0,
            is_playing: false,
            playback_rate: 1.0,
            user_offset_ms: 0.0,
            seek_threshold_ms: DEFAULT_SEEK_THRESHOLD_MS,
            drift_deadband_ms: DEFAULT_DRIFT_DEADBAND_MS,
            drift_blend_alpha: DEFAULT_DRIFT_BLEND_ALPHA,
        }
    }

    fn interpolated_raw_ms(&self, now_monotonic_ns: u64) -> f64 {
        if !self.initialized {
            return 0.0;
        }
        let raw = if self.is_playing {
            let delta_ns = now_monotonic_ns as i128 - self.anchor_monotonic_ns as i128;
            let delta_ms = (delta_ns as f64) / 1_000_000.0;
            self.anchor_position_ms + delta_ms * self.playback_rate
        } else {
            self.anchor_position_ms
        };
        let clamped = raw.max(0.0);
        if let Some(dur) = self.document.as_ref().and_then(|d| d.duration_ms) {
            clamped.min(dur as f64)
        } else {
            clamped
        }
    }
}

/// Monotonic-clock interpolation + O(log N) binary-search lyrics sync engine.
#[derive(uniffi::Object)]
pub struct SyncEngine {
    state: Mutex<SyncState>,
}

#[uniffi::export]
impl SyncEngine {
    #[uniffi::constructor]
    pub fn new() -> std::sync::Arc<Self> {
        std::sync::Arc::new(Self {
            state: Mutex::new(SyncState::new()),
        })
    }

    pub fn load_document(&self, document: LyricsDocument) {
        if let Ok(mut st) = self.state.lock() {
            st.document = Some(document);
        }
    }

    pub fn clear_document(&self) {
        if let Ok(mut st) = self.state.lock() {
            st.document = None;
        }
    }

    pub fn set_user_offset_ms(&self, offset_ms: f64) {
        if let Ok(mut st) = self.state.lock() {
            st.user_offset_ms = offset_ms;
        }
    }

    pub fn configure_resync(
        &self,
        seek_threshold_ms: f64,
        drift_deadband_ms: f64,
        drift_blend_alpha: f64,
    ) {
        if let Ok(mut st) = self.state.lock() {
            st.seek_threshold_ms = seek_threshold_ms.max(50.0);
            st.drift_deadband_ms = drift_deadband_ms.max(0.0);
            st.drift_blend_alpha = drift_blend_alpha.clamp(0.05, 1.0);
        }
    }

    /// Ingest a playback poll sample (e.g. every 500–1000 ms from ScriptingBridge).
    /// Handles initial lock, pause, resume, seeks (> seek_threshold_ms), and small drift blending.
    pub fn update_playback(&self, update: PlaybackUpdate) -> ResyncReport {
        let start = Instant::now();
        let mut st = self.state.lock().expect("SyncEngine mutex poisoned");

        let rate = if update.playback_rate > 0.05 && update.playback_rate.is_finite() {
            update.playback_rate
        } else {
            1.0
        };
        let reported_pos = update.position_ms.max(0.0);

        if !st.initialized {
            st.initialized = true;
            st.anchor_position_ms = reported_pos;
            st.anchor_monotonic_ns = update.observed_monotonic_ns;
            st.is_playing = update.is_playing;
            st.playback_rate = rate;
            return ResyncReport {
                reason: ResyncReason::Initial,
                drift_ms: 0.0,
                previous_position_ms: 0.0,
                new_position_ms: reported_pos,
                processing_us: start.elapsed().as_micros() as u64,
            };
        }

        let predicted_ms = st.interpolated_raw_ms(update.observed_monotonic_ns);
        let drift_ms = reported_pos - predicted_ms;
        let was_playing = st.is_playing;

        let reason = if was_playing && !update.is_playing {
            // Immediate freeze on pause (FR-PB-06).
            st.anchor_position_ms = reported_pos;
            st.anchor_monotonic_ns = update.observed_monotonic_ns;
            st.is_playing = false;
            st.playback_rate = rate;
            ResyncReason::Pause
        } else if !was_playing && update.is_playing {
            // Immediate re-anchor on resume (FR-PB-06).
            st.anchor_position_ms = reported_pos;
            st.anchor_monotonic_ns = update.observed_monotonic_ns;
            st.is_playing = true;
            st.playback_rate = rate;
            ResyncReason::Resume
        } else if drift_ms.abs() > st.seek_threshold_ms {
            // Hard snap on seek forward/backward (FR-PB-06).
            st.anchor_position_ms = reported_pos;
            st.anchor_monotonic_ns = update.observed_monotonic_ns;
            st.is_playing = update.is_playing;
            st.playback_rate = rate;
            ResyncReason::Seek
        } else if !update.is_playing {
            // Paused and position changed within threshold (e.g. player rounded).
            st.anchor_position_ms = reported_pos;
            st.anchor_monotonic_ns = update.observed_monotonic_ns;
            ResyncReason::None
        } else if drift_ms.abs() > st.drift_deadband_ms {
            // Smoothly fold persistent clock drift into anchor without jarring jumps.
            let corrected = predicted_ms + drift_ms * st.drift_blend_alpha;
            st.anchor_position_ms = corrected.max(0.0);
            st.anchor_monotonic_ns = update.observed_monotonic_ns;
            st.playback_rate = rate;
            ResyncReason::DriftCorrection
        } else {
            // Within deadband: keep monotonic clock undisturbed to avoid poll jitter.
            st.playback_rate = rate;
            ResyncReason::None
        };

        let new_pos = st.interpolated_raw_ms(update.observed_monotonic_ns);
        ResyncReport {
            reason,
            drift_ms,
            previous_position_ms: predicted_ms,
            new_position_ms: new_pos,
            processing_us: start.elapsed().as_micros() as u64,
        }
    }

    /// Interpolate current position at `now_monotonic_ns` and binary-search active line & word.
    pub fn query_at(&self, now_monotonic_ns: u64) -> SyncSnapshot {
        let start = Instant::now();
        let st = self.state.lock().expect("SyncEngine mutex poisoned");

        let raw_pos_ms = st.interpolated_raw_ms(now_monotonic_ns);
        let is_playing = st.is_playing;

        let Some(doc) = st.document.as_ref() else {
            return SyncSnapshot {
                position_ms: raw_pos_ms,
                is_playing,
                active_line_index: None,
                active_word_index: None,
                word_progress: 0.0,
                line_progress: 0.0,
                current_line_text: String::new(),
                next_line_text: String::new(),
                current_words: Vec::new(),
                timing_kind: TimingKind::Plain,
                query_us: start.elapsed().as_micros() as u64,
            };
        };

        // LRC convention: positive [offset:+ms] shifts lyrics earlier -> add to effective position.
        let effective_ms = (raw_pos_ms + doc.offset_ms as f64 + st.user_offset_ms).max(0.0);
        let pos_u64 = effective_ms.floor() as u64;

        // O(log L) binary search for the last line with start_ms <= effective_ms.
        let next_idx = doc.lines.partition_point(|line| line.start_ms <= pos_u64);
        if next_idx == 0 {
            let next_text = doc
                .lines
                .first()
                .map(|l| l.text.clone())
                .unwrap_or_default();
            return SyncSnapshot {
                position_ms: effective_ms,
                is_playing,
                active_line_index: None,
                active_word_index: None,
                word_progress: 0.0,
                line_progress: 0.0,
                current_line_text: String::new(),
                next_line_text: next_text,
                current_words: Vec::new(),
                timing_kind: doc.timing_kind,
                query_us: start.elapsed().as_micros() as u64,
            };
        }

        let line_idx = next_idx - 1;
        let line = &doc.lines[line_idx];
        let next_line_text = doc
            .lines
            .get(line_idx + 1)
            .map(|l| l.text.clone())
            .unwrap_or_default();

        // Check if we have passed the active line's end_ms (instrumental gap).
        if effective_ms >= line.end_ms as f64 {
            return SyncSnapshot {
                position_ms: effective_ms,
                is_playing,
                active_line_index: None,
                active_word_index: None,
                word_progress: 0.0,
                line_progress: 1.0,
                current_line_text: String::new(),
                next_line_text,
                current_words: Vec::new(),
                timing_kind: doc.timing_kind,
                query_us: start.elapsed().as_micros() as u64,
            };
        }

        let line_dur = (line.end_ms.saturating_sub(line.start_ms)).max(1) as f64;
        let line_progress = ((effective_ms - line.start_ms as f64) / line_dur).clamp(0.0, 1.0);

        // O(log W) binary search for active word within the active line.
        let (active_word_index, word_progress) = if line.words.is_empty() {
            (None, 0.0)
        } else {
            let w_next = line.words.partition_point(|w| w.start_ms <= pos_u64);
            if w_next == 0 {
                (Some(0), 0.0)
            } else {
                let w_idx = w_next - 1;
                let word = &line.words[w_idx];
                let w_dur = (word.end_ms.saturating_sub(word.start_ms)).max(1) as f64;
                let progress = ((effective_ms - word.start_ms as f64) / w_dur).clamp(0.0, 1.0);
                (Some(w_idx as u32), progress)
            }
        };

        SyncSnapshot {
            position_ms: effective_ms,
            is_playing,
            active_line_index: Some(line_idx as u32),
            active_word_index,
            word_progress,
            line_progress,
            current_line_text: line.text.clone(),
            next_line_text,
            current_words: line.words.clone(),
            timing_kind: doc.timing_kind,
            query_us: start.elapsed().as_micros() as u64,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::LyricsSource;
    use crate::parser::parse_lrc_or_elrc;

    fn sample_doc() -> LyricsDocument {
        let raw = "\
[00:01.00]<00:01.00>One <00:02.00>two <00:03.00>three<00:04.00>
[00:06.00]<00:06.00>Four <00:07.00>five<00:08.00>
";
        parse_lrc_or_elrc(raw, "Test", "Artist", Some(12_000), LyricsSource::LocalFolder).unwrap()
    }

    #[test]
    fn interpolates_monotonically_and_binary_searches_words() {
        let engine = SyncEngine::new();
        engine.load_document(sample_doc());

        let t0: u64 = 1_000_000_000;
        let r0 = engine.update_playback(PlaybackUpdate {
            position_ms: 1_000.0,
            is_playing: true,
            observed_monotonic_ns: t0,
            playback_rate: 1.0,
        });
        assert_eq!(r0.reason, ResyncReason::Initial);

        // 1500 ms later -> position = 2500 ms -> word 1 ("two "), 50% progress
        let snap = engine.query_at(t0 + 1_500_000_000);
        assert_eq!(snap.active_line_index, Some(0));
        assert_eq!(snap.active_word_index, Some(1));
        assert!((snap.word_progress - 0.5).abs() < 1e-6);

        // 3500 ms later -> position = 4500 ms -> instrumental gap between 4000 and 6000
        let gap = engine.query_at(t0 + 3_500_000_000);
        assert_eq!(gap.active_line_index, None);
    }

    #[test]
    fn resyncs_immediately_on_seek_pause_and_resume() {
        let engine = SyncEngine::new();
        engine.load_document(sample_doc());

        let t0: u64 = 10_000_000_000;
        engine.update_playback(PlaybackUpdate {
            position_ms: 1_000.0,
            is_playing: true,
            observed_monotonic_ns: t0,
            playback_rate: 1.0,
        });

        // Seek forward to 6500 ms at t0 + 500 ms (predicted 1500 ms -> drift +5000 ms)
        let seek = engine.update_playback(PlaybackUpdate {
            position_ms: 6_500.0,
            is_playing: true,
            observed_monotonic_ns: t0 + 500_000_000,
            playback_rate: 1.0,
        });
        assert_eq!(seek.reason, ResyncReason::Seek);
        let snap = engine.query_at(t0 + 500_000_000);
        assert_eq!(snap.active_line_index, Some(1));
        assert_eq!(snap.active_word_index, Some(0));
        assert!((snap.word_progress - 0.5).abs() < 1e-6);

        // Pause at 7000 ms
        let pause = engine.update_playback(PlaybackUpdate {
            position_ms: 7_000.0,
            is_playing: false,
            observed_monotonic_ns: t0 + 1_000_000_000,
            playback_rate: 1.0,
        });
        assert_eq!(pause.reason, ResyncReason::Pause);
        // 5 seconds later while paused -> position must remain frozen at 7000 ms
        let frozen = engine.query_at(t0 + 6_000_000_000);
        assert!((frozen.position_ms - 7_000.0).abs() < 1e-6);
        assert!(!frozen.is_playing);

        // Resume at t0 + 6_000 ms
        let resume = engine.update_playback(PlaybackUpdate {
            position_ms: 7_000.0,
            is_playing: true,
            observed_monotonic_ns: t0 + 6_000_000_000,
            playback_rate: 1.0,
        });
        assert_eq!(resume.reason, ResyncReason::Resume);
        // 500 ms after resume -> 7500 ms -> word 1 ("five") 50%
        let after = engine.query_at(t0 + 6_500_000_000);
        assert_eq!(after.active_word_index, Some(1));
        assert!((after.word_progress - 0.5).abs() < 1e-6);
    }
}
