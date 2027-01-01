# Spike S5b: on-device Whisper forced alignment

Throwaway spike for [issue #11](https://github.com/bentsuuuuu/lyrelight/issues/11). Do not merge.

Question: is on-device Whisper forced alignment accurate and fast enough on 10 songs (Thai included) to ship the Whisper lyrics provider in v1, and with which model size?

## Verdict

**No. Do not ship the Whisper provider in v1.**

On 10 gold-timed songs, line-windowed Whisper tiny/base/small lost to a character-weighted even split inside the same line windows. Median word-onset error was 289–320 ms for Whisper versus 162 ms for the even split. Larger models did not fix that. Thai **songs** with gold word times were not available as Creative Commons audio; three Thai **speech** recordings with gold word times were used as a language check and also missed karaoke-grade timing.

Keep the S5a fallback for line-timed LRC (ICU4X Thai segmentation + phonetic-weighted, gap-capped fill). Word timing still needs ELRC / a word-synced provider, not Whisper tiny/base/small.

If a later version revisits on-device alignment, download the model **on demand**. Do not bundle it.

## Method

whisper.cpp, multilingual ggml models, CPU.

For each line-timed lyric line:

1. Cut a WAV window `[line_start - 0.35 s, line_end + 0.35 s]`.
2. Transcribe that window with the line text as `--prompt`.
3. Map token times onto the **known** words (1:1 when counts match, otherwise interpolate across the transcribed span).

This is forced alignment of line-timed lyrics, not free transcription of the whole song. Whole-song tiny transcription on `Give Me The Same` skipped the opening lines, so it was not used.

Gold metric: absolute error of each word onset versus JamendoLyrics word starts. Also report PCO@0.3 s (share of onsets within 300 ms).

## Corpus

**10 songs** from [JamendoLyrics MultiLang](https://huggingface.co/datasets/jamendolyrics/jamendolyrics) (Creative Commons, gold word + line times):

| Song | Lang | Genre |
| --- | --- | --- |
| HILA — Give Me The Same | en | Pop |
| Lower Loveday — Is It Right? | en | Indie |
| Jason Miller — Crowdpleaser | en | Hip-Hop |
| Avercage — Embers | en | Rock |
| Cortez — Feel (Stripped) | en | Pop |
| Alfonso Lugo — Baila | es | Pop |
| Javier Gómez Bello — Palabras | es | Pop |
| I'm Fresh! You're Pretty! — Christmas avec toi | fr | Pop |
| KOBZX2Z — Mes Larmes | fr | Hip-Hop |
| Durch Dick und Dünn — Freifliegen | de | Rock |

2,966 gold words.

**Thai:** no gold-timed Creative Commons Thai **song** set was available. Jamendo pages that reuse commercial Thai catalog titles were not downloaded. Thai coverage here is three [Thai Recordings](https://thairecordings.org) clips (CC BY-NC-SA 4.0) with gold word times: `farang-1`, `dressing-children-2`, `coconut-tree-1` (1,575 words). Spoken Thai, not songs.

S5a Thai LRCLIB tracks remain lyrics-only. Re-running those needs the owner to supply local audio they are allowed to use.

Audio and models stay in `.cache/` and are not committed.

## Results (Linux x86_64, 4-core Xeon, whisper.cpp CPU)

Host is **not** the map's M2. Accuracy is the shipping question; M2 wall time is still owed if anyone revisits speed.

Even-split baseline uses the same gold line windows and character weights, with no Whisper.

| Method | Download | Song median onset err | Song AAE | Song PCO@0.3 | Song p95 | Song time / track (this VM) |
| --- | --- | --- | --- | --- | --- | --- |
| Even split in line | 0 | **162 ms** | **288 ms** | **67.4%** | **955 ms** | ~0 |
| Whisper tiny | 74.1 MiB | 299 ms | 361 ms | 50.2% | 1,028 ms | 13–66 s (median 27 s) |
| Whisper base | 141.1 MiB | 320 ms | 382 ms | 48.1% | 1,076 ms | 22–108 s (median 51 s) |
| Whisper small | 465.0 MiB | 289 ms | 349 ms | 51.5% | 1,000 ms | 66–488 s (median 124 s) |

Thai speech (not songs):

| Model | Median | AAE | PCO@0.3 | p95 |
| --- | --- | --- | --- | --- |
| tiny | 290 ms | 394 ms | 52.3% | 1,241 ms |
| base | 288 ms | 389 ms | 52.0% | 1,184 ms |
| small | 335 ms | 521 ms | 45.8% | 1,915 ms |

Full per-item numbers: `results/metrics.json`.

### Why this fails v1

- Word-by-word karaoke fill needs onsets close enough to feel sung. Half of Whisper onsets missed a 300 ms window; the even split hit 67%.
- tiny/base/small did not rank cleanly. `small` was only slightly better on songs and worse on Thai speech.
- Line-timed LRC already gives the line clock. Whisper did not recover intra-line timing well enough to beat a cheap fill.
- `small` is a 465 MiB download and, on this CPU, took up to 8 minutes per song with a per-line CLI reload. An M2 with a warm model would be faster, but accuracy already rules v1 out.

## Reproduce

```bash
chmod +x spikes/s5b-whisper-align/scripts/*.sh
./spikes/s5b-whisper-align/scripts/run-spike.sh
```

Needs `ffmpeg`, `cmake`, a C++ compiler, and network for the corpus and ggml models.

## Still needs the owner (M2)

Not required to keep Whisper out of v1, but required if the map still wants the ticket's M2 timing line:

1. On the M2 (macOS 27), run the same script and record seconds per song for tiny/base/small with whisper.cpp Metal/Core ML if available.
2. Optionally drop local audio + LRCLIB line LRC for the 10 S5a Thai songs into a folder and score line-window containment / listening sync. Do not expect gold word-onset error without hand timings.
3. Listening check: even-split fill vs Whisper fill on 2–3 songs.

## SRS TBDs

- Whisper provider (Could) in v1: **no**.
- Model size and download timing: **n/a for v1**. If revisited, **on demand**, not bundled, not first-run.
