#!/usr/bin/env python3
"""Throwaway Spike S5b: line-windowed Whisper forced alignment.

Uses known line-timed lyrics as hard windows, runs whisper.cpp on each window,
then maps token times onto the known words. Not production code.
"""

from __future__ import annotations

import argparse
import csv
import json
import math
import os
import re
import statistics
import subprocess
import time
import unicodedata
from pathlib import Path

ROOT = Path(__file__).resolve().parent
CACHE = ROOT / ".cache"
PUNCT_RE = re.compile(r"[^\w]+", re.UNICODE)


def run(cmd, **kw):
    return subprocess.run(cmd, check=True, **kw)


def ffprobe_duration(path: Path) -> float:
    out = subprocess.check_output(
        [
            "ffprobe",
            "-v",
            "error",
            "-show_entries",
            "format=duration",
            "-of",
            "default=nw=1:nk=1",
            str(path),
        ],
        text=True,
    )
    return float(out.strip())


def to_wav(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists() and dst.stat().st_mtime >= src.stat().st_mtime:
        return
    run(
        ["ffmpeg", "-y", "-i", str(src), "-ac", "1", "-ar", "16000", str(dst)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def clip_wav(src: Path, dst: Path, start: float, end: float) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    run(
        [
            "ffmpeg",
            "-y",
            "-ss",
            f"{start:.3f}",
            "-to",
            f"{end:.3f}",
            "-i",
            str(src),
            str(dst),
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def norm_token(text: str) -> str:
    text = unicodedata.normalize("NFKC", text).strip().lower()
    return PUNCT_RE.sub("", text)


def is_special(text: str) -> bool:
    t = text.strip()
    if not t:
        return True
    if t.startswith("[_") and t.endswith("]"):
        return True
    if t.lower() in {"[music]", "(music)", "[blank_audio]", "♪", "♫"}:
        return True
    return False


def tokens_to_words(tokens: list[dict], offset: float) -> list[dict]:
    words = []
    buf = ""
    t0 = None
    t1 = None
    for tok in tokens:
        text = tok.get("text") or ""
        if is_special(text):
            continue
        start = tok["offsets"]["from"] / 1000.0 + offset
        end = tok["offsets"]["to"] / 1000.0 + offset
        dtw = tok.get("t_dtw")
        if text.startswith(" ") and buf:
            words.append({"text": buf.strip(), "start": t0, "end": t1, "dtw": dtw})
            buf = text
            t0 = start
            t1 = end
        else:
            if not buf:
                t0 = start
            buf += text
            t1 = end
    if buf.strip() and not is_special(buf):
        words.append({"text": buf.strip(), "start": t0, "end": t1, "dtw": None})
    cleaned = []
    for w in words:
        if is_special(w["text"]):
            continue
        if w["start"] is None:
            continue
        cleaned.append(w)
    return cleaned


def even_split(words: list[str], start: float, end: float) -> list[float]:
    n = max(len(words), 1)
    dur = max(end - start, 0.05)
    weights = [max(len(norm_token(w) or w), 1) for w in words]
    total = sum(weights)
    t = start
    out = []
    for wt in weights:
        out.append(t)
        t += dur * (wt / total)
    return out


def assign_word_starts(
    known: list[str], hyp: list[dict], line_start: float, line_end: float
) -> tuple[list[float], str]:
    if not known:
        return [], "empty"
    if len(hyp) == len(known):
        return [h["start"] for h in hyp], "one-to-one"
    if hyp:
        t0 = hyp[0]["start"]
        t1 = max(hyp[-1]["end"] or hyp[-1]["start"], t0 + 0.05)
        return even_split(known, t0, t1), "span-interp"
    return even_split(known, line_start, line_end), "line-even"


def load_jamendo_item(cache: Path, song: dict) -> dict:
    sid = song["id"]
    words_txt = (cache / "lyrics" / f"{sid}.words.txt").read_text(encoding="utf-8")
    words = [ln.strip() for ln in words_txt.splitlines() if ln.strip()]
    gt = []
    with (cache / "words" / f"{sid}.csv").open(encoding="utf-8") as f:
        for row in csv.DictReader(f):
            gt.append(float(row["word_start"]))
    if len(words) != len(gt):
        raise RuntimeError(f"{sid}: words {len(words)} != gt {len(gt)}")
    lines = []
    with (cache / "lines" / f"{sid}.csv").open(encoding="utf-8") as f:
        for row in csv.DictReader(f):
            lines.append(
                {
                    "start": float(row["start_time"]),
                    "end": float(row["end_time"]),
                    "text": row["lyrics_line"],
                    "words": row["lyrics_line"].split(),
                }
            )
    cursor = 0
    rebuilt = []
    for line in lines:
        n = len(line["words"])
        chunk = words[cursor : cursor + n]
        if len(chunk) != n:
            raise RuntimeError(f"{sid}: ran out of gold words at line {line['text']!r}")
        rebuilt.append({**line, "words": chunk, "gt": gt[cursor : cursor + n]})
        cursor += n
    if cursor != len(words):
        raise RuntimeError(f"{sid}: leftover gold words {len(words) - cursor}")
    audio = cache / "mp3" / song["filepath"]
    return {
        "id": sid,
        "kind": "song",
        "language": song["language"],
        "audio": audio,
        "lines": rebuilt,
        "gold_words": words,
        "gold_starts": gt,
    }


def load_thai_item(cache: Path, item: dict) -> dict:
    timing = json.loads((cache / "thai" / item["timing_file"]).read_text(encoding="utf-8"))
    words = timing["words"]
    gold_words = [w["text"] for w in words]
    gold_starts = [w["start_ms"] / 1000.0 for w in words]
    lines = []
    wi = 0
    for sent in timing["sentences"]:
        start_ms = sent["start_ms"]
        end_ms = sent["end_ms"]
        chunk_words = []
        chunk_gt = []
        while wi < len(words) and words[wi]["start_ms"] < end_ms:
            if words[wi]["start_ms"] >= start_ms - 50:
                chunk_words.append(words[wi]["text"])
                chunk_gt.append(words[wi]["start_ms"] / 1000.0)
            wi += 1
        if not chunk_words:
            continue
        lines.append(
            {
                "start": start_ms / 1000.0,
                "end": end_ms / 1000.0,
                "text": sent["text"],
                "words": chunk_words,
                "gt": chunk_gt,
            }
        )
    if wi != len(words):
        raise RuntimeError(f"{item['id']}: leftover Thai words {len(words) - wi}")
    audio = cache / "thai" / f"{item['slug']}.mp3"
    return {
        "id": item["id"],
        "kind": "thai-speech",
        "language": "th",
        "audio": audio,
        "lines": lines,
        "gold_words": gold_words,
        "gold_starts": gold_starts,
    }


def transcribe_window(
    cli: Path,
    model: Path,
    wav: Path,
    language: str,
    prompt: str,
    out_prefix: Path,
    dtw_name: str | None,
) -> dict:
    cmd = [
        str(cli),
        "-m",
        str(model),
        "-f",
        str(wav),
        "-l",
        language,
        "-t",
        str(os.cpu_count() or 4),
        "-ojf",
        "-sow",
        "-of",
        str(out_prefix),
        "-np",
        "--prompt",
        prompt,
    ]
    if dtw_name:
        cmd += ["-nfa", "-dtw", dtw_name]
    run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return json.loads((out_prefix.parent / (out_prefix.name + ".json")).read_text())


def align_item(
    item: dict,
    cli: Path,
    model: Path,
    model_name: str,
    work: Path,
    pad: float,
    use_dtw: bool,
) -> dict:
    wav = work / "wav" / f"{item['id']}.wav"
    to_wav(item["audio"], wav)
    duration = ffprobe_duration(wav)
    pred_starts: list[float] = []
    methods = []
    t0 = time.perf_counter()
    for i, line in enumerate(item["lines"]):
        start = max(0.0, line["start"] - pad)
        end = min(duration, line["end"] + pad)
        if end <= start:
            end = min(duration, start + 0.4)
        clip = work / "clips" / item["id"] / f"{model_name}_{i:03d}.wav"
        clip_wav(wav, clip, start, end)
        prefix = work / "json" / item["id"] / f"{model_name}_{i:03d}"
        prefix.parent.mkdir(parents=True, exist_ok=True)
        data = transcribe_window(
            cli,
            model,
            clip,
            item["language"],
            line["text"],
            prefix,
            model_name if use_dtw else None,
        )
        tokens = []
        for seg in data.get("transcription") or []:
            tokens.extend(seg.get("tokens") or [])
        hyp = tokens_to_words(tokens, start)
        starts, method = assign_word_starts(line["words"], hyp, line["start"], line["end"])
        pred_starts.extend(starts)
        methods.append(method)
    elapsed = time.perf_counter() - t0
    gold = []
    for line in item["lines"]:
        gold.extend(line["gt"])
    n = min(len(gold), len(pred_starts))
    errors = [abs(pred_starts[i] - gold[i]) for i in range(n)]
    even_pred = []
    for line in item["lines"]:
        even_pred.extend(even_split(line["words"], line["start"], line["end"]))
    even_err = [abs(even_pred[i] - gold[i]) for i in range(min(len(gold), len(even_pred)))]
    return {
        "id": item["id"],
        "kind": item["kind"],
        "language": item["language"],
        "model": model_name,
        "duration_s": duration,
        "n_lines": len(item["lines"]),
        "n_words_gold": len(gold),
        "n_words_pred": len(pred_starts),
        "elapsed_s": elapsed,
        "realtime_factor": elapsed / duration if duration else None,
        "methods": {m: methods.count(m) for m in sorted(set(methods))},
        "errors_s": errors,
        "even_errors_s": even_err,
        "pred_starts": pred_starts,
        "gold_starts": gold,
    }


def summarize(errors: list[float]) -> dict:
    if not errors:
        return {}
    abs_err = sorted(errors)
    def pct(p):
        if not abs_err:
            return None
        k = min(len(abs_err) - 1, max(0, math.ceil(p / 100.0 * len(abs_err)) - 1))
        return abs_err[k]
    return {
        "n": len(abs_err),
        "aae_s": statistics.fmean(abs_err),
        "median_s": statistics.median(abs_err),
        "p95_s": pct(95),
        "pco_0_3": sum(e <= 0.3 for e in abs_err) / len(abs_err),
        "pco_0_5": sum(e <= 0.5 for e in abs_err) / len(abs_err),
        "gt_2s": sum(e > 2.0 for e in abs_err) / len(abs_err),
    }


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--cli", required=True)
    ap.add_argument("--models-dir", required=True)
    ap.add_argument("--models", default="tiny,base,small")
    ap.add_argument("--pad", type=float, default=0.35)
    ap.add_argument("--dtw", action="store_true")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--skip-thai", action="store_true")
    args = ap.parse_args()

    manifest = json.loads((ROOT / "corpus" / "manifest.json").read_text())
    cache = CACHE
    items = [load_jamendo_item(cache, s) for s in manifest["songs"]]
    if not args.skip_thai:
        items += [load_thai_item(cache, t) for t in manifest["thai_speech"]]
    if args.limit:
        items = items[: args.limit]

    work = cache / "work"
    results = {
        "host": {
            "cpu_count": os.cpu_count(),
            "uname": os.uname().sysname + " " + os.uname().machine,
        },
        "pad_s": args.pad,
        "dtw": args.dtw,
        "models": {},
    }
    model_sizes = {}
    for name in args.models.split(","):
        model = Path(args.models_dir) / f"ggml-{name}.bin"
        model_sizes[name] = model.stat().st_size
        per_item = []
        for item in items:
            print(f"align {item['id']} model={name}", flush=True)
            rec = align_item(
                item,
                Path(args.cli),
                model,
                name,
                work,
                args.pad,
                args.dtw,
            )
            rec["summary"] = summarize(rec["errors_s"])
            rec["even_summary"] = summarize(rec["even_errors_s"])
            # drop bulky arrays from the per-item print copy later
            per_item.append(rec)
            s = rec["summary"]
            print(
                f"  {rec['elapsed_s']:.1f}s  AAE={s['aae_s']:.3f}s  "
                f"med={s['median_s']:.3f}s  p95={s['p95_s']:.3f}s  "
                f"PCO@0.3={s['pco_0_3']:.1%}",
                flush=True,
            )
        song_err = [e for r in per_item if r["kind"] == "song" for e in r["errors_s"]]
        thai_err = [e for r in per_item if r["kind"] == "thai-speech" for e in r["errors_s"]]
        even_song = [e for r in per_item if r["kind"] == "song" for e in r["even_errors_s"]]
        results["models"][name] = {
            "bytes": model_sizes[name],
            "mib": round(model_sizes[name] / (1024 * 1024), 1),
            "songs": summarize(song_err),
            "thai_speech": summarize(thai_err),
            "even_split_songs": summarize(even_song),
            "song_elapsed_s": [r["elapsed_s"] for r in per_item if r["kind"] == "song"],
            "items": [
                {
                    k: v
                    for k, v in r.items()
                    if k not in {"errors_s", "even_errors_s", "pred_starts", "gold_starts"}
                }
                for r in per_item
            ],
        }
    out = ROOT / "results" / "metrics.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(results, indent=2) + "\n")
    print("wrote", out)


if __name__ == "__main__":
    main()
