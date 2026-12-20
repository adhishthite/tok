# Copyright 2026 Adhish Thite
# SPDX-License-Identifier: Apache-2.0

import io
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Scripts"))

import harness_clips  # noqa: E402
import harness_report  # noqa: E402


def row(arm, round_, position, total, start, wer=0.0, words=10, **extra):
    return {
        "run_id": "r1", "round": round_, "turn_in_block": position, "arm": arm,
        "outcome": "success", "total_ms": total, "capture_start_ms": start,
        "accuracy": {"wer": wer, "reference_words": words, "first_word_hit": True,
                     "last_word_hit": wer == 0.0},
        **extra,
    }


class HarnessReportTests(unittest.TestCase):
    def test_pooled_wer_weights_by_reference_words(self):
        rows = [row("baseline", 0, 0, 500, 200, wer=1.0, words=2),
                row("baseline", 0, 1, 500, 200, wer=0.0, words=18)]
        self.assertAlmostEqual(harness_report.pooled_wer(rows), 2 / 20)

    def test_code_switched_clips_do_not_count_toward_wer(self):
        rows = [row("baseline", 0, 0, 500, 200, wer=1.0, code_switch=True),
                row("baseline", 0, 1, 500, 200, wer=0.0)]
        self.assertEqual(harness_report.pooled_wer(rows), 0.0)

    def test_other_languages_stay_out_of_the_headline_wer(self):
        rows = [row("baseline", 0, 0, 500, 200, wer=1.0, language="mr"),
                row("baseline", 0, 1, 500, 200, wer=0.0)]
        self.assertEqual(harness_report.pooled_wer(rows), 0.0)
        self.assertEqual(harness_report.pooled_wer(rows, english_only=False), 0.5)

    def test_romanized_transcript_of_devanagari_is_flagged(self):
        self.assertTrue(harness_report.romanized(
            {"reference": "मी थोड्या वेळात पोहोचतो.", "hypothesis": "Mi thodya velat pohochto."}))
        self.assertFalse(harness_report.romanized(
            {"reference": "मी थोड्या वेळात पोहोचतो.", "hypothesis": "मी थोड्या वेळात पोहोचतो."}))

    def test_paired_deltas_match_round_and_position(self):
        rows = [row("baseline", 0, 0, 600, 200), row("baseline", 0, 1, 700, 210),
                row("warm90", 0, 0, 550, 3), row("warm90", 0, 1, 690, 2),
                row("warm90", 1, 0, 100, 1)]
        self.assertEqual(sorted(harness_report.paired_deltas(rows, "warm90", "total_ms")),
                         [-50, -10])

    def test_direct_and_acoustic_rows_are_not_pooled(self):
        rows = [row("baseline", 0, i, 600, 200, run_id="a", mode="acoustic") for i in range(6)]
        rows += [row("baseline", 0, i, None, None, run_id="d", mode="direct",
                     roundtrip_ms=400) for i in range(6)]
        rows += [row("flush0", 0, i, None, None, run_id="d", mode="direct",
                     roundtrip_ms=320) for i in range(6)]
        report = harness_report.build_report(rows)
        self.assertEqual(set(report["arms"]),
                         {"baseline [acoustic]", "baseline [direct]", "flush0 [direct]"})
        self.assertEqual(report["paired"]["flush0 [direct]/roundtrip_ms"]["median_delta"], -80)
        self.assertEqual(set(report["by_language"]), {"[acoustic] en", "[direct] en"})

    def test_unsettled_turns_are_not_paired(self):
        rows = [row("baseline", 0, 0, 600, 200), {**row("aligned", 0, 0, 400, 200),
                                                   "outcome": "empty"}]
        self.assertEqual(harness_report.paired_deltas(rows, "aligned", "total_ms"), [])

    def test_report_renders_with_every_section(self):
        rows = [row("baseline", 0, i, 600 + i, 200, mic_state_at_keydown="cold")
                for i in range(6)]
        rows += [row("warm90", 0, i, 590 + i, 3, mic_state_at_keydown="warm") for i in range(6)]
        text = harness_report.render(harness_report.build_report(rows))
        for heading in ("Latency by arm", "Word accuracy", "Capture start", "Paired against"):
            self.assertIn(heading, text)


    def test_metered_share_counts_unreported_successes(self):
        rows = [row("baseline", 0, 0, 500, 200, tokens_metered=True, input_tokens=100),
                row("baseline", 0, 1, 500, 200, tokens_metered=False),
                row("baseline", 0, 2, 500, 200),
                row("baseline", 0, 3, 500, 200, tokens_metered=True, input_tokens=200),
                {**row("baseline", 0, 4, 500, 200, tokens_metered=True), "outcome": "error"}]
        summary = harness_report.arm_summary(rows)
        self.assertEqual(summary["tokens_metered_share"], 2 / 4)
        self.assertEqual(summary["input_tokens_median"], 150)

    def test_runs_without_the_metering_field_report_nothing(self):
        self.assertIsNone(harness_report.metered_share([row("baseline", 0, 0, 500, 200)]))
        self.assertIsNone(harness_report.metered_share([]))

    def test_refused_presses_stay_in_the_denominator(self):
        rows = [row("baseline", 0, 0, 500, 200), row("baseline", 0, 1, 500, 200)]
        rows += [{"run_id": "r1", "round": 0, "turn_in_block": i, "arm": "baseline",
                  "outcome": outcome}
                 for i, outcome in enumerate(("busy_press", "busy_press", "rejected_press",
                                              "no_record"), 2)]
        report = harness_report.build_report(rows)
        summary = report["arms"]["baseline"]
        self.assertEqual(summary["turns"], 6)
        self.assertEqual((summary["busy_press"], summary["rejected_press"]), (2, 1))
        self.assertEqual(summary["accepted"], 3)
        self.assertAlmostEqual(summary["success_share"], 2 / 6)
        self.assertIn("Presses and token metering", harness_report.render(report))

    def test_parked_turns_get_their_own_socket_state_row(self):
        rows = [row("baseline", 0, 0, 450, 200, socket_state_at_keydown="ready"),
                row("baseline", 0, 1, 800, 200, socket_state_at_keydown="parked"),
                row("baseline", 0, 2, 900, 200, socket_state_at_keydown="parked"),
                {**row("baseline", 0, 3, None, 200, socket_state_at_keydown="parked"),
                 "outcome": "error"},
                row("baseline", 0, 4, 450, 200)]
        report = harness_report.build_report(rows)
        parked = report["by_socket_state"]["baseline/parked"]
        self.assertEqual((parked["turns"], parked["success"]), (3, 2))
        self.assertEqual(parked["share"], 3 / 4)
        self.assertEqual(parked["total_median"], 850)
        self.assertIn("baseline/parked", harness_report.render(report))

    def test_rest_rows_are_labelled_apart_from_direct_rows(self):
        rows = [row("baseline", 0, 0, None, None, run_id=mode, mode=mode, roundtrip_ms=ms)
                for mode, ms in (("direct", 400), ("rest", 900))]
        report = harness_report.build_report(rows)
        self.assertEqual(set(report["arms"]), {"baseline [direct]", "baseline [rest]"})
        self.assertIn("REST rows send", harness_report.render(report))

    def test_analyzer_rows_get_their_own_table(self):
        def analysis(arm, outcome="success", **extra):
            return {"run_id": "a1", "arm": arm, "round": 0, "turn_in_block": 0, "mode": "analyze",
                    "model": f"model-{arm}", "outcome": outcome, "prepare_ms": 4.0, **extra}

        rows = [
            analysis("baseline", roundtrip_ms=2000, schema_valid=True, vocabulary_count=4,
                     replacement_count=2, accepted_count=5, input_tokens=900, output_tokens=80,
                     tokens_metered=True),
            analysis("baseline", "invalid_response", roundtrip_ms=9000, schema_valid=False),
            analysis("baseline", "http_error", roundtrip_ms=50),
            analysis("analyze-helium", "offline"),
        ]
        report = harness_report.build_report(rows)
        self.assertEqual(report["arms"], {})
        baseline = report["analyzer"]["baseline"]
        self.assertEqual((baseline["sent"], baseline["success"]), (3, 1))
        self.assertEqual(baseline["schema_valid_share"], 0.5)
        self.assertEqual(baseline["request_median"], 2000)
        self.assertEqual(baseline["tokens_metered_share"], 1.0)
        offline = report["analyzer"]["analyze-helium"]
        self.assertEqual((offline["sent"], offline["prepare_median"]), (0, 4.0))
        self.assertIn("Vocabulary analyzer by arm", harness_report.render(report))
        mixed = harness_report.build_report(rows + [row("baseline", 0, 0, 500, 200)])
        self.assertEqual(mixed["arms"]["baseline"]["turns"], 1)


class ValidatorModelTests(unittest.TestCase):
    """The clip validator never follows GEMINI_MODEL, which names a speech-to-text model."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        environment = mock.patch.dict(os.environ, {"GEMINI_MODEL": "gemini-transcribe-1"})
        environment.start()
        self.addCleanup(environment.stop)
        os.environ.pop("HARNESS_VALIDATOR_MODEL", None)
        root = mock.patch.object(harness_clips, "ROOT", self.root)
        root.start()
        self.addCleanup(root.stop)

    def write_env(self, text):
        (self.root / ".env").write_text(text)

    def test_gemini_model_is_ignored(self):
        self.write_env("GEMINI_MODEL=gemini-transcribe-1\n")
        self.assertEqual(harness_clips.validator_model(), "gemini-helium")

    def test_flag_then_environment_then_env_file(self):
        self.write_env("HARNESS_VALIDATOR_MODEL=from-file\n")
        self.assertEqual(harness_clips.validator_model(), "from-file")
        with mock.patch.dict(os.environ, {"HARNESS_VALIDATOR_MODEL": "from-environment"}):
            self.assertEqual(harness_clips.validator_model(), "from-environment")
            self.assertEqual(harness_clips.validator_model("from-flag"), "from-flag")

    def test_a_speech_to_text_model_is_refused(self):
        with self.assertRaises(SystemExit):
            harness_clips.validator_model("gemini-transcribe-1")

    def test_main_hands_the_pinned_model_to_every_clip(self):
        self.write_env("GEMINI_MODEL=gemini-transcribe-1\n")
        used = []

        def build(clip, key, model, attempts):
            used.append(model)
            raise RuntimeError("no network in tests")

        out = self.root / "clips"
        with mock.patch.object(harness_clips, "build_clip", build), \
                mock.patch.object(harness_clips, "api_key", lambda: "fixture"), \
                mock.patch.object(harness_clips, "OUT", out), redirect_stdout(io.StringIO()):
            harness_clips.main(["--limit", "1"])
            harness_clips.main(["--limit", "1", "--validator-model", "gemini-4-hydrogen"])
        self.assertEqual(used, ["gemini-helium", "gemini-4-hydrogen"])

    def test_temperature_is_left_out_for_gemini_4(self):
        for model in ("gemini-helium", "gemini-4-hydrogen"):
            body = harness_clips.validation_body(model, b"x")
            self.assertNotIn("temperature", body.get("generationConfig", {}))
        self.assertEqual(
            harness_clips.validation_body("gemini-3.5-flash-lite", b"x")["generationConfig"],
            {"temperature": 0})

    def test_validation_requests_are_not_stored_cached_or_reasoned_over(self):
        helium = harness_clips.validation_body("gemini-helium", b"x")
        self.assertIs(helium["store"], False)
        self.assertEqual(helium["cacheControl"], {"mode": "OFF"})
        self.assertEqual(helium["generationConfig"],
                         {"thinkingConfig": {"thinkingLevel": "MINIMAL"}})
        # Other Gemini 4 models do not accept MINIMAL.
        hydrogen = harness_clips.validation_body("gemini-4-hydrogen", b"x")
        self.assertIs(hydrogen["store"], False)
        self.assertEqual(hydrogen["cacheControl"], {"mode": "OFF"})
        self.assertNotIn("generationConfig", hydrogen)
        older = harness_clips.validation_body("gemini-3.5-flash-lite", b"x")
        self.assertIs(older["store"], False)
        self.assertNotIn("cacheControl", older)

    def test_thought_parts_are_never_part_of_the_transcript(self):
        def response(parts):
            return {"candidates": [{"content": {"parts": parts}}]}

        self.assertEqual(harness_clips.validation_text(response([
            {"text": "The speaker says", "thought": True},
            {"text": "Ship "}, {"text": "it.", "thought": False}, {"thoughtSignature": "x"},
        ])), "Ship it.")
        self.assertEqual(
            harness_clips.validation_text(response([{"text": "Hmm", "thought": True}])), "")
        self.assertEqual(harness_clips.validation_text({"candidates": [{"content": {}}]}), "")

    def test_tts_stays_on_the_models_that_exist(self):
        self.assertTrue(all(m.startswith("gemini-3.8-") and m.endswith("-tts")
                            for m in harness_clips.TTS_MODELS))


class HarnessClipTests(unittest.TestCase):
    def test_word_error_rate_ignores_case_and_punctuation(self):
        self.assertEqual(harness_clips.word_error_rate("Ship it.", "ship it"), 0.0)
        self.assertEqual(harness_clips.word_error_rate("Ship it.", "Shipment."), 1.0)

    def test_speech_bounds_skip_leading_and_trailing_silence(self):
        import array
        rate = 1000
        samples = array.array("h", [0] * 200 + [8000] * 300 + [0] * 500)
        onset, offset = harness_clips.speech_bounds(samples, rate)
        self.assertEqual((onset, offset), (200, 500))

    def test_plan_alternates_tts_models(self):
        clips = harness_clips.plan([{"id": "a", "text": "one two"}], variants=4, seed=1)
        self.assertEqual([c["tts_model"] for c in clips],
                         list(harness_clips.TTS_MODELS) * 2)

    def test_adding_phrases_does_not_change_planned_clips(self):
        first = harness_clips.plan([{"id": "a", "text": "one two"}], None, 38)
        more = harness_clips.plan(
            [{"id": "a", "text": "one two"}, {"id": "b", "text": "x", "language": "hi"}],
            None, 38)
        self.assertEqual(first, more[: len(first)])

    def test_devanagari_words_are_not_split_at_vowel_signs(self):
        self.assertEqual(harness_clips.normalize_words("मी थोड्या वेळात.", "mr"),
                         ["मी", "थोड्या", "वेळात"])

    def test_romanized_validation_skips_the_wer_gate(self):
        result = {"language": "mr", "code_switch": False, "words": 3, "speech_s": 1.5,
                  "text": "मी थोड्या वेळात.", "validation_text": "Mi thodya velat.",
                  "validation_wer": 1.0}
        self.assertIsNone(harness_clips.acceptable(result))


if __name__ == "__main__":
    unittest.main()
