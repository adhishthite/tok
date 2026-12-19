#!/usr/bin/env python3
# Copyright 2026 Adhish Thite
# SPDX-License-Identifier: Apache-2.0

"""Summarize latency harness runs (build/harness/runs/*.jsonl) by arm.

Latency uses every turn with a settled result. Headline word accuracy is pooled
(total word errors over total reference words) over English clips only;
code-switched and other-language clips vary legitimately in script and spelling,
so they are reported per language, with the share of transcripts that came back
romanized for a native-script reference. Each non-baseline arm is also compared with baseline
on paired turns: the same round and block position, so the same clip, gap, lead, and
tail. The confidence interval is a seeded bootstrap of the median paired difference.

Every row is one key press, so refused presses (busy_press, rejected_press) stay in the
denominators. Analyzer runs (mode "analyze") have no clip and get their own table.
"""

from __future__ import annotations

import argparse
import json
import random
import statistics
import sys
import unicodedata
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUNS = ROOT / "build" / "harness" / "runs"
BASELINE = "baseline"


def load(paths: list[Path]) -> list[dict]:
    rows = []
    for path in paths:
        for line in path.read_text().splitlines():
            if line.strip():
                rows.append(json.loads(line))
    return rows


def percentile(values: list[float], fraction: float) -> float | None:
    if not values:
        return None
    ordered = sorted(values)
    index = min(len(ordered) - 1, max(0, round(fraction * (len(ordered) - 1))))
    return ordered[index]


def median(values: list[float]) -> float | None:
    return statistics.median(values) if values else None


def numbers(rows: list[dict], key: str) -> list[float]:
    return [r[key] for r in rows if isinstance(r.get(key), (int, float))]


def settled(rows: list[dict]) -> list[dict]:
    return [r for r in rows if r.get("outcome") == "success"]


def is_english(row: dict) -> bool:
    return row.get("language", "en") == "en" and not row.get("code_switch")


def latin_share(text: str) -> float:
    letters = [ch for ch in text or "" if ch.isalpha()]
    if not letters:
        return 0.0
    return sum("LATIN" in unicodedata.name(ch, "") for ch in letters) / len(letters)


def romanized(row: dict) -> bool:
    return latin_share(row.get("hypothesis")) > 0.5 > latin_share(row.get("reference"))


def pooled_wer(rows: list[dict], english_only: bool = True) -> float | None:
    scored = [r for r in rows if r.get("accuracy") and (is_english(r) or not english_only)]
    words = sum(r["accuracy"]["reference_words"] for r in scored)
    if not words:
        return None
    errors = sum(r["accuracy"]["wer"] * r["accuracy"]["reference_words"] for r in scored)
    return errors / words


def miss_rate(rows: list[dict], key: str) -> float | None:
    scored = [r for r in rows if r.get("accuracy") and is_english(r)]
    if not scored:
        return None
    return sum(not r["accuracy"][key] for r in scored) / len(scored)


def metered_share(rows: list[dict]) -> float | None:
    """Successful turns whose token counts came from the API, over all successful turns. None
    for runs older than the field, which is not the same as none metered."""
    ok = settled(rows)
    if not any("tokens_metered" in r for r in ok):
        return None
    return sum(r.get("tokens_metered") is True for r in ok) / len(ok)


def arm_summary(rows: list[dict]) -> dict:
    ok = settled(rows)
    finalize = [r for r in ok if r.get("finalize_exit")]
    outcomes = _count(r.get("outcome") or "-" for r in rows)
    refused = {name: outcomes.get(name, 0) for name in REFUSED_OUTCOMES}
    return {
        "turns": len(rows),
        "success": len(ok),
        "outcomes": dict(sorted(outcomes.items())),
        **refused,
        "accepted": len(rows) - sum(refused.values()),
        "success_share": len(ok) / len(rows) if rows else None,
        "tokens_metered_share": metered_share(rows),
        "input_tokens_median": median(numbers(ok, "input_tokens")),
        "output_tokens_median": median(numbers(ok, "output_tokens")),
        "total_median": median(numbers(ok, "total_ms")),
        "total_p95": percentile(numbers(ok, "total_ms"), 0.95),
        "roundtrip_median": median(numbers(ok, "roundtrip_ms")),
        "finalize_median": median(numbers(ok, "capture_finalize_ms")),
        "finalize_cap_share": (
            sum(r["finalize_exit"] == "cap" for r in finalize) / len(finalize) if finalize else None
        ),
        "capture_start_median": median(numbers(rows, "capture_start_ms")),
        "capture_start_p95": percentile(numbers(rows, "capture_start_ms"), 0.95),
        "warm_share": _share(rows, "mic_state_at_keydown", "warm"),
        "pooled_wer": pooled_wer(ok),
        "first_word_miss": miss_rate(ok, "first_word_hit"),
        "last_word_miss": miss_rate(ok, "last_word_hit"),
        "ambient_median": median(numbers(rows, "ambient_db")),
    }


def _count(values) -> dict:
    counts: dict = {}
    for value in values:
        counts[value] = counts.get(value, 0) + 1
    return counts


def _share(rows: list[dict], key: str, value: str) -> float | None:
    known = [r for r in rows if r.get(key)]
    return sum(r[key] == value for r in known) / len(known) if known else None


def pair_key(row: dict) -> tuple:
    return (row["run_id"], row["round"], row["turn_in_block"])


def baseline_for(arm: str) -> str:
    """The baseline arm in the same mode: 'x [direct]' pairs with 'baseline [direct]'."""
    return BASELINE + arm[arm.index(" ["):] if " [" in arm else BASELINE


def paired_deltas(rows: list[dict], arm: str, metric: str) -> list[float]:
    reference = baseline_for(arm)
    base = {
        pair_key(r): r for r in rows if r["arm"] == reference and r.get("outcome") == "success"
    }
    deltas = []
    for row in rows:
        if row["arm"] != arm or row.get("outcome") != "success":
            continue
        other = base.get(pair_key(row))
        if other and isinstance(row.get(metric), (int, float)) and isinstance(
            other.get(metric), (int, float)
        ):
            deltas.append(row[metric] - other[metric])
    return deltas


def bootstrap_median_ci(values: list[float], resamples: int = 2000, seed: int = 38):
    if len(values) < 5:
        return None
    rng = random.Random(seed)
    medians = sorted(
        statistics.median(rng.choices(values, k=len(values))) for _ in range(resamples)
    )
    return medians[int(0.025 * resamples)], medians[int(0.975 * resamples) - 1]


def split_modes(rows: list[dict]) -> list[dict]:
    """Direct rows (parallel sockets, no capture) and acoustic rows (serial, real
    microphone) measure different things, so a report spanning both labels each arm
    with its mode instead of pooling them."""
    if len({r.get("mode", "acoustic") for r in rows}) < 2:
        return rows
    return [{**r, "arm": f"{r['arm']} [{r.get('mode', 'acoustic')}]"} for r in rows]


def analyzer_summary(rows: list[dict]) -> dict:
    sent = [r for r in rows if r.get("outcome") != "offline"]
    judged = [r for r in sent if r.get("schema_valid") is not None]
    return {
        "models": sorted({r["model"] for r in rows if r.get("model")}),
        "runs": len(rows),
        "sent": len(sent),
        "success": len(settled(rows)),
        "outcomes": dict(sorted(_count(r.get("outcome") or "-" for r in rows).items())),
        "prepare_median": median(numbers(rows, "prepare_ms")),
        "request_median": median(numbers(settled(rows), "roundtrip_ms")),
        "request_p95": percentile(numbers(settled(rows), "roundtrip_ms"), 0.95),
        "schema_valid_share": (
            sum(r["schema_valid"] is True for r in judged) / len(judged) if judged else None
        ),
        "vocabulary_median": median(numbers(rows, "vocabulary_count")),
        "replacement_median": median(numbers(rows, "replacement_count")),
        "accepted_median": median(numbers(rows, "accepted_count")),
        "input_tokens_median": median(numbers(rows, "input_tokens")),
        "output_tokens_median": median(numbers(rows, "output_tokens")),
        "tokens_metered_share": metered_share(rows),
    }


def build_report(rows: list[dict]) -> dict:
    runs = sorted({r["run_id"] for r in rows})
    analyses = [r for r in rows if r.get("mode") == "analyze"]
    rows = split_modes([r for r in rows if r.get("mode") != "analyze"])
    arms = sorted({r["arm"] for r in rows}, key=lambda a: (not a.startswith(BASELINE), a))
    report = {
        "runs": runs,
        "modes": sorted({r.get("mode", "acoustic") for r in rows}),
        "analyzer": {
            arm: analyzer_summary([r for r in analyses if r["arm"] == arm])
            for arm in sorted({r["arm"] for r in analyses}, key=lambda a: (a != BASELINE, a))
        },
        "arms": {arm: arm_summary([r for r in rows if r["arm"] == arm]) for arm in arms},
        "capture_start_by_state": {},
        "by_socket_state": {},
        "paired": {},
        "wer_by_tts_model": {},
        "wer_by_accent": {},
        "by_language": {},
        "by_length": {},
    }
    for arm in arms:
        for state in ("warm", "cold"):
            subset = [
                r for r in rows if r["arm"] == arm and r.get("mic_state_at_keydown") == state
            ]
            if subset:
                values = numbers(subset, "capture_start_ms")
                report["capture_start_by_state"][f"{arm}/{state}"] = {
                    "n": len(values),
                    "median": median(values),
                    "p95": percentile(values, 0.95),
                }
        in_arm = [r for r in rows if r["arm"] == arm and r.get("socket_state_at_keydown")]
        for state, count in sorted(_count(r["socket_state_at_keydown"] for r in in_arm).items()):
            done = settled([r for r in in_arm if r["socket_state_at_keydown"] == state])
            report["by_socket_state"][f"{arm}/{state}"] = {
                "turns": count,
                "share": count / len(in_arm),
                "success": len(done),
                "total_median": median(numbers(done, "total_ms")),
                "roundtrip_median": median(numbers(done, "roundtrip_ms")),
            }
        if arm == baseline_for(arm):
            continue
        for metric in ("total_ms", "capture_start_ms", "capture_finalize_ms", "roundtrip_ms"):
            deltas = paired_deltas(rows, arm, metric)
            if deltas:
                report["paired"][f"{arm}/{metric}"] = {
                    "pairs": len(deltas),
                    "median_delta": median(deltas),
                    "ci95": bootstrap_median_ci(deltas),
                }
    modes = report["modes"]
    for mode in modes:
        in_mode = [r for r in rows if r.get("mode", "acoustic") == mode]
        prefix = f"[{mode}] " if len(modes) > 1 else ""
        add_aggregates(report, in_mode, prefix)
    return report


def add_aggregates(report: dict, rows: list[dict], prefix: str) -> None:
    """Language, length, TTS-model, and accent tables for one harness mode. Direct and
    acoustic rows are never pooled: their round trips and WER measure different setups."""
    ok = settled(rows)
    for language in sorted({r.get("language", "en") for r in rows}):
        for switched in (False, True):
            subset = [r for r in rows if r.get("language", "en") == language
                      and bool(r.get("code_switch")) == switched]
            if not subset:
                continue
            done = settled(subset)
            label = f"{language}+code-switch" if switched else language
            report["by_language"][prefix + label] = {
                "turns": len(subset),
                "success": len(done),
                "total_median": median(numbers(done, "total_ms")),
                "roundtrip_median": median(numbers(done, "roundtrip_ms")),
                "pooled_wer": pooled_wer(done, english_only=False),
                "romanized_share": (
                    sum(romanized(r) for r in done) / len(done) if done else None
                ),
            }
    for label, low, high in LENGTH_BUCKETS:
        subset = [r for r in ok if low <= (r.get("clip_speech_s") or 0) < high]
        if subset:
            report["by_length"][prefix + label] = {
                "turns": len(subset),
                "total_median": median(numbers(subset, "total_ms")),
                "total_p95": percentile(numbers(subset, "total_ms"), 0.95),
                "roundtrip_median": median(numbers(subset, "roundtrip_ms")),
                "finalize_median": median(numbers(subset, "capture_finalize_ms")),
                "pooled_wer": pooled_wer(subset),
            }
    ok = [r for r in ok if is_english(r)]
    for key, target in (("tts_model", "wer_by_tts_model"), ("accent", "wer_by_accent")):
        for value in sorted({r.get(key) for r in ok if r.get(key)}):
            subset = [r for r in ok if r.get(key) == value]
            report[target][prefix + value] = {
                "turns": len(subset), "pooled_wer": pooled_wer(subset)
            }


# Key presses the engine refused before a turn began.
REFUSED_OUTCOMES = ("busy_press", "rejected_press")
LENGTH_BUCKETS = (("<5s", 0, 5), ("5-15s", 5, 15), ("15-30s", 15, 30), ("30s+", 30, 1e9))


def fmt(value, digits: int = 0, percent: bool = False) -> str:
    if value is None:
        return "-"
    if percent:
        return f"{value * 100:.1f}%"
    return f"{value:.{digits}f}"


def table(headers: list[str], rows: list[list[str]]) -> str:
    widths = [max(len(h), *(len(r[i]) for r in rows)) if rows else len(h)
              for i, h in enumerate(headers)]
    lines = ["  ".join(h.ljust(w) for h, w in zip(headers, widths)),
             "  ".join("-" * w for w in widths)]
    lines += ["  ".join(c.ljust(w) for c, w in zip(row, widths)) for row in rows]
    return "\n".join("  " + line for line in lines)


def render(report: dict) -> str:
    modes = report["modes"] + (["analyze"] if report["analyzer"] else [])
    out = [f"Tok harness report: {len(report['runs'])} run(s), mode {', '.join(modes)}"]
    if report["analyzer"]:
        out += ["", "Vocabulary analyzer by arm:", table(
            ["arm", "model", "runs", "sent", "ok", "prepare", "request med", "request p95",
             "schema ok", "vocab", "rules", "accepted", "in tok", "out tok", "metered"],
            [[a, ",".join(s["models"]), str(s["runs"]), str(s["sent"]), str(s["success"]),
              fmt(s["prepare_median"], 1), fmt(s["request_median"]), fmt(s["request_p95"]),
              fmt(s["schema_valid_share"], percent=True), fmt(s["vocabulary_median"]),
              fmt(s["replacement_median"]), fmt(s["accepted_median"]),
              fmt(s["input_tokens_median"]), fmt(s["output_tokens_median"]),
              fmt(s["tokens_metered_share"], percent=True)]
             for a, s in report["analyzer"].items()])]
    if not report["arms"]:
        return "\n".join(out) + "\n"
    if "rest" in report["modes"]:
        out.append("REST rows send the whole clip in one request: round trip includes the upload "
                   "and any rate-limit wait.")
    if "direct" in report["modes"]:
        out.append("Direct rows stream audio straight to the Live client: no capture start, "
                   "no capture tail, no total; compare round trip.")
    out.append("")
    arms = report["arms"]
    out.append("Latency by arm (settled turns):")
    out.append(table(
        ["arm", "turns", "ok", "total med", "total p95", "roundtrip", "finalize", "cap %",
         "start med", "start p95", "warm %", "ambient"],
        [[a, str(s["turns"]), str(s["success"]), fmt(s["total_median"]), fmt(s["total_p95"]),
          fmt(s["roundtrip_median"]), fmt(s["finalize_median"]),
          fmt(s["finalize_cap_share"], percent=True), fmt(s["capture_start_median"]),
          fmt(s["capture_start_p95"]), fmt(s["warm_share"], percent=True),
          fmt(s["ambient_median"], 1)] for a, s in arms.items()]))
    out.append("")
    out.append("Presses and token metering by arm (metered: of successful turns):")
    out.append(table(
        ["arm", "presses", "busy", "rejected", "accepted", "ok", "ok %", "metered", "in tok",
         "out tok"],
        [[a, str(s["turns"]), str(s["busy_press"]), str(s["rejected_press"]), str(s["accepted"]),
          str(s["success"]), fmt(s["success_share"], percent=True),
          fmt(s["tokens_metered_share"], percent=True), fmt(s["input_tokens_median"]),
          fmt(s["output_tokens_median"])] for a, s in arms.items()]))
    out.append("")
    if report["by_socket_state"]:
        out.append("By Live socket state at key-down:")
        out.append(table(
            ["arm/state", "turns", "share", "ok", "total med", "roundtrip"],
            [[k, str(v["turns"]), fmt(v["share"], percent=True), str(v["success"]),
              fmt(v["total_median"]), fmt(v["roundtrip_median"])]
             for k, v in report["by_socket_state"].items()]))
        out.append("")
    out.append("Word accuracy by arm (pooled, English clips only):")
    out.append(table(
        ["arm", "WER", "first word missed", "last word missed", "outcomes"],
        [[a, fmt(s["pooled_wer"], percent=True), fmt(s["first_word_miss"], percent=True),
          fmt(s["last_word_miss"], percent=True),
          " ".join(f"{k}={v}" for k, v in s["outcomes"].items())] for a, s in arms.items()]))
    out.append("")
    out.append("Capture start by microphone state at key-down:")
    out.append(table(
        ["arm/state", "n", "median", "p95"],
        [[k, str(v["n"]), fmt(v["median"]), fmt(v["p95"])]
         for k, v in report["capture_start_by_state"].items()]))
    if report["paired"]:
        out.append("")
        out.append("Paired against baseline (same clip, gap, lead, tail; arm minus baseline, ms):")
        out.append(table(
            ["arm/metric", "pairs", "median delta", "95% CI"],
            [[k, str(v["pairs"]), fmt(v["median_delta"]),
              "-" if not v["ci95"] else f"{v['ci95'][0]:.0f} to {v['ci95'][1]:.0f}"]
             for k, v in report["paired"].items()]))
    out.append("")
    if report["by_language"]:
        out.append("By language (all arms; WER in the reference script):")
        out.append(table(
            ["language", "turns", "ok", "total med", "roundtrip", "WER", "romanized"],
            [[k, str(v["turns"]), str(v["success"]), fmt(v["total_median"]),
              fmt(v["roundtrip_median"]),
              fmt(v["pooled_wer"], percent=True), fmt(v["romanized_share"], percent=True)]
             for k, v in report["by_language"].items()]))
        out.append("")
    if report["by_length"]:
        out.append("By speech length (all arms, settled turns):")
        out.append(table(
            ["length", "turns", "total med", "total p95", "roundtrip", "finalize", "WER"],
            [[k, str(v["turns"]), fmt(v["total_median"]), fmt(v["total_p95"]),
              fmt(v["roundtrip_median"]), fmt(v["finalize_median"]),
              fmt(v["pooled_wer"], percent=True)] for k, v in report["by_length"].items()]))
        out.append("")
    out.append("Pooled WER by TTS model and accent (English clips, all arms):")
    out.append(table(
        ["group", "turns", "WER"],
        [[k, str(v["turns"]), fmt(v["pooled_wer"], percent=True)]
         for k, v in {**report["wer_by_tts_model"], **report["wer_by_accent"]}.items()]))
    return "\n".join(out) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--run", action="append", help="run id (repeatable); default all runs")
    parser.add_argument("--min-turns", type=int, default=0,
                        help="skip runs with fewer turns (drops smoke runs)")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    paths = (
        [RUNS / f"{run}.jsonl" for run in args.run] if args.run else sorted(RUNS.glob("*.jsonl"))
    )
    missing = [p for p in paths if not p.exists()]
    if missing:
        sys.exit(f"missing run file: {missing[0]}")
    rows = []
    for path in paths:
        run_rows = load([path])
        if len(run_rows) >= args.min_turns:
            rows.extend(run_rows)
    if not rows:
        sys.exit("no harness rows found")
    report = build_report(rows)
    print(json.dumps(report, indent=2) if args.json else render(report), end="")
    return 0


if __name__ == "__main__":
    sys.exit(main())
