//! LRCLIB `/api/get` provider (FR-LY-02). Identifying User-Agent, Retry-After.
//! `/api/get` requires an exact album and can return a plain-only row, or a
//! nearby cut outside ±2 s. Search on the same host recovers a synced match.

use super::model::LyricsQuery;
use super::provider::{LyricsProvider, ProviderError, ProviderPayload};
use serde::Deserialize;
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub const LRCLIB_HOST: &str = "lrclib.net";
pub const LRCLIB_PROVIDER_ID: &str = "lrclib";
pub const PROVIDER_TIMEOUT: Duration = Duration::from_secs(3);

/// Identifying User-Agent required by LRCLIB.
pub fn lyrics_user_agent() -> String {
    format!(
        "Lyrelight/{} (https://github.com/bentsuuuuu/lyrelight)",
        env!("CARGO_PKG_VERSION")
    )
}

/// HTTP GET used by the LRCLIB client. Tests inject a fake.
pub trait HttpGet: Send + Sync {
    fn get(
        &self,
        url: &str,
        user_agent: &str,
        timeout: Duration,
    ) -> Result<HttpResponse, ProviderError>;
}

#[derive(Clone, Debug)]
pub struct HttpResponse {
    pub status: u16,
    pub retry_after_secs: Option<u64>,
    pub body: String,
}

/// Live HTTPS client. Host is only `lrclib.net`.
pub struct UreqHttp;

impl HttpGet for UreqHttp {
    fn get(
        &self,
        url: &str,
        user_agent: &str,
        timeout: Duration,
    ) -> Result<HttpResponse, ProviderError> {
        if !url.starts_with("https://lrclib.net/") {
            return Err(ProviderError::Unavailable(
                "lyrics fetch hosts are only the providers in use".to_string(),
            ));
        }
        let agent = ureq::AgentBuilder::new()
            .timeout(timeout)
            .redirects(0)
            .build();
        match agent.get(url).set("User-Agent", user_agent).call() {
            Ok(response) => {
                let status = response.status();
                let retry_after_secs = response.header("Retry-After").and_then(parse_retry_after);
                let body = response.into_string().unwrap_or_default();
                Ok(HttpResponse {
                    status,
                    retry_after_secs,
                    body,
                })
            }
            Err(ureq::Error::Status(status, response)) => {
                let retry_after_secs = response.header("Retry-After").and_then(parse_retry_after);
                let body = response.into_string().unwrap_or_default();
                Ok(HttpResponse {
                    status,
                    retry_after_secs,
                    body,
                })
            }
            Err(ureq::Error::Transport(err)) => {
                let message = err.to_string();
                if message.to_lowercase().contains("timed out")
                    || message.to_lowercase().contains("timeout")
                {
                    Err(ProviderError::Timeout)
                } else {
                    Err(ProviderError::Unavailable(message))
                }
            }
        }
    }
}

/// Shared Retry-After gate so a 429 is honoured across fetches.
#[derive(Debug, Default)]
pub struct RetryAfterClock {
    until: Mutex<Option<Instant>>,
}

impl RetryAfterClock {
    pub fn new() -> Self {
        Self {
            until: Mutex::new(None),
        }
    }

    pub fn blocked(&self) -> bool {
        self.until
            .lock()
            .ok()
            .and_then(|guard| *guard)
            .map(|until| Instant::now() < until)
            .unwrap_or(false)
    }

    pub fn honour(&self, retry_after_secs: u64) {
        if let Ok(mut guard) = self.until.lock() {
            *guard = Some(Instant::now() + Duration::from_secs(retry_after_secs.max(1)));
        }
    }
}

/// LRCLIB client.
pub struct LrclibProvider<H: HttpGet = UreqHttp> {
    http: H,
    retry: RetryAfterClock,
}

impl LrclibProvider<UreqHttp> {
    pub fn new() -> Self {
        Self {
            http: UreqHttp,
            retry: RetryAfterClock::new(),
        }
    }
}

impl<H: HttpGet> LrclibProvider<H> {
    pub fn with_http(http: H) -> Self {
        Self {
            http,
            retry: RetryAfterClock::new(),
        }
    }

    pub fn retry_clock(&self) -> &RetryAfterClock {
        &self.retry
    }
}

impl Default for LrclibProvider<UreqHttp> {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Debug, Deserialize)]
struct LrclibRecord {
    #[serde(rename = "trackName")]
    track_name: Option<String>,
    #[serde(rename = "artistName")]
    artist_name: Option<String>,
    #[serde(rename = "albumName")]
    album_name: Option<String>,
    duration: Option<f64>,
    instrumental: Option<bool>,
    #[serde(rename = "hasWordSync")]
    has_word_sync: Option<bool>,
    #[serde(rename = "syncedLyrics")]
    synced_lyrics: Option<String>,
    lyricsfile: Option<String>,
}

impl<H: HttpGet> LrclibProvider<H> {
    fn request(
        &self,
        url: &str,
        deadline: std::time::Instant,
    ) -> Result<HttpResponse, ProviderError> {
        let timeout = deadline
            .checked_duration_since(std::time::Instant::now())
            .filter(|left| !left.is_zero())
            .ok_or(ProviderError::Timeout)?;
        let response = self.http.get(url, &lyrics_user_agent(), timeout)?;
        if response.status == 429 || response.status == 503 {
            if let Some(secs) = response.retry_after_secs {
                self.retry.honour(secs);
            }
            return Err(ProviderError::Unavailable(format!(
                "LRCLIB HTTP {}",
                response.status
            )));
        }
        Ok(response)
    }

    fn search_synced(
        &self,
        query: &LyricsQuery,
        deadline: std::time::Instant,
    ) -> Result<ProviderPayload, ProviderError> {
        let response = self.request(&lrclib_search_url(query), deadline)?;
        if response.status == 404 {
            return Err(ProviderError::NotFound);
        }
        if response.status != 200 {
            return Err(ProviderError::Unavailable(format!(
                "LRCLIB HTTP {}",
                response.status
            )));
        }
        let records: Vec<LrclibRecord> = serde_json::from_str(&response.body)
            .map_err(|err| ProviderError::Unavailable(err.to_string()))?;
        let mut best: Option<(u8, f64, String)> = None;
        for record in records {
            if !names_match(query, &record) {
                continue;
            }
            let Some(body) = synced_body(&record, query) else {
                continue;
            };
            let album_rank = album_rank(query, record.album_name.as_deref());
            let delta = duration_delta(query, record.duration).unwrap_or(0.0);
            let better = match &best {
                None => true,
                Some((best_album, best_delta, _)) => {
                    album_rank < *best_album || (album_rank == *best_album && delta < *best_delta)
                }
            };
            if better {
                best = Some((album_rank, delta, body));
            }
        }
        let body = best
            .map(|(_, _, body)| body)
            .ok_or(ProviderError::NotFound)?;
        Ok(ProviderPayload {
            body,
            provider_id: LRCLIB_PROVIDER_ID.to_string(),
        })
    }
}

impl<H: HttpGet> LyricsProvider for LrclibProvider<H> {
    fn id(&self) -> &'static str {
        LRCLIB_PROVIDER_ID
    }

    fn display_name(&self) -> &'static str {
        "LRCLIB"
    }

    fn fetch(
        &self,
        query: &LyricsQuery,
        timeout: Duration,
    ) -> Result<ProviderPayload, ProviderError> {
        if self.retry.blocked() {
            return Err(ProviderError::Unavailable(
                "LRCLIB Retry-After is still in effect".to_string(),
            ));
        }
        let deadline = std::time::Instant::now() + timeout;
        let response = self.request(&lrclib_get_url(query), deadline)?;
        if response.status == 200 {
            let record: LrclibRecord = serde_json::from_str(&response.body)
                .map_err(|err| ProviderError::Unavailable(err.to_string()))?;
            if record.instrumental.unwrap_or(false) {
                return Err(ProviderError::NotFound);
            }
            if let Some(body) = synced_body(&record, query) {
                return Ok(ProviderPayload {
                    body,
                    provider_id: LRCLIB_PROVIDER_ID.to_string(),
                });
            }
        } else if response.status != 404 {
            return Err(ProviderError::Unavailable(format!(
                "LRCLIB HTTP {}",
                response.status
            )));
        }
        self.search_synced(query, deadline)
    }
}

pub fn lrclib_get_url(query: &LyricsQuery) -> String {
    let mut url = format!(
        "https://lrclib.net/api/get?track_name={}&artist_name={}",
        urlencoding(&query.title),
        urlencoding(&query.artist)
    );
    if let Some(album) = query.album.as_deref().filter(|album| !album.is_empty()) {
        url.push_str("&album_name=");
        url.push_str(&urlencoding(album));
    }
    if let Some(duration_ms) = query.duration_ms {
        let seconds = ((duration_ms as f64) / 1000.0).round() as u64;
        if (1..=3600).contains(&seconds) {
            url.push_str(&format!("&duration={seconds}"));
        }
    }
    url
}

/// Title and artist search. Album is applied after the ±2 s filter so a
/// Spotify album string that LRCLIB stores under another release name still hits.
pub fn lrclib_search_url(query: &LyricsQuery) -> String {
    format!(
        "https://lrclib.net/api/search?track_name={}&artist_name={}",
        urlencoding(&query.title),
        urlencoding(&query.artist)
    )
}

fn synced_body(record: &LrclibRecord, query: &LyricsQuery) -> Option<String> {
    if record.instrumental.unwrap_or(false) {
        return None;
    }
    if duration_delta(query, record.duration).is_some_and(|delta| delta > 2.0) {
        return None;
    }
    let synced = record
        .synced_lyrics
        .as_deref()
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_string);
    let lyricsfile = record
        .lyricsfile
        .as_deref()
        .map(str::trim)
        .filter(|text| lyricsfile_has_timing(text))
        .map(str::to_string);
    if record.has_word_sync.unwrap_or(false) {
        lyricsfile.or(synced)
    } else {
        synced.or(lyricsfile)
    }
}

fn lyricsfile_has_timing(text: &str) -> bool {
    text.contains("start_ms:")
}

fn duration_delta(query: &LyricsQuery, got: Option<f64>) -> Option<f64> {
    match (query.duration_ms, got) {
        (Some(requested), Some(got)) => Some((got - (requested as f64 / 1000.0)).abs()),
        _ => None,
    }
}

fn names_match(query: &LyricsQuery, record: &LrclibRecord) -> bool {
    let title_ok = record
        .track_name
        .as_deref()
        .map(|name| name.trim() == query.title.trim())
        .unwrap_or(true);
    let artist_ok = record
        .artist_name
        .as_deref()
        .map(|name| name.trim() == query.artist.trim())
        .unwrap_or(true);
    title_ok && artist_ok
}

fn album_rank(query: &LyricsQuery, album: Option<&str>) -> u8 {
    let Some(wanted) = query
        .album
        .as_deref()
        .map(str::trim)
        .filter(|album| !album.is_empty())
    else {
        return 1;
    };
    let Some(got) = album.map(str::trim).filter(|album| !album.is_empty()) else {
        return 2;
    };
    if got.eq_ignore_ascii_case(wanted) {
        0
    } else if album_compatible(wanted, got) {
        1
    } else {
        2
    }
}

fn album_compatible(wanted: &str, got: &str) -> bool {
    let wanted = wanted.to_lowercase();
    let got = got.to_lowercase();
    got.starts_with(&wanted) || wanted.starts_with(&got)
}

/// Parse `Retry-After` as delay-seconds or an HTTP-date.
pub fn parse_retry_after(value: &str) -> Option<u64> {
    let value = value.trim();
    if let Ok(secs) = value.parse::<u64>() {
        return Some(secs);
    }
    remaining_secs_until_http_date(value)
}

fn remaining_secs_until_http_date(value: &str) -> Option<u64> {
    // IMF-fixdate: Sun, 06 Nov 1994 08:49:37 GMT
    let parts: Vec<&str> = value.split_whitespace().collect();
    if parts.len() != 6 || parts[5] != "GMT" {
        return None;
    }
    let day: u32 = parts[1].parse().ok()?;
    let month = match parts[2] {
        "Jan" => 1,
        "Feb" => 2,
        "Mar" => 3,
        "Apr" => 4,
        "May" => 5,
        "Jun" => 6,
        "Jul" => 7,
        "Aug" => 8,
        "Sep" => 9,
        "Oct" => 10,
        "Nov" => 11,
        "Dec" => 12,
        _ => return None,
    };
    let year: i32 = parts[3].parse().ok()?;
    let mut hms = parts[4].split(':');
    let hour: u32 = hms.next()?.parse().ok()?;
    let minute: u32 = hms.next()?.parse().ok()?;
    let second: u32 = hms.next()?.parse().ok()?;
    let target = unix_seconds(year, month, day, hour, minute, second)?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_secs();
    Some(target.saturating_sub(now))
}

fn unix_seconds(
    year: i32,
    month: u32,
    day: u32,
    hour: u32,
    minute: u32,
    second: u32,
) -> Option<u64> {
    if !(1..=12).contains(&month) || day == 0 || day > 31 || hour > 23 || minute > 59 || second > 60
    {
        return None;
    }
    let mut days: i64 = 0;
    for y in 1970..year {
        days += if is_leap(y) { 366 } else { 365 };
    }
    let month_days = [0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    for m in 1..month {
        days += month_days[m as usize] as i64;
        if m == 2 && is_leap(year) {
            days += 1;
        }
    }
    days += i64::from(day.saturating_sub(1));
    let secs = days * 86_400 + i64::from(hour) * 3_600 + i64::from(minute) * 60 + i64::from(second);
    u64::try_from(secs).ok()
}

fn is_leap(year: i32) -> bool {
    (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
}

fn urlencoding(value: &str) -> String {
    let mut out = String::new();
    for byte in value.as_bytes() {
        match *byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(*byte as char)
            }
            b' ' => out.push_str("%20"),
            _ => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
}
