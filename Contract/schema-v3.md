# Chiboard telemetry schema v3

The canonical executable definition is `Collector/schema.py`. All envelope and
event objects use exact field sets; extra or missing fields are invalid.

Version 3 adds five events and two setup milestones, and changes no earlier
event. Clients from version 3 on send `"schema_version": "3"` in every event;
the collector still accepts version 1 and 2 events from earlier releases
(`Fixtures/v1`, `Fixtures/v2`). The signed envelope is unchanged and keeps its
own `schema_version` 1.

A client sends the version 3 events, and the two new milestones, only once the
user has accepted privacy notice 2, which describes them. Someone who opted in
under notice 1 keeps sending what it described and nothing more.

Every value is a string holding a non-negative decimal integer within 2^31−1,
unless the field is listed below with a fixed set of cases. No field carries
text the user typed, Pinyin, a conversion, a term, a file name, a window
title, a bundle identifier, or any hash or other value derived from them.

## Dimensions

The four engine events carry which model ran and on what class of Mac:

- `model_major`, `model_minor` (0–99), `model_revision` (0–99,999,999): the
  numbers in the model's release name ("Chiboard 1.1 1031" is 1, 1, 1031);
  zeros for a model that is not a Chiboard release. `model_quant` is the
  quantization's bit width: 0 (unknown), 3, 4, 5, 6, or 8. Q3_K_M (3) was
  added after this schema first shipped; earlier releases reported it as 0.
  The collector rejects a whole event over a value it does not know, so a
  collector that accepts 3 is deployed before a release that sends it.
- `contract`: the contract the model was trained on: 0 (unknown), 3, 4, or
  5 (contract v4 with v5's lookups).
- `chip_generation` (0–99) and `chip_tier` (`base`, `pro`, `max`, `ultra`,
  `unknown`): the Apple silicon family, such as generation 3, `pro`.
- `memory_gb`: the lower bound of the installed memory's bucket: 0, 8, 16,
  24, 32, 48, 64, 96, or 128.

## Events

- `typing_summary`: one finished local day of typing for one model, with
  `window_seconds` fixed at 86400, the dimensions, the fields of
  `TYPING_METRICS`, one `app_lines_<id>` for each of `APP_IDS`, and one
  `cat_corrected_<kind>` for each of `APP_CATEGORIES`:
  - lines committed, and why each ended; lines in secure fields, of which
    nothing else is counted; lines abandoned;
  - characters committed by class (Han, Latin, digit, other), text keys and
    Backspaces, and line length in fixed buckets;
  - corrections: lines corrected, candidates picked in the line or for
    committed text, the row picked, retypes, deletions of text the model
    wrote, and a Backspace within three seconds of a commit;
  - each correction's kind, classified on the Mac into one of seven: 的/地/得,
    third-person pronouns, another single character, a word the dictionary
    has, a word it lacks, a change of length, other;
  - how committed words were keyed (full Pinyin, initials, mixed, other) and
    how many held a repaired slip;
  - the time between keys of one line, in eight buckets from under 50 ms to
    1.5 s and over;
  - how much document text before the line the app gave, in buckets;
  - pastes; Chiboard 1.2's lookup calls, confirmed spans, rejected marks, and
    restores; conversions that changed text an earlier one had written;
  - switches from Chiboard to another input source, by kind (Latin, Chinese,
    other);
  - `app_lines_<id>`: lines typed in each app of the model's own fixed list
    of 52 app IDs. Every other app is `other`. `cat_corrected_<kind>`: lines
    corrected, by ten kinds of app.
- `performance_summary`: the same day and model, with `window_seconds` 86400,
  the dimensions, and the fields of `PERFORMANCE_METRICS`: conversions by
  outcome, prompt shape, and failure category; end-to-end and model-call
  timings, prefill time, tokens per second, and prompt size, each as counts
  in fixed buckets; where a conversion's time goes outside the model, as
  counts in fixed buckets: the time from the first key a line had not yet
  shown to the line showing its conversion (`waiting_*`), how many model
  calls typing cancelled before it (`superseded_*`), how long a model call
  waited for the model's earlier work (`model_queue_*`), how long the app
  took to show a conversion sent to it (`apply_*`), and the time from the
  last key to the app showing it (`screen_*`), never which app it was;
  conversions with and without a screenshot, and under
  thermal pressure or Low Power Mode; how long the engine took to answer
  keys, in buckets; lines the input method committed without the engine;
  engine launches, unclean exits, and watchdog restarts.
- `config_snapshot`: the same day and model, with `window_seconds` 86400, the
  dimensions, `region`, and the fields of `CONFIG_METRICS`: Chiboard's
  settings as 0 or 1 (and the conversion delay in milliseconds, 0–500; for
  the typing profile's job, only whether one is chosen, never which); whether Screen
  Recording is granted, the memory policy, and whether lookups and
  screenshots are in use; the performance calibration's three measurements;
  the lower bound of the personal pool's entry-count bucket (0, 1, 100, 1000,
  10000, 50000, 100000); and the lower bound of the bucket of days since
  sharing was turned on (0, 1, 7, 30, 90, 180, 365). `region` is the region
  set in System Settings, as `cn`, `hk`, `mo`, `tw`, `sg`, or `other`; nothing
  is derived from the network address.
- `replay_score`: once for each model, the dimensions and the fields of
  `REPLAY_METRICS`: how many of the user's earlier lines were typed again on
  the Mac, how many came out as the user kept them, characters and character
  errors, the same for lines the user had corrected, lines one character off,
  lines typed under another model, lines whose replay did not finish, and
  milliseconds per line (0–600,000). `replay_protocol` (0–99) names how lines
  are replayed and scored. The lines, and what the model wrote for them, stay
  on the Mac.
- `model_download_result`: `source` (`primary`, `mirror`, `none`), `result`
  (`success`, `failed`, `cancelled`), `seconds` (0–604,800), `error` (`none`,
  `network`, `space`, `integrity`, `installation`, `other`), and `background`
  (`true`, `false`). Never a URL, a file name, or an error message.
- `setup_milestone` also accepts `screen_recording_complete` and
  `documents_complete`, as version 3 only.

## Retention

Records expire within 30 days. When the collector is configured with a second
store, it also keeps each `term_summary`, `typing_summary`,
`performance_summary`, `config_snapshot`, and `replay_score` there for up to
13 months, with the installation ID, key ID, batch ID, and send and receive
times removed, and the day it arrived in their place.

The envelope includes schema version, batch ID, send time, random
installation ID, Ed25519 key ID/public key, and one to 50 events. Maximum body
size is 64 KiB and accepted clock skew is 24 hours. Clients send one event per
batch.
