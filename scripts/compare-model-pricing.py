#!/usr/bin/env python3
"""Compare the bundled model prices with LiteLLM's public price list.

LiteLLM is a prompt to look, never a source of truth: this script only edits
the working copy, and .github/workflows/model-pricing-check.yml turns the edit
into a pull request that a person checks against the provider's own page.

The price list is untrusted input. Only numbers are taken from it, plus model
names that match NEW_CLAUDE_MODEL or NEW_CODEX_MODEL.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import math
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUNDLED = ROOT / "Packages/MeterBarShared/Sources/MeterBarShared/Resources/model-pricing.json"

SCHEMA_VERSION = 1
# Mirrors ModelPriceTable.maximumRateMultiple. The app refuses a larger jump, so
# proposing one would publish a file that every installed copy rejects.
MAXIMUM_RATE_MULTIPLE = 10
# Mirrors ModelPriceTable.maximumNewModelRate, for the same reason.
MAXIMUM_NEW_MODEL_RATE = 1000
# Propose a re-check before ModelPriceTableTests starts failing on an old `asOf`.
RECHECK_AFTER_DAYS = 45

RATE_FIELDS = ("input", "output", "cacheCreation", "cacheRead", "cacheCreationOneHour")
LITELLM_FIELDS = {
    "input": "input_cost_per_token",
    "output": "output_cost_per_token",
    "cacheCreation": "cache_creation_input_token_cost",
    "cacheRead": "cache_read_input_token_cost",
    "cacheCreationOneHour": "cache_creation_input_token_cost_above_1hr",
}
# OpenAI and Codex logs carry no cache-write count, so those rows stay at 0.
OPENAI_FIELDS = ("input", "output", "cacheRead")

# Rows that name no single model: provider-wide fallbacks and retired families.
NOT_COMPARABLE = {"default", "codex", "openai-default", "claude-opus", "claude-sonnet", "claude-haiku"}
LITELLM_NAMES = {"openai-gpt-3.5": "gpt-3.5-turbo"}
NEW_CLAUDE_MODEL = re.compile(r"claude-(?:fable|opus|sonnet|haiku)-\d{1,2}(?:-\d{1,2})?")
# Codex CLI slugs from GPT-5.1 on. Dated snapshots and API-only variants
# (cyber, pro, realtime, image) are left out.
NEW_CODEX_MODEL = re.compile(
    r"gpt-(?:5\.[1-9]|[6-9](?:\.\d)?|\d{2}(?:\.\d)?)(?:-(?:astra|sol|terra|luna|codex|mini))?"
)
# A rate for prompts above a token count, such as `..._above_200k_tokens`.
LONG_PROMPT_FIELD = re.compile(r".+_above_\d+k_tokens")


class PricingError(Exception):
    """The bundled file or the price list cannot be used."""


def number(value: float) -> int | float:
    """Round away per-token float noise and write 3.0 as 3."""
    rounded = round(value, 6)
    return int(rounded) if rounded == int(rounded) else rounded


def render(document: dict) -> str:
    """The one canonical layout: a line per rate entry, so diffs stay readable."""

    def line(value: object) -> str:
        return json.dumps(value, ensure_ascii=False)

    def entries(items: list[dict], indent: str) -> str:
        rows = ",\n".join(f"{indent}  {line(item)}" for item in items)
        return f"[\n{rows}\n{indent}]"

    models = []
    for key in sorted(document["models"]):
        model = document["models"][key]
        parts = []
        if "note" in model:
            parts.append(f'      "note": {line(model["note"])}')
        parts.append(f'      "entries": {entries(model["entries"], "      ")}')
        if "longPrompt" in model:
            tier = model["longPrompt"]
            parts.append(
                '      "longPrompt": {\n'
                f'        "aboveTokens": {tier["aboveTokens"]},\n'
                f'        "entries": {entries(tier["entries"], "        ")}\n'
                "      }"
            )
        models.append(f"    {line(key)}: {{\n" + ",\n".join(parts) + "\n    }")

    head = [f"  {line(key)}: {line(document[key])}" for key in ("schemaVersion", "asOf", "unit")]
    head.append(f'  "sources": {entries(document["sources"], "  ")}')
    return "{\n" + ",\n".join(head) + ',\n  "models": {\n' + ",\n".join(models) + "\n  }\n}\n"


def litellm_name(key: str) -> str | None:
    if key in NOT_COMPARABLE:
        return None
    if key in LITELLM_NAMES:
        return LITELLM_NAMES[key]
    if key.startswith("openai-"):
        return key.removeprefix("openai-")
    if key.startswith("gemini-"):
        return f"gemini/{key}"
    if key.startswith("muse-"):
        return f"meta/{key}"
    return key


def fields_for(key: str) -> tuple[str, ...]:
    return OPENAI_FIELDS if key.startswith(("openai-", "gpt-")) else RATE_FIELDS


def listed_rates(row: dict, fields: tuple[str, ...], above_tokens: int | None = None) -> dict[str, float]:
    """USD per million tokens for each field the price list states."""
    suffix = f"_above_{above_tokens // 1000}k_tokens" if above_tokens else ""
    rates = {}
    for field in fields:
        value = row.get(LITELLM_FIELDS[field] + suffix)
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            continue
        if math.isfinite(value) and value >= 0:
            rates[field] = number(value * 1_000_000)
    return rates


def has_long_prompt_rate(row: dict) -> bool:
    return any(value is not None and LONG_PROMPT_FIELD.fullmatch(key) for key, value in row.items())


def current_index(entries: list[dict], today: str) -> int | None:
    """Entry in effect today, or None when every entry starts later.

    `from` is absent on the open-ended first entry.
    """
    started = [i for i, entry in enumerate(entries) if entry.get("from", "") <= today]
    return started[-1] if started else None


def is_plausible(old: float, new: float) -> bool:
    if old == 0 or new == 0:
        return old == new
    return old / MAXIMUM_RATE_MULTIPLE <= new <= old * MAXIMUM_RATE_MULTIPLE


def compare_entries(label: str, entries: list[dict], listed: dict, today: str, report: dict) -> None:
    index = current_index(entries, today)
    current = entries[0 if index is None else index]
    changed = {
        field: value
        for field, value in listed.items()
        if field in current and not math.isclose(current[field], value, rel_tol=1e-6, abs_tol=1e-9)
    }
    if not changed:
        return
    rows = [(label, field, current[field], value) for field, value in changed.items()]
    if not all(is_plausible(old, new) for _, _, old, new in rows):
        report["implausible"] += rows
        return
    report["changed"] += rows
    proposed = {"from": today, **{k: v for k, v in current.items() if k != "from"}, "verifiedOn": today, **changed}
    if current.get("from") == today:
        entries[index] = proposed
    else:
        entries.insert(0 if index is None else index + 1, proposed)


def compare(document: dict, price_list: dict, today: str) -> dict:
    """Apply proposals to `document` in place and describe them."""
    if document.get("schemaVersion") != SCHEMA_VERSION:
        raise PricingError(f"unsupported schemaVersion {document.get('schemaVersion')!r}")
    sections = ("changed", "implausible", "added", "standard_only", "too_expensive", "tiered", "missing")
    report: dict[str, list] = {section: [] for section in sections}
    compared = 0
    models = document["models"]

    for key in sorted(models):
        name = litellm_name(key)
        if name is None:
            continue
        row = price_list.get(name)
        fields = fields_for(key)
        listed = listed_rates(row, fields) if isinstance(row, dict) else {}
        if not listed:
            report["missing"].append(key)
            continue
        compared += 1
        compare_entries(key, models[key]["entries"], listed, today, report)
        if tier := models[key].get("longPrompt"):
            above = tier["aboveTokens"]
            label = f"{key} above {above} tokens"
            compare_entries(label, tier["entries"], listed_rates(row, fields, above), today, report)

    if compared == 0:
        raise PricingError("no bundled model was found in the price list; its format probably changed")

    for name in sorted(price_list):
        row = price_list[name]
        if name in models or not isinstance(row, dict):
            continue
        if NEW_CODEX_MODEL.fullmatch(name):
            rates = {"input": 0, "output": 0, "cacheCreation": 0, **listed_rates(row, OPENAI_FIELDS)}
            required = OPENAI_FIELDS
        elif NEW_CLAUDE_MODEL.fullmatch(name):
            rates = listed_rates(row, RATE_FIELDS)
            required = ("input", "output", "cacheCreation", "cacheRead")
        else:
            continue
        if not all(rates.get(field, 0) > 0 for field in required):
            continue
        if max(rates.values()) > MAXIMUM_NEW_MODEL_RATE:
            report["too_expensive"].append(name)
            continue
        if has_long_prompt_rate(row):
            # Base rates alone price long prompts too low. No GPT row has a tier
            # yet, and without a row the model would get the fallback estimate,
            # which is further off. So a GPT model is added with a warning.
            if required is not OPENAI_FIELDS:
                report["tiered"].append(name)
                continue
            report["standard_only"].append(name)
        models[name] = {"entries": [{"verifiedOn": today, **rates}]}
        report["added"].append(name)

    age = (dt.date.fromisoformat(today) - dt.date.fromisoformat(document["asOf"])).days
    report["age"] = age
    report["propose"] = bool(report["changed"] or report["added"] or age >= RECHECK_AFTER_DAYS)
    if report["propose"]:
        document["asOf"] = max(document["asOf"], today)
    return report


def describe(report: dict) -> str:
    def table(rows: list[tuple]) -> list[str]:
        header = ["| Model | Rate | Bundled | LiteLLM |", "| --- | --- | ---: | ---: |"]
        return header + [f"| `{m}` | {field} | {number(old)} | {number(new)} |" for m, field, old, new in rows]

    lines = [
        "The scheduled price check compared the bundled model prices with LiteLLM's public list.",
        "LiteLLM is a hint, not a source. Rates are USD per million tokens.",
        "",
    ]
    if report["changed"]:
        lines += ["### Different rates", "", *table(report["changed"]), ""]
    if report["added"]:
        lines += ["### New models", "", *[f"- `{name}`" for name in report["added"]], ""]
    if report["implausible"]:
        lines += [
            f"### Not proposed: more than {MAXIMUM_RATE_MULTIPLE}x apart, or a rate that starts or stops being 0",
            "",
            *table(report["implausible"]),
            "",
        ]
    if report["standard_only"]:
        names = ", ".join(f"`{name}`" for name in report["standard_only"])
        lines += ["### Added with standard rates only: long prompts will be estimated too low", "", names, ""]
    if report["too_expensive"]:
        names = ", ".join(f"`{name}`" for name in report["too_expensive"])
        lines += [f"### Not proposed: a new model above {MAXIMUM_NEW_MODEL_RATE} USD", "", names, ""]
    if report["tiered"]:
        names = ", ".join(f"`{name}`" for name in report["tiered"])
        lines += ["### Not proposed: a new model with a long-prompt price, add it by hand", "", names, ""]
    if report["missing"]:
        lines += ["### Not in LiteLLM, so not compared", "", ", ".join(f"`{k}`" for k in report["missing"]), ""]
    lines += [
        "### Before merging",
        "",
        "Merging publishes these prices: installed apps fetch this file from `master`.",
        "",
        "- [ ] Check each row above on the provider's own pricing page.",
        "- [ ] Set `from` to the day the provider changed the price. If the old rate was never right, "
        "correct the existing entry instead of adding one.",
        "- [ ] Close and reopen this pull request to start CI. GitHub does not run it for pull requests "
        "opened by a workflow.",
    ]
    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("price_list", type=Path, help="downloaded model_prices_and_context_window.json")
    parser.add_argument("--bundled", type=Path, default=BUNDLED)
    parser.add_argument("--today", default=dt.datetime.now(dt.timezone.utc).date().isoformat())
    parser.add_argument("--report", type=Path, help="write the pull request text here")
    parser.add_argument("--write", action="store_true", help="edit the bundled file when a change is proposed")
    args = parser.parse_args()

    try:
        document = json.loads(args.bundled.read_text(encoding="utf-8"))
        price_list = json.loads(args.price_list.read_text(encoding="utf-8"))
        if not isinstance(price_list, dict):
            raise PricingError("the price list is not a JSON object")
        report = compare(document, price_list, args.today)
    except (PricingError, ValueError, OSError) as error:
        print(f"compare-model-pricing: {error}", file=sys.stderr)
        return 1

    text = describe(report)
    print(text)
    if args.report:
        args.report.write_text(text, encoding="utf-8")
    if args.write and report["propose"]:
        args.bundled.write_text(render(document), encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
