"""Closed telemetry schema and validation for the Chiboard collector.

The collector intentionally rejects unknown fields instead of attempting to
clean them. This makes a client-side privacy regression fail closed.
"""

from __future__ import annotations

import base64
import hashlib
import json
import re
import time
import uuid
from dataclasses import dataclass
from typing import Any

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey


MAX_BODY_BYTES = 64 * 1024
MAX_EVENTS_PER_BATCH = 50
MAX_CLOCK_SKEW_SECONDS = 24 * 60 * 60

# Version 2 added term_summary. Version 3 added the daily typing, performance,
# and settings summaries, the replay score, model download results, and two
# setup milestones. The earlier events are unchanged from version 1.
SCHEMA_VERSIONS = {"1", "2", "3"}
EVENT_SCHEMA_VERSIONS = {
    "term_summary": {"2", "3"},
    "typing_summary": {"3"},
    "performance_summary": {"3"},
    "config_snapshot": {"3"},
    "replay_score": {"3"},
    "model_download_result": {"3"},
}

# The daily special-term summary: numeric store, shape, lifecycle, firing,
# and snapshot counts. No field names or carries a term, key, or example.
TERM_METRICS = (
    "terms_manual_chinese",
    "terms_manual_english",
    "terms_setup_chinese",
    "terms_setup_english",
    "terms_learned_chinese",
    "terms_learned_english",
    "suggestions_pending",
    "suggestions_accepted",
    "suggestions_dismissed",
    "term_length_1",
    "term_length_2",
    "term_length_3",
    "term_length_4",
    "term_length_5_6",
    "term_length_7_10",
    "term_length_11_plus",
    "term_syllables_1",
    "term_syllables_2",
    "term_syllables_3",
    "term_syllables_4",
    "term_syllables_5_6",
    "term_syllables_7_plus",
    "key_form_full_pinyin",
    "key_form_initials",
    "key_form_mixed",
    "key_form_other",
    "key_form_unknown",
    "examples_per_term_0",
    "examples_per_term_1",
    "examples_per_term_2",
    "examples_per_term_3",
    "examples_per_term_4_plus",
    "example_length_1_10",
    "example_length_11_20",
    "example_length_21_40",
    "example_length_41_80",
    "example_length_81_plus",
    "snapshot_entries",
    "snapshot_tokens_bucket",
    "corrections_candidate_choice",
    "corrections_reconversion",
    "corrections_reconstructed_reconversion",
    "corrections_retype",
    "suggestions_created",
    "suggestion_accepts",
    "suggestion_dismissals",
    "manual_adds",
    "term_edits",
    "term_deletes",
    "delete_age_under_1d",
    "delete_age_1_7d",
    "delete_age_8_30d",
    "delete_age_31_90d",
    "delete_age_91d_plus",
    "fire_key_matches",
    "fire_already_correct",
    "fire_missed",
    "fire_applied_kept",
    "fire_offered_kept",
    "fire_overridden",
    "snapshot_builds",
    "snapshot_changes",
)
TERM_SNAPSHOT_TOKEN_BUCKETS = {"0", "1", "256", "512", "1024", "2048", "4096", "8192"}
TERM_SNAPSHOT_CAPACITY = 64

# Schema 3's summaries: counts in fixed buckets, switches, and measurements of
# the Mac. No field names or carries text, a term, a key, a path, or a bundle
# identifier; an app is one of APP_IDS, the model's own fixed list.
TYPING_METRICS = (
    "lines",
    "lines_secure",
    "lines_abandoned",
    "commit_return",
    "commit_key",
    "commit_click",
    "commit_deactivated",
    "commit_source_switch",
    "commit_client",
    "commit_engine",
    "commit_other",
    "chars_han",
    "chars_latin",
    "chars_digit",
    "chars_other",
    "keys_typed",
    "keys_backspace",
    "line_chars_1_2",
    "line_chars_3_5",
    "line_chars_6_10",
    "line_chars_11_20",
    "line_chars_21_40",
    "line_chars_41_plus",
    "lines_unconverted",
    "lines_no_han",
    "lines_corrected",
    "picks_line",
    "picks_document",
    "picks_partial",
    "retypes",
    "deletions_model_text",
    "backspace_after_commit",
    "pick_row_1",
    "pick_row_2",
    "pick_row_3",
    "pick_row_4_5",
    "pick_row_6_9",
    "pick_row_10_plus",
    "candidate_panels",
    "candidate_ms_lt100",
    "candidate_ms_100_250",
    "candidate_ms_250_600",
    "candidate_ms_600_1200",
    "candidate_ms_1200_plus",
    "revised_conversions",
    "revised_chars",
    "fix_de",
    "fix_ta",
    "fix_single_char",
    "fix_word_known",
    "fix_word_unknown",
    "fix_length_changed",
    "fix_other",
    "words_full_pinyin",
    "words_initials",
    "words_mixed",
    "words_other",
    "words_repaired",
    "key_gap_lt50",
    "key_gap_50_100",
    "key_gap_100_150",
    "key_gap_150_250",
    "key_gap_250_400",
    "key_gap_400_700",
    "key_gap_700_1500",
    "key_gap_1500_plus",
    "lines_context_none",
    "context_chars_0",
    "context_chars_1_100",
    "context_chars_101_500",
    "context_chars_501_2000",
    "context_chars_2001_plus",
    "pastes_engine",
    "pastes_client",
    "pastes_client_failed",
    "lookup_calls",
    "lookup_calls_refused",
    "lookup_answers_empty",
    "lines_with_lookup",
    "keeps_picked",
    "keeps_pasted",
    "rejections_marked",
    "restores",
    "switched_to_latin",
    "switched_to_chinese",
    "switched_to_other",
)
APP_IDS = (
    "wechat",
    "qq",
    "dingtalk",
    "feishu",
    "wecom",
    "telegram",
    "slack",
    "discord",
    "messages",
    "teams",
    "whatsapp",
    "line",
    "tencent_meeting",
    "qianniu",
    "jingmai",
    "safari",
    "chrome",
    "edge",
    "firefox",
    "wps",
    "word",
    "excel",
    "powerpoint",
    "pages",
    "numbers",
    "keynote",
    "notes",
    "notion",
    "obsidian",
    "mail",
    "outlook",
    "qqmail",
    "163mail",
    "vscode",
    "cursor",
    "xcode",
    "terminal",
    "finder",
    "explorer",
    "spotlight",
    "chatgpt_desktop",
    "claude_desktop",
    "deepseek_desktop",
    "doubao_desktop",
    "kimi_desktop",
    "pdf_reader",
    "preview",
    "acrobat",
    "bilibili_desktop",
    "netease_music",
    "qq_music",
    "other",
)
APP_CATEGORIES = (
    "chat",
    "browser",
    "office",
    "notes",
    "mail",
    "code",
    "assistant",
    "media",
    "system",
    "other",
)
PERFORMANCE_METRICS = (
    "conv_applied",
    "conv_stale",
    "conv_cancelled",
    "conv_failed",
    "conv_rejected",
    "conv_shape_plain",
    "conv_shape_island",
    "conv_shape_plain_fallback",
    "conv_fail_context_too_long",
    "conv_fail_decode",
    "conv_fail_incomplete",
    "conv_fail_invalid_completion",
    "conv_fail_not_loaded",
    "conv_fail_other",
    "e2e_lt100",
    "e2e_100_200",
    "e2e_200_350",
    "e2e_350_600",
    "e2e_600_1000",
    "e2e_1000_2000",
    "e2e_2000_5000",
    "e2e_5000_plus",
    "gen_lt100",
    "gen_100_200",
    "gen_200_350",
    "gen_350_600",
    "gen_600_1000",
    "gen_1000_2000",
    "gen_2000_5000",
    "gen_5000_plus",
    "waiting_lt100",
    "waiting_100_200",
    "waiting_200_350",
    "waiting_350_600",
    "waiting_600_1000",
    "waiting_1000_2000",
    "waiting_2000_5000",
    "waiting_5000_plus",
    "superseded_0",
    "superseded_1",
    "superseded_2",
    "superseded_3_5",
    "superseded_6_10",
    "superseded_11_plus",
    "model_queue_lt5",
    "model_queue_5_20",
    "model_queue_20_100",
    "model_queue_100_300",
    "model_queue_300_1000",
    "model_queue_1000_plus",
    "screen_lt100",
    "screen_100_200",
    "screen_200_350",
    "screen_350_600",
    "screen_600_1000",
    "screen_1000_2000",
    "screen_2000_5000",
    "screen_5000_plus",
    "apply_lt5",
    "apply_5_16",
    "apply_16_50",
    "apply_50_150",
    "apply_150_300",
    "apply_300_plus",
    "prefix_reused",
    "prefill_lt50",
    "prefill_50_200",
    "prefill_200_1000",
    "prefill_1000_3000",
    "prefill_3000_plus",
    "tps_lt20",
    "tps_20_40",
    "tps_40_80",
    "tps_80_160",
    "tps_160_plus",
    "prompt_tokens_lt512",
    "prompt_tokens_512_1024",
    "prompt_tokens_1024_2048",
    "prompt_tokens_2048_4096",
    "prompt_tokens_4096_8192",
    "prompt_tokens_8192_plus",
    "conv_with_screenshot",
    "conv_without_screenshot",
    "conv_thermal_serious",
    "conv_low_power",
    "key_engine_lt5",
    "key_engine_5_16",
    "key_engine_16_50",
    "key_engine_50_150",
    "key_engine_150_300",
    "key_engine_300_plus",
    "sessions_discarded",
    "engine_launches",
    "engine_unclean_exits",
    "watchdog_restarts",
)
CONFIG_METRICS = (
    "setting_conversion_delay_ms",
    "setting_traditional",
    "setting_switch_hud",
    "setting_lookup_calls",
    "setting_typing_history",
    "setting_app_language_zh",
    "setting_fuzzy_z_zh",
    "setting_fuzzy_c_ch",
    "setting_fuzzy_s_sh",
    "setting_fuzzy_n_l",
    "setting_fuzzy_f_h",
    "setting_fuzzy_an_ang",
    "setting_fuzzy_en_eng",
    "setting_fuzzy_in_ing",
    "setting_profile_job",
    "screen_recording_granted",
    "memory_policy_full",
    "lookup_tools_active",
    "vision_active",
    "profile_prefill_tps",
    "profile_decode_tps",
    "profile_candidate_ms",
    "pool_entries_bucket",
    "install_age_days_bucket",
)
REPLAY_METRICS = (
    "replay_protocol",
    "replay_lines",
    "replay_exact",
    "replay_chars",
    "replay_char_errors",
    "replay_corrected_lines",
    "replay_corrected_exact",
    "replay_corrected_chars",
    "replay_corrected_char_errors",
    "replay_one_char_off",
    "replay_other_model_lines",
    "replay_timeouts",
    "replay_ms_per_line",
)

# Which model ran and on what class of Mac. Every engine summary carries them.
DIMENSION_FIELDS = (
    "model_major",
    "model_minor",
    "model_revision",
    "model_quant",
    "contract",
    "chip_generation",
    "chip_tier",
    "memory_gb",
)
# Q3_K_M (3) was added after schema 3 shipped: deploy the collector before a
# release that sends it, since one unknown value rejects the whole event.
MODEL_QUANTIZATIONS = {"0", "3", "4", "5", "6", "8"}
CONTRACTS = {"0", "3", "4", "5"}
CHIP_TIERS = {"base", "pro", "max", "ultra", "unknown"}
MEMORY_BUCKETS = {"0", "8", "16", "24", "32", "48", "64", "96", "128"}
REGIONS = {"cn", "hk", "mo", "tw", "sg", "other"}
POOL_ENTRY_BUCKETS = {"0", "1", "100", "1000", "10000", "50000", "100000"}
INSTALL_AGE_BUCKETS = {"0", "1", "7", "30", "90", "180", "365"}
# Settings are switches (0 or 1) unless they are listed here.
CONFIG_MAXIMUMS = {
    "setting_conversion_delay_ms": 500,
    "profile_prefill_tps": 1_000_000,
    "profile_decode_tps": 1_000_000,
    "profile_candidate_ms": 3_600_000,
    "pool_entries_bucket": 100_000,
    "install_age_days_bucket": 365,
}
REPLAY_MAXIMUMS = {"replay_protocol": 99, "replay_ms_per_line": 600_000}
DOWNLOAD_SOURCES = {"primary", "mirror", "none"}
DOWNLOAD_RESULTS = {"success", "failed", "cancelled"}
DOWNLOAD_ERRORS = {"none", "network", "space", "integrity", "installation", "other"}
MAX_DOWNLOAD_SECONDS = 7 * 86_400
# A daily summary covers one day; these are also the events kept, without the
# installation, for longer than the raw records.
DAILY_EVENTS = {"term_summary", "typing_summary", "performance_summary", "config_snapshot"}
ROLLUP_EVENTS = DAILY_EVENTS | {"replay_score"}

COMMON_FIELDS = {
    "schema_version",
    "event",
    "process_role",
    "release",
    "macos_version",
    "environment",
}
EVENT_FIELDS = {
    "usage_summary": COMMON_FIELDS
    | {
        "window_seconds",
        "conversions_started",
        "conversions_applied",
        "conversions_failed",
        "conversions_rejected",
        "conversions_stale",
        "candidate_requests",
        "candidate_applies",
        "shortcut_attempts",
        "shortcut_successes",
    },
    "model_load_result": COMMON_FIELDS
    | {"success", "backend", "load_milliseconds", "error_code"},
    "setup_milestone": COMMON_FIELDS | {"milestone", "result"},
    "term_summary": COMMON_FIELDS | {"window_seconds"} | set(TERM_METRICS),
    "crash": COMMON_FIELDS
    | {"crash_id", "signal_name", "signal_code", "raw_signature", "frame_count", "frames"},
    "typing_summary": COMMON_FIELDS
    | {"window_seconds"}
    | set(DIMENSION_FIELDS)
    | set(TYPING_METRICS)
    | {"app_lines_" + app for app in APP_IDS}
    | {"cat_corrected_" + category for category in APP_CATEGORIES},
    "performance_summary": COMMON_FIELDS | {"window_seconds"} | set(DIMENSION_FIELDS) | set(PERFORMANCE_METRICS),
    "config_snapshot": COMMON_FIELDS | {"window_seconds", "region"} | set(DIMENSION_FIELDS) | set(CONFIG_METRICS),
    "replay_score": COMMON_FIELDS | set(DIMENSION_FIELDS) | set(REPLAY_METRICS),
    "model_download_result": COMMON_FIELDS | {"source", "result", "seconds", "error", "background"},
}
ENVELOPE_FIELDS = {
    "schema_version",
    "batch_id",
    "sent_at",
    "installation_id",
    "key_id",
    "public_key",
    "events",
}

ROLES = {"input_method", "setup", "shortcuts"}
ENVIRONMENTS = {"prod", "test"}
BACKENDS = {"metal", "cpu", "none"}
# Setup pages schema 3 reports; earlier clients never send them.
MILESTONES_V3 = {"screen_recording_complete", "documents_complete"}
MILESTONES = {
    "privacy_preference_saved",
    "model_ready",
    "benchmark_complete",
    "restart_complete",
    "input_source_enabled",
    "shortcuts_complete",
    "special_terms_complete",
    "tutorial_complete",
}
RESULTS = {"success", "failed", "skipped"}
SAFE_RELEASE = re.compile(r"^[A-Za-z0-9._+\-]{1,64}$")
SAFE_OS = re.compile(r"^[0-9.]{1,16}$")
SAFE_UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")


class ValidationError(ValueError):
    """Stable, non-sensitive validation failure."""

    def __init__(self, reason: str):
        super().__init__(reason)
        self.reason = reason


@dataclass(frozen=True)
class ValidatedBatch:
    batch_id: str
    installation_id: str
    key_id: str
    sent_at: int
    events: list[dict[str, str]]


def _b64url_decode(value: str) -> bytes:
    if not isinstance(value, str) or len(value) > 256:
        raise ValidationError("invalid_encoding")
    try:
        return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))
    except Exception as exc:
        raise ValidationError("invalid_encoding") from exc


def _require_exact_fields(value: dict[str, Any], allowed: set[str], reason: str) -> None:
    if set(value) != allowed:
        raise ValidationError(reason)


def _integer_string(value: Any, maximum: int = 2_147_483_647) -> str:
    if not isinstance(value, str) or not value.isascii() or not value.isdigit():
        raise ValidationError("invalid_event_value")
    number = int(value)
    if number < 0 or number > maximum:
        raise ValidationError("invalid_event_value")
    return value


def _validate_dimensions(event: dict[str, str]) -> None:
    _integer_string(event["model_major"], 99)
    _integer_string(event["model_minor"], 99)
    _integer_string(event["model_revision"], 99_999_999)
    _integer_string(event["chip_generation"], 99)
    if (
        event["model_quant"] not in MODEL_QUANTIZATIONS
        or event["contract"] not in CONTRACTS
        or event["chip_tier"] not in CHIP_TIERS
        or event["memory_gb"] not in MEMORY_BUCKETS
    ):
        raise ValidationError("invalid_event_value")


def _validate_event(event: Any) -> dict[str, str]:
    if not isinstance(event, dict):
        raise ValidationError("invalid_event")
    name = event.get("event")
    if name not in EVENT_FIELDS:
        raise ValidationError("unknown_event")
    _require_exact_fields(event, EVENT_FIELDS[name], "unknown_event_field")
    if not all(isinstance(key, str) and isinstance(value, str) for key, value in event.items()):
        raise ValidationError("invalid_event_value")
    if event["schema_version"] not in EVENT_SCHEMA_VERSIONS.get(name, SCHEMA_VERSIONS):
        raise ValidationError("unknown_schema")
    if event["process_role"] not in ROLES or event["environment"] not in ENVIRONMENTS:
        raise ValidationError("invalid_event_value")
    if not SAFE_RELEASE.fullmatch(event["release"]) or not SAFE_OS.fullmatch(event["macos_version"]):
        raise ValidationError("invalid_event_value")

    if name == "usage_summary":
        for key in EVENT_FIELDS[name] - COMMON_FIELDS:
            _integer_string(event[key])
    elif name == "model_load_result":
        if event["success"] not in {"true", "false"} or event["backend"] not in BACKENDS:
            raise ValidationError("invalid_event_value")
        _integer_string(event["load_milliseconds"], 3_600_000)
        _integer_string(event["error_code"], 100)
    elif name == "setup_milestone":
        milestones = MILESTONES | MILESTONES_V3 if event["schema_version"] == "3" else MILESTONES
        if event["milestone"] not in milestones or event["result"] not in RESULTS:
            raise ValidationError("invalid_event_value")
    elif name == "term_summary":
        if event["window_seconds"] != "86400":
            raise ValidationError("invalid_event_value")
        for key in TERM_METRICS:
            _integer_string(event[key])
        if event["snapshot_tokens_bucket"] not in TERM_SNAPSHOT_TOKEN_BUCKETS:
            raise ValidationError("invalid_event_value")
        _integer_string(event["snapshot_entries"], TERM_SNAPSHOT_CAPACITY)
    elif name == "typing_summary":
        if event["window_seconds"] != "86400":
            raise ValidationError("invalid_event_value")
        _validate_dimensions(event)
        for key in EVENT_FIELDS[name] - COMMON_FIELDS - set(DIMENSION_FIELDS) - {"window_seconds"}:
            _integer_string(event[key])
    elif name == "performance_summary":
        if event["window_seconds"] != "86400":
            raise ValidationError("invalid_event_value")
        _validate_dimensions(event)
        for key in PERFORMANCE_METRICS:
            _integer_string(event[key])
    elif name == "config_snapshot":
        if event["window_seconds"] != "86400" or event["region"] not in REGIONS:
            raise ValidationError("invalid_event_value")
        _validate_dimensions(event)
        for key in CONFIG_METRICS:
            _integer_string(event[key], CONFIG_MAXIMUMS.get(key, 1))
        if (
            event["pool_entries_bucket"] not in POOL_ENTRY_BUCKETS
            or event["install_age_days_bucket"] not in INSTALL_AGE_BUCKETS
        ):
            raise ValidationError("invalid_event_value")
    elif name == "replay_score":
        _validate_dimensions(event)
        for key in REPLAY_METRICS:
            _integer_string(event[key], REPLAY_MAXIMUMS.get(key, 2_147_483_647))
    elif name == "model_download_result":
        if (
            event["source"] not in DOWNLOAD_SOURCES
            or event["result"] not in DOWNLOAD_RESULTS
            or event["error"] not in DOWNLOAD_ERRORS
            or event["background"] not in {"true", "false"}
        ):
            raise ValidationError("invalid_event_value")
        _integer_string(event["seconds"], MAX_DOWNLOAD_SECONDS)
    elif name == "crash":
        try:
            crash_id = str(uuid.UUID(event["crash_id"])).lower()
            frames = json.loads(event["frames"])
        except Exception as exc:
            raise ValidationError("invalid_event_value") from exc
        if crash_id != event["crash_id"] or not re.fullmatch(r"[0-9a-f]{64}", event["raw_signature"]):
            raise ValidationError("invalid_event_value")
        if not isinstance(frames, list) or len(frames) != int(_integer_string(event["frame_count"], 64)):
            raise ValidationError("invalid_event_value")
        for frame in frames:
            if not isinstance(frame, dict) or set(frame) != {"image_kind", "image_uuid", "image_offset"}:
                raise ValidationError("invalid_event_value")
            if frame["image_kind"] not in {"app", "system"}:
                raise ValidationError("invalid_event_value")
            if not isinstance(frame["image_uuid"], str) or not re.fullmatch(r"[0-9a-f-]{32,36}", frame["image_uuid"]):
                raise ValidationError("invalid_event_value")
            if not isinstance(frame["image_offset"], int) or not 0 <= frame["image_offset"] <= 2**63 - 1:
                raise ValidationError("invalid_event_value")
    return event


def validate_signed_batch(raw_body: bytes, signature_header: str | None, now: int | None = None) -> ValidatedBatch:
    if not raw_body or len(raw_body) > MAX_BODY_BYTES:
        raise ValidationError("invalid_body_size")
    try:
        body = json.loads(raw_body)
    except Exception as exc:
        raise ValidationError("invalid_json") from exc
    if not isinstance(body, dict):
        raise ValidationError("invalid_envelope")
    _require_exact_fields(body, ENVELOPE_FIELDS, "unknown_envelope_field")
    if body["schema_version"] != 1:
        raise ValidationError("unknown_schema")

    try:
        batch_id = str(uuid.UUID(body["batch_id"])).lower()
        installation_id = str(uuid.UUID(body["installation_id"])).lower()
    except Exception as exc:
        raise ValidationError("invalid_identifier") from exc
    if batch_id != body["batch_id"] or installation_id != body["installation_id"]:
        raise ValidationError("invalid_identifier")
    if not SAFE_UUID.fullmatch(installation_id):
        raise ValidationError("invalid_identifier")

    sent_at = body["sent_at"]
    if not isinstance(sent_at, int):
        raise ValidationError("invalid_timestamp")
    current = int(time.time()) if now is None else now
    if abs(current - sent_at) > MAX_CLOCK_SKEW_SECONDS:
        raise ValidationError("expired_batch")

    public_key = _b64url_decode(body["public_key"])
    signature = _b64url_decode(signature_header or "")
    if len(public_key) != 32 or len(signature) != 64:
        raise ValidationError("invalid_signature")
    key_id = hashlib.sha256(public_key).hexdigest()
    if body["key_id"] != key_id:
        raise ValidationError("invalid_key_id")
    try:
        Ed25519PublicKey.from_public_bytes(public_key).verify(signature, raw_body)
    except (ValueError, InvalidSignature) as exc:
        raise ValidationError("invalid_signature") from exc

    events = body["events"]
    if not isinstance(events, list) or not (1 <= len(events) <= MAX_EVENTS_PER_BATCH):
        raise ValidationError("invalid_event_count")
    return ValidatedBatch(
        batch_id=batch_id,
        installation_id=installation_id,
        key_id=key_id,
        sent_at=sent_at,
        events=[_validate_event(event) for event in events],
    )
