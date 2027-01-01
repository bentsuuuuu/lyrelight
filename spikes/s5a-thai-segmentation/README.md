# Spike S5a: Thai ICU Word Segmentation for Karaoke Fill

Throwaway spike code for [issue #10](https://github.com/bentsuuuuu/lyrelight/issues/10): evaluating whether ICU word segmentation run from the Rust core splits Thai line-timed LRC lyrics well enough for word-by-word highlighting in Lyrelight v1 (**L1 Karaoke fill** and **L2 Apple Music flow**, per [issue #12](https://github.com/bentsuuuuu/lyrelight/issues/12)). Independent of Whisper (Spike S5b / [issue #11](https://github.com/bentsuuuuu/lyrelight/issues/11)).

## Verdict

**YES — good enough to ship in v1**, using **pure-Rust ICU4X LSTM** (`icu_segmenter::WordSegmenter::new_lstm` / `new_auto`, `Unicode-3.0` license — Apache-2.0 compatible) **plus 6 lightweight deterministic post-processing & timing rules** (~150 lines of Rust).

- **Do NOT use `ICU4X Dictionary` (`new_dictionary`)**: it splits inside Thai extended grapheme clusters (**52 grapheme splits** across 10 real songs, detaching tone marks/vowels like `ญาญ | ่ | า` and `โทรม | า | หา`), which breaks Thai rendering/highlighting.
- **Do NOT use raw system `ICU4C Dictionary` (`libicucore` / `libicuuc`)** as the primary engine: UAX #29 glues unspaced Thai+English (`คิดถึงyouตลอด`, `เปิดSpotifyฟัง`, `กันforever`) and shatters out-of-vocabulary Thai names, slang, and Isan dialect mid-syllable (`แม่ | ง`, `แบ | มร้ | อง`, `ต๊า | ชไม่`, `เฮ็ | ดกัน`).
- **Do NOT use naive even-by-segment timing (`raw_dur / N`)**: within-line word lengths vary `2.0x` (p50) to `3.0x` (p90), producing `182 ms` p50 / `726 ms` p95 boundary drift relative to phonetic-length weighting, and **5.8% of real LRCLIB lines** end in unclosed instrumental gaps where naive even splitting crawls at `1.0–2.0 s/word`. Use **phonetic-weighted proportional fill + active-window gap capping**.
- **Critical upstream `icu_segmenter 2.1.2` bug caught**: `WordBreakIterator::is_word_like()` returns `false` (`WordType::None`) on the **final Thai word of every contiguous Thai run** once `result_cache` drains (**349 / 4,443 words = 7.9%** across the 10-song corpus!). v1 **must** classify word-likeness from Unicode character properties instead of calling `iter.is_word_like()`.

---

## Corpus & Methodology

Evaluated across **10 real Thai synced-LRC tracks from LRCLIB** (**638 non-empty lyric lines**, 616 containing Thai, 46 mixed Thai+English; fetched on demand from `corpus/lrclib_tracks.json` with an identifying `User-Agent`, cached locally in gitignored `.cache/`) plus a **17-line synthetic edge-case stress suite** (`corpus/edge_cases.lrc`):

| # | Track (LRCLIB ID) | Genre / Stress Axis | Lines | PostTok (LSTM+rules) | Tok/Ln | Median Dur | Median ms/tok |
|---|---|---|---:|---:|---:|---:|---:|
| 1 | Three Man Down — ฝนตกไหม (`38920324`) | Indie pop-rock, spaced `ๆ` | 32 | 307 | 9.59 | 6,640 ms | 730 ms |
| 2 | Tilly Birds — คิด(แต่ไม่)ถึง (`14585188`) | Alt-rock, parallel clauses | 63 | 450 | 7.14 | 4,160 ms | 532 ms |
| 3 | Jeff Satur — ลืมไปแล้วว่าลืมยังไง (`42462793`) | Ballad + English ad-libs | 45 | 409 | 9.09 | 4,630 ms | 608 ms |
| 4 | BOWKYLION — วาดไว้ (`20222930`) | Pop ballad, long held notes | 38 | 274 | 7.21 | 5,280 ms | 660 ms |
| 5 | Bodyslam — แสงสุดท้าย (`37711268`) | Classic rock, literary Thai | 41 | 314 | 7.66 | 4,350 ms | 637 ms |
| 6 | YOUNGOHM — ธาตุทองซาวด์ (`34634982`) | Hip-hop, names, places, EN | 97 | 813 | 8.38 | 1,880 ms | 235 ms |
| 7 | MILLI — พักก่อน (`13884087`) | Rapid rap, slang, EN, `ๆๆๆ` | 131 | 686 | 5.24 | 1,130 ms | 220 ms |
| 8 | URBOYTJ — เค้าก่อน (`11737119`) | Pop-rap, colloquial Thai | 92 | 496 | 5.39 | 1,740 ms | 334 ms |
| 9 | มนต์แคน แก่นคูน — คำว่าฮักกัน มันเหี่ยถิ่มไส (`1870455`) | Luk Thung / Isan dialect | 36 | 206 | 5.72 | 6,070 ms | 1,002 ms |
| 10 | 4EVE — วัดปะหล่ะ? (`23254290`) | Modern T-Pop, hooks + EN | 63 | 457 | 7.25 | 2,860 ms | 417 ms |

---

## 1. Engine Comparison (Three ICU Engines from Rust)

Segmentation counts, grapheme splits, `is_word_like()` false negatives, and pairwise agreement are **identical** on both hosts:

- Linux x86_64 cloud VM (`rustc 1.83.0`, `--release`, system `libicuuc.so.74` / ICU 74.2, `icu_segmenter 2.1.2`)
- Bare-metal Mac mini (`pigrabb@Sirimongkons-Mac-mini`, `--release`, system `/usr/lib/libicucore.A.dylib`; owner HITL run on 2027-01-01)

| Engine | Raw Segs | Word Tokens | PostTok (v1 rules) | Raw 1-Char Thai | Post 1-Char Thai | Grapheme Splits | `is_word_like()` False Negatives | Linux speed | Mac mini speed | Stripped LTO Binary Delta |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **ICU4X LSTM (`new_lstm`/`auto`)** | 5,037 | 4,443 | 4,412 | 12 | **2** (`ม.` abbrev) | **0** | 349 (7.9% — bug!) | 132–198 µs/line · 8.4–12.6 ms/song | **82.6 µs/line · 5.27 ms/song** | **+372 KiB** (`new_lstm`) / +2.27 MiB (`new_auto`) |
| **ICU4X Dictionary (`new_dictionary`)** | 5,131 | 4,537 | 4,435 | 26 | 2 | **52** (broken!) | 352 (7.8% — bug!) | 5.0–6.9 µs/line · 0.32–0.44 ms/song | 3.07 µs/line · 0.20 ms/song | — |
| **ICU4C Dictionary (system)** | 5,034 | 4,442 | 4,411 | 12 | 0 | **0** | 0 | 8.8–13.9 µs/line · 0.56–0.89 ms/song | 10.5 µs/line · 0.67 ms/song | System dylib (OS-dependent) |

Host notes from the Mac mini run:
- `cargo test --release`: **6/6 passed**.
- ICU4C loaded from `/usr/lib/libicucore.A.dylib` with unversioned symbols; Thai dictionary output matched Linux ICU 74.2 exactly (`5,034` raw segs / `4,442` word tokens / `0` grapheme splits).
- The 10 LRCLIB tracks fetched successfully and produced the same `638` / `616` / `46` corpus counts.
- Edge-case splits (names, unspaced Thai+English, stretched vowels, `ๆ`, slang, Isan) matched the Linux transcript line-for-line, including the v1 rule repairs (`แถวจตุจัก | ร` → `แถวจตุจักร`, `รัก | เธอ | มา | ก` → `รัก | เธอ | มาก`).

Pairwise exact line-level boundary agreement across all 638 lines:
- `icu4x-lstm` vs `icu4c-dict`: **380 / 638 (59.6%)** — most differences are benign compound granularity (`คิด | ถึง` vs `คิดถึง`, `ไม่ | มี` vs `ไม่มี`, `เท่า | นั้น` vs `เท่านั้น`), while on OOV lyrics (names, slang, Isan, unspaced English) LSTM is markedly cleaner.
- `icu4x-dict` vs `icu4c-dict`: **532 / 638 (83.4%)**.

### Do the boundaries look natural for karaoke-style fill?

**Yes.** Across ballads, pop, rock, rap, and Luk Thung, **ICU4X LSTM** produces ~5–9.6 natural word/syllable units per line (`6.92` avg) with **zero grapheme-cluster breaks**:
- On standard Thai lyrics, LSTM tends to split frequent two-syllable compounds slightly finer (`คิด | ถึง`, `ไม่ | มี`, `เท่า | นั้น`, `ทำ | ให้`) than dictionary ICU (`คิดถึง`, `ไม่มี`, `เท่านั้น`, `ทำให้`). For **karaoke fill**, splitting at syllable/morpheme boundaries like `คิด | ถึง` actually tracks sung melody beats *better* than jumping over a 2-syllable block at once.
- On **11 / 4,443 tokens (0.25%)**, LSTM over-glues 3–4 syllables into a long chunk (e.g. `ทนทุกข์ทรมาน`, `ฟ้าท้าทายใจ`, `เท่าไรลบภาพ`, `ตัวโคตรมิดชิด`). In **L1 Karaoke fill** (smooth left-to-right progressive colour sweep), a longer chunk still fills continuously across its glyphs without visual breakage when weighted by phonetic length.
- Runtime cost (`5.27 ms` per song on the Mac mini, `8.4–12.6 ms` on the Linux VM; run once when a track loads) is negligible compared to the lyrics-latency target (`PF-06`) and adds **zero per-frame CPU** during playback.

---

## 2. What Splitting Time Evenly Across Segments Looks Like

Analyzed across **636 timed lines** in the 10-song corpus (using `ICU4X LSTM + v1 post-process`):

| Metric | min | p10 | p50 | p90 | p95 | max |
|---|---:|---:|---:|---:|---:|---:|
| **EvenRaw** token duration (ms) | 106 | 187 | 415 | 811 | 978 | 2,270 |
| **WeightedRaw** token duration (ms) | 77 | 163 | 396 | 859 | 1,031 | 3,189 |
| **WeightedGapCapped** token duration (ms) | 77 | 163 | 396 | 795 | 1,010 | 3,189 |
| **Max Even vs Weighted start shift** per line (ms) | 0 | 56 | **182** | **570** | **726** | **2,019** |

These timing percentiles matched on the Mac mini HITL run and on a fresh Linux re-run of the same 10 cached LRCLIB tracks.

Two concrete visual artifacts appear with naive even splitting (`raw_dur / N`):

1. **Short particles linger; long compounds rush** (median longest/shortest phonetic weight ratio within a line is **2.00x**, p90 is **3.00x**):
   - Example from BOWKYLION — *วาดไว้* (`5.45 s`, 8 tokens): `"ได้เจอครั้งสุดท้าย ตอนที่ดูรูปถ่าย"`
     - **Even split**: every word gets `681 ms` — tiny 1-syllable `ที่` and `ดู` get the exact same time as 2-syllable `สุดท้าย` and `รูปถ่าย`, drifting by **`-420 ms`** by the end of the line.
     - **Phonetic-weighted**: `ได้ (440 ms)`, `ที่ (413 ms)`, `ดู (413 ms)` stay brisk while `สุดท้าย (1,101 ms)` and `รูปถ่าย (1,101 ms)` sweep across both syllables naturally.
2. **Unclosed instrumental gaps cause glacial crawling** (**37 / 636 lines = 5.8%**):
   - Real LRCLIB files often omit blank end-timestamp lines before instrumental solos/bridges.
   - Example from Bodyslam — *แสงสุดท้าย*: `"จนถึงแสงสุดท้าย"` has `7.34 s` before the next line → naive even split drags 4 words at **`1,835 ms/word`** (even though the vocal finishes in ~3–4 s).
   - Example from Three Man Down — *ฝนตกไหม*: `"เท่านั้น เท่านั้น"` has `6.08 s` → naive even split drags at **`1,520 ms/word`**.
   - Capping active line duration at `min(raw_dur, max(3000 ms, total_phonetic_weight * 850 ms))` when no explicit blank LRC end-marker exists keeps the sweep synced to realistic singing rates (`~700–1,000 ms/word` max) and holds the finished line lit through the instrumental gap.

**Limitation inherent to line-timed LRC (expected):** Neither even nor weighted splitting knows vocal phrasing pauses *inside* a line (e.g. a singer pausing 1.5 s after a comma mid-line) or held melisma notes — closing that gap requires word-timed ELRC or forced alignment (Spike S5b / Whisper). Still, **phonetic-weighted + gap-capped fill** looks noticeably more natural than naive even fill for line-timed fallback in v1.

---

## 3. Failure Cases Observed

| Category | Raw ICU4X LSTM Behavior | Raw System ICU4C Behavior | Impact & Fix |
|---|---|---|---|
| **Thai & foreign proper names** | Generally strong (`ณเดชน์`, `ญาญ่า`, `ลิซ่า`, `ธนนท์`, `อิมแพ็ค`, `อีกี้`). Occasional split of final consonant (`แถวจตุจัก \| ร`) or glued neighbor (`ทอง \| หล่อคืน`, `ธาตุ \| ทองซาวด์`). | Breaks OOV names mid-syllable (`ณ \| เดชน์`, `ธน \| นท์`, `แบ \| มร้ \| อง`, `อิม \| แพ็ \| คอา`). | Orphan-consonant guard fixes `แถวจตุจัก \| ร` → `แถวจตุจักร`. Minor compound merges (`ธาตุ \| ทองซาวด์`) are visually harmless in L1 sweep. |
| **English mixed in** | **Clean** on both spaced (`I \| don't \| wanna`) and **unspaced** Thai+English (`คิด \| ถึง \| you \| ตลอด`, `เปิด \| Spotify \| ฟัง`, `Pop \| Rock`). Preserves contractions (`don't`, `let's`). | **Fails on unspaced transitions**: glues `คิดถึงyouตลอด`, `กันforever`, `เปิดSpotifyฟัง`, `เพลงPop`, `Rockตอน`. | Using **ICU4X LSTM** completely eliminates unspaced script-gluing. |
| **Repeated syllables, `ๆ`, stretched vowels** | Splits `ๆ` into its own token (`ผ่าน \| ๆ`, `จริง \| ๆ`, `พัก \| ๆๆ`). Splits some stretched vocalizations (`โอ๊ยย \| ยย`, `ลาลา \| ลา`), keeps `อาาาาา` and `ฮู้วววว` intact. | Splits `โอ๊ย \| ยยย`, `ฮู้ \| วววว`, `พักๆ \| ๆ`; glues `ฮูฮูฮู`. | Attach `ๆ` / `ๆๆ` (including single space `ผ่าน ๆ`) to preceding word + add `+1.5` phonetic weight so L1 sweeps twice without flashing a lonely `ๆ` in L2. Merge trailing repeated-char runs (`โอ๊ยย \| ยย` → `โอ๊ยยยย`). |
| **Orphan single-consonant shards** | **12 / 4,443 tokens (0.27%)** across 10 songs: detached initial cluster consonants (`ต \| ราบ` 4x, `ก \| ร่อน` 1x), detached final coda (`มา \| ก` 2x, `เวิร์ \| ค` 2x, `ดู \| ก` 1x), plus 2 real abbreviations (`ม.` in `ม.ต้น`). | **12 / 4,442 tokens (0.27%)**: OOV slang/dialect breaks (`แม่ \| ง`, `อีสั \| ส`, `ชิ \| บ`, `หล่อ \| ย`, `ล้อ \| น`). | Phonological orphan-consonant guard repairs **10/10** real LSTM shards (`ตราบ`, `กร่อน`, `มาก`, `เวิร์ค`, `ดูก`) while preserving `ม.` (`Post1Ch = 2`). |
| **Slang & Isan dialect** | Strong generalization (`แม่ง`, `อิ้งติ้ง`, `เฮ็ดกัน`, `หล่า \| หล่อย`, `ต๊าช \| ไม่ \| ไหว`, `ป่ะ \| ล่ะ \| มั้ย \| อ่ะ`). Minor over-merges (`เจ้าหลาย`, `แทบบ่มี`, `แฮงหายใจ`). | Frequent mid-syllable corruption (`แม่ \| ง`, `กอ \| ดกันอิ้ง`, `เฮ็ \| ดกัน`, `หล่อ \| ย`, `ต๊า \| ชไม่`). | LSTM handles colloquial Thai lyrics far better than dictionary ICU without needing a custom slang dictionary. |
| **Whitespace, punctuation & ad-libs** | Emits 477 whitespace + 117 punctuation non-word segments across 10 songs (`(`, `)`, `!`, `,`, `...`). | Emits 477 whitespace + 115 punctuation non-word segments. | Lossless attachment to neighboring words (opening punct as prefix, closing punct + spaces as suffix) ensures byte-for-byte text fidelity for SwiftUI `TextRenderer` and zero blank highlight ticks. |

---

## 4. Exact Rules to Add in Lyrelight v1 (Rust Core)

1. **Engine choice:** Use `icu_segmenter::WordSegmenter::new_lstm` (`+372 KiB` stripped LTO) — or `WordSegmenter::new_auto` (`+2.27 MiB`) if Japanese/Chinese word segmentation is also desired in v1. Never use `new_dictionary` on Thai.
2. **Never trust `icu_segmenter`'s `is_word_like()`:** Classify word-likeness from Unicode character properties (`c.is_alphanumeric()` / Thai letter range excluding punctuation/symbols) to avoid the `icu_segmenter 2.1.2` end-of-run bug that misclassifies 7.9% of Thai words as non-words.
3. **Phonological orphan-consonant guard:**
   - Merge a bare single Thai consonant **forward** when directly adjacent (no whitespace, not followed by `.`) to a Thai token starting with a liquid (`ร`, `ล`, `ว`) forming a valid Thai onset cluster (`ต | ราบ` → `ตราบ`, `ก | ร่อน` → `กร่อน`).
   - Merge a bare single Thai consonant **backward** when directly adjacent to a preceding Thai word (excluding standalone `ณ` and abbreviations followed by `.` like `ม.ต้น`): `มา | ก` → `มาก`, `เวิร์ | ค` → `เวิร์ค`, `จตุจัก | ร` → `จตุจักร`.
   - Also guard dangling Thanthakhat (`์`) shards (`น์`/`ด์`/`ค์`) and stranded leading vowels (`เ แ โ ใ ไ`).
4. **Stretched expressive-character & `ๆ` (mai yamok) rules:**
   - Merge adjacent Thai continuation tokens composed solely of the previous token's final character (`โอ๊ยย | ยย` → `โอ๊ยยยย`).
   - Attach `ๆ` / `ๆๆ` (including across a single space like `ผ่าน ๆ` or `คืนไหน ๆ`) to the preceding Thai word and add reduplication weight (`+1.5`) so L1 sweeps cleanly across both beats while L2 never flashes a standalone `ๆ`.
5. **Lossless punctuation & whitespace attachment:**
   - Attach opening punctuation (`(`, `[`, `“`, `‘`) to the next word's prefix, and closing punctuation + whitespace to the previous word's suffix, enforcing `tokens.concat() == original_line` so SwiftUI `TextRenderer` renders exact original typography with zero empty ticks.
6. **Phonetic-weighted + gap-capped fill schedule (for line-timed LRC fallback):**
   - Weight each token by estimated Thai base-character / syllable count (ignoring combining vowels, tone marks, and silent `์` consonants; estimating English syllables by vowel groups; adding `+1.5` for `ๆ`).
   - When a line lacks an explicit blank LRC end-timestamp, cap its active sweep duration at `min(raw_dur, max(3000 ms, total_weight * 850 ms))` so instrumental breaks hold the completed line instead of crawling across words.

---

## Run Locally

```bash
chmod +x spikes/s5a-thai-segmentation/scripts/run-spike.sh
./spikes/s5a-thai-segmentation/scripts/run-spike.sh --full
```

Other modes:
- `--edge-only` — run only the offline synthetic edge-case suite (no network required)
- `--deep-audit` — print every single-consonant shard, long token, mixed Thai+EN line, `ๆ`/vocalization line, and genre samples
- `--bench` — run the 50-iteration release performance benchmark
- `--fetch` — fetch/refresh the 10 LRCLIB tracks into `.cache/`
