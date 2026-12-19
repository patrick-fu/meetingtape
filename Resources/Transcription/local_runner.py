#!/usr/bin/env python3
from __future__ import annotations

import argparse
import dataclasses
import json
import math
import os
from pathlib import Path
import re
import resource
import stat
import sys
import tempfile
import threading
import time
import unicodedata
import wave


def retain_owner_lease() -> int | None:
    value = os.environ.get("MEETINGTAPE_OWNER_PID")
    if value is None:
        return None
    try:
        owner = int(value)
    except ValueError as error:
        raise ValueError("推理父进程 PID 无效") from error
    if owner <= 1 or os.getppid() != owner:
        raise ValueError("推理父进程已退出")
    lease = os.dup(0)
    if not stat.S_ISREG(os.fstat(lease).st_mode):
        os.close(lease)
        raise ValueError("推理租约必须来自已锁定的普通文件")
    if os.getppid() != owner:
        os.close(lease)
        raise ValueError("推理父进程已退出")

    def watch_owner() -> None:
        while True:
            if os.getppid() != owner:
                os._exit(75)
            time.sleep(0.1)

    threading.Thread(target=watch_owner, name="meetingtape-owner", daemon=True).start()
    return lease


def absolute_path(value: str) -> Path:
    path = Path(value)
    if not path.is_absolute():
        raise argparse.ArgumentTypeError("必须使用绝对路径")
    return path


def json_value(value):
    if dataclasses.is_dataclass(value) and not isinstance(value, type):
        return json_value(dataclasses.asdict(value))
    if isinstance(value, dict):
        return {str(key): json_value(item) for key, item in value.items()}
    if isinstance(value, (list, tuple)):
        return [json_value(item) for item in value]
    if value is None or isinstance(value, (str, bool, int)):
        return value
    if isinstance(value, float):
        return value if math.isfinite(value) else None
    if hasattr(value, "tolist"):
        return json_value(value.tolist())
    if hasattr(value, "__dict__"):
        return json_value(vars(value))
    raise TypeError(f"后端返回了不支持的 JSON 类型：{type(value).__name__}")


def read_pcm(path: Path):
    import numpy as np

    with wave.open(str(path), "rb") as audio:
        width = audio.getsampwidth()
        if audio.getnchannels() != 1 or audio.getframerate() != 16000 or audio.getcomptype() != "NONE":
            raise ValueError("输入必须为单声道、16 kHz、未压缩整数 PCM WAV")
        count = audio.getnframes()
        data = audio.readframes(count)
    if not count or len(data) != count * width:
        raise ValueError("输入 WAV 为空或未完整保存")
    if width == 1:
        samples = (np.frombuffer(data, dtype=np.uint8).astype(np.float32) - 128) / 128
    elif width in (2, 4):
        samples = np.frombuffer(data, dtype=f"<i{width}").astype(np.float32) / (2 ** (8 * width - 1))
    elif width == 3:
        packed = np.frombuffer(data, dtype=np.uint8).reshape(-1, 3).astype(np.int32)
        signed = packed[:, 0] | (packed[:, 1] << 8) | (packed[:, 2] << 16)
        samples = ((signed ^ 0x800000) - 0x800000).astype(np.float32) / 8388608
    else:
        raise ValueError("输入 WAV 必须为 8、16、24 或 32 位整数 PCM")
    return samples, count / 16000


def normalize_segments(segments, duration: float) -> list[dict]:
    normalized = []
    for segment in segments or []:
        item = json_value(segment)
        if not isinstance(item, dict):
            raise ValueError("后端时间段格式不正确")
        start, end = item.get("start"), item.get("end")
        if not isinstance(start, (int, float)) or not isinstance(end, (int, float)):
            continue
        if not math.isfinite(start) or not math.isfinite(end) or start < 0 or end > duration + 0.1:
            continue
        end = min(float(end), duration)
        if end <= start:
            continue
        text = str(item.get("text") or "").strip()
        if not text:
            continue
        result = {"start": float(start), "end": end, "text": text}
        speaker = item.get("speaker") or item.get("speaker_id")
        if isinstance(speaker, str) and speaker.strip():
            result["speaker"] = speaker.strip()
        normalized.append(result)
    return sorted(normalized, key=lambda item: (item["start"], item["end"]))


_MOSS_TS_TAG = r"\[(?:\d+(?:\.\d*)?|\.\d+)\]"
_MOSS_SPEAKER_TAG = r"\[S\d+\]"
_MOSS_TAG_TOKEN = rf"(?:{_MOSS_TS_TAG}|{_MOSS_SPEAKER_TAG})"
_MOSS_TRUNCATED_TAG = r"\[(?:\d+(?:\.\d*)?|\.\d+|S\d*)?"
_MOSS_HEADER_RE = re.compile(rf"{_MOSS_TS_TAG}\s*{_MOSS_SPEAKER_TAG}")
_MOSS_TRAILING_TS_RE = re.compile(rf"{_MOSS_TS_TAG}(?:\s*{_MOSS_TAG_TOKEN})*\s*$")
_MOSS_TRAILING_TRUNCATED_RE = re.compile(rf"{_MOSS_TRUNCATED_TAG}\s*$")
_MOSS_TAG_ONLY_RE = re.compile(
    rf"^(?:\s*(?:{_MOSS_TAG_TOKEN}|{_MOSS_TRUNCATED_TAG}(?=\s*(?:\[|$))))+\s*$"
)
_MOSS_TRAILING_UNCLOSED_RE = re.compile(
    rf"\[(\d+(?:\.\d*)?|\.\d+)\]\s*{_MOSS_SPEAKER_TAG}\s*([^\[]*)$"
)
_SENTENCE_SPLIT_RE = re.compile(r"(?<!\d)\.(?=\s|$)|[。！？!?\n]+")
_CLAUSE_SPLIT_RE = re.compile(r"(?<!\d)\.(?=\s|$)|[。！？!?，,、;；\n]+")
_UNPUNCTUATED_REPEAT_RE = re.compile(r"(.{4,80}?)\1{9,}")
_NUMBER_ONLY_RE = re.compile(r"^[+\-]?(?:\d+(?:[.,]\d+)?|\.\d+)$")

# Digital silence / AAC silence-floor thresholds for individual MOSS segments.
# Quiet real speech sits >= -50 dBFS (>100 LSB peak & RMS); AAC digital silence
# floor can have isolated 15-25 LSB single-sample glitches while staying <= 3 LSB
# (-80.8 dBFS) RMS across the segment window.
_SEGMENT_SILENCE_PEAK = 32.0 / 32768.0
_SEGMENT_SILENCE_RMS = 3.0 / 32768.0
_SEGMENT_SUSTAINED_SPEECH_RMS = 12.0 / 32768.0
_SEGMENT_SILENCE_PAD_SECONDS = 0.15
_SAMPLE_RATE = 16000
_SHORT_FILLER_UNITS = frozenset({
    "ok", "okay", "yeah", "yes", "yep", "yup", "uh", "um", "hmm", "hm",
    "mhm", "uhhuh", "right", "sure", "ah", "oh", "mm",
    "嗯", "对", "哦", "好", "是", "行", "啊", "呃", "好的", "对对", "嗯嗯", "是的",
})


def _normalize_repetition_unit(value: str) -> str:
    chars = []
    for ch in (value or "").lower():
        category = unicodedata.category(ch)
        if category and category[0] not in ("P", "Z", "S", "C"):
            chars.append(ch)
    return "".join(chars)


def _is_short_filler(unit: str) -> bool:
    return unit in _SHORT_FILLER_UNITS or len(unit) <= 1


def _is_number_only(value: str) -> bool:
    return bool(_NUMBER_ONLY_RE.fullmatch((value or "").strip()))


def _audio_span_levels(
    samples,
    start: float,
    end: float,
    sample_rate: int = _SAMPLE_RATE,
    pad_left: float = _SEGMENT_SILENCE_PAD_SECONDS,
    pad_right: float = _SEGMENT_SILENCE_PAD_SECONDS,
) -> tuple[float, float] | None:
    total = len(samples)
    if (
        total == 0
        or sample_rate <= 0
        or not (math.isfinite(start) and math.isfinite(end))
        or end < start
    ):
        return None
    lo = max(0, int(math.floor((start - max(0.0, pad_left)) * sample_rate)))
    hi = min(total, int(math.ceil((end + max(0.0, pad_right)) * sample_rate)))
    if lo >= hi:
        return None
    window = samples[lo:hi]
    if hasattr(window, "dtype"):
        import numpy as np

        if window.size == 0 or not bool(np.all(np.isfinite(window))):
            return None
        peak = float(np.max(np.abs(window)))
        rms = float(np.sqrt(np.mean(np.square(window, dtype=np.float64))))
        return peak, rms
    if not window:
        return None
    peak = 0.0
    sum_sq = 0.0
    for sample in window:
        val = float(sample)
        if not math.isfinite(val):
            return None
        abs_val = abs(val)
        if abs_val > peak:
            peak = abs_val
        sum_sq += val * val
    rms = math.sqrt(sum_sq / len(window))
    return peak, rms


def is_silent_audio_span(
    samples,
    start: float,
    end: float,
    sample_rate: int = _SAMPLE_RATE,
    pad_left: float = _SEGMENT_SILENCE_PAD_SECONDS,
    pad_right: float = _SEGMENT_SILENCE_PAD_SECONDS,
) -> bool:
    levels = _audio_span_levels(samples, start, end, sample_rate, pad_left=pad_left, pad_right=pad_right)
    if levels is None:
        return False
    peak, rms = levels
    return peak <= _SEGMENT_SILENCE_PEAK and rms <= _SEGMENT_SILENCE_RMS


def _is_dense_run(segments: list[dict], positions: list[int], max_avg_step: float = 1.5) -> bool:
    if len(positions) < 2:
        return False
    span = segments[positions[-1]]["start"] - segments[positions[0]]["start"]
    return span / (len(positions) - 1) <= max_avg_step


def _find_repetition_runs(
    indexed_units: list[tuple[int, str]],
    min_single: int = 6,
    min_cycle_repeats: int = 4,
    segments: list[dict] | None = None,
) -> list[list[int]]:
    """Return lists of original indices forming repeated runs (period 1, 2, or 3)."""
    runs: list[list[int]] = []
    count = len(indexed_units)
    if count < min(min_single, 2 * min_cycle_repeats):
        return runs

    # Period 1: consecutive identical units
    idx = 0
    while idx < count:
        unit = indexed_units[idx][1]
        end = idx + 1
        while end < count and indexed_units[end][1] == unit:
            end += 1
        length = end - idx
        if length >= min_single:
            positions = [indexed_units[pos][0] for pos in range(idx, end)]
            if _is_short_filler(unit) and segments is not None:
                # Allow natural backchanneling spaced several seconds apart in single-speaker tracks.
                if length >= max(8, min_single) or _is_dense_run(segments, positions):
                    runs.append(positions)
            else:
                runs.append(positions)
        idx = end

    # Period 2 and 3: alternating cycles
    for period in (2, 3):
        needed = period * min_cycle_repeats
        if count < needed:
            continue
        start = 0
        while start <= count - needed:
            pattern = [indexed_units[start + offset][1] for offset in range(period)]
            if len(set(pattern)) == 1:
                start += 1
                continue
            repeats = 1
            pos = start + period
            while pos + period <= count and [indexed_units[pos + offset][1] for offset in range(period)] == pattern:
                repeats += 1
                pos += period
            if repeats >= min_cycle_repeats:
                positions = [indexed_units[p][0] for p in range(start, pos)]
                all_fillers = all(_is_short_filler(u) for u in pattern)
                if all_fillers and segments is not None:
                    if repeats >= max(6, min_cycle_repeats) or _is_dense_run(segments, positions):
                        runs.append(positions)
                else:
                    runs.append(positions)
                start = pos
            else:
                start += 1
    return runs


def _has_sequence_repetition(
    units: list[str],
    min_single: int = 6,
    min_cycle_repeats: int = 4,
    segments: list[dict] | None = None,
) -> bool:
    indexed = [(i, u) for i, u in enumerate(units) if u]
    if len(indexed) < min(min_single, 2 * min_cycle_repeats):
        return False
    return bool(_find_repetition_runs(indexed, min_single=min_single, min_cycle_repeats=min_cycle_repeats, segments=segments))


def has_repetition_loop(segments: list[dict], text: str) -> bool:
    if segments:
        segment_units = [
            "" if _is_number_only(item.get("text", "")) else _normalize_repetition_unit(item.get("text", ""))
            for item in segments
        ]
        if _has_sequence_repetition(segment_units, min_single=8, min_cycle_repeats=5, segments=segments):
            return True
        # Catch pure-punctuation / symbol-only segment loops (e.g. "..." or "♪" x 10+).
        raw_seg_units = [(item.get("text") or "").strip() for item in segments]
        if _has_sequence_repetition(raw_seg_units, min_single=10, min_cycle_repeats=6):
            return True

    raw_lines = [line.strip() for line in (text or "").splitlines() if line.strip()]
    line_units = [_normalize_repetition_unit(line) for line in raw_lines]
    if segments:
        # When segments exist, check unsegmented line repetition only if higher than natural backchannel.
        if _has_sequence_repetition(line_units, min_single=8, min_cycle_repeats=5):
            return True
    else:
        if _has_sequence_repetition(line_units, min_single=6, min_cycle_repeats=4):
            return True
    if _has_sequence_repetition(raw_lines, min_single=10, min_cycle_repeats=6):
        return True

    sentence_units = [_normalize_repetition_unit(part) for part in _SENTENCE_SPLIT_RE.split(text or "")]
    if _has_sequence_repetition(sentence_units, min_single=8, min_cycle_repeats=5):
        return True

    # Catch comma-separated non-filler phrase loops (e.g. "这个方案，这个方案，..." x 8)
    # without triggering on short fillers like "Okay, okay, okay, okay."
    clause_units = [_normalize_repetition_unit(part) for part in _CLAUSE_SPLIT_RE.split(text or "")]
    non_filler_clauses = [u if (len(u) >= 4 and not _is_short_filler(u)) else "" for u in clause_units]
    if _has_sequence_repetition(non_filler_clauses, min_single=8, min_cycle_repeats=5):
        return True

    # Catch unpunctuated runaway loops (e.g. "hello world hello world..." x 10+).
    normalized_full = _normalize_repetition_unit(text or "")
    if len(normalized_full) >= 40 and _UNPUNCTUATED_REPEAT_RE.search(normalized_full):
        return True
    return False


def _strip_silent_unclosed_moss_tail(raw_text: str, samples, duration: float) -> str:
    """Drop an unclosed trailing `[ts][Sxx] text` when `[ts, duration]` is digital silence."""
    if len(samples) == 0 or not raw_text:
        return raw_text
    match = _MOSS_TRAILING_UNCLOSED_RE.search(raw_text)
    if not match:
        return raw_text
    try:
        tail_start = float(match.group(1))
    except ValueError:
        return raw_text
    if 0.0 <= tail_start <= duration + 0.1:
        clamped_start = min(tail_start, duration)
        if is_silent_audio_span(samples, clamped_start, duration, pad_left=0.0, pad_right=_SEGMENT_SILENCE_PAD_SECONDS):
            return raw_text[:match.start()]
    return raw_text


def filter_moss_silent_hallucinations(segments: list[dict], samples) -> tuple[list[dict], bool]:
    """Drop MOSS segments sitting on digital silence.

    Returns `(kept_segments, had_voiced_runaway_loop)` where the flag is True if a
    repeated run (period 1/2/3) repeated across >=2 sustained-speech segments before
    or while spilling into digital silence.
    """
    if not segments or len(samples) == 0:
        return segments, False

    levels: list[tuple[float, float] | None] = []
    for idx, item in enumerate(segments):
        pad_left = _SEGMENT_SILENCE_PAD_SECONDS
        pad_right = _SEGMENT_SILENCE_PAD_SECONDS
        if idx > 0:
            gap_left = item["start"] - segments[idx - 1]["end"]
            if gap_left >= 0:
                pad_left = min(pad_left, gap_left)
            else:
                pad_left = 0.0
        if idx + 1 < len(segments):
            gap_right = segments[idx + 1]["start"] - item["end"]
            if gap_right >= 0:
                pad_right = min(pad_right, gap_right)
            else:
                pad_right = 0.0
        levels.append(_audio_span_levels(samples, item["start"], item["end"], pad_left=pad_left, pad_right=pad_right))

    silent_flags = [
        (lvl is not None and lvl[0] <= _SEGMENT_SILENCE_PEAK and lvl[1] <= _SEGMENT_SILENCE_RMS)
        for lvl in levels
    ]
    sustained_flags = [
        (lvl is None or lvl[1] > _SEGMENT_SUSTAINED_SPEECH_RMS)
        for lvl in levels
    ]
    indexed_units = [
        (pos, unit)
        for pos, item in enumerate(segments)
        if (unit := _normalize_repetition_unit(item.get("text", "")))
    ]

    drop_indices: set[int] = {pos for pos, is_silent in enumerate(silent_flags) if is_silent}
    had_voiced_runaway = False
    for run_positions in _find_repetition_runs(indexed_units, min_single=8, min_cycle_repeats=5, segments=segments):
        has_any_silent = any(silent_flags[pos] for pos in run_positions)
        if not has_any_silent:
            continue
        sustained_voiced = [pos for pos in run_positions if not silent_flags[pos] and sustained_flags[pos]]
        if len(sustained_voiced) >= 2:
            had_voiced_runaway = True
            break
        # Any non-silent transient blip (or lone blip preceded by silent loop segments)
        # inside a silent hallucination run is part of the hallucination and should be dropped.
        first_pos = run_positions[0]
        for pos in run_positions:
            if not silent_flags[pos]:
                boundary_continuation = (
                    pos == first_pos
                    and pos > 0
                    and segments[pos]["start"] - segments[pos - 1]["end"] <= 0.05
                    and segments[pos - 1].get("text") != segments[pos].get("text")
                )
                if not sustained_flags[pos] or pos > first_pos or boundary_continuation:
                    drop_indices.add(pos)

    kept = [item for pos, item in enumerate(segments) if pos not in drop_indices]
    return kept, had_voiced_runaway


def is_moss_tag_only(value: str) -> bool:
    text = (value or "").strip()
    return bool(text) and bool(_MOSS_TAG_ONLY_RE.match(text))


def strip_moss_tags(value: str) -> str:
    raw = (value or "").strip()
    parts = _MOSS_HEADER_RE.split(raw)
    if len(parts) == 1:
        if is_moss_tag_only(raw) and not re.fullmatch(_MOSS_TAG_TOKEN, raw):
            return ""
        return raw

    prefix, *bodies = parts
    lines = [prefix.strip()] if prefix.strip() and not is_moss_tag_only(prefix) else []
    for body in bodies:
        if is_moss_tag_only(body):
            continue
        body = _MOSS_TRAILING_TRUNCATED_RE.sub("", body)
        body = _MOSS_TRAILING_TS_RE.sub("", body).strip()
        if body:
            lines.append(body)
    return "\n".join(lines)


def transcribe(family: str, model_path: Path, samples, duration: float) -> dict:
    if family == "qwen":
        from mlx_audio.stt import load

        model = load(str(model_path))
        # Swift feeds at most 30 seconds per call. A full decoder budget here
        # is a truncated/possibly looping transcript, not successful completion.
        max_tokens = max(256, math.ceil(duration * 32))
        result = model.generate(samples, chunk_duration=30.0, batch_size=1, verbose=False,
                                max_tokens=max_tokens, repetition_penalty=1.1)
        if result.generation_tokens >= max_tokens:
            return {"error": "Qwen 生成达到上限，可能存在异常重复；此音频块未记为完成，请回听或改用其他模型。",
                    "errorCode": "decoder_exhausted",
                    "raw": json_value(result)}
        segments = normalize_segments(result.segments, duration)
        text = result.text
        if has_repetition_loop(segments, text):
            return {"error": "Qwen 输出出现异常重复；此音频块未记为完成，请回听或改用其他模型。",
                    "errorCode": "decoder_repetition",
                    "raw": json_value(result)}
        precision = "chunk"
    else:
        from moss_transcribe_diarize.inference_utils import DEFAULT_PROMPT
        from moss_transcribe_diarize.mlx.model import load_model
        from moss_transcribe_diarize.transcript_parser import parse_transcript

        model = load_model(str(model_path), strict=False)
        # MOSS also emits timestamps and speaker tokens, so reserve more
        # tokens per second than Qwen without allowing an 8192-token loop.
        max_tokens = max(512, math.ceil(duration * 64))
        result = model.generate(
            samples, prompt=DEFAULT_PROMPT, max_tokens=max_tokens, temperature=0.0,
            top_p=1.0, top_k=0, prefill_step_size=2048,
        )
        if result.generation_tokens >= max_tokens:
            return {"error": "MOSS 生成达到上限，可能存在异常重复；此音频块未记为完成，请回听或改用其他模型。",
                    "errorCode": "decoder_exhausted",
                    "raw": json_value(result)}
        cleaned_raw = _strip_silent_unclosed_moss_tail(result.text, samples, duration)
        parsed_all = [item for item in parse_transcript(cleaned_raw) if not is_moss_tag_only(item.text)]
        text = strip_moss_tags(cleaned_raw)
        all_text_parsed = "\n".join(item.text for item in parsed_all) == text
        if len(samples) > 0 and all_text_parsed:
            # Drop malformed zero-length segments sitting on digital silence so they
            # do not force a whole-chunk fallback that bypasses silence filtering.
            parsed = [
                item for item in parsed_all
                if not (
                    isinstance(getattr(item, "start", None), (int, float))
                    and isinstance(getattr(item, "end", None), (int, float))
                    and item.end <= item.start
                    and is_silent_audio_span(samples, float(item.start), float(item.start))
                )
            ]
            if len(parsed) != len(parsed_all):
                text = "\n".join(item.text for item in parsed)
        else:
            parsed = parsed_all
        segments = normalize_segments(parsed, duration)
        # The parser emits closed segments only. Publish chunk text if they
        # do not account for all speech, including an unfinished last speaker.
        if not all_text_parsed or len(segments) != len(parsed):
            segments = []
        elif segments:
            voiced_segments, had_voiced_runaway = filter_moss_silent_hallucinations(segments, samples)
            if had_voiced_runaway:
                return {"error": "MOSS 输出出现异常重复；此音频块未记为完成，请回听或改用其他模型。",
                        "errorCode": "decoder_repetition",
                        "raw": json_value(result)}
            if len(voiced_segments) != len(segments):
                segments = voiced_segments
                text = "\n".join(item["text"] for item in segments)
        if has_repetition_loop(segments, text):
            return {"error": "MOSS 输出出现异常重复；此音频块未记为完成，请回听或改用其他模型。",
                    "errorCode": "decoder_repetition",
                    "raw": json_value(result)}
        precision = "segment" if segments else "chunk"
    return {"text": text, "segments": segments, "timestampPrecision": precision, "raw": json_value(result)}


def write_json(path: Path, value: dict) -> None:
    descriptor, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as output:
            json.dump(value, output, ensure_ascii=False, allow_nan=False)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def process_statistics() -> dict:
    usage = resource.getrusage(resource.RUSAGE_SELF)
    return {
        "scope": "runner-process",
        "cpuSeconds": usage.ru_utime + usage.ru_stime,
        "peakResidentBytes": int(usage.ru_maxrss) * (1 if sys.platform == "darwin" else 1024),
    }


def main() -> int:
    _owner_lease = retain_owner_lease()
    parser = argparse.ArgumentParser(description="离线执行单个本地转写模型；输入由 MeetingTape 转换为单声道 16 kHz PCM WAV。")
    parser.add_argument("--model-type", choices=("qwen", "moss"), required=True)
    parser.add_argument("--model", type=absolute_path, required=True)
    parser.add_argument("--audio", type=absolute_path, required=True)
    parser.add_argument("--output", type=absolute_path, required=True)
    args = parser.parse_args()
    if not args.model.is_dir() or not (args.model / "config.json").is_file():
        raise ValueError("本地模型目录无效；请先安装并完成验证")
    if args.output.resolve() == args.audio.resolve() or args.output.resolve().is_relative_to(args.model.resolve()):
        raise ValueError("结果不能覆盖输入录音或模型文件")
    for key in ("HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE", "HF_DATASETS_OFFLINE"):
        os.environ[key] = "1"
    os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
    os.environ["DO_NOT_TRACK"] = "1"
    try:
        samples, duration = read_pcm(args.audio)
        result = transcribe(args.model_type, args.model.resolve(), samples, duration)
    except Exception as error:
        write_json(args.output, {"statistics": process_statistics(), "error": str(error)})
        raise
    result["statistics"] = process_statistics()
    write_json(args.output, result)
    if "error" in result:
        print(result["error"], file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"本地转写失败：{error}", file=sys.stderr)
        raise SystemExit(1)
