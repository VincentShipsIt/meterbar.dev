#!/usr/bin/env python3
"""Tests for compare-model-pricing.py. Offline: every price list is made up."""

import contextlib
import copy
import io
import json
from pathlib import Path
import runpy
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("compare-model-pricing.py")
MODULE = runpy.run_path(str(SCRIPT))
compare, render, describe = MODULE["compare"], MODULE["render"], MODULE["describe"]
PricingError = MODULE["PricingError"]
TODAY = "2026-06-10"


def document(**models):
    rate = {"verifiedOn": "2026-06-01", "input": 5, "output": 25, "cacheCreation": 6.25, "cacheRead": 0.5}
    return {
        "schemaVersion": 1,
        "asOf": "2026-06-01",
        "unit": "USD per million tokens",
        "sources": [{"name": "Example", "url": "https://example.com"}],
        "models": models or {"claude-opus-5": {"entries": [rate]}},
    }


def listed(input=5, output=25, creation=6.25, read=0.5, **extra):
    return {
        "input_cost_per_token": input / 1e6,
        "output_cost_per_token": output / 1e6,
        "cache_creation_input_token_cost": creation / 1e6,
        "cache_read_input_token_cost": read / 1e6,
        **extra,
    }


class CompareTests(unittest.TestCase):
    def test_matching_recent_prices_propose_nothing(self):
        doc = document()
        before = copy.deepcopy(doc)
        report = compare(doc, {"claude-opus-5": listed()}, TODAY)
        self.assertFalse(report["propose"])
        self.assertEqual(doc, before)

    def test_a_changed_rate_is_added_as_a_dated_entry(self):
        doc = document()
        report = compare(doc, {"claude-opus-5": listed(input=4)}, TODAY)
        self.assertEqual(report["changed"], [("claude-opus-5", "input", 5, 4)])
        old, new = doc["models"]["claude-opus-5"]["entries"]
        self.assertEqual(old["input"], 5, "history keeps its price")
        self.assertEqual((new["from"], new["verifiedOn"], new["input"], new["output"]), (TODAY, TODAY, 4, 25))
        self.assertEqual(doc["asOf"], TODAY)

    def test_a_scheduled_future_price_is_not_the_current_one(self):
        doc = document()
        entries = doc["models"]["claude-opus-5"]["entries"]
        entries.append({**entries[0], "from": "2026-09-01", "input": 9})
        report = compare(doc, {"claude-opus-5": listed(input=4)}, TODAY)
        self.assertEqual(report["changed"], [("claude-opus-5", "input", 5, 4)])
        self.assertEqual([e.get("from") for e in entries], [None, TODAY, "2026-09-01"])

    def test_a_price_found_before_a_future_only_schedule_goes_first(self):
        doc = document()
        entries = doc["models"]["claude-opus-5"]["entries"]
        entries[0]["from"] = "2026-09-01"
        compare(doc, {"claude-opus-5": listed(input=4)}, TODAY)
        self.assertEqual([(e["from"], e["input"]) for e in entries], [(TODAY, 4), ("2026-09-01", 5)])

    def test_the_file_date_never_moves_back(self):
        doc = {**document(), "asOf": "2026-06-11"}
        self.assertTrue(compare(doc, {"claude-opus-5": listed(input=4)}, TODAY)["propose"])
        self.assertEqual(doc["asOf"], "2026-06-11")

    def test_implausible_rates_are_reported_but_never_written(self):
        for rate in (51, 0.4, 0):
            doc = document()
            before = copy.deepcopy(doc)
            report = compare(doc, {"claude-opus-5": listed(input=rate)}, TODAY)
            self.assertFalse(report["propose"], rate)
            self.assertEqual(doc, before)
            self.assertIn("Not proposed", describe(report))

    def test_values_that_are_not_rates_are_ignored(self):
        for value in (True, "4", None, -4e-6, float("nan"), float("inf")):
            doc = document()
            row = listed()
            row["input_cost_per_token"] = value
            self.assertFalse(compare(doc, {"claude-opus-5": row}, TODAY)["propose"], value)

    def test_only_well_formed_new_claude_models_are_added(self):
        hostile = "claude-opus-6\n![x](https://example.com)"
        prices = {name: listed() for name in ("claude-opus-5", "claude-opus-6", hostile, "other-1")}
        doc = document()
        report = compare(doc, prices, TODAY)
        self.assertEqual(report["added"], ["claude-opus-6"])
        self.assertEqual(sorted(doc["models"]), ["claude-opus-5", "claude-opus-6"])

    def test_new_codex_models_are_added_without_a_cache_write_rate(self):
        names = ("claude-opus-5", "gpt-6.3-astra", "gpt-7", "gpt-5.3-codex")
        ignored = ("gpt-4o", "gpt-6.3-astra-2026-12-01", "gpt-6.2-cyber", "gpt-realtime-2", "gpt-6-sol\nx")
        doc = document()
        report = compare(doc, {name: listed() for name in names + ignored}, TODAY)
        self.assertEqual(report["added"], ["gpt-5.3-codex", "gpt-6.3-astra", "gpt-7"])
        self.assertEqual(
            doc["models"]["gpt-7"]["entries"],
            [{"verifiedOn": TODAY, "input": 5, "output": 25, "cacheCreation": 0, "cacheRead": 0.5}],
        )

    def test_a_new_model_above_the_ceiling_the_app_accepts_is_not_proposed(self):
        doc = document()
        prices = {name: listed() for name in ("claude-opus-5", "claude-opus-6")}
        prices["claude-opus-7"] = listed(output=1000)
        prices["claude-opus-8"] = listed(output=1001)
        prices["gpt-7"] = listed(output=1001)
        report = compare(doc, prices, TODAY)
        self.assertEqual(report["added"], ["claude-opus-6", "claude-opus-7"])
        self.assertNotIn("claude-opus-8", doc["models"])
        self.assertEqual(report["too_expensive"], ["claude-opus-8", "gpt-7"])
        self.assertIn("claude-opus-8", describe(report))

    def test_a_new_model_with_a_long_prompt_price_is_left_for_a_person(self):
        doc = document()
        prices = {"claude-opus-5": listed()}
        # A one-hour cache rate is not a long-prompt price.
        prices["claude-opus-6"] = listed(cache_creation_input_token_cost_above_1hr=1e-5)
        prices["claude-opus-7"] = listed(input_cost_per_token_above_100k_tokens=1e-5)
        prices["claude-opus-8"] = listed(input_cost_per_token_above_200k_tokens=None)
        report = compare(doc, prices, TODAY)
        self.assertEqual(report["added"], ["claude-opus-6", "claude-opus-8"])
        self.assertNotIn("claude-opus-7", doc["models"])
        self.assertEqual(report["tiered"], ["claude-opus-7"])
        self.assertIn("claude-opus-7", describe(report))

    def test_a_new_codex_model_is_added_despite_its_long_prompt_price(self):
        doc = document()
        tiered = listed(input_cost_per_token_above_272k_tokens=1e-5)
        report = compare(doc, {"claude-opus-5": listed(), "gpt-7-luna": listed(), "gpt-7-sol": tiered}, TODAY)
        self.assertEqual((report["added"], report["tiered"]), (["gpt-7-luna", "gpt-7-sol"], []))
        self.assertEqual(report["standard_only"], ["gpt-7-sol"])
        self.assertIn("long prompts will be estimated too low\n\n`gpt-7-sol`\n", describe(report))

    def test_an_old_file_asks_for_a_new_check(self):
        doc = document()
        prices = {"claude-opus-5": listed()}
        self.assertFalse(compare(doc, prices, "2026-07-15")["propose"])
        self.assertTrue(compare(doc, prices, "2026-07-16")["propose"])
        self.assertEqual(doc["asOf"], "2026-07-16")

    def test_an_unusable_price_list_fails_instead_of_passing(self):
        with self.assertRaises(PricingError):
            compare(document(), {"renamed": listed()}, TODAY)
        with self.assertRaises(PricingError):
            compare({**document(), "schemaVersion": 2}, {"claude-opus-5": listed()}, TODAY)


class CommandTests(unittest.TestCase):
    def run_main(self, prices, *flags):
        with tempfile.TemporaryDirectory() as name:
            bundled, price_list = Path(name, "bundled.json"), Path(name, "prices.json")
            original = render(document())
            bundled.write_text(original)
            price_list.write_text(prices)
            arguments = [str(SCRIPT), str(price_list), "--bundled", str(bundled), "--today", TODAY, *flags]
            saved, sys.argv = sys.argv, arguments
            try:
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    status = MODULE["main"]()
            finally:
                sys.argv = saved
            return status, original, bundled.read_text()

    def test_write_is_opt_in(self):
        prices = json.dumps({"claude-opus-5": listed(input=4)})
        status, original, after = self.run_main(prices)
        self.assertEqual((status, after), (0, original))
        status, original, after = self.run_main(prices, "--write")
        self.assertEqual(status, 0)
        self.assertEqual(json.loads(after)["models"]["claude-opus-5"]["entries"][1]["input"], 4)

    def test_bad_input_exits_with_an_error_and_writes_nothing(self):
        for prices in ("<html>", "[]", "{}"):
            status, original, after = self.run_main(prices, "--write")
            self.assertEqual((status, after), (1, original), prices)


if __name__ == "__main__":
    unittest.main()
