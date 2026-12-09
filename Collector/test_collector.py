import base64
import json
import os
import sys
import time
import unittest
import uuid

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

sys.path.insert(0, os.path.dirname(__file__))
import index
from sls_sink import SLSSink


class FakeSink:
    def __init__(self, rollups_fail=False, puts_failing=0):
        self.rows = []
        self.rollups = []
        self.rollups_fail = rollups_fail
        self.puts_failing = puts_failing

    def put(self, rows):
        if self.puts_failing:
            self.puts_failing -= 1
            raise RuntimeError("storage unavailable")
        self.rows.extend(rows)

    def put_rollups(self, rows):
        if self.rollups_fail:
            raise RuntimeError("rollup store unavailable")
        self.rollups.extend(rows)


SCHEMA_3_EVENTS = (
    "typing-summary",
    "performance-summary",
    "config-snapshot",
    "replay-score",
    "model-download-result",
    "setup-milestone-documents",
)


class FakeLogClient:
    def __init__(self):
        self.request = None

    def put_logs(self, request):
        self.request = request


def b64url(value: bytes) -> str:
    return base64.urlsafe_b64encode(value).decode().rstrip("=")


def fixture_event(name, version=None):
    root = os.path.dirname(os.path.dirname(__file__))
    parts = [root, "Contract", "Fixtures"] + ([version] if version else []) + [name + ".json"]
    with open(os.path.join(*parts), encoding="utf-8") as handle:
        return json.load(handle)


def signed_request(extra_event=None, event=None, events=None, private=None):
    private = private or Ed25519PrivateKey.generate()
    public = private.public_key().public_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PublicFormat.Raw,
    )
    import hashlib

    event = dict(event or fixture_event("usage-summary"))
    event.update(extra_event or {})
    body = {
        "schema_version": 1,
        "batch_id": str(uuid.uuid4()),
        "sent_at": int(time.time()),
        "installation_id": str(uuid.uuid4()),
        "key_id": hashlib.sha256(public).hexdigest(),
        "public_key": b64url(public),
        "events": events if events is not None else [event],
    }
    raw = json.dumps(body, separators=(",", ":"), sort_keys=True).encode()
    return {
        "rawPath": "/events",
        "body": raw.decode(),
        "isBase64Encoded": False,
        "headers": {"x-chiboard-signature": b64url(private.sign(raw))},
        "requestContext": {"http": {"method": "POST"}},
    }


class CollectorTests(unittest.TestCase):
    def setUp(self):
        index.reset_test_state()
        self.sink = FakeSink()
        index._sink = self.sink

    def call(self, request):
        return index.handler(json.dumps(request).encode(), None)

    def test_accepts_only_allowlisted_event_and_flattens_metadata(self):
        response = self.call(signed_request())
        self.assertEqual(response["statusCode"], 202)
        self.assertEqual(len(self.sink.rows), 1)
        row = self.sink.rows[0]
        self.assertEqual(row["region_group"], "Unknown")
        self.assertNotIn("public_key", row)
        self.assertNotIn("ip", row)

    def test_accepts_every_versioned_golden_fixture(self):
        names = ("usage-summary", "model-load-result", "setup-milestone", "crash", "term-summary") + SCHEMA_3_EVENTS
        for name in names:
            event = fixture_event(name)
            self.assertEqual(event["schema_version"], "3", name)
            response = self.call(signed_request(event=event))
            self.assertEqual(response["statusCode"], 202, name)
        self.assertEqual(len(self.sink.rows), len(names))

    def test_still_accepts_version_2_events_from_earlier_releases(self):
        for name in ("usage-summary", "model-load-result", "setup-milestone", "crash", "term-summary"):
            event = fixture_event(name, version="v2")
            self.assertEqual(event["schema_version"], "2")
            response = self.call(signed_request(event=event))
            self.assertEqual(response["statusCode"], 202, name)

    def test_still_accepts_version_1_events_from_earlier_releases(self):
        for name in ("usage-summary", "model-load-result", "setup-milestone", "crash"):
            event = fixture_event(name, version="v1")
            self.assertEqual(event["schema_version"], "1")
            response = self.call(signed_request(event=event))
            self.assertEqual(response["statusCode"], 202, name)

    def test_rejects_unknown_schema_version(self):
        response = self.call(signed_request({"schema_version": "4"}))
        self.assertEqual(response["statusCode"], 400)
        self.assertIn("unknown_schema", response["body"])

    def test_term_summary_requires_version_2(self):
        event = fixture_event("term-summary")
        event["schema_version"] = "1"
        response = self.call(signed_request(event=event))
        self.assertEqual(response["statusCode"], 400)
        self.assertIn("unknown_schema", response["body"])

    def test_term_summary_rejects_unknown_or_missing_fields(self):
        for extra in ({"term": "SENTINEL"}, {"term_keys": "chibi"}, {"term_hash": "0" * 64}, {"example_text": "x"}):
            response = self.call(signed_request(extra, event=fixture_event("term-summary")))
            self.assertEqual(response["statusCode"], 400, extra)
            self.assertIn("unknown_event_field", response["body"])
        event = fixture_event("term-summary")
        del event["fire_missed"]
        response = self.call(signed_request(event=event))
        self.assertEqual(response["statusCode"], 400)
        self.assertIn("unknown_event_field", response["body"])
        self.assertEqual(self.sink.rows, [])

    def test_term_summary_values_are_bounded_integers(self):
        for field, value in (
            ("fire_key_matches", "驰笔"),
            ("fire_key_matches", "-1"),
            ("fire_key_matches", "1.5"),
            ("fire_key_matches", "2147483648"),
            ("snapshot_tokens_bucket", "300"),
            ("snapshot_entries", "65"),
            ("window_seconds", "1800"),
        ):
            response = self.call(signed_request({field: value}, event=fixture_event("term-summary")))
            self.assertEqual(response["statusCode"], 400, (field, value))
            self.assertIn("invalid_event_value", response["body"])
        self.assertEqual(self.sink.rows, [])

    def test_schema_3_events_require_version_3(self):
        for name in SCHEMA_3_EVENTS:
            event = fixture_event(name)
            event["schema_version"] = "2"
            response = self.call(signed_request(event=event))
            self.assertEqual(response["statusCode"], 400, name)
        self.assertEqual(self.sink.rows, [])

    def test_schema_3_summaries_reject_unknown_or_missing_fields(self):
        probes = (
            {"typed_text": "SENTINEL"},
            {"pinyin": "chibi"},
            {"bundle_id": "com.example.private"},
            {"app_lines_private_app": "3"},
            {"cat_corrected_private": "1"},
            {"window_title": "x"},
            {"line_hash": "0" * 64},
        )
        for name in ("typing-summary", "performance-summary", "config-snapshot", "replay-score"):
            for extra in probes:
                response = self.call(signed_request(extra, event=fixture_event(name)))
                self.assertEqual(response["statusCode"], 400, (name, extra))
                self.assertIn("unknown_event_field", response["body"])
            event = fixture_event(name)
            del event["model_major"]
            response = self.call(signed_request(event=event))
            self.assertEqual(response["statusCode"], 400, name)
            self.assertIn("unknown_event_field", response["body"])
        self.assertEqual(self.sink.rows, [])
        self.assertEqual(self.sink.rollups, [])

    def test_schema_3_values_are_bounded_integers_or_fixed_cases(self):
        cases = (
            ("typing-summary", "lines", "驰笔"),
            ("typing-summary", "lines", "-1"),
            ("typing-summary", "keys_typed", "2147483648"),
            ("typing-summary", "app_lines_wechat", "many"),
            ("typing-summary", "cat_corrected_chat", "1.5"),
            ("typing-summary", "window_seconds", "1800"),
            ("typing-summary", "chip_tier", "MacBookPro18,3"),
            ("typing-summary", "memory_gb", "18"),
            ("typing-summary", "model_quant", "Q6_K"),
            ("typing-summary", "contract", "6"),
            ("typing-summary", "model_major", "chiboard"),
            ("performance-summary", "conv_applied", "lots"),
            ("performance-summary", "window_seconds", "60"),
            ("config-snapshot", "region", "Shanghai"),
            ("config-snapshot", "setting_traditional", "2"),
            ("config-snapshot", "setting_conversion_delay_ms", "501"),
            ("config-snapshot", "setting_profile_job", "2"),
            ("config-snapshot", "pool_entries_bucket", "12345"),
            ("config-snapshot", "install_age_days_bucket", "45"),
            ("replay-score", "replay_protocol", "100"),
            ("replay-score", "replay_ms_per_line", "600001"),
            ("replay-score", "replay_exact", "all"),
            ("model-download-result", "source", "https://example.invalid/model"),
            ("model-download-result", "result", "ok"),
            ("model-download-result", "error", "NSURLErrorDomain -1009"),
            ("model-download-result", "background", "1"),
            ("model-download-result", "seconds", "604801"),
            ("setup-milestone-documents", "milestone", "documents_folder_chosen"),
        )
        for name, field, value in cases:
            response = self.call(signed_request({field: value}, event=fixture_event(name)))
            self.assertEqual(response["statusCode"], 400, (name, field, value))
            self.assertIn("invalid_event_value", response["body"])
        self.assertEqual(self.sink.rows, [])

    def test_model_quant_accepts_q3_and_the_other_shipped_widths_only(self):
        # Q3_K_M (3) was added after schema 3 shipped; this collector must be
        # live before a release reports it, or every engine summary from a Mac
        # running it is refused whole.
        for name in ("typing-summary", "performance-summary", "config-snapshot", "replay-score"):
            for quant in ("0", "3", "4", "5", "6", "8"):
                response = self.call(signed_request({"model_quant": quant}, event=fixture_event(name)))
                self.assertEqual(response["statusCode"], 202, (name, quant))
            for quant in ("1", "2", "7", "16", "Q3_K_M"):
                response = self.call(signed_request({"model_quant": quant}, event=fixture_event(name)))
                self.assertEqual(response["statusCode"], 400, (name, quant))
                self.assertIn("invalid_event_value", response["body"])

    def test_daily_summaries_are_also_kept_without_the_installation(self):
        kept = ("term-summary", "typing-summary", "performance-summary", "config-snapshot", "replay-score")
        for name in kept + ("usage-summary", "model-download-result", "crash", "setup-milestone"):
            self.assertEqual(self.call(signed_request(event=fixture_event(name)))["statusCode"], 202, name)
        self.assertEqual(
            sorted(row["event"] for row in self.sink.rollups),
            sorted(fixture_event(name)["event"] for name in kept),
        )
        for row in self.sink.rollups:
            for field in ("installation_id", "batch_id", "key_id", "public_key", "sent_at", "received_at"):
                self.assertNotIn(field, row)
            self.assertRegex(row["received_day"], r"^\d{4}-\d{2}-\d{2}$")
            event = dict(row)
            del event["received_day"]
            self.assertEqual(event, next(e for e in map(fixture_event, kept) if e["event"] == row["event"]))

    def test_a_batch_whose_storing_failed_is_stored_when_retried(self):
        self.sink = FakeSink(puts_failing=1)
        index._sink = self.sink
        request = signed_request(event=fixture_event("setup-milestone"))
        self.assertEqual(self.call(request)["statusCode"], 503)
        self.assertEqual(self.call(request)["statusCode"], 202)
        self.assertEqual(len(self.sink.rows), 1)

    def test_a_retry_of_a_stored_batch_is_acknowledged_and_not_stored_again(self):
        request = signed_request(event=fixture_event("setup-milestone"))
        self.assertEqual(self.call(request)["statusCode"], 202)
        response = self.call(request)
        self.assertEqual(response["statusCode"], 202)
        self.assertEqual(json.loads(response["body"])["accepted"], True)
        self.assertEqual(len(self.sink.rows), 1)

    def test_the_rate_limit_still_applies_per_key(self):
        private = Ed25519PrivateKey.generate()
        responses = [self.call(signed_request(private=private))["statusCode"] for _ in range(13)]
        self.assertEqual(responses, [202] * 12 + [429])

    def test_a_failed_rollup_does_not_fail_the_batch(self):
        self.sink = FakeSink(rollups_fail=True)
        index._sink = self.sink
        response = self.call(signed_request(event=fixture_event("typing-summary")))
        self.assertEqual(response["statusCode"], 202)
        self.assertEqual(len(self.sink.rows), 1)

    def test_rejects_oversized_body_and_batch(self):
        oversized = signed_request()
        oversized["body"] = "x" * (64 * 1024 + 1)
        response = self.call(oversized)
        self.assertEqual(response["statusCode"], 400)
        self.assertIn("invalid_body_size", response["body"])

        event = fixture_event("usage-summary")
        response = self.call(signed_request(events=[event] * 51))
        self.assertEqual(response["statusCode"], 400)
        self.assertIn("invalid_event_count", response["body"])

    def test_rejects_unsafe_crash_frame(self):
        crash = fixture_event("crash")
        frames = json.loads(crash["frames"])
        frames[0]["path"] = "/Users/example/private"
        crash["frames"] = json.dumps(frames, separators=(",", ":"), sort_keys=True)
        response = self.call(signed_request(event=crash))
        self.assertEqual(response["statusCode"], 400)
        self.assertIn("invalid_event_value", response["body"])

    def test_rejects_sensitive_or_unknown_field(self):
        response = self.call(signed_request({"typed_text": "SENTINEL"}))
        self.assertEqual(response["statusCode"], 400)
        self.assertEqual(self.sink.rows, [])
        self.assertIn("unknown_event_field", response["body"])

    def test_rejects_modified_body(self):
        request = signed_request()
        request["body"] += " "
        response = self.call(request)
        self.assertEqual(response["statusCode"], 400)
        self.assertIn("invalid_signature", response["body"])

    def test_health_contains_no_runtime_detail(self):
        response = self.call({"rawPath": "/health", "requestContext": {"http": {"method": "GET"}}})
        self.assertEqual(response["statusCode"], 200)
        self.assertEqual(json.loads(response["body"]), {"status": "ok", "schema_version": 1})

    def test_sls_rows_are_encoded_as_log_contents(self):
        sink = SLSSink.__new__(SLSSink)
        sink.project = "project"
        sink.logstore = "events"
        sink.client = FakeLogClient()
        sink.put([{"event": "usage_summary", "window_seconds": "1800"}])
        items = sink.client.request.get_log_items()
        self.assertEqual(sink.client.request.get_source(), "chiboard_collector")
        self.assertEqual(
            items[0].get_contents(),
            [("event", "usage_summary"), ("window_seconds", "1800")],
        )
        self.assertEqual(sink.client.request.get_logstore(), "events")

    def test_rollups_go_to_their_own_logstore_only_when_one_is_configured(self):
        sink = SLSSink.__new__(SLSSink)
        sink.project = "project"
        sink.logstore = "events"
        sink.client = FakeLogClient()
        sink.put_rollups([{"event": "typing_summary"}])
        self.assertIsNone(sink.client.request)
        sink.rollup_logstore = "daily"
        sink.put_rollups([{"event": "typing_summary"}])
        self.assertEqual(sink.client.request.get_logstore(), "daily")
        # Only the day survives: the log time is that day's UTC midnight.
        self.assertEqual(int(sink.client.request.get_log_items()[0].get_time()) % 86400, 0)


if __name__ == "__main__":
    unittest.main()
