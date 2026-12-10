# ChiboardTelemetry

ChiboardTelemetry is the source-available, audit-only telemetry subsystem used
by Chiboard. It is published so users and security researchers can inspect the
complete client data path and the collector's closed schema.

The audit license is all-rights-reserved and is not an OSI-approved license.
The source may be inspected and issues or security reports may be submitted,
but copying, modification, redistribution, production use, and pull-request
contributions require a separate written license from the copyright holder.

## Privacy properties

- Sharing is on by default: Setup's privacy page starts ticked. Collection
  begins only once the user continues past it with sharing ticked, or turns
  sharing on in Settings, and can be turned off at any time.
- The client exposes only typed, allowlisted events. It has no arbitrary event,
  property, log, text, or dictionary API.
- Disabling collection stops the backend and removes the local installation ID,
  signing key, and queued reports.
- The collector rejects unknown schemas, events, and fields.
- Neither the client nor collector records typed text, Pinyin, conversions,
  custom terms, files, window titles, screenshots, diagnostic logs, or source
  IP addresses. The daily special-term summary is counts only: never a term,
  its keys, its examples, or a hash of them.
- The daily typing, performance, and settings summaries and the replay score
  are counts, timings in fixed buckets, and fixed cases. An app is one of a
  fixed list of 52 app IDs, and every other app is `other`; no bundle
  identifier is recorded.
- A user who opted in under an earlier privacy notice sends only what that
  notice described until they accept the current one.

See [PRIVACY.md](PRIVACY.md) for the wire contract and retention policy.

## Development

```sh
swift test
python3 -m unittest discover -s Collector -p 'test_*.py'
python3 Scripts/validate_audit_repository.py
```

The package supports macOS 14 and later and pins PLCrashReporter 1.12.2.
The files under `Contract/Fixtures` are golden client payloads validated by
both the Swift encoder tests and the Python collector tests.

## Publication controls

The public package is exported from its private publication source without
transplanting private Git history. Relevant changes reach public `main` only
after the audit repository scan, macOS Swift tests, Python collector tests,
privacy-manifest validation, and golden-fixture parity pass. Application builds
pin an explicit package release instead of following `main`. Issues and private
vulnerability reports are accepted; external code and pull requests are not
merged.
